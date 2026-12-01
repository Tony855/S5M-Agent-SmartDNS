#!/usr/bin/env python3
import importlib.util
import os
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

HELPER = Path(__file__).resolve().parents[1] / "server-installer" / "with-mihomo-update-lock.py"
SPEC = importlib.util.spec_from_file_location("mihomo_lock_helper", HELPER)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class MihomoInstallerLockTests(unittest.TestCase):
    def test_lock_is_exclusive_between_independent_descriptors(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "lock")
            Path(path).touch()
            first = MODULE.open_and_lock(path)
            try:
                with self.assertRaises(SystemExit):
                    MODULE.open_and_lock(path)
            finally:
                os.close(first)
            second = MODULE.open_and_lock(path)
            os.close(second)

    def test_symlink_lock_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            target = os.path.join(directory, "target")
            link = os.path.join(directory, "lock")
            Path(target).touch()
            os.symlink(target, link)
            with self.assertRaises(SystemExit):
                MODULE.open_and_lock(link)

    def test_lock_directory_requires_canonical_service_traversal_mode(self):
        with tempfile.TemporaryDirectory() as directory:
            os.chmod(directory, 0o755)
            MODULE.validate_lock_directory(directory, expected_uid=os.getuid())
            os.chmod(directory, 0o700)
            with self.assertRaises(SystemExit):
                MODULE.validate_lock_directory(directory, expected_uid=os.getuid())

    def test_lock_directory_rejects_group_or_world_writable_mode(self):
        with tempfile.TemporaryDirectory() as directory:
            os.chmod(directory, 0o777)
            with self.assertRaises(SystemExit):
                MODULE.validate_lock_directory(directory, expected_uid=os.getuid())

    def test_lock_directory_rejects_symlink(self):
        with tempfile.TemporaryDirectory() as directory:
            target = os.path.join(directory, "target")
            link = os.path.join(directory, "link")
            os.mkdir(target, 0o755)
            os.symlink(target, link)
            with self.assertRaises(SystemExit):
                MODULE.validate_lock_directory(link, expected_uid=os.getuid())

    def test_non_regular_lock_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(SystemExit):
                MODULE.open_and_lock(directory)

    def test_missing_legacy_lock_is_created_with_service_access(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, ".mihomo-update.lock")
            fd = MODULE.create_and_lock_legacy(path, os.getegid(), owner_uid=os.geteuid())
            try:
                info = os.stat(path, follow_symlinks=False)
                self.assertTrue(stat.S_ISREG(info.st_mode))
                self.assertEqual(stat.S_IMODE(info.st_mode), 0o660)
                self.assertEqual(info.st_uid, os.geteuid())
                self.assertEqual(info.st_gid, os.getegid())
                with self.assertRaises(SystemExit):
                    MODULE.open_and_lock(path)
            finally:
                os.close(fd)

    def test_existing_legacy_lock_is_not_reowned_or_chmodded(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, ".mihomo-update.lock")
            Path(path).touch(mode=0o640)
            before = os.stat(path)
            fd = MODULE.create_and_lock_legacy(path, os.getegid(), owner_uid=os.geteuid())
            try:
                after = os.stat(path)
                self.assertEqual(stat.S_IMODE(after.st_mode), stat.S_IMODE(before.st_mode))
                self.assertEqual(after.st_uid, before.st_uid)
                self.assertEqual(after.st_gid, before.st_gid)
            finally:
                os.close(fd)


    def test_concurrent_legacy_lock_creation_has_single_winner(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, ".mihomo-update.lock")
            barrier = threading.Barrier(2)
            outcomes = []
            outcome_lock = threading.Lock()

            def contender():
                barrier.wait()
                fd = None
                try:
                    fd = MODULE.create_and_lock_legacy(
                        path, os.getegid(), owner_uid=os.geteuid()
                    )
                    outcome = ("locked", fd)
                except BaseException as exc:
                    outcome = ("blocked", exc)
                with outcome_lock:
                    outcomes.append(outcome)

            threads = [threading.Thread(target=contender) for _ in range(2)]
            for thread in threads:
                thread.start()
            for thread in threads:
                thread.join(timeout=5)

            self.assertTrue(all(not thread.is_alive() for thread in threads))
            winners = [item for item in outcomes if item[0] == "locked"]
            losers = [item for item in outcomes if item[0] == "blocked"]
            self.assertEqual(len(winners), 1)
            self.assertEqual(len(losers), 1)
            try:
                info = os.stat(path, follow_symlinks=False)
                self.assertTrue(stat.S_ISREG(info.st_mode))
                with self.assertRaises(SystemExit):
                    MODULE.open_and_lock(path)
            finally:
                os.close(winners[0][1])


    def test_lock_descriptor_survives_bash_exec_handoff(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "lock")
            Path(path).touch()
            fd = MODULE.open_and_lock(path)
            child_code = (
                "import fcntl, os, sys\n"
                "fd = os.open(sys.argv[1], os.O_RDWR)\n"
                "try:\n"
                " fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
                "except BlockingIOError:\n"
                " print('INHERITED_LOCK_HELD')\n"
                "else:\n"
                " print('LOCK_WAS_RELEASED')\n"
                " raise SystemExit(1)\n"
            )
            try:
                result = subprocess.run(
                    ["bash", "-c", 'exec python3 -c "$1" "$2"', "_", child_code, path],
                    pass_fds=(fd,),
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("INHERITED_LOCK_HELD", result.stdout)
            finally:
                os.close(fd)


    def test_parent_holds_lock_until_installer_child_exits(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "lock")
            marker = os.path.join(directory, "child-ready")
            Path(path).touch()
            parent_code = """
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("lock_helper", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
fd = mod.open_and_lock(sys.argv[2])
cmd = [sys.executable, "-c", "import pathlib,time,sys; pathlib.Path(sys.argv[1]).write_text('ready'); time.sleep(0.5)", sys.argv[3]]
raise SystemExit(mod.run_locked_command(cmd, [fd], env=os.environ.copy()))
"""
            parent = subprocess.Popen(
                [sys.executable, "-c", parent_code, str(HELPER), path, marker],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                import time
                deadline = time.monotonic() + 3
                while not os.path.exists(marker) and time.monotonic() < deadline:
                    time.sleep(0.01)
                self.assertTrue(os.path.exists(marker), "installer child did not start")
                with self.assertRaises(SystemExit):
                    MODULE.open_and_lock(path)
            finally:
                stdout, stderr = parent.communicate(timeout=5)
            self.assertEqual(parent.returncode, 0, stderr or stdout)
            next_fd = MODULE.open_and_lock(path)
            os.close(next_fd)


    def test_parent_forwards_termination_to_installer_process_group(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "lock")
            marker = os.path.join(directory, "child-ready")
            Path(path).touch()
            parent_code = """
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("lock_helper", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
fd = mod.open_and_lock(sys.argv[2])
cmd = [sys.executable, "-c", "import pathlib,time,sys; pathlib.Path(sys.argv[1]).write_text('ready'); time.sleep(30)", sys.argv[3]]
raise SystemExit(mod.run_locked_command(cmd, [fd], env=os.environ.copy()))
"""
            parent = subprocess.Popen(
                [sys.executable, "-c", parent_code, str(HELPER), path, marker],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            import time
            deadline = time.monotonic() + 3
            while not os.path.exists(marker) and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertTrue(os.path.exists(marker), "installer child did not start")
            parent.send_signal(__import__("signal").SIGTERM)
            stdout, stderr = parent.communicate(timeout=5)
            self.assertEqual(parent.returncode, 143, stderr or stdout)
            next_fd = MODULE.open_and_lock(path)
            os.close(next_fd)


    def test_parent_preserves_installer_exit_status(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "lock")
            Path(path).touch()
            fd = MODULE.open_and_lock(path)
            status = MODULE.run_locked_command(
                [sys.executable, "-c", "raise SystemExit(37)"],
                [fd],
                env=os.environ.copy(),
            )
            self.assertEqual(status, 37)



if __name__ == "__main__":
    unittest.main()
