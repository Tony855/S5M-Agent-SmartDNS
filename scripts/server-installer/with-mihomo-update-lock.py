#!/usr/bin/env python3
"""Hold Mihomo maintenance locks across the complete sourced installer run."""

import errno
import fcntl
import grp
import os
import stat
import subprocess
import sys

LOCK_DIR = os.environ.get("MIHOMO_INSTALL_LOCK_DIR", "/run/lock/s5m-server")
NEW_LOCK = os.environ.get(
    "MIHOMO_UPDATE_LOCK_FILE", os.path.join(LOCK_DIR, "mihomo-update.lock")
)
LEGACY_LOCK = os.environ.get(
    "MIHOMO_LEGACY_UPDATE_LOCK_FILE",
    "/var/lib/s5m-server/.mihomo-update.lock",
)


def fail(message):
    print("Mihomo installer lock: " + message, file=sys.stderr)
    raise SystemExit(1)


def open_and_lock(path, create=False):
    flags = os.O_RDWR | getattr(os, "O_CLOEXEC", 0) | getattr(os, "O_NOFOLLOW", 0)
    if create:
        flags |= os.O_CREAT
    try:
        fd = os.open(path, flags, 0o600)
    except OSError as exc:
        fail("cannot safely open %s: %s" % (path, exc))
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode):
        os.close(fd)
        fail("not a regular file: %s" % path)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        os.close(fd)
        if exc.errno in (errno.EACCES, errno.EAGAIN):
            fail("another Mihomo update or installation is active")
        fail("cannot lock %s: %s" % (path, exc))
    os.set_inheritable(fd, True)
    return fd


def create_and_lock_legacy(path, service_gid, owner_uid=0):
    """Create the missing compatibility lock atomically, then hold it.

    O_EXCL ensures an old updater racing to create the same path either owns
    the same inode (and is serialized by flock) or observes our completed
    creation. Existing lock files are never re-owned or chmod'ed.
    """
    flags = (
        os.O_RDWR
        | os.O_CREAT
        | os.O_EXCL
        | getattr(os, "O_CLOEXEC", 0)
        | getattr(os, "O_NOFOLLOW", 0)
    )
    try:
        fd = os.open(path, flags, 0o600)
    except FileExistsError:
        return open_and_lock(path)
    except OSError as exc:
        fail("cannot create legacy compatibility lock %s: %s" % (path, exc))

    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode):
        os.close(fd)
        fail("not a regular file: %s" % path)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        os.fchown(fd, owner_uid, service_gid)
        os.fchmod(fd, 0o660)
    except OSError as exc:
        os.close(fd)
        fail("cannot initialize legacy compatibility lock %s: %s" % (path, exc))
    os.set_inheritable(fd, True)
    return fd


def validate_lock_directory(path, expected_uid=0):
    """Require the canonical root-owned, service-traversable lock directory."""
    try:
        info = os.stat(path, follow_symlinks=False)
    except OSError as exc:
        fail("cannot inspect lock directory %s: %s" % (path, exc))
    mode = stat.S_IMODE(info.st_mode)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != expected_uid:
        fail("lock directory must be owned by uid %s and be a real directory" % expected_uid)
    if mode != 0o755:
        fail("lock directory must have mode 0755 (got %04o)" % mode)


def main():
    if os.geteuid() != 0:
        fail("run the installer as root")
    if len(sys.argv) < 3 or sys.argv[1] != "--":
        fail("expected -- followed by the installer command")

    # Bridge old binaries that still lock the state-directory path. If the
    # service is active but the file is absent, create the same path and hold
    # it rather than aborting. The new lock is acquired below in all cases.
    legacy_fd = None
    if os.path.lexists(LEGACY_LOCK):
        legacy_fd = open_and_lock(LEGACY_LOCK)
    else:
        active = subprocess.run(
            ["systemctl", "is-active", "--quiet", "s5m-server"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        if active.returncode == 0:
            try:
                service_gid = grp.getgrnam("s5m-server").gr_gid
            except KeyError:
                fail("s5m-server group is missing while the service is active")
            legacy_fd = create_and_lock_legacy(LEGACY_LOCK, service_gid)

    os.makedirs(LOCK_DIR, mode=0o755, exist_ok=True)
    validate_lock_directory(LOCK_DIR, expected_uid=0)

    new_fd = open_and_lock(NEW_LOCK, create=True)
    try:
        service_gid = grp.getgrnam("s5m-server").gr_gid
    except KeyError:
        # First installation: the service account is created in phase 20.
        os.fchown(new_fd, 0, 0)
        os.fchmod(new_fd, 0o600)
    else:
        os.fchown(new_fd, 0, service_gid)
        os.fchmod(new_fd, 0o660)

    os.environ["S5M_INSTALL_LOCKS_HELD"] = "1"
    command = sys.argv[2:]
    os.execvpe(command[0], command, os.environ)


if __name__ == "__main__":
    main()
