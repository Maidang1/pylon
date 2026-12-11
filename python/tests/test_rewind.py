import hashlib
import os
import sys
import tempfile
import unittest
import warnings
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from ptc_worker.rewind import observe_writes


def blob(data):
    return hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()


class TestObservedWrites(unittest.TestCase):
    def test_python_file_forms_record_the_bytes_at_close(self):
        with tempfile.TemporaryDirectory() as workspace:
            path = Path(workspace, "notes")
            reports = []
            with observe_writes(workspace, reports.append):
                # Exercise CPython's implicit close for the immediate-write idiom.
                with warnings.catch_warnings():
                    warnings.simplefilter("ignore", ResourceWarning)
                    open(path, "w").write("first")
                with open(path, "a") as handle:
                    handle.write(" line")
                path.write_text("second")
                handle = open(path, "wb")
                handle.write(b"third")
                handle.close()
                # An independent writer can save the same path later in this cell.
                fd = os.open(path, os.O_WRONLY | os.O_TRUNC)
                try:
                    os.write(fd, b"editor")
                finally:
                    os.close(fd)
            self.assertEqual([r["path"] for r in reports], ["notes"] * 4)
            versions = [b"first", b"first line", b"second", b"third"]
            self.assertEqual([r["after"] for r in reports], list(map(blob, versions)))
            self.assertEqual([r["before"] for r in reports], ["0" * 40] + list(map(blob, versions[:-1])))

    def test_reading_an_update_handle_and_replaced_inodes_are_unattributed(self):
        with tempfile.TemporaryDirectory() as workspace:
            path = Path(workspace, "read")
            path.write_text("before")
            replacement = Path(workspace, "replacement")
            replacement.write_text("editor")
            reports = []
            with observe_writes(workspace, reports.append):
                with path.open("r+") as handle:
                    self.assertEqual(handle.read(), "before")
                with path.open("w") as handle:
                    handle.write("native")
                    os.replace(replacement, path)
            self.assertEqual(reports, [])
            self.assertEqual(path.read_text(), "editor")
