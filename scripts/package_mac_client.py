#!/usr/bin/env python3
"""Build, sign, and package Ikesu.app (.dmg + .zip + SHA256SUMS) for Apple Silicon macOS."""
import base64
import hashlib
import os
from pathlib import Path
import platform
import plistlib
import re
import secrets
import shlex
import shutil
import subprocess
import sys
import tempfile

IDENTITY = "Developer ID Application: KAZUHIRO HOMMA (67M8FDFZ28)"
REQUIREMENT = ('=anchor apple generic and certificate leaf[subject.OU] = "67M8FDFZ28" '
               'and certificate leaf[subject.CN] = "' + IDENTITY + '"')
ICON_NAME = "AppIcon.icns"


def stage_app_bundle(pkg_dir: Path, bin_path: Path, ikesu_cli_path: Path, app: Path, version: str) -> None:
    macos_dir = app / "Contents/MacOS"
    resources_dir = app / "Contents/Resources"
    macos_dir.mkdir(parents=True, exist_ok=True)
    resources_dir.mkdir(parents=True, exist_ok=True)

    exe = macos_dir / "IkesuClient"
    shutil.copy2(bin_path, exe)
    os.chmod(exe, 0o755)

    bundled_cli = macos_dir / "ikesu"
    shutil.copy2(ikesu_cli_path, bundled_cli)
    os.chmod(bundled_cli, 0o755)

    icon_src = pkg_dir / "Resources" / ICON_NAME
    if not icon_src.is_file():
        raise RuntimeError(f"missing required app icon: {icon_src}")
    shutil.copy2(icon_src, resources_dir / ICON_NAME)

    with (app / "Contents/Info.plist").open("wb") as stream:
        plistlib.dump({
            "CFBundleIdentifier": "com.kazuph.ikesu.client",
            "CFBundleName": "Ikesu",
            "CFBundleDisplayName": "Ikesu",
            "CFBundleExecutable": "IkesuClient",
            "CFBundleIconFile": "AppIcon",
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": version,
            "CFBundleShortVersionString": version,
            "LSMinimumSystemVersion": "14.0",
            "NSHighResolutionCapable": True,
            "NSAppTransportSecurity": {
                "NSAllowsLocalNetworking": True,
                "NSAllowsArbitraryLoads": True,
            },
        }, stream)


