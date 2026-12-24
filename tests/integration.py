#!/usr/bin/env python3
"""Real CLI integration tests; all repositories and credentials are fixtures.

Usage: python3 tests/integration.py bin/omnitest
Requires Git, Nim on PATH (or OMNITEST_TEST_NIM), and pytest for the Python adapter.
No live provider keys, GitHub writes, system service installation, or mocks.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
import uuid


BINARY = Path(sys.argv[1] if len(sys.argv) > 1 else "bin/omnitest").resolve()
TEST_ARGUMENTS = sys.argv[2:]


class OmnitestCLI(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="omnitest-cli-")
        self.base = Path(self.temporary.name)
        self.state = self.base / "state"
        self.work = self.base / "work"
        self.work.mkdir()
        self.env = dict(os.environ, OMNITEST_HOME=str(self.state),
                        PYTHONDONTWRITEBYTECODE="1")
        for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"):
            self.env.pop(key, None)
        result = self.cli("setup", "--root", str(self.work), "--secrets-file", "")
        self.assertEqual(json.loads(result.stdout)["roots"], [str(self.work)])

    def tearDown(self):
        # A failed assertion must not leave an authorized fixture campaign running.
        database = self.state / "state.sqlite3"
        if database.exists():
            try:
                for run in self.runs():
                    if not run.get("complete", False):
                        self.cli("stop", run["id"], ok=(0, 1, 2))
                deadline = time.monotonic() + 3
                while time.monotonic() < deadline:
                    if all(run.get("complete", False) for run in self.runs()):
                        break
                    time.sleep(0.05)
            except (OSError, sqlite3.Error, AssertionError, subprocess.TimeoutExpired):
                pass
        self.temporary.cleanup()

    def cli(self, *arguments, ok=(0,), extra_env=None, timeout=90):
        env = self.env.copy()
        if extra_env:
            env.update(extra_env)
        result = subprocess.run([str(BINARY), *map(str, arguments)], env=env,
                                text=True, capture_output=True, timeout=timeout)
        self.assertIn(result.returncode, ok,
                      f"CLI {arguments!r} exited {result.returncode}\n"
                      f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}")
        return result

    def git(self, repository, *arguments):
        result = subprocess.run(["git", "-C", str(repository), *arguments],
                                env=self.env, text=True, capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def project(self, name, files, manifest=None):
        return self.repository(self.work / (name + "work") / name, files, manifest)

    def repository(self, path, files, manifest=None):
        path.mkdir(parents=True)
        for relative, content in files.items():
            target = path / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(content, encoding="utf-8")
        if manifest is not None:
            (path / ".omnitest.json").write_text(json.dumps(manifest), encoding="utf-8")
        self.git(path, "init", "-b", "main")
        self.git(path, "config", "user.name", "Omnitest fixture")
        self.git(path, "config", "user.email", "fixture@localhost")
        self.git(path, "add", "--all")
        self.git(path, "commit", "-m", "Test fixture")
        return path

    def checkout_snapshot(self, path):
        files = {str(item.relative_to(path)): item.read_bytes()
                 for item in path.rglob("*")
                 if ".git" not in item.relative_to(path).parts and item.is_file()}
        return (self.git(path, "rev-parse", "HEAD"),
                self.git(path, "status", "--porcelain"),
                self.git(path, "branch", "--format=%(refname:short)"), files)

    def runs(self, project=None):
        with sqlite3.connect(self.state / "state.sqlite3", timeout=10) as database:
            if project is None:
                rows = database.execute("SELECT document FROM runs ORDER BY created_at,id")
            else:
                rows = database.execute("SELECT document FROM runs WHERE project=? ORDER BY created_at,id", (project,))
            return [json.loads(row[0]) for row in rows]

    def test_discovery_registration_and_init_use_the_existing_checkout(self):
        path = self.project("autopython", {
            "tests/test_math.py": "def test_math():\n    assert 2 + 2 == 4\n"
        })
        discovered = json.loads(self.cli("discover", "--json").stdout)
        self.assertEqual(len(discovered), 1)
        self.assertEqual(discovered[0]["path"], str(path))
        self.assertEqual(discovered[0]["name"], "autopython")
        self.cli("register", str(path), "--name", "autopython")
        self.cli("init", "autopython")
        source = (path / ".omnitest.json").read_text()
        manifest = json.loads(source)
        self.assertEqual(manifest["schema_version"], 1)
        self.assertEqual(manifest["suites"][0]["adapter"], "pytest")
        repeated = self.cli("init", "autopython")
        self.assertIn("already exists and is valid", repeated.stdout)
        self.assertEqual((path / ".omnitest.json").read_text(), source)
        self.assertEqual(self.git(path, "branch", "--format=%(refname:short)"), "main")
        self.assertEqual(len(json.loads(self.cli("projects", "--json").stdout)), 1)

    def test_projects_rescans_direct_wrapped_and_deeper_repositories_without_execution(self):
        marker = self.base / "discovery-must-not-run-tests"
        manifest = {
            "schema_version": 1, "name": "omnitest",
            "tests": [{"id": "must-not-run", "argv": [sys.executable, "-c",
                f"from pathlib import Path; Path({str(marker)!r}).touch()"]}]
        }
        direct = self.repository(self.work / "Omnitest", {"README.md": "original\n"}, manifest)
        billing = self.repository(self.work / "differentwork/repo", {"README.md": "billing\n"}, {
            "schema_version": 1, "name": "billing",
            "environment": {"profile": "billing", "required": []},
            "tests": [{"id": "unused", "argv": ["true"]}]
        })
        paths = [direct, billing]
        for relative in ("classicwork/repo", "any-project/package", "group/first",
                         "group/second", "depth/one/two/three/deep", "directwork"):
            paths.append(self.repository(self.work / relative, {"README.md": "fixture\n"}))
        (direct / "README.md").write_text("local tracked edit\n")
        (direct / "personal-note.txt").write_text("keep this untracked file\n")
        before = {path: self.checkout_snapshot(path) for path in paths}

        # Listing projects must discover every layout without a separate discover command.
        discovered = json.loads(self.cli("projects", "--json").stdout)
        self.assertEqual({entry["path"] for entry in discovered}, {str(path) for path in paths})
        self.assertEqual(next(entry["name"] for entry in discovered
                              if entry["path"] == str(direct)), "omnitest")
        self.assertEqual(next(entry["name"] for entry in discovered
                              if entry["path"] == str(billing)), "billing")
        self.assertTrue(json.loads(self.cli("env", "check", "billing").stdout)["ok"])
        for path in paths:
            self.assertEqual(self.checkout_snapshot(path), before[path])
            if path not in (direct, billing):
                self.assertFalse((path / ".omnitest.json").exists())
                self.assertFalse((path / "omnitest.json").exists())
        self.assertFalse(marker.exists())
        self.assertEqual(self.runs(), [])
        self.assertEqual(list((self.state / "profiles").glob("*.json")), [])

        later = self.repository(self.work / "arrived-later/repo", {"README.md": "later\n"})
        rescanned = json.loads(self.cli("projects", "--json").stdout)
        self.assertEqual({entry["path"] for entry in rescanned},
                         {str(path) for path in paths + [later]})
        self.assertFalse((later / ".omnitest.json").exists())
        self.assertFalse(marker.exists())
        self.assertEqual(self.runs(), [])

    def test_discovery_keeps_manifest_and_folder_collision_aliases_unique_and_stable(self):
        manifest = {"schema_version": 1, "name": "shared",
                    "tests": [{"id": "unused", "argv": ["true"]}]}
        paths = [self.repository(self.work / relative, {"README.md": "fixture\n"}, spec)
                 for relative, spec in (("checkoutwork/repo", None), ("checkout/repo", None),
                                        ("named-one", manifest), ("named-two", manifest))]
        before = {path: self.checkout_snapshot(path) for path in paths}
        original = json.loads(self.cli("discover", "--json").stdout)
        aliases = {entry["path"]: entry["name"] for entry in original}
        self.assertEqual(set(aliases), {str(path) for path in paths})
        self.assertEqual(len(set(aliases.values())), len(paths))
        self.assertTrue(all(entry["profile"] == entry["name"] for entry in original))
        for command in ("projects", "discover"):
            again = json.loads(self.cli(command, "--json").stdout)
            self.assertEqual({entry["path"]: entry["name"] for entry in again}, aliases)

        # An earlier-sorting arrival cannot rename profiles already assigned to other checkouts.
        later = self.repository(self.work / "Checkout/repo", {"README.md": "later\n"})
        after = json.loads(self.cli("projects", "--json").stdout)
        after_aliases = {entry["path"]: entry["name"] for entry in after}
        self.assertEqual(set(after_aliases), set(aliases) | {str(later)})
        self.assertEqual(len(set(after_aliases.values())), len(after_aliases))
        self.assertEqual({path: after_aliases[path] for path in aliases}, aliases)
        for path in paths:
            self.assertEqual(self.checkout_snapshot(path), before[path])
        self.assertEqual(self.runs(), [])

    def test_discovery_skips_dependencies_submodules_and_symlinked_trees(self):
        host = self.repository(self.work / "host", {"README.md": "host\n"})
        origin = self.repository(self.base / "submodule-origin", {"README.md": "submodule\n"})
        self.git(host, "-c", "protocol.file.allow=always", "submodule", "add",
                 str(origin), "vendor/submodule")
        self.git(host, "commit", "-m", "Add real submodule fixture")
        for relative in ("deps/nested", ".venv/dependency", ".git/metadata-fixture"):
            self.repository(host / relative, {"README.md": "not a top-level project\n"})
        self.repository(self.work / ".venv/hidden", {"README.md": "environment dependency\n"})
        self.repository(self.work / ".sec/hidden", {"README.md": "private configuration\n"})
        outside = self.repository(self.base / "outside", {"README.md": "external\n"})
        (self.work / "linked-tree").symlink_to(outside, target_is_directory=True)
        before = self.checkout_snapshot(host)

        projects = json.loads(self.cli("discover", "--json").stdout)
        self.assertEqual({entry["path"] for entry in projects}, {str(host)})
        self.assertEqual(self.checkout_snapshot(host), before)
        self.assertFalse((host / ".omnitest.json").exists())
        self.assertEqual(self.runs(), [])

    def test_discover_and_projects_accept_an_explicit_root(self):
        self.repository(self.work / "configured-only", {"README.md": "configured root\n"})
        other_root = self.base / "selected-root"
        first = self.repository(other_root / "first", {"README.md": "selected root\n"})
        discovered = json.loads(self.cli("discover", "--root", str(other_root), "--json").stdout)
        self.assertEqual({entry["path"] for entry in discovered}, {str(first)})
        second = self.repository(other_root / "wrapper/second", {"README.md": "later\n"})
        projects = json.loads(self.cli("projects", "--root", str(other_root), "--json").stdout)
        self.assertEqual({entry["path"] for entry in projects}, {str(first), str(second)})
        persisted = json.loads(self.cli("projects", "--json").stdout)
        self.assertEqual({entry["path"] for entry in persisted}, {str(first), str(second)})
        self.assertEqual(self.runs(), [])

    def test_mixed_campaign_resume_completed_run_and_safe_cleanup(self):
        compiler = os.environ.get("OMNITEST_TEST_NIM") or shutil.which("nim")
        self.assertIsNotNone(compiler, "Nim must be on PATH or set OMNITEST_TEST_NIM")
        manifest = {
            "schema_version": 1, "name": "mixed",
            "environment": {"inherit": ["PYTHONPATH"]},
            "tests": [{"id": "generated-output", "argv": [sys.executable, "-c",
                "from pathlib import Path; p=Path('.omnitest-tmp'); p.mkdir(); (p/'output.txt').write_text('generated')"]}],
            "suites": [
                {"id": "nim", "adapter": "nim", "compiler": compiler,
                 "paths": ["tests/*.nim"], "timeout_seconds": 60},
                {"id": "python", "adapter": "pytest", "cwd": "python",
                 "argv": [sys.executable, "-m", "pytest"], "paths": ["tests"],
                 "timeout_seconds": 30}
            ],
            "cleanup": {"paths": [".omnitest-tmp"]}
        }
        path = self.project("mixed", {
            "tests/test_one.nim": "doAssert 2 + 3 == 5\n",
            "tests/test_two.nim": "doAssert \"nim\".len == 3\n",
            "pyproject.toml": "[tool.pytest.ini_options]\ntestpaths=[\"python/tests\"]\n",
            "python/tests/test_cases.py": "import pytest\n@pytest.mark.parametrize('n', [1, 2])\ndef test_number(n):\n    assert n > 0\n"
        }, manifest)
        note = path / "personal-note.txt"
        note.write_text("Preserve unrelated untracked work.")
        before = self.git(path, "rev-parse", "HEAD")
        self.cli("discover")
        planned = json.loads(self.cli("plan", "mixed").stdout)
        self.assertEqual(len(planned["suites"]), 2)
        result = json.loads(self.cli("run", "mixed", "--offline", "--wait",
                                     "--no-publish", "--json").stdout)
        self.assertEqual(result["status"], "passed")
        self.assertEqual(result["source_sha"], before)
        run = self.runs("mixed")[-1]
        self.assertEqual(len(run["units"]), 5)
        self.assertTrue(all(unit["status"] == "passed" for unit in run["units"]))
        self.assertTrue(note.exists())
        self.assertFalse((path / ".omnitest-tmp").exists())
        self.assertFalse(list(path.rglob("__pycache__")))
        self.assertFalse(list(path.rglob(".pytest_cache")))
        self.assertEqual(self.git(path, "rev-parse", "HEAD"), before)
        self.assertEqual(self.git(path, "branch", "--format=%(refname:short)"), "main")
        self.assertEqual(self.git(path, "status", "--porcelain", "--untracked-files=no"), "")
        status = json.loads(self.cli("status", "mixed", "--json").stdout)
        self.assertEqual(status["id"], run["id"])
        previous_attempts = [len(unit["attempts"]) for unit in run["units"]]
        resumed = json.loads(self.cli("resume", run["id"], "--wait", "--json").stdout)
        self.assertEqual(resumed["id"], run["id"])
        self.assertEqual([len(unit["attempts"]) for unit in self.runs("mixed")[-1]["units"]], previous_attempts)
        reports = Path(self.cli("report", "mixed").stdout.strip())
        self.assertTrue({"report.json", "report.md", "junit.xml"}.issubset({p.name for p in reports.iterdir()}))
        selected = json.loads(self.cli("mixed", "--new", "--suite", "nim", "--offline",
                                       "--wait", "--no-publish", "--json").stdout)
        self.assertEqual(selected["status"], "passed")
        self.assertNotEqual(selected["id"], run["id"])
        self.assertEqual(len(self.runs("mixed")[-1]["units"]), 2)

    def test_generic_performance_is_read_only_and_published_at_default_depth(self):
        self.project("perf", {}, {"schema_version":1,"name":"perf","tests":[{
            "id":"cpu-and-wait", "argv":[sys.executable,"-c",
                "import time; sum(i*i for i in range(500000)); time.sleep(.15)"]}]})
        self.cli("discover", "--offline")
        run = json.loads(self.cli("run","perf","--offline","--wait","--no-publish","--json").stdout)
        self.assertEqual(run["status"],"passed")
        saved = self.runs("perf")
        observed = json.loads(self.cli("performance",run["id"],"--json").stdout)
        self.assertEqual(self.runs("perf"),saved)
        self.assertEqual(observed["schema"],"omnitest.performance/1")
        fields = observed["measurements"]
        self.assertGreaterEqual(fields["execution_wall_ms"]["max"],100)
        self.assertGreaterEqual(fields["capacity_wait_ms"]["samples"],1)
        if sys.platform.startswith("linux"):
            self.assertGreaterEqual(fields["cpu_user_ms"]["samples"],1)
            self.assertGreater(fields["peak_rss_bytes"]["max"],0)
            self.assertIsNone(fields["peak_rss_bytes"]["total"])
        report = Path(self.cli("report",run["id"]).stdout.strip()) / "report.json"
        self.assertEqual(json.loads(report.read_text())["performance"], observed)

    def test_profiles_are_project_specific_and_cli_reports_never_print_keys(self):
        tokens = {name: "fixture-secret-" + uuid.uuid4().hex for name in ("alpha", "beta")}
        outputs = {}
        ambient = "unapproved-" + uuid.uuid4().hex
        for name in tokens:
            destination = self.base / (name + ".digest")
            outputs[name] = destination
            manifest = {
                "schema_version": 1, "name": name,
                "environment": {
                    "required": ["API_TOKEN"], "map": {"API_TOKEN": "OMNITEST_TEST_INPUT_TOKEN"},
                    "values": {"FIXTURE_DIGEST_PATH": str(destination)}
                },
                "tests": [{"id": "environment", "argv": [sys.executable, "-c",
                    "import os,hashlib; from pathlib import Path; "
                    "assert 'OMNITEST_UNDECLARED_SECRET' not in os.environ; "
                    "print(os.environ['API_TOKEN']); "
                    "Path(os.environ['FIXTURE_DIGEST_PATH']).write_text(hashlib.sha256(os.environ['API_TOKEN'].encode()).hexdigest())"]}]
            }
            path = self.project(name, {"README.md": "Fixture\n"}, manifest)
            self.cli("register", str(path), "--name", name)
            missing = self.cli("env", "check", name, ok=(2,))
            self.assertEqual(json.loads(missing.stdout)["missing"], ["API_TOKEN"])
            imported = self.cli("env", "import", name, "--declared",
                                extra_env={"OMNITEST_TEST_INPUT_TOKEN": tokens[name],
                                           "OMNITEST_UNDECLARED_SECRET": ambient})
            self.assertEqual(json.loads(imported.stdout)["imported"], ["API_TOKEN"])
            self.assertNotIn(tokens[name], imported.stdout + imported.stderr)
            profile = self.state / "profiles" / (name + ".json")
            self.assertEqual(profile.stat().st_mode & 0o777, 0o600)
        for name, token in tokens.items():
            completed = self.cli(name, "--offline", "--wait", "--no-publish", "--json",
                                 extra_env={"OMNITEST_UNDECLARED_SECRET": ambient})
            self.assertEqual(json.loads(completed.stdout)["status"], "passed")
            self.assertEqual(outputs[name].read_text(), hashlib.sha256(token.encode()).hexdigest())
            logs = self.cli("logs", name).stdout
            self.assertIn("[REDACTED]", logs)
            self.assertNotIn(token, logs)
            self.assertNotIn(ambient, logs)
            report_dir = Path(self.cli("report", name).stdout.strip())
            for report in report_dir.iterdir():
                self.assertNotIn(token, report.read_text())
            checked = self.cli("env", "check", name)
            self.assertNotIn(token, checked.stdout)

    def test_follow_logs_redacts_a_secret_split_across_flushed_writes(self):
        token = "fixture-stream-secret-" + uuid.uuid4().hex + uuid.uuid4().hex
        halfway = len(token) // 2
        half_written = self.base / "half-written"
        release_tail = self.base / "release-tail"
        captured = self.base / "follow.stdout"
        errors = self.base / "follow.stderr"
        program = (
            "import os,sys,time\n"
            "from pathlib import Path\n"
            "token=os.environ['API_TOKEN']\n"
            "half=len(token)//2\n"
            "print('PUBLIC_BEGIN\\n' + 'public-progress.'*20, flush=True)\n"
            "sys.stdout.write(token[:half]); sys.stdout.flush()\n"
            f"Path({str(half_written)!r}).write_text('ready')\n"
            "time.sleep(0.5)\n"
            f"while not Path({str(release_tail)!r}).exists(): time.sleep(0.02)\n"
            "sys.stdout.write(token[half:] + '\\nPUBLIC_END\\n'); sys.stdout.flush()\n"
        )
        manifest = {
            "schema_version": 1, "name": "streamlogs",
            "environment": {"required": ["API_TOKEN"],
                            "map": {"API_TOKEN": "OMNITEST_TEST_INPUT_TOKEN"}},
            "tests": [{"id": "stream-secret", "argv": [sys.executable, "-c", program],
                       "timeout_seconds": 20}]
        }
        path = self.project("streamlogs", {"README.md": "Fixture\n"}, manifest)
        self.cli("register", str(path), "--name", "streamlogs")
        self.cli("env", "import", "streamlogs", "--declared",
                 extra_env={"OMNITEST_TEST_INPUT_TOKEN": token})
        self.cli("streamlogs", "--offline", "--no-publish")
        deadline = time.monotonic() + 10
        while not half_written.exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertTrue(half_written.exists(), "Fixture never flushed the first half")

        with captured.open("w") as output, errors.open("w") as error_output:
            follower = subprocess.Popen([str(BINARY), "logs", "streamlogs", "--follow"],
                                        env=self.env, stdout=output, stderr=error_output)
            try:
                # Observe public output while the second half is still withheld.
                # This proves the follower actually polled the partial key,
                # rather than merely reading a complete log after the test ended.
                deadline = time.monotonic() + 8
                while "PUBLIC_BEGIN" not in captured.read_text() and time.monotonic() < deadline:
                    self.assertIsNone(follower.poll(), errors.read_text())
                    time.sleep(0.03)
                early = captured.read_text()
                self.assertIn("PUBLIC_BEGIN", early)
                self.assertNotIn(token[:halfway], early)
                self.assertNotIn(token[:18], early)
                self.assertIsNone(follower.poll())
                release_tail.write_text("continue")
                self.assertEqual(follower.wait(timeout=20), 0, errors.read_text())
            finally:
                release_tail.touch(exist_ok=True)
                if follower.poll() is None:
                    follower.terminate()
                    follower.wait(timeout=5)

        streamed = captured.read_text() + errors.read_text()
        self.assertIn("[REDACTED]", streamed)
        self.assertIn("PUBLIC_BEGIN", streamed)
        self.assertIn("PUBLIC_END", streamed)
        self.assertNotIn(token, streamed)
        for fragment in (token[:halfway], token[halfway:], token[:18],
                         token[halfway - 9:halfway + 9], token[-18:]):
            self.assertNotIn(fragment, streamed)
        self.assertEqual(self.runs("streamlogs")[-1]["status"], "passed")

    def test_source_drift_blocks_continuation_without_discarding_local_changes(self):
        forbidden = self.base / "should-not-run.txt"
        manifest = {
            "schema_version": 1, "name": "drift",
            "tests": [
                {"id": "change-source", "argv": [sys.executable, "-c",
                    "from pathlib import Path; Path('source.txt').write_text('changed during test')"]},
                {"id": "after-change", "argv": [sys.executable, "-c",
                    "from pathlib import Path; Path(" + repr(str(forbidden)) + ").write_text('ran')"]}
            ]
        }
        path = self.project("drift", {"source.txt": "original\n"}, manifest)
        self.cli("register", str(path), "--name", "drift")
        failed = self.cli("drift", "--offline", "--wait", "--no-publish", "--json", ok=(1, 2))
        state = json.loads(failed.stdout)
        self.assertNotEqual(state["status"], "passed")
        self.assertFalse(forbidden.exists())
        self.assertEqual((path / "source.txt").read_text(), "changed during test")
        self.assertEqual(self.git(path, "diff", "--name-only"), "source.txt")
        self.cli("resume", state["id"], "--wait", "--json", ok=(1, 2))
        self.assertFalse(forbidden.exists())
        self.assertEqual((path / "source.txt").read_text(), "changed during test")
        self.cli("drift", "--offline", "--new", "--wait", "--no-publish", ok=(2,))

    def test_doctor_reports_an_incompatible_toolchain_as_failure(self):
        manifest = {
            "schema_version": 1, "name": "doctor",
            "toolchains": {"python": {"argv": [sys.executable, "--version"], "version": "0.0"}},
            "tests": [{"id": "unused", "argv": [sys.executable, "-c", "pass"]}]
        }
        path = self.project("doctor", {"README.md": "Fixture\n"}, manifest)
        self.cli("register", str(path), "--name", "doctor")
        result = self.cli("doctor", "doctor", ok=(2,))
        self.assertIn("version_mismatch", result.stdout)
        blocked = json.loads(self.cli("run", "doctor", "--offline", "--wait", "--no-publish", "--json", ok=(2,)).stdout)
        self.assertEqual(blocked["status"], "blocked")
        self.assertTrue(all(not unit["attempts"] for unit in self.runs("doctor")[-1]["units"]))

    def test_selected_unit_keeps_transitive_suite_and_preparation_dependencies(self):
        marker = self.base / "dependency-finished.txt"
        manifest = {
            "schema_version": 1, "name": "selection",
            "environment": {"inherit": ["PYTHONPATH"],
                            "values": {"DEPENDENCY_MARKER": str(marker)}},
            "prepare": [{"id": "base", "argv": [sys.executable, "-c", "pass"]}],
            "suites": [{"id": "python", "adapter": "pytest", "paths": ["tests"],
                        "argv": [sys.executable, "-m", "pytest"], "depends_on": ["base"]}],
            "tests": [
                {"id": "selected", "depends_on": ["python"],
                 "argv": [sys.executable, "-c",
                          "import os; from pathlib import Path; assert Path(os.environ['DEPENDENCY_MARKER']).read_text() == 'ready'"]},
                {"id": "unrelated-failure", "depends_on": [],
                 "argv": [sys.executable, "-c", "raise SystemExit(7)"]}
            ]
        }
        path = self.project("selection", {
            "tests/test_dependency.py": "import os\nfrom pathlib import Path\n"
            "def test_dependency():\n    Path(os.environ['DEPENDENCY_MARKER']).write_text('ready')\n"
        }, manifest)
        self.cli("register", str(path), "--name", "selection")
        completed = json.loads(self.cli("selection", "--suite", "selected", "--offline",
                                        "--wait", "--no-publish", "--json").stdout)
        self.assertEqual(completed["status"], "passed")
        units = self.runs("selection")[-1]["units"]
        self.assertEqual(len(units), 3)
        self.assertEqual({unit["id"] for unit in units if not unit.get("suite_id")}, {"base", "selected"})
        self.assertEqual([unit["suite_id"] for unit in units if unit.get("suite_id")], ["python"])
        self.assertTrue(all(unit["status"] == "passed" for unit in units))

    def test_preparation_cache_reuses_only_valid_outputs_and_never_reuses_tests(self):
        prepare_count = self.base / "prepare-count.txt"
        test_count = self.base / "test-count.txt"
        prepare_script = (
            "import os; from pathlib import Path; "
            "counter=Path(os.environ['PREPARE_COUNT_FILE']); "
            "counter.write_text(str(int(counter.read_text())+1) if counter.exists() else '1'); "
            "out=Path('.prepared'); out.mkdir(exist_ok=True); "
            "(out/'ready.txt').write_text(Path('requirements.lock').read_text())"
        )
        test_script = (
            "import os; from pathlib import Path; "
            "assert Path('.prepared/ready.txt').read_text() == Path('requirements.lock').read_text(); "
            "counter=Path(os.environ['TEST_COUNT_FILE']); "
            "counter.write_text(str(int(counter.read_text())+1) if counter.exists() else '1')"
        )
        manifest = {
            "schema_version": 1, "name": "cached",
            "environment": {"values": {"PREPARE_COUNT_FILE": str(prepare_count),
                                        "TEST_COUNT_FILE": str(test_count)}},
            "prepare": [{"id": "install", "argv": [sys.executable, "-c", prepare_script],
                         "cache_inputs": ["requirements.lock"],
                         "cache_outputs": [".prepared/ready.txt"]}],
            "tests": [{"id": "verify", "argv": [sys.executable, "-c", test_script]}],
            "workspace": {"ignore_paths": [".prepared"]}
        }
        path = self.project("cached", {"requirements.lock": "dependency==1\n"}, manifest)
        self.cli("register", str(path), "--name", "cached")

        def campaign():
            completed = json.loads(self.cli("cached", "--new", "--offline", "--wait",
                                            "--no-publish", "--json").stdout)
            self.assertEqual(completed["status"], "passed")
            return self.runs("cached")[-1]

        first = campaign()
        self.assertEqual(prepare_count.read_text(), "1")
        self.assertEqual(test_count.read_text(), "1")
        second = campaign()
        cached = next(unit for unit in second["units"] if unit["id"] == "install")
        self.assertTrue(cached["cache_hit"])
        self.assertEqual(cached["cached_from_run"], first["id"])
        self.assertEqual(cached["attempts"], [])
        self.assertEqual(prepare_count.read_text(), "1")
        self.assertEqual(test_count.read_text(), "2")

        (path / ".prepared/ready.txt").unlink()
        third = campaign()
        self.assertFalse(next(unit for unit in third["units"] if unit["id"] == "install").get("cache_hit", False))
        self.assertEqual(prepare_count.read_text(), "2")
        self.assertEqual(test_count.read_text(), "3")

        (path / "requirements.lock").write_text("dependency==2\n")
        self.git(path, "add", "requirements.lock")
        self.git(path, "commit", "-m", "Change locked dependency")
        fourth = campaign()
        self.assertFalse(next(unit for unit in fourth["units"] if unit["id"] == "install").get("cache_hit", False))
        self.assertEqual(prepare_count.read_text(), "3")
        self.assertEqual(test_count.read_text(), "4")

        fifth = campaign()
        self.assertTrue(next(unit for unit in fifth["units"] if unit["id"] == "install")["cache_hit"])
        self.assertEqual(prepare_count.read_text(), "3")
        self.assertEqual(test_count.read_text(), "5")


if __name__ == "__main__":
    if not BINARY.is_file():
        raise SystemExit(f"Build Omnitest first: missing {BINARY}")
    unittest.main(argv=[sys.argv[0], *TEST_ARGUMENTS], verbosity=2)
