#!/usr/bin/env python3
# Wobbly — Compiz-style wobbly windows for macOS
# SPDX-License-Identifier: GPL-3.0-or-later
"""Self-contained macOS installer, upgrader, and verifier for Wobbly.

Builds Wobbly.app in a private temporary workspace (leaving no persistent checkout
or build caches behind), preserves user preferences and existing signing identity
across upgrades, swaps atomically with rollback on failure, and verifies the
installed bundle before finishing.
"""

import argparse
import ctypes
import fcntl
import hashlib
import os
import platform
import plistlib
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

APP_NAME = "Wobbly.app"
EXECUTABLE_NAME = "Wobbly"
BUNDLE_ID = "io.github.jsgrrchg.Wobbly"
DEFAULT_PREFIX = Path("/Applications")
INSTALLER_LOCK = Path("/private/tmp/io.github.jsgrrchg.Wobbly.installer.lock")
MIN_MACOS_MAJOR = 14

REPO_ROOT = Path(__file__).resolve().parent.parent


class InstallerError(RuntimeError):
    """Expected operational or prerequisite error with a clean exit code."""

    def __init__(self, message: str, exit_code: int = 1):
        super().__init__(message)
        self.exit_code = exit_code


def require(condition: bool, message: str, exit_code: int = 1) -> None:
    if not condition:
        raise InstallerError(message, exit_code=exit_code)


def run(
    cmd: Sequence[object],
    *,
    cwd: Optional[Path] = None,
    env: Optional[Dict[str, str]] = None,
    capture: bool = False,
    check: bool = True,
    timeout: Optional[float] = None,
) -> subprocess.CompletedProcess:
    args = [str(part) for part in cmd]
    kwargs: Dict[str, object] = {
        "cwd": str(cwd) if cwd else None,
        "env": env,
        "timeout": timeout,
        "text": True,
    }
    if capture:
        kwargs["stdout"] = subprocess.PIPE
        kwargs["stderr"] = subprocess.PIPE
    result = subprocess.run(args, **kwargs)
    if check and result.returncode != 0:
        details = ""
        if capture:
            combined = ((result.stderr or "") + "\n" + (result.stdout or "")).strip()
            if combined:
                details = "\n" + combined[-2000:]
        raise InstallerError(f"Command failed ({result.returncode}): {' '.join(args)}{details}")
    return result


def app_executable(bundle: Path) -> Path:
    return bundle / "Contents" / "MacOS" / EXECUTABLE_NAME


def read_info_plist(bundle: Path) -> dict:
    plist_path = bundle / "Contents" / "Info.plist"
    require(plist_path.is_file() and not plist_path.is_symlink(), f"Missing Info.plist in {bundle}")
    with plist_path.open("rb") as fh:
        return plistlib.load(fh)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()


def parse_macos_version(version_str: str) -> Tuple[int, int]:
    parts = [int(p) for p in re.findall(r"\d+", version_str)[:2]]
    if not parts:
        return (0, 0)
    return (parts[0], parts[1] if len(parts) > 1 else 0)


def check_macos_version() -> str:
    require(sys.platform == "darwin", "Wobbly can only be installed on macOS.", exit_code=64)
    res = run(["/usr/bin/sw_vers", "-productVersion"], capture=True)
    version = res.stdout.strip()
    major, _ = parse_macos_version(version)
    require(
        major >= MIN_MACOS_MAJOR,
        f"macOS {MIN_MACOS_MAJOR}.0 or later is required (found {version}).",
        exit_code=64,
    )
    return version


def has_gui_display() -> bool:
    try:
        cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
        cg.CGMainDisplayID.restype = ctypes.c_uint32
        return cg.CGMainDisplayID() != 0
    except OSError:
        return False


