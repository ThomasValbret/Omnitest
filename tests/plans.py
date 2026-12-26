"""Approval boundaries with a local, scripted runner. No network or live key."""
import hashlib
import fcntl
import json
import os
import pty
import select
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
    if '--prepare-refuse' in args:
        print("private diagnostic")
        code = 'preparation' if get('--prepare-refuse') == '1' else 'private-diagnostic-code'
        print('OMNITEST_DIAGNOSTIC_V2=' + json.dumps({'code':code,'phase':'preparation','private':'NEVER-PUBLISH'}))
        print('OMNITEST_DIAGNOSTIC_V1=' + code)
        sys.exit(2)
    sha = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
    plan = {'sdk_sha':sha,'jobs':[1, 2], 'max_posts':4, 'settings':{'models':['one','two']},'label':'échantillon',
            'budget_usd_micros':int(float(get('--budget-usd'))*1000000), 'size':get('--size')}
    if '--over' in args:
        plan['budget_usd_micros'] += 1
    if '--kit-check' in args:
        kit = out/'omnitest-recipe-kit.py'
        assert kit.is_file()
        plan['recipe_kit_sha256'] = hashlib.sha256(kit.read_bytes()).hexdigest()
    (out/'plan.json').write_text(json.dumps(plan, ensure_ascii=False, indent=2))
    print("private diagnostic")
