"""Fault-injection checks for the real Omnitest executable (stdlib only).

Run: python3 tests/runtime_recovery.py /absolute/path/to/omnitest
All Git commits and test effects are confined to TemporaryDirectory fixtures.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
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


class RuntimeRecovery(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="omnitest-runtime-")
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

    def tearDown(self):
        # A failed assertion must not leave the intentionally slow fixtures alive.
        if self.state.exists():
            for path in self.state.glob("runs/*/attempts/*/pid.json"):
                try:
                    meta = json.loads(path.read_text())
                    group = meta.get("group", 0)
                    if group > 1:
                        try:
                            os.killpg(group, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                    for key in ("worker_pid",):
                        pid = meta.get(key, 0)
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

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.repo, check=True,
                              capture_output=True, text=True).stdout.strip()

    def cli(self, *args, expected=0, timeout=30):
        result = subprocess.run([BINARY, *args], env=self.env,
                                capture_output=True, text=True, timeout=timeout)
        if expected is not None:
            self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        return result

    def runs(self):
        path = self.state / "state.sqlite3"
        if not path.exists():
            return []
        with sqlite3.connect(path) as db:
            return [json.loads(row[0]) for row in db.execute("SELECT document FROM runs ORDER BY created_at DESC,id DESC")]

    def latest(self):
        records = self.runs()
        return records[0] if records else None

    def persist_fixture_run(self, run):
        """Materialize an actual crash boundary without a timing-dependent kill."""
        with sqlite3.connect(self.state / "state.sqlite3") as db:
            db.execute("UPDATE runs SET status=?,document=? WHERE id=?",
                       (run["status"], json.dumps(run), run["id"]))

    def until(self, condition, timeout=12):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            value = condition()
            if value:
                return value
            time.sleep(0.03)
        self.fail(f"Condition did not become true; latest state: {self.latest()}")

    def finished(self):
        return self.until(lambda: self.latest() if self.latest() and self.latest().get("complete") else None)

    def setup_manifest(self, tests, **extra):
        document = {"schema_version": 1, "name": "fixture", "environment": {},
                    "prepare": [], "tests": tests, "suites": [],
                    "cleanup": {"paths": []}, "publication": {"enabled": False}}
        document.update(extra)
        (self.repo / ".omnitest.json").write_text(json.dumps(document))
        self.git("add", ".")
        self.git("commit", "-qm", "Fixture")
        self.cli("register", str(self.repo), "--name", "fixture")

    def unit(self, name, program, **extra):
        return {"id": name, "argv": [sys.executable, "-c", program], **extra}

    def start(self):
        self.cli("fixture", "--offline", "--no-publish")
        return self.until(self.latest)

    def resume_direct(self, run_id):
        # The internal entry point exercises runtime independently of CLI polling.
        return self.cli("__run", run_id, expected=None)

    def replace_during_run(self, card):
        # Never replace the build under test. Have the first task atomically
        # replace a private installation before returning to the controller.
        installed = self.base / "omnitest"
        shutil.copy2(BINARY, installed)
        candidate = self.base / "candidate"
        shutil.copy2(BINARY, candidate)
        original = installed.stat().st_ino
        marker = self.base / "executions"
        self.cli("set", "resource_limit", "upgrade=1")
        probe = self.base / "probe.py"
        probe.write_text("""import os, subprocess, sys
from pathlib import Path
base = Path(__file__).parent
step, original = sys.argv[1:]
if step == "first":
    os.replace(base / "candidate", base / "omnitest")
exe = os.environ["OMNITEST_LEASE_EXE"]
assert os.stat(exe).st_ino == int(original)
assert os.stat(f"/proc/{os.getppid()}/exe").st_ino == int(original)
lease = subprocess.run([exe, "--state", os.environ["OMNITEST_LEASE_STATE"], "lease", "upgrade"],
                       input="", text=True, capture_output=True, check=True, timeout=5)
assert lease.stdout.strip() == "granted"
with (base / "executions").open("a") as out:
    print(step, file=out)
