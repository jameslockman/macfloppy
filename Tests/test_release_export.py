import os
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "export-release.sh"
RELEASE_SCRIPT = SCRIPT.with_name("release-app.sh")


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


class ReleaseBuildTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        scripts = self.root / "scripts"
        scripts.mkdir()
        shutil.copy(RELEASE_SCRIPT, scripts / RELEASE_SCRIPT.name)
        shutil.copy(SCRIPT, scripts / SCRIPT.name)
        (scripts / "sign-app.py").write_text("pass\n")
        (scripts / "build-app.sh").write_text("#!/bin/bash\nexit 0\n")
        app = self.root / ".build/release/MacFloppy.app/Contents"
        app.mkdir(parents=True)
        (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleShortVersionString": "1.0"}))
        self.zip = self.root / ".build/release/MacFloppy-1.0.zip"
        self.zip.write_bytes(b"old build")
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.command("xcrun", 'if [[ "$1" == notarytool ]]; then echo \'{"status":"Accepted"}\'; fi\n')
        self.command("spctl", "exit 0\n")
        self.command("ditto", """\
if [[ "$1" == "-c" ]]; then
    for destination; do :; done
    if [[ "$destination" == */.MacFloppy-final.* && "${FAIL_FINAL_ZIP:-}" == 1 ]]; then
        printf 'incomplete' > "$destination"
        echo 'simulated archive failure' >&2
        exit 1
    fi
    printf 'new archive' > "$destination"
else
    cp "$1" "$2"
fi
""")

    def command(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\nset -e\n" + body)
        path.chmod(0o755)

    def run_release(self, **environment):
        env = os.environ.copy()
        env["PATH"] = str(self.bin) + os.pathsep + env["PATH"]
        env.update(environment)
        return subprocess.run(["bash", "scripts/release-app.sh"], cwd=self.root, env=env, capture_output=True)

    def test_build_zip_is_replaced_but_distribution_is_preserved(self):
        result = self.run_release()
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        self.assertEqual(self.zip.read_bytes(), b"new archive")
        distribution = self.root / "release/MacFloppy-1.0.zip"
        self.assertEqual(distribution.read_bytes(), b"new archive")
        self.zip.write_bytes(b"another build")
        result = self.run_release()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.zip.read_bytes(), b"another build")
        self.assertEqual(distribution.read_bytes(), b"new archive")

    def test_failed_zip_creation_preserves_existing_build_zip(self):
        result = self.run_release(FAIL_FINAL_ZIP="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"simulated archive failure", result.stderr)
        self.assertEqual(self.zip.read_bytes(), b"old build")
        self.assertFalse(list(self.zip.parent.glob(".MacFloppy-final.*")))
        self.assertFalse((self.root / "release/MacFloppy-1.0.zip").exists())

    def test_build_zip_symlink_is_not_followed(self):
        self.zip.unlink()
        target = self.root / "external.zip"
        target.write_bytes(b"unchanged")
        self.zip.symlink_to(target)
        result = self.run_release()
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.zip.is_symlink())
        self.assertEqual(target.read_bytes(), b"unchanged")


if __name__ == "__main__":
    unittest.main()