else:
    assert '--live' in args and os.environ['TMUX']
    plan = json.loads((out/'plan.json').read_text())
    fingerprint = hashlib.sha256(json.dumps(plan,sort_keys=True,separators=(',',':')).encode()).hexdigest()
    assert fingerprint == get('--authorize-plan')
    assert pathlib.Path(get('--key-file')).name == 'not-a-key.yek'
    if '--kit-check' in args:
        assert os.environ['OMNITEST_RECIPE_SECRET_SECTION'] == 'demo'
        assert hashlib.sha256((out/'omnitest-recipe-kit.py').read_bytes()).hexdigest() == plan['recipe_kit_sha256']
    with (out/'launched').open('a') as f:
        f.write('started' + chr(10))
    if '--grant-check' in args:
        assert os.environ['OMNITEST_PARALLELISM'] == get('--grant-check')
        assert os.environ['OMNITEST_MODEL_PARALLELISM'] == get('--grant-check')
        assert os.environ['OMNITEST_TEST_PARALLELISM'] == '1'
        models = [int(fd) for fd in os.environ['OMNITEST_MODEL_CAPACITY_FDS'].split(',')]
        tests = [int(fd) for fd in os.environ['OMNITEST_TEST_CAPACITY_FDS'].split(',')]
        total = [int(fd) for fd in os.environ['OMNITEST_CAPACITY_FDS'].split(',')]
        assert len(models) == int(get('--grant-check')) and len(tests) == 1
        assert set(total) == set(models+tests) and len(total) == len(set(total))
        for fd in total: os.fstat(fd)
        (out/'granted').touch()
    if '--slow' in args and len((out/'launched').read_text().splitlines()) == 1:
        time.sleep(30)
    if plan['size'] in ['81','22']:
        width = 8 if plan['size'] == '81' else 2
        assert int(os.environ['OMNITEST_PARALLELISM']) == width
        start = time.monotonic()
        # A ready lane may start before its peer is even prepared. Require
        # actual overlap, without depending on the duration of preparation.
        (out/'overlap-ready').touch()
        peer = out.parent.parent / ('23' if width == 8 else '22') / 'output' / 'overlap-ready'
        deadline = time.monotonic() + 10
        while not peer.exists() and time.monotonic() < deadline:
            time.sleep(.05)
        assert peer.exists(), 'peer lane did not start concurrently'
        time.sleep(.2)
        (out/'overlap.json').write_text(json.dumps({'width':width,'start':start,'end':time.monotonic(),
            'tests':int(os.environ['OMNITEST_TEST_PARALLELISM']),
            'models':int(os.environ['OMNITEST_MODEL_PARALLELISM'])}))
    print("local runner completed")
    if '--refuse' in args:
        mode = get('--refuse')
        diagnostic = {"code":"credentials","phase":"credentials","authorization":"verified",
                      "ledger":"verified","reserved_posts":0,"credentials":"rejected",
                      "availability":"not_checked","private":"NEVER-PUBLISH"}
        if mode == '2':
            diagnostic = {"code":"private-test-value","phase":"secret-path"}
        if mode == '3':
            diagnostic.update(ledger="unverified", reserved_posts=40, http_status="PRIVATE-HTTP",
                              phase="PRIVATE-PHASE", credentials="PRIVATE-CREDENTIAL")
        if mode == '4':
            diagnostic.update(code='inference_pool_unavailable', phase='inference_resource',
                              credentials='verified', availability='not_checked')
        print("OMNITEST_DIAGNOSTIC_V2=" + json.dumps(diagnostic))
        print("OMNITEST_DIAGNOSTIC_V1=" + diagnostic["code"])
        sys.exit(1 if mode == '3' else 2)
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
if 'recipe_kit_sha256' in plan:
    args.extend(['--kit-check', '1'])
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
        self.cli('setup','--root',self.repo.parent,'--secrets-file',self.key,
                 '--installation', self.root/'installation')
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

    def terminal_run(self, reply, code=0, change=None, wait=True, budget='3', latest=False):
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        args = [BINARY, 'run', 'demo', '--no-publish']
        if latest:
            args.append('--latest')
        if wait:
            args.append('--wait')
        with subprocess.Popen(args, cwd=self.root, env=self.env, stdin=slave, stderr=slave,
                              stdout=subprocess.PIPE, text=True) as proc:
            try:
                prompt = b''
                replies = reply if isinstance(reply,list) else [reply]
                for response in replies:
                    offset = len(prompt)
                    deadline = time.monotonic() + 15
                    while b'[oui/N]' not in prompt[offset:] and time.monotonic() < deadline:
                        if select.select([master], [], [], .1)[0]:
                            prompt += os.read(master, 8192)
                        elif proc.poll() is not None:
                            break
                    self.assertIn(b'[oui/N]', prompt[offset:], prompt.decode())
                    self.assertIn((budget+' USD').encode(),prompt[offset:])
                    self.assertIn(b'SHA-256',prompt[offset:])
                    self.assertNotIn(b'fixture-never-forward',prompt)
                    if change:
                        change()
                    os.write(master, (response+'\n').encode())
                stdout, _ = proc.communicate(timeout=20)
                while select.select([master], [], [], .05)[0]:
                    prompt += os.read(master,8192)
                self.assertEqual(proc.returncode,code,stdout+prompt.decode())
                return prompt.decode()
            finally:
                if proc.poll() is None: proc.kill()

    def install_card(self):
        card = self.repo/'omnicard-22.json'
        card.write_text(json.dumps({'recipe':self.options,'budget_usd':3}))
        self.git('add','.')
        self.git('commit','-m','Recipe with budget')
        return card

    def remote_recipe(self, *, advance=True):
        # The registered branch deliberately differs from main and omnicards.
        self.git('branch', '-m', 'release/pilot')
        remote = self.root / 'upstream'
        subprocess.run(['git', 'clone', '-q', self.repo, remote], check=True)

        def upstream(*args):
            return subprocess.check_output(['git', '-C', remote, *args], text=True,
                                           stderr=subprocess.PIPE).strip()

        upstream('config', 'user.name', 'Local test')
        upstream('config', 'user.email', 'test@localhost')
        if advance:
            (remote/'revision').write_text('upstream')
            upstream('add', '.')
            upstream('commit', '-m', 'Upstream changes')
        target = upstream('rev-parse', 'HEAD')
        upstream('switch', '-c', 'omnicards')
        (remote/'omnicard-501.json').write_text(json.dumps(
            {'number':501, 'recipe':self.options, 'budget_usd':3}))
        upstream('add', '.')
        upstream('commit', '-m', 'Recipe without a branch')
        upstream('switch', 'release/pilot')
        self.git('remote', 'add', 'origin', str(remote))
        self.cli('register', self.repo, '--name', 'demo')
        return target

    def test_frozen_recipe_kit_passes_and_tamper_refuses(self):
        self.options["recipe_kit"] = True
        self.options["parameters"]["kit-check"] = 1
        self.recipe.write_text(json.dumps(self.options))
        self.prepare()
        kit = self.output/"omnitest-recipe-kit.py"
        original = kit.read_bytes()
        kit.write_bytes(original + b"\n# mutation\n")
        self.approve(code=2)
        self.assertFalse((self.output/"launched").exists())
        kit.write_bytes(original)
        self.approve()
        self.assertTrue((self.output/"launched").exists())

    def test_dirty_recipe_with_and_without_latest_keeps_local_work(self):
        target = self.remote_recipe()
        original = self.git('rev-parse', 'HEAD')
        (self.repo/'runner.py').write_text('raise RuntimeError("local only")')
        self.git('add','runner.py')
        (self.repo/'note').write_text('private')
        before = self.git('status','--porcelain')
        self.cli('update', 'demo', code=2)
        prompt = self.terminal_run('non', code=2, latest=True)
        self.assertIn('origin/release/pilot', prompt)
        self.assertIn(target, prompt)
        draft, = json.loads(self.cli('config','demo').stdout)['plans']
        self.assertEqual(draft['source_sha'], target)
        self.assertEqual(draft['test_branch'], 'release/pilot')
        self.assertIn(draft['test_dir'], prompt)
        self.assertTrue(Path(draft['test_dir']).is_relative_to(self.root/'installation/projects/demo'))
        self.assertFalse((Path(draft['output'])/'launched').exists())
        self.assertIn(draft['plan_sha256'], self.terminal_run('oui'))
        run, = json.loads(self.cli('status','--json').stdout)
        self.assertEqual((run['card_number'],run['test_branch'],run['source_sha'],run['status']),
                         (501, 'release/pilot', target, 'passed'))
        self.assertFalse((Path(run['test_dir'])/'note').exists())
        self.assertEqual((Path(run['test_dir'])/'revision').read_text(), 'upstream')
        self.assertEqual(self.git('branch','--show-current'), 'release/pilot')
        self.assertEqual(self.git('rev-parse','HEAD'), original)
        self.assertEqual(self.git('status','--porcelain'), before)
        self.assertEqual((self.repo/'note').read_text(), 'private')
        self.assertEqual(json.loads(self.cli('run','demo','--latest','--json').stdout), [])

    def test_divergence_isolates_the_registered_remote_and_checks_approval(self):
        target = self.remote_recipe()
        (self.repo/'note').write_text('local commit')
        self.git('add','.')
        self.git('commit','-m','Local changes')
        local = self.git('rev-parse','HEAD')
        ref = 'refs/remotes/origin/release/pilot'
        self.terminal_run('oui', code=2, change=lambda: self.git('update-ref',ref,local))
        draft, = json.loads(self.cli('config','demo').stdout)['plans']
        self.assertFalse((Path(draft['output'])/'launched').exists())
        self.cli('run','demo','--approve-plan',draft['plan_sha256'],code=2)
        self.assertEqual(json.loads(self.cli('status','--json').stdout), [])
        self.assertIn(target, self.terminal_run('oui', latest=True))
        self.assertEqual(self.git('rev-parse','HEAD'),local)
        self.assertEqual(self.git('status','--porcelain'),'')
        self.cli('update','demo',code=2)

    def test_dirty_equal_commit_stays_isolated_until_explicit_plan_approval(self):
        target = self.remote_recipe(advance=False)
        (self.repo/'note').write_text('private')
        self.terminal_run('non', code=2)
        draft, = json.loads(self.cli('config','demo').stdout)['plans']
        self.sha = draft['plan_sha256']
        (self.repo/'note').unlink()
        run, = json.loads(self.approve().stdout)
        self.assertEqual(run['source_sha'],target)
        self.assertNotEqual(run['test_dir'],str(self.repo))
        self.assertEqual(run['status'],'passed')

    def test_recipe_targets_isolated_branch_and_rechecks_it_on_confirmation(self):
        original = self.git('rev-parse', 'HEAD')
        self.git('branch', 'qa/pilot')
        card = self.install_card()
        card.write_text(json.dumps({'recipe':self.options, 'branch':'qa/pilot', 'budget_usd':3}))
        self.git('commit', '-am', 'Target a branch')
        main = self.git('rev-parse', 'HEAD')
        self.terminal_run('oui', code=2, change=lambda: self.git('branch', '-f', 'qa/pilot', main))
        record, = json.loads(self.cli('config', 'demo').stdout)['plans']
        self.assertEqual(record['source_sha'], original)
        self.assertFalse((Path(record['output'])/'launched').exists())
        self.git('branch', '-f', 'qa/pilot', original)
        self.assertIn('qa/pilot', self.terminal_run('oui'))
        run, = json.loads(self.cli('status', '--json').stdout)
        self.assertEqual((run['test_branch'], run['source_sha'], run['status']), ('qa/pilot', original, 'passed'))
        self.assertNotEqual(run['test_dir'], str(self.repo))
        self.assertEqual(self.git('rev-parse', 'HEAD'), main)
        self.assertEqual(self.git('status', '--porcelain'), '')

    def test_versioned_recipe_uses_the_tag_in_an_isolated_copy(self):
        target = self.git('rev-parse', 'HEAD')
        self.git('tag', 'v1')
        card = self.install_card()
        card.write_text(json.dumps({'recipe':self.options, 'version':'v1', 'budget_usd':3}))
        self.git('commit', '-am', 'Test a tag')
        self.terminal_run('oui')
        run, = json.loads(self.cli('status','--json').stdout)
        self.assertEqual(run['source_sha'], target)
        self.assertTrue(Path(run['test_dir']).is_relative_to(self.root/'installation/projects/demo'))

    def test_implicit_local_recipe_uses_main_despite_dirty_feature_branch(self):
        target = self.git('rev-parse', 'main')
        self.git('switch', '-c', 'feature')
        self.install_card()
        (self.repo/'runner.py').write_text('raise RuntimeError("local only")')
        prompt = self.terminal_run('oui')
        self.assertIn('Branche testée  main', prompt)
        run, = json.loads(self.cli('status','--json').stdout)
        self.assertEqual((run['test_branch'], run['source_sha']), ('main', target))
        self.assertNotEqual(run['test_dir'], str(self.repo))
        self.assertEqual(self.git('branch', '--show-current'), 'feature')
        self.assertTrue(self.git('status', '--porcelain'))

    def test_select_card_without_changing_checkout(self):
        report = json.loads(self.cli('config','demo','card','c05g').stdout)
        card,=report['cards']
        self.assertEqual((card['recipe'], card['budget_usd'],card['number']),('c05g','3',501))
        file = self.root/'testcard-42.md'
        file.write_text('Recette = '+json.dumps(self.options)+'\nBudget = 3')
        self.cli('config','demo','card',file)
        self.terminal_run('non',code=2)
        self.terminal_run('oui',wait=False)
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            run, = json.loads(self.cli('status','--json').stdout)
            if run['complete']: break
            time.sleep(.05)
        self.assertEqual((run['status'],run['card_number']),('passed',42))
        self.assertEqual(self.git('status','--porcelain'),'')
        self.assertEqual(json.loads(self.cli('config','demo','card','unset').stdout)['cards'],[])

    def test_interactive_card_refuses_unattended_and_rechecks_before_launch(self):
        card = self.install_card()
        self.cli('run','demo',code=2)
        self.cli('run','demo','--json',code=2)
        self.cli('run','demo','--offline',code=2)
        piped = subprocess.run([BINARY,'run','demo'],cwd=self.root,env=self.env,
                               input='oui\n',text=True,capture_output=True,timeout=10)
        self.assertEqual(piped.returncode,2)
        self.cli('run',code=2)
        self.cli('serve','--once')
        self.assertEqual(json.loads(self.cli('config','demo').stdout)['plans'],[])
        self.terminal_run('',code=2)
        record, = json.loads(self.cli('config','demo').stdout)['plans']
        out = Path(record['output'])
        self.assertFalse((out/'generated').exists())
        self.assertIn(record['plan_sha256'], self.terminal_run('non',code=2))
        self.terminal_run('oui',code=2,change=lambda:card.write_text('{}'))
        self.assertFalse((out/'launched').exists())
        card.write_text(json.dumps({'recipe':self.options,'budget_usd':3}))
        self.assertIn(record['plan_sha256'],self.terminal_run('oui'))
        self.assertEqual((out/'launched').read_text().splitlines(),['started'])
        self.assertEqual(json.loads(self.cli('run','demo','--json').stdout),[])
        done,=json.loads(self.cli('status','--json').stdout)
        self.assertEqual((done['card_number'],done['status']), (22,'passed'))

    def test_pending_prompt_holds_no_project_or_worker_lock_and_can_cancel(self):
        self.install_card()
        frozen = []
        def cancel_from_other_terminal():
            draft, = json.loads(self.cli('config','demo').stdout)['plans']
            self.assertEqual(draft['status'], 'awaiting_approval')
            folder = Path(draft['output'])
            frozen.append((folder, (folder/'plan.json').read_bytes(), draft['plan_sha256']))
            locks = list((self.state/'locks').glob('project-*.lock')) + list((self.state/'locks').glob('worker-*.lock'))
            self.assertGreaterEqual(len(locks), 2)
            for path in locks:
                with path.open('rb') as fd:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            cancelled = json.loads(self.cli('resume','demo','22','--cancel','--json').stdout)
            self.assertEqual(cancelled['status'], 'cancelled')
            self.assertEqual(cancelled['plan_sha256'], draft['plan_sha256'])
            again = json.loads(self.cli('resume','22','--cancel','--json').stdout)
            self.assertEqual(again['cancelled_at'], cancelled['cancelled_at'])
        # An answer on a stale terminal must not authorize the cancelled plan.
        self.terminal_run('oui',code=2,change=cancel_from_other_terminal)
        folder, original, fingerprint = frozen[0]
        self.assertEqual((folder/'plan.json').read_bytes(), original)
        self.assertFalse((folder/'generated').exists())
        self.assertFalse((folder/'launched').exists())
        self.assertEqual(json.loads(self.cli('status','--json').stdout), [])
        self.cli('resume','demo','22','--approve',code=2)
        self.cli('run','demo','--approve-plan',fingerprint,code=2)
        self.assertEqual(json.loads(self.cli('config','demo').stdout)['plans'][0]['status'], 'cancelled')
        # A fresh explicit run can prepare a new attempt; the old bytes survive.
        self.terminal_run('non',code=2)
        new, = json.loads(self.cli('config','demo').stdout)['plans']
        self.assertEqual(new['status'], 'awaiting_approval')
        self.assertNotEqual(new['output'], str(folder))
        self.assertEqual((folder/'plan.json').read_bytes(), original)

    def test_pending_prompt_can_be_approved_once_from_another_terminal(self):
        self.install_card()
        def approve_from_other_terminal():
            draft, = json.loads(self.cli('config','demo').stdout)['plans']
            self.assertEqual(draft['status'], 'awaiting_approval')
            self.cli('resume','22','--approve','--cancel',code=2)
            self.cli('resume','22','--cancel','--wait',code=2)
            self.cli('resume','demo','23','--approve',code=2)
            approved = json.loads(self.cli('resume','22','--approve','--wait','--no-publish','--json').stdout)
            self.assertEqual(approved['status'],'passed')
        self.terminal_run('oui',code=2,change=approve_from_other_terminal)
        draft, = json.loads(self.cli('config','demo').stdout)['plans']
        out = Path(draft['output'])
        self.assertEqual((out/'launched').read_text().splitlines(), ['started'])
        self.cli('resume','22','--approve',code=2)
        self.cli('resume','demo','22','--cancel',code=2)
        self.assertEqual(len(json.loads(self.cli('status','--json').stdout)), 1)

    def test_legacy_lock_holder_is_not_forcibly_unlocked(self):
        draft = self.prepare()
        number = str(draft['number'])
        original = (self.output/'plan.json').read_bytes()
        owner, = list((self.state/'locks').glob('project-*.lock'))
        inode = owner.stat().st_ino
        with owner.open('rb') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            for action in ('--approve', '--cancel'):
                refused = self.cli('resume','demo',number,action,code=2)
                self.assertIn('réellement verrouillé', refused.stderr)
                self.assertIn('Ctrl+C', refused.stderr)
            self.assertEqual(owner.stat().st_ino, inode)
            locked = json.loads(self.cli('unlock','demo',number,'--json',code=2).stdout)
            self.assertEqual(locked['status'], 'refused')
            self.assertEqual(locked['reason'], 'not_single_legacy_holder')
            refused = json.loads(self.cli('unlock','demo',number,'--terminate-pid',str(os.getpid()),
                                          '--json',code=2).stdout)
            self.assertEqual(refused['status'], 'refused')
            self.assertNotIn('terminated_pid', refused)
            self.assertFalse((self.output/'generated').exists())
            self.assertEqual(json.loads(self.cli('config','demo').stdout)['plans'][0]['status'],
                             'awaiting_approval')
        self.assertEqual((self.output/'plan.json').read_bytes(), original)
        unlocked = json.loads(self.cli('unlock','demo',number,'--json').stdout)
        self.assertEqual(unlocked['status'], 'unlocked')
        self.assertNotIn('terminated_pid', unlocked)
        cancelled = json.loads(self.cli('resume','demo',number,'--cancel','--json').stdout)
        self.assertEqual(cancelled['status'], 'cancelled')
        self.assertEqual(owner.stat().st_ino, inode)
        self.assertEqual(json.loads(self.cli('status','--json').stdout), [])

    def test_numbered_approval_of_existing_receipt_and_tamper_refusal(self):
        draft = self.prepare()
        number = str(draft['number'])
        path = self.output/'plan.json'
        original = path.read_bytes()
        modified = json.loads(original)
        modified['budget_usd_micros'] += 1
        path.write_text(json.dumps(modified))
        self.cli('resume','demo',number,'--approve',code=2)
        self.assertFalse((self.output/'generated').exists())
        path.write_bytes(original)
        approved = json.loads(self.cli('resume','demo',number,'--approve','--wait','--no-publish','--json').stdout)
        self.assertEqual(approved['status'],'passed')
        self.assertEqual((self.output/'launched').read_text().splitlines(), ['started'])

    def test_changed_budget_after_refusal_replaces_only_the_unsubmitted_draft(self):
        self.options.pop('generator')
        self.options.pop('settings_args')
        card = self.install_card()
        self.terminal_run('non',code=2)
        first, = json.loads(self.cli('config','demo').stdout)['plans']
        card.write_text(json.dumps({'recipe':self.options,'budget_usd':1.25}))
        self.git('commit','-am','Lower ceiling')
        self.terminal_run('non',code=2,budget='1.25')
        second, = json.loads(self.cli('config','demo').stdout)['plans']
        self.assertNotEqual(first['plan_sha256'],second['plan_sha256'])
        self.assertNotEqual(first['output'],second['output'])
        self.assertTrue((Path(first['output'])/'plan.json').is_file())
        self.cli('run','demo','--approve-plan',first['plan_sha256'],code=2)
        self.terminal_run('oui',budget='1.25')
        self.assertEqual((Path(second['output'])/'launched').read_text().splitlines(),['started'])

    def test_remote_cards_update_isolated_sources_and_preserve_ordinary_order(self):
        original = self.git('rev-parse','HEAD')
        remote=self.root/'remote'
        subprocess.run(['git','clone','-q',self.repo,remote],check=True)
        def upstream(*args):
            subprocess.run(['git','-C',remote,*args],check=True,capture_output=True)
        upstream('config','user.name','Local test')
        upstream('config','user.email','test@localhost')
        (remote/'change').write_text('v2')
        upstream('add','.')
        upstream('commit','-m','Next revision')
        target = subprocess.check_output(['git', '-C', remote, 'rev-parse', 'main'], text=True).strip()
        upstream('switch','-c','omnicards')
        (remote/'testcard-4.md').write_text('Numéro du test = 4\nRecette = '+json.dumps(self.options)+'\nBudget USD = 3')
        (remote/'omnicard-2.json').write_text('{"command":"true"}')
        upstream('add','.')
        upstream('commit','-m','Cards')
        self.git('remote','add','origin',str(remote))
        self.cli('register',self.repo,'--name','demo')
        self.assertEqual(self.git('rev-parse','HEAD'),original)
        self.terminal_run('oui')
        self.assertFalse((self.repo/'change').exists())
        self.assertEqual(self.git('rev-parse','HEAD'), original)
        self.assertEqual(self.git('branch','--show-current'),'main')
        self.assertFalse((self.repo/'testcard-4.md').exists())
        results=json.loads(self.cli('status','--json').stdout)
        self.assertEqual(sorted((r['card_number'],r['status']) for r in results),[(2,'passed'),(4,'passed')])
        for result in results:
            workspace = Path(result['test_dir'])
            self.assertTrue(workspace.is_relative_to(self.root/'installation/projects/demo'))
            self.assertEqual((workspace/'change').read_text(), 'v2')
            self.assertEqual((result['test_branch'], result['source_sha']), ('main', target))
        self.assertEqual(json.loads(self.cli('config','demo').stdout)['plans'][0]['source_sha'], target)

    def test_card_cannot_mix_budget_and_ordinary_commands(self):
        path=self.repo/'omnicard.json'
        for fields in [dict(command='true',budget_usd=1),dict(recipe='c05g',command='true'),
                       dict(recipe='c05g',redo=True),dict(recipe='../outside.json')]:
            path.write_text(json.dumps(fields))
            self.assertTrue(json.loads(self.cli('config','demo').stdout)['errors'])
            self.cli('run','demo',code=2)
        self.assertEqual(json.loads(self.cli('status','--json').stdout),[])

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

    def test_recipe_capacity_preflight_checks_local_grant_and_rechecks_at_approval(self):
        self.options['required_parallelism'] = 10
        self.recipe.write_text(json.dumps(self.options))
        args = ('prepare','demo','--recipe',self.recipe,'--budget-usd','3','--json')
        refused = self.cli(*args,code=2)
        self.assertIn('exige 10',refused.stderr)
        self.assertIn('configuré à 1',refused.stderr)
        self.assertFalse((self.state/'plans'/'demo').exists())
        self.cli('set','max_parallelism','10')
        self.cli('config','demo','parallelism','10')
        self.prepare()
        self.cli('config','demo','parallelism','1')
        refused = self.cli('run','demo','--approve-plan',self.sha,code=2)
        self.assertIn('exige 10',refused.stderr)
        self.assertFalse((self.output/'launched').exists())
        self.assertFalse((self.output/'generated').exists())
        self.assertEqual(json.loads(self.cli('status','--json').stdout),[])
        # A global cap lowered after project configuration also refuses.
        self.cli('config','demo','parallelism','10')
        self.cli('set','max_model_parallelism','5')
        refused = self.cli('run','demo','--approve-plan',self.sha,code=2)
        self.assertIn('plafond global 5',refused.stderr)
        self.assertFalse((self.output/'launched').exists())

    def test_nonmodel_recipe_retains_ordinary_width_preflight(self):
        self.options['required_parallelism'] = 3
        self.options['providers'] = []
        self.recipe.write_text(json.dumps(self.options))
        self.cli('set','max_parallelism','3')
        self.cli('set','max_model_parallelism','1')
        refused = self.cli('prepare','demo','--recipe',self.recipe,'--budget-usd','3',code=2)
        self.assertIn('Capacité tests insuffisante',refused.stderr)
        self.cli('config','demo','parallelism','3')
        self.prepare()
        self.cli('set','max_parallelism','2')
        refused = self.cli('run','demo','--approve-plan',self.sha,code=2)
        self.assertIn('plafond global 2',refused.stderr)

    def test_explicit_model_declaration_uses_independent_local_ceiling(self):
        self.options['required_model_parallelism'] = 3
        self.options['providers'] = [] # local models also qualify
        self.recipe.write_text(json.dumps(self.options))
        self.cli('set','max_parallelism','1')
        self.cli('set','max_model_parallelism','3')
        self.cli('config','demo','model_parallelism','3')
        self.prepare()
        config = json.loads(self.cli('config','demo').stdout)
        self.assertEqual(config['parallelism'],1)
        self.assertEqual(config['model_parallelism'],3)
        self.cli('config','demo','model_parallelism','2')
        refused = self.cli('run','demo','--approve-plan',self.sha,code=2)
        self.assertIn('exige 3',refused.stderr)
        self.assertFalse((self.output/'generated').exists())

    def test_legacy_model_recipe_and_offline_project_run_concurrently(self):
        self.options.pop('generator')
        self.options.pop('settings_args')
        self.options['required_parallelism'] = 10
        self.options['parameters']['slow'] = 1
        self.options['parameters']['grant-check'] = 10
        self.recipe.write_text(json.dumps(self.options))
        # Existing operator settings with 10 model workers are reused.
        self.cli('set','max_parallelism','10')
        self.cli('config','demo','parallelism','10')
        self.cli('set','max_model_parallelism','10')
        self.cli('set','max_parallelism','2')
        self.prepare()
        offline = self.repo.parent/'offline'
        offline.mkdir()
        (offline/'.omnitest.json').write_text(json.dumps({
            'schema_version':1,'name':'offline',
            'tests':[{'id':'local','argv':['python3','-c',
                "import os; assert os.environ['OMNITEST_MODEL_PARALLELISM']=='0'; assert os.environ['OMNITEST_TEST_PARALLELISM']=='1'"]}],
            'publication':{'enabled':False}}))
        for argv in (['init','-q'],['config','user.name','Local test'],
                     ['config','user.email','test@localhost'],['add','.'],['commit','-qm','fixture']):
            subprocess.run(['git','-C',offline,*argv],check=True)
        self.cli('register',offline,'--name','offline')
        run, = json.loads(self.cli('run','demo','--approve-plan',self.sha,'--json','--no-publish').stdout)
        try:
            deadline = time.monotonic()+10
            while not (self.output/'granted').exists():
                self.assertLess(time.monotonic(),deadline)
                time.sleep(.05)
            self.cli('offline','--offline','--wait','--no-publish')
            status = json.loads(self.cli('status',run['id'],'--json').stdout)
            self.assertFalse(status['complete'])
            self.assertEqual(status['parallelism'],1)
            self.assertEqual(status['model_parallelism'],10)
        finally:
            self.cli('stop',run['id'])
            deadline = time.monotonic()+10
            while not json.loads(self.cli('status',run['id'],'--json').stdout)['complete']:
                self.assertLess(time.monotonic(),deadline)
                time.sleep(.05)

    def test_independent_model_cohort_uses_distinct_checkouts_and_model_grants(self):
        self.check_independent_cohort(models=True)

    def test_independent_ordinary_cohort_retains_weighted_test_grants(self):
        self.check_independent_cohort(models=False)

    def test_ready_independent_card_starts_while_next_approval_is_pending(self):
        self.cli('set','max_parallelism','2')
        self.cli('config','demo','model_parallelism','2')
        for n in (22,23):
            recipe = dict(self.options, independent=True, required_model_parallelism=1,
                          parameters={'size':n+10})
            (self.repo/f'omnicard-{n}.json').write_text(json.dumps({'recipe':recipe,'budget_usd':3}))
        self.git('add','.')
        self.git('commit','-m','Two separately approved lanes')
        first = self.state/'plans'/'demo'/'22'/'output'/'launched'
        second = self.state/'plans'/'demo'/'23'/'output'/'launched'
        prompts = []

        def before_reply():
            prompts.append(True)
            if len(prompts) == 1:
                self.assertFalse(first.exists())
                return
            deadline = time.monotonic() + 8
            while not first.exists() and time.monotonic() < deadline:
                time.sleep(.05)
            self.assertTrue(first.exists(), 'first lane waited for the next approval')
            self.assertFalse(second.exists())

        self.terminal_run(['oui','non'],code=2,change=before_reply)
        self.assertEqual(len(prompts),2)
        self.assertEqual(first.read_text().splitlines(),['started'])
        self.assertFalse(second.exists())
        runs = json.loads(self.cli('status','--json').stdout)
        self.assertEqual([(r['card_number'],r['status']) for r in runs],[(22,'passed')])
        plans = json.loads(self.cli('config','demo').stdout)['plans']
        self.assertEqual({p['number']:p['status'] for p in plans},
                         {22:'passed',23:'awaiting_approval'})

    def test_independent_card_does_not_bypass_ordinary_predecessor(self):
        (self.repo/'omnicard-21.json').write_text(json.dumps({'commands':[['true']]}))
        for n in (22,23):
            recipe = dict(self.options, independent=True, required_model_parallelism=1,
                          parameters={'size':n+10})
            (self.repo/f'omnicard-{n}.json').write_text(json.dumps({'recipe':recipe,'budget_usd':3}))
        self.git('add','.')
        self.git('commit','-m','FIFO barrier before two independent cards')
        def before_reply():
            runs = json.loads(self.cli('status','--json').stdout)
            self.assertTrue(all(r['status']=='queued' for r in runs))
            self.assertFalse((self.state/'plans'/'demo'/'22'/'output'/'launched').exists())
        self.terminal_run(['oui','oui'],change=before_reply)
        runs = json.loads(self.cli('status','--json').stdout)
        self.assertEqual(sorted((r['card_number'],r['status']) for r in runs),
                         [(21,'passed'),(22,'passed'),(23,'passed')])

    def test_later_independent_submission_joins_live_cohort_but_ordinary_is_refused(self):
        self.cli('set','max_parallelism','2')
        self.cli('config','demo','model_parallelism','2')
        recipe = dict(self.options, independent=True, required_model_parallelism=1,
                      resumable=True, parameters={'size':32,'slow':1})
        # The fixture generator does not propagate --slow. Use the direct
        # runner contract, which freezes all declared recipe parameters.
        recipe.pop('generator')
        recipe.pop('settings_args')
        (self.repo/'omnicard-22.json').write_text(json.dumps({'recipe':recipe,'budget_usd':3}))
        self.git('add','.')
        self.git('commit','-m','First isolated lane')
        self.terminal_run('oui',wait=False)
        first, = json.loads(self.cli('status','--json').stdout)
        try:
            launched = self.state/'plans'/'demo'/'22'/'output'/'launched'
            deadline = time.monotonic() + 10
            while not launched.exists():
                self.assertLess(time.monotonic(),deadline)
                time.sleep(.05)
            self.assertFalse(json.loads(self.cli('status',first['id'],'--json').stdout)['complete'])
            recipe['parameters'] = {'size':33}
            (self.repo/'omnicard-23.json').write_text(json.dumps({'recipe':recipe,'budget_usd':3}))
            self.git('add','.')
            self.git('commit','-m','Later isolated lane')
            self.terminal_run('oui',latest=True)
            runs = {r['card_number']:r for r in json.loads(self.cli('status','--json').stdout)}
            self.assertEqual(runs[23]['status'],'passed')
            self.assertEqual(runs[22]['id'],first['id'])
            self.assertFalse(runs[22]['complete'])
            self.assertEqual(launched.read_text().splitlines(),['started'])
            (self.repo/'omnicard-24.json').write_text(json.dumps({'commands':[['true']]}))
            self.git('add','.')
            self.git('commit','-m','Ordinary card must not join running cohort')
            refused = self.cli('run','demo','--latest','--no-publish',code=2)
            self.assertIn('File indépendante active',refused.stderr)
            self.assertEqual(len(json.loads(self.cli('status','--json').stdout)),2)
        finally:
            current = json.loads(self.cli('status',first['id'],'--json').stdout)
            if not current['complete']:
                self.cli('stop',first['id'])
                deadline = time.monotonic()+10
                while not json.loads(self.cli('status',first['id'],'--json').stdout)['complete']:
                    self.assertLess(time.monotonic(),deadline)
                    time.sleep(.05)

    def check_independent_cohort(self, *, models):
        self.cli('set','max_parallelism','2' if models else '10')
        self.cli('config','demo','parallelism','1' if models else '10')
        self.cli('set','max_model_parallelism','10' if models else '1')
        if models:
            self.cli('config','demo','model_parallelism','10')
        for n,width,size in [(22,8,81),(23,2,22)]:
            recipe=dict(self.options, independent=True, parameters={'size':size})
            # Exercise both legacy and explicit model declarations. Ordinary
            # cohorts continue using exact test widths with no model leases.
            field = 'required_model_parallelism' if models and n==23 else 'required_parallelism'
            recipe[field] = width
            if not models:
                recipe.update(providers=[])
                recipe.pop('generator')
                recipe.pop('settings_args')
            (self.repo/f'omnicard-{n}.json').write_text(json.dumps({'recipe':recipe,'budget_usd':3}))
        after=self.root/'after'
        (self.repo/'omnicard-24.json').write_text(json.dumps({'commands':[
            ['python3','-c',f'import pathlib,time; pathlib.Path({str(after)!r}).write_text(str(time.monotonic()))']]}))
        self.git('add','.')
        self.git('commit','-m','Independent recipe cohort then ordinary card')
        self.terminal_run(['oui','oui'])
        plans=json.loads(self.cli('config','demo').stdout)['plans']
        self.assertEqual(len(plans),2)
        results=json.loads(self.cli('status','--json').stdout)
        self.assertEqual(sorted((r['card_number'],r['status']) for r in results),
                         [(22,'passed'),(23,'passed'),(24,'passed')])
        intervals=[json.loads((Path(p['output'])/'overlap.json').read_text()) for p in plans]
        self.assertEqual({i['width'] for i in intervals},{8,2})
        for i in intervals:
            self.assertEqual((i['tests'],i['models']),
                             (1,i['width']) if models else (i['width'],0))
        self.assertLess(max(i['start'] for i in intervals),min(i['end'] for i in intervals))
        self.assertGreater(float(after.read_text()),max(i['end'] for i in intervals))
        self.assertEqual(len({p['test_dir'] for p in plans}),2)
        self.assertTrue(all(Path(p['test_dir']) != self.repo for p in plans))
        self.assertEqual(self.git('status','--porcelain'),'')

    def test_independent_plan_requires_private_card_and_explicit_width(self):
        self.recipe.write_text(json.dumps(dict(self.options,independent=True)))
        refused=self.cli('prepare','demo','--recipe',self.recipe,'--budget-usd','3',code=2)
        self.assertIn('required_parallelism',refused.stderr)
        self.recipe.write_text(json.dumps(dict(self.options,independent=True,required_parallelism=1)))
        refused=self.cli('prepare','demo','--recipe',self.recipe,'--budget-usd','3',code=2)
        self.assertIn('copie Git isolée',refused.stderr)
        self.recipe.write_text(json.dumps(dict(self.options,independent=True,required_model_parallelism=1)))
        refused=self.cli('prepare','demo','--recipe',self.recipe,'--budget-usd','3',code=2)
        self.assertIn('copie Git isolée',refused.stderr)

    def test_recipe_required_parallelism_rejects_bad_declarations(self):
        for field in ('required_parallelism','required_model_parallelism'):
            for bad in (0, 65, "10", True):
                with self.subTest(field=field,bad=bad):
                    self.options[field] = bad
                    self.recipe.write_text(json.dumps(self.options))
                    refused = self.cli('prepare','demo','--recipe',self.recipe,'--budget-usd','3',code=2)
                    self.assertIn(field,refused.stderr)
            self.options.pop(field)
        self.options.update(required_parallelism=2,required_model_parallelism=2)
        self.recipe.write_text(json.dumps(self.options))
        self.cli('prepare','demo','--recipe',self.recipe,'--budget-usd','3',code=2)

    def test_abandon_interrupted_plan_preserves_receipts_and_releases_project(self):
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
        self.cli('abandon',run['id'],code=2)
        self.cli('stop',run['id'])
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            state = json.loads(self.cli('status',run['id'],'--json').stdout)
            if state['status'] == 'interrupted' and state['complete']:
                break
            time.sleep(.05)
        self.assertEqual(state['status'],'interrupted')
        self.assertFalse(state['execution_complete'])
        self.cli('config','demo','parallelism','2',code=2)
        plan = (self.output/'plan.json').read_bytes()
        self.cli('abandon','demo',code=2)  # explicit ID, never an ambiguous alias
        closed = json.loads(self.cli('abandon',run['id'],'--json').stdout)
        self.assertTrue(closed['abandoned'])
        self.assertTrue(closed['execution_complete'])
        self.assertTrue(closed['complete'])
        self.cli('config','demo','parallelism','2')
        self.cli('abandon',run['id'])
        self.cli('resume',run['id'],'--wait',code=2)
        self.cli('run','demo','--approve-plan',self.sha,code=2)
        self.cli('serve','--once')
        self.assertEqual(launched.read_text().splitlines(),['started'])
        self.assertEqual((self.output/'plan.json').read_bytes(),plan)
        report = json.loads((self.state/'runs'/run['id']/'reports'/'report.json').read_text())
        self.assertTrue(report['abandoned'])
        self.assertEqual(report['status'],'interrupted')
        self.assertTrue((self.state/'runs'/run['id']/'reports'/'sealed.json').exists())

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

    def test_preparation_refusal_preserves_private_diagnostic_without_run(self):
        self.options['parameters']['prepare-refuse'] = 1
        self.recipe.write_text(json.dumps(self.options))
        result = self.cli('prepare','demo','--recipe',self.recipe,
                          '--budget-usd','3','--number','47',code=2)
        self.assertIn('Diagnostic déclaré : preparation',result.stderr)
        self.assertNotIn('NEVER-PUBLISH',result.stderr)
        folder = self.state/'plans'/'demo'/'47'
        log = folder/'output-preparation.log'
        self.assertIn('private diagnostic',log.read_text())
        self.assertIn('NEVER-PUBLISH',log.read_text())
        self.assertEqual(log.stat().st_mode & 0o777,0o600)
        receipt = folder/'output-preparation.json'
        self.assertEqual(json.loads(receipt.read_text()),{
            'status':'blocked','stage':'preparation','exit_code':2,
            'runner_diagnostics':{'code':'preparation','phase':'preparation'}})
        self.assertEqual(receipt.stat().st_mode & 0o777,0o600)
        self.assertFalse((folder/'receipt.json').exists())
        self.assertEqual(json.loads(self.cli('status','--json').stdout),[])

    def test_preparation_refusal_never_echoes_unknown_diagnostic_code(self):
        self.options['parameters']['prepare-refuse'] = 2
        self.recipe.write_text(json.dumps(self.options))
        result = self.cli('prepare','demo','--recipe',self.recipe,
                          '--budget-usd','3','--number','48',code=2)
        self.assertNotIn('private-diagnostic-code',result.stderr)
        folder = self.state/'plans'/'demo'/'48'
        log = folder/'output-preparation.log'
        before = log.read_bytes()
        self.assertIn(b'private-diagnostic-code',before)
        self.assertEqual(json.loads((folder/'output-preparation.json').read_text()),{
            'status':'blocked','stage':'preparation','exit_code':2})
        self.cli('prepare','demo','--recipe',self.recipe,
                 '--budget-usd','3','--number','48',code=2)
        self.assertEqual(log.read_bytes(),before)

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
        folder = Path(self.cli('report',run['id']).stdout.strip())
        report = json.loads((folder/'report.json').read_text())
        failure = json.loads((folder/'errorcard.json').read_text())['failures'][0]
        self.assertEqual(failure['cause'], 'plan_runner_refused')
        self.assertEqual(failure['runner_reported_diagnostic'], 'credentials')
        self.assertEqual(report['units'][0]['attempts'][0]['runner_reported_diagnostic'], 'credentials')
        expected = {"code":"credentials","phase":"credentials","authorization":"verified",
                    "ledger":"verified","reserved_posts":0,"credentials":"rejected","availability":"not_checked"}
        self.assertEqual(failure['runner_diagnostics'], expected)
        self.assertEqual(report['units'][0]['attempts'][0]['runner_diagnostics'], expected)
        for name in ('report.json', 'errorcard.json', 'report.md', 'junit.xml'):
            contents = (folder/name).read_text()
            self.assertIn('reserved_posts', contents)
            self.assertNotIn('NEVER-PUBLISH', contents)

    def test_refusal_diagnostic_rejects_non_allowlisted_output(self):
        self.options.pop('generator')
        self.options.pop('settings_args')
        self.options['parameters']['refuse'] = 2
        self.recipe.write_text(json.dumps(self.options))
        self.prepare()
        run, = json.loads(self.approve(code=2).stdout)
        folder = Path(self.cli('report',run['id']).stdout.strip())
        for name in ('report.json', 'errorcard.json', 'report.md', 'junit.xml'):
            self.assertNotIn('private-test-value', (folder/name).read_text())
        failure = json.loads((folder/'errorcard.json').read_text())['failures'][0]
        self.assertEqual(failure['cause'], 'plan_runner_refused')
        self.assertNotIn('runner_reported_diagnostic', failure)
        self.assertNotIn('runner_diagnostics', failure)

    def test_named_inference_resource_refusal_is_reportable(self):
        self.options.pop('generator')
        self.options.pop('settings_args')
        self.options['parameters']['refuse'] = 4
        self.recipe.write_text(json.dumps(self.options))
        self.prepare()
        run, = json.loads(self.approve(code=2).stdout)
        folder = Path(self.cli('report',run['id']).stdout.strip())
        failure = json.loads((folder/'errorcard.json').read_text())['failures'][0]
        self.assertEqual(failure['runner_reported_diagnostic'],'inference_pool_unavailable')
        self.assertEqual(failure['runner_diagnostics'], {
            'code':'inference_pool_unavailable','phase':'inference_resource',
            'authorization':'verified','ledger':'verified','reserved_posts':0,
            'credentials':'verified','availability':'not_checked'})
        for name in ('report.json', 'errorcard.json', 'report.md', 'junit.xml'):
            self.assertNotIn('NEVER-PUBLISH',(folder/name).read_text())

    def test_error_exit_one_filters_unverified_counts_and_invalid_types(self):
        self.options.pop('generator')
        self.options.pop('settings_args')
        self.options['parameters']['refuse'] = 3
        self.recipe.write_text(json.dumps(self.options))
        self.prepare()
        run, = json.loads(self.approve(code=1).stdout)
        folder = Path(self.cli('report',run['id']).stdout.strip())
        failure = json.loads((folder/'errorcard.json').read_text())['failures'][0]
        self.assertEqual(failure['exit_code'], 1)
        self.assertEqual(failure['cause'], 'test_failed')
        self.assertEqual(failure['runner_diagnostics'],
                         {'code':'credentials','authorization':'verified','ledger':'unverified',
                          'availability':'not_checked'})
        for name in ('report.json', 'errorcard.json', 'report.md', 'junit.xml'):
            self.assertNotIn('PRIVATE-', (folder/name).read_text())
            self.assertNotIn('reserved_posts', (folder/name).read_text())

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
