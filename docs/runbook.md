# Runbook: database backups

## Alerts and what to do

| Telegram alert | Meaning | First steps |
|---|---|---|
| `🔴 db-backup… run failed: a, b` | The nightly run finished, but the listed targets failed | Open the Railway service logs for that night. Each `FAIL <target>` line has a category (`permission denied`, `authentication failed`, `connection failed`, …). Fix it, then trigger a run (see below) |
| `⏰ db-backup… has not reported for over 26h` | No run reported: the cron did not fire, the container crashed before reporting, or the heartbeat call failed | Check the Railway service's deployments and logs. If the run itself succeeded, check that `HEARTBEAT_URL` / `HEARTBEAT_TOKEN` match the monitor |

## Trigger a run now

Run the active deployment once, without touching the schedule (verified 2026-11-20). POST each
query to `https://backboard.railway.com/graphql/v2` with the token of the workspace that holds the
service (`Authorization: Bearer ...`). Each environment has its own service instance, so:

1. Environment id:
   `{"query":"{ project(id: \"<project id>\") { environments { edges { node { id name } } } } }"}`
2. Instance id for that environment:
   `{"query":"{ serviceInstance(serviceId: \"<service id>\", environmentId: \"<env id>\") { id } }"}`
3. Run it:
   `{"query":"mutation($i: DeploymentInstanceExecutionCreateInput!) { deploymentInstanceExecutionCreate(input: $i) }","variables":{"i":{"serviceInstanceId":"<instance id>"}}}`

A cron whose newest deployment waits in `NEEDS_APPROVAL` is skipped, so approve or fix that first.
Fallback: set the cron a few minutes ahead, redeploy, wait for the run, then set it back and
redeploy.

## Restore drill (monthly, automated since 2026-11-18; the `restore-drill` heartbeat alerts after 35 days)

**Automated:** Railway cron service `restore-drill` in its **own project `ops-restore-drill`** runs
`/app/scripts/restore-drill-local.sh` on the 1st of every month at 03:00 UTC. It starts a throwaway
PostgreSQL inside its own container (no separate database service; empty server environment, unix
socket only, restores as a non-superuser `drill` role with BYPASSRLS so planted SQL cannot run
`COPY ... TO PROGRAM` or read files), reports the heartbeat and removes the scratch server.
It reads R2 with the **read-only** mirror token (`MIRROR_R2_*`), so it cannot change or delete
backups. The project holds nothing but this service: `AGE_IDENTITY` is kept apart from `ops-backups`
(database URLs, R2 write token), because old backups also hold data since deleted and databases of
other projects, so access to one project must not open the other. `HEARTBEAT_TOKEN` is set directly
(from Infisical `/monitoring`), not as a reference into `ops-backups`. Seal `AGE_IDENTITY` in the
dashboard (the API cannot) for defence in depth.
Run now: set its cron a few minutes ahead and redeploy, then set it back to `0 3 1 * *`.
A failed target is logged as `FAIL <target>` and the heartbeat alerts at once.

**Target coverage.** Maintain `DRILL_EXPECTED_TARGETS` as a space-separated list of backup aliases
from the nightly jobs' `BACKUP_TARGETS` inventories. Include the aliases for the central Neon
job and each Railway database backup job in scope. The drill checks those aliases plus new
directories found under `daily/`. A missing directory, manifest, or dump for an expected alias
fails that target while other restores continue.

For an ad hoc subset, use `DRILL_TARGETS`. Both the log and heartbeat include `target_basis`
(`expected-and-discovered`, `discovered`, or `explicit`) and `target_count`. Use an
`expected-and-discovered` result and reconcile its target results to the nightly job inventories
when recording fleet coverage. A discovery-only run reports the targets found in the bucket.

**Backup freshness.** Each target uses the newest daily manifest from a successful listing.
The drill measures age from the backup run's timestamp in the object name, using
`DRILL_BACKUP_TZ` (defaults to `BACKUP_TZ`, then `Asia/Bangkok`). Set it to the IANA timezone
used by the selected backup jobs. The default age limit is 36 hours to match the daily mirror.
Set `DRILL_MAX_BACKUP_AGE_HOURS` to override it. A target that `backup.sh` dumps only on some weekdays
(`BACKUP_DAYS_<NAME>`) needs its own limit, for example `DRILL_MAX_BACKUP_AGE_HOURS_KNOWLEDGE=192`
for a Sunday-only target (`NAME` as for `BACKUP_URL_<NAME>`). The drill verifies stale copies in scratch
storage and reports those targets as failures even when the row counts match. A listing error
or a missing, invalid or future timestamp fails that target.

