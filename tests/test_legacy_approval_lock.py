"""Real flock/PTY/pidfd controls, no Omnitest runner or credentials."""
import hashlib
import json
import os
from pathlib import Path
import pty
import select
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import closing

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'src/omnitest/adapters'))
import legacy_approval_lock as lock


class RecoveryTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.name = 'demo'
        self.number = 542
        self.exe = str(Path(sys.executable).resolve())
        self.folder = self.root / 'plans/demo/542'
        self.output = self.folder / 'output'
        self.output.mkdir(parents=True)
        self.plan = {'budget_usd_micros': 20_000_000, 'jobs': [1, 2]}
        self.fingerprint = hashlib.sha256(json.dumps(self.plan, sort_keys=True,
            separators=(',', ':')).encode()).hexdigest()
        (self.output / 'plan.json').write_text(json.dumps(self.plan))
        (self.folder / 'receipt.json').write_text(json.dumps({'project': self.name,
            'number': self.number, 'output': str(self.output), 'plan_sha256': self.fingerprint}))
        self.locks = self.root / 'locks'
        self.locks.mkdir()
        digest = hashlib.sha1(self.name.encode()).hexdigest()
        self.paths = [self.locks / f'{kind}-{digest}.lock' for kind in ('project', 'worker')]
        for path in self.paths:
            path.touch(mode=0o600)
        with closing(sqlite3.connect(self.root / 'state.sqlite3')) as db:
            db.executescript('CREATE TABLE runs(project TEXT, document TEXT); '
                             'CREATE TABLE card_index(project TEXT, number TEXT);')
            db.commit()
        self.master, self.slave = pty.openpty()
        self.addCleanup(os.close, self.master)
        self.addCleanup(os.close, self.slave)

    def invoke(self, pid=None):
        return lock.recover(self.root, self.name, [], [self.name], self.number,
                            self.fingerprint, self.exe, pid)

    def holder(self, *, child=False, command='run'):
        script = self.root / command
        script.write_text('import os, fcntl, sys, subprocess\n'
                          + f'files = [open(p, "r+b") for p in {list(map(str, self.paths))!r}]\n'
                          + 'for f in files: fcntl.flock(f, fcntl.LOCK_EX)\n'
                          + ('child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(20)"])\n' if child else '')
                          + 'print("ready", flush=True)\n'
                          + 'try: os.read(0, 100)\n'
                          + ('finally: child.terminate(); child.wait()\n' if child else 'finally: pass\n'))
        proc = subprocess.Popen([self.exe, command, self.name], cwd=self.root,
            stdin=self.slave, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        def cleanup():
            if proc.poll() is None:
                # Normal fixture cleanup, not part of recovery.
                os.write(self.master, b'\n')
                try: proc.wait(timeout=2)
                except subprocess.TimeoutExpired: proc.kill(); proc.wait()
            proc.stdout.close()
            proc.stderr.close()
        self.addCleanup(cleanup)
        self.assertTrue(select.select([proc.stdout], [], [], 5)[0])
        self.assertEqual(proc.stdout.readline(), b'ready\n')
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            if lock.process(proc.pid)[1] == 'S': break
            time.sleep(.02)
        return proc

    def test_free_and_wrong_process(self):
        self.assertEqual(self.invoke()[0]['status'], 'unlocked')
        proc = self.holder(command='not-run')
        report, code = self.invoke(proc.pid)
        self.assertEqual((code, report['reason']), (2, 'holder_command_not_interactive_run'))
        self.assertIsNone(proc.poll())

    @unittest.skipUnless(hasattr(os, 'pidfd_open') and hasattr(signal, 'pidfd_send_signal'), 'pidfd unavailable')
    def test_explicit_recovery_preserves_files(self):
        original = (self.output/'plan.json').read_bytes()
        inodes = [p.stat().st_ino for p in self.paths]
        proc = self.holder()
        report, code = self.invoke()
        self.assertEqual((report['status'], code, report['pid']), ('legacy_waiter', 2, proc.pid), report)
        self.assertIsNone(proc.poll())
        report, code = self.invoke(proc.pid + 1)
        self.assertEqual((code, report['reason']), (2, 'pid_does_not_own_both_locks'))
        self.assertIsNone(proc.poll())
        report, code = self.invoke(proc.pid)
        self.assertEqual((report['status'], code, report['terminated_pid']), ('unlocked', 0, proc.pid), report)
        self.assertEqual(proc.wait(timeout=3), -signal.SIGKILL)
        self.assertEqual(inodes, [p.stat().st_ino for p in self.paths])
        self.assertEqual(original, (self.output/'plan.json').read_bytes())

    def test_submitted_and_active_campaign_refuse(self):
        proc = self.holder()
        with closing(sqlite3.connect(self.root/'state.sqlite3')) as db:
            db.execute('INSERT INTO runs VALUES (?,?)', (self.name, json.dumps({'card': {'number': self.number}, 'status':'passed', 'complete':True})))
            db.commit()
        report, code = self.invoke(proc.pid)
        self.assertEqual((code, report['reason']), (2, 'plan_already_submitted'))
        self.assertIsNone(proc.poll())
        with closing(sqlite3.connect(self.root/'state.sqlite3')) as db:
            db.execute('DELETE FROM runs')
            db.execute('INSERT INTO runs VALUES (?,?)', (self.name, json.dumps({'card': {'number': 541}, 'status':'running', 'complete':False})))
            db.commit()
        report, code = self.invoke(proc.pid)
        self.assertEqual((code, report['reason']), (2, 'active_campaign'))
        self.assertIsNone(proc.poll())

    def test_child_process_refused(self):
        proc = self.holder(child=True)
        report, code = self.invoke(proc.pid)
        self.assertEqual((code, report['reason']), (2, 'holder_has_children'))
        self.assertIsNone(proc.poll())

    @unittest.skipUnless(hasattr(os, 'pidfd_open') and hasattr(signal, 'pidfd_send_signal'), 'pidfd unavailable')
    def test_already_stopped_legacy_holder(self):
        proc = self.holder()
        os.kill(proc.pid, signal.SIGSTOP)
        self.addCleanup(lambda: os.kill(proc.pid, signal.SIGCONT) if proc.poll() is None else None)
        deadline = time.monotonic() + 2
        while lock.process(proc.pid)[1] != 'T':
            self.assertLess(time.monotonic(), deadline)
            time.sleep(.02)
        report, code = self.invoke(proc.pid)
        self.assertEqual((report['status'], code), ('unlocked', 0), report)
        self.assertEqual(proc.wait(timeout=3), -signal.SIGKILL)


if __name__ == '__main__':
    unittest.main(verbosity=2)
