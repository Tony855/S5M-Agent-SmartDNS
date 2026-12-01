#!/usr/bin/env python3
import importlib.util
import os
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

    def test_non_regular_lock_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(SystemExit):
                MODULE.open_and_lock(directory)


if __name__ == "__main__":
    unittest.main()
