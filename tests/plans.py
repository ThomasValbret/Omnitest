"""Approval boundaries with a local, scripted runner. No network or live key."""
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "bin/omnitest").resolve()

RUNNER = """
import hashlib, json, os, pathlib, subprocess, sys, time
args = sys.argv[1:]
def get(name):
    return args[args.index(name)+1]
out = pathlib.Path(get('--output'))
assert not any(key in os.environ for key in ['OLLAMA_API_KEY', 'GITHUB_TOKEN', 'GH_TOKEN'])
if '--prepare' in args:
    assert '--key-file' not in args and '--authorize-plan' not in args and '--live' not in args
    sha = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
    plan = {'sdk_sha':sha,'jobs':[1, 2], 'max_posts':4, 'settings':{'models':['one','two']},'label':'échantillon',
            'budget_usd_micros':int(float(get('--budget-usd'))*1000000), 'size':get('--size')}
    if '--over' in args:
        plan['budget_usd_micros'] += 1
    (out/'plan.json').write_text(json.dumps(plan, ensure_ascii=False, indent=2))
    print("private diagnostic")
else:
    assert '--live' in args and os.environ['TMUX']
    plan = json.loads((out/'plan.json').read_text())
    fingerprint = hashlib.sha256(json.dumps(plan,sort_keys=True,separators=(',',':')).encode()).hexdigest()
    assert fingerprint == get('--authorize-plan')
    assert pathlib.Path(get('--key-file')).name == 'not-a-key.yek'
    with (out/'launched').open('a') as f:
        f.write('started' + chr(10))
    if '--slow' in args and len((out/'launched').read_text().splitlines()) == 1:
        time.sleep(30)
    print("local runner completed")
    if '--refuse' in args:
        sys.exit(2)
"""
GENERATOR = """
import json, pathlib, sys
def get(name):
    return sys.argv[sys.argv.index(name)+1]
out = pathlib.Path(get('--output'))
(out/'generated').touch()
plan = json.loads((out/'plan.json').read_text())
args = ['python3','runner.py','--live','--output',str(out),'--budget-usd','3',
        '--size',plan['size'],'--models',*plan['settings']['models'],'--authorize-plan',get('--authorize-plan'),'--key-file',get('--key-file')]
if (out/'wrong').exists():
    args[args.index('--budget-usd')+1] = '30'
if (out/'extra').exists():
    args.extend(['--another', 'option'])
if (out/'tamper').exists():
    args[args.index('--models')+1] = 'three'
print(json.dumps({'version':plan['sdk_sha'],'number':int(get('--number')),'test_dir':True,
                  'providers':['ollama'],'environment':'system','commands':[args],'redo':False,
                  'stop_on_error':True,'timeout_seconds':60}))
"""


