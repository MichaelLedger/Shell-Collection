"""Exercise the Jenkins shell's embedded Python with fake Git, Xcode and SMB."""
import contextlib
import errno
import io
import json
import os
import platform
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET
import zipfile

import build_simulator as helper
import publish_bundle as bundles


class PublishingTest(unittest.TestCase):
    def setUp(self):
        job = ET.parse(Path(__file__).with_name("config.xml"))
        self.assertEqual(job.findtext(".//allowEmptyArchive"), "true")
        shell = job.findtext(".//command")
        code = shell.split("fflush()}'\n", 1)[1].rsplit("\nPY", 1)[0]
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        (self.root / "FP/.git").mkdir(parents=True)
        self.share = self.root / "share"
        self.share.mkdir()
        self.index = self.share / "versions.json"
        self.index.write_text('{"other": {"build": "99"}}')
        self.assertIn('share = Path("/Volumes/AIShareDataPub/SimulatorBuilds")', code)
        self.code = code.replace('Path("/Volumes/AIShareDataPub/SimulatorBuilds")', 'workspace_share')
        self.commit = "a" * 40
        self.xcode = "Xcode A"
        self.blocked = set()
        self.lock_index = 0
        self.writes = []
        self.built = []

    def target(self, scheme):
        return self.share / f"{scheme.upper()}-Simulator-{platform.machine()}.app"

    def build(self, project, scheme, output, archive, number):
        self.built.append(scheme)
        info = dict(DTPlatformName="iphonesimulator", CFBundleIdentifier=scheme,
                    CFBundleShortVersionString="1.0", CFBundleVersion=number, CFBundleExecutable="Test")
        with zipfile.ZipFile(archive, "w") as z:
            z.writestr("Test.app/Info.plist", plistlib.dumps(info))
            exe = zipfile.ZipInfo("Test.app/Test")
            exe.external_attr = 0o100755 << 16
            z.writestr(exe, self.commit + self.xcode)

    def run_plan(self, schemes="fpus,fpuk", failure=False):
        real_replace = Path.replace
        real_rename = Path.rename
        self.built.clear()
        self.writes.clear()
        self.sleeps = []

        def replace(src, dst):
            if dst == self.index and self.lock_index:
                self.lock_index -= 1
                raise OSError(errno.EBUSY, "index busy")
            if dst.parent == self.share:
                self.writes.append(dst)
            return real_replace(src, dst)

        def rename(src, dst):
            if dst in self.blocked and src.parent.name.startswith(".upload-"):
                raise OSError(errno.EBUSY, "app busy")
            if dst.suffix == ".app" and src.parent.name.startswith(".upload-"):
                self.writes.append(dst)
            return real_rename(src, dst)

        def output(cmd, **kwargs):
            if cmd == ["xcodebuild", "-version"]:
                return self.xcode
            self.assertEqual(cmd, ["/sbin/mount"])
            return "//test@10.4.0.16/AIShareDataPub on /Volumes/AIShareDataPub (smbfs, test)"

        def git(root, action, *args):
            return self.commit if action == "rev-parse" else ""

        with contextlib.ExitStack() as stack:
            for mock in [patch.object(Path, "cwd", return_value=self.root),
                         patch.object(Path, "replace", replace),
                         patch.object(Path, "rename", rename),
                         patch.object(bundles, "verify_signature"),
                         patch.dict(os.environ, BUILD_PLAN="FP=" + schemes),
                         patch.object(helper, "git", git), patch.object(helper, "build", self.build),
                         patch.object(helper, "prepare", return_value=self.root / "FP"),
                         patch.object(helper, "release_build_number", return_value="123"),
                         patch("subprocess.check_output", output), patch("time.sleep", side_effect=self.sleeps.append),
                         patch("time.monotonic", side_effect=lambda: sum(self.sleeps)),
                         contextlib.redirect_stdout(io.StringIO())]:
                stack.enter_context(mock)
            with self.assertRaises(SystemExit) as result:
                exec(self.code, {"workspace_share": self.share})
            self.assertEqual(result.exception.code, failure)
        self.assertEqual(json.loads(self.index.read_text())["other"], {"build": "99"})

    def test_skip_without_reading_app_and_rebuild_missing_directory(self):
        self.run_plan()
        us, uk = self.target("fpus"), self.target("fpuk")
        self.assertEqual(self.writes, [us, uk, self.index])
        data = json.loads(self.index.read_text())
        self.assertEqual(data[us.name]["app"], "Test.app")
        self.assertEqual(data[uk.name]["app"], "Test.app")
        self.assertEqual(data[us.name]["checkout"], "FP")
        with patch.object(bundles, "bundle_digest") as digest:
            self.run_plan()
            digest.assert_not_called()
        self.assertEqual((self.built, self.writes), ([], []))
        us.rename(self.root / "removed.app")
        self.run_plan()
        self.assertEqual(self.writes, [us])  # The restored app has identical metadata.
        self.assertEqual(json.loads(self.index.read_text()), data)

    def test_version_or_build_change_invalidates_skip(self):
        self.run_plan("fpus")
        target = self.target("fpus")
        for key in ("version", "build"):
            data = json.loads(self.index.read_text())
            data[target.name][key] = "999"
            self.index.write_text(json.dumps(data))
            self.run_plan("fpus")
            self.assertEqual(self.writes, [target, self.index])

    def test_symlink_is_not_an_app_directory(self):
        self.run_plan("fpus")
        target = self.target("fpus")
        original = target.rename(self.root / "original.app")
        target.symlink_to(original, target_is_directory=True)
        self.run_plan("fpus", failure=True)
        self.assertEqual(self.built, ["fpus"])
        self.assertEqual(self.writes, [])
        self.assertTrue(target.is_symlink())

    def test_partial_success_and_retry(self):
        self.run_plan()
        self.assertEqual(self.sleeps, [])
        before = json.loads(self.index.read_text())
        self.commit = "b" * 40
        us, uk = self.target("fpus"), self.target("fpuk")
        self.blocked.add(us)
        self.lock_index = 2
        self.run_plan(failure=True)
        self.assertEqual(self.sleeps, [10] * 8)  # 60s for the app, then 20s for the index.
        self.assertEqual(self.writes, [uk, self.index])
        after = json.loads(self.index.read_text())
        self.assertEqual(after[us.name], before[us.name])
        self.assertEqual(bundles.bundle_digest(us), before[us.name]["sha256"])
        self.assertFalse(list(self.share.glob("*.zip")))
        self.assertEqual(after[uk.name]["commit"], self.commit)
        self.run_plan("fpus", failure=True)
        self.assertEqual(self.sleeps, [10] * 6)
        self.assertEqual(self.writes, [])
        self.blocked.clear()
        self.run_plan()
        self.assertEqual(self.built, ["fpus"])
        self.assertEqual(self.writes, [us, self.index])

    def test_toolchain_change_and_failed_index(self):
        self.run_plan()
        before = self.index.read_bytes()
        backup = self.share / ("." + self.target("fpuk").name + ".previous")
        self.xcode = "Xcode B"
        self.lock_index = 100
        self.run_plan("fpuk", failure=True)
        self.assertEqual(self.sleeps, [10] * 2)
        self.assertEqual(self.built, ["fpuk"])
        self.assertEqual(self.index.read_bytes(), before)
        self.assertTrue((backup / "Info.plist").is_file())
        journal = self.root / "build/simulator-index-pending.json"
        self.assertTrue(journal.is_file())
        self.lock_index = 0
        self.run_plan("fpuk")
        self.assertEqual(self.writes, [self.index])
        self.assertEqual(self.built, [])
        self.assertFalse(journal.exists())
        self.assertFalse(backup.exists())

    def test_cleanup_waits_for_index_and_cache_and_retries_busy_backup(self):
        self.run_plan("fpus")
        self.commit = "b" * 40
        live = self.target("fpus")
        backup = self.share / ("." + live.name + ".previous")
        delete = bundles.shutil.rmtree
        attempts = []

        def busy_once(path, *args, **kwargs):
            if path == backup:
                attempts.append(path)
                self.assertEqual(json.loads(self.index.read_text())[live.name]["commit"], self.commit)
                self.assertTrue((self.root / "build/simulator-inputs.json").is_file())
                self.assertFalse((self.root / "build/simulator-index-pending.json").exists())
                if len(attempts) == 1:
                    raise OSError(errno.EBUSY, "busy backup")
            return delete(path, *args, **kwargs)

        with patch.object(bundles.shutil, "rmtree", busy_once):
            self.run_plan("fpus")
        self.assertEqual(attempts, [backup, backup])
        self.assertEqual(self.sleeps, [2])
        self.assertTrue(live.is_dir())
        self.assertFalse(backup.exists())

    def test_idle_cleanup_only_removes_known_verified_backups(self):
        self.run_plan()
        us, uk = self.target("fpus"), self.target("fpuk")
        backup = self.share / ("." + us.name + ".previous")
        unrelated = self.share / ".other.app.previous"
        link = self.share / ("." + uk.name + ".previous")
        backup.mkdir()
        unrelated.mkdir()
        link.symlink_to(unrelated, target_is_directory=True)
        original = (us / "Test").read_bytes()
        (us / "Test").write_bytes(b"changed")
        self.run_plan()
        self.assertTrue(backup.exists())
        (us / "Test").write_bytes(original)
        self.run_plan()
        self.assertFalse(backup.exists())
        self.assertTrue(unrelated.is_dir())
        self.assertTrue(link.is_symlink())
        self.assertEqual((self.built, self.writes), ([], []))

    def test_locked_backup_is_retried_on_unchanged_run(self):
        self.run_plan("fpus")
        self.commit = "b" * 40
        backup = self.share / ("." + self.target("fpus").name + ".previous")
        with patch.object(bundles.shutil, "rmtree", side_effect=OSError(errno.EBUSY, "busy")):
            self.run_plan("fpus")
        self.assertEqual(self.sleeps, [2, 5])
        self.assertTrue(backup.exists())
        self.run_plan("fpus")
        self.assertFalse(backup.exists())
        self.assertEqual((self.built, self.writes), ([], []))

    def test_cache_failure_recovers_without_second_index_write(self):
        cache = self.root / "build/simulator-inputs.json"
        cache.parent.mkdir()
        cache.mkdir()
        self.run_plan("fpus", failure=True)
        self.assertEqual(self.writes, [self.target("fpus"), self.index])
        cache.rmdir()
        self.run_plan("fpus")
        self.assertTrue(cache.is_file())
        self.assertEqual((self.built, self.writes), ([], []))

    def test_recovery_preserves_newer_index_and_archives(self):
        self.lock_index = 100
        self.run_plan("fpus", failure=True)
        self.lock_index = 0
        data = json.loads(self.index.read_text())
        data[self.target("fpus").name] = {"build": "newer"}
        self.index.write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError, "Conflicting SMB"):
            self.run_plan("fpus")
        self.assertEqual(json.loads(self.index.read_text()), data)
        self.assertTrue(list((self.root / "build/simulator").glob("*.app.zip")))

    def test_recovery_rejects_damaged_app(self):
        self.lock_index = 100
        before = self.index.read_bytes()
        self.run_plan("fpus", failure=True)
        self.lock_index = 0
        (self.target("fpus") / "Test").write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "Pending app changed"):
            self.run_plan("fpus")
        self.assertEqual(self.index.read_bytes(), before)

    def test_recovery_merges_unrelated_changes_before_a_different_plan(self):
        self.lock_index = 100
        self.run_plan("fpus", failure=True)
        self.index.write_text(json.dumps({"other": {"build": "99"}, "extra": {"build": "7"}}))
        self.lock_index = 0
        self.commit = "b" * 40
        self.run_plan("fpuk")
        data = json.loads(self.index.read_text())
        self.assertEqual(self.built, ["fpuk"])
        self.assertEqual(data["extra"], {"build": "7"})
        self.assertEqual(data[self.target("fpus").name]["commit"], "a" * 40)
        self.assertEqual(data[self.target("fpuk").name]["commit"], "b" * 40)

    def test_recovery_stops_if_index_disappears(self):
        self.lock_index = 100
        self.run_plan("fpus", failure=True)
        self.index.unlink()
        self.lock_index = 0
        with self.assertRaisesRegex(ValueError, "Missing SMB index records"):
            self.run_plan("fpus")
        self.assertFalse(self.index.exists())
        self.assertTrue((self.root / "build/simulator-index-pending.json").is_file())

    def test_smb_zip_survives_busy_rename_until_published(self):
        archive = self.root / "candidate.zip"
        self.build(None, "fpus", None, archive, "123")
        target = self.target("fpus")
        with patch.object(bundles, "verify_signature"):
            staged, expected = bundles.stage_bundle(archive, target)
        uploaded = staged.parent / "package.zip"
        self.assertEqual(uploaded.read_bytes(), archive.read_bytes())
        with patch.object(Path, "rename", side_effect=OSError(errno.EBUSY, "busy")):
            with self.assertRaises(OSError):
                bundles.install_bundle(staged, target)
        self.assertTrue(uploaded.is_file())
        bundles.install_bundle(staged, target)
        self.assertFalse(staged.parent.exists())
        self.assertTrue(archive.is_file())
        self.assertEqual(bundles.bundle_digest(target), expected)

    def test_corrupt_smb_zip_never_extracted(self):
        self.run_plan("fpus")
        before = self.index.read_bytes()
        digest = bundles.bundle_digest(self.target("fpus"))
        upload = bundles.upload_zip

        def corrupt(archive, uploaded):
            checksum = upload(archive, uploaded)
            uploaded.write_bytes(b"truncated")
            return checksum

        self.commit = "b" * 40
        with patch.object(bundles, "upload_zip", corrupt), patch.object(bundles, "unpack") as unpack:
            self.run_plan("fpus", failure=True)
            unpack.assert_not_called()
        self.assertEqual(self.index.read_bytes(), before)
        self.assertEqual(bundles.bundle_digest(self.target("fpus")), digest)
        self.assertFalse(list(self.share.glob(".upload-*")))

    def test_rejected_signature_does_not_replace_app(self):
        self.run_plan("fpus")
        target = self.target("fpus")
        before = bundles.bundle_digest(target)
        archive = self.root / "candidate.zip"
        self.commit = "b" * 40
        self.build(None, "fpus", None, archive, "124")
        with patch.object(bundles, "verify_signature", side_effect=ValueError("bad signature")):
            with self.assertRaisesRegex(ValueError, "bad signature"):
                bundles.stage_bundle(archive, target)
        self.assertEqual(bundles.bundle_digest(target), before)
        self.assertFalse(list(self.share.rglob(".upload-*")))

    def test_unsafe_archive_is_rejected(self):
        archive = self.root / "unsafe.zip"
        with zipfile.ZipFile(archive, "w") as z:
            z.writestr("Test.app/../../outside", b"unexpected")
        with self.assertRaisesRegex(ValueError, "Unsafe ZIP"):
            bundles.stage_bundle(archive, self.target("fpus"))
        self.assertFalse(list(self.share.rglob(".upload-*")))

    def test_skip_ignores_changes_inside_existing_directory(self):
        self.run_plan("fpus")
        target = self.target("fpus")
        (target / "Test").unlink()
        (target / "extra-resource").write_bytes(b"changed")
        self.run_plan("fpus")
        self.assertEqual((self.built, self.writes), ([], []))
