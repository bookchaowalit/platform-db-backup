"""Restore safety: signed checksum lists (a bucket writer cannot substitute a backup) and the
MySQL client sandbox (dump content cannot run commands on the restore host)."""

import gzip
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from shell import LIB, bash

ROOT = LIB.parents[1]
HAVE_SSH_KEYGEN = shutil.which("ssh-keygen") is not None
NAME = "shop/2026-12-10T020000-ab12.sql.gz.age"
MANIFEST = "shop/2026-12-10T020000-ab12.sql.gz.manifest.tsv.age"


def make_key(directory: Path, name: str = "signing") -> tuple[Path, str]:
    key = directory / name
    subprocess.run(
        ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "test", "-f", str(key)],
        check=True,
        capture_output=True,
    )
    return key, (directory / f"{name}.pub").read_text(encoding="utf-8").strip()


def sign(key: Path, sums: Path, dump: Path, manifest: Path, name: str = NAME) -> None:
    result = bash(
        'write_backup_sums "$1" "$2" "$3" "$4" >"$5" && sign_backup_sums "$6" "$5"',
        name, str(dump), name.removesuffix(".age") + ".manifest.tsv.age", str(manifest), str(sums), str(key),
    )
    assert result.returncode == 0, result.stderr


def verify(pubkey: str, sums: Path, dump: Path, manifest: Path | None, name: str = NAME) -> bool:
    args = [pubkey, str(sums), str(sums) + ".sig", name, str(dump)] + ([str(manifest)] if manifest else [])
    return bash('verify_backup_sums "$@"', *args).returncode == 0


@unittest.skipUnless(HAVE_SSH_KEYGEN, "ssh-keygen is required")
class SignedSumsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.key, self.pub = make_key(self.tmp)
        self.dump = self.tmp / "dump.age"
        self.dump.write_bytes(b"encrypted dump")
        self.manifest = self.tmp / "manifest.age"
        self.manifest.write_bytes(b"encrypted manifest")
        self.sums = self.tmp / "backup.sums"
        sign(self.key, self.sums, self.dump, self.manifest)

    def test_signed_backup_verifies(self) -> None:
        self.assertTrue(verify(self.pub, self.sums, self.dump, self.manifest))
        self.assertTrue(verify(self.pub, self.sums, self.dump, None))

    def test_substituted_dump_or_manifest_is_refused(self) -> None:
        self.dump.write_bytes(b"forged dump")
        self.assertFalse(verify(self.pub, self.sums, self.dump, None))
        self.dump.write_bytes(b"encrypted dump")
        self.manifest.write_bytes(b"forged manifest")
        self.assertFalse(verify(self.pub, self.sums, self.dump, self.manifest))

    def test_list_signed_by_another_key_is_refused(self) -> None:
        other_key, _ = make_key(self.tmp, "attacker")
        sign(other_key, self.sums, self.dump, self.manifest)
        self.assertFalse(verify(self.pub, self.sums, self.dump, self.manifest))

    def test_edited_list_is_refused(self) -> None:
        text = self.sums.read_text(encoding="utf-8")
        self.sums.write_text(text.replace("shop/", "shop2/"), encoding="utf-8")
        self.assertFalse(verify(self.pub, self.sums, self.dump, self.manifest))

    def test_valid_backup_moved_to_another_object_or_target_is_refused(self) -> None:
        self.assertFalse(verify(self.pub, self.sums, self.dump, self.manifest, "billing/2026-12-10T020000-ab12.sql.gz.age"))
        self.assertFalse(verify(self.pub, self.sums, self.dump, self.manifest, "shop/2026-12-11T020000-ffff.sql.gz.age"))

    def test_missing_signature_or_bad_public_key_is_refused(self) -> None:
        self.assertFalse(verify("ssh-rsa AAAAB3Nza", self.sums, self.dump, self.manifest))
        self.assertFalse(verify("", self.sums, self.dump, self.manifest))
        Path(str(self.sums) + ".sig").unlink()
        self.assertFalse(verify(self.pub, self.sums, self.dump, self.manifest))


