#!/usr/bin/env python3
"""Root-owned, locked monotonic generation state for egress plans."""
from __future__ import annotations

import fcntl
import json
import os
import stat
import tempfile
from contextlib import contextmanager
from pathlib import Path


class GenerationError(ValueError):
    pass


def _check_parent(path: Path, require_root: bool):
    if not require_root:
        return
    current = Path("/")
    for part in path.absolute().parts[1:-1]:
        current = current / part
        st = current.lstat()
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != 0 or st.st_mode & 0o022:
            raise GenerationError("generation state parent directories must be root-owned and not group/world writable")


def _read_state(path: Path, require_root: bool) -> int:
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0)
    try:
        fd = os.open(path, flags)
    except FileNotFoundError:
        return 0
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size > 4096:
            raise GenerationError("generation state must be a bounded regular file")
        if require_root and (st.st_uid != 0 or st.st_mode & 0o077):
            raise GenerationError("generation state must be root-owned mode 0600 or stricter")
        raw = os.read(fd, 4097)
        if len(raw) > 4096:
            raise GenerationError("generation state exceeds 4096 bytes")
    finally:
        os.close(fd)

    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise GenerationError("generation state has duplicate JSON members")
            result[key] = value
        return result

    try:
        value = json.loads(raw, object_pairs_hook=unique)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise GenerationError("generation state is invalid JSON") from exc
    if not isinstance(value, dict) or set(value) != {"schema_version", "generation"}:
        raise GenerationError("generation state schema is invalid")
    if type(value["schema_version"]) is not int or value["schema_version"] != 1:
        raise GenerationError("unsupported generation state schema")
    if type(value["generation"]) is not int or value["generation"] < 0:
        raise GenerationError("stored generation is invalid")
    return value["generation"]


def _write_state(path: Path, requested: int):
    fd, temp_name = tempfile.mkstemp(prefix="." + path.name + ".", dir=path.parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump({"schema_version": 1, "generation": requested}, stream, sort_keys=True)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp_name, path)
        dir_fd = os.open(path.parent, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    finally:
        try:
            os.unlink(temp_name)
        except FileNotFoundError:
            pass


@contextmanager
def generation_transaction(path: Path, requested: int, *, require_root: bool = True):
    """Advance state and hold its exclusive lock through the corresponding plan write."""
    if type(requested) is not int or requested < 1:
        raise GenerationError("requested generation must be a positive integer")
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    _check_parent(path, require_root)
    lock_path = path.with_name(path.name + ".lock")
    flags = os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0)
    lock_fd = os.open(lock_path, flags, 0o600)
    try:
        lock_st = os.fstat(lock_fd)
        if not stat.S_ISREG(lock_st.st_mode) or (require_root and (lock_st.st_uid != 0 or lock_st.st_mode & 0o077)):
            raise GenerationError("generation lock must be a root-owned regular file mode 0600")
        os.fchmod(lock_fd, 0o600)
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        previous = _read_state(path, require_root)
        if requested <= previous:
            raise GenerationError(f"generation rollback/replay rejected: requested {requested}, stored {previous}")
        _write_state(path, requested)
        yield requested
    finally:
        os.close(lock_fd)


def advance_generation(path: Path, requested: int, *, require_root: bool = True) -> int:
    """Atomically persist requested generation iff it strictly exceeds prior state."""
    with generation_transaction(path, requested, require_root=require_root):
        return requested
