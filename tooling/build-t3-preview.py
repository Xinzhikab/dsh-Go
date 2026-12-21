#!/usr/bin/env python3
"""Build a side-by-side, remote-host-only Android preview in a disposable copy.

Requires the repository's Flutter/Gradle versions, JDK 17, Android SDK and Pillow.
No runtime/rootfs is built. Choose a remote host on first launch; local-engine
installation is unavailable. The runner-generated debug certificate is disposable,
NOT a stable update identity. Never uninstall an existing app to install this APK.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parent.parent
PACKAGE = "io.github.ccch1mneyyy.dsh_app.t3preview"
NAME = "Host Lab Preview"
GRADLE_VERSION = "9.3.1"
RESTRICTED = ("brand", "whale", "star", "pets/deepy-whale",
              "pets/whale-girl", "pets/pink-fish")
VECTOR = '''<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="108dp" android:height="108dp"
    android:viewportWidth="108" android:viewportHeight="108">
    <path android:fillColor="#173B45" android:pathData="M0,0h108v108h-108z" />
    <path android:fillColor="#71D6C3" android:pathData="M30,30h48v48h-48z" />
    <path android:fillColor="#173B45" android:pathData="M44,44h20v20h-20z" />
</vector>
'''


def run(command, cwd, env=None):
    print("+ " + " ".join(map(str, command)), flush=True)
    subprocess.run(list(map(str, command)), cwd=cwd, env=env, check=True)


def replace_once(path, old, new):
    text = path.read_text(encoding="utf-8")
    if text.count(old) != 1:
        raise ValueError(f"{path.name}: expected exactly one {old!r}")
    path.write_text(text.replace(old, new), encoding="utf-8")


def copy_sources(source, target):
    # Never import signing material, local settings, cached APKs or bundled rootfs.
    ignored = shutil.ignore_patterns(".git", ".dart_tool", ".gradle", "build",
                                     "node_modules", "local.properties", "key.properties",
                                     "*.jks", "*.keystore", "pubspec_overrides.yaml",
                                     "whale-girl.zip", "__pycache__")
    for relative in ("app", "packages", "runtime/agent-host"):
        shutil.copytree(source / relative, target / relative, ignore=ignored)
    support = source / "tooling/companion"
    if support.is_dir():
        shutil.copytree(support, target / "tooling/companion", ignore=ignored)


def neutral_image(path):
    from PIL import Image, ImageDraw

    with Image.open(path) as old:
        size = old.size
    image = Image.new("RGBA", size, (23, 59, 69, 255))
    draw = ImageDraw.Draw(image)
    width, height = size
    side = max(1, min(width, height) // 2)
    x, y = (width - side) // 2, (height - side) // 2
    draw.rectangle((x, y, x + side, y + side), fill=(113, 214, 195, 255))
    image.save(path)


def neutral_svg(tile=False):
    # Keep the upstream generator's input contract, not its artwork.
    paths = {"body": (30, 30, 60, 78), "fin-layer": (36, 36, 42, 42),
             "belly-layer": (48, 66, 54, 72), "bubble-layer": (66, 30, 78, 42)}
    if tile:
        paths = {"tile": (18, 18, 90, 90)}
    parts = ['<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 108 108"><defs>']
    for gradient in ("tail", "fin", "belly", "bubble", "tile-bg"):
        tag = "radialGradient" if gradient == "tile-bg" else "linearGradient"
        coordinates = ('cx="54" cy="54" r="54" gradientTransform="matrix(1 0 0 1 0 0)"'
                       if gradient == "tile-bg" else 'x1="0" y1="0" x2="108" y2="108"')
        parts.append(f'<{tag} id="{gradient}" {coordinates}>'
                     '<stop offset="0" stop-color="#173B45"/>'
                     f'<stop offset="1" stop-color="#71D6C3"/></{tag}>')
    parts.append("</defs>")
    for name, (x, y, right, bottom) in paths.items():
        parts.append(f'<path id="{name}" d="M{x} {y} C{x} {y} {right} {y} {right} {y} '
                     f'C{right} {y} {right} {bottom} {right} {bottom} '
                     f'C{right} {bottom} {x} {bottom} {x} {bottom} '
                     f'C{x} {bottom} {x} {y} {x} {y} Z" fill="#71D6C3"/>')
    return "".join(parts) + "</svg>\n"


def prepare_preview(stage):
    app = stage / "app"
    gradle = app / "android/app/build.gradle.kts"
    replace_once(gradle, 'applicationId = "io.github.ccch1mneyyy.dsh_app"',
                 f'applicationId = "{PACKAGE}"')
    replace_once(gradle, 'else -> "DSH Go"', f'else -> "{NAME}"')
    # Namespace stays unchanged: native component classes are not renamed.
    shortcuts = app / "android/app/src/main/res/xml/shortcuts.xml"
    text = shortcuts.read_text(encoding="utf-8")
    shortcuts.write_text(text.replace('android:targetPackage="io.github.ccch1mneyyy.dsh_app"',
                                      f'android:targetPackage="{PACKAGE}"'), encoding="utf-8")
    info = app / "lib/state/app_info.dart"
    replace_once(info, "static const name = 'DSH Go';", f"static const name = '{NAME}';")
    replace_once(info, "static const wordmark = 'DSH';", "static const wordmark = 'HOST LAB';")
    # Only display strings change. Keep upstream author/attribution and protocol IDs.
    for path in (app / "lib/l10n/parts").glob("*.arb"):
        text = path.read_text(encoding="utf-8")
        path.write_text(text.replace("DSH Go", NAME), encoding="utf-8")
    assets = app / "assets"
    for relative in RESTRICTED:
        for path in (assets / relative).rglob("*"):
            if path.suffix.lower() in (".png", ".webp", ".gif", ".jpg", ".jpeg"):
                neutral_image(path)
            elif path.suffix == ".svg":
                path.write_text(neutral_svg(tile=path.name == "tile.svg"), encoding="utf-8")
        pack = assets / relative / "pack.json"
        if pack.is_file():
            data = json.loads(pack.read_text(encoding="utf-8"))
            data.update(name="Host Lab Geometry", author="Host Lab Preview contributors",
                        license="AGPL-3.0-only", source="Generated geometric test artwork")
            pack.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    res = app / "android/app/src/main/res"
    for path in res.rglob("*"):
        if path.suffix == ".png" and (path.name.startswith("ic_launcher") or
                                       path.name.startswith("companion_widget_")):
            neutral_image(path)
        elif path.suffix == ".xml" and (path.name.startswith("ic_launcher") or
                                        path.name == "ic_stat_dsh.xml"):
            if path.parent.name.startswith("mipmap"):
                path.write_text('<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">'
                                '<background android:drawable="@drawable/ic_launcher_background"/>'
                                '<foreground android:drawable="@drawable/ic_launcher_monochrome"/>'
                                '</adaptive-icon>\n', encoding="utf-8")
            else:
                path.write_text(VECTOR, encoding="utf-8")
        elif path.suffix == ".xml":
            text = path.read_text(encoding="utf-8")
            if "DSH Go" in text:
                path.write_text(text.replace("DSH Go", NAME), encoding="utf-8")


def restricted_digests(source):
    assets = source / "app/assets"
    return {hashlib.sha256(path.read_bytes()).digest()
            for relative in RESTRICTED for path in (assets / relative).rglob("*")
            if path.suffix.lower() in (".png", ".webp", ".gif", ".svg")}


def verify_apk(apk, aapt2, forbidden=()):
    badging = subprocess.check_output([str(aapt2), "dump", "badging", str(apk)], text=True)
    if f"package: name='{PACKAGE}'" not in badging or f"application-label:'{NAME}'" not in badging:
        raise ValueError("APK identity/label verification failed")
    with zipfile.ZipFile(apk) as archive:
        names = archive.namelist()
        if any(name.startswith("assets/runtime/") or name.endswith("whale-girl.zip") for name in names):
            raise ValueError("remote-only preview unexpectedly includes a runtime or licensed pack")
        if forbidden:
            for name in names:
                if Path(name).suffix.lower() in (".png", ".webp", ".gif", ".svg"):
                    if hashlib.sha256(archive.read(name)).digest() in forbidden:
                        raise ValueError(f"restricted upstream artwork remains: {name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=ROOT / "dist/t3-preview")
    parser.add_argument("--build-number", required=True, type=int)
    args = parser.parse_args()
    if not 2 <= args.build_number <= 2_100_000_000:
        parser.error("--build-number must be 2..2100000000")
    sdk = os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
    flutter = shutil.which("flutter")
    if not sdk or not flutter or not shutil.which("gradle"):
        parser.error("Android SDK, flutter and gradle must be installed first")
    aapt_candidates = sorted((Path(sdk) / "build-tools").glob("*/aapt2"),
                             key=lambda path: tuple(int(n) for n in re.findall(r"\d+", path.parent.name)))
    if not aapt_candidates:
        parser.error("Android SDK build-tools/aapt2 is required")
    version = re.search(r"^version:\s*([^+\s]+)", (ROOT / "app/pubspec.yaml").read_text(), re.M)[1]
    env = dict(os.environ, DSH_MAVEN_MIRRORS="0")
    env.pop("DSH_SIDE_BUILD", None)
    env.pop("DSH_RUN_BUILD", None)
    with tempfile.TemporaryDirectory(prefix="host-lab-preview-") as temporary:
        stage = Path(temporary)
        copy_sources(ROOT, stage)
        prepare_preview(stage)
        app = stage / "app"
        run([sys.executable, "tool/make_brand_mark.py"], app)
        run([sys.executable, "tool/l10n_merge.py", "--no-gen"], app)
        run([flutter, "pub", "get"], app, env)
        run([flutter, "gen-l10n"], app, env)
        client = stage / "packages/t3_client"
        dart = str(Path(flutter).resolve().with_name("dart"))
        run([dart, "pub", "get"], client, env)
        checks = (([dart, "analyze"], client), ([dart, "test"], client),
                  ([flutter, "analyze"], app), ([flutter, "test", "test/t3"], app))
        failed = []
        for command, directory in checks:
            try:
                run(command, directory, env)
            except subprocess.CalledProcessError:
                failed.append(" ".join(command))
        if failed:
            raise RuntimeError("Preview checks failed: " + "; ".join(failed))
        sdk_path = Path(flutter).resolve().parent.parent
        (app / "android/local.properties").write_text(
            f"sdk.dir={Path(sdk).resolve()}\nflutter.sdk={sdk_path}\n", encoding="utf-8")
        wrapper = stage / "wrapper"
        wrapper.mkdir()
        (wrapper / "settings.gradle.kts").write_text('rootProject.name = "preview-wrapper"\n')
        run(["gradle", "--no-daemon", "-p", wrapper, "wrapper", "--gradle-version",
             GRADLE_VERSION, "--distribution-type", "bin"], stage, env)
        shutil.copy2(wrapper / "gradlew", app / "android/gradlew")
        shutil.copytree(wrapper / "gradle", app / "android/gradle", dirs_exist_ok=True)
        # This dedicated debug entry intentionally omits build-apk.sh's local-engine
        # helper builds. Gradle already accepts absent runtime/out for debug APKs.
        run([flutter, "build", "apk", "--debug", "--flavor", "arm64",
             "--target-platform", "android-arm64", "--build-number", args.build_number,
             f"--dart-define=DSH_APP_VERSION={version}+{args.build_number}",
             "--dart-define=DSH_STAR_PROMPT=false", "--dart-define=DSH_UPDATE_CHANNEL=run",
             "--dart-define=DSH_UPDATE_MIRROR=", "--dart-define=DSH_UPDATE_FEED=",
             "--dart-define=DSH_UPDATE_MIRRORS="], app, env)
        apk = app / "build/app/outputs/flutter-apk/app-arm64-debug.apk"
        verify_apk(apk, aapt_candidates[-1], restricted_digests(ROOT))
        args.out.mkdir(parents=True, exist_ok=True)
        destination = args.out / f"host-lab-t3-preview-{args.build_number}-arm64-debug.apk"
        shutil.copy2(apk, destination)
        with destination.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        (args.out / "SHA256SUMS").write_text(f"{digest}  {destination.name}\n", encoding="utf-8")
        (args.out / "INSTALL-NOTES.txt").write_text(
            f"{NAME}\nPackage: {PACKAGE}\nRemote-host-only ARM64 debug APK; Android 8+.\n"
            "Select a remote host at onboarding. No local Linux runtime is bundled.\n"
            "Signed with this runner's disposable Android debug key, not a long-term release key.\n"
            "Later runs can have a different certificate and cannot update this installation.\n"
            "Do not uninstall or clear any app's data to bypass an install conflict.\n"
            "In-app upstream updates are disabled. Get previews only from this workflow's artifacts.\n"
            "Modified AGPL-3.0 source must remain available alongside distributed APKs.\n",
            encoding="utf-8")
        repository, commit = os.environ.get("GITHUB_REPOSITORY"), os.environ.get("GITHUB_SHA")
        if repository and commit:
            with (args.out / "INSTALL-NOTES.txt").open("a", encoding="utf-8") as notes:
                notes.write(f"Source and reproducible preview transformations: "
                            f"https://github.com/{repository}/tree/{commit}\n")
        print(f"Built {destination}")


if __name__ == "__main__":
    main()
