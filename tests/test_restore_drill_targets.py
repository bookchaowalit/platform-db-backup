"""Exercise target selection and heartbeat reporting through the actual drill scripts."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "restore-drill-local.sh"


class RestoreDrillTargetsTests(unittest.TestCase):
    def run_drill(self, listing="present/\n", expected="", explicit="", listing_status="0"):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixtures = {
                "find": 'printf "%s\n" "$FIXTURE_BIN"',
                "initdb": 'touch "${0%/*}/started"',
                "pg_ctl": "exit 0",
                "rclone": '''case "$1:$2" in
  lsf:--dirs-only) printf '%s' "$FIXTURE_LISTING"; exit "$FIXTURE_LISTING_STATUS" ;;
  lsf:--files-only)
    if [ "$3" = "r2:fixture/daily/present/" ]; then
      printf '2026-12-02T030000-1234.dump.manifest.tsv.age\n'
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
                    "FIXTURE_BIN": str(root),
                    "FIXTURE_LISTING": listing,
                    "FIXTURE_LISTING_STATUS": listing_status,
                    "BACKUP_BUCKET": "fixture",
                    "DRILL_EXPECTED_TARGETS": expected,
                    "DRILL_TARGETS": explicit,
                    "AGE_IDENTITY": "fixture-only-placeholder",
                    "HEARTBEAT_URL": "https://fixture.invalid/heartbeat",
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


if __name__ == "__main__":
    unittest.main()
