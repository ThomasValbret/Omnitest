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

    def attempt(self, width, *args):
        return subprocess.run([PROBE, self.root, str(width), *args], input="\n",
            text=True, capture_output=True, timeout=5)

    def test_named_resources_independent_of_test_slots_and_each_other(self):
        def cli(*args,code=0):
            p=subprocess.run([BINARY,"--state",self.root,*args],
                             text=True,capture_output=True,timeout=5)
            self.assertEqual(p.returncode,code,p.stdout+p.stderr)
            return p
        cli("set","max_parallelism","1")
        cli("set","resource_limit","inference-ollama=2")
        cli("set","resource_limit","other=1")
        self.assertEqual(json.loads(cli("lease","inference-ollama","--check").stdout)["capacity"],2)
        def lease(name):
            p=subprocess.Popen([BINARY,"--state",self.root,"lease",name],
                stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
            self.addCleanup(self.close,p)
            self.assertEqual(p.stdout.readline().strip(),"granted")
            return p
        worker=self.start(1)
        a,b=lease("inference-ollama"),lease("inference-ollama")
        other=lease("other")
        cli("lease","inference-ollama",code=75)
        cli("lease","other",code=75)
        self.assertEqual(self.attempt(1).returncode,75)
        # Lowering the resource cap never revokes existing high slots.
        cli("set","resource_limit","inference-ollama=1")
        self.close(a)
        cli("lease","inference-ollama",code=75)
        self.close(b)
        cli("lease","inference-ollama")
        # A dead holder releases the OS lock without affecting test capacity.
        other.kill()
        other.wait(timeout=5)
        cli("lease","other")
        cli("lease","missing","--check",code=2)
        cli("set","resource_limit","bad/name=1",code=2)
        cli("set","resource_limit","other=unset")
        cli("lease","other","--check",code=2)
        self.close(worker)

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

    def test_model_saturation_does_not_consume_ordinary_test_slots(self):
        self.config.write_text(json.dumps({"max_parallelism": 2, "max_model_parallelism": 10, "roots": []}))
        agent = self.start(1,"models=10")
        self.assertEqual(self.attempt(1,"models=1").returncode,75)
        # Repeated rejected model admissions must release the temporary test slot.
        ordinary = self.start(1)
        self.assertEqual(self.attempt(1).returncode,75)
        self.close(agent)
        agent2 = self.start(1,"models=10")
        self.close(ordinary)
        self.assertEqual(self.attempt(1).returncode,0)
        self.close(agent2)

    def test_test_saturation_never_reserves_model_capacity(self):
        self.config.write_text(json.dumps({"max_parallelism": 2, "max_model_parallelism": 10, "roots": []}))
        ordinary = self.start(2)
        self.assertEqual(self.attempt(1,"models=10").returncode,75)
        self.close(ordinary)
        self.assertEqual(self.attempt(1,"models=10").returncode,0)

    def test_inherited_model_and_test_leases_survive_parent_exit(self):
        self.config.write_text(json.dumps({"max_parallelism": 2, "max_model_parallelism": 10, "roots": []}))
        owner = self.start(1,"models=10","inherit")
        self.assertEqual(owner.wait(timeout=2),0)
        self.assertEqual(self.attempt(1,"models=1").returncode,75)
        self.assertEqual(self.attempt(2).returncode,75)
        self.assertEqual(self.attempt(1).returncode,0)
        deadline = time.monotonic()+4
        while self.attempt(2,"models=10").returncode!=0:
            self.assertLess(time.monotonic(),deadline)
            time.sleep(.05)

    def test_lowering_model_cap_counts_leases_above_new_limit(self):
        self.config.write_text(json.dumps({"max_parallelism": 4, "max_model_parallelism": 10, "roots": []}))
        a = self.start(1,"models=6")
        b = self.start(1,"models=4")
        self.close(a)
        self.config.write_text(json.dumps({"max_parallelism": 4, "max_model_parallelism": 3, "roots": []}))
        self.assertEqual(self.attempt(1,"models=1").returncode,75)
        self.assertEqual(self.attempt(1).returncode,0)
        self.close(b)
        self.assertEqual(self.attempt(1,"models=3").returncode,0)

    def test_real_worker_model_grant_allows_offline_campaign_while_model_queued(self):
        # Exercise the actual __worker fork/exec, scoped to synthetic local
        # fixture plans, independently of tmux availability. plans.py also
        # tests the full approved-recipe path with real tmux on CI.
        self.config.write_text(json.dumps({"max_parallelism": 2, "max_model_parallelism": 10, "roots": []}))
        def cli(*args):
            p = subprocess.run([BINARY,"--state",self.root,*args],
                               capture_output=True,text=True,timeout=10)
            self.assertEqual(p.returncode,0,p.stdout+p.stderr)
            return p
        def repo(name,argv):
            path = self.root/name
            path.mkdir()
            (path/".omnitest.json").write_text(json.dumps({
                "schema_version":1,"name":name,
                "tests":[{"id":"probe","argv":argv,"timeout_seconds":20}],
                "publication":{"enabled":False}}))
            for command in (["init","-q"],["config","user.email","test@example.invalid"],
                            ["config","user.name","Test"],["add","."],["commit","-qm","fixture"]):
                subprocess.run(["git","-C",path,*command],check=True)
            return path
        def model(name,width,registered_name=None):
            directory = self.root/"fixtures"/name
            directory.mkdir(parents=True)
            (directory/"plan.json").write_text("{}")
            started = directory/"started"
            release = directory/"release"
            # Ensure descriptors are actual open inherited OS locks and both
            # old/new environment contracts agree with the admission.
            script = (
                "import os,pathlib,sys,time\n"
                "assert os.environ['OMNITEST_PARALLELISM']==sys.argv[1]\n"
                "assert os.environ['OMNITEST_MODEL_PARALLELISM']==sys.argv[1]\n"
                "assert os.environ['OMNITEST_TEST_PARALLELISM']=='1'\n"
                "test=os.environ['OMNITEST_TEST_CAPACITY_FDS'].split(',')\n"
                "models=os.environ['OMNITEST_MODEL_CAPACITY_FDS'].split(',')\n"
                "allfds=os.environ['OMNITEST_CAPACITY_FDS'].split(',')\n"
                "assert len(test)==1 and len(models)==int(sys.argv[1])\n"
                "assert len(set(allfds))==len(allfds)==len(test)+len(models)\n"
                "assert set(allfds)==set(test+models)\n"
                "for fd in allfds: os.fstat(int(fd))\n"
                "pathlib.Path(sys.argv[2]).touch()\n"
                "until=time.monotonic()+15\n"
                "while not pathlib.Path(sys.argv[3]).exists():\n"
                "    if time.monotonic()>until: raise RuntimeError('fixture timed out')\n"
                "    time.sleep(.025)\n"
            )
            path = repo(name,["python3","-c",script,str(width),str(started),str(release)])
            spec = directory/"spec.json"
            args = [PROBE,self.root,"fixture-spec",path,directory,spec,registered_name or name,str(width)]
            if registered_name is not None:
                args.append("independent")
            subprocess.run(args,check=True,timeout=5)
            worker = subprocess.Popen([BINARY,"--state",self.root,"__worker",spec],
                stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
            self.addCleanup(self.close,worker)
            self.addCleanup(release.touch)
            return directory,worker
        def wait_for(path):
            deadline=time.monotonic()+6
            while not path.exists():
                self.assertLess(time.monotonic(),deadline,f"Missing {path}")
                time.sleep(.025)
        a,ap = model("model-a",10)
        wait_for(a/"started")
        b,bp = model("model-b",1)
        wait_for(b/"pid.json")
        deadline=time.monotonic()+5
        while not json.loads((b/"pid.json").read_text()).get("capacity_waiting"):
            self.assertLess(time.monotonic(),deadline)
            time.sleep(.025)
        self.assertFalse((b/"started").exists())
        local = repo("nimml",["python3","-c",
            "import os; assert os.environ['OMNITEST_TEST_PARALLELISM']=='1'; assert os.environ['OMNITEST_MODEL_PARALLELISM']=='0'"])
        cli("register",local,"--name","nimml")
        cli("nimml","--offline","--no-publish","--wait")
        self.assertFalse((b/"started").exists())
        self.assertIsNone(ap.poll())
        (a/"release").touch()
        self.assertEqual(ap.wait(timeout=5),0)
        wait_for(b/"started")
        (b/"release").touch()
        self.assertEqual(bp.wait(timeout=5),0)
        for directory,width in [(a,10),(b,1)]:
            receipt=json.loads((directory/"result.json").read_text())
            self.assertEqual(receipt["status"],"passed")
            self.assertEqual(receipt["parallelism"],1)
            self.assertEqual(receipt["model_parallelism"],width)
        self.assertGreater(json.loads((b/"result.json").read_text())["capacity_wait_ms"],0)

        # The checkout-specific locks from the independent-cohort change
        # must allow two workers with the same registered project identity,
        # while the common model pool still limits their aggregate width.
        c,cp = model("isolated-c",8,"same-project")
        d,dp = model("isolated-d",2,"same-project")
        wait_for(c/"started")
        wait_for(d/"started")
        self.assertIsNone(cp.poll())
        self.assertIsNone(dp.poll())
        for directory,worker,width in [(c,cp,8),(d,dp,2)]:
            (directory/"release").touch()
            self.assertEqual(worker.wait(timeout=5),0)
            receipt=json.loads((directory/"result.json").read_text())
            self.assertEqual((receipt["status"],receipt["parallelism"],receipt["model_parallelism"]),
                             ("passed",1,width))

    def test_abandon_stopped_manifest_without_replaying(self):
        def cli(*args, code=0):
            p = subprocess.run([BINARY, "--state", self.root, *args], text=True,
                               capture_output=True, timeout=15)
            self.assertEqual(p.returncode, code, p.stdout + p.stderr)
            return p
        path = self.root / "project"
        path.mkdir()
        signal = self.root / "started"
        (path / ".omnitest.json").write_text(json.dumps({
            "schema_version": 1, "name": "demo",
            "tests": [
                {"id": "first", "argv": ["python3", "-c",
                   f"import pathlib,time; pathlib.Path({str(signal)!r}).touch(); time.sleep(20)"]},
                {"id": "next", "argv": ["python3", "-c", "raise RuntimeError('must never run')"]}
            ], "publication": {"enabled": False}}))
        for command in (["init","-q"],["config","user.email","test@example.invalid"],
                        ["config","user.name","Test"],["add","."],["commit","-qm","fixture"]):
            subprocess.run(["git","-C",path,*command],check=True)
        cli("register",path,"--name","demo")
        cli("demo","--offline")
        deadline = time.monotonic() + 8
        while not signal.exists():
            self.assertLess(time.monotonic(),deadline)
            time.sleep(.05)
        run = json.loads(cli("status","demo","--json").stdout)
        ident = run["id"]
        cli("abandon",ident,code=2)
        cli("stop",ident)
        deadline = time.monotonic() + 8
        while True:
            state = json.loads(cli("status",ident,"--json").stdout)
            if state["complete"] and state["status"] == "interrupted": break
            self.assertLess(time.monotonic(),deadline,state)
            time.sleep(.05)
        self.assertFalse(state["execution_complete"])
        cli("abandon",ident)
        state = json.loads(cli("status",ident,"--json").stdout)
        self.assertTrue(state["execution_complete"])
        self.assertTrue(state["abandoned"])
        cli("config","demo","parallelism","2")
        cli("resume",ident,"--wait",code=2)
        cli("abandon",ident)
        report = json.loads((self.root/"runs"/ident/"reports"/"report.json").read_text())
        self.assertTrue(report["abandoned"])
        self.assertEqual(report["status"],"interrupted")
        self.assertTrue((self.root/"runs"/ident/"reports"/"sealed.json").exists())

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
                "assert os.environ['OMNITEST_TEST_PARALLELISM']==sys.argv[1]\n"
                "assert os.environ['OMNITEST_MODEL_PARALLELISM']=='0'\n"
                "assert os.environ['OMNITEST_MODEL_CAPACITY_FDS']==''\n"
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
        self.assertEqual(cli("set","max_model_parallelism","4").returncode,0)
        self.assertNotEqual(cli("set","max_model_parallelism","0").returncode,0)
        self.assertNotEqual(cli("set","max_model_parallelism","65").returncode,0)
        config = json.loads(self.config.read_text())
        self.assertEqual(config["max_parallelism"],10)
        self.assertEqual(config["max_model_parallelism"],4)


if __name__ == "__main__":
    unittest.main()
