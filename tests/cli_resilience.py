#!/usr/bin/env python3
"""Exercise imperfect project inventories through the real CLI, without live keys."""
from __future__ import annotations

import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest
import uuid

BINARY = Path(sys.argv[1] if len(sys.argv) > 1 else "bin/omnitest").resolve()
TEST_ARGUMENTS = sys.argv[2:]


class CLIResilience(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="omnitest-cli-resilience-")
        self.base = Path(self.temporary.name)
        self.work = self.base / "work"
        self.work.mkdir()
        self.state = self.base / "state"
        self.secrets = self.base / "fixture.yek"
        self.token = "fixture-" + uuid.uuid4().hex
        self.secrets.write_text("[NimAgent]\nOPENAI_API_KEY=" + self.token + "\n")
        self.env = dict(os.environ, OMNITEST_HOME=str(self.state),
                        GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"):
            self.env.pop(key, None)
        self.cli("setup", "--root", self.work, "--secrets-file", self.secrets)

    def tearDown(self):
        self.temporary.cleanup()

    def cli(self, *arguments, code=0):
        result = subprocess.run([str(BINARY), *map(str, arguments)], env=self.env,
                                text=True, capture_output=True, timeout=30)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        self.assertNotIn(self.token, result.stdout + result.stderr)
        self.assertNotIn("unhandled exception", result.stderr)
        return result

    def git(self, path, *arguments):
        result = subprocess.run(["git", "-C", str(path), *arguments], env=self.env,
                                text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def manifest(self, path, *, executable=None):
        document = {"schema_version": 1, "name": "unrelated-manifest-name",
                    "environment": {}, "publication": {"enabled": False},
                    "tests": [{"id": "test", "argv": [sys.executable, "-c", "print('fixture passed')"]}]}
        if executable is not None:
            document["tests"][0]["argv"] = [executable]
        (path / ".omnitest.json").write_text(json.dumps(document))
        return document

    def repository(self, folder="NimAgentLibrary", name="nimagentlibrary", manifest=True):
        path = self.work / folder
        path.mkdir(parents=True)
        (path / "README.md").write_text("Fixture repository\n")
        if manifest:
            self.manifest(path)
        self.git(path, "init", "-b", "main")
        self.git(path, "config", "user.name", "Omnitest fixture")
        self.git(path, "config", "user.email", "fixture@localhost")
        self.git(path, "add", ".")
        self.git(path, "commit", "-m", "Fixture")
        self.cli("register", path, "--name", name)
        return path

    def test_init_by_name_discovers_existing_checkout_before_creating_a_folder(self):
        project = self.work / "widgetwork" / "repo"
        project.mkdir(parents=True)
        self.git(project, "init", "-b", "main")
        (project / "widget.nimble").touch()
        (project / "pyproject.toml").touch()
        (project / "uv.lock").touch()
        self.cli("init", "widget")
        generated = json.loads((project / ".omnitest.json").read_text())
        self.assertEqual(generated["name"], "widget")
        self.assertEqual(generated["tests"][0]["argv"], ["nimble", "test", "-y"])
        self.assertEqual(generated["suites"][0]["argv"], ["uv", "run", "--locked", "pytest"])
        self.assertEqual(len(json.loads(self.cli("projects", "--json").stdout)), 1)

    def test_run_finds_first_manifest_on_remote_branch(self):
        repo = self.repository("remote", "upstream", manifest=False)
        checkout = self.work / "client"
        self.git(self.work, "clone", repo, checkout)
        self.cli("register", checkout, "--name", "client")
        self.manifest(repo)
        self.git(repo, "add", ".omnitest.json")
        self.git(repo, "commit", "-m", "Add first manifest after registration")
        result = json.loads(self.cli("run", "client", "--wait", "--json").stdout)
        self.assertEqual(result["status"], "passed")
        self.assertEqual(result["source_sha"], self.git(repo, "rev-parse", "HEAD"))

    def test_logs_all_remains_a_project_selector(self):
        self.repository("other", "other")
        self.repository("all", "all")
        for name in ("other", "all"):
            self.cli("run", name, "--wait", "--offline")
        self.assertEqual(self.cli("logs", "all").stdout.count("fixture passed"), 1)

    def test_alias_environment_check_without_manifest_and_without_scan_noise(self):
        path = self.repository(manifest=False)
        for directory in ("JSON", "prompts", "wordlist", "Omnitestwork"):
            (self.work / directory).mkdir()
        for selector in ("nimagent", "NIMAGENT", "NimAgentLibrary", path):
            result = self.cli("env", "check", selector)
            report = json.loads(result.stdout)
            self.assertEqual(report["secrets_source"]["status"], "matched")
            self.assertEqual(report["present"], ["OPENAI_API_KEY"])
            self.assertFalse(report["requirements_checked"])
            self.assertEqual(report["manifest"]["status"], "missing")
            self.assertEqual(result.stderr, "")
        diagnosis = json.loads(self.cli("doctor", "NIMAGENT", code=2).stdout)
        self.assertIn("manifest", [issue["area"] for issue in diagnosis["issues"]])
        rejected = self.cli("nimagent", "--offline", "--wait", code=2)
        self.assertIn("omnitest init nimagentlibrary", rejected.stderr)
        self.assertEqual(json.loads(self.cli("status", "--json").stdout), [])
        self.assertFalse((path / ".omnitest.json").exists())

    def test_aliases_work_for_campaign_and_history_commands(self):
        path = self.repository()
        result = json.loads(self.cli("NIMAGENT", "--offline", "--wait", "--json").stdout)
        self.assertEqual(result["status"], "passed")
        self.assertEqual(result["project"], "nimagentlibrary")
        for selector in ("nimagent", "NIMAGENTLIBRARY", path, result["id"]):
            status = json.loads(self.cli("status", selector, "--json").stdout)
            self.assertEqual(status["id"], result["id"])
            self.assertIn("fixture passed", self.cli("logs", selector).stdout)
            self.assertTrue(Path(self.cli("report", selector).stdout.strip()).is_dir())
        self.cli("resume", "NIMAGENT", "--wait")
        self.cli("publish", "NIMAGENT")
        self.cli("clean", "NIMAGENT")
        self.cli("stop", "NIMAGENT")
        history = json.loads(self.cli("status", "--json").stdout)
        self.assertEqual(len(history), 1)
        self.assertEqual(history[0]["id"], result["id"])

    def test_legacy_case_collision_requires_explicit_selection(self):
        first = self.repository("one", "one")
        second = self.repository("two", "two")
        with sqlite3.connect(self.state / "state.sqlite3") as connection:
            for old, new in (("one", "Alpha"), ("two", "alpha")):
                document = json.loads(connection.execute("SELECT document FROM projects WHERE name=?", (old,)).fetchone()[0])
                document["name"] = new
                connection.execute("UPDATE projects SET name=?,document=? WHERE name=?", (new, json.dumps(document), old))
        rejected = self.cli("env", "check", "ALPHA", code=2)
        self.assertIn("Ambiguous project", rejected.stderr)
        self.assertIn(str(first), rejected.stderr)
        self.assertIn(str(second), rejected.stderr)
        self.cli("env", "check", "Alpha")
        self.cli("env", "check", first)
        unknown = self.cli("env", "check", "nimagent-extra", code=2)
        self.assertIn("Unknown project", unknown.stderr)

    def test_doctor_collects_manifest_failure_without_hiding_available_keys(self):
        path = self.repository()
        (path / ".omnitest.json").write_text("{malformed fixture")
        environment = json.loads(self.cli("env", "check", "nimagent", code=2).stdout)
        self.assertEqual(environment["manifest"]["status"], "invalid")
        self.assertIn("OPENAI_API_KEY", environment["present"])
        diagnosis = json.loads(self.cli("doctor", "nimagent", code=2).stdout)
        self.assertFalse(diagnosis["ok"])
        self.assertEqual(diagnosis["repository"]["status"], "ready")
        self.assertEqual(diagnosis["manifest"]["status"], "invalid")
        inventory = json.loads(self.cli("doctor", code=2).stdout)
        self.assertEqual(inventory["projects"][0]["project"], "nimagentlibrary")
        self.assertEqual(inventory["projects"][0]["toolchains"]["status"], "not_checked")

    def test_missing_executable_is_diagnosed_and_failed_attempt_reason_is_visible(self):
        path = self.repository()
        document = self.manifest(path, executable="omnitest-fixture-missing-binary")
        document["tests"][0]["id"] = "unit-" + self.token
        (path / ".omnitest.json").write_text(json.dumps(document))
        self.git(path, "add", ".omnitest.json")
        self.git(path, "commit", "-m", "Missing executable fixture")
        diagnosis = json.loads(self.cli("doctor", "nimagent", code=2).stdout)
        self.assertFalse(diagnosis["commands"]["ok"])
        self.assertEqual(diagnosis["commands"]["checks"][0]["status"], "missing_executable")
        self.cli("nimagent", "--offline", "--wait", code=2)
        status = json.loads(self.cli("status", "nimagent", "--json").stdout)
        self.assertIn("Test executable is unavailable", json.dumps(status["diagnostics"]))
        self.assertIn("[REDACTED]", json.dumps(status["diagnostics"]))

    def test_init_is_idempotent_and_invalid_options_never_mutate_configuration(self):
        path = self.repository()
        before = (path / ".omnitest.json").read_bytes()
        self.cli("init", "nimagent")
        self.assertEqual((path / ".omnitest.json").read_bytes(), before)
        configuration = (self.state / "config.json").read_bytes()
        self.cli("projects", "--wait", code=2)
        self.cli("env", "check", "nimagent", "extra", code=2)
        rejected = self.cli("setup", "--interval", "private-fixture-invalid-number", code=2)
        self.assertNotIn("private-fixture-invalid-number", rejected.stderr)
        self.assertEqual((self.state / "config.json").read_bytes(), configuration)

    def test_short_secret_does_not_corrupt_diagnostic_json(self):
        self.repository()
        self.secrets.write_text("[nimagent]\nOPENAI_API_KEY=true\nOLLAMA_API_KEY=1\n")
        result = json.loads(self.cli("doctor", "nimagent").stdout)
        self.assertIs(result["ok"], True)
        self.assertIs(result["environment"]["ok"], True)

    def test_empty_selector_never_selects_current_checkout_or_global_latest_run(self):
        self.repository()
        self.cli("nimagent", "--offline", "--wait")
        for action in ("run", "status", "stop", "resume", "logs", "report", "clean", "publish"):
            rejected = self.cli(action, "", code=2)
            self.assertIn("selector must be non-empty", rejected.stderr)
        self.cli("env", "check", "  ", code=2)
        self.assertFalse(list((self.state / "runs").glob("*/stop.request")))

    def test_manifest_directory_is_invalid_and_never_replaced_by_init(self):
        path = self.repository(manifest=False)
        manifest_path = path / ".omnitest.json"
        manifest_path.mkdir()
        (manifest_path / "keep.txt").write_text("preserve")
        result = json.loads(self.cli("env", "check", "nimagent", code=2).stdout)
        self.assertEqual(result["manifest"]["status"], "invalid")
        self.assertIn("directory", result["manifest"]["reason"])
        self.cli("init", "nimagent", code=2)
        self.assertEqual((manifest_path / "keep.txt").read_text(), "preserve")

    def test_invalid_manifest_diagnostics_do_not_echo_arbitrary_field_names(self):
        path = self.repository()
        document = json.loads((path / ".omnitest.json").read_text())
        document[self.token] = "unknown field fixture"
        (path / ".omnitest.json").write_text(json.dumps(document))
        self.secrets.write_text("")
        profile = self.state / "profiles/nimagentlibrary.json"
        profile.write_text(json.dumps({"version": "fixture", "variables": {"API_TOKEN": self.token}}))
        profile.chmod(0o600)
        self.cli("env", "check", "nimagent", code=2)
        self.cli("doctor", "nimagent", code=2)


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0], *TEST_ARGUMENTS], verbosity=2)
