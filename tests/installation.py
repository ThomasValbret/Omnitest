#!/usr/bin/env python3
"""Install the real Nim build into disposable directories; no service or network.

Usage: python3 tests/installation.py [path-to-nim] [unittest arguments]
The caller's HOME is never changed. --state and --bin-dir isolate every write.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest


REPOSITORY = Path(__file__).resolve().parents[1]
NIM = (sys.argv[1] if len(sys.argv) > 1 else
       os.environ.get("OMNITEST_TEST_NIM") or os.environ.get("NIM") or shutil.which("nim"))
TEST_ARGUMENTS = sys.argv[2:]


class Installation(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="omnitest-install-")
        self.base = Path(self.temporary.name)
        self.prefix = self.base / "installed program" / "Omnitest"
        self.work = self.base / "work"
        self.bin_dir = self.base / "command directory"
        self.state = self.base / "state"
        self.binary = self.prefix / "bin" / "omnitest"
        self.command = self.bin_dir / "omnitest"
        self.env = os.environ.copy()
        self.env.pop("OMNITEST_HOME", None)
        self.env["PYTHONDONTWRITEBYTECODE"] = "1"
        for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"):
            self.env.pop(key, None)

    def tearDown(self):
        self.temporary.cleanup()

    def run_command(self, command, *, env=None, ok=True, cwd=None, timeout=180):
        result = subprocess.run(list(map(str, command)), cwd=cwd or REPOSITORY,
                                env=env or self.env, capture_output=True,
                                text=True, timeout=timeout)
        if ok:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def installer(self, *arguments, ok=True):
        return self.run_command([
            "bash", REPOSITORY / "install.sh", "--prefix", self.prefix,
            "--work-root", self.work, "--bin-dir", self.bin_dir,
            "--state", self.state, "--nim", NIM, *arguments,
        ], ok=ok, cwd=self.base)

    def cli(self, *arguments, env=None):
        return self.run_command([self.command, "--state", self.state, *arguments], env=env)

    def project(self, name):
        path = self.work / (name + "work") / "repository"
        path.mkdir(parents=True)
        manifest = {"schema_version": 1, "name": name,
                    "environment": {"required": ["API_TOKEN"],
                                    "map": {"API_TOKEN": "OMNITEST_INSTALL_FIXTURE_TOKEN"}},
                    "tests": [{"id": "never-run-by-installer",
                               "argv": [sys.executable, "-c", "raise SystemExit(99)"]}]}
        (path / ".omnitest.json").write_text(json.dumps(manifest))
        for arguments in (["init", "-b", "main"],
                          ["config", "user.name", "Omnitest install fixture"],
                          ["config", "user.email", "fixture@localhost"],
                          ["add", "."], ["commit", "-m", "Fixture"]):
            self.run_command(["git", "-C", path, *arguments])
        return path

    def test_real_install_and_atomic_reinstall_preserve_state_and_discover_projects(self):
        first_project = self.project("first")
        first_install = self.installer()
        self.assertTrue(self.binary.is_file())
        self.assertTrue(os.access(self.binary, os.X_OK))
        self.assertTrue(self.command.is_symlink())
        self.assertEqual(self.command.resolve(), self.binary.resolve())
        self.assertTrue(self.cli("--version").stdout.startswith("omnitest "))
        self.assertIn("export PATH=", first_install.stdout)
        self.assertIn("export OMNITEST_HOME=", first_install.stdout)
        config = json.loads((self.state / "config.json").read_text())
        self.assertEqual(config["roots"], [str(self.work)])
        self.assertEqual(config["results_repository"], "https://github.com/ThomasValbret/Omnitest.git")
        self.assertEqual(config["results_branch"], "results")
        self.assertEqual(config["secrets_file"], "/home/work/.sec/.yek")
        projects = json.loads(self.cli("projects", "--json").stdout)
        self.assertEqual([(p["name"], p["path"]) for p in projects], [("first", str(first_project))])

        imported_env = {**self.env, "OMNITEST_INSTALL_FIXTURE_TOKEN": "installation-fixture-not-a-provider-key"}
        self.cli("env", "import", "first", "--declared", env=imported_env)
        profile = self.state / "profiles" / "first.json"
        profile_before = profile.read_bytes()
        self.assertEqual(profile.stat().st_mode & 0o777, 0o600)
        self.cli("setup", "--results-repo", "https://example.invalid/custom/results.git",
                 "--results-branch", "keep-results", "--interval", "37", "--secrets-file", "")
        custom_before = json.loads((self.state / "config.json").read_text())
        note = self.prefix / "personal-note.txt"
        note.write_text("Preserve unrelated installation contents.\n")
        second_project = self.project("second")

        # Keep the old executable open. Atomic replacement gives the new name a
        # new inode while this old handle remains intact for existing processes.
        with self.binary.open("rb") as old_binary:
            old_inode = os.fstat(old_binary.fileno()).st_ino
            old_magic = old_binary.read(4)
            self.installer()
            self.assertNotEqual(self.binary.stat().st_ino, old_inode)
            self.assertEqual(os.fstat(old_binary.fileno()).st_ino, old_inode)
            old_binary.seek(0)
            self.assertEqual(old_binary.read(4), old_magic)
        self.assertEqual(profile.read_bytes(), profile_before)
        self.assertEqual(json.loads((self.state / "config.json").read_text()), custom_before)
        self.assertEqual(note.read_text(), "Preserve unrelated installation contents.\n")
        after = json.loads(self.cli("projects", "--json").stdout)
        self.assertEqual({p["name"]: p["path"] for p in after},
                         {"first": str(first_project), "second": str(second_project)})
        self.assertEqual(next(p for p in after if p["name"] == "first"), projects[0])
        with sqlite3.connect(self.state / "state.sqlite3") as database:
            self.assertEqual(database.execute("SELECT COUNT(*) FROM runs").fetchone()[0], 0)
        self.assertFalse(list((self.prefix / "bin").glob(".omnitest-build.*")))
        self.assertFalse(list(self.bin_dir.glob(".omnitest-link.*")))
        self.assertEqual(self.command.resolve(), self.binary.resolve())

    def test_existing_directory_is_never_replaced_by_a_command(self):
        self.command.mkdir(parents=True)
        marker = self.command / "keep.txt"
        marker.write_text("user directory\n")
        rejected = self.installer(ok=False)
        self.assertNotEqual(rejected.returncode, 0)
        self.assertIn("Refusing to replace a directory", rejected.stderr)
        self.assertEqual(marker.read_text(), "user directory\n")
        self.assertFalse(self.binary.exists())
        self.assertFalse(self.state.exists())


if __name__ == "__main__":
    if not NIM:
        raise SystemExit("Nim is required: pass its path or set OMNITEST_TEST_NIM")
    unittest.main(argv=[sys.argv[0], *TEST_ARGUMENTS], verbosity=2)
