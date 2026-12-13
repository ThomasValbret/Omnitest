#!/usr/bin/env python3
"""Real Git fixtures for imperfect inventories; no real secret source is read."""
from __future__ import annotations

import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest


BINARY = Path(sys.argv[1] if len(sys.argv) > 1 else "bin/omnitest").resolve()
TEST_ARGUMENTS = sys.argv[2:]


class DiscoveryResilience(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="omnitest-discovery-resilience-")
        self.base = Path(self.temporary.name)
        self.work = self.base / "work"
        self.work.mkdir()
        self.state = self.base / "state"
        self.env = dict(os.environ, OMNITEST_HOME=str(self.state),
                        GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
                        GIT_CONFIG_COUNT="0", PYTHONDONTWRITEBYTECODE="1")
        for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "SUDO_UID",
                    "GIT_TEST_ASSUME_DIFFERENT_OWNER"):
            self.env.pop(key, None)
        self.cli("setup", "--root", self.work, "--secrets-file", "")

    def tearDown(self):
        self.temporary.cleanup()

    def cli(self, *arguments, code=0):
        result = subprocess.run([str(BINARY), *map(str, arguments)], env=self.env,
                                text=True, capture_output=True, timeout=30)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        self.assertNotIn("unhandled exception", result.stderr)
        return result

    def git(self, path, *arguments):
        result = subprocess.run(["git", "-C", str(path), *map(str, arguments)], env=self.env,
                                text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def repository(self, path, *, commit=True):
        path.mkdir(parents=True)
        self.git(path, "init", "-b", "main")
        self.git(path, "config", "user.name", "Omnitest discovery fixture")
        self.git(path, "config", "user.email", "fixture@localhost")
        if commit:
            (path / "README.md").write_text("Fixture contents must remain intact.\n")
            self.git(path, "add", "README.md")
            self.git(path, "commit", "-m", "Fixture")
        return path

    def projects(self):
        result = self.cli("projects", "--json")
        return json.loads(result.stdout), result

    def set_profile(self, name, profile):
        with sqlite3.connect(self.state / "state.sqlite3") as connection:
            raw, = connection.execute("SELECT document FROM projects WHERE name=?", (name,)).fetchone()
            record = json.loads(raw)
            record["profile"] = profile
            connection.execute("UPDATE projects SET document=? WHERE name=?", (json.dumps(record), name))

    def test_bad_worktree_and_config_remain_visible_without_hiding_other_checkouts(self):
        direct = self.repository(self.work / "NimAgentLibrary")
        nested = self.repository(self.work / "NimAgentLibraryWork/NimAgentLibrary")
        campaign = self.repository(self.work / "nimagent-campaign/repository")
        crawl = self.repository(self.work / "nimCrawl")
        configuration = crawl / ".git/config"
        original_config = configuration.read_bytes()
        sensitive = "DO_NOT_ECHO_GIT_METADATA_FIXTURE"
        configuration.write_text("[core\n" + sensitive + "\n")
        origin = self.repository(self.base / sensitive)
        broken = self.work / "old-campaign"
        self.git(origin, "worktree", "add", "--detach", broken, "HEAD")
        pointer = (broken / ".git").read_bytes()
        origin.rename(self.base / "moved-original-metadata")
        before = {path: self.git(path, "rev-parse", "HEAD") for path in (direct, nested, campaign)}

        records, output = self.projects()
        by_path = {Path(record["path"]): record for record in records}
        self.assertEqual(set(by_path), {direct, nested, campaign, crawl, broken})
        self.assertEqual(by_path[broken]["availability"]["status"], "broken_worktree")
        self.assertEqual(by_path[crawl]["availability"]["status"], "invalid_git")
        for path in (broken, crawl):
            self.assertFalse(by_path[path]["availability"]["runnable"])
            self.assertTrue(by_path[path]["availability"]["hint"])
        self.assertNotIn(sensitive, output.stdout + output.stderr)
        self.assertEqual((broken / ".git").read_bytes(), pointer)
        self.assertNotEqual(by_path[direct]["checkout_identity"], by_path[nested]["checkout_identity"])
        for path, sha in before.items():
            self.assertEqual(self.git(path, "rev-parse", "HEAD"), sha)
            self.assertEqual(self.git(path, "status", "--porcelain"), "")

        old_alias = by_path[crawl]["name"]
        configuration.write_bytes(original_config)
        repaired, _ = self.projects()
        fixed = next(record for record in repaired if record["name"] == old_alias)
        self.assertEqual(fixed["availability"]["status"], "ready")
        self.assertEqual(len(repaired), 5)

    def test_empty_detached_and_bare_repositories_are_referenced_with_precise_capabilities(self):
        empty = self.repository(self.work / "empty", commit=False)
        detached = self.repository(self.work / "detached")
        head = self.git(detached, "rev-parse", "HEAD")
        self.git(detached, "checkout", "--detach", head)
        bare = self.work / "archive.git"
        bare.mkdir()
        self.git(bare, "init", "--bare")
        records, _ = self.projects()
        by_path = {Path(record["path"]): record["availability"] for record in records}
        self.assertEqual(set(by_path), {empty, detached, bare})
        self.assertEqual(by_path[empty]["status"], "unborn")
        self.assertFalse(by_path[empty]["runnable"])
        self.assertEqual(by_path[empty]["head_sha"], "")
        self.assertEqual(by_path[detached]["status"], "detached")
        self.assertTrue(by_path[detached]["runnable"])
        self.assertFalse(by_path[detached]["syncable"])
        self.assertEqual(by_path[detached]["head_sha"], head)
        self.assertEqual(by_path[bare]["status"], "bare")
        self.assertFalse(by_path[bare]["runnable"])

    def test_move_retains_identity_alias_profile_and_missing_records(self):
        original = self.repository(self.work / "originalwork/repository")
        self.cli("register", original, "--name", "Personal")
        self.set_profile("Personal", "retained-profile")
        initial, _ = self.projects()
        identity = initial[0]["checkout_identity"]
        moved = self.work / "relocatedwork/repository"
        moved.parent.mkdir()
        original.rename(moved)
        records, _ = self.projects()
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0]["name"], "Personal")
        self.assertEqual(records[0]["profile"], "retained-profile")
        self.assertEqual(records[0]["checkout_identity"], identity)
        self.assertEqual(records[0]["path"], str(moved))
        self.assertEqual(records[0]["availability"]["status"], "ready")

        outside = self.base / "outside-inventory"
        moved.rename(outside)
        absent, _ = self.projects()
        self.assertEqual(len(absent), 1)
        self.assertEqual(absent[0]["availability"]["status"], "missing")
        self.assertEqual(absent[0]["checkout_identity"], identity)
        self.assertEqual(absent[0]["profile"], "retained-profile")
        outside.rename(moved)
        restored, _ = self.projects()
        self.assertEqual(restored[0]["availability"]["status"], "ready")

    def test_physical_aliases_deduplicate_but_distinct_worktrees_do_not(self):
        main = self.repository(self.work / "main")
        linked = self.work / "linked"
        self.git(main, "worktree", "add", "--detach", linked, "HEAD")
        main_alias = self.work / "main-alias"
        main_alias.symlink_to(main, target_is_directory=True)
        (self.work / "linked-alias").symlink_to(linked, target_is_directory=True)
        outside = self.repository(self.base / "external")
        (self.work / "foreign-alias").symlink_to(outside, target_is_directory=True)
        self.cli("register", main_alias, "--name", "preserved")
        self.set_profile("preserved", "preserved-profile")
        refs = self.git(main, "show-ref")
        records, _ = self.projects()
        self.assertEqual({record["path"] for record in records}, {str(main), str(linked)})
        self.assertEqual(len({record["checkout_identity"] for record in records}), 2)
        primary = next(record for record in records if record["name"] == "preserved")
        self.assertEqual(primary["profile"], "preserved-profile")
        self.cli("register", main_alias)
        self.assertEqual(len(self.projects()[0]), 2)
        root_alias = self.base / "work-alias"
        root_alias.symlink_to(self.work, target_is_directory=True)
        self.cli("discover", "--root", root_alias, "--json")
        self.assertEqual(len(self.projects()[0]), 2)
        self.assertEqual(self.git(main, "show-ref"), refs)
        self.assertTrue(main_alias.is_symlink())
        self.assertTrue(linked.is_dir())

    def test_ordinary_directories_are_quiet_and_unsafe_origin_is_never_retained(self):
        (self.work / "notes/assets/screenshots").mkdir(parents=True)
        clean = self.repository(self.work / "clean")
        records, output = self.projects()
        self.assertEqual(output.stderr, "")
        self.assertEqual({record["path"] for record in records}, {str(clean)})
        unsafe = self.repository(self.work / "unsafe-origin")
        token = "fixture_origin_credential_never_print"
        self.git(unsafe, "remote", "add", "origin", f"https://{token}@github.com/example/repo.git")
        records, output = self.projects()
        record = next(item for item in records if item["path"] == str(unsafe))
        self.assertEqual(record["remote"], "")
        self.assertEqual(record["availability"]["status"], "invalid_remote")
        self.assertTrue(record["availability"]["runnable"])
        self.assertFalse(record["availability"]["syncable"])
        self.assertNotIn(token, output.stdout + output.stderr)

    def test_untrusted_ownership_is_reported_without_disabling_git_protection(self):
        healthy = self.repository(self.work / "healthy")
        untrusted = self.repository(self.work / "untrusted")
        before = (untrusted / ".git/config").read_bytes()
        original_owner = untrusted.stat().st_uid
        changed_owner = os.geteuid() == 0
        if changed_owner:
            os.chown(untrusted, 65534, 65534)
        else:
            # Git's own fixture switch forces its real ownership check. It
            # neither approves a repository nor changes any trust configuration.
            self.env["GIT_TEST_ASSUME_DIFFERENT_OWNER"] = "1"
            probe = subprocess.run(["git", "-C", str(untrusted), "rev-parse", "--is-bare-repository"],
                                   env=self.env, text=True, capture_output=True, timeout=15)
            if "dubious ownership" not in probe.stderr.lower():
                self.skipTest("This Git build cannot induce an ownership fixture without chown")
        try:
            records, output = self.projects()
            by_path = {Path(record["path"]): record for record in records}
            self.assertEqual(set(by_path), {healthy, untrusted})
            issue = by_path[untrusted]["availability"]
            self.assertEqual(issue["status"], "untrusted")
            self.assertFalse(issue["runnable"])
            self.assertIn("exact path", issue["hint"])
            self.assertNotIn("safe.directory=*", output.stdout + output.stderr)
            self.assertEqual((untrusted / ".git/config").read_bytes(), before)
            self.assertEqual(untrusted.stat().st_uid, 65534 if changed_owner else original_owner)
        finally:
            if changed_owner:
                os.chown(untrusted, os.geteuid(), os.getegid())

    @unittest.skipUnless(hasattr(os, "geteuid") and os.geteuid() != 0,
                         "Root bypasses the fixture's directory read permissions")
    def test_registered_inaccessible_checkout_does_not_block_a_healthy_sibling(self):
        inaccessible = self.repository(self.work / "inaccessible")
        self.cli("register", inaccessible)
        healthy = self.repository(self.work / "healthy")
        permissions = inaccessible.stat().st_mode & 0o777
        inaccessible.chmod(0)
        try:
            records, _ = self.projects()
            by_path = {Path(record["path"]): record for record in records}
            self.assertEqual(set(by_path), {inaccessible, healthy})
            self.assertEqual(by_path[inaccessible]["availability"]["status"], "inaccessible")
            self.assertEqual(inaccessible.stat().st_mode & 0o777, 0)
        finally:
            inaccessible.chmod(permissions)


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0], *TEST_ARGUMENTS], verbosity=2)
