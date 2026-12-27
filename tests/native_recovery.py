"""Native protocol crash checks with real tmux and a deterministic offline adapter.

No provider, credential, or network request is used. Ledger counters model the
native runner contract; the separate NimAgent bridge tests exercise its formats.
"""
import copy
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

BINARY = str(Path(sys.argv.pop(1)).resolve()) if len(sys.argv) > 1 else str(Path("bin/omnitest").resolve())
TMUX = os.environ.get("OMNITEST_TEST_TMUX") or shutil.which("tmux")
def require_real_tmux():
    if not TMUX:
        raise RuntimeError("These tests require a real tmux 3.2+ executable in PATH")
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM):
            pass
    except OSError as error:
        raise RuntimeError(
            f"Native recovery tests cannot start: this executor rejects Unix sockets "
            f"({error.strerror}). Real tmux is mandatory; no native test was skipped or passed."
        ) from error

ADAPTER = r'''
import argparse, fcntl, hashlib, json, os, signal, sys, time
from pathlib import Path

def atomic(path, value):
    path=Path(path); path.parent.mkdir(parents=True,exist_ok=True)
    temporary=path.with_name(path.name+'.tmp-'+str(os.getpid()))
    with temporary.open('w') as stream:
        json.dump(value,stream); stream.flush(); os.fsync(stream.fileno())
    os.replace(temporary,path)
    fd=os.open(path.parent,os.O_RDONLY); os.fsync(fd); os.close(fd)

def identity(pid):
    try:
        raw=Path('/proc/'+str(pid)+'/stat').read_text(); fields=raw[raw.rfind(')')+2:].split()
        if fields[0] in ('Z','X'): return ''
        return str(pid)+':'+Path('/proc/sys/kernel/random/boot_id').read_text().strip()+':'+fields[19]
    except (OSError,ValueError): return ''

args=argparse.ArgumentParser(); args.add_argument('--request'); args.add_argument('--response'); args=args.parse_args()
request=json.loads(Path(args.request).read_text()); op=request['operation']
output=Path(request['parameters'].get('external_output',request['execution']['output']))
control=Path(request['parameters']['control']); mode=request['parameters'].get('mode','normal')
state_path=output/'state.json'
state=json.loads(state_path.read_text()) if state_path.exists() else {'phase':'planned','calls':0,'holds':0,'start':0,'resume':0,'pid':0}
native_id='fixture-'+hashlib.sha256(str(output).encode()).hexdigest()[:20]
plan_hash=hashlib.sha256(json.dumps(request['parameters'],sort_keys=True).encode()).hexdigest()
source=request['source_sha']
data={}
error=None

def snapshot():
    complete=state['phase']=='completed'
    live=identity(state.get('pid',0))
    return {'execution':{'state':state['phase'],'complete':complete,'resumable':not complete,
                        'live_processes':[{'pid':state['pid'],'identity':'' if mode=='external_unverified' else live,
                                           'verified':mode!='external_unverified'}] if live else []},
            'harness':{'qualified':complete,'source_clean':True,'invalid_harness':False},
            'results':{'counts':{'passed':0 if mode=='business_failed' else int(complete),
                                 'failed':int(complete and mode=='business_failed'),
                                 'blocked':int(state['phase']=='blocked'),'indeterminate':state['holds'],
                                 'not_started':int(state['calls']==0)},'total':1},
            'budget':{'providers':{'fixture':{'physical_posts':state['calls'],'holds':state['holds'],
                                              'spent_micro_usd':100*state['calls'],'ceiling_micro_usd':1000}}},
            'publication':{'state':'disabled'},'references':{'campaign_id':native_id}}

def recovery():
    live=identity(state.get('pid',0))
    if state['phase']=='completed': return {'action':'finalize','allowed':False,'reason_code':'complete'}
    if live: return {'action':'observe','allowed':False,'reason_code':'owned_process'}
    if state['phase']=='paused' and not request.get('resume_requested'):
        return {'action':'blocked','allowed':False,'reason_code':'user_paused'}
    if state['holds'] or mode=='budget_blocked':
        return {'action':'blocked','allowed':False,'reason_code':'uncertain_hold' if state['holds'] else 'budget_exhausted'}
    return {'action':'resume','allowed':True,'reason_code':'safe_native_continuation'}

try:
    if 'OPENAI_API_KEY' in os.environ: raise RuntimeError('unfiltered_environment')
    if op=='describe':
        caps={key:True for key in ['describe','plan','prepare','start','status','reconcile','resume','stop','export','publish','idempotent_start']}
        caps.update({'no_publish':mode!='no_no_publish','financial_authority':'fixture','credential_mode':'delegated'})
        data={'capabilities':caps}
    elif op=='plan':
        if not state_path.exists(): atomic(state_path,state)
        data['execution']={'repository':request['execution']['repository'],'python':sys.executable,
                           'argv':[sys.executable,str(Path(__file__).resolve())],'output':str(output)}
    elif op=='prepare':
        state['prepare']=state.get('prepare',0)+1
        if state['phase']=='planned': state['phase']='prepared'
        atomic(state_path,state)
    elif op=='status':
        pass  # The shared snapshot below is a read-only observation.
    elif op=='reconcile':
        marker=control/'crashed-after-prepare.json'
        if mode=='crash_after_prepare' and state['phase']=='prepared' and request['generation']>0 and not marker.exists():
            parent=os.getppid()
            ready_path=Path(request['ownership']['permit_path']).parent/('tmux-ready-'+str(request['generation'])+'.json')
            ready=json.loads(ready_path.read_text())
            command=Path('/proc/'+str(parent)+'/cmdline').read_bytes().split(b'\0')
            if command[-1:]==[b'']: command.pop()
            expected=[b'__native-run',request['run_id'].encode(),str(request['generation']).encode()]
            if parent<=1 or parent!=ready['pid'] or identity(parent)!=ready['identity'] or command[-3:]!=expected:
                raise RuntimeError('unproven_fixture_controller')
            atomic(marker,{'pid':parent,'identity':ready['identity'],'generation':request['generation']})
            os.kill(parent,signal.SIGKILL)
        if state['phase']=='running' and not identity(state.get('pid',0)):
            state['phase']='blocked' if state['holds'] else 'interrupted'; state['pid']=0; atomic(state_path,state)
        data['recovery']=recovery()
    elif op in ('start','resume'):
        own=request['ownership']; gate=os.open(own['gate_path'],os.O_CREAT|os.O_RDWR,0o600)
        fcntl.flock(gate,fcntl.LOCK_EX)
        lifetime=os.open(own['lock_path'],os.O_CREAT|os.O_RDWR,0o600)
        fcntl.flock(lifetime,fcntl.LOCK_EX|fcntl.LOCK_NB)
        permit=json.loads(Path(own['permit_path']).read_text())
        for key in ('run_id','generation','native_campaign_id','source_sha','plan_sha256'):
            if permit.get(key)!=request.get(key): raise RuntimeError('identity_mismatch')
        if not permit.get('allowed'): raise RuntimeError('permit_denied')
        atomic(own['receipt_path'],{'run_id':request['run_id'],'generation':request['generation'],
                                  'pid':os.getpid(),'identity':identity(os.getpid())})
        fcntl.flock(gate,fcntl.LOCK_UN); os.close(gate)
        if mode=='budget_blocked' or state['holds']: raise RuntimeError('budget_blocked')
        if op=='start' and state['start']: raise RuntimeError('duplicate_start')
        state[op]+=1; state['phase']='running'; state['pid']=os.getpid()
        if state['calls']==0: state['calls']=1; state['holds']=1
        atomic(state_path,state)
        if op=='resume':
            try: (output/'stop').unlink()
            except FileNotFoundError: pass
        while not (control/'release').exists() and not (output/'stop').exists(): time.sleep(.025)
        if (output/'stop').exists(): state['phase']='paused'
        else: state['phase']='completed'
        state['holds']=0; state['pid']=0; atomic(state_path,state)
        if mode=='pause_drain' and op=='start' and state['phase']=='paused':
            atomic(control/'pause-ack.json',{'pid':os.getpid(),'identity':identity(os.getpid())})
            while not (control/'release-controller').exists(): time.sleep(.025)
        os.close(lifetime)
    elif op=='stop':
        atomic(output/'stop',{'requested':True})
        until=time.monotonic()+3
        while time.monotonic()<until:
            state=json.loads(state_path.read_text())
            if not identity(state.get('pid',0)): break
            time.sleep(.025)
        if state['phase']!='completed': state['phase']='paused'; state['pid']=0; atomic(state_path,state)
    elif op=='export': data['export']={'state':'sealed','files':[]}
    elif op=='publish': data['publication']={'state':'disabled'}
    else: raise RuntimeError('unsupported_operation')
    if op!='describe': data['status']=snapshot()
except Exception as exception:
    error={'code':str(exception) if str(exception).replace('_','').isalpha() else 'fixture_error',
           'message':'Fixture operation refused','retryable':False}

reply={key:request.get(key) for key in ('protocol','operation','adapter','request_id','run_id','source_sha','idempotency_key') if key in request}
reply.update({'native_campaign_id':native_id if op!='describe' else request.get('native_campaign_id'),
              'plan_sha256':plan_hash if op!='describe' else request.get('plan_sha256'),
              'ok':error is None,'data':data})
if error: reply['error']=error
atomic(args.response,reply)
'''


