# platform-db-backup

Encrypted, off-site logical backups of the production databases (Neon PostgreSQL, Railway
PostgreSQL/PostGIS and Railway MySQL): nightly, or on set days for a large one ("Weekly targets" below). It runs as a **Railway cron service**, dumps every
target, encrypts each dump with [age](https://age-encryption.org), uploads it to **Cloudflare R2**
and reports to the uptime monitor (`platform-uptime-worker`). The monitor sends a Telegram alert
when a run fails, or when no run has reported in 26 hours.

Neon's built-in point-in-time restore still applies. These dumps are the independent copy that
survives losing the Neon or Railway account, a deleted project, or a mistake that outlives the
provider's restore window.

## Schedule and retention

| Tier | Written | Kept (R2 lifecycle rule) | Prefix |
|---|---|---|---|
| Daily | every night, 02:00 Asia/Bangkok (cron `0 19 * * *` UTC) | 14 days | `daily/` |
| Weekly | Sunday's dump | 56 days (8 weeks) | `weekly/` |
| Monthly | the dump of the 1st | 365 days (12 months) | `monthly/` |

New object names use `<tier>/<target>/<YYYY-MM-DDTHHMMSS>-<random>.<dump|sql.gz>.age`.

### Weekly targets

A Neon free-plan project may send out 5 GB a month. A full nightly dump of a large database can use
that up on its own: in December 2026 the `knowledge` dumps (about 0.5 GB read per night, because
`store_versions` keeps every version's content) used up `platform-knowledge`'s quota by the 9th and
stopped the knowledge store until the reset. Such a target runs on Sundays only with
`BACKUP_DAYS_<NAME>=7`; a skipped night logs `SKIP <target>` and does not fail the run. Every dump
of such a target is also copied to `weekly/`, and every one made on days 1-7 to `monthly/`, so it
still has a weekly and a monthly copy when it never runs on the 1st. Its daily
copy is then up to 7 days old, so give the mirror the matching limit (`fresh-hours`, see the
runbook), give the restore drill `DRILL_MAX_BACKUP_AGE_HOURS_<NAME>`, and keep another daily copy of the data where one exists (the knowledge store's documents
are pulled to WSL and the Mac every day by `knowledge_snapshot.py`).

### Light dumps

Sundays only was not enough for `knowledge` either: one full dump sends about 0.6 GB (292 MB of
document content in December 2026, sent as hex text), so four or five a month plus the store's own
traffic come to 3-4 GB of the 5 GB, and `store_versions` only grows. With
`BACKUP_SKIP_DATA_<NAME>=public.store_versions` the rows of that table are left out of every dump
except the one copied to `monthly/` (the first run of the month: days 1-7 for a `BACKUP_DAYS`
target, the 1st for a nightly one). The table's definition stays in every dump.

- A light dump is named `<stamp>.light.dump.age`, and its manifest counts the left-out tables as 0,
  so the restore drill still checks every other table exactly.
- The restore drill drills a target's newest full dump in `monthly/` instead when its newest daily
  dump is light (the light one until a full one exists).
- A name that is not a plain `schema.table`, or that matches no table, fails the target (a run with
  a name that matches no table has already sent the full dump once).
- Restoring a light `knowledge` dump needs one extra step, see the runbook ("Restore a light dump").

For `knowledge` (`BACKUP_DAYS_KNOWLEDGE=7`): one full dump a month (~0.6 GB) and three or four
light ones (~0.12 GB each), about 1.1 GB a month instead of 2.4-3 GB.

## Configuration (Railway service variables)

| Variable | Meaning |
|---|---|
| `BACKUP_TARGETS` | Space-separated target names, e.g. `habits tax knowledge` |
| `BACKUP_URL_<NAME>` | Connection URL for each target (`postgres://…` or `mysql://…`). `NAME` is the target upper-cased, with `-` replaced by `_` |
| `BACKUP_SCHEMA_<NAME>` | Optional, PostgreSQL only: dump and count one schema (e.g. `x_intel` on the Supabase `x-intel` project, where a read-only role cannot dump the RLS-protected `auth` tables) |
| `BACKUP_DAYS_<NAME>` | Optional: the ISO weekdays this target is dumped on (`1` = Monday … `7` = Sunday, spaces or commas), e.g. `7` for Sundays only. Unset or empty = every night. A value outside 1-7 fails the target. See "Weekly targets" below |
| `BACKUP_SKIP_DATA_<NAME>` | Optional, PostgreSQL only: `schema.table` names (spaces or commas) whose rows are left out of every dump but the monthly one, e.g. `public.store_versions`. See "Light dumps" below |
| `AGE_RECIPIENT` | age **public** key. The private key is kept offline by the owner and never stored on Railway |
| `BACKUP_BUCKET` | R2 bucket (`db-backups`) |
| `RCLONE_CONFIG_R2_TYPE` | `s3` |
| `RCLONE_CONFIG_R2_PROVIDER` | `Cloudflare` |
| `RCLONE_CONFIG_R2_ACCESS_KEY_ID` / `RCLONE_CONFIG_R2_SECRET_ACCESS_KEY` | R2 API token scoped to this bucket only (Object Read & Write) |
| `RCLONE_CONFIG_R2_ENDPOINT` | `https://<account-id>.r2.cloudflarestorage.com` |
| `HEARTBEAT_URL` / `HEARTBEAT_TOKEN` | Monitor endpoint `…/heartbeat/db-backup` and its bearer token |
| `BACKUP_TZ` | Optional, defaults to `Asia/Bangkok` |
| `BACKUP_SIGNING_KEY` | OpenSSH **Ed25519 private** key (whole file content, no passphrase) that signs every backup (see "Backup signatures"). Held only by the backup services. Unset = backups are unsigned and the run logs a `WARN` |

## Deployments

| Railway service | Databases | Connection | Heartbeat job |
|---|---|---|---|
| `ops-backups/db-backup` | the 43 Neon databases of own services, plus the Supabase `x-intel` project (44 targets, 2026-12-06) | dedicated `db_backup` role per Neon project (Neon roles inherit `pg_read_all_data` via `neon_superuser`) | `db-backup` |
| `db-backup` inside each Railway project with a database: only teeparinwat runs now (see below) | that project's Postgres / PostGIS / MySQL | reference variable such as `${{Postgres.DATABASE_URL}}` over the private network, so no database is exposed publicly | `db-backup-<project>` |

**Paused: the Oak projects (ev3, a2n, tma, scannpop).** Their API services and `db-backup` crons
have been paused on Railway since the 2026-11-07 usage-limit stop, and Oak work is hands off. They
make no new backups. Their `daily/` copies have expired; the newest left are in `weekly/` (2026-10-25)
and `monthly/`, so the restore drill, which finds targets in `daily/`, skips them too. The monitor
(`platform-uptime-worker` `src/targets.ts`) and the second copy's `expected` list on beelink leave
them out, so nothing alerts. If a project is resumed, add its heartbeat job and its target name back
to both, and make sure the restore drill's `DRILL_EXPECTED_TARGETS` lists it.

**teeparinwat builds from the work-org fork** `bookchaowalit-freelance/platform-db-backup`
(since 2026-11-20). That project sits in the work Railway workspace, where a push from this
personal repository counts as an external contributor: each deploy waits in `NEEDS_APPROVAL`, and
the cron is then skipped ("no running container"), which stopped its backups on 2026-11-18 and
2026-11-19. The fork changes only when the work account syncs it. To ship an update there, run on
work-dev (logged in as the work account) `gh repo sync bookchaowalit-freelance/platform-db-backup`;
Railway redeploys on that push. If the deployment still waits for approval, approve only the
pending deployment of this service in `production` whose `meta.commitHash` equals the fork's new
`main` SHA (`gh api repos/bookchaowalit-freelance/platform-db-backup/commits/main --jq .sha`), with
GraphQL `deploymentApprove` and the Infisical `/railway-work` token.

When a Neon `db_backup` password is reset, update the matching `BACKUP_URL_*` in `ops-backups`.
The next run fails loudly until you do. Railway references follow rotations automatically.

Secrets live in Infisical: `/db-backup` (R2 key scoped to this bucket only, `AGE_RECIPIENT`,
and `AGE_IDENTITY`, the decryption key) and `/monitoring` (`HEARTBEAT_TOKEN`).

## What a run checks

- `pg_dump --format=custom`, then `pg_restore --file=/dev/null`, which reads every data block, so
  a truncated or corrupt archive fails the target before it is encrypted.
- MySQL: `mysqldump --single-transaction`, then `gzip -t`.
- One failed target never stops the others. The job exits non-zero and the heartbeat lists the
  failed targets. An empty `BACKUP_TARGETS` is a configuration error, not a successful run.
- Logs never contain raw client errors (libpq and mysql can echo parts of a connection string);
  a failure is reported as a short category such as `permission denied` or `connection failed`.

## Backup signatures

age only keeps a dump secret: `AGE_RECIPIENT` is a public key, so anyone who can write to the bucket
(an R2 token, the Cloudflare account) could encrypt a forged dump and manifest and put them there.
So each backup also gets a signed checksum list next to it:

- `<stem>.sums`: the object name (`<target>/<stamp>.<ext>.age`), its manifest's name and the SHA-256
  of both encrypted files.
- `<stem>.sums.sig`: an SSH signature (`ssh-keygen -Y sign`, namespace `platform-db-backup`) over it,
  made with `BACKUP_SIGNING_KEY`.

Upload order is dump, `.sums`, `.sums.sig`, manifest (still last). Weekly and monthly copies get
the same files. If signing fails, the dump is still uploaded (unsigned) and the target fails, so
the heartbeat alerts.

`restore.sh` and `restore-drill.sh` check them when **`BACKUP_SIGNER_PUBKEY`** is set (the public
key line, `ssh-ed25519 AAAA...`): the signature must be valid for that key, the list must name
exactly this object, and the hashes must match, **before** anything is decrypted or parsed.
Otherwise the restore stops (exit 3) and the drill fails that target. Without
`BACKUP_SIGNER_PUBKEY` they still run, with a warning, so backups made before signing was turned
on can be restored on purpose.

What it protects against: someone who can write to the bucket but does not hold the signing key.
It does not protect against someone who controls a backup service itself (that service holds the
key). See `docs/runbook.md` "Backup signing key" for set-up and rotation.

## Restore

```bash
# AGE_IDENTITY from Infisical /db-backup, written to a 0600 temp file;
# BACKUP_SIGNER_PUBKEY from Infisical /db-backup (public, see "Backup signatures")
AGE_IDENTITY_FILE=/tmp/age-key.txt BACKUP_BUCKET=db-backups BACKUP_SIGNER_PUBKEY="ssh-ed25519 AAAA..." \
  scripts/restore.sh daily/habits/2026-10-18T0200.dump.age "$SCRATCH_DATABASE_URL"
```

`restore.sh` renders the archive to SQL first (a damaged file fails before the target changes),
then applies it in one transaction that stops on the first error. It works against PostgreSQL 16
and newer. A MySQL dump is applied with the client's `--sandbox` and `--local-infile=0`, so
client commands in a dump (`\! cmd`, `source`, `tee`, `LOAD DATA LOCAL`) cannot reach the restore
host.

Always restore into a scratch database (for example a Neon branch) first and check it. Restoring
over production needs a written restore decision. See `docs/runbook.md`.

For the monthly drill, `DRILL_EXPECTED_TARGETS` lists backup aliases independently of the
bucket. The [runbook](docs/runbook.md#restore-drill-monthly-automated-since-2026-11-18-the-restore-drill-heartbeat-alerts-after-35-days)
describes coverage and the [hosted staging acceptance checks](docs/runbook.md#hosted-staging-acceptance-for-database-recovery).

## Known limits (accepted, fail-safe)

These can only make a **restore drill report a failure for a good backup**; none can lose,
corrupt or leak a backup, and none occurs in the current databases (all drills pass).

- **MySQL trigger/routine text.** The manifest skips `DELIMITER ;;` … `DELIMITER ;` blocks. A
  trigger whose string literal contains a line that is exactly `DELIMITER ;`, or a dump section
  marker, could still be miscounted.
- **MySQL `ALTER DATABASE` in routine output.** When a stored program's collation differs from
  the database's, mysqldump emits `ALTER DATABASE <original name>`, which a scratch restore under
  another name cannot run.
- **Role names containing a newline** in row-level security policies are joined with a space by
  the role parser, so the drill would create the wrong role.

If a drill ever fails for one of these reasons, restore that target by hand on an isolated
server under its original name (see `docs/runbook.md`).