def check_build_prerequisites(*, trigger_clt_install: bool = True) -> Dict[str, Optional[str]]:
    swift = shutil.which("swift")
    codesign = shutil.which("codesign") or "/usr/bin/codesign"
    xcrun = shutil.which("xcrun") or "/usr/bin/xcrun"
    xcode_select = subprocess.run(
        ["/usr/bin/xcode-select", "-p"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if xcode_select.returncode != 0 or not swift:
        if trigger_clt_install and has_gui_display():
            subprocess.run(["/usr/bin/xcode-select", "--install"], check=False)
            raise InstallerError(
                "Xcode Command Line Tools are required to compile Wobbly. "
                "The macOS installer prompt has been opened — re-run this command once installation finishes.",
                exit_code=69,
            )
        raise InstallerError(
            "Xcode Command Line Tools (or Xcode) are required to build Wobbly. "
            "Install them with: xcode-select --install",
            exit_code=69,
        )

    require(Path(codesign).is_file(), "Missing /usr/bin/codesign.", exit_code=69)
    actool_res = subprocess.run(
        [xcrun, "--find", "actool"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    actool = actool_res.stdout.strip() if actool_res.returncode == 0 else None
    return {
        "swift": swift,
        "codesign": codesign,
        "xcrun": xcrun,
        "actool": actool,
    }


def list_signing_identities() -> List[str]:
    result = subprocess.run(
        ["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if result.returncode != 0:
        return []
    return re.findall(r'"([^"]+)"', result.stdout)


def extract_bundle_signing_authority(bundle: Path) -> Optional[str]:
    if not bundle.is_dir() or bundle.is_symlink():
        return None
    result = subprocess.run(
        ["/usr/bin/codesign", "-dvv", str(bundle)],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    if result.returncode != 0:
        return None
    for line in result.stdout.splitlines():
        if line.startswith("Authority="):
            authority = line.split("=", 1)[1].strip()
            if authority and authority != "ad-hoc":
                return authority
            return None
    return None


def select_signing_identity(
    available_identities: Sequence[str],
    *,
    explicit_identity: Optional[str] = None,
    existing_authority: Optional[str] = None,
) -> Tuple[str, str]:
    """Choose the best signing identity while preserving upgrade continuity.

    Returns `(identity_arg, reason)`.
    """
    if explicit_identity:
        if explicit_identity == "-":
            return ("-", "explicit ad-hoc")
        return (explicit_identity, "explicit")

    if existing_authority and existing_authority in available_identities:
        return (existing_authority, "preserved from installed app")

    for candidate in available_identities:
        if candidate.startswith("Developer ID Application:"):
            return (candidate, "Developer ID Application")

    for candidate in available_identities:
        if candidate.startswith("Apple Development:"):
            return (candidate, "Apple Development")

    return ("-", "ad-hoc (no signing certificate in keychain)")


def isolated_swift_env(work_dir: Path) -> Tuple[Dict[str, str], List[str]]:
    tmp_dir = work_dir / "swift-tmp"
    mod_cache = work_dir / "clang-modules"
    spm_cache = work_dir / "spm-cache"
    spm_conf = work_dir / "spm-conf"
    spm_sec = work_dir / "spm-sec"
    scratch = work_dir / "swift-build"
    for d in (tmp_dir, mod_cache, spm_cache, spm_conf, spm_sec, scratch):
        d.mkdir(mode=0o700, parents=True, exist_ok=True)

    env = dict(os.environ)
    env["TMPDIR"] = str(tmp_dir) + "/"
    env["CLANG_MODULE_CACHE_PATH"] = str(mod_cache)
    env["SWIFTPM_MODULECACHE_OVERRIDE"] = str(mod_cache)
    env["SWIFT_MODULECACHE_PATH"] = str(mod_cache)

    flags = [
        "--scratch-path", str(scratch),
        "--cache-path", str(spm_cache),
        "--config-path", str(spm_conf),
        "--security-path", str(spm_sec),
    ]
    return env, flags


def build_executable(source_root: Path, work_dir: Path, *, universal: bool = False) -> Path:
    env, spm_flags = isolated_swift_env(work_dir)
    arch_flags = ["--arch", "arm64", "--arch", "x86_64"] if universal else []
    base_cmd = ["swift", "build", "-c", "release", *spm_flags, *arch_flags]

    print(
        f"Building Wobbly ({'universal arm64+x86_64' if universal else platform.machine()}) in temporary workspace…",
        flush=True,
    )
    run(base_cmd, cwd=source_root, env=env)
    bin_path_res = run([*base_cmd, "--show-bin-path"], cwd=source_root, env=env, capture=True)
    binary = Path(bin_path_res.stdout.strip()) / EXECUTABLE_NAME
    require(binary.is_file(), f"Built executable not found at {binary}")
    return binary


def compile_app_icon(source_root: Path, resources_dir: Path, work_dir: Path, actool: Optional[str]) -> None:
    icon_bundle = source_root / "Resources" / "Wobbly.icon"
    png_source = icon_bundle / "Assets" / "icono.png"

    if actool and icon_bundle.is_dir():
        partial_plist = work_dir / "icon-partial.plist"
        res = subprocess.run(
            [
                actool,
                str(icon_bundle),
                "--compile", str(resources_dir),
                "--platform", "macosx",
                "--minimum-deployment-target", f"{MIN_MACOS_MAJOR}.0",
                "--app-icon", "Wobbly",
                "--output-partial-info-plist", str(partial_plist),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        if res.returncode == 0 and (resources_dir / "Wobbly.icns").is_file():
            return

    # Fallback for Macs with Command Line Tools only (no full Xcode / actool):
    # synthesize a multi-resolution Wobbly.icns using built-in sips + iconutil.
    require(png_source.is_file(), f"Missing icon source asset: {png_source}")
    iconset = work_dir / "Wobbly.iconset"
    if iconset.exists():
        shutil.rmtree(iconset)
    iconset.mkdir(mode=0o700, parents=True)

    sizes = [
        (16, "icon_16x16.png"),
        (32, "icon_16x16@2x.png"),
        (32, "icon_32x32.png"),
        (64, "icon_32x32@2x.png"),
        (128, "icon_128x128.png"),
        (256, "icon_128x128@2x.png"),
        (256, "icon_256x256.png"),
        (512, "icon_256x256@2x.png"),
        (512, "icon_512x512.png"),
        (1024, "icon_512x512@2x.png"),
    ]
    for px, filename in sizes:
        run(
            ["/usr/bin/sips", "-z", str(px), str(px), str(png_source), "--out", str(iconset / filename)],
            capture=True,
        )
    run(["/usr/bin/iconutil", "-c", "icns", str(iconset), "-o", str(resources_dir / "Wobbly.icns")], capture=True)
    require((resources_dir / "Wobbly.icns").is_file(), "Failed to generate Wobbly.icns fallback icon.")


def assemble_app_bundle(
    source_root: Path,
    binary: Path,
    dest_bundle: Path,
    work_dir: Path,
    *,
    actool: Optional[str],
    identity: str,
) -> dict:
    if dest_bundle.exists():
        shutil.rmtree(dest_bundle)

    macos_dir = dest_bundle / "Contents" / "MacOS"
    resources_dir = dest_bundle / "Contents" / "Resources"
    macos_dir.mkdir(parents=True, exist_ok=True)
    resources_dir.mkdir(parents=True, exist_ok=True)

    target_bin = macos_dir / EXECUTABLE_NAME
    shutil.copy2(binary, target_bin)
    target_bin.chmod(0o755)

    info_src = source_root / "Resources" / "Info.plist"
    require(info_src.is_file(), f"Missing {info_src}")
    shutil.copy2(info_src, dest_bundle / "Contents" / "Info.plist")

    for doc in ("LICENSE", "NOTICE"):
        src = source_root / doc
        if src.is_file():
            shutil.copy2(src, resources_dir / doc)

    compile_app_icon(source_root, resources_dir, work_dir, actool)

    # install.sh runs with umask 077 for private temp staging; normalize bundle
    # permissions to standard macOS /Applications modes (0755 dirs/exe, 0644 data)
    # before sealing the code signature.
    dest_bundle.chmod(0o755)
    for base, dirs, files in os.walk(dest_bundle):
        Path(base).chmod(0o755)
        for d in dirs:
            (Path(base) / d).chmod(0o755)
        for f in files:
            p = Path(base) / f
            p.chmod(0o755 if p == target_bin else 0o644)

    sign_cmd = ["/usr/bin/codesign", "--force", "--options", "runtime"]
    if identity.startswith("Developer ID Application:"):
        sign_cmd.append("--timestamp")
    sign_cmd += ["--sign", identity, str(dest_bundle)]
    old_umask = os.umask(0o022)
    try:
        run(sign_cmd, capture=True)
    finally:
        os.umask(old_umask)

    return verify_bundle(dest_bundle)


def notarize_bundle_if_requested(bundle: Path, work_dir: Path, identity: str) -> None:
    if os.environ.get("WOBBLY_NOTARIZE") != "1":
        return
    require(
        identity.startswith("Developer ID Application:"),
        "Notarization requires signing with a 'Developer ID Application' certificate.",
    )
    archive = work_dir / "Wobbly-notarize.zip"
    run(["/usr/bin/ditto", "-c", "-k", "--keepParent", str(bundle), str(archive)], capture=True)

    notary_cmd = ["/usr/bin/xcrun", "notarytool", "submit", str(archive), "--wait"]
    profile = os.environ.get("NOTARY_KEYCHAIN_PROFILE")
    apple_id = os.environ.get("APPLE_ID")
    team_id = os.environ.get("APPLE_TEAM_ID")
    app_pw = os.environ.get("APPLE_APP_SPECIFIC_PASSWORD")
    if profile:
        notary_cmd += ["--keychain-profile", profile]
    elif apple_id and team_id and app_pw:
        notary_cmd += ["--apple-id", apple_id, "--team-id", team_id, "--password", app_pw]
    else:
        raise InstallerError(
            "WOBBLY_NOTARIZE=1 requires NOTARY_KEYCHAIN_PROFILE or APPLE_ID/APPLE_TEAM_ID/APPLE_APP_SPECIFIC_PASSWORD."
        )

    print("Submitting Wobbly.app to Apple notarization service…", flush=True)
    run(notary_cmd)
    run(["/usr/bin/xcrun", "stapler", "staple", str(bundle)], capture=True)
    run(["/usr/bin/xcrun", "stapler", "validate", str(bundle)], capture=True)


def verify_bundle(bundle: Path) -> dict:
    require(bundle.is_dir() and not bundle.is_symlink(), f"Application bundle not found at {bundle}")
    require(
        not any(p.is_symlink() for p in bundle.rglob("*")),
        f"Unexpected symbolic link inside {bundle}",
    )
    info = read_info_plist(bundle)
    require(info.get("CFBundleIdentifier") == BUNDLE_ID, f"Unexpected CFBundleIdentifier in {bundle}")
    require(info.get("CFBundleExecutable") == EXECUTABLE_NAME, f"Unexpected CFBundleExecutable in {bundle}")
    exe = app_executable(bundle)
    require(exe.is_file() and os.access(exe, os.X_OK), f"Executable missing or non-executable: {exe}")
    require((bundle / "Contents" / "Resources" / "Wobbly.icns").is_file(), f"Missing Wobbly.icns in {bundle}")

    run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(bundle)], capture=True)

    archs_res = run(["/usr/bin/lipo", "-archs", str(exe)], capture=True)
    archs = set(archs_res.stdout.split())
    host_arch = platform.machine()
    require(
        host_arch in archs,
        f"Bundle executable architectures ({', '.join(sorted(archs))}) do not include host {host_arch}.",
    )
    return info


def run_mesh_probe(bundle: Path) -> None:
    if not has_gui_display():
        print("Skipping GPU mesh probe (no active graphical display in this session).", flush=True)
        return
    print("Verifying Metal rendering probe before installation…", flush=True)
    try:
        run([app_executable(bundle), "--verify-mesh"], timeout=20, capture=True)
    except subprocess.TimeoutExpired as exc:
        raise InstallerError("Metal rendering probe timed out after 20 seconds.") from exc


def running_pids_for_bundle(bundle: Path) -> List[int]:
    exe = str(app_executable(bundle.resolve()))
    pattern = "^" + re.escape(exe) + "([[:space:]].*)?$"
    res = subprocess.run(
        ["/usr/bin/pgrep", "-u", str(os.getuid()), "-f", pattern],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if res.returncode not in (0, 1):
        raise InstallerError("Unable to inspect running Wobbly processes.")
    return [int(pid) for pid in res.stdout.split() if pid.isdigit()]


def stop_bundle_processes(bundle: Path, timeout_seconds: float = 6.0) -> bool:
    active = running_pids_for_bundle(bundle)
    if not active:
        return False
    for pid in active:
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.monotonic() + timeout_seconds
    while time.monotonic() < deadline:
        if not running_pids_for_bundle(bundle):
            return True
        time.sleep(0.1)
    raise InstallerError("Timed out waiting for the running Wobbly instance to exit.")


def launch_and_confirm(bundle: Path, timeout_seconds: float = 10.0) -> int:
    run(["/usr/bin/open", "-g", str(bundle)], timeout=10)
    deadline = time.monotonic() + timeout_seconds
    while time.monotonic() < deadline:
        active = running_pids_for_bundle(bundle)
        if len(active) == 1:
            time.sleep(1.0)
            still = running_pids_for_bundle(bundle)
            if still == active:
                return active[0]
        time.sleep(0.1)
    raise InstallerError(f"Could not verify a single running instance of {bundle}.")


def atomic_exchange(path_a: Path, path_b: Path) -> None:
    libc = ctypes.CDLL(None, use_errno=True)
    renamex_np = libc.renamex_np
    renamex_np.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    renamex_np.restype = ctypes.c_int
    RENAME_SWAP = 2
    if renamex_np(os.fsencode(path_a), os.fsencode(path_b), RENAME_SWAP) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))


def install_or_upgrade(
    candidate: Path,
    target_dir: Path,
    *,
    launch_after: bool,
) -> Tuple[str, dict, Optional[int]]:
    require(target_dir.is_dir() and not target_dir.is_symlink(), f"Target directory does not exist: {target_dir}")
    require(os.access(target_dir, os.W_OK), f"No write permission for {target_dir}.")

    target_app = target_dir / APP_NAME
    require(not target_app.is_symlink(), f"Refusing to replace symlink at {target_app}")
    expected_hash = sha256_file(app_executable(candidate))
    expected_info = read_info_plist(candidate)

    INSTALLER_LOCK.parent.mkdir(parents=True, exist_ok=True)
    with INSTALLER_LOCK.open("a+b") as lock_file:
        try:
            fcntl.flock(lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise InstallerError("Another Wobbly installation or upgrade is already in progress.") from exc

        is_upgrade = target_app.exists()
        mode = "upgrade" if is_upgrade else "fresh install"

        # Stage on the exact same volume as target_dir so atomic swap/rename never crosses filesystems.
        staging_parent = Path("/private/tmp")
        if staging_parent.stat().st_dev != target_dir.stat().st_dev:
            staging_parent = target_dir

        with tempfile.TemporaryDirectory(prefix=".wobbly-stage-", dir=str(staging_parent)) as stage_root:
            staged_app = Path(stage_root) / APP_NAME
            run(["/usr/bin/ditto", str(candidate), str(staged_app)], capture=True)
            verify_bundle(staged_app)

            was_running = False
            swapped = False
            installed_fresh = False
            prev_handlers = {}
            for sig in (signal.SIGINT, signal.SIGHUP, signal.SIGTERM):
                prev_handlers[sig] = signal.signal(sig, signal.SIG_IGN)
            try:
                if is_upgrade:
                    was_running = stop_bundle_processes(target_app)
                    atomic_exchange(staged_app, target_app)
                    swapped = True
                else:
                    os.rename(staged_app, target_app)
                    installed_fresh = True

                installed_info = verify_bundle(target_app)
                require(installed_info == expected_info, "Installed Info.plist verification failed.")
                require(
                    sha256_file(app_executable(target_app)) == expected_hash,
                    "Installed executable checksum mismatch.",
                )

                launched_pid: Optional[int] = None
                if launch_after:
                    launched_pid = launch_and_confirm(target_app)
                return mode, installed_info, launched_pid
            except BaseException:
                if swapped:
                    try:
                        stop_bundle_processes(target_app)
                    except Exception:
                        pass
                    atomic_exchange(staged_app, target_app)
                    print("Installation failed; restored previous Wobbly.app.", file=sys.stderr)
                    if was_running:
                        try:
                            launch_and_confirm(target_app)
                        except Exception:
                            pass
                elif installed_fresh and target_app.exists():
                    try:
                        stop_bundle_processes(target_app)
                    except Exception:
                        pass
                    shutil.rmtree(target_app, ignore_errors=True)
                raise
            finally:
                for sig, handler in prev_handlers.items():
                    signal.signal(sig, handler)


def audit_repository_cleanliness(source_root: Path) -> List[str]:
    """Scan repository sources for personal paths, private certificates, or machine artifacts."""
    forbidden_patterns = [
        (re.compile(r"/Users/[A-Za-z0-9._-]+/"), "hardcoded /Users/<name> path"),
        (re.compile(r"BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY"), "private key material"),
        (re.compile(r"ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}"), "GitHub token"),
        (re.compile(r"Apple Development: [^\n\"`]+ \([A-Z0-9]{10}\)"), "personal signing identity"),
        (re.compile(r"\bTeamIdentifier=[A-Z0-9]{10}\b"), "hardcoded team identifier"),
    ]
    skip_dirs = {".git", ".build", ".swiftpm", "build", "__pycache__"}
    skip_files = {"HANDOFF.md", "package.py"}
    issues: List[str] = []

    for base, dirs, files in os.walk(source_root):
        dirs[:] = [d for d in dirs if d not in skip_dirs]
        for filename in files:
            if filename in skip_files or filename.endswith((".png", ".icns", ".car", ".command")):
                continue
            path = Path(base) / filename
            rel = str(path.relative_to(source_root))
            if rel == "scripts/installer.py" or rel.startswith("Tests/InstallerTests/"):
                # Skip pattern definitions inside the auditor and its unit tests.
                continue
            try:
                content = path.read_text(encoding="utf-8")
            except (UnicodeDecodeError, OSError):
                continue
            for regex, label in forbidden_patterns:
                match = regex.search(content)
                if match:
                    issues.append(f"{rel}: {label} ({match.group(0)})")
    return issues


def run_check(source_root: Path, work_dir: Path) -> None:
    check_macos_version()
    check_build_prerequisites(trigger_clt_install=False)

    issues = audit_repository_cleanliness(source_root)
    require(not issues, "Repository cleanliness check failed:\n  " + "\n  ".join(issues))
    print("Cleanliness audit passed (no personal paths, credentials, or machine-specific config).", flush=True)

    installer_tests = source_root / "Tests" / "InstallerTests"
    if installer_tests.is_dir():
        print("Running installer unit tests…", flush=True)
        run(
            [sys.executable, "-I", "-B", "-m", "unittest", "discover", "-s", str(installer_tests), "-p", "test_*.py"],
            cwd=source_root,
        )

    print("Running Swift package test suite in temporary workspace…", flush=True)
    env, spm_flags = isolated_swift_env(work_dir)
    run(["swift", "test", "-c", "release", *spm_flags], cwd=source_root, env=env)
    print("All checks passed.", flush=True)


def run_verify(target_dir: Path) -> None:
    check_macos_version()
    target_app = target_dir / APP_NAME
    info = verify_bundle(target_app)
    authority = extract_bundle_signing_authority(target_app) or "ad-hoc"
    pids = running_pids_for_bundle(target_app)
    archs = run(["/usr/bin/lipo", "-archs", str(app_executable(target_app))], capture=True).stdout.strip()
    print(
        f"Verified {target_app}\n"
        f"  Version:  {info.get('CFBundleShortVersionString')} (build {info.get('CFBundleVersion')})\n"
        f"  BundleID: {info.get('CFBundleIdentifier')}\n"
        f"  Archs:    {archs}\n"
        f"  Signed:   {authority}\n"
        f"  Running:  {('yes (PID ' + ', '.join(map(str, pids)) + ')') if pids else 'no'}",
        flush=True,
    )


def run_uninstall(target_dir: Path, *, purge_preferences: bool) -> None:
    check_macos_version()
    target_app = target_dir / APP_NAME
    if not target_app.exists():
        print(f"{target_app} is not installed.", flush=True)
        return
    require(not target_app.is_symlink(), f"Refusing to remove symlink at {target_app}")
    stop_bundle_processes(target_app)
    shutil.rmtree(target_app)
    if purge_preferences:
        subprocess.run(["/usr/bin/defaults", "delete", BUNDLE_ID], check=False)
        print(f"Removed {target_app} and deleted preferences for {BUNDLE_ID}.", flush=True)
    else:
        print(f"Removed {target_app} (preferences preserved).", flush=True)


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Install, upgrade, or verify Wobbly for macOS.")
    parser.add_argument("--revision", default="local", help="Resolved Git revision SHA.")
    parser.add_argument("--work-dir", type=Path, default=None, help="Private temporary working directory.")
    parser.add_argument("--prefix", type=Path, default=DEFAULT_PREFIX, help="Installation directory (default: /Applications).")
    parser.add_argument("--sign-identity", default=None, help="Override codesigning identity (or '-' for ad-hoc).")
    parser.add_argument("--universal", action="store_true", help="Build universal arm64+x86_64 binary.")
    parser.add_argument("--no-launch", action="store_true", help="Do not launch Wobbly after installing.")
    parser.add_argument("--skip-mesh-check", action="store_true", help="Skip the GPU --verify-mesh probe before install.")
    parser.add_argument("--check", action="store_true", help="Run tests and cleanliness checks without installing.")
    parser.add_argument("--verify", action="store_true", help="Verify an existing installation without modifying it.")
    parser.add_argument("--uninstall", action="store_true", help="Remove the installed app bundle.")
    parser.add_argument("--purge-preferences", action="store_true", help="With --uninstall, also remove saved UserDefaults.")
    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = build_arg_parser().parse_args(argv)
    target_dir = args.prefix.expanduser().resolve()

    if args.verify:
        run_verify(target_dir)
        return 0
    if args.uninstall:
        run_uninstall(target_dir, purge_preferences=args.purge_preferences)
        return 0

    own_temp: Optional[tempfile.TemporaryDirectory] = None
    if args.work_dir is None:
        own_temp = tempfile.TemporaryDirectory(prefix="wobbly-work-")
        work_dir = Path(own_temp.name)
    else:
        work_dir = args.work_dir.resolve()
        work_dir.mkdir(mode=0o700, parents=True, exist_ok=True)

    try:
        if args.check:
            run_check(REPO_ROOT, work_dir)
            return 0

        check_macos_version()
        tools = check_build_prerequisites(trigger_clt_install=True)
        require(target_dir.is_dir() and not target_dir.is_symlink(), f"Target directory does not exist: {target_dir}")
        require(os.access(target_dir, os.W_OK), f"No write permission for {target_dir}.")

        existing_app = target_dir / APP_NAME
        existing_authority = extract_bundle_signing_authority(existing_app) if existing_app.exists() else None
        explicit = args.sign_identity if args.sign_identity is not None else os.environ.get("SIGN_IDENTITY")
        identity, reason = select_signing_identity(
            list_signing_identities(),
            explicit_identity=explicit,
            existing_authority=existing_authority,
        )

        binary = build_executable(REPO_ROOT, work_dir, universal=args.universal)
        candidate_app = work_dir / "candidate" / APP_NAME
        assemble_app_bundle(
            REPO_ROOT,
            binary,
            candidate_app,
            work_dir,
            actool=tools["actool"],
            identity=identity,
        )
        notarize_bundle_if_requested(candidate_app, work_dir, identity)

        if not args.skip_mesh_check:
            run_mesh_probe(candidate_app)

        mode, info, launched_pid = install_or_upgrade(
            candidate_app,
            target_dir,
            launch_after=not args.no_launch,
        )

        signed_label = "ad-hoc" if identity == "-" else identity
        print(
            f"Wobbly {info.get('CFBundleShortVersionString')} (build {info.get('CFBundleVersion')}) "
            f"{mode} succeeded at {target_dir / APP_NAME}.\n"
            f"  Revision: {args.revision}\n"
            f"  Signed:   {signed_label} ({reason})",
            flush=True,
        )
        if launched_pid is not None:
            print(f"  Running:  PID {launched_pid} (single instance)", flush=True)
        if mode == "upgrade":
            print("  Preserved existing preferences and signing identity.", flush=True)
        else:
            print("  Open Wobbly's menu bar icon (or follow the Setup Assistant) to grant Accessibility & Screen Recording.", flush=True)
        return 0
    finally:
        if own_temp is not None:
            own_temp.cleanup()


if __name__ == "__main__":
    def _handle_term(_signum: int, _frame: object) -> None:
        raise KeyboardInterrupt("Interrupted")

    signal.signal(signal.SIGTERM, _handle_term)
    try:
        sys.exit(main())
    except InstallerError as err:
        print(f"Wobbly installer: {err}", file=sys.stderr)
        sys.exit(err.exit_code)
    except KeyboardInterrupt:
        print("Wobbly installer interrupted; cleaning up temporary files.", file=sys.stderr)
        sys.exit(130)
    except Exception as err:
        print(f"Wobbly installer failed: {err}", file=sys.stderr)
        sys.exit(1)
