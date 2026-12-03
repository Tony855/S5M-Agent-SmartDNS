import json
import tempfile
import threading
import unittest
from pathlib import Path

import generation


class GenerationStateTests(unittest.TestCase):
    def test_accepts_strictly_increasing_generation(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory) / "generation.json"
            self.assertEqual(generation.advance_generation(state, 1, require_root=False), 1)
            self.assertEqual(generation.advance_generation(state, 2, require_root=False), 2)
            self.assertEqual(json.loads(state.read_text())["generation"], 2)

    def test_rejects_replay_and_rollback(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory) / "generation.json"
            generation.advance_generation(state, 7, require_root=False)
            for requested in (7, 6, 1):
                with self.subTest(requested=requested), self.assertRaises(generation.GenerationError):
                    generation.advance_generation(state, requested, require_root=False)

    def test_transaction_holds_lock_until_plan_commit_finishes(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory) / "generation.json"
            finished = threading.Event()
            errors = []

            def advance():
                try:
                    generation.advance_generation(state, 2, require_root=False)
                except Exception as exc:
                    errors.append(exc)
                finally:
                    finished.set()

            with generation.generation_transaction(state, 1, require_root=False):
                worker = threading.Thread(target=advance)
                worker.start()
                self.assertFalse(finished.wait(0.05), "second generation must wait for first plan transaction")
                self.assertEqual(json.loads(state.read_text())["generation"], 1)
            worker.join(timeout=2)
            self.assertTrue(finished.is_set())
            self.assertEqual(errors, [])
            self.assertEqual(json.loads(state.read_text())["generation"], 2)

    def test_rejects_corrupt_state_and_symlink(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            state = root / "generation.json"
            state.write_text('{"schema_version":1,"generation":0,"generation":1}')
            with self.assertRaises(generation.GenerationError):
                generation.advance_generation(state, 2, require_root=False)
            state.unlink()
            target = root / "target"
            target.write_text('{"schema_version":1,"generation":1}')
            state.symlink_to(target)
            with self.assertRaises(OSError):
                generation.advance_generation(state, 2, require_root=False)


if __name__ == "__main__":
    unittest.main()
