"""Linux recovery of an old, never-submitted interactive approval launcher.

No unlink, process-group signal, runner invocation, or financial approval.
Inspect first; a PID explicitly chosen by the operator is required to stop it.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import select
import signal
import sqlite3
import stat
import sys
import time
from contextlib import closing, ExitStack


class Refusal(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise Refusal(reason)


def read_json(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        info = os.fstat(stream.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid()
                and info.st_size <= 8 * 1024 * 1024, 'invalid_private_receipt')
        data = stream.read(8 * 1024 * 1024 + 1)
    require(len(data) <= 8 * 1024 * 1024, 'invalid_private_receipt')
    value = json.loads(data)
    require(isinstance(value, dict), 'invalid_private_receipt')
    return value


def lock_rows(paths):
    identities = {}
    for label, path in paths.items():
        try:
            info = path.lstat()
        except FileNotFoundError:
            continue
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid(), 'invalid_lock_file')
        identities[label] = (os.major(info.st_dev), os.minor(info.st_dev), info.st_ino)
    all_rows = []
    for line in Path('/proc/locks').read_text().splitlines():
        parts = line.split()
        if len(parts) < 8 or parts[1] == '->':
            continue
        dev = parts[5].split(':')
        if len(dev) != 3:
            continue
        key = (int(dev[0], 16), int(dev[1], 16), int(dev[2]))
        all_rows.append((key, int(parts[4]), parts[1], parts[3]))
    rows = {label: [{'pid': pid, 'type': kind, 'mode': mode}
                    for key, pid, kind, mode in all_rows if key == identity]
            for label, identity in identities.items()}
    for label in paths:
        rows.setdefault(label, [])
    return rows, all_rows, identities


def free_now(paths):
    # Probe the same existing lock inodes in the same order as the CLI.
    # Missing files need no probe. Never unlink or recreate any lock.
    with ExitStack() as stack:
        for path in paths.values():
            try:
                fd = os.open(path, os.O_RDWR | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK)
            except FileNotFoundError:
                continue
            stack.callback(os.close, fd)
            info = os.fstat(fd)
            require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid(), 'invalid_lock_file')
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return False
        return True


def process(pid):
    root = Path('/proc') / str(pid)
    raw = (root / 'stat').read_text()
    fields = raw[raw.rindex(')') + 2:].split()
    require(len(fields) >= 20, 'process_identity_unavailable')
    return root, fields[0], fields[19]


def alive(identity):
    if not identity:
        return False
    try:
        pid, boot, start = identity.split(':')
        _, state, actual = process(int(pid))
        return (state not in ('Z', 'X') and start == actual and
                boot == Path('/proc/sys/kernel/random/boot_id').read_text().strip())
    except (OSError, ValueError, Refusal):
        return False


def check_unsubmitted(root, name, aliases, number, fingerprint):
    folder = root / 'plans' / name / str(number)
    record = read_json(folder / 'receipt.json')
    subdir = record.get('output_directory', 'output')
    require(isinstance(subdir, str) and (subdir == 'output' or subdir.startswith('output-'))
            and Path(subdir).name == subdir, 'plan_identity_changed')
    output = folder / subdir
    require(record.get('project') == name and record.get('number') == number
            and record.get('plan_sha256') == fingerprint
            and record.get('output') == str(output), 'plan_identity_changed')
    require(not os.path.lexists(folder / (subdir + '-cancelled.json')), 'plan_cancelled')
    plan = read_json(output / 'plan.json')
    actual = hashlib.sha256(json.dumps(plan, sort_keys=True, separators=(',', ':'),
                                        allow_nan=False).encode()).hexdigest()
    require(actual == fingerprint, 'plan_identity_changed')
    # These are additional conservative witnesses, not the generic accounting
    # contract. The Omnitest run registry is the primary submission boundary.
    for marker in ('authorization.json', 'ledger-started.json'):
        require(not os.path.lexists(output / marker), 'authorization_evidence_present')
    names = sorted(set([name, *aliases]))
    slots = ','.join('?' for _ in names)
    with closing(sqlite3.connect((root / 'state.sqlite3').as_uri() + '?mode=ro', uri=True,
                                timeout=1)) as db:
        db.execute('PRAGMA query_only=ON')
        db.execute('BEGIN')
        require(not db.execute(f'SELECT 1 FROM card_index WHERE project IN ({slots}) AND number=?',
                               (*names, str(number))).fetchone(), 'plan_already_submitted')
        for (document,) in db.execute(f'SELECT document FROM runs WHERE project IN ({slots})', names):
            run = json.loads(document)
            card = run.get('card') or {}
            require(card.get('plan_sha256') != fingerprint and card.get('number') != number,
                    'plan_already_submitted')
            require(not (not run.get('complete') and run.get('status') in
                         ('queued', 'running', 'prepared', 'paused'))
                    and not alive(run.get('controller_identity')), 'active_campaign')


def owner(paths, requested=None):
    rows, all_rows, identities = lock_rows(paths)
    entries = [rows[label] for label in paths]
    require(all(len(items) == 1 for items in entries), 'not_single_legacy_holder')
    first, second = (items[0] for items in entries)
    pid = first['pid']
    require(pid > 1 and first == second and first['type'] == 'FLOCK' and first['mode'] == 'WRITE',
            'not_single_legacy_holder')
    require(requested is None or requested == pid, 'pid_does_not_own_both_locks')
    require({key for key, p, kind, mode in all_rows if p == pid and kind == 'FLOCK'}
            == set(identities.values()), 'holder_owns_other_flocks')
    return pid


def check_process(pid, expected_exe, selectors, root, *, stopped=False):
    proc, state, start = process(pid)
    require(proc.stat().st_uid == os.geteuid(), 'holder_uid_mismatch')
    exe = os.readlink(proc / 'exe').removesuffix(' (deleted)')
    require(exe == expected_exe, 'holder_is_not_this_omnitest_installation')
    argv = (proc / 'cmdline').read_bytes().split(b'\0')
    args = [os.fsdecode(arg) for arg in argv[:-1]]
    positional = []
    i = 1
    while i < len(args):
        arg = args[i]
        if arg in ('--wait', '--no-publish', '--latest'):
            pass
        elif arg == '--state' or arg.startswith('--state='):
            if arg == '--state':
                i += 1
                require(i < len(args), 'holder_command_not_interactive_run')
                value = args[i]
            else:
                value = arg.partition('=')[2]
            # Refuse relative custom state paths; the exact kernel locks
            # already identify the default/OMNITEST_HOME state.
            require(Path(value).is_absolute() and Path(value).resolve() == root,
                    'holder_state_mismatch')
        elif arg.startswith('-'):
            raise Refusal('holder_command_not_interactive_run')
        else:
            positional.append(arg)
        i += 1
    require(len(positional) == 2 and positional[0] == 'run'
            and positional[1].casefold() in {s.casefold() for s in selectors},
            'holder_command_not_interactive_run')
    # Some kernels omit task/children. Inspect visible PPIDs instead; the
    # final inspection runs with the holder stopped, so it cannot fork.
    for child in Path('/proc').iterdir():
        if not child.name.isdecimal():
            continue
        try:
            raw = (child / 'stat').read_text()
        except FileNotFoundError:
            continue
        fields = raw[raw.rindex(')') + 2:].split()
        require(len(fields) >= 2 and int(fields[1]) != pid, 'holder_has_children')
    terminal = os.readlink(proc / 'fd/0')
    require(terminal.startswith(('/dev/pts/', '/dev/tty')), 'holder_stdin_not_terminal')
    if stopped:
        require(state == 'T', 'holder_not_stopped')
    else:
        require(state in ('S', 'T'), 'holder_not_waiting')
        if state == 'S':
            read_number = {'x86_64': 0, 'aarch64': 63, 'armv7l': 3, 'i686': 3}.get(platform.machine())
            try:
                syscall = (proc / 'syscall').read_text().split()
                reading = (read_number is not None and len(syscall) >= 2 and
                           int(syscall[0], 0) == read_number and int(syscall[1], 0) == 0)
            except (OSError, ValueError):
                reading = False
            require(reading, 'stdin_wait_not_confirmed')
    return state, start


def recover(root, name, aliases, selectors, number, fingerprint, expected_exe, requested=None):
    digest = hashlib.sha1(name.encode()).hexdigest()
    paths = {kind: root / 'locks' / f'{kind}-{digest}.lock' for kind in ('project', 'worker')}
    report = {'project': name, 'number': number, 'plan_sha256': fingerprint,
              'status': 'refused', 'locks': {}, 'new_physical_posts': 0}
    fd = None
    stopped_by_us = killed = False
    try:
        check_unsubmitted(root, name, aliases, number, fingerprint)
        report['locks'], _, _ = lock_rows(paths)
        if free_now(paths):
            report['status'] = 'unlocked'
            return report, 0
        pid = owner(paths, requested)
        report['pid'] = pid
        state, identity = check_process(pid, expected_exe, selectors, root)
        report['process_state'] = state
        if requested is None:
            report['status'] = 'legacy_waiter'
            return report, 2
        require(hasattr(os, 'pidfd_open') and hasattr(signal, 'pidfd_send_signal'), 'pidfd_unavailable')
        fd = os.pidfd_open(pid)
        state, current_identity = check_process(pid, expected_exe, selectors, root)
        require(owner(paths, pid) == pid and current_identity == identity, 'holder_identity_changed')
        # Freeze the exact process, then recheck the durable submission boundary.
        # If it advanced while we were inspecting it, do not terminate it.
        if state != 'T':
            signal.pidfd_send_signal(fd, signal.SIGSTOP)
            stopped_by_us = True
        deadline = time.monotonic() + 2
        while process(pid)[1] != 'T' and time.monotonic() < deadline:
            time.sleep(.02)
        require(owner(paths, pid) == pid and
                check_process(pid, expected_exe, selectors, root, stopped=True)[1] == identity,
                'holder_identity_changed')
        check_unsubmitted(root, name, aliases, number, fingerprint)
        # SIGTERM cannot reliably remove a stopped process. SIGKILL is sent
        # only to the explicitly selected, revalidated pidfd, never a group.
        signal.pidfd_send_signal(fd, signal.SIGKILL)
        killed = True
        poller = select.poll()
        poller.register(fd, select.POLLIN)
        require(bool(poller.poll(4000)), 'holder_exit_unconfirmed')
        require(free_now(paths), 'another_holder_or_inherited_lock')
        report['status'] = 'unlocked'
        report['terminated_pid'] = pid
        return report, 0
    except Refusal as error:
        report['reason'] = str(error)
    except (OSError, ValueError, TypeError, KeyError, sqlite3.Error):
        report['reason'] = 'local_evidence_unavailable'
    finally:
        if fd is not None:
            if stopped_by_us and not killed:
                try:
                    signal.pidfd_send_signal(fd, signal.SIGCONT)
                except OSError:
                    pass
            os.close(fd)
    if killed:
        report['terminated_pid'] = report.get('pid')
    return report, 2


def main(argv):
    root, name, aliases, selectors, number, fingerprint, exe, pid = argv
    report, code = recover(Path(root).resolve(), name, json.loads(aliases), json.loads(selectors),
                           int(number), fingerprint, exe, int(pid) if pid else None)
    print(json.dumps(report, sort_keys=True))
    return code


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