@unittest.skipUnless(HAVE_SSH_KEYGEN, "ssh-keygen is required")
class RestoreScriptTests(unittest.TestCase):
    """Runs scripts/restore.sh with stand-ins for rclone (a local folder), age (copy) and mysql
    (records its arguments), so no bucket, key or database is touched."""

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        stubs = {
            "rclone": '[ "$1" = copyto ] || exit 9; shift; [ "$1" = --s3-no-check-bucket ] && shift\n'
            'cp "$FAKE_R2/${1#r2:}" "$2"\n',
            "age": 'cp "$6" "$5"\n',
            "mysql": 'printf "%s\\n" "$@" >"$FAKE_MYSQL_ARGS"; cat >"$FAKE_MYSQL_INPUT"\n',
        }
        for name, body in stubs.items():
            path = self.bin / name
            path.write_text("#!/bin/sh\n" + body, encoding="utf-8")
            path.chmod(0o755)
        self.r2 = self.tmp / "r2"
        self.prefix = self.r2 / "db-backups" / "daily"
        (self.prefix / "shop").mkdir(parents=True)
        self.dump = self.prefix / NAME
        self.dump.write_bytes(gzip.compress(b"INSERT INTO t VALUES (1);\n"))
        self.manifest = self.prefix / MANIFEST
        self.manifest.write_bytes(b"t\t1\n")
        self.key, self.pub = make_key(self.tmp)
        self.sums = self.prefix / NAME.replace(".age", ".sums")
        self.identity = self.tmp / "identity"
        self.identity.write_text("not a real key\n", encoding="utf-8")

    def restore(self, pubkey: str | None) -> subprocess.CompletedProcess[str]:
        env = {
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "FAKE_R2": str(self.r2),
            "FAKE_MYSQL_ARGS": str(self.tmp / "mysql.args"),
            "FAKE_MYSQL_INPUT": str(self.tmp / "mysql.input"),
            "AGE_IDENTITY_FILE": str(self.identity),
            "BACKUP_BUCKET": "db-backups",
        }
        if pubkey is not None:
            env["BACKUP_SIGNER_PUBKEY"] = pubkey
        return subprocess.run(
            ["bash", str(ROOT / "scripts" / "restore.sh"), f"daily/{NAME}", "mysql://u:pw@db.example:3306/shop"],
            env=env, capture_output=True, text=True, check=False,
        )

    def mysql_ran(self) -> bool:
        return (self.tmp / "mysql.args").exists()

    def test_mysql_restore_runs_the_client_in_sandbox_mode_without_local_infile(self) -> None:
        sign(self.key, self.sums, self.dump, self.manifest)
        result = self.restore(self.pub)
        self.assertEqual(result.returncode, 0, result.stderr)
        args = (self.tmp / "mysql.args").read_text(encoding="utf-8").split("\n")
        self.assertIn("--sandbox", args)
        self.assertIn("--local-infile=0", args)
        self.assertEqual((self.tmp / "mysql.input").read_bytes(), b"INSERT INTO t VALUES (1);\n")

    def test_substituted_dump_is_refused_before_it_reaches_the_client(self) -> None:
        sign(self.key, self.sums, self.dump, self.manifest)
        self.dump.write_bytes(gzip.compress(b"\\! touch /tmp/pwned\n"))
        result = self.restore(self.pub)
        self.assertEqual(result.returncode, 3)
        self.assertIn("signature check failed", result.stderr)
        self.assertFalse(self.mysql_ran())

    def test_unsigned_backup_is_refused_when_a_signer_is_configured(self) -> None:
        result = self.restore(self.pub)
        self.assertEqual(result.returncode, 3)
        self.assertFalse(self.mysql_ran())

    def test_without_a_signer_the_restore_warns_and_proceeds(self) -> None:
        result = self.restore(None)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("BACKUP_SIGNER_PUBKEY is not set", result.stderr)
        self.assertTrue(self.mysql_ran())


class DrillUsesTheSameGuardsTests(unittest.TestCase):
    def test_drill_verifies_signatures_and_sandboxes_mysql(self) -> None:
        drill = (ROOT / "scripts" / "restore-drill.sh").read_text(encoding="utf-8")
        self.assertIn('verify_backup_object "$BACKUP_SIGNER_PUBKEY"', drill)
        self.assertIn('mysql_apply_dump "$work/backup"', drill)
        self.assertNotIn('| mysql_admin "$scratch_db"', drill)


if __name__ == "__main__":
    unittest.main()
