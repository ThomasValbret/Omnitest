"""Real CLI regressions for damaged state and unavailable runtime resources.

Run: python3 tests/runtime_resilience.py /absolute/path/to/omnitest
Only temporary Git checkouts/state are used; the real secrets file is disabled.
"""
import copy
import json
import os
from pathlib import Path
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

BINARY = str(Path(sys.argv.pop(1)).resolve()) if len(sys.argv) > 1 else str(Path("bin/omnitest").resolve())


def alive(pid):
    try:
        stat = Path(f"/proc/{pid}/stat").read_text()
        return stat[stat.rfind(")") + 2:].split()[0] not in ("Z", "X")
    except (FileNotFoundError, ProcessLookupError):
        return False


class RuntimeResilience(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="omnitest-resilience-")
        self.base = Path(self.tmp.name)
        self.repo = self.base / "fixturework" / "repo"
        self.repo.mkdir(parents=True)
        self.state = self.base / "state"
        self.env = {**os.environ, "OMNITEST_HOME": str(self.state)}
        self.cli("setup", "--root", str(self.base), "--secrets-file", "")
        self.git("init", "-q")
        self.git("config", "user.name", "Omnitest fixture")
        self.git("config", "user.email", "fixture@invalid.local")
        (self.repo / "source.txt").write_text("original\n")
        self.manifest([{"id": "ok", "argv": [sys.executable, "-c", "pass"]}])
        self.cli("register", str(self.repo), "--name", "fixture")

    def tearDown(self):
        for path in self.state.glob("runs/*/attempts/*/pid.json"):
            try:
                metadata = json.loads(path.read_text())
                if metadata.get("group", 0) > 1:
                    try:
                        os.killpg(metadata["group"], signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                pid = metadata.get("worker_pid", 0)
                if pid > 1 and alive(pid):
                    os.kill(pid, signal.SIGKILL)
            except (OSError, ValueError):
                pass
        for run in self.runs():
            pid = run.get("controller_pid", 0)
            if pid > 1 and alive(pid):
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        self.tmp.cleanup()

    def cli(self, *args, expected=0, timeout=15):
        result = subprocess.run([BINARY, *args], env=self.env, cwd=self.repo,
                                capture_output=True, text=True, timeout=timeout)
        if expected is not None:
            self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        return result

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.repo, check=True,
                              capture_output=True, text=True).stdout.strip()

    def manifest(self, tests, **extra):
        document = {"schema_version": 1, "name": "fixture", "environment": {},
                    "prepare": [], "tests": tests, "suites": [],
                    "cleanup": {"paths": []}, "publication": {"enabled": False}}
        document.update(extra)
        (self.repo / ".omnitest.json").write_text(json.dumps(document))
        self.git("add", ".")
        self.git("commit", "-qm", "Fixture")

    def runs(self):
        database = self.state / "state.sqlite3"
        if not database.exists():
            return []
        with sqlite3.connect(database) as db:
            rows = db.execute("SELECT document FROM runs ORDER BY created_at DESC,id DESC").fetchall()
        result = []
        for (document,) in rows:
            try:
                run = json.loads(document)
                if isinstance(run, dict):
                    result.append(run)
            except ValueError:
                pass
        return result

    def latest(self):
        records = self.runs()
        return records[0] if records else None

    def until(self, condition, timeout=10):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            value = condition()
            if value:
                return value
            time.sleep(0.03)
        self.fail("Condition did not become true before the fixture timeout")

    def killed_controller(self):
        marker, release = self.base / "starts", self.base / "release"
        program = (
            "import time\nfrom pathlib import Path\n"
            f"with open({str(marker)!r},'a') as f: f.write('start\\n')\n"
            f"while not Path({str(release)!r}).exists(): time.sleep(0.03)\n"
        )
        self.manifest([{"id": "once", "argv": [sys.executable, "-c", program],
                        "replayable": True, "max_attempts": 2, "timeout_seconds": 30}])
        self.cli("fixture", "--offline", "--no-publish")
        self.until(marker.exists)
        run = self.latest()
        os.kill(run["controller_pid"], signal.SIGKILL)
        self.until(lambda: not alive(run["controller_pid"]))
        attempt = run["units"][0]["attempts"][0]
        metadata = json.loads(Path(attempt["pid_path"]).read_text())
        return run, attempt, metadata, marker, release

    def completed_worker(self):
        run, attempt, metadata, marker, release = self.killed_controller()
        release.write_text("finish")
        result_path = Path(attempt["result_path"])
        self.until(result_path.exists)
        self.until(lambda: not alive(metadata["worker_pid"]))
        return run, result_path, result_path.read_text(), marker

    def assert_replay_refused(self, run, marker):
        response = self.cli("resume", run["id"], "--wait", "--json", expected=2, timeout=8)
        final = self.latest()
        self.assertEqual(final["status"], "interrupted", response.stdout + response.stderr)
        self.assertIn("replay refused", final["reason"])
        self.assertFalse(final["execution_complete"])
        self.assertTrue(final["complete"])
        self.assertEqual(len(final["units"][0]["attempts"]), 1)
        self.assertEqual(marker.read_text().splitlines(), ["start"])
        self.assertNotIn("fixture-private-invalid-result", response.stdout + response.stderr)

    def test_invalid_suite_entries_are_clean_errors_without_a_campaign(self):
        for entry in [None, 42, "pytest", []]:
            with self.subTest(entry=entry):
                self.manifest([], suites=[entry])
                response = self.cli("doctor", "fixture", expected=2)
                output = response.stdout + response.stderr
                self.assertEqual(json.loads(response.stdout)["manifest"]["status"], "invalid")
                self.assertNotIn("AssertionDefect", output)
                self.assertNotIn("Traceback", output)
                self.assertEqual(self.runs(), [])

    def test_fifo_manifest_fails_promptly_without_execution_or_replacement(self):
        path = self.repo / ".omnitest.json"
        path.unlink()
        os.mkfifo(path)
        for args in [("doctor", "fixture"), ("fixture", "--offline", "--no-publish", "--wait")]:
            with self.subTest(command=args[0]):
                began = time.monotonic()
                response = self.cli(*args, expected=2, timeout=5)
                self.assertLess(time.monotonic() - began, 3)
                self.assertNotIn("AssertionDefect", response.stdout + response.stderr)
                self.assertNotIn("Traceback", response.stdout + response.stderr)
                self.assertTrue(path.is_fifo())
                self.assertEqual(self.runs(), [])

    def test_corrupt_durable_results_refuse_replay_and_can_be_restored(self):
        run, result_path, original, marker = self.completed_worker()
        parsed = json.loads(original)
        incomplete = {"id": parsed["id"], "status": "passed"}
        inconsistent = {**parsed, "exit_code": 1}
        for damaged in ["{fixture-private-invalid-result", "[]", json.dumps(incomplete), json.dumps(inconsistent)]:
            with self.subTest(damage=damaged[:30]):
                result_path.write_text(damaged)
                self.assert_replay_refused(run, marker)
                self.assertEqual(result_path.read_text(), damaged)
        self.cli("fixture", "--offline", "--no-publish", "--wait", expected=2)
        self.assertEqual(len(self.runs()), 1)
        self.assertEqual(self.latest()["id"], run["id"])
        self.assertEqual(len(self.latest()["units"][0]["attempts"]), 1)
        self.assertEqual(marker.read_text().splitlines(), ["start"])
        result_path.write_text(original)
        self.cli("resume", run["id"], "--wait", expected=0)
        self.assertEqual(self.latest()["status"], "passed")
        self.assertEqual(len(self.latest()["units"][0]["attempts"]), 1)
        self.assertEqual(marker.read_text().splitlines(), ["start"])

    def test_nonregular_result_path_is_not_treated_as_absent_or_read(self):
        run, result_path, original, marker = self.completed_worker()
        result_path.unlink()
        result_path.mkdir()
        self.assert_replay_refused(run, marker)
        self.assertTrue(result_path.is_dir())
        result_path.rmdir()
        os.mkfifo(result_path)
        self.assert_replay_refused(run, marker)
        self.assertTrue(result_path.is_fifo())

    def test_unopenable_attempt_lock_fails_immediately_instead_of_waiting(self):
        run, attempt, metadata, marker, release = self.killed_controller()
        os.kill(metadata["worker_pid"], signal.SIGKILL)
        self.until(lambda: not alive(metadata["worker_pid"]))
        os.killpg(metadata["group"], signal.SIGKILL)
        self.until(lambda: not alive(metadata["task_pid"]))
        self.assertFalse(Path(attempt["result_path"]).exists())
        lock_path = Path(attempt["spec_path"]).parent / "attempt.lock"
        lock_path.unlink()
        lock_path.mkdir()
        began = time.monotonic()
        response = self.cli("resume", run["id"], "--wait", "--json", expected=2, timeout=8)
        self.assertLess(time.monotonic() - began, 5)
        final = self.latest()
        self.assertEqual(final["status"], "interrupted", response.stdout + response.stderr)
        self.assertIn("Cannot acquire lock", final["reason"])
        self.assertIn("cannot be opened", final["reason"])
        self.assertNotIn("active", final["reason"])
        self.assertEqual(len(final["units"][0]["attempts"]), 1)
        self.assertEqual(marker.read_text().splitlines(), ["start"])
        self.assertTrue(lock_path.is_dir())

    def project_document(self):
        with sqlite3.connect(self.state / "state.sqlite3") as db:
            return db.execute("SELECT document FROM projects WHERE name='fixture'").fetchone()[0]

    def test_corrupt_project_records_never_fall_back_to_the_current_checkout(self):
        original = self.project_document()
        project = json.loads(original)
        head = self.git("rev-parse", "HEAD")
        documents = ["{fixture-private-invalid-result", "null", "[]",
                     json.dumps({"name": "fixture"}),
                     json.dumps({**project, "path": ""}),
                     json.dumps({**project, "path": "relative/repo"}),
                     json.dumps({**project, "path": 42}),
                     json.dumps({**project, "name": "other"})]
        for document in documents:
            with self.subTest(document=document[:40]):
                with sqlite3.connect(self.state / "state.sqlite3") as db:
                    db.execute("UPDATE projects SET document=? WHERE name='fixture'", (document,))
                for args in [("fixture", "--offline", "--no-publish", "--wait"), ("projects", "--json")]:
                    response = self.cli(*args, expected=2)
                    output = response.stdout + response.stderr
                    self.assertIn("Invalid project record 'fixture'", output)
                    self.assertNotIn("fixture-private-invalid-result", output)
                    self.assertNotIn("AssertionDefect", output)
                self.assertEqual(self.project_document(), document)
                self.assertEqual(self.runs(), [])
                self.assertEqual(self.git("rev-parse", "HEAD"), head)
                self.assertEqual(self.git("status", "--porcelain"), "")
        with sqlite3.connect(self.state / "state.sqlite3") as db:
            db.execute("UPDATE projects SET document=? WHERE name='fixture'", (original,))

    def test_corrupt_campaign_records_are_named_and_preserved_on_get_and_list(self):
        self.cli("fixture", "--offline", "--no-publish", "--wait")
        run = self.latest()
        corrupt_units = copy.deepcopy(run)
        corrupt_units["units"][0]["attempts"] = None
        corrupt_project = copy.deepcopy(run)
        corrupt_project["project_record"].pop("path")
        documents = ["{fixture-private-invalid-result", "null", "[]",
                     json.dumps({**run, "units": {}}), json.dumps(corrupt_units),
                     json.dumps(corrupt_project), json.dumps({**run, "path": ""}),
                     json.dumps({**run, "id": "different"})]
        for document in documents:
            with self.subTest(document=document[:40]):
                with sqlite3.connect(self.state / "state.sqlite3") as db:
                    db.execute("UPDATE runs SET document=? WHERE id=?", (document, run["id"]))
                for args in [("status", run["id"], "--json"), ("status", "--json"), ("resume", run["id"], "--wait")]:
                    response = self.cli(*args, expected=2)
                    output = response.stdout + response.stderr
                    self.assertIn(f"Invalid campaign record '{run['id']}'", output)
                    self.assertIn("registry data was preserved", output)
                    self.assertNotIn("fixture-private-invalid-result", output)
                    self.assertNotIn("AssertionDefect", output)
                with sqlite3.connect(self.state / "state.sqlite3") as db:
                    actual = db.execute("SELECT document FROM runs WHERE id=?", (run["id"],)).fetchone()[0]
                    self.assertEqual(actual, document)
        with sqlite3.connect(self.state / "state.sqlite3") as db:
            db.execute("UPDATE runs SET document=? WHERE id=?", (json.dumps(run), run["id"]))


if __name__ == "__main__":
    unittest.main()