def alive(pid):
    try:
        value=Path(f"/proc/{pid}/stat").read_text()
        return value[value.rfind(")")+2:].split()[0] not in ("Z","X")
    except (OSError,ValueError): return False


def process_identity(pid):
    try:
        value=Path(f"/proc/{pid}/stat").read_text(); fields=value[value.rfind(")")+2:].split()
        if fields[0] in ("Z","X"): return ""
        return f"{pid}:{Path('/proc/sys/kernel/random/boot_id').read_text().strip()}:{fields[19]}"
    except (OSError,ValueError,IndexError): return ""


class NativeFixture(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(prefix="omnitest-native-")
        self.base=Path(self.tmp.name); self.repo=self.base/"project"; self.repo.mkdir()
        self.state=self.base/"state"; self.control=self.base/"control"; self.control.mkdir()
        self.external_processes=[]
        self.env={**os.environ,"OMNITEST_HOME":str(self.state),
                  "PATH":(str(Path(TMUX).parent)+os.pathsep if TMUX else "")+os.environ.get("PATH",""),
                  "OPENAI_API_KEY":"fixture-parent-key-must-never-reach-tmux"}
        self.cli("setup","--root",str(self.base),"--secrets-file","")
        self.git("init","-q"); self.git("config","user.name","Native fixture")
        self.git("config","user.email","fixture@invalid.local")
        (self.repo/"native_fixture.py").write_text(ADAPTER)
        self.configure()
        self.cli("register",str(self.repo),"--name","nativefixture")

    def tearDown(self):
        for run in self.runs():
            output=Path(run.get("native",{}).get("execution",{}).get("output",str(self.base/"absent")))
            if (output/"state.json").exists():
                try:
                    pid=json.loads((output/"state.json").read_text()).get("pid",0)
                    if pid>1 and alive(pid): os.kill(pid,signal.SIGKILL)
                except (OSError,ValueError): pass
            pid=run.get("controller_pid",0)
            if pid>1 and alive(pid):
                try: os.kill(pid,signal.SIGKILL)
                except ProcessLookupError: pass
            owner=run.get("native",{}).get("ownership",{}).get("receipt_path","")
            if owner and Path(owner).is_file():
                try:
                    receipt=json.loads(Path(owner).read_text()); pid=receipt.get("pid",0)
                    if pid>1 and receipt.get("identity") and receipt["identity"]==process_identity(pid):
                        os.kill(pid,signal.SIGKILL)
                except (OSError,ValueError): pass
        for process in self.external_processes:
            if process.poll() is None: process.kill()
            process.wait(timeout=3)
        if TMUX and (self.state/"tmux.sock").exists():
            subprocess.run([TMUX,"-S",str(self.state/"tmux.sock"),"kill-server"],capture_output=True)
        self.tmp.cleanup()

    def cli(self,*args,expected=0,timeout=20):
        response=subprocess.run([BINARY,*args],cwd=self.repo,env=self.env,capture_output=True,text=True,timeout=timeout)
        if expected is not None: self.assertEqual(response.returncode,expected,response.stdout+response.stderr)
        return response

    def git(self,*args):
        return subprocess.run(["git",*args],cwd=self.repo,check=True,capture_output=True,text=True).stdout.strip()

    def configure(self,mode="normal",publication="disabled",parameters=None):
        self.manifest={"schema_version":2,"name":"nativefixture","default_campaign":"context",
          "campaigns":[{"id":"context","request_id":"fixture-request","driver":"native_campaign",
            "adapter":"fixture","protocol":"omnitest-native-campaign/1","backend":"tmux",
            "parameters":{"control":str(self.control),"mode":mode,**(parameters or {})},"bindings":{},"recovery":"native",
            "publication":publication,"adapter_argv":[sys.executable,"native_fixture.py"]}]}
        (self.repo/".omnitest.json").write_text(json.dumps(self.manifest))
        self.git("add","."); self.git("commit","-qm","Native fixture")

    def runs(self):
        if not (self.state/"state.sqlite3").exists(): return []
        with sqlite3.connect(self.state/"state.sqlite3") as connection:
            return [json.loads(row[0]) for row in connection.execute("SELECT document FROM runs ORDER BY created_at DESC,id DESC")]

    def latest(self):
        records=self.runs(); return records[0] if records else None

    def until(self,condition,timeout=15):
        deadline=time.monotonic()+timeout
        while time.monotonic()<deadline:
            value=condition()
            if value: return value
            time.sleep(.03)
        self.fail(f"Fixture condition timed out; state={self.latest()}")

    def ledger(self):
        run=self.latest()
        if not run: return None
        path=Path(run["native"]["execution"]["output"])/"state.json"
        return json.loads(path.read_text()) if path.exists() else None

    def running(self):
        return self.until(lambda:self.ledger() if self.ledger() and self.ledger()["phase"]=="running" else None)

    def finish(self):
        (self.control/"release").write_text("done")
        return self.until(lambda:self.latest() if self.latest() and self.latest()["complete"] else None)

    def start_external(self):
        output=self.control/"historical"; output.mkdir()
        self.configure("external_unverified",parameters={"external_output":str(output)})
        script=r'''
import json,os,sys,time
from pathlib import Path
output=Path(sys.argv[1]); control=Path(sys.argv[2])
state={'phase':'running','calls':1,'holds':0,'start':0,'resume':0,'pid':os.getpid()}
def save():
    temp=output/'state.tmp'; temp.write_text(json.dumps(state)); os.replace(temp,output/'state.json')
save()
while not (control/'release').exists() and not (output/'stop').exists(): time.sleep(.025)
state['phase']='paused' if (output/'stop').exists() else 'completed'; state['pid']=0; save()
'''
        process=subprocess.Popen([sys.executable,"-c",script,str(output),str(self.control)],
                                 stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
        self.external_processes.append(process)
        self.until(lambda:(output/"state.json").exists())
        return process


class NativeRecovery(NativeFixture):
    @classmethod
    def setUpClass(cls):
        require_real_tmux()

    def test_native_launch_survives_executable_replacement(self):
        # Replace a private installation on the version check immediately
        # before pane creation. All tmux commands still go to the real server.
        installed = self.base / "omnitest"
        shutil.copy2(BINARY, installed)
        candidate = self.base / "candidate"
        shutil.copy2("/bin/false", candidate)
        proxy = self.base / "tmux"
        proxy.write_text(f"""#!{sys.executable}
import os, sys
if sys.argv[1:] == ["-V"] and os.path.exists({str(candidate)!r}):
    os.replace({str(candidate)!r}, {str(installed)!r})
os.execv({TMUX!r}, [{TMUX!r}, *sys.argv[1:]])
""")
        proxy.chmod(0o700)
        self.env["PATH"] = str(self.base) + os.pathsep + self.env["PATH"]
        (self.control / "release").touch()
        result = subprocess.run([installed, "nativefixture", "--offline", "--wait"],
                                cwd=self.repo, env=self.env, capture_output=True, text=True, timeout=30)
        self.assertFalse(candidate.exists())
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.latest()["status"], "passed")
        self.assertEqual(self.ledger()["start"], 1)

    def test_plan_is_not_submitted_and_terminal_request_never_restarts(self):
        self.cli("plan","nativefixture","--offline","--json")
        planned=self.latest()
        self.assertEqual(planned["status"],"planned")
        self.assertFalse(planned["native"]["submitted"])
        self.assertFalse((self.state/"tmux.sock").exists())
        self.cli("serve","--once")
        self.assertEqual(self.ledger()["calls"],0)
        (self.control/"release").write_text("done")
        self.cli("nativefixture","--offline","--wait")
        self.assertEqual(self.latest()["status"],"passed")
        self.assertEqual(self.ledger()["calls"],1)
        self.cli("nativefixture","--offline","--wait")
        self.cli("plan","nativefixture","--offline","--json")
        self.assertEqual(len(self.runs()),1)
        self.assertEqual(self.latest()["id"],planned["id"])
        self.assertEqual(self.ledger()["start"],1)
        self.assertEqual(self.ledger()["resume"],0)

    def test_controller_death_observes_live_bridge_in_existing_tmux_server(self):
        baseline={key:value for key,value in self.env.items() if key in ["PATH","HOME","USER","LOGNAME","LANG","LC_ALL","TMPDIR"]}
        subprocess.run([TMUX,"-S",str(self.state/"tmux.sock"),"-f","/dev/null","new-session","-d","-s","unrelated",sys.executable,"-c","import time; time.sleep(120)"],env=baseline,check=True)
        self.cli("nativefixture","--offline")
        live=self.running(); run=self.latest(); original_pid=live["pid"]
        self.assertGreater(run["native"]["tmux"]["pane_pid"],1)
        server_env=subprocess.run([TMUX,"-S",str(self.state/"tmux.sock"),"show-environment","-g"],capture_output=True,text=True,check=True).stdout
        self.assertNotIn("fixture-parent-key",server_env)
        os.kill(run["controller_pid"],signal.SIGKILL)
        self.until(lambda:not alive(run["controller_pid"]))
        self.cli("nativefixture","--offline")
        self.until(lambda:self.latest()["native"]["generation"]>run["native"]["generation"])
        self.assertTrue(alive(original_pid))
        self.assertEqual(self.ledger()["calls"],1)
        final=self.finish()
        self.assertEqual(final["status"],"passed")
        self.assertEqual(self.ledger()["start"],1)
        self.assertEqual(self.ledger()["resume"],0)
        subprocess.run([TMUX,"-S",str(self.state/"tmux.sock"),"has-session","-t","unrelated"],check=True)

    def test_unknown_sent_request_keeps_hold_and_is_never_replayed(self):
        self.cli("nativefixture","--offline")
        live=self.running(); run=self.latest()
        os.kill(run["controller_pid"],signal.SIGKILL)
        self.until(lambda:not alive(run["controller_pid"]))
        os.kill(live["pid"],signal.SIGKILL)
        self.until(lambda:not alive(live["pid"]))
        self.cli("resume",run["id"],"--wait",expected=2)
        self.assertEqual(self.latest()["status"],"blocked")
        self.assertFalse(self.latest()["execution_complete"])
        self.assertEqual(self.ledger()["calls"],1)
        self.assertEqual(self.ledger()["holds"],1)
        self.assertEqual(self.ledger()["resume"],0)

    def test_pause_survives_service_and_explicit_resume_reuses_identity(self):
        self.cli("nativefixture","--offline")
        self.running(); run=self.latest()
        self.cli("stop",run["id"])
        self.until(lambda:self.latest()["complete"])
        self.assertEqual(self.latest()["status"],"paused")
        self.cli("serve","--once")
        self.cli("nativefixture","--offline","--wait",expected=2)
        self.assertEqual(self.ledger()["resume"],0)
        (self.control/"release").write_text("done")
        self.cli("resume",run["id"],"--wait")
        self.assertEqual(self.latest()["id"],run["id"])
        self.assertEqual(self.latest()["status"],"passed")
        self.assertEqual(self.ledger()["calls"],1)
        self.assertEqual(self.ledger()["resume"],1)

    def test_explicit_resume_does_not_restore_the_previous_pause_after_controller_death(self):
        self.configure("pause_drain")
        self.cli("nativefixture","--offline")
        self.running(); original=self.latest()
        self.cli("stop",original["id"])
        self.until(lambda:(self.control/"pause-ack.json").exists())
        # Acknowledging the request does not let the stop client overwrite the
        # active controller's document while its native command is draining.
        self.assertFalse(self.latest()["complete"])
        self.assertEqual(self.latest()["status"],"running")
        (self.control/"release-controller").write_text("done")
        self.until(lambda:self.latest()["complete"])
        self.cli("resume",original["id"])
        resumed=self.until(lambda:self.ledger() if self.ledger() and
                           self.ledger()["phase"]=="running" and self.ledger()["resume"]==1 else None)
        run=self.latest()
        self.assertFalse(run["native"]["user_paused"])
        self.assertEqual(run["status"],"running")
        os.kill(run["controller_pid"],signal.SIGKILL)
        self.until(lambda:not alive(run["controller_pid"]))
        self.cli("nativefixture","--offline")
        self.until(lambda:self.latest()["native"]["generation"]>run["native"]["generation"])
        self.assertTrue(alive(resumed["pid"]))
        final=self.finish()
        self.assertEqual(final["id"],original["id"])
        self.assertEqual(final["status"],"passed")
        self.assertEqual(self.ledger()["calls"],1)
        self.assertEqual(self.ledger()["resume"],1)

    def test_service_recovers_a_submitted_prepared_campaign_without_duplicate_preparation(self):
        self.configure("crash_after_prepare")
        self.cli("nativefixture","--offline")
        marker=self.control/"crashed-after-prepare.json"
        self.until(marker.exists)
        receipt=json.loads(marker.read_text())
        self.until(lambda:not alive(receipt["pid"]))
        prepared=self.latest()
        self.assertEqual(prepared["controller_pid"],receipt["pid"])
        self.assertEqual(prepared["status"],"prepared")
        self.assertTrue(prepared["native"]["submitted"])
        self.assertFalse(prepared["native"]["start_intent"])
        self.assertFalse(prepared["complete"])
        self.assertEqual(self.ledger()["prepare"],1)
        self.assertEqual(self.ledger()["calls"],0)
        self.cli("serve","--once")
        self.running()
        resumed=self.latest()
        self.assertGreater(resumed["native"]["generation"],receipt["generation"])
        final=self.finish()
        self.assertEqual(final["id"],prepared["id"])
        self.assertEqual(final["native"]["native_campaign_id"],prepared["native"]["native_campaign_id"])
        self.assertEqual(final["native"]["plan_sha256"],prepared["native"]["plan_sha256"])
        self.assertEqual(final["status"],"passed")
        self.assertEqual(self.ledger()["prepare"],1)
        self.assertEqual(self.ledger()["calls"],1)
        self.assertEqual(self.ledger()["start"],1)
        self.assertEqual(self.ledger()["resume"],0)

    def test_qualified_execution_preserves_business_failures(self):
        self.configure("business_failed")
        (self.control/"release").write_text("done")
        self.cli("nativefixture","--offline","--wait")
        native=self.latest()["native"]
        self.assertTrue(native["status"]["harness"]["qualified"])
        self.assertEqual(native["status"]["results"]["counts"]["failed"],1)
        self.assertEqual(native["outcome_policy"],"qualified_execution")

    def test_central_only_requires_real_native_no_publish_capability(self):
        self.configure("no_no_publish",publication="central_only")
        self.cli("nativefixture","--offline","--wait",expected=2)
        self.assertEqual(self.latest()["status"],"blocked")
        self.assertFalse(self.latest()["native"]["start_intent"])
        self.assertIsNone(self.ledger())

    def test_two_concurrent_submissions_share_one_request_and_start(self):
        (self.control/"release").write_text("done")
        processes=[subprocess.Popen([BINARY,"nativefixture","--offline","--wait"],cwd=self.repo,
                                    env=self.env,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
                   for _ in range(2)]
        try:
            for process in processes:
                stdout,stderr=process.communicate(timeout=25)
                self.assertEqual(process.returncode,0,stdout+stderr)
        finally:
            for process in processes:
                if process.poll() is None: process.kill(); process.communicate(timeout=3)
        self.assertEqual(len(self.runs()),1)
        self.assertEqual(self.ledger()["start"],1)
        self.assertEqual(self.ledger()["calls"],1)

    def test_terminal_receipt_after_controller_death_prevents_reexecution(self):
        self.cli("nativefixture","--offline")
        live=self.running(); run=self.latest()
        os.kill(run["controller_pid"],signal.SIGKILL)
        self.until(lambda:not alive(run["controller_pid"]))
        (self.control/"release").write_text("done")
        self.until(lambda:self.ledger()["phase"]=="completed")
        self.until(lambda:not alive(live["pid"]))
        self.cli("nativefixture","--offline","--wait")
        self.assertEqual(self.latest()["status"],"passed")
        self.assertEqual(self.ledger()["calls"],1)
        self.assertEqual(self.ledger()["start"],1)
        self.assertEqual(self.ledger()["resume"],0)

    def test_financial_block_remains_stable_on_the_short_command(self):
        self.configure("budget_blocked")
        self.cli("nativefixture","--offline","--wait",expected=2)
        original=self.latest()
        self.assertEqual(original["status"],"blocked")
        self.cli("nativefixture","--offline","--wait",expected=2)
        self.cli("serve","--once")
        self.assertEqual(len(self.runs()),1)
        self.assertEqual(self.latest()["native"]["generation"],original["native"]["generation"])
        self.assertEqual(self.ledger()["calls"],0)
        self.assertEqual(self.ledger()["start"],0)

    def test_lost_tmux_launch_ack_recovers_a_verified_dead_pane(self):
        # The proxy executes real tmux, then loses the launch acknowledgement.
        # It deliberately retains the dead pane to exercise the ownership proof.
        proxy=self.base/"proxy"; proxy.mkdir()
        marker=self.control/"tmux-created"; release_client=self.control/"release-client"
        source=(f"#!{sys.executable}\n"
                "import json,os,subprocess,sys,time\nfrom pathlib import Path\n"
                f"real={TMUX!r}; marker=Path({str(marker)!r}); release=Path({str(release_client)!r})\n"
                "if 'new-session' not in sys.argv or marker.exists(): os.execv(real,[real,*sys.argv[1:]])\n"
                "result=subprocess.run([real,*sys.argv[1:]],capture_output=True,text=True)\n"
                "if result.returncode==0:\n"
                "    fields=result.stdout.strip().split('\\t'); socket=sys.argv[sys.argv.index('-S')+1]\n"
                "    subprocess.run([real,'-S',socket,'set-option','-w','-t',fields[2],'remain-on-exit','on'],check=True)\n"
                "    marker.write_text(json.dumps({'pid':os.getpid(),'pane_pid':int(fields[4])}))\n"
                "    while not release.exists(): time.sleep(.025)\n"
                "sys.stdout.write(result.stdout); sys.stderr.write(result.stderr); sys.exit(result.returncode)\n")
        executable=proxy/"tmux"; executable.write_text(source); executable.chmod(0o700)
        self.env["PATH"]=str(proxy)+os.pathsep+self.env["PATH"]
        launcher=subprocess.Popen([BINARY,"nativefixture","--offline"],cwd=self.repo,env=self.env,
                                  stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        worker=None
        try:
            self.until(marker.exists)
            worker=json.loads(marker.read_text())
            launcher.kill(); launcher.communicate(timeout=3)
            self.until(lambda:not alive(worker["pane_pid"]),timeout=22)
            self.assertEqual(self.ledger()["calls"],0)
            self.assertEqual(self.ledger()["start"],0)
            original=self.latest()
            self.assertNotIn("tmux",original["native"])
            (self.control/"release").write_text("done")
            self.cli("nativefixture","--offline","--wait",timeout=25)
            self.assertEqual(self.latest()["id"],original["id"])
            self.assertEqual(self.latest()["status"],"passed")
            self.assertEqual(self.ledger()["calls"],1)
            self.assertEqual(self.ledger()["start"],1)
        finally:
            release_client.write_text("done")
            if launcher.poll() is None: launcher.kill(); launcher.communicate(timeout=3)
            if worker and alive(worker["pid"]):
                try: os.kill(worker["pid"],signal.SIGKILL)
                except ProcessLookupError: pass

    def test_external_campaign_uses_tmux_only_for_its_first_safe_resume(self):
        historical=self.start_external()
        self.cli("nativefixture","--offline")
        adopted=self.latest()
        self.assertEqual(adopted["native"]["origin"],"external")
        self.assertNotIn("tmux",adopted["native"])
        self.assertFalse((self.state/"tmux.sock").exists())
        historical.kill(); historical.wait(timeout=3)
        (self.control/"release").write_text("done")
        self.cli("nativefixture","--offline","--wait")
        final=self.latest()
        self.assertEqual(final["id"],adopted["id"])
        self.assertEqual(final["native"]["native_campaign_id"],adopted["native"]["native_campaign_id"])
        self.assertEqual(final["native"]["plan_sha256"],adopted["native"]["plan_sha256"])
        self.assertIn("tmux",final["native"])
        self.assertEqual(final["status"],"passed")
        self.assertEqual(self.ledger()["calls"],1)
        self.assertEqual(self.ledger()["start"],0)
        self.assertEqual(self.ledger()["resume"],1)


class NativeExternalObservation(NativeFixture):
    def test_external_campaign_finishes_without_creating_a_session(self):
        historical=self.start_external()
        self.cli("nativefixture","--offline")
        adopted=self.latest()
        self.assertEqual(adopted["native"]["origin"],"external")
        self.assertTrue(adopted["native"]["submitted"])
        self.assertTrue(adopted["native"]["start_intent"])
        self.assertFalse(adopted["complete"])
        self.assertNotIn("tmux",adopted["native"])
        self.assertFalse((self.state/"tmux.sock").exists())
        self.assertEqual(self.cli("attach",adopted["id"],expected=2).returncode,2)
        shown=json.loads(self.cli("status",adopted["id"],"--json").stdout)
        self.assertEqual(shown["native"]["origin"],"external")
        self.assertTrue(alive(historical.pid))
        waiting=subprocess.Popen([BINARY,"nativefixture","--offline","--wait"],cwd=self.repo,
                                 env=self.env,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        try:
            # Observation can last beyond the controller restart allowance.
            time.sleep(4.5)
            self.assertIsNone(waiting.poll())
            self.assertTrue(alive(historical.pid))
            self.assertFalse((self.state/"tmux.sock").exists())
            (self.control/"release").write_text("done")
            stdout,stderr=waiting.communicate(timeout=10)
            self.assertEqual(waiting.returncode,0,stdout+stderr)
        finally:
            if waiting.poll() is None: waiting.kill(); waiting.communicate(timeout=3)
        historical.wait(timeout=3)
        final=self.latest()
        self.assertEqual(final["id"],adopted["id"])
        self.assertEqual(final["status"],"passed")
        self.assertEqual(final["native"]["generation"],0)
        self.assertEqual(final["native"]["native_campaign_id"],adopted["native"]["native_campaign_id"])
        self.assertEqual(final["native"]["plan_sha256"],adopted["native"]["plan_sha256"])
        self.assertEqual(self.ledger()["calls"],1)
        self.assertEqual(self.ledger()["start"],0)
        self.assertEqual(self.ledger()["resume"],0)
        self.assertNotIn("tmux",final["native"])
        self.assertFalse((self.state/"tmux.sock").exists())


if __name__=="__main__": unittest.main()