def sha256_file(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def main() -> None:
    if len(sys.argv) != 3 or not re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", sys.argv[1]):
        raise RuntimeError("usage: package_mac_client.py MAJOR.MINOR.PATCH OUTPUT")
    version, output = sys.argv[1], Path(sys.argv[2]).resolve()

    encoded = os.environ.get("MACOS_DEVELOPER_ID_P12", "")
    certificate_password = os.environ.get("MACOS_DEVELOPER_ID_P12_PASSWORD", "")
    if not encoded or not certificate_password:
        raise RuntimeError("both MACOS_DEVELOPER_ID_P12 and MACOS_DEVELOPER_ID_P12_PASSWORD are required; no unsigned release")
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise RuntimeError("release signing requires macOS Apple silicon")

    certificate = base64.b64decode(encoded, validate=True)
    env = {
        key: value for key, value in os.environ.items()
        if key not in ("MACOS_DEVELOPER_ID_P12", "MACOS_DEVELOPER_ID_P12_PASSWORD", "DEVELOPER_DIR")
    }

    def run(*argv, cwd=None):
        result = subprocess.run(argv, cwd=cwd, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if result.returncode:
            # Never include argv: security arguments may contain secrets.
            raise RuntimeError(Path(argv[0]).name + " failed: " + result.stderr.strip())
        return result.stdout

    repository = Path(__file__).resolve().parent.parent
    pkg_dir = repository / "apps/mac-client"
    if not (pkg_dir / "Vendor/GhosttyKit.xcframework").is_dir():
        raise RuntimeError("missing apps/mac-client/Vendor/GhosttyKit.xcframework")

    # Build release binary before touching keychain.
    run("swift", "build", "-c", "release", cwd=str(pkg_dir))
    bin_dir = Path(run("swift", "build", "-c", "release", "--show-bin-path", cwd=str(pkg_dir)).strip())
    bin_path = bin_dir / "IkesuClient"
    if not bin_path.is_file():
        raise RuntimeError(f"built binary not found: {bin_path}")

    original_search_list = shlex.split(run("security", "list-keychains", "-d", "user"))
    with tempfile.TemporaryDirectory(prefix="ikesu-app-release-") as work_str:
        work = Path(work_str)
        ikesu_cli_path = work / "ikesu-darwin-arm64"
        go_env = dict(env, GOOS="darwin", GOARCH="arm64")
        go_result = subprocess.run(
            ("go", "build", "-trimpath", "-o", str(ikesu_cli_path), "./cmd/ikesu"),
            cwd=str(repository),
            env=go_env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        if go_result.returncode:
            raise RuntimeError("go build failed: " + go_result.stderr.strip())
        if not ikesu_cli_path.is_file():
            raise RuntimeError(f"built ikesu CLI binary not found: {ikesu_cli_path}")

        keychain = work / "signing.keychain-db"
        p12 = work / "developer.p12"
        with p12.open("wb") as stream:
            os.chmod(p12, 0o600)
            stream.write(certificate)
        keychain_password = secrets.token_urlsafe()
        created = False
        try:
            run("security", "create-keychain", "-p", keychain_password, str(keychain))
            created = True
            run("security", "unlock-keychain", "-p", keychain_password, str(keychain))
            run("security", "list-keychains", "-d", "user", "-s", str(keychain), *original_search_list)
            run("security", "import", str(p12), "-k", str(keychain), "-P", certificate_password,
                "-T", "/usr/bin/codesign", "-T", "/usr/bin/security")
            run("security", "set-key-partition-list", "-S", "apple-tool:,apple:,codesign:", "-s", "-k", keychain_password, str(keychain))

            stage = work / "stage"
            app = stage / "Ikesu.app"
            stage_app_bundle(pkg_dir, bin_path, ikesu_cli_path, app, version)

            # Sign the bundled ikesu CLI first, then sign and strictly verify the full app bundle.
            bundled_cli = app / "Contents/MacOS/ikesu"
            run("codesign", "--force", "--options", "runtime", "--timestamp",
                "--sign", IDENTITY, "--keychain", str(keychain), str(bundled_cli))
            run("codesign", "--verify", "--strict", "-R", REQUIREMENT, str(bundled_cli))
            run("codesign", "--force", "--deep", "--options", "runtime", "--timestamp",
                "--sign", IDENTITY, "--keychain", str(keychain), str(app))
            run("codesign", "--verify", "--deep", "--strict", "-R", REQUIREMENT, str(app))
            run(str(bundled_cli), "--version")

            output.mkdir(parents=True, exist_ok=True)
            zip_out = output / "Ikesu-darwin-arm64.zip"
            dmg_out = output / "Ikesu-darwin-arm64.dmg"
            sums_out = output / "SHA256SUMS"
            for artifact in (zip_out, dmg_out, sums_out):
                if artifact.exists():
                    raise RuntimeError(f"refusing to overwrite existing release artifact: {artifact}")

            # 1. Signed .zip archive (preserves code signature & resource forks).
            run("ditto", "-c", "-k", "--keepParent", str(app), str(zip_out))

            # 2. Signed .dmg with /Applications symlink for drag-and-drop install.
            dmg_root = work / "dmg-root"
            dmg_root.mkdir()
            shutil.copytree(app, dmg_root / "Ikesu.app", symlinks=True)
            os.symlink("/Applications", dmg_root / "Applications")
            run("hdiutil", "create", "-volname", "Ikesu", "-srcfolder", str(dmg_root),
                "-ov", "-format", "UDZO", str(dmg_out))
            run("codesign", "--force", "--timestamp", "--sign", IDENTITY,
                "--keychain", str(keychain), str(dmg_out))
            run("codesign", "--verify", "--strict", "-R", REQUIREMENT, str(dmg_out))

            lines = [
                f"{sha256_file(dmg_out)}  {dmg_out.name}",
                f"{sha256_file(zip_out)}  {zip_out.name}",
            ]
            sums_out.write_text("\n".join(lines) + "\n")
        finally:
            try:
                run("security", "list-keychains", "-d", "user", "-s", *original_search_list)
            finally:
                if created:
                    run("security", "delete-keychain", str(keychain))


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
