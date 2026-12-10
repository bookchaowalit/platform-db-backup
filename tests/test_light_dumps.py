"""Light dumps (backup.sh BACKUP_SKIP_DATA_<NAME>): which tables, which runs, and the manifest."""

import tempfile
import unittest
from pathlib import Path

from shell import bash


def tables(listing: str) -> tuple[int, list[str]]:
    result = bash('skip_data_tables "$1"', listing)
    return result.returncode, result.stdout.split()


def full(days: str, dow: str, dom: str) -> bool:
    return bash('backup_is_full "$1" "$2" "$3"', days, dow, dom).returncode == 0


class SkipDataTablesTests(unittest.TestCase):
    def test_schema_qualified_names_separated_by_spaces_or_commas(self) -> None:
        self.assertEqual(tables("public.store_versions"), (0, ["public.store_versions"]))
        self.assertEqual(tables("public.a, app.b_2"), (0, ["public.a", "app.b_2"]))
        self.assertEqual(tables(""), (0, []))

    def test_anything_else_fails_the_target(self) -> None:
        # Unqualified, upper case, wildcards, quoting or shell text: never passed to pg_dump.
        for listing in ("store_versions", "Public.store_versions", "public.*", "public.store_*",
                        '"public"."x"', "public.x;drop", "a.b.c", "public.x y"):
            with self.subTest(listing=listing):
                self.assertEqual(tables(listing)[0], 2)


class BackupIsFullTests(unittest.TestCase):
    def test_sunday_only_target_is_full_in_the_first_week(self) -> None:
        for dom in ("01", "04", "07"):
            with self.subTest(dom=dom):
                self.assertTrue(full("7", "7", dom))
        for dom in ("08", "15", "31"):
            with self.subTest(dom=dom):
                self.assertFalse(full("7", "7", dom))

    def test_nightly_target_is_full_on_the_first(self) -> None:
        self.assertTrue(full("", "3", "01"))
        self.assertFalse(full("", "7", "02"))


class ZeroManifestCountsTests(unittest.TestCase):
    def run_on(self, manifest: str, *names: str) -> tuple[int, str]:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "manifest.tsv"
            path.write_text(manifest, encoding="utf-8")
            code = bash('zero_manifest_counts "$@"', str(path), *names).returncode
            return code, path.read_text(encoding="utf-8")

    def test_left_out_tables_count_zero_and_the_rest_stay(self) -> None:
        manifest = ("public.store_documents\t2746\npublic.store_outbox\t1681\n"
                    "public.store_versions\t4437\n")
        code, text = self.run_on(manifest, "public.store_versions")
        self.assertEqual(code, 0)
        self.assertEqual(text, "public.store_documents\t2746\npublic.store_outbox\t1681\n"
                               "public.store_versions\t0\n")

    def test_a_name_that_matches_no_table_is_an_error(self) -> None:
        manifest = "public.store_versions\t4437\n"
        code, text = self.run_on(manifest, "public.store_version")
        self.assertEqual(code, 3)
        self.assertEqual(text, manifest)

    def test_no_partial_name_match(self) -> None:
        code, _ = self.run_on("public.store_versions_old\t5\n", "public.store_versions")
        self.assertEqual(code, 3)


if __name__ == "__main__":
    unittest.main()