""")
        steps = ["first", "second", "third"]
        tests = [{"id": step, "argv": [sys.executable, str(probe), step, str(original)]}
                 for step in steps]
        if card:
            (self.repo / "omnicard.json").write_text(json.dumps({
                "number": 1, "test_dir": True, "stop_on_error": False,
                "commands": [test["argv"] for test in tests]}))
        self.setup_manifest(tests)
        args = ["run", "fixture"] if card else ["fixture"]
        result = subprocess.run([installed, *args, "--offline", "--no-publish", "--wait"],
                                env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotEqual(installed.stat().st_ino, original)
        run = self.latest()
        self.assertEqual("card" in run, card)
        self.assertEqual([(u["status"], len(u["attempts"])) for u in run["units"]],
                         [("passed", 1)] * len(steps))
        self.assertEqual(marker.read_text().splitlines(), steps)

    def test_card_workers_survive_executable_replacement(self):
        self.replace_during_run(card=True)

    def test_detached_workers_survive_executable_replacement(self):
        self.replace_during_run(card=False)

    def test_child_crash_continues_independent_test(self):
        marker = self.base / "continued"
        self.setup_manifest([
            self.unit("crash", "import os,signal,resource; resource.setrlimit(resource.RLIMIT_CORE,(0,0)); os.kill(os.getpid(),signal.SIGSEGV)"),
            self.unit("next", f"from pathlib import Path; Path({str(marker)!r}).write_text('ok')"),
            self.unit("dependent", "raise RuntimeError('must never execute')", depends_on=["crash"]),
        ])
        self.start()
        run = self.finished()
        self.assertEqual(run["status"], "failed")
        self.assertEqual([u["status"] for u in run["units"]], ["crashed", "passed", "blocked"])
        self.assertEqual(run["units"][0]["attempts"][0]["signal"], signal.SIGSEGV)
        self.assertEqual(marker.read_text(), "ok")
        self.assertEqual(self.git("status", "--porcelain"), "")

    def controller_recovery(self, wait_for_result):
        marker = self.base / "starts"
        self.setup_manifest([
            self.unit("slow", f"import time; f=open({str(marker)!r},'a'); f.write('start\\n'); f.close(); time.sleep(0.8)")
        ])
        run = self.start()
        self.until(marker.exists)
        run = self.latest()
        os.kill(run["controller_pid"], signal.SIGKILL)
        self.until(lambda: not alive(run["controller_pid"]))
        if wait_for_result:
            result_path = Path(run["units"][0]["attempts"][0]["result_path"])
            self.until(result_path.exists)
        result = self.resume_direct(run["id"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        final = self.latest()
        self.assertEqual(final["status"], "passed")
        self.assertEqual(len(final["units"][0]["attempts"]), 1)
        self.assertEqual(marker.read_text().splitlines(), ["start"])

    def test_controller_death_reattaches_to_live_worker(self):
        self.controller_recovery(False)

    def test_durable_result_wins_after_controller_death(self):
        self.controller_recovery(True)

    def test_wait_recovers_controller_death_without_a_service(self):
        marker = self.base / "starts"
        self.setup_manifest([
            self.unit("slow", f"import time; f=open({str(marker)!r},'a'); f.write('start\\n'); f.close(); time.sleep(0.9)")
        ])
        waiter = subprocess.Popen(
            [BINARY, "fixture", "--offline", "--no-publish", "--wait"],
            env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            self.until(marker.exists)
            run = self.latest()
            os.kill(run["controller_pid"], signal.SIGKILL)
            stdout, stderr = waiter.communicate(timeout=20)
            self.assertEqual(waiter.returncode, 0, stdout + stderr)
            final = self.latest()
            self.assertEqual(final["status"], "passed")
            self.assertTrue(final["complete"])
            self.assertEqual(len(final["units"][0]["attempts"]), 1)
            self.assertEqual(marker.read_text().splitlines(), ["start"])
        finally:
            if waiter.poll() is None:
                waiter.kill()
                waiter.communicate(timeout=5)

    def pending_finalization(self):
        marker = self.base / "starts"
        generated = self.repo / "generated"
        program = ("from pathlib import Path; "
                   f"p=Path({str(marker)!r}); p.write_text(p.read_text()+'start\\n' if p.exists() else 'start\\n'); "
                   "Path('generated').mkdir(exist_ok=True); Path('generated/output').write_text('result')")
        self.setup_manifest([self.unit("test", program)], cleanup={"paths": ["generated"]})
        self.start()
        run = self.finished()
        self.until(lambda: not alive(run["controller_pid"]))
        self.assertEqual(run["status"], "passed")
        self.assertFalse(generated.exists())
        # This is the durable state after campaign_finished, before finalize.
        # It is indistinguishable from a controller crash at that boundary.
        generated.mkdir()
        (generated / "output").write_text("result")
        run.update(complete=False, execution_complete=True, cleanup_done=False,
                   cleanup_status="pending", controller_pid=0, controller_identity="")
        self.persist_fixture_run(run)
        return run, marker, generated

    def test_resume_finishes_cleanup_after_execution_was_sealed(self):
        run, marker, generated = self.pending_finalization()
        self.cli("resume", run["id"], "--wait", timeout=20)
        final = self.latest()
        self.assertTrue(final["complete"])
        self.assertTrue(final["cleanup_done"])
        self.assertFalse(generated.exists())
        self.assertEqual(marker.read_text().splitlines(), ["start"])
        self.assertEqual(len(final["units"][0]["attempts"]), 1)

    def test_active_worker_lock_keeps_finalization_resumable(self):
        run, marker, generated = self.pending_finalization()
        lock_name = "worker-" + hashlib.sha1(b"fixture").hexdigest() + ".lock"
        with (self.state / "locks" / lock_name).open("a+") as held_lock:
            fcntl.flock(held_lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.resume_direct(run["id"])
            blocked = self.latest()
            self.assertTrue(blocked["execution_complete"])
            self.assertFalse(blocked["complete"])
            self.assertEqual(blocked["status"], "passed")
            self.assertEqual(blocked["cleanup_status"], "blocked_active_worker")
            self.assertTrue(generated.exists())
            self.assertEqual(marker.read_text().splitlines(), ["start"])
            fcntl.flock(held_lock.fileno(), fcntl.LOCK_UN)
        self.cli("resume", run["id"], "--wait", timeout=20)
        final = self.latest()
        self.assertTrue(final["complete"])
        self.assertTrue(final["cleanup_done"])
        self.assertFalse(generated.exists())
        self.assertEqual(marker.read_text().splitlines(), ["start"])
        self.assertEqual(len(final["units"][0]["attempts"]), 1)

    def test_inherited_environment_drift_blocks_mixed_campaign(self):
        marker = self.base / "observed-environments"
        self.env["OMNITEST_REVIEW_MODE"] = "A"
        first = ("import os,time; "
                 f"f=open({str(marker)!r},'a'); f.write('one:'+os.environ['OMNITEST_REVIEW_MODE']+'\\n'); "
                 "f.close(); time.sleep(0.7)")
        second = ("import os; "
                  f"f=open({str(marker)!r},'a'); f.write('two:'+os.environ['OMNITEST_REVIEW_MODE']+'\\n'); f.close()")
        self.setup_manifest([self.unit("one", first), self.unit("two", second)],
                            environment={"inherit": ["OMNITEST_REVIEW_MODE"]})
        self.start()
        self.until(marker.exists)
        run = self.latest()
        os.kill(run["controller_pid"], signal.SIGKILL)
        self.until(lambda: not alive(run["controller_pid"]))
        self.until(Path(run["units"][0]["attempts"][0]["result_path"]).exists)
        self.env["OMNITEST_REVIEW_MODE"] = "B"
        result = self.cli("resume", run["id"], "--wait", expected=None, timeout=20)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotEqual(self.latest()["status"], "passed")
        self.assertEqual(marker.read_text().splitlines(), ["one:A"])
        self.env["OMNITEST_REVIEW_MODE"] = "A"
        self.cli("resume", run["id"], "--wait", timeout=20)
        self.assertEqual(self.latest()["status"], "passed")
        self.assertEqual(marker.read_text().splitlines(), ["one:A", "two:A"])
        self.assertEqual(len(self.latest()["units"][0]["attempts"]), 1)

    def test_worker_death_kills_orphan_before_bounded_replay(self):
        marker = self.base / "starts"
        self.setup_manifest([
            self.unit("slow", f"import time; f=open({str(marker)!r},'a'); f.write('start\\n'); f.close(); time.sleep(0.8)", max_attempts=2)
        ])
        self.start()
        self.until(marker.exists)
        run = self.latest()
        attempt = run["units"][0]["attempts"][0]
        meta = json.loads(Path(attempt["pid_path"]).read_text())
        os.kill(meta["worker_pid"], signal.SIGKILL)
        final = self.finished()
        self.assertEqual(final["status"], "passed")
        self.assertEqual([a["status"] for a in final["units"][0]["attempts"]], ["interrupted", "passed"])
        self.assertFalse(alive(meta["task_pid"]))
        self.assertEqual(marker.read_text().splitlines(), ["start", "start"])

    def test_timeout_removes_descendants_and_continues(self):
        descendant = self.base / "descendant"
        marker = self.base / "continued"
        program = ("import subprocess,sys,time; "
                   "p=subprocess.Popen([sys.executable,'-c','import time; time.sleep(30)']); "
                   f"open({str(descendant)!r},'w').write(str(p.pid)); time.sleep(30)")
        self.setup_manifest([
            self.unit("timeout", program, timeout_seconds=1),
            self.unit("next", f"open({str(marker)!r},'w').write('ok')"),
        ])
        self.start()
        run = self.finished()
        self.assertEqual(run["status"], "failed")
        self.assertEqual(run["units"][0]["status"], "timeout")
        self.assertFalse(alive(int(descendant.read_text())))
        self.assertTrue(marker.exists())

    def test_orphan_descendant_is_found_after_leader_exits_and_closes_fds(self):
        descendant = self.base / "descendant"
        trigger = self.base / "release-parent"
        next_marker = self.base / "next"
        program = ("import subprocess,sys,time; from pathlib import Path; "
                   "p=subprocess.Popen([sys.executable,'-c','import time; time.sleep(30)'],close_fds=True); "
                   f"Path({str(descendant)!r}).write_text(str(p.pid)); "
                   f"exec(\"while not Path({str(trigger)!r}).exists(): time.sleep(0.02)\")")
        self.setup_manifest([
            self.unit("orphan", program),
            self.unit("next", f"open({str(next_marker)!r},'w').write('ok')"),
        ])
        self.start()
        self.until(descendant.exists)
        run = self.latest()
        meta = json.loads(Path(run["units"][0]["attempts"][0]["pid_path"]).read_text())
        os.kill(run["controller_pid"], signal.SIGKILL)
        os.kill(meta["worker_pid"], signal.SIGKILL)
        self.until(lambda: not alive(run["controller_pid"]) and not alive(meta["worker_pid"]))
        trigger.write_text("exit")
        self.until(lambda: not alive(meta["task_pid"]))
        self.assertTrue(alive(int(descendant.read_text())))
        self.resume_direct(run["id"])
        self.assertFalse(alive(int(descendant.read_text())))
        self.assertTrue(next_marker.exists())
        self.assertEqual(self.latest()["units"][0]["status"], "interrupted")

    def test_source_drift_blocks_further_execution_and_resume_needs_restoration(self):
        started = self.base / "started"
        next_marker = self.base / "next"
        self.setup_manifest([
            self.unit("slow", f"import time; open({str(started)!r},'w').write('ok'); time.sleep(0.5)"),
            self.unit("next", f"open({str(next_marker)!r},'w').write('ok')"),
        ])
        self.start()
        self.until(started.exists)
        (self.repo / "source.txt").write_text("modified\n")
        run = self.finished()
        self.assertEqual(run["status"], "interrupted")
        self.assertFalse(run["execution_complete"])
        self.assertFalse(next_marker.exists())
        self.assertEqual(run["publication"]["status"], "pending")
        (self.repo / "source.txt").write_text("original\n")
        result = self.resume_direct(run["id"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.latest()["status"], "passed")
        self.assertEqual(len(self.latest()["units"][0]["attempts"]), 1)
        self.assertTrue(next_marker.exists())

    def test_explicit_stop_retains_resumable_state(self):
        marker = self.base / "starts"
        next_marker = self.base / "next"
        self.setup_manifest([
            self.unit("slow", f"import time; f=open({str(marker)!r},'a'); f.write('start\\n'); f.close(); time.sleep(0.7)", max_attempts=2),
            self.unit("next", f"open({str(next_marker)!r},'w').write('ok')"),
        ])
        self.start()
        self.until(marker.exists)
        self.cli("stop", "fixture")
        stopped = self.finished()
        self.assertEqual(stopped["status"], "interrupted")
        self.assertFalse(stopped["execution_complete"])
        self.assertFalse(next_marker.exists())
        self.cli("resume", "fixture", "--wait")
        self.assertEqual(self.latest()["status"], "passed")
        self.assertEqual(marker.read_text().splitlines(), ["start", "start"])
        self.assertTrue(next_marker.exists())

    def test_completed_card_does_not_hide_interrupted_manifest_campaign(self):
        started = self.base / "started"
        self.setup_manifest([self.unit("recover",
            f"import pathlib,time; p=pathlib.Path({str(started)!r}); "
            "first=not p.exists(); p.touch(); time.sleep(20 if first else 0)", max_attempts=2)])
        self.start()
        self.until(started.exists)
        self.cli("stop", "fixture")
        previous = self.finished()
        self.assertEqual(previous["status"], "interrupted")
        # A local numbered contract outside the checkout leaves the frozen
        # manifest inputs unchanged. It can complete in between two attempts.
        (self.repo.parent / "testcard-1.json").write_text(json.dumps(
            {"command": ["true"], "test_dir": True}))
        card, = json.loads(self.cli("run", "--wait", "--offline", "--no-publish", "--json").stdout)
        self.assertEqual(card["status"], "passed")
        resumed = json.loads(self.cli("fixture", "--wait", "--offline", "--json").stdout)
        self.assertEqual(resumed["id"], previous["id"])
        self.assertEqual(resumed["status"], "passed")
        self.assertEqual(len(self.runs()), 2)

    def test_wrong_toolchain_version_blocks_before_tests(self):
        marker = self.base / "must-not-run"
        self.setup_manifest([
            self.unit("test", f"open({str(marker)!r},'w').write('bad')"),
        ], toolchains={"python": "0.0"})
        self.start()
        run = self.finished()
        self.assertEqual(run["status"], "blocked")
        self.assertFalse(run["toolchains"]["ok"])
        self.assertEqual(run["units"][0]["attempts"], [])
        self.assertFalse(marker.exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
