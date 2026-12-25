"""Opt-in frozen support for approved recipes (Python standard library only).

Omnitest owns preparation/approval, capacity and publication. Projects own
their commands, business ledger and verdicts. This module never calls a model.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
from contextlib import contextmanager

VERSION = 1
KIT_NAME = "omnitest-recipe-kit.py"
MAX_JSON = 8 * 1024 * 1024

class Refusal(Exception):
    pass

def _pairs(items):
    result = {}
    for key, value in items:
        if key in result:
            raise Refusal("duplicate JSON field")
        result[key] = value
    return result

def _constant(_):
    raise Refusal("nonfinite JSON value")

def regular_bytes(path, limit):
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
            raise Refusal("invalid or oversized regular file")
        data = stream.read(limit + 1)
        if len(data) > limit:
            raise Refusal("file exceeds limit")
        return data

def read_json(path):
    value = json.loads(regular_bytes(path, MAX_JSON), object_pairs_hook=_pairs,
                       parse_constant=_constant)
    if not isinstance(value, dict):
        raise Refusal("JSON object required")
    return value

def canonical_bytes(value):
    # This is the existing Omnitest approval format, NOT RFC 8785/JCS.
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()

def fingerprint(value):
    return hashlib.sha256(canonical_bytes(value)).hexdigest()

def sha_file(path):
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise Refusal("not a regular file")
        return hashlib.file_digest(stream, "sha256").hexdigest()

def budget_micros(value):
    if not isinstance(value, str) or not re.fullmatch(r"[0-9]{1,12}(?:\.[0-9]{1,6})?", value):
        raise Refusal("invalid USD ceiling")
    whole, _, fraction = value.partition(".")
    amount = int(whole) * 1_000_000 + int(fraction.ljust(6, "0"))
    if amount <= 0:
        raise Refusal("positive USD ceiling required")
    return amount

def git_source(root):
    def git(*args):
        return subprocess.check_output(["git", "-C", str(root), *args],
                                       text=True, timeout=30).strip()
    if git("status", "--porcelain", "--untracked-files=normal"):
        raise Refusal("source checkout not clean")
    sha = git("rev-parse", "HEAD")
    if not re.fullmatch(r"[0-9a-f]{40,64}", sha):
        raise Refusal("invalid source revision")
    return sha

def write_json(path, value):
    path = Path(path)
    fd, temp = tempfile.mkstemp(prefix=".omni-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(canonical_bytes(value) + b"\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp, path)
        dfd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)

def _relative(value):
    p = Path(value)
    if (p.is_absolute() or not p.parts or any(x in (".", "..") or "\\" in x
        for x in p.parts) or str(p) != value):
        raise Refusal("invalid artifact path")
    return p

def inventory(root, scopes):
    """Seal names, directories, file modes and bytes, including hidden files.
    Scope roots must be disjoint; no links or special files are followed.
    """
    root = Path(root).resolve(strict=True)
    records = {}
    def visit(path):
        name = path.relative_to(root).as_posix()
        if name in records or len(records) >= 10000:
            raise Refusal("overlapping or oversized artifact inventory")
        info = path.lstat()
        mode = stat.S_IMODE(info.st_mode)
        if stat.S_ISDIR(info.st_mode):
            records[name] = {"kind": "dir", "mode": mode}
            for child in sorted(path.iterdir()):
                if child.name in (".git",) or "\\" in child.name:
                    raise Refusal("ambiguous or repository metadata artifact")
                visit(child)
        elif stat.S_ISREG(info.st_mode) and info.st_nlink == 1:
            records[name] = {"kind": "file", "mode": mode, "size": info.st_size,
                             "sha256": sha_file(path)}
        else:
            raise Refusal("linked or special artifact")
    for scope in scopes:
        rel = _relative(scope)
        path = root
        for part in rel.parts:
            path = path / part
            if path.is_symlink():
                raise Refusal("linked artifact path")
        visit(path)
    return records

def copy_tree(source, destination):
    """Copy a private evaluator pack without Git metadata or link traversal."""
    source = Path(source)
    destination = Path(destination)
    if source.is_symlink() or not source.is_dir():
        raise Refusal("regular source directory required")
    src = source.resolve(strict=True)
    if destination.resolve().is_relative_to(src):
        raise Refusal("overlapping input and output")
    records = inventory(src.parent, [src.name])
    destination.mkdir(mode=0o700, exist_ok=False)
    for name, info in sorted(records.items()):
        relative = Path(name).relative_to(src.name)
        if not relative.parts:
            continue
        target = destination / relative
        if info["kind"] == "dir":
            target.mkdir(mode=0o700)
        else:
            data = regular_bytes(src / relative, 64 * 1024 * 1024)
            if hashlib.sha256(data).hexdigest() != info["sha256"]:
                raise Refusal("input changed during copy")
            fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as stream:
                stream.write(data)
            target.chmod(0o700 if info["mode"] & 0o111 else 0o600)
    if inventory(src.parent, [src.name]) != records:
        raise Refusal("input changed during copy")

def verify_plan(output, approval, source, settings, budget=None):
    output = Path(output)
    plan = read_json(output / "plan.json")
    if (not re.fullmatch(r"[0-9a-f]{64}", approval)
        or fingerprint(plan) != approval or plan.get("source_sha") != source
        or plan.get("settings") != settings):
        raise Refusal("approved plan identity differs")
    if budget is None:
        if "budget_usd_micros" in plan:
            raise Refusal("unexpected budget")
    elif plan.get("budget_usd_micros") != budget:
        raise Refusal("approved budget differs")
    if inventory(output, plan["sealed_scopes"]) != plan["artifacts"]:
        raise Refusal("sealed artifact identity differs")
    return plan

def project_keys(path, section, names):
    """Select exact, local-registration-bound .yek/INI section, no shell,
    interpolation, fallback, secret persistence or exception containing values.
    """
    def canonical(name):
        name = name.strip().lower()
        return "nimagent" if name == "nimagentlibrary" else name
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
            or info.st_mode & 0o077 or info.st_size > MAX_JSON):
            raise Refusal("credential file permissions or type")
        raw = stream.read(MAX_JSON + 1)
    if len(raw) > MAX_JSON:
        raise Refusal("credential file too large")
    result, sections, seen = {}, set(), set()
    active = None
    wanted = canonical(section)
    for raw_line in raw.decode("utf-8-sig").splitlines():
        line = raw_line.strip()
        if not line or line.startswith(("#", ";")):
            continue
        if "\0" in line:
            raise Refusal("malformed credential file")
        if line.startswith("["):
            if not re.fullmatch(r"\[[^\[\]]+\]", line):
                raise Refusal("malformed credential section")
            active = canonical(line[1:-1])
            if not active or active in sections:
                raise Refusal("duplicate credential section")
            sections.add(active)
            seen.clear()
            continue
        name, sep, value = line.partition("=")
        name, value = name.strip().upper(), value.strip()
        if not active or not sep or not re.fullmatch(r"[A-Z_][A-Z_0-9]*", name) or name in seen:
            raise Refusal("malformed or duplicate credential variable")
        seen.add(name)
        if value.startswith(("'", '"')):
            if len(value) < 2 or value[-1] != value[0]:
                raise Refusal("unclosed credential value")
            value = value[1:-1]
        if active == wanted and name in names and value:
            result[name] = value
    if wanted not in sections or not result:
        raise Refusal("project credential missing")
    return result

def capacity_fds(required_model_width=0):
    def descriptors(name):
        raw = os.environ.get(name, "")
        if not raw:
            return ()
        if not re.fullmatch(r"[0-9]+(?:,[0-9]+)*", raw):
            raise Refusal("invalid capacity descriptors")
        values = tuple(map(int, raw.split(",")))
        if len(set(values)) != len(values) or any(fd < 3 for fd in values):
            raise Refusal("invalid capacity descriptors")
        for fd in values:
            os.fstat(fd)
        return values
    all_fds = descriptors("OMNITEST_CAPACITY_FDS")
    tests = descriptors("OMNITEST_TEST_CAPACITY_FDS")
    models = descriptors("OMNITEST_MODEL_CAPACITY_FDS")
    if (set(tests) & set(models) or set(all_fds) != set(tests + models)
        or not tests or len(models) != required_model_width
        or os.environ.get("OMNITEST_TEST_PARALLELISM") != str(len(tests))
        or os.environ.get("OMNITEST_MODEL_PARALLELISM") != str(len(models))):
        raise Refusal("capacity grant differs from recipe")
    return all_fds

@contextmanager
def resource_lease(name, wait_seconds=60):
    """Cooperative lease. Hold pipe open while using the resource."""
    if not re.fullmatch(r"[A-Za-z0-9_-]+", name) or not 0 <= wait_seconds <= 300:
        raise Refusal("invalid resource lease")
    exe = os.environ.get("OMNITEST_LEASE_EXE")
    state = os.environ.get("OMNITEST_LEASE_STATE")
    if not exe or not state:
        raise Refusal("Omnitest resource service unavailable")
    import select
    with subprocess.Popen([exe, "--state", state, "lease", name, "--wait-seconds",
                           str(wait_seconds)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as child:
        try:
            if not select.select([child.stdout], [], [], wait_seconds + 5)[0]:
                raise Refusal("resource lease timed out")
            if child.stdout.readline(128) != b"granted\n":
                raise Refusal("resource lease unavailable")
            yield child.stdin.fileno()
        finally:
            child.stdin.close()
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()

def public_json(filename, value, depth=2):
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\.json", filename):
        raise Refusal("invalid proof name")
    if depth not in (2, 3):
        raise Refusal("invalid proof depth")
    directory = os.environ.get("OMNITEST_PROOF_DIR")
    if not directory or int(os.environ.get("OMNITEST_PROOF_DEPTH", "1")) < depth:
        return
    # Caller must construct an allowlisted projection, not pass raw output.
    write_json(Path(directory) / str(depth) / filename, value)

def diagnostic(code, phase):
    # Only controlled fields; private logs are never forwarded.
    print("OMNITEST_DIAGNOSTIC_V2=" + json.dumps({"code": code, "phase": phase}))
    print("OMNITEST_DIAGNOSTIC_V1=" + code)
