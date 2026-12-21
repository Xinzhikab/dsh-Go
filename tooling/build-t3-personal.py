#!/usr/bin/env python3
"""Build the full personal DSH Go + T3 APK without touching the source checkout.

Requires Flutter 3.47.7, Gradle 9.3.1, JDK 17 and Android build-tools. Only the
pinned public release supplies runtime files and its bundled companion pack;
an installed phone's rootfs, account state and author signing keys are not inputs.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parent.parent
PACKAGE = "io.github.xinzhikab.dsh_go_t3"
NAME = "DSH Go T3个人版"
UPSTREAM = "ccch1mneyyy/dsh-Go"
TAG = "v2.2.0"
ASSET = "dsh-go-2.2.0-arm64.apk"
UPSTREAM_SHA256 = "361ebd0249c2aecfafa73e65a093e602671bfc642739cb9f9214083ea13e620b"
RUNTIME_VERSION = "r17-dsh0.3.0-rc.2-node24.22.3-ubuntu24.04.5-3d5ad84379c1"
ABI = "arm64-v8a"
GRADLE_VERSION = "9.3.1"
CORE_JNI = {"libproot.so", "libproot-loader.so", "libtalloc.so", "libandroid-shmem.so"}
EXTRA_JNI = {"libtawcroot.so", "libdsh-pty.so"}
PACK = "assets/flutter_assets/assets/companion/whale-girl.zip"
SECRET_NAMES = ("T3_PERSONAL_KEYSTORE_BASE64", "T3_PERSONAL_STORE_PASSWORD",
                "T3_PERSONAL_KEY_ALIAS", "T3_PERSONAL_KEY_PASSWORD")


def run(command, cwd, env):
    print("+ " + " ".join(map(str, command)), flush=True)
    subprocess.run(list(map(str, command)), cwd=cwd, env=env, check=True)


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def check_upstream(apk, sums):
    matches = re.findall(rf"^([0-9a-f]{{64}})  ?\*?{re.escape(ASSET)}$",
                         sums.read_text(encoding="utf-8"), re.M)
    if matches != [UPSTREAM_SHA256] or sha256(apk) != UPSTREAM_SHA256:
        raise ValueError("upstream APK must match both the pinned SHA-256 and public SHA256SUMS")


def safe_name(name):
    path = PurePosixPath(name)
    if (not name or "\\" in name or path.is_absolute() or
            any(part in ("", ".", "..") for part in name.rstrip("/").split("/"))):
        raise ValueError(f"unsafe archive/source path: {name!r}")
    return path


def zip_entries(archive):
    entries = {}
    for info in archive.infolist():
        safe_name(info.filename)
        if info.filename in entries or stat.S_ISLNK(info.external_attr >> 16):
            raise ValueError("duplicate or symlink ZIP entry")
        entries[info.filename] = info
    return entries


def copy_sources(source, stage):
    # Copy tracked build inputs, not local caches, credentials or user directories.
    tracked = subprocess.check_output(["git", "ls-files", "-z"], cwd=source).decode().split("\0")
    for name in filter(None, tracked):
        path = safe_name(name)
        if not (name.startswith(("app/", "packages/", "runtime/agent-host/", "tooling/companion/"))):
            continue
        if (set(path.parts) & {".git", ".dart_tool", ".gradle", "build", "node_modules", "keys"}
                or path.name in {"key.properties", "local.properties", "pubspec_overrides.yaml"}
                or path.name.startswith(".env")
                or path.suffix.lower() in {".jks", ".keystore", ".pem", ".key", ".p12", ".pfx"}):
            continue
        original = source / name
        if original.is_symlink() or not original.resolve().is_relative_to(source.resolve()):
            raise ValueError(f"source symlink is not a build input: {name}")
        destination = stage / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(original, destination)


def replace_once(path, old, new):
    text = path.read_text(encoding="utf-8")
    if text.count(old) != 1:
        raise ValueError(f"{path.name}: expected one identity placeholder")
    path.write_text(text.replace(old, new), encoding="utf-8")


def prepare_personal(stage):
    gradle = stage / "app/android/app/build.gradle.kts"
    replace_once(gradle, 'applicationId = "io.github.ccch1mneyyy.dsh_app"',
                 f'applicationId = "{PACKAGE}"')
    replace_once(gradle, 'else -> "DSH Go"', f'else -> "{NAME}"')
    shortcuts = stage / "app/android/app/src/main/res/xml/shortcuts.xml"
    old = 'android:targetPackage="io.github.ccch1mneyyy.dsh_app"'
    text = shortcuts.read_text(encoding="utf-8")
    if old not in text:
        raise ValueError("shortcuts.xml no longer names the upstream applicationId")
    shortcuts.write_text(text.replace(old, f'android:targetPackage="{PACKAGE}"'), encoding="utf-8")


def check_manifest(manifest, source):
    version = re.search(r"^version:\s*([^+\s]+)",
                        (source / "app/pubspec.yaml").read_text(), re.M)[1]
    if version != TAG.removeprefix("v"):
        raise ValueError("source App version differs from the pinned upstream APK")
    if manifest.get("abi") != ABI or manifest.get("runtimeVersion") != RUNTIME_VERSION:
        raise ValueError("upstream runtime version/ABI mismatch")
    recipe = (source / "runtime/build-runtime.sh").read_text()
    for variable, field in (("DSH_VERSION", "dshVersion"), ("NODE_VERSION", "nodeVersion"),
                            ("PNPM_VERSION", "pnpmVersion"), ("UBUNTU_VERSION", "ubuntuVersion")):
        expected = re.search(rf'{variable}="\$\{{{variable}:-([^}}]+)\}}"', recipe)[1]
        if manifest.get(field) != expected:
            raise ValueError(f"source recipe and upstream runtime differ: {field}")
    proot = re.search(r'PROOT_VERSION="([^"]+)"', recipe)[1]
    if manifest.get("prootVersion") != proot:
        raise ValueError("source recipe and upstream runtime differ: prootVersion")
    schema = manifest.get("schema", 1)
    if type(schema) is not int or schema not in (1, 2):
        raise ValueError("unsupported runtime manifest schema")
    if schema == 1:
        if "layers" in manifest:
            raise ValueError("schema 1 must not contain layers")
        records = {"rootfs": {"asset": manifest["rootfs"], "bytes": manifest["rootfsBytes"],
                              "sha256": manifest["rootfsSha256"]}}
    else:
        records = manifest["layers"]
        if set(records) != {"base", "engine"} or "rootfs" in manifest:
            raise ValueError("schema 2 must contain exactly base and engine layers")
    for kind, record in records.items():
        if record["asset"] not in (f"{kind}-{ABI}.tar.xz", f"{kind}-{ABI}.tar.gz"):
            raise ValueError("unexpected runtime archive name")
    if set(manifest["jniLibs"]) != CORE_JNI:
        raise ValueError("unexpected runtime JNI inventory")
    return records


def copy_verified_entry(archive, name, destination, record=None):
    destination.parent.mkdir(parents=True, exist_ok=True)
    with archive.open(name) as source, destination.open("wb") as output:
        shutil.copyfileobj(source, output)
    digest = sha256(destination)
    if record and (destination.stat().st_size != record["bytes"] or digest != record["sha256"]):
        raise ValueError(f"runtime manifest integrity mismatch: {name}")
    return digest


def extract_runtime(apk, stage, source):
    expected = {}
    with zipfile.ZipFile(apk) as archive:
        entries = zip_entries(archive)
        manifest = json.loads(archive.read("assets/runtime/manifest.json"))
        records = check_manifest(manifest, source)
        allowed = {"assets/runtime/manifest.json"} | {
            f"assets/runtime/{record['asset']}" for record in records.values()}
        licenses = {name for name in entries if name.startswith("assets/runtime/licenses/")
                    and not entries[name].is_dir()}
        allowed |= licenses
        runtime_names = {name for name in entries if name.startswith("assets/runtime/")
                         and not entries[name].is_dir()}
        if allowed != runtime_names:
            raise ValueError("upstream contains unrecognized runtime assets")
        record_by_name = {f"assets/runtime/{r['asset']}": r for r in records.values()}
        bundle = stage / f"runtime/out/{ABI}"
        for name in sorted(allowed):
            expected[name] = copy_verified_entry(archive, name, bundle / name, record_by_name.get(name))
        for library in sorted(CORE_JNI | EXTRA_JNI):
            name = f"lib/{ABI}/{library}"
            if library in CORE_JNI:
                destination = bundle / f"jniLibs/{ABI}/{library}"
                record = manifest["jniLibs"][library]
            else:
                helper = "out-tawcroot" if library == "libtawcroot.so" else "out-root-pty"
                destination = stage / f"runtime/{helper}/jniLibs/{ABI}/{library}"
                record = None
            expected[name] = copy_verified_entry(archive, name, destination, record)
            destination.chmod(0o755)
        expected[PACK] = copy_verified_entry(
            archive, PACK, stage / "app/assets/companion/whale-girl.zip")
    return expected, manifest


def declared_assets(stage):
    # Flutter bundles files explicitly listed, plus direct children of listed directories.
    text = (stage / "app/pubspec.yaml").read_text()
    result = {}
    for relative in re.findall(r"^    - (assets/[^\s#]+)\s*$", text, re.M):
        path = stage / "app" / relative
        files = path.iterdir() if relative.endswith("/") else [path]
        for file in files:
            if file.is_file():
                name = "assets/flutter_assets/" + file.relative_to(stage / "app").as_posix()
                result[name] = sha256(file)
    return result


def java_property(value):
    return "".join({"\\": "\\\\", "\n": "\\n", "\r": "\\r", "\t": "\\t", " ": "\\ "}.get(c, c)
                   if 32 <= ord(c) < 127 else f"\\u{ord(c):04x}" for c in value)


def materialize_signing(stage, secret, env):
    key = stage / "personal-signing.jks"
    key.write_bytes(base64.b64decode(secret[SECRET_NAMES[0]], validate=True))
    key.chmod(0o600)
    properties = dict(storeFile=str(key), storePassword=secret[SECRET_NAMES[1]],
                      keyAlias=secret[SECRET_NAMES[2]], keyPassword=secret[SECRET_NAMES[3]])
    config = stage / "app/android/key.properties"
    config.write_text("".join(f"{k}={java_property(v)}\n" for k, v in properties.items()), encoding="ascii")
    config.chmod(0o600)
    # Read the certificate, never print a password, private key or keytool output.
    cert_env = dict(env, T3_STORE_PASSWORD=properties["storePassword"])
    result = subprocess.run(["keytool", "-exportcert", "-keystore", str(key), "-alias",
                             properties["keyAlias"], "-storepass:env", "T3_STORE_PASSWORD"],
                            env=cert_env, capture_output=True, check=False)
    if result.returncode:
        raise ValueError("personal signing keystore could not be opened")
    return hashlib.sha256(result.stdout).hexdigest()


def verify_apk(apk, aapt2, apksigner, expected, certificate):
    badge = subprocess.check_output([str(aapt2), "dump", "badging", str(apk)], text=True)
    if f"package: name='{PACKAGE}'" not in badge or f"application-label:'{NAME}'" not in badge:
        raise ValueError("APK identity/label verification failed")
    signed = subprocess.check_output([str(apksigner), "verify", "--print-certs", str(apk)], text=True)
    fingerprints = re.findall(
        r"^(?:Signer #\d+|V\d+(?:\.\d+)? Signer:) certificate SHA-256 digest: ([0-9a-fA-F]{64})$",
        signed, re.M)
    if not fingerprints or {fingerprint.lower() for fingerprint in fingerprints} != {certificate}:
        print("Expected public certificate SHA256:", certificate, flush=True)
        print("apksigner public verification report:", signed, flush=True)
        raise ValueError("APK was not signed with the configured personal certificate")
    with zipfile.ZipFile(apk) as archive:
        entries = zip_entries(archive)
        if any(PurePosixPath(name).suffix.lower() in {".jks", ".keystore", ".pem", ".p12", ".pfx"}
               or PurePosixPath(name).name == "key.properties" for name in entries):
            raise ValueError("signing material must never be packaged")
        for name, digest in expected.items():
            with archive.open(name) as stream:
                if hashlib.file_digest(stream, "sha256").hexdigest() != digest:
                    raise ValueError(f"APK runtime/source asset changed or missing: {name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--upstream-apk", type=Path, required=True)
    parser.add_argument("--sha256sums", type=Path, required=True)
    parser.add_argument("--build-number", type=int, required=True)
    parser.add_argument("--out", type=Path, default=ROOT / "dist/t3-personal")
    args = parser.parse_args()
    if not 2 <= args.build_number <= 2_100_000_000:
        parser.error("--build-number must be 2..2100000000")
    secret = {name: os.environ.get(name, "") for name in SECRET_NAMES}
    missing = [name for name, value in secret.items() if not value]
    if missing:
        parser.error("stable personal signing secrets required: " + ", ".join(missing))
    check_upstream(args.upstream_apk, args.sha256sums)
    sdk = os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
    flutter = shutil.which("flutter")
    if not sdk or not flutter or not shutil.which("gradle") or not shutil.which("keytool"):
        parser.error("Android SDK, Flutter, Gradle and JDK keytool are required")
    tools = sorted((Path(sdk) / "build-tools").glob("*/aapt2"),
                   key=lambda p: tuple(map(int, re.findall(r"\d+", p.parent.name))))
    if not tools or not tools[-1].with_name("apksigner").is_file():
        parser.error("Android build-tools aapt2 and apksigner are required")
    env = {k: v for k, v in os.environ.items() if k not in SECRET_NAMES and
           k not in {"GH_TOKEN", "GITHUB_TOKEN", "DSH_SIDE_BUILD", "DSH_RUN_BUILD", "DSH_COMPANION_PACK"}}
    env["DSH_MAVEN_MIRRORS"] = "0"
    with tempfile.TemporaryDirectory(prefix="dsh-go-t3-personal-") as temporary:
        stage = Path(temporary)
        copy_sources(ROOT, stage)
        prepare_personal(stage)
        expected, manifest = extract_runtime(args.upstream_apk, stage, ROOT)
        expected.update(declared_assets(stage))
        app = stage / "app"
        run([sys.executable, "tool/l10n_merge.py", "--no-gen"], app, env)
        run([flutter, "pub", "get"], app, env)
        run([flutter, "gen-l10n"], app, env)
        dart = str(Path(flutter).resolve().with_name("dart"))
        client = stage / "packages/t3_client"
        for command in ([dart, "pub", "get"], [dart, "analyze"], [dart, "test"]):
            run(command, client, env)
        run([flutter, "analyze"], app, env)
        run([flutter, "test", "test/t3", "test/onboarding/t3_runtime_entry_test.dart",
             "test/onboarding/local_optional_test.dart", "test/onboarding/parallel_setup_test.dart",
             "test/onboarding/runtime_setup_keep_test.dart",
             "test/onboarding/runtime_setup_diagnostics_test.dart"], app, env)
        (app / "android/local.properties").write_text(
            f"sdk.dir={Path(sdk).resolve()}\n"
            f"flutter.sdk={Path(flutter).resolve().parent.parent}\n", encoding="utf-8")
        wrapper = stage / "wrapper"
        wrapper.mkdir()
        (wrapper / "settings.gradle.kts").write_text('rootProject.name = "personal-wrapper"\n')
        run(["gradle", "--no-daemon", "-p", wrapper, "wrapper", "--gradle-version",
             GRADLE_VERSION, "--distribution-type", "bin"], stage, env)
        shutil.copy2(wrapper / "gradlew", app / "android/gradlew")
        shutil.copytree(wrapper / "gradle", app / "android/gradle", dirs_exist_ok=True)
        certificate = materialize_signing(stage, secret, env)
        # Same release sourceSets as build-apk.sh; reuse its pinned native helpers
        # instead of rebuilding them, and do not consult HOME/keys or beta tokens.
        run([flutter, "build", "apk", "--release", "--flavor", "arm64",
              "--no-tree-shake-icons",
             "--target-platform", "android-arm64", "--build-number", args.build_number,
             f"--dart-define=DSH_APP_VERSION={TAG[1:]}+{args.build_number}",
             "--dart-define=DSH_UPDATE_CHANNEL=run", "--dart-define=DSH_UPDATE_MIRROR=",
             "--dart-define=DSH_UPDATE_FEED=", "--dart-define=DSH_UPDATE_MIRRORS="], app, env)
        apk = app / "build/app/outputs/flutter-apk/app-arm64-release.apk"
        verify_apk(apk, tools[-1], tools[-1].with_name("apksigner"), expected, certificate)
        args.out.mkdir(parents=True, exist_ok=True)
        destination = args.out / f"dsh-go-t3-personal-{args.build_number}-arm64.apk"
        shutil.copy2(apk, destination)
        (args.out / "SHA256SUMS").write_text(f"{sha256(destination)}  {destination.name}\n")
        repository = os.environ.get("GITHUB_REPOSITORY", "Xinzhikab/dsh-Go")
        commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
        (args.out / "INSTALL-NOTES.txt").write_text(
            f"{NAME}\nPackage: {PACKAGE}\nARM64 release APK; Android 8+.\n"
            "Full upstream UI, branding, open-source assets and local Linux runtime are retained.\n"
            "T3 is an additional host, not a replacement for the local DSH engine.\n"
            f"Runtime/companion input: https://github.com/{UPSTREAM}/releases/tag/{TAG}\n"
            f"Upstream APK SHA256: {UPSTREAM_SHA256}\n"
            f"Runtime manifest schema: {manifest['schema']}; {manifest['runtimeVersion']}\n"
            "App and runtime recipe versions match; this modified source commit is not claimed\n"
            "to be the exact source commit used to compile the upstream binary runtime.\n"
            "The separately licensed companion pack is reused from that public APK for personal use;\n"
            "this does not grant a new license or remove upstream third-party notices.\n"
            f"Personal signing certificate SHA256: {certificate}\n"
            "Future builds require the same four personal signing secrets and a higher build number.\n"
            "Installs alongside the original App and old preview; never uninstall or clear their data.\n"
            "In-App upstream updates are disabled because their package/signature differ.\n"
            "Local runtime installation, PRoot/direct launch and phone controls still need device testing.\n"
            f"Modified source/build transformations: https://github.com/{repository}/tree/{commit}\n",
            encoding="utf-8")
        print(f"Built {destination}")


if __name__ == "__main__":
    main()
