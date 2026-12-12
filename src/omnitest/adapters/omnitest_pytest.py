"""Small pytest bridge: structured collection and optional durable events.

The campaign controller is Nim. This module only exposes pytest's public hooks.
It is embedded in the Nim executable and materialized outside the source checkout.
"""
from __future__ import annotations

import json
import os
import tempfile


def _atomic_json(path, value):
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, mode=0o700, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(prefix=".pytest-", dir=parent)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
            json.dump(value, stream, ensure_ascii=False)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
        directory = os.open(parent, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def _event(value):
    path = os.environ.get("OMNITEST_EVENTS_FILE")
    if not path:
        return
    # Event payloads deliberately omit reprs, traceback locals and captured output.
    descriptor = os.open(path, os.O_APPEND | os.O_CREAT | os.O_WRONLY, 0o600)
    try:
        payload = (json.dumps(value, ensure_ascii=False) + "\n").encode("utf-8")
        with os.fdopen(descriptor, "ab", closefd=False) as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
    finally:
        os.close(descriptor)


def pytest_collection_finish(session):
    path = os.environ.get("OMNITEST_COLLECT_FILE")
    if path:
        _atomic_json(path, {"schema_version": 1, "rootpath": str(session.config.rootpath),
                           "nodeids": [item.nodeid for item in session.items]})


def pytest_runtest_logstart(nodeid, location):
    _event({"event": "started", "nodeid": nodeid})


def pytest_runtest_logreport(report):
    _event({"event": "report", "nodeid": report.nodeid,
            "phase": report.when, "outcome": report.outcome,
            "duration_seconds": report.duration})


def pytest_runtest_logfinish(nodeid, location):
    _event({"event": "finished", "nodeid": nodeid})
