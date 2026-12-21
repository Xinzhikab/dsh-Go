"""Personal full-APK packaging contracts; no network, Flutter, keys or device needed."""

import base64
import hashlib
import importlib.util
import json
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import zipfile


ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("t3_personal", ROOT / "tooling/build-t3-personal.py")
personal = importlib.util.module_from_spec(spec)
spec.loader.exec_module(personal)


def digest(data):
    return hashlib.sha256(data).hexdigest()


class PersonalBuildTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="personal-contract-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def source(self):
        source = self.root / "source"
        files = {
            "app/pubspec.yaml": "version: 2.2.0+1\n",
            "runtime/build-runtime.sh": (ROOT / "runtime/build-runtime.sh").read_text(),
            "app/android/app/build.gradle.kts": (
                'namespace = "io.github.ccch1mneyyy.dsh_app"\n'
                'applicationId = "io.github.ccch1mneyyy.dsh_app"\n'
                'else -> "DSH Go"\n'),
            "app/android/app/src/main/res/xml/shortcuts.xml":
                '<intent android:targetPackage="io.github.ccch1mneyyy.dsh_app" />',
            "app/assets/brand/glyph-light.svg": "original branding",
            "app/lib/main.dart": "original UI",
            "packages/t3_client/lib/client.dart": "T3 client",
            "runtime/agent-host/lib/server.js": "agent host",
        }
        for name, content in files.items():
            path = source / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content)
        return source, files

    def apk(self, layered=False, extra=None, corrupt=False):
        native = b"native fixture"
        manifest = {
            "schema": 2 if layered else 1, "abi": personal.ABI,
            "runtimeVersion": personal.RUNTIME_VERSION,
            "dshVersion": "0.3.0-rc.2", "nodeVersion": "24.22.3",
            "pnpmVersion": "11.28.5", "ubuntuVersion": "24.04.5",
            "prootVersion": "5.1.107.105",
            "jniLibs": {name: {"bytes": len(native), "sha256": digest(native)}
                        for name in personal.CORE_JNI},
        }
        contents = {f"lib/{personal.ABI}/{name}": native
                    for name in personal.CORE_JNI | personal.EXTRA_JNI}
        contents[personal.PACK] = b"public companion fixture"
        contents["assets/runtime/licenses/proot-COPYING.txt"] = b"upstream license"
        contents["assets/flutter_assets/assets/private/not-selected.txt"] = b"not imported"
        records = {}
        for kind in (("base", "engine") if layered else ("rootfs",)):
            data = kind.encode()
            name = f"{kind}-{personal.ABI}.tar.xz"
            contents["assets/runtime/" + name] = data
            records[kind] = {"asset": name, "bytes": len(data), "sha256": digest(data)}
        if layered:
            manifest["layers"] = records
        else:
            record = records["rootfs"]
            manifest.update(rootfs=record["asset"], rootfsBytes=record["bytes"],
                            rootfsSha256="0" * 64 if corrupt else record["sha256"])
        contents["assets/runtime/manifest.json"] = json.dumps(manifest).encode()
        contents.update(extra or {})
        apk = self.root / "upstream.apk"
        with zipfile.ZipFile(apk, "w") as archive:
            for name, data in contents.items():
                archive.writestr(name, data)
        return apk, manifest, contents

    def test_sources_are_tracked_only_and_exclude_secrets_caches(self):
        source, files = self.source()
        excluded = ("app/android/key.properties", "app/android/private.jks",
                    "app/android/private.p12", "app/.env", "app/.env.production",
                    "app/keys/token", "app/build/old.apk", "app/.dart_tool/package_config.json")
        for name in excluded + ("app/untracked-token.txt",):
            path = source / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("private fixture")
        tracked = "\0".join([*files, *excluded]).encode() + b"\0"
        stage = self.root / "stage"
        with patch.object(personal.subprocess, "check_output", return_value=tracked):
            personal.copy_sources(source, stage)
        self.assertFalse((stage / "app/untracked-token.txt").exists())
        for name in excluded:
            self.assertFalse((stage / name).exists(), name)
        self.assertEqual((stage / "app/assets/brand/glyph-light.svg").read_text(), "original branding")

    def test_source_symlink_does_not_copy_external_file(self):
        source, _ = self.source()
        (source / "app/link.txt").symlink_to(source / "app/lib/main.dart")
        with patch.object(personal.subprocess, "check_output", return_value=b"app/link.txt\0"):
            with self.assertRaisesRegex(ValueError, "symlink"):
                personal.copy_sources(source, self.root / "stage")

    def test_only_application_identity_and_shortcut_change(self):
        source, files = self.source()
        personal.prepare_personal(source)
        changed = {name for name, content in files.items() if (source / name).read_text() != content}
        self.assertEqual(changed, {"app/android/app/build.gradle.kts",
                                  "app/android/app/src/main/res/xml/shortcuts.xml"})
        gradle = (source / "app/android/app/build.gradle.kts").read_text()
        self.assertIn('namespace = "io.github.ccch1mneyyy.dsh_app"', gradle)
        self.assertIn(f'applicationId = "{personal.PACKAGE}"', gradle)
        self.assertIn(personal.NAME, gradle)

    def test_public_checksum_and_pin_must_both_match(self):
        apk = self.root / "upstream.apk"
        apk.write_bytes(b"release fixture")
        sums = self.root / "SHA256SUMS"
        sums.write_text(f"{digest(apk.read_bytes())}  {personal.ASSET}\n")
        with self.assertRaisesRegex(ValueError, "SHA-256"):
            personal.check_upstream(apk, sums)
        with patch.object(personal, "UPSTREAM_SHA256", digest(apk.read_bytes())):
            personal.check_upstream(apk, sums)
            sums.write_text(f"{'0' * 64}  {personal.ASSET}\n")
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                personal.check_upstream(apk, sums)

    def test_rootfs_and_layered_runtime_are_extracted_with_only_allowed_assets(self):
        source, _ = self.source()
        for layered in (False, True):
            with self.subTest(layered=layered):
                apk, manifest, contents = self.apk(layered=layered)
                stage = self.root / str(layered)
                expected, actual = personal.extract_runtime(apk, stage, source)
                self.assertEqual(actual, manifest)
                self.assertNotIn("assets/flutter_assets/assets/private/not-selected.txt", expected)
                for name, value in expected.items():
                    self.assertEqual(value, digest(contents[name]))
                self.assertTrue((stage / "runtime/out-tawcroot/jniLibs/arm64-v8a/libtawcroot.so").is_file())
                self.assertTrue((stage / "runtime/out-root-pty/jniLibs/arm64-v8a/libdsh-pty.so").is_file())
                self.assertEqual((stage / "app/assets/companion/whale-girl.zip").read_bytes(),
                                 contents[personal.PACK])

    def test_runtime_corruption_or_unrecognized_runtime_asset_fails(self):
        source, _ = self.source()
        for kwargs in ({"corrupt": True}, {"extra": {"assets/runtime/token.txt": b"unexpected"}}):
            apk, _, _ = self.apk(**kwargs)
            with self.assertRaises(ValueError):
                personal.extract_runtime(apk, self.root / "stage", source)

    def test_runtime_manifest_versions_and_abi_are_checked_against_source(self):
        source, _ = self.source()
        _, manifest, _ = self.apk()
        for field in ("runtimeVersion", "abi", "dshVersion", "nodeVersion", "pnpmVersion",
                      "ubuntuVersion", "prootVersion"):
            with self.subTest(field=field):
                with self.assertRaises(ValueError):
                    personal.check_manifest(dict(manifest, **{field: "mismatch"}), source)
        (source / "app/pubspec.yaml").write_text("version: 2.3.0+1\n")
        with self.assertRaisesRegex(ValueError, "App version"):
            personal.check_manifest(manifest, source)

    def test_zip_paths_duplicates_and_symlinks_are_rejected(self):
        for name in ("../outside", "assets/runtime/../../outside", "/absolute", "assets\\runtime\\x"):
            with self.subTest(name=name), self.assertRaises(ValueError):
                personal.safe_name(name)
        apk, _, _ = self.apk()
        with zipfile.ZipFile(apk, "a") as archive:
            info = zipfile.ZipInfo("assets/runtime/link")
            info.external_attr = (stat.S_IFLNK | 0o777) << 16
            archive.writestr(info, "../../outside")
        with zipfile.ZipFile(apk) as archive, self.assertRaisesRegex(ValueError, "symlink"):
            personal.zip_entries(archive)

    def test_declared_source_assets_are_hash_checked_without_changing_brand(self):
        source, _ = self.source()
        (source / "app/pubspec.yaml").write_text(
            "flutter:\n  assets:\n    - assets/brand/\n    - assets/brand/glyph-light.svg\n")
        self.assertEqual(personal.declared_assets(source), {
            "assets/flutter_assets/assets/brand/glyph-light.svg": digest(b"original branding")})

    def test_signing_is_injected_and_passwords_are_not_command_arguments(self):
        stage = self.root / "stage"
        (stage / "app/android").mkdir(parents=True)
        secrets = dict(zip(personal.SECRET_NAMES,
                           (base64.b64encode(b"fixture only").decode(), "secret :value", "alias", "key-pass")))
        result = subprocess.CompletedProcess([], 0, stdout=b"public certificate", stderr=b"")
        with patch.object(personal.subprocess, "run", return_value=result) as command:
            self.assertEqual(personal.materialize_signing(stage, secrets, {}), digest(b"public certificate"))
        argv = command.call_args.args[0]
        self.assertNotIn("secret :value", argv)
        self.assertNotIn("key-pass", argv)
        self.assertEqual((stage / "personal-signing.jks").stat().st_mode & 0o777, 0o600)
        self.assertEqual((stage / "app/android/key.properties").stat().st_mode & 0o777, 0o600)

    def test_apk_gate_checks_identity_certificate_runtime_and_no_keys(self):
        apk = self.root / "built.apk"
        name, data = "assets/runtime/manifest.json", b"runtime fixture"
        with zipfile.ZipFile(apk, "w") as archive:
            archive.writestr(name, data)
        badge = f"package: name='{personal.PACKAGE}'\napplication-label:'{personal.NAME}'\n"
        signed = "Signer #1 certificate SHA-256 digest: " + "a" * 64
        with patch.object(personal.subprocess, "check_output", side_effect=[badge, signed]):
            personal.verify_apk(apk, "aapt2", "apksigner", {name: digest(data)}, "a" * 64)
        with patch.object(personal.subprocess, "check_output", side_effect=[badge, signed]):
            with self.assertRaisesRegex(ValueError, "certificate"):
                personal.verify_apk(apk, "aapt2", "apksigner", {}, "b" * 64)
        with patch.object(personal.subprocess, "check_output", return_value="upstream package"):
            with self.assertRaisesRegex(ValueError, "identity"):
                personal.verify_apk(apk, "aapt2", "apksigner", {}, "a" * 64)
        with patch.object(personal.subprocess, "check_output", side_effect=[badge, signed]):
            with self.assertRaisesRegex(ValueError, "asset changed"):
                personal.verify_apk(apk, "aapt2", "apksigner", {name: "0" * 64}, "a" * 64)
        with zipfile.ZipFile(apk, "a") as archive:
            archive.writestr("assets/private.jks", b"must not ship")
        with patch.object(personal.subprocess, "check_output", side_effect=[badge, signed]):
            with self.assertRaisesRegex(ValueError, "signing material"):
                personal.verify_apk(apk, "aapt2", "apksigner", {}, "a" * 64)

    def test_workflow_has_read_permissions_feature_branch_trigger_and_scoped_artifacts(self):
        workflow = (ROOT / ".github/workflows/t3-personal.yml").read_text()
        self.assertIn("workflow_dispatch:", workflow)
        self.assertIn("branches: [feat/t3-native-host]", workflow)
        self.assertNotIn("pull_request_target:", workflow)
        self.assertIn("contents: read", workflow)
        self.assertNotIn("contents: write", workflow)
        self.assertIn("GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}", workflow)
        self.assertNotIn("continue-on-error", workflow)
        self.assertNotIn("keytool -gen", workflow)
        for name in personal.SECRET_NAMES:
            self.assertIn("secrets." + name, workflow)
        self.assertIn("dist/t3-personal/*.apk", workflow)
        self.assertNotIn("path: dist/", workflow)

    def test_apksigner_v3_report_keeps_exact_certificate_check(self):
        apk = self.root / "v3.apk"
        with zipfile.ZipFile(apk, "w") as archive:
            archive.writestr("classes.dex", b"fixture")
        badge = f"package: name='{personal.PACKAGE}'\napplication-label:'{personal.NAME}'\n"
        signed = "V3.0 Signer: certificate SHA-256 digest: " + "a" * 64 + "\n"
        with patch.object(personal.subprocess, "check_output", side_effect=[badge, signed]):
            personal.verify_apk(apk, "aapt2", "apksigner", {}, "a" * 64)
        for report in (signed, signed + "V3.0 Signer: certificate SHA-256 digest: " + "b" * 64 + "\n", ""):
            with self.subTest(report=report), patch.object(personal.subprocess, "check_output", side_effect=[badge, report]):
                with self.assertRaisesRegex(ValueError, "certificate"):
                    personal.verify_apk(apk, "aapt2", "apksigner", {}, "b" * 64)


if __name__ == "__main__":
    unittest.main()
