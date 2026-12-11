"""Exercise target selection and heartbeat reporting through the actual drill scripts."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "restore-drill-local.sh"


class RestoreDrillTargetsTests(unittest.TestCase):
    def run_drill(
        self, listing="present/\n", expected="", explicit="", listing_status="0",
        manifest="2026-12-02T030000-1234.dump.manifest.tsv.age", manifest_listing_status="0",
        max_age_hours="36", backup_tz="Asia/Bangkok", drill_tz="", extra_env=None,
    ):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixtures = {
                "find": 'printf "%s\n" "$FIXTURE_BIN"',
                "initdb": 'touch "${0%/*}/started"',
                "pg_ctl": "exit 0",
                "date": '''if [ "$#" -eq 1 ] && [ "$1" = "+%s" ]; then
  exec /usr/bin/date -d '2026-12-02 03:00:00 UTC' +%s
fi
exec /usr/bin/date "$@"''',
                "rclone": '''case "$1:$2" in
  lsf:--dirs-only) printf '%s' "$FIXTURE_LISTING"; exit "$FIXTURE_LISTING_STATUS" ;;
  lsf:--files-only)
    if [ "$3" = "r2:fixture/daily/present/" ]; then
      printf '%s\n' "$FIXTURE_MANIFEST"
      exit "$FIXTURE_MANIFEST_LISTING_STATUS"
    fi ;;
  copyto:--s3-no-check-bucket)
    case "$3" in
      *.manifest.tsv.age) printf 'public.sample\t1\n' >"$4" ;;
      *.dump.age) printf 'synthetic archive\n' >"$4" ;;
      *) exit 1 ;;
    esac ;;
  *) exit 1 ;;
esac''',
                "age": 'cp -- "$6" "$5"',
                "pg_restore": '''for argument; do
  case "$argument" in --file=*) : >"${argument#--file=}" ;; esac
done''',
                "psql": '''for argument; do
  case "$argument" in --no-align) printf 'public.sample\t1\n' ;; esac
done''',
                "curl": '''while [ "$#" -gt 0 ]; do
  if [ "$1" = "--data" ]; then printf '%s' "$2" >"$FIXTURE_BIN/heartbeat"; exit 0; fi
  shift
done
exit 1''',
            }
            for name, command in fixtures.items():
                path = root / name
                path.write_text("#!/bin/bash\n" + command + "\n", encoding="utf-8")
                path.chmod(0o700)
            result = subprocess.run(
                ["bash", str(SCRIPT)],
                env={
                    "PATH": f"{root}{os.pathsep}/usr/bin:/bin",
                    "TMPDIR": str(root),
                    "FIXTURE_BIN": str(root),
                    "FIXTURE_LISTING": listing,
                    "FIXTURE_LISTING_STATUS": listing_status,
                    "FIXTURE_MANIFEST": manifest,
                    "FIXTURE_MANIFEST_LISTING_STATUS": manifest_listing_status,
                    "BACKUP_BUCKET": "fixture",
                    "DRILL_EXPECTED_TARGETS": expected,
                    "DRILL_TARGETS": explicit,
                    "DRILL_MAX_BACKUP_AGE_HOURS": max_age_hours,
                    "DRILL_BACKUP_TZ": drill_tz,
                    "BACKUP_TZ": backup_tz,
                    "AGE_IDENTITY": "fixture-only-placeholder",
                    "HEARTBEAT_URL": "https://fixture.invalid/heartbeat",
                    **(extra_env or {}),
                },
                capture_output=True,
                text=True,
                timeout=15,
            )
            heartbeat = root / "heartbeat"
            return (
                result,
                json.loads(heartbeat.read_text(encoding="utf-8")) if heartbeat.exists() else {},
                (root / "started").exists(),
            )

    def test_absent_expected_prefix_fails_even_when_a_discovered_target_restores(self):
        result, heartbeat, started = self.run_drill(expected="missing present present")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertTrue(started)
        self.assertFalse(heartbeat["ok"])
        self.assertEqual(heartbeat["target_basis"], "expected-and-discovered")
        self.assertEqual(heartbeat["target_count"], 2)
        self.assertEqual(heartbeat["failed"], ["missing"])
        self.assertEqual([item["target"] for item in heartbeat["passed"]], ["present"])

    def test_explicit_drill_keeps_its_selected_subset(self):
        result, heartbeat, _ = self.run_drill(
            listing="", expected="missing", explicit="present"
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(heartbeat["ok"])
        self.assertEqual(heartbeat["target_basis"], "explicit")
        self.assertEqual(heartbeat["target_count"], 1)

    def test_discovery_without_an_expected_inventory_labels_the_scope(self):
        result, heartbeat, _ = self.run_drill()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(heartbeat["target_basis"], "discovered")
        self.assertEqual(heartbeat["target_count"], 1)

    def test_empty_bucket_reports_the_configured_target_missing(self):
        result, heartbeat, _ = self.run_drill(listing="", expected="missing")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(heartbeat["failed"], ["missing"])
        self.assertEqual(heartbeat["target_count"], 1)

    def test_unavailable_bucket_fails_before_starting_postgres(self):
        result, heartbeat, started = self.run_drill(listing_status="1")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(heartbeat["failed"], ["target-discovery"])
        self.assertFalse(started)

    def test_invalid_expected_target_fails_before_starting_postgres(self):
        result, heartbeat, started = self.run_drill(expected="nested/target")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(heartbeat["failed"], ["target-configuration"])
        self.assertFalse(started)

    def test_stale_backup_is_restored_but_fails_the_freshness_gate(self):
        result, heartbeat, _ = self.run_drill(manifest="2026-11-30T180000-abcd.dump.manifest.tsv.age")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertFalse(heartbeat["ok"])
        self.assertEqual(heartbeat["failed"], ["present"])
        self.assertEqual(heartbeat["passed"], [])
        self.assertEqual(heartbeat["stale"], [{"target": "present", "backup_age_seconds": 40 * 3600}])
        self.assertEqual(heartbeat["backup_age_limit_seconds"], 36 * 3600)
        self.assertIn("rows match the manifest", result.stdout)

    def test_weekly_target_uses_its_own_age_limit(self):
        # backup.sh dumps a BACKUP_DAYS_<NAME>=7 target on Sundays only: six days old is current.
        weekly = "2026-11-26T100000-abcd.dump.manifest.tsv.age"
        result, heartbeat, _ = self.run_drill(
            manifest=weekly, extra_env={"DRILL_MAX_BACKUP_AGE_HOURS_PRESENT": "192"},
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(heartbeat["stale"], [])
        self.assertEqual(heartbeat["passed"][0]["backup_age_seconds"], 6 * 24 * 3600)
        self.assertEqual(heartbeat["backup_age_limit_seconds"], 36 * 3600)
        result, heartbeat, _ = self.run_drill(manifest=weekly)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(heartbeat["stale"], [{"target": "present", "backup_age_seconds": 6 * 24 * 3600}])

    def test_invalid_per_target_age_limit_fails_only_that_target(self):
        result, heartbeat, _ = self.run_drill(extra_env={"DRILL_MAX_BACKUP_AGE_HOURS_PRESENT": "weekly"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(heartbeat["failed"], ["present"])
        self.assertIn("DRILL_MAX_BACKUP_AGE_HOURS_PRESENT must be", result.stdout)
        self.assertNotIn("rows match the manifest", result.stdout)

    def test_legacy_minute_stamp_is_accepted_at_the_limit(self):
        result, heartbeat, _ = self.run_drill(
            manifest="2026-12-01T1500.dump.manifest.tsv.age", max_age_hours="012", drill_tz="UTC",
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(heartbeat["passed"][0]["backup_age_seconds"], 12 * 3600)
        self.assertEqual(heartbeat["stale"], [])

    def test_future_or_invalid_manifest_timestamp_fails(self):
        for stamp in ("2026-12-02T100100-abcd", "2026-02-30T020000-abcd"):
            with self.subTest(stamp=stamp):
                result, heartbeat, _ = self.run_drill(manifest=f"{stamp}.dump.manifest.tsv.age")
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertEqual(heartbeat["failed"], ["present"])
                self.assertEqual(heartbeat["passed"], [])
                self.assertNotIn("rows match the manifest", result.stdout)

    def test_error_listing_one_target_rejects_even_partial_manifest_output(self):
        result, heartbeat, _ = self.run_drill(manifest_listing_status="1")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(heartbeat["failed"], ["present"])
        self.assertEqual(heartbeat["passed"], [])
        self.assertIn("could not list daily backups", result.stdout)

    def test_invalid_freshness_configuration_exits_with_config_error(self):
        for override, message in (
            ({"max_age_hours": "0"}, "DRILL_MAX_BACKUP_AGE_HOURS"),
            ({"drill_tz": "Invalid/Timezone"}, "timezone"),
        ):
            with self.subTest(override=override):
                result, heartbeat, _ = self.run_drill(**override)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn(message, result.stdout)
                self.assertEqual(heartbeat, {})


if __name__ == "__main__":
    unittest.main()
