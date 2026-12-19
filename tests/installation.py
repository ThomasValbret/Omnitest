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

    def installer(self, *arguments, ok=True, source=REPOSITORY):
        return self.run_command([
            "bash", source / "install.sh", "--prefix", self.prefix,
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
        guide = (REPOSITORY / "AGENTS.md").read_text()
        unused = self.base / "unused-state"
        result = self.run_command([self.command, "--state", unused, "--guide"], cwd=self.base)
        self.assertEqual(result.stdout, guide)
        self.assertFalse(unused.exists())
        self.assertEqual(json.loads(self.cli("--guide", "--json").stdout)["guide"], guide)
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

    def test_update_tracks_upstream_without_reinstalling_or_losing_local_changes(self):
        remote = self.base / "upstream"
        checkout = self.base / "source checkout"

        def git(repo, *args):
            return self.run_command(["git", "-C", repo, *args]).stdout.strip()

        def update(*args, ok=True, **extra_env):
            return self.run_command([self.command, "--state", self.state, "update", *args],
                                    cwd=remote, ok=ok, env={**self.env, **extra_env})

        def snapshot():
            return {p.relative_to(self.state): p.read_bytes()
                    for p in self.state.rglob("*") if p.is_file()}

        # A local remote and an unrelated current directory exercise Git and the
        # installed symlink without contacting GitHub or changing this checkout.
        shutil.copytree(REPOSITORY / "src", remote / "src")
        for item in ("install.sh", "config.nims", "omnitest.nimble", ".gitignore", "AGENTS.md"):
            shutil.copyfile(REPOSITORY / item, remote / item)
        git(remote, "init", "-b", "stable")
        git(remote, "config", "user.name", "Omnitest update fixture")
        git(remote, "config", "user.email", "fixture@localhost")
        git(remote, "add", ".")
        git(remote, "commit", "-m", "Original")
        git(self.base, "clone", "-o", "upstream", remote, checkout)
        git(checkout, "branch", "-m", "local")
        self.project("first")
        self.installer(source=checkout)
        self.cli("set", "suffixes", "custom,work")
        self.project("undiscovered")
        before = snapshot()
        original = git(checkout, "rev-parse", "HEAD")
        original_inode = self.binary.stat().st_ino
        version = self.cli("--version").stdout.strip().split()[1]
        module = remote / "src/omnitest/common.nim"
        module.write_text(module.read_text().replace(f'"{version}"', f'"{version}-updated"'))
        git(remote, "commit", "-am", "New version")
        target = git(remote, "rev-parse", "HEAD")

        check = json.loads(update("--check", "--json").stdout)
        self.assertEqual((check["status"], check["target"]), ("available", target))
        self.assertEqual(git(checkout, "rev-parse", "HEAD"), original)
        self.assertEqual(self.binary.stat().st_ino, original_inode)
        dirty = checkout / "config.nims"
        previous = dirty.read_bytes()
        dirty.write_bytes(previous + b"# local change\n")
        refused = update(ok=False)
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("Modifications locales", refused.stderr)
        self.assertEqual(dirty.read_bytes(), previous + b"# local change\n")
        dirty.write_bytes(previous)
        self.assertEqual(git(checkout, "rev-parse", "HEAD"), original)

        with self.binary.open("rb") as old:
            result = json.loads(update("--json").stdout)
            self.assertEqual(result["status"], "updated")
            self.assertNotEqual(self.binary.stat().st_ino, os.fstat(old.fileno()).st_ino)
        self.assertEqual(git(checkout, "rev-parse", "HEAD"), target)
        self.assertEqual(git(checkout, "branch", "--show-current"), "local")
        self.assertEqual(self.command.resolve(), self.binary)
        self.assertTrue(self.command.is_symlink())
        self.assertEqual(snapshot(), before)
        new_version = f"omnitest {version}-updated"
        self.assertEqual(self.cli("--version").stdout.strip(), new_version)
        updated_inode = self.binary.stat().st_ino
        noop = json.loads(update("--json", NIM="/does/not/exist").stdout)
        self.assertEqual(noop["status"], "up_to_date")
        self.assertEqual(self.binary.stat().st_ino, updated_inode)

        module.write_text('{.error: "simulated build failure".}\n')
        git(remote, "commit", "-am", "Broken build")
        failed = update(ok=False)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn("Compilation Nim", failed.stderr)
        self.assertEqual(git(checkout, "rev-parse", "HEAD"), target)
        self.assertEqual(self.binary.stat().st_ino, updated_inode)
        self.assertEqual(self.cli("--version").stdout.strip(), new_version)
        self.assertEqual(snapshot(), before)
        self.assertFalse(list(self.binary.parent.glob(".omnitest-update-*")))

        # If the user pulled sources independently the executable may still
        # need a rebuild, even when both branches now point at the same commit.
        git(checkout, "merge", "--ff-only", "upstream/stable")
        self.assertEqual(json.loads(update("--check", "--json").stdout)["status"], "available")
        missing = update(ok=False, NIM="/does/not/exist")
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn("Nim introuvable", missing.stderr)
        git(checkout, "-c", "user.name=Tester", "-c", "user.email=test@localhost",
            "commit", "--allow-empty", "-m", "Local commit")
        local = git(checkout, "rev-parse", "HEAD")
        git(remote, "commit", "--allow-empty", "-m", "Different remote commit")
        divergent = update(ok=False)
        self.assertNotEqual(divergent.returncode, 0)
        self.assertIn("Avance rapide impossible", divergent.stderr)
        self.assertEqual(git(checkout, "rev-parse", "HEAD"), local)
        git(checkout, "checkout", "--detach")
        detached = update(ok=False)
        self.assertNotEqual(detached.returncode, 0)
        self.assertIn("HEAD détachée", detached.stderr)
        self.assertEqual(self.binary.stat().st_ino, updated_inode)
        self.assertEqual(snapshot(), before)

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
