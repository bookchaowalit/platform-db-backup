# Nightly backup and restore: acceptance criteria

Written on 2026-12-31 from the scripts and their tests. It records what the jobs do today; it adds no requirement.

| # | Acceptance criterion | Proof |
|---|---|---|
| AC-01 | Given several targets, when one fails, then the others are still backed up, the run exits non-zero and the heartbeat, when it is configured and answers, names the failed one | `scripts/backup.sh` (target loop); watched live by the `db-backup` heartbeat |
| AC-02 | Given a dump that fails, when the backup job logs it, then the log holds a short category instead of the database client's error text or a connection string | `tests/test_dump_errors.py` |
| AC-03 | Given a dump, when a row count in its manifest is malformed or the file is missing, then the manifest is refused (an empty manifest is accepted) | `tests/test_manifest.py` |
| AC-04 | Given a target with chosen weekdays, when the day is not listed, then it is skipped; a list with anything but 1-7 is an error, not a skip | `tests/test_schedule.py` |
| AC-05 | Given tables left out of a light dump, when one names no table, then the target fails; the monthly copy is always full | `tests/test_light_dumps.py` |
| AC-06 | Given a signer is configured, when a dump was replaced, edited, not signed or moved to another object or target, then the restore refuses it; the drill checks the manifest too | `tests/test_restore_safety.py` |
| AC-07 | Given a restore drill without an explicit `DRILL_TARGETS` list, when an expected target is missing or its newest backup is too old, then the drill fails even if the others restore | `tests/test_restore_drill_targets.py` |
| AC-08 | Given no configuration, when the image starts, then it stops with exit code 2 | `.github/workflows/ci.yml` "Smoke test (missing config fails fast)" |

## Not covered by CI

- A real dump to R2 and a real restore. Read the latest nightly and `restore-drill` heartbeats, with their counts: a night when every target was skipped also reports `ok`.
- AC-01 has no unit test of the whole loop.
- Upload errors and manual restores can print the tool's own messages; AC-02 covers dumps only.
- The signature does not cover the retention tier (daily, weekly, monthly).
- Without a configured signer a restore only warns and goes on.
