"""Real, local Linux flock tests; no tmux, network or model calls."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

PROBE = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "bin/capacity-probe").resolve()
BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "bin/omnitest").resolve()


class Capacity(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="omni-capacity-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.config = self.root / "config.json"
        self.config.write_text(json.dumps({"max_parallelism": 10, "roots": []}))

    def start(self, width, *args):
        process = subprocess.Popen([PROBE, self.root, str(width), *args],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(self.close, process)
        self.assertEqual(process.stdout.readline().strip(), "admitted")
        return process

    @staticmethod
    def close(p):
        if p.poll() is None:
            try: p.communicate("\n", timeout=3)
            except subprocess.TimeoutExpired:
                p.kill()
                p.communicate()
        for f in (p.stdin, p.stdout, p.stderr):
            if f and not f.closed: f.close()

    def attempt(self, width):
        return subprocess.run([PROBE, self.root, str(width)], input="\n",
            text=True, capture_output=True, timeout=5)

    def test_weighted_global_limit_and_atomic_release(self):
        a = self.start(6)
        b = self.start(4)
        self.assertEqual(self.attempt(1).returncode, 75)
        self.close(b)
        self.assertEqual(self.attempt(5).returncode, 75)
        self.assertEqual(self.attempt(4).returncode, 0)
        self.close(a)
        self.assertEqual(self.attempt(10).returncode, 0)

    def test_lowering_capacity_counts_old_high_slots(self):
        a = self.start(6)
        b = self.start(4)
        self.close(a)
        self.config.write_text(json.dumps({"max_parallelism": 3, "roots": []}))
        self.assertEqual(self.attempt(1).returncode, 75)
        self.close(b)
        self.assertEqual(self.attempt(3).returncode, 0)

    def test_inherited_lease_survives_parent_exit(self):
        a = self.start(10, "inherit")
        self.assertEqual(a.wait(timeout=2), 0)
        self.assertEqual(self.attempt(1).returncode, 75)
        deadline = time.monotonic() + 4
        while self.attempt(10).returncode != 0:
            self.assertLess(time.monotonic(), deadline)
            time.sleep(.05)

    def test_real_manifest_worker_receives_grant_and_waits(self):
        def cli(*args):
            result = subprocess.run([BINARY, "--state", self.root, *args], text=True,
                                    capture_output=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            return result
        projects = self.root / "work"
        projects.mkdir()
        for name, width in (("alpha", 6), ("beta", 4), ("gamma", 1)):
            path = projects / name
            path.mkdir()
            (path / ".omnitest.json").write_text(json.dumps({
                "schema_version": 1, "name": name,
                "tests": [{"id":"width", "argv":["python3","probe.py",str(width)],
                           "timeout_seconds":10}], "publication":{"enabled":False}
            }))
            # Record outside the checkout so frozen source verification remains intact.
            (path / "probe.py").write_text(
                "import os,sys,time,pathlib\n"
                "assert os.environ['OMNITEST_PARALLELISM']==sys.argv[1]\n"
                "assert len(os.environ['OMNITEST_CAPACITY_FDS'].split(','))==int(sys.argv[1])\n"
                f"p=pathlib.Path({str(projects / (name + '.started'))!r}); p.touch()\n"
                f"until=time.monotonic()+8\nwhile not pathlib.Path({str(projects / 'release')!r}).exists():\n"
                "    if time.monotonic()>until: raise RuntimeError('fixture timed out')\n"
                "    time.sleep(.025)\n")
            for command in (["init","-q"],["config","user.email","test@example.invalid"],
                            ["config","user.name","Test"],["add","."],["commit","-qm","fixture"]):
                subprocess.run(["git","-C",path,*command],check=True)
            cli("register",path,"--name",name)
            report=json.loads(cli("config",name,"parallelism",str(width)).stdout)
            self.assertEqual(report["parallelism"],width)
        def wait_for(path):
            deadline=time.monotonic()+6
            while not path.exists():
                self.assertLess(time.monotonic(),deadline,f"Missing {path}")
                time.sleep(.05)
        try:
            cli("alpha","--offline","--no-publish")
            wait_for(projects/"alpha.started")
            cli("beta","--offline","--no-publish")
            wait_for(projects/"beta.started")
            cli("gamma","--offline","--no-publish")
            time.sleep(.5)
            self.assertFalse((projects/"gamma.started").exists())
            (projects/"release").touch()
            wait_for(projects/"gamma.started")
            for name in ("alpha","beta","gamma"):
                deadline=time.monotonic()+5
                while True:
                    status=json.loads(cli("status",name,"--json").stdout)
                    if status["complete"]:
                        self.assertEqual(status["status"],"passed")
                        break
                    self.assertLess(time.monotonic(),deadline)
                    time.sleep(.05)
        finally:
            (projects/"release").touch()

    def test_config_api_validates_bounds(self):
        def cli(*args):
            return subprocess.run([BINARY, "--state", self.root, *args], text=True,
                                  capture_output=True, timeout=5)
        self.assertEqual(cli("set", "max_parallelism", "10").returncode, 0)
        self.assertNotEqual(cli("set", "max_parallelism", "0").returncode, 0)
        self.assertNotEqual(cli("set", "max_parallelism", "65").returncode, 0)
        self.assertEqual(json.loads(self.config.read_text())["max_parallelism"], 10)


if __name__ == "__main__":
    unittest.main()
