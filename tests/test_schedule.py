"""Per-target backup days (backup.sh BACKUP_DAYS_<NAME>) and per-target mirror freshness."""

import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

from shell import bash

MIRROR = Path(__file__).resolve().parents[1] / "mirror" / "db-backups-mirror.sh"


def due(days: str, today: str) -> int:
    return bash('backup_due_today "$1" "$2"', days, today).returncode


class BackupDueTodayTests(unittest.TestCase):
    def test_unset_or_blank_means_every_day(self) -> None:
        for days in ("", "  "):
            with self.subTest(days=days):
                self.assertEqual(due(days, "3"), 0)

    def test_only_the_listed_weekdays(self) -> None:
        self.assertEqual(due("7", "7"), 0)
        self.assertEqual(due("7", "1"), 1)
        self.assertEqual(due("1,4", "4"), 0)
        self.assertEqual(due("1 4", "5"), 1)

    def test_malformed_list_is_an_error_not_a_skip(self) -> None:
        for days in ("sun", "0", "8", "17", "7;1"):
            with self.subTest(days=days):
                self.assertEqual(due(days, "7"), 2)


def tiers(days: str, dow: str, dom: str) -> list[str]:
    result = bash('backup_tiers "$1" "$2" "$3"', days, dow, dom)
    assert result.returncode == 0, result.stderr
    return result.stdout.split()


class BackupTiersTests(unittest.TestCase):
    def test_nightly_target_keeps_sunday_and_the_first(self) -> None:
        self.assertEqual(tiers("", "3", "15"), [])
        self.assertEqual(tiers("", "7", "15"), ["weekly"])
        self.assertEqual(tiers("", "3", "01"), ["monthly"])
        self.assertEqual(tiers("", "7", "01"), ["weekly", "monthly"])

    def test_weekly_target_gets_a_monthly_copy_every_month(self) -> None:
        # A Sunday-only target never runs on the 1st in most months: its first run of the month
        # (always within days 1-7) is the monthly copy.
        for dom in ("01", "04", "07"):
            with self.subTest(dom=dom):
                self.assertEqual(tiers("7", "7", dom), ["weekly", "monthly"])
        for dom in ("08", "15", "31"):
            with self.subTest(dom=dom):
                self.assertEqual(tiers("7", "7", dom), ["weekly"])

    def test_other_weekday_target_still_gets_a_weekly_copy(self) -> None:
        self.assertEqual(tiers("3", "3", "20"), ["weekly"])


class MirrorFreshnessTests(unittest.TestCase):
    """Runs the mirror's freshness pick on a fake mirror tree, with rclone and curl stubbed out."""

    def run_mirror(self, fresh_lines: str | None, age_hours: float) -> str:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dest = root / "mirror"
            target = dest / "daily" / "knowledge"
            target.mkdir(parents=True)
            stem = target / "2026-12-06T020000-abcd.dump"
            manifest = Path(f"{stem}.manifest.tsv.age")
            dump = Path(f"{stem}.age")
            for f in (manifest, dump):
                f.write_text("x")
                old = time.time() - age_hours * 3600
                os.utime(f, (old, old))
            bin_dir = root / "bin"
            bin_dir.mkdir()
            # rclone: listing shows the one target; copy/check succeed. curl prints its body.
            (bin_dir / "rclone").write_text(
                '#!/bin/sh\ncase "$1" in lsf) case "$*" in *--dirs-only*) echo knowledge/;; *) echo daily/knowledge/x;; esac;; esac\nexit 0\n'
            )
            (bin_dir / "curl").write_text('#!/bin/sh\nfor a; do case "$prev" in --data) echo "$a";; esac; prev="$a"; done\n')
            for f in bin_dir.iterdir():
                f.chmod(0o755)
            env_file = root / "env"
            env_file.write_text("HEARTBEAT_URL=http://x\nHEARTBEAT_TOKEN=t\n")
            fresh = root / "fresh-hours"
            if fresh_lines is not None:
                fresh.write_text(fresh_lines)
            env = dict(
                os.environ,
                PATH=f"{bin_dir}:{os.environ['PATH']}",
                MIRROR_ENV_FILE=str(env_file),
                DEST=str(dest),
                FRESH_FILE=str(fresh),
                EXPECTED_FILE=str(root / "none"),
                RETIRED_FILE=str(root / "none2"),
            )
            out = subprocess.run(["bash", str(MIRROR)], env=env, capture_output=True, text=True, check=False)
            return out.stdout

    def test_default_limit_flags_a_three_day_old_dump(self) -> None:
        self.assertIn("stale:knowledge", self.run_mirror(None, 72))

    def test_per_target_limit_accepts_a_weekly_dump(self) -> None:
        self.assertNotIn("stale:knowledge", self.run_mirror("knowledge 192\n", 72))

    def test_per_target_limit_still_catches_a_missed_week(self) -> None:
        self.assertIn("stale:knowledge", self.run_mirror("knowledge 192\n", 200))

    def test_malformed_entry_falls_back_to_the_default(self) -> None:
        for line in ("knowledge 8d\n", "knowledge\n", "knowledge -5\n", "other 192\n"):
            with self.subTest(line=line):
                self.assertIn("stale:knowledge", self.run_mirror(line, 72))


if __name__ == "__main__":
    unittest.main()
