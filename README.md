# safe-restart

Makes services on our RHEL based servers stop and start cleanly and in the right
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
| `get.sh` | Runs **on the server**: downloads the repo from GitHub and runs `install.sh` (no SSM or S3 needed) |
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
  `tomcat.service`, or if user `tomcat` is missing, can't write `logs/ temp/ work/ webapps/`, or
  can't run `bin/catalina.sh` and read `bin/`/`lib/` (it runs `catalina.sh version` as `tomcat`
  to prove it), and prints the fix. It warns about `rc.local`/cron starts. If Tomcat is running from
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
- **mysqld** (MySQL 8 from the MySQL Community repo or RHEL AppStream): stop is mysqld's own
  clean shutdown (SIGTERM; InnoDB flushes dirty pages). The Community unit sets `TimeoutSec=0`,
  which would let a stop wait forever and hold up a reboot, so this caps it at 10 min (if it
  ever overruns, the kill is crash-safe and the next start recovers) and allows 30 min to start
  for that recovery. The preflight refuses MariaDB hosts (where `mysqld.service` is an alias of
  `mariadb.service`) and warns if `innodb_fast_shutdown=2` is set.
- **mariadb** (MariaDB 10.3 from RHEL/Oracle Linux 8 AppStream; there `mysqld.service` is only an
  alias of `mariadb.service`): stop is mariadb's own clean shutdown (SIGTERM). The vendor unit
  allows 5 min with `SendSIGKILL=no`, so a stop that overruns is abandoned with mariadb still
  running and the reboot kills it at the very end while filesystems unmount. This allows 10 min,
  then kills it while disks are still mounted (crash-safe; the next start recovers), and allows
  30 min to start for that recovery. The vendor's `Restart=on-abort` is kept. The preflight
  refuses if `mariadb.service` is an alias and warns if `innodb_fast_shutdown=2` is set.
- **postgresql** (`postgresql.service` from AppStream, e.g. PostgreSQL 10; not PGDG's `postgresql-NN`):
  the vendor's fast shutdown (SIGINT) is kept, but its `TimeoutSec=0` would let a stop wait forever
  and hold up a reboot, so stop is capped at 5 min (SIGKILL after that is crash-safe) and start at
  30 min, so a hung start can't hold up the services after it. Restart on failure.
- **mongod** (MongoDB from the mongodb-org repo): stop is mongod's clean shutdown (SIGTERM);
  the 90 s default is raised to 5 min for the final checkpoint. Restart on failure.
- **php-fpm**: restart on failure, 30 s stop. Listed before httpd in a role, so Apache has
  finished in-flight requests before php-fpm stops.
- **httpd**: graceful stop (finishes in-flight requests) capped at 30 s by
  `GracefulShutdownTimeout`; the install fails if `apachectl configtest` fails. Same on
  AL2023 and EL8 (both units stop with SIGWINCH).

## Roles included

| Role | Services (start order) |
|---|---|
| `jenkins-web` | memcached → jenkins → httpd |
| `tomcat` | tomcat (tarball install) |
| `oracle-db` | oracle-db |
| `mysql` | mysqld (MySQL 8; not MariaDB) |
| `web` | httpd |
| `workshop` | oracle-db → mariadb → postgresql → mongod → php-fpm → httpd (Oracle Linux 8; the web stack is the only DB client, so it stops first) |

**Oracle databases must be `:Y` in `/etc/oratab`** to be started at boot and cleanly shut down
at reboot (`oracle-db`, `workshop`). A `:N` database is left alone, so a reboot still kills it.

**App and DB on different servers:** systemd only orders services on the same host. Put
DB servers and app servers in **separate maintenance windows** so they don't reboot together.

There are two ways to get it onto a server; both run the same `install.sh`:

- **From GitHub, on the server** (`get.sh`): simplest, nothing to set up in AWS. See below.
- **From your machine via SSM** (`deploy/deploy.sh`): for many servers at once, by tag, with
  rate control. Needs the one-time AWS setup.

## Installing from GitHub (no SSM)

On the server, as a user with sudo:

```bash
curl -fsSL https://raw.githubusercontent.com/NYU-SPS/safe-restart/main/get.sh | sudo bash -s -- jenkins-web
```

That downloads the repo, runs `install.sh jenkins-web`, and cleans up after itself. Replace
`jenkins-web` with the server's role (see [Roles included](#roles-included)). Nothing is
restarted; settings apply on the next restart or reboot. Run it again any time to update.

Options (put them after the role):

| Option | What it does |
|---|---|
| `--ref <tag-or-commit>` | Install that version instead of the latest `main`. Use this on production servers so they all get exactly the same thing, e.g. `--ref 890cd36`. |
| `--no-enable` | Don't `systemctl enable` the services. |
| `--tarball <file>` | Install from a downloaded copy of the repo (for servers that can't reach github.com): on another machine download `https://github.com/NYU-SPS/safe-restart/archive/<ref>.tar.gz`, copy it over, run `sudo ./get.sh <role> --tarball <file>` (copy `get.sh` too). |

To remove it: `curl -fsSL https://raw.githubusercontent.com/NYU-SPS/safe-restart/main/get.sh | sudo bash -s -- --uninstall`

If you'd rather read the script before running it as root:

```bash
curl -fsSLO https://raw.githubusercontent.com/NYU-SPS/safe-restart/main/get.sh
less get.sh
sudo bash get.sh jenkins-web
```

Notes:
- The server needs outbound HTTPS to `raw.githubusercontent.com` and `codeload.github.com`.
  Servers in private subnets without a NAT gateway can't reach them; use `--tarball` or SSM.
- The version installed is recorded with its commit: `cat /var/lib/safe-restart/installed`
  shows e.g. `version=0.4.0-890cd36`.
- Jenkins servers still read the quiet-down credentials from SSM Parameter Store if
  `JENKINS_SSM_PREFIX` is set in the role, so the instance profile needs `ssm:GetParameter`
  (see step 3 below). Without it, fill in `/etc/safe-restart/jenkins.env` by hand.
- If `/tmp` is mounted `noexec` (CIS-hardened servers), `get.sh` stops and says so; run it
  with an exec-able temp dir: `sudo TMPDIR=/root bash get.sh <role>`.
- What the preflight checks refuse, and how to fix it, is printed on screen; nothing on the
  server is changed when a check fails.

## One-time AWS setup (SSM deploys)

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

**Rollback:** check out the earlier commit and deploy again, or on a host run `get.sh --ref <earlier-commit> <role>`
(or `get.sh --uninstall`).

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
