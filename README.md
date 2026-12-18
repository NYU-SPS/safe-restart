# safe-restart

Makes services on our Amazon Linux 2023 servers stop and start cleanly and in the right
order, so patch reboots (SSM Patch Manager / maintenance windows) don't break apps.

It works only through **systemd drop-in files** (`/etc/systemd/system/<svc>.service.d/`),
so vendor unit files from `dnf` packages are never edited and package updates never undo it.

## How it's organised

| Path | What it is |
|---|---|
| `services/<svc>/10-safe-restart.conf` | Per-service settings: restart on failure, start/stop timeouts, ExecStop hooks |
| `services/<svc>/files/` | Extra files for that service, laid out like the root filesystem. A full unit here (`files/etc/systemd/system/<svc>.service`) is only for software that ships none; install refuses to put it over a packaged, hand-written or masked unit |
| `services/<svc>/hook.sh` | Optional preflight run on the host **before** any file changes (safety checks, pulling secrets); failing it aborts with the host untouched |
| `services/<svc>/post-hook.sh` | Optional check run after the units are reloaded and enabled |
| `services/_default/` | Used for any service that has no folder of its own |
| `roles/<role>.role` | A server type: `SERVICES="a b c"` in **start** order (stop order is the reverse) |
| `install.sh` | Runs **on the server**: installs a role, generates ordering, enables services |
| `uninstall.sh` | Removes everything it installed (tracked in `/var/lib/safe-restart/manifest`) |
| `deploy/deploy.sh` | Runs **on your machine**: pushes a role to servers via SSM Run Command |
| `tests/render-test.sh` | Renders every role into a temp dir and checks it; also run by CI |

Ordering is per role, not per service: `install.sh` writes `20-safe-restart-order.conf`
with `After=` on every earlier service in the role. The same `httpd` settings can therefore
sit behind Jenkins on one server type and stand alone on another.

## Services included

- **memcached**: restart on failure, 30 s stop limit. Cache is lost on reboot by design.
- **jenkins**: before stop, puts Jenkins in quiet mode and waits for running builds (up to
  10 min; `MAX_WAIT_SECONDS` is capped at 12 min to stay inside the 15 min stop limit), then normal shutdown. 5 min start timeout. Credentials come from SSM Parameter
  Store (`<JENKINS_SSM_PREFIX>/user`, `/api-token` as SecureString) or `/etc/safe-restart/jenkins.env`.
- **tomcat** (Tomcat 9 from the Apache tarball): ships `tomcat.service`, which runs
  `catalina.sh run` as user `tomcat` so systemd tracks the JVM directly and stops it with
  SIGTERM (Tomcat's graceful shutdown). 5 min start, 90 s stop, restart on failure, exit 143
  counted as clean. Paths in `/etc/safe-restart/tomcat.env`, defaulting to our standard
  `/usr/local/tomcat` (or wherever the running JVM says, if different);
  `setenv.sh` still applies. The preflight refuses to install over a hand-written
  `tomcat.service`, or if user `tomcat` is missing or can't write `logs/ temp/ work/ webapps/`,
  and prints the fix. It warns about `rc.local`/cron starts. If Tomcat is running from
  `startup.sh`, the post-hook prints the one-time switch-over (shutdown.sh, then `systemctl start tomcat`).
- **oracle-db** (Oracle 19c single instance): Oracle ships no systemd unit, so this one ships
  `oracle-db.service` + `/usr/local/sbin/safe-restart-oracle.sh`. Stop = listener stop, then
  `SHUTDOWN IMMEDIATE` on every `:Y` database in `/etc/oratab` in parallel, falling back to
  `SHUTDOWN ABORT` after 10 min (safe; the next startup does instance recovery). Every step has
  its own time limit (`SHUTDOWN_TIMEOUT` is capped at 15 min) so the whole stop fits inside the
  unit's 20 min, and the script always exits 0. It never kills anything: a step that overruns is
  left alone and the next one takes over. The unit uses `KillMode=process`, so systemd never
  signals Oracle's own processes either (not after a failed start, not on a timeout); a
  database that fails to start is logged as `ERROR` but doesn't fail the unit, so the others
  still get a clean shutdown at reboot. Sets the
  ulimits Oracle needs, which systemd doesn't take from `limits.conf`. The preflight refuses to
  install if Oracle Restart/Grid (ohasd), a `dbora` script, or another enabled Oracle unit is
  present, so two things never manage the same DB. If the DBs are already running, the
  post-hook marks the unit active without touching them; otherwise the **next reboot would
  skip the clean shutdown**, and it says so. Tunables: `/etc/safe-restart/oracle.env`.
- **httpd**: graceful stop (finishes in-flight requests) capped at 30 s by
  `GracefulShutdownTimeout`; the install fails if `apachectl configtest` fails.

## Roles included

| Role | Services (start order) |
|---|---|
| `jenkins-web` | memcached → jenkins → httpd |
| `tomcat` | tomcat (tarball install) |
| `oracle-db` | oracle-db |
| `web` | httpd |

**App and DB on different servers:** systemd only orders services on the same host. Put
DB servers and app servers in **separate maintenance windows** so they don't reboot together.

## One-time AWS setup

1. **Tag** each server: `SafeRestartRole=<role>` (e.g. `jenkins-web`).
2. **Bucket** for bundles (any existing ops bucket works).
3. **Instance profile** on the servers (most already have `AmazonSSMManagedInstanceCore`), plus:
   - `s3:GetObject` on `arn:aws:s3:::<bucket>/safe-restart/*`
   - `ssm:GetParameter` on `arn:aws:ssm:<region>:<acct>:parameter/safe-restart/*` (Jenkins roles)
   - `kms:Decrypt` for the key on those SecureStrings, if it is not the AWS-managed key
4. **Your deploy identity** needs `s3:PutObject` on the bucket prefix, `ssm:SendCommand`,
   `ssm:ListCommands`, `ssm:ListCommandInvocations`, `ec2:DescribeInstances`.
5. `cp deploy/config.env.example deploy/config.env` and fill it in.

## Day-to-day

```bash
tests/render-test.sh                               # before every commit
deploy/deploy.sh jenkins-web --dry-run              # what will be targeted
deploy/deploy.sh jenkins-web -i i-0123456789abcdef0 # canary one box
deploy/deploy.sh jenkins-web                        # the rest (25% at a time, stops on first error)
```

Deploys use only committed code (`git archive HEAD`) and refuse to run with uncommitted
changes, so every host can be traced to a commit: `cat /var/lib/safe-restart/installed`.

Nothing is restarted on deploy. Changes take effect on the next service restart or reboot.

**Rollback:** check out the earlier commit and deploy again, or run `sudo ./uninstall.sh` on a host.

**Removing a unit we ship (oracle-db, tomcat):** a role switch or uninstall refuses while that
unit is active, because removing it would leave the running service with nothing to stop it
cleanly at reboot. Stop it yourself in a quiet moment (`sudo systemctl stop oracle-db`), then
run it again; the unit is disabled before its file is removed.

## Adding things

- **New server type:** add `roles/<name>.role` with `SERVICES` in start order, tag the instances, deploy.
- **New service:** add `services/<svc>/10-safe-restart.conf` (copy `_default`); add `files/` or
  `hook.sh` only if needed. Without a folder the service gets `_default` settings.

## Verifying on a host

```bash
systemctl cat jenkins                                  # shows vendor unit + our drop-ins
systemctl show jenkins -p After -p TimeoutStopUSec -p Restart
sudo reboot
journalctl -b -1 -u httpd -u jenkins -u memcached | tail -50   # how the last shutdown went
```