The heartbeat includes `backup_age_limit_seconds`, the ages of verified fresh copies in
`passed`, and the targets with over-age copies in `stale`. Use the staging acceptance
procedure below to measure the service's actual data loss and elapsed recovery time.

**Manual (ad hoc, or if the automated service is removed):**


`scripts/restore-drill.sh` does the whole drill: for each target it takes the newest daily backup
that has a manifest, restores it into a uniquely named scratch database, recounts every table,
compares with the manifest (written from the same snapshot as the dump) and drops the scratch
database. Missing roles named by row-level security policies are created as NOLOGIN first.

1. In Railway project `ops-backups`, create three services:
   - `drill-postgres`: image `postgres:18.0`, variables `POSTGRES_USER=drill`, a random
     alphanumeric `POSTGRES_PASSWORD`, `POSTGRES_DB=postgres`.
   - `drill-mysql`: image `mysql:9.4.0`, a random alphanumeric `MYSQL_ROOT_PASSWORD`.
   - `restore-drill`: source `bookchaowalit/platform-db-backup`, start command
     `/app/scripts/restore-drill.sh`, restart policy NEVER, cron a few minutes ahead. Variables:
     `DRILL_TARGETS` (e.g. `empire knowledge platform-security`; leave out the paused Oak targets, whose
     last backups are older than the freshness limit (README "Paused"); cover every engine, and always include
     `platform-security`: its audit log is append-only and cannot be recreated), `DRILL_PG_ADMIN_URL=postgresql://drill:${{drill-postgres.POSTGRES_PASSWORD}}@drill-postgres.railway.internal:5432/postgres`,
     `DRILL_MYSQL_ADMIN_URL=mysql://root:${{drill-mysql.MYSQL_ROOT_PASSWORD}}@drill-mysql.railway.internal:3306/mysql`,
     `AGE_IDENTITY` (from Infisical `/db-backup`), `BACKUP_BUCKET=db-backups`, the `RCLONE_CONFIG_R2_*`
     and `HEARTBEAT_TOKEN` as references to `db-backup`, and
     `HEARTBEAT_URL=https://monitor.bookchaowalit.com/heartbeat/restore-drill`.
2. Wait for the run. Each target logs `OK <target> <object>: <tables> tables, <rows> rows match
   the manifest (<seconds>s)`, and the heartbeat records the result.
3. **Delete all three services right away.** `restore-drill` holds the decryption key.
4. Record the result (date, targets, objects, tables, rows, durations) in the operations log.

Drill 2026-11-18 15:18 UTC, all 44 targets: 43 matched their manifests (largest: x-intel 18 tables /
25,670 rows, income-pipeline 27 / 24,543, knowledge 3 / 6,533; 1–5 s each). **empire failed**: the
Neon dump carries `ALTER COLUMN … SET (pg_attver=N)` (Neon-internal column option, from the
2026-11-13 tenancy tables) that vanilla PostgreSQL rejects, so empire could not be restored outside
Neon. Fixed by `strip_neon_column_options` (lib.sh, used by both restore paths); empire then
restored: 34 tables / 150,474 rows match. Rerun 15:35 UTC with the fix: **44/44 passed**; the drill
services were deleted at once.

One-schema targets (`BACKUP_SCHEMA_<NAME>`) now fail the nightly backup with the category
`cross-schema dependency` when anything in the schema depends on another schema — a foreign key,
a view or rule reading another schema or calling its functions, an extension installed in the
schema, a column type from another schema, or a partition or
inheritance child across the boundary (such a dump cannot restore alone, or its manifest counts
rows the dump lacks);
x-intel restored cleanly in both drills and the check counts 0 for it (2026-11-18).

First drill, 2026-10-18 06:12 UTC: empire 32 tables / 71,613 rows (3 s), ev3 129 / 1,544 (4 s),
tma 74 / 1,438 (11 s). All matched the manifests. The previous run had found the missing
policy roles.

## Hosted staging acceptance for database recovery

Use this alongside the scratch restore drill to verify a service can resume from a recovered
database. Record one result per service and select a point-in-time or independent-backup
scenario. Use a dedicated staging source and isolated target with synthetic or approved
sanitized data. Keep service endpoints and publishers on staging throughout the exercise.

1. Record the database project and environment, the owner's approved RPO and RTO, and the
   source for each. For Neon, read the project's configured history window and verify that
   the selected timestamp is reachable from the intended source branch. For the independent
   copy, record the paired dump and manifest and the confirmed snapshot boundary in UTC.
   An object name records the backup run's start in `BACKUP_TZ`. Use a verified transaction
   or fixture commit timestamp for the recovery-point measurement.
