import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "export-release.sh"


class ReleaseExportTests(unittest.TestCase):
    def test_build_exports_preserve_existing_copies(self):
        with tempfile.TemporaryDirectory() as root:
            root = Path(root)
            executable = root / "MacFloppy.app" / "Contents" / "MacOS" / "MacFloppyApp"
            executable.parent.mkdir(parents=True)
            executable.write_bytes(b"first build")
            subprocess.run(["bash", SCRIPT, "build", "MacFloppy.app"], cwd=root, check=True)
            executable.write_bytes(b"second build")
            subprocess.run(["bash", SCRIPT, "build", "MacFloppy.app"], cwd=root, check=True)
            copies = list((root / "release").glob("MacFloppy-build.*/MacFloppy.app/Contents/MacOS/MacFloppyApp"))
            self.assertEqual(len(copies), 2)
            self.assertEqual({copy.read_bytes() for copy in copies}, {b"first build", b"second build"})

    def test_notarized_export_copies_zip_directly_and_refuses_overwrite(self):
        with tempfile.TemporaryDirectory() as root:
            root = Path(root)
            (root / "MacFloppy-1.zip").write_bytes(b"zip")
            subprocess.run(
                ["bash", SCRIPT, "notarized", "MacFloppy-1.zip"],
                cwd=root, check=True,
            )
            destination = root / "release" / "MacFloppy-1.zip"
            self.assertEqual(destination.read_bytes(), b"zip")
            (root / "MacFloppy-1.zip").write_bytes(b"replacement")
            result = subprocess.run(
                ["bash", SCRIPT, "notarized", "MacFloppy-1.zip"], cwd=root, capture_output=True
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(destination.read_bytes(), b"zip")
            self.assertEqual(list((root / "release").iterdir()), [destination])

    def test_missing_artifact_fails_before_creating_export(self):
        with tempfile.TemporaryDirectory() as root:
            result = subprocess.run(
                ["bash", SCRIPT, "build", "missing.app"], cwd=root, capture_output=True
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((Path(root) / "release").exists())


if __name__ == "__main__":
    unittest.main()
