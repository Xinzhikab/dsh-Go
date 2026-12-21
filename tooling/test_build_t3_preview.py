"""Preview packaging contracts; no Flutter/Gradle/network/device is exercised."""

import importlib.util
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile


ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("t3_preview", ROOT / "tooling/build-t3-preview.py")
preview = importlib.util.module_from_spec(spec)
spec.loader.exec_module(preview)


class PreviewBuildTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="preview-contract-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def test_copy_excludes_keys_caches_and_runtime(self):
        source, stage = self.root / "source", self.root / "stage"
        for path in ("app/android/key.properties", "app/android/private.jks",
                     "app/build/old.apk", "app/assets/companion/whale-girl.zip",
                     "app/lib/main.dart", "packages/client/lib/api.dart",
                     "runtime/agent-host/lib/server.js", "runtime/out/rootfs.tar.xz"):
            file = source / path
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text("fixture")
        preview.copy_sources(source, stage)
        copied = sorted(str(path.relative_to(stage)) for path in stage.rglob("*") if path.is_file())
        self.assertEqual(copied, ["app/lib/main.dart", "packages/client/lib/api.dart",
                                  "runtime/agent-host/lib/server.js"])

    def test_stage_has_distinct_identity_and_generated_neutral_brand(self):
        preview.copy_sources(ROOT, self.root)
        original = (ROOT / "app/android/app/build.gradle.kts").read_text()
        # Image rewriting is checked separately and remains optional for test hosts
        # without Pillow, like other repository tooling image tests.
        with patch.object(preview, "neutral_image") as images:
            preview.prepare_preview(self.root)
        gradle = (self.root / "app/android/app/build.gradle.kts").read_text()
        self.assertIn(f'applicationId = "{preview.PACKAGE}"', gradle)
        self.assertIn('namespace = "io.github.ccch1mneyyy.dsh_app"', gradle)
        self.assertIn(preview.NAME, gradle)
        self.assertEqual((ROOT / "app/android/app/build.gradle.kts").read_text(), original)
        self.assertGreater(images.call_count, 0)
        pack = json.loads((self.root / "app/assets/pets/deepy-whale/pack.json").read_text())
        self.assertEqual(pack["name"], "Host Lab Geometry")
        glyph = (self.root / "app/assets/brand/glyph-light.svg").read_text()
        self.assertEqual(glyph, preview.neutral_svg())
        self.assertNotIn("DSH Go", (self.root / "app/lib/state/app_info.dart").read_text().split("static const name =")[1].split(";")[0])
        result = subprocess.run([sys.executable, "tool/make_brand_mark.py"],
                                cwd=self.root / "app", text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        generated = (self.root / "app/lib/ui/shell/brand_glyph.g.dart").read_text()
        self.assertIn("Rect.fromLTRB(30, 30, 78, 78)", generated)
        self.assertIn("Float64List.fromList(", generated)
        self.assertIn("TileMode.clamp", generated)

    def test_neutral_image_preserves_format_and_dimensions(self):
        try:
            from PIL import Image
        except ImportError:
            self.skipTest("Pillow not installed")
        for extension in ("png", "webp"):
            path = self.root / f"icon.{extension}"
            Image.new("RGB", (120, 96), "red").save(path)
            old = path.read_bytes()
            preview.neutral_image(path)
            self.assertNotEqual(old, path.read_bytes())
            with Image.open(path) as image:
                self.assertEqual(image.size, (120, 96))

    def test_apk_gate_rejects_production_identity_and_rootfs(self):
        apk = self.root / "preview.apk"
        badge = f"package: name='{preview.PACKAGE}'\napplication-label:'{preview.NAME}'\n"
        with zipfile.ZipFile(apk, "w") as archive:
            archive.writestr("classes.dex", b"fixture")
        with patch.object(preview.subprocess, "check_output", return_value=badge):
            preview.verify_apk(apk, "aapt2")
            with zipfile.ZipFile(apk, "a") as archive:
                archive.writestr("assets/runtime/manifest.json", "{}")
            with self.assertRaisesRegex(ValueError, "runtime"):
                preview.verify_apk(apk, "aapt2")
        with patch.object(preview.subprocess, "check_output", return_value="production"):
            with self.assertRaisesRegex(ValueError, "identity"):
                preview.verify_apk(apk, "aapt2")

    def test_apk_gate_rejects_unchanged_restricted_artwork(self):
        apk = self.root / "artwork.apk"
        with zipfile.ZipFile(apk, "w") as archive:
            archive.writestr("assets/flutter_assets/assets/star/star_whale.webp", b"upstream art")
        badge = f"package: name='{preview.PACKAGE}'\napplication-label:'{preview.NAME}'\n"
        with patch.object(preview.subprocess, "check_output", return_value=badge):
            with self.assertRaisesRegex(ValueError, "restricted upstream artwork"):
                preview.verify_apk(apk, "aapt2", {hashlib.sha256(b"upstream art").digest()})


if __name__ == "__main__":
    unittest.main()