2. Make a known synthetic write before the wanted restore point and another after it.
   Simulate loss of the staging database connection and start the recovery clock when the
   exercise declares the service unavailable. Restore to the isolated target. Include endpoint
   and role preparation, app startup, readiness, and smoke checks in the elapsed time.
3. Verify the marker before the restore point survives and the marker after it is absent.
   Check the migration ledger, expected row counts or checksums, and runtime role grants.
   Confirm the API can read and write in its workspace and denies reads from another workspace.
4. For a service with an outbox, start its publisher against an isolated test consumer.
   Confirm pending events are delivered, repeat the same delivery to verify deduplication,
   and reconcile the delivery count. For a resource that emits no events, verify its write
   leaves that outbox empty.
5. Record the incident time, latest recovered fixture commit time, time the acceptance checks
   finished, observed data loss, and each check result. Compare the difference between
   the incident and recovered commit to the approved RPO, and elapsed recovery time to the
   approved RTO. Record an unverified result when an objective or required measurement is
   missing. Keep only aggregate evidence in the operations log.

Provider reference [Neon history window](https://neon.com/docs/postgres/backup-restore/history-window)
and [Neon Instant Restore](https://neon.com/docs/postgres/backup-restore/branch-restore).

## Second copy (3-2-1, since 2026-11-18)

R2 `db-backups` is the first copy. The homelab file server host `beelink` (192.168.152.10, tailnet
`beelink`) keeps a second copy on its own disk, so losing the Cloudflare account or the bucket
does not lose the backups.

- `/usr/local/bin/db-backups-mirror.sh`, run by `db-backups-mirror.timer` daily at 20:30 UTC
  (03:30 Bangkok, after the 19:00 UTC backup). Copies into `/mnt/backup-vzdump/db-backups-mirror` (0700).
- **Read-only** bucket-scoped R2 token (Cloudflare token `db-backups-mirror-readonly (beelink)`,
  Infisical `/db-backup` `MIRROR_R2_*`): the host can read, never write or delete, the bucket.
- **Copy, never sync, never overwrite**: objects removed from R2 (retention, or a wipe) stay in the
  mirror, and `--immutable` refuses to replace a mirrored object whose R2 copy changed (backup
  objects are never rewritten, so a change is damage or tampering): the run fails `copy` and the
  mirror keeps its copy. The script prunes only its own `*.age`, `*.sums` and `*.sums.sig` files under `daily/`, `weekly/`, `monthly/` older
  than 400 days that R2 no longer holds, and never after a failed copy or bucket listing.
- Objects stay **age-encrypted**. The host has no `AGE_IDENTITY`; the key never goes there.
- After the copy, `rclone check --one-way` confirms every bucket object is in the mirror with the
  same MD5 (a size-only comparison, "hashes could not be checked", fails as `check-hash`). Freshness is checked against a target list that does not come from the bucket alone:
  bucket `daily/` prefixes + every target the mirror has ever held + `/etc/db-backups-mirror/expected`,
  minus `/etc/db-backups-mirror/retired` (an unreadable list fails as `list-unreadable`). Each must have a manifest newer than 36 h (or the hours `/etc/db-backups-mirror/fresh-hours` gives that target, one `<target> <hours>` per line, e.g. `knowledge 192` for a Sunday-only target; a malformed line keeps 36 h) **and** the dump
  with the same name stem beside it (the pair `restore-drill.sh` picks), so a prefix deleted from R2
  or a lost dump still shows up as `stale:<target>`. **Add a new backup target to `expected`;
  retire one by adding it to `retired`.**
- Heartbeat `db-backup-mirror` (26 h). `ok:false` names the failed step: `copy`, `check`, `list`
  or `stale:<targets>`. Logs: `journalctl -u db-backups-mirror.service`.
- Env file `/etc/db-backups-mirror/env` (0600) holds the token and `HEARTBEAT_TOKEN`; rebuild it
  from Infisical when either rotates. Run now: `systemctl start db-backups-mirror.service`.
- Source of truth for the script and units: `mirror/` in this repository (CI shellchecks it).
  Install: copy `mirror/db-backups-mirror.sh` to `/usr/local/bin/`, the two units to
  `/etc/systemd/system/`, write `/etc/db-backups-mirror/env` (0600) with
  `RCLONE_CONFIG_R2_TYPE=s3`, `RCLONE_CONFIG_R2_PROVIDER=Cloudflare`,
  `RCLONE_CONFIG_R2_ACCESS_KEY_ID` / `RCLONE_CONFIG_R2_SECRET_ACCESS_KEY` / `RCLONE_CONFIG_R2_ENDPOINT`
  (from Infisical `/db-backup` `MIRROR_R2_*`), `HEARTBEAT_TOKEN` (Infisical `/monitoring`) and
  `HEARTBEAT_URL=https://monitor.bookchaowalit.com/heartbeat/db-backup-mirror`, create
  `/etc/db-backups-mirror/expected` (one target per line), `retired` and `fresh-hours`, then
  `systemctl daemon-reload && systemctl enable --now db-backups-mirror.timer`.

### Data buckets (second copy of the other R2 buckets, since 2026-11-29)

The same host also keeps a second copy of the R2 buckets that are not database backups (the data
lake, media, bot state), so losing the Cloudflare account does not lose them either.

- `/usr/local/bin/r2-buckets-mirror.sh`, run by `r2-buckets-mirror.timer` daily at 21:30 UTC
  (04:30 Bangkok). Bucket list: `/etc/r2-buckets-mirror/buckets`, one name per line, kept on the
  host only. `db-backups` is left out (it has the mirror above); so is the bucket that holds this
  host's own off-site file backup.
- **Read-only** account token `homelab-r2-buckets-mirror-ro`, scoped to the listed buckets
  (Infisical `/homelab` `R2_MIRROR_*`). To add a bucket, add it to the token's resources in the
  Cloudflare dashboard **and** to the list file; until then the run fails `copy:<bucket>`.
- **Copy, never sync**: objects deleted in R2 stay. Unlike `db-backups`, lake objects can be
  rewritten, so a changed object is copied and the previous local copy moves to
  `versions/<run>/<bucket>/` (one folder per run, UTC timestamp), kept 90 days. If a
  download fails, the old copy is put back into `current/`. Layout: `/mnt/backup-vzdump/r2-buckets-mirror/{current,versions}` (0700).
- The objects are **not** encrypted (they are not in R2 either); the directory is root-only on a
  LAN-only host.
- Copies compare size and modification time (every PUT to R2 sets a new time, so a rewrite is
  copied). After each bucket, `rclone check --one-way` compares by MD5 where R2 has one and by
  size otherwise: most lake objects are multipart uploads with no MD5 (measured 2026-11-29: 1,205
  of 1,207 in `x-intel-lake`), and a content check of those would download the whole lake every
  night. The log names how many were size-only. Objects written to R2 after the bucket's copy began
  are skipped by the check (`--min-age`) and arrive the next night. Known gap: no content check of no-MD5 objects.
- A run that died between moving an old copy aside and downloading its replacement is repaired
  at the start of the next run: keys found in `versions/` but missing from `current/` are put back;
  if that repair fails, or the bucket list or mirror directory is in error, no version folder is
  pruned. A bucket removed from the list is not repaired any more: copy what you need out of
  `versions/` before its folders age out.
- Heartbeat `r2-buckets-mirror` (26 h); `ok:false` names `copy:<bucket>`, `check:<bucket>` or
  `list-unreadable`/`list-empty`/`list-invalid` (a line that is not a bucket name) or
  `dest-perms` (the mirror directory could not be made 0700 or is not owned by root; nothing is
  copied). Logs: `journalctl -u r2-buckets-mirror.service`.
- Env file `/etc/r2-buckets-mirror/env` (0600): `RCLONE_CONFIG_R2_*` as above but from `/homelab`
  `R2_MIRROR_*` (endpoint from `/db-backup` `MIRROR_R2_ENDPOINT`), `HEARTBEAT_TOKEN` and
  `HEARTBEAT_URL=https://monitor.bookchaowalit.com/heartbeat/r2-buckets-mirror`.
- Install: copy `mirror/r2-buckets-mirror.sh` to `/usr/local/bin/`, the two units to
  `/etc/systemd/system/`, write the env and list files, then
  `systemctl daemon-reload && systemctl enable --now r2-buckets-mirror.timer`.
- `current/` deliberately keeps objects that were deleted in R2, so never copy a whole bucket
  folder straight back. Restore into a **new staging bucket** (with a write token; the mirror
  token cannot write), list and pick the keys you want, then copy those into the live bucket.
  Older copies of a key are under `versions/<run>/<bucket>/` (newest run folder first). The files
  are plain objects and can also be read directly.

### Restore from the mirror when R2 is unavailable

Both `restore.sh` and `restore-drill.sh` read through the rclone remote `r2:`. Point that remote
at a local copy of the mirror (rclone `alias`) and they run unchanged, without R2:

1. On a disposable machine or container that will hold the key (never the mirror host), copy the
   objects you need from `beelink:/mnt/backup-vzdump/db-backups-mirror/` into `<dir>/db-backups/`, keeping
   the `daily/<target>/` layout. For a drill, copy the newest `*.manifest.tsv.age` of each target
   and the `.age` dump with the same name stem, plus the `.sums` and `.sums.sig` files with that stem
   (needed when `BACKUP_SIGNER_PUBKEY` is set).
2. Set `RCLONE_CONFIG_R2_TYPE=alias`, `RCLONE_CONFIG_R2_REMOTE=<dir>`, `BACKUP_BUCKET=db-backups`
   (so `r2:db-backups/daily/...` resolves to `<dir>/db-backups/daily/...`), plus `AGE_IDENTITY`
   (drill) or `AGE_IDENTITY_FILE` (restore) from Infisical `/db-backup`.
3. Prove the copy first with `restore-drill.sh` into a scratch PostgreSQL, then run `restore.sh`.

Verified 2026-11-18 with the backup image in Docker and a scratch `postgres:18.0`: habits,
platform-security and empire restored from the mirror copy and matched their manifests.

First run 2026-11-18 15:07 UTC: 44 targets, 1,640 objects, 856 MB, check passed.

## Restore a light dump (`BACKUP_SKIP_DATA_<NAME>`, since 2026-12)

A `<stamp>.light.dump.age` holds every table's definition and the rows of every table except the
ones in `BACKUP_SKIP_DATA_<NAME>`; those come back empty. `restore.sh` restores it like any other
dump. The full dump of the month is in `monthly/<target>/` (no `.light` in the name).

For `knowledge` (left out: `public.store_versions`, the history of every document):

- **Current documents (the usual case):** restore the newest daily light dump, then give every
  current document its version row back, before the knowledge API writes to the database. The
  store numbers a new version from `max(version)` in `store_versions`, so without this the next
  write of each document would be version 1 again:

  ```sql
  INSERT INTO store_versions (space, path, version, sha256, size, media_type, visibility, content, deleted, created_at)
  SELECT space, path, version, sha256, size, media_type, visibility, content, false, updated_at
  FROM store_documents;
  ```

- **History as well:** restore the newest full dump from `monthly/knowledge/` into a scratch
  database and copy its `store_versions` rows with a lower version than the row inserted above
  (same `space`, `path`) into the restored database. Changes between that full dump and the light
  one keep only their newest version; delete markers of that period are lost.
- The knowledge store's documents are also pulled to WSL and the Mac every day
  (`~/.cache/solo-empire/{knowledge-base,architecture-docs}`), a further copy of the current text.

## Backup signing key

Each backup is signed so a restore can tell it came from the backup job and not from someone who
can only write the bucket (README "Backup signatures").

Set-up (once):

1. On a trusted machine: `ssh-keygen -t ed25519 -N '' -C db-backup-signing -f db-backup-signing`.
2. Store the private key file's content in Infisical `/db-backup` as `BACKUP_SIGNING_KEY` and the
   `.pub` line as `BACKUP_SIGNER_PUBKEY`; delete both local files.
3. Set `BACKUP_SIGNING_KEY` (multi-line value) on **every** backup service: `ops-backups/db-backup`
   and each project's `db-backup`. For the teeparinwat deployment (work workspace, built from the
   work-org fork) use a **separate** key pair kept with that project, not this one.
4. After the next nightly run, check each log line ends with `(signed)`. Weekly-only targets
   (`BACKUP_DAYS_<NAME>`) need up to 7 days for their first signed backup.
5. Only then set `BACKUP_SIGNER_PUBKEY` on the `restore-drill` service (and use it for manual
   restores). From then on an unsigned or forged backup fails the drill and stops `restore.sh`.

Backups made before step 3 have no signature. To restore one, leave `BACKUP_SIGNER_PUBKEY` unset
for that one run, note it in the restore decision, and restore into a scratch database first.

## Rotating credentials

- **R2 key:** create a new bucket-scoped token (Object Read & Write on `db-backups` only), update
  Infisical `/db-backup` and every `db-backup` service's `RCLONE_CONFIG_R2_*`, then revoke the old token.
- **age key pair:** generate a new pair, update `AGE_RECIPIENT` everywhere and store the new
  identity in Infisical. **Keep the old identity**: older backups can only be decrypted with it.
- **Neon `db_backup` role:** reset its password with the Neon API and update `BACKUP_URL_*`.
- **Backup signing key:** generate a new pair as in "Backup signing key", put the new private key on
  every backup service, and after one signed nightly run switch `BACKUP_SIGNER_PUBKEY` on the drill.
  Keep the old public key in Infisical: older backups only verify with it (set it for that restore).