class Plans(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='omnitest-plans-')
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.repo = self.root / 'workspace' / 'experiment'
        self.repo.mkdir(parents=True)
        self.state = self.root / 'private state'
        self.recipe = self.root / 'reviewed.json'
        self.env = dict(os.environ, OMNITEST_HOME=str(self.state),
                        OLLAMA_API_KEY='fixture-never-forward', GITHUB_TOKEN='fixture-never-forward')
        (self.repo/'runner.py').write_text(RUNNER)
        (self.repo/'generator.py').write_text(GENERATOR)
        self.options = dict(runner='runner.py', generator='generator.py', providers=['ollama'],
                            parameters={'size':2}, budget_required=True, key_file=True)
        self.options['settings_args'] = ['models']
        self.recipe.write_text(json.dumps(self.options))
        self.git('init','-b','main')
        self.git('config','user.name','Local test')
        self.git('config','user.email','test@localhost')
        self.git('add','.')
        self.git('commit','-m','Initial')
        self.key = self.root/'not-a-key.yek'
        self.key.write_text('[unrelated]\nPLACEHOLDER=fixture\n')
        self.cli('setup','--root',self.repo.parent,'--secrets-file',self.key)
        self.cli('register',self.repo,'--name','demo')

    def git(self,*args):
        return subprocess.check_output(['git','-C',self.repo,*args], text=True, stderr=subprocess.PIPE).strip()

    def cli(self,*args,code=0):
        p = subprocess.run([BINARY,*args],cwd=self.root,env=self.env,stdin=subprocess.DEVNULL,
                           text=True,capture_output=True,timeout=30)
        self.assertEqual(p.returncode,code,p.stdout+p.stderr)
        self.assertNotIn('private diagnostic',p.stdout+p.stderr)
        self.assertNotIn('fixture-never-forward',p.stdout+p.stderr)
        return p

    def prepare(self):
        result = json.loads(self.cli('prepare','demo','--recipe',self.recipe,'--budget-usd','3','--json').stdout)
        self.output = Path(result['output'])
        self.sha = result['plan_sha256']
        return result

    def approve(self,code=0):
        return self.cli('run','demo','--approve-plan',self.sha,'--wait','--no-publish','--json',code=code)

    def test_prepare_is_private_idempotent_and_does_not_authorize(self):
        self.key.unlink()
        self.cli('prepare','demo','--recipe',self.recipe,code=2)
        first = self.prepare()
        self.assertEqual(first,self.prepare())
        self.assertEqual((first['number'], first['jobs'], first['max_posts']), (1,2,4))
        doc = json.loads((self.output/'plan.json').read_text())
        self.assertEqual(hashlib.sha256(json.dumps(doc,sort_keys=True,separators=(',',':')).encode()).hexdigest(),self.sha)
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o700)
        draft, = json.loads(self.cli('config','demo').stdout)['plans']
        self.assertEqual((draft['plan_sha256'], draft['status']),(self.sha,'awaiting_approval'))
        self.assertEqual(json.loads(self.cli('run','--json').stdout),[])
        self.cli('serve','--once')
        self.cli('run','demo','--latest','--wait',code=2)
        self.cli('run','demo','--wait',code=2)
        self.cli('run','demo','--approve-plan','0'*64,code=2)
        self.cli('run','demo','--approve-plan',self.sha,'--latest',code=2)
        self.cli('run','--approve-plan',self.sha,code=2)
        self.approve(code=2)
        self.key.write_text('[unrelated]\nPLACEHOLDER=fixture\n')
        self.assertFalse((self.output/'generated').exists())
        self.assertEqual(json.loads(self.cli('status','--json').stdout),[])
        run, = json.loads(self.approve().stdout)
        self.assertEqual((run['status'],run['plan_sha256']),('passed',self.sha))
        done, = json.loads(self.cli('config','demo').stdout)['plans']
        self.assertEqual((done['run_id'],done['status']), (run['id'],'passed'))
        self.assertIn('local runner completed',self.cli('view',run['session']).stdout)
        self.assertEqual(self.git('status','--porcelain'),'')
        self.approve(code=2)
        self.cli('resume',run['id'],'--wait')
        self.assertEqual((self.output/'launched').read_text().splitlines(),['started'])
        report = Path(self.cli('report',run['id']).stdout.strip()) / 'report.json'
        self.assertEqual(json.loads(report.read_text())['plan_sha256'],self.sha)
        self.assertNotIn(str(self.output),report.read_text())
        self.assertNotIn('not-a-key.yek',report.read_text())
        with sqlite3.connect(self.state/'state.sqlite3') as db:
            self.assertEqual(db.execute('select count(*) from card_index').fetchone()[0],1)

    def test_resume_explicitly_reuses_the_same_folder(self):
        self.options.pop('generator')
        self.options.pop('settings_args')
        self.options['resumable'] = True
        self.options['parameters']['slow'] = 1
        self.recipe.write_text(json.dumps(self.options))
        self.prepare()
        run, = json.loads(self.cli('run','demo','--approve-plan',self.sha,'--json','--no-publish').stdout)
        launched = self.output/'launched'
        deadline = time.monotonic() + 10
        while not launched.exists() and time.monotonic() < deadline:
            time.sleep(.05)
        self.assertTrue(launched.exists())
        self.cli('stop',run['id'])
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            state = json.loads(self.cli('status',run['id'],'--json').stdout)
            if state['status'] == 'interrupted' and state['complete']:
                break
            time.sleep(.05)
        self.assertEqual(state['status'],'interrupted')
        self.cli('serve','--once')
        self.assertEqual(launched.read_text().splitlines(),['started'])
        self.cli('resume',run['id'],'--wait')
        self.assertEqual(json.loads(self.cli('status',run['id'],'--json').stdout)['status'],'passed')
        self.cli('resume',run['id'],'--wait')
        self.assertEqual(launched.read_text().splitlines(),['started','started'])

    def test_modified_plan_sources_and_generated_limits_block_before_live(self):
        self.prepare()
        plan = self.output/'plan.json'
        saved = plan.read_bytes()
        plan.write_text('{}')
        self.approve(code=2)
        plan.write_bytes(saved)
        dirty = self.repo/'new'
        dirty.touch()
        self.approve(code=2)
        self.assertFalse((self.output/'generated').exists())
        dirty.unlink()
        for mode in ('wrong','extra','tamper'):
            (self.output/mode).touch()
            self.approve(code=2)
            (self.output/mode).unlink()
        self.assertTrue((self.output/'generated').exists())
        self.git('commit','--allow-empty','-m','Moved')
        self.approve(code=2)
        self.assertFalse((self.output/'launched').exists())
        self.assertEqual(json.loads(self.cli('status','--json').stdout),[])

    def test_direct_runner_default_recipe_and_refusal(self):
        self.options.pop('generator')
        self.options.pop('settings_args')
        self.options['parameters']['refuse'] = 1
        (self.repo/'.omnitest-plan.json').write_text(json.dumps(self.options))
        self.git('add','.')
        self.git('commit','-m','Project recipe')
        plan = json.loads(self.cli('prepare','demo','--budget-usd','3','--number','47','--json').stdout)
        self.sha = plan['plan_sha256']
        run, = json.loads(self.approve(code=2).stdout)
        self.assertEqual(run['card_number'],47)
        self.assertEqual(run['status'],'blocked')

    def test_bundled_recipe_with_local_standins(self):
        scripts = self.repo/'scripts'/'qa'
        scripts.mkdir(parents=True)
        name = 'scripts/qa/campaign_catalogue.py'
        (self.repo/name).write_text(RUNNER.replace("get('--size')", "get('--catalogue-tokens')"))
        generator = GENERATOR.replace("'runner.py'",repr(name)).replace(
            "'--size',plan['size']", "'--repetitions','1','--catalogue-tokens','2048'")
        (scripts/'catalogue_omnicard.py').write_text(generator)
        self.git('add','.')
        self.git('commit','-m','Local protocol fixture')
        (self.repo/'omnicard-10.json').write_text('{"number":10,"command":"true"}')
        self.git('add','.')
        self.git('commit','-m','Existing card')
        args = ('prepare','demo','--recipe','c05g','--budget-usd','3.00','--json')
        plan = json.loads(self.cli(*args).stdout)
        self.assertEqual(plan['number'],11)
        self.sha = plan['plan_sha256']
        ordinary, = json.loads(self.cli('run','demo','--wait','--no-publish','--json').stdout)
        self.assertEqual(ordinary['card_number'],10)
        self.assertFalse((Path(plan['output'])/'generated').exists())
        approved, = json.loads(self.approve().stdout)
        self.assertEqual((approved['card_number'],approved['status']), (11,'passed'))

    def test_rejects_reserved_options_paths_and_wrong_budget(self):
        for bad in [dict(parameters={'live':1}),dict(runner='../runner.py'),dict(parameters={'size':1,'over':1})]:
            self.recipe.write_text(json.dumps({**self.options, **bad}))
            self.cli('prepare','demo','--budget-usd','3','--recipe',self.recipe,code=2)
        self.assertEqual(json.loads(self.cli('status','--json').stdout),[])
        self.recipe.write_text(json.dumps(self.options))
        self.assertEqual(self.prepare()['number'],2)


if __name__ == '__main__':
    unittest.main(verbosity=2)
