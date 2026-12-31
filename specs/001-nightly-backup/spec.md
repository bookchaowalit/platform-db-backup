# Nightly backup and restore: acceptance criteria

Written on 2026-12-31 from the scripts and their tests. It records what the jobs do today; it adds no requirement.

| # | Acceptance criterion | Proof |
|---|---|---|
| AC-01 | Given several targets, when one fails, then the others are still backed up, the run exits non-zero and the heartbeat names the failed one | `scripts/backup.sh` (target loop); watched live by the `db-backup` heartbeat |
| AC-02 | Given a client error, when it is logged, then the log holds a short category and never the error text or a connection string | `tests/test_dump_errors.py` |
| AC-03 | Given a dump, when its row counts are missing or malformed, then the manifest is refused | `tests/test_manifest.py` |
| AC-04 | Given a target with chosen weekdays, when the day is not listed, then it is skipped; a malformed list is an error, not a skip | `tests/test_schedule.py` |
| AC-05 | Given tables left out of a light dump, when one names no table, then the target fails; the monthly copy is always full | `tests/test_light_dumps.py` |
| AC-06 | Given a signer is configured, when a dump or manifest was replaced, moved, edited or not signed, then the restore refuses it | `tests/test_restore_safety.py` |
| AC-07 | Given the restore drill, when an expected target is missing or its newest backup is too old, then the drill fails even if the others restore | `tests/test_restore_drill_targets.py` |
| AC-08 | Given no configuration, when the image starts, then it stops with exit code 2 | `.github/workflows/ci.yml` "Smoke test (missing config fails fast)" |

## Not covered by CI

- A real dump to R2 and a real restore. The nightly heartbeat and the monthly `restore-drill` run prove those; read the latest result before relying on a backup.
- AC-01 has no unit test of the whole loop.
- Without a configured signer a restore only warns that the backup is not verified.
