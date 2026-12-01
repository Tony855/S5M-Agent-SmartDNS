#!/usr/bin/env python3
import importlib.util
import os
import stat
import tempfile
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


if __name__ == "__main__":
    unittest.main()
