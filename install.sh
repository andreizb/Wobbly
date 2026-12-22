#!/bin/bash
# Wobbly — Compiz-style wobbly windows for macOS
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Temporary GitHub bootstrap installer/updater following the xerox3025-macos pattern.
# No sudo, Homebrew changes, or persistent source checkout. Everything builds in a
# private temporary directory that is removed on success, failure, or interruption.
set -euo pipefail
umask 077

[[ "$(uname -s)" == Darwin ]] || { echo 'macOS is required.' >&2; exit 64; }
host_arch="$(uname -m)"
[[ "$host_arch" == arm64 || "$host_arch" == x86_64 ]] || { echo "Unsupported macOS architecture: $host_arch" >&2; exit 64; }

macos_version="$(/usr/bin/sw_vers -productVersion 2>/dev/null || true)"
macos_major="${macos_version%%.*}"
if [[ ! "$macos_major" =~ ^[0-9]+$ ]] || (( macos_major < 14 )); then
  echo "macOS 14.0 or later is required (found ${macos_version:-unknown})." >&2
  exit 64
fi

runner_python=''
if [[ -x /usr/bin/python3 ]]; then
  runner_python=/usr/bin/python3
else
  runner_python="$(command -v python3 || true)"
fi
[[ -n "$runner_python" ]] || { echo 'Python 3.9+ is required (install Xcode Command Line Tools with: xcode-select --install).' >&2; exit 69; }
"$runner_python" -I -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' || {
  echo 'Python 3.9 or later is required.' >&2
  exit 69
}

runner_tmp="$(mktemp -d -t wobbly-install)"
runner_pid=''
cleanup() {
  runner_exit=$?
  trap - EXIT
  if [[ -n "$runner_pid" ]]; then
    kill -TERM "$runner_pid" 2>/dev/null || true
    wait "$runner_pid" 2>/dev/null || true
  fi
  "$runner_python" -I - "$runner_tmp" <<'PY' || true
import os, shutil, sys
from pathlib import Path
root = Path(sys.argv[1])
if not root.name.startswith("wobbly-install.") or root.is_symlink():
    raise SystemExit("Unexpected temporary directory; not removed")
for base, _dirs, _files in os.walk(root, followlinks=False):
    p = Path(base)
    if not p.is_symlink() and p.stat().st_uid == os.getuid():
        p.chmod(p.stat().st_mode | 0o700)
shutil.rmtree(root, ignore_errors=False)
PY
  exit "$runner_exit"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

runner_source=''
runner_sha='local'

if [[ -n "${WOBBLY_SOURCE_DIR:-}" ]]; then
  [[ -d "$WOBBLY_SOURCE_DIR" && ! -L "$WOBBLY_SOURCE_DIR" ]] || {
    echo 'Invalid WOBBLY_SOURCE_DIR.' >&2
    exit 64
  }
  runner_source="$(cd "$WOBBLY_SOURCE_DIR" && pwd -P)"
else
  runner_repo="${WOBBLY_REPO:-andreizb/wobbly-macos}"
  [[ "$runner_repo" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+$ ]] || {
    echo 'Invalid WOBBLY_REPO.' >&2
    exit 64
  }
  runner_ref="${WOBBLY_REF:-main}"
  [[ "$runner_ref" =~ ^[a-zA-Z0-9._/-]+$ && "$runner_ref" != *..* && "$runner_ref" != /* && "$runner_ref" != */ ]] || {
    echo 'Invalid WOBBLY_REF.' >&2
    exit 64
  }

  github_download() {
    local max_time="$1" max_bytes="$2" url="$3" dest="$4"
    /usr/bin/curl --disable --fail --silent --show-error --location --retry 2 \
      --connect-timeout 15 --max-time "$max_time" --max-filesize "$max_bytes" \
      --proto '=https' --proto-redir '=https' "$url" -o "$dest"
  }
  github_auth_available() {
    command -v gh >/dev/null 2>&1 && gh auth status --hostname github.com >/dev/null 2>&1
  }

  runner_authenticated=false
  if ! github_download 60 1048576 "https://api.github.com/repos/$runner_repo/commits/$runner_ref" "$runner_tmp/commit.json" 2>/dev/null; then
    if ! github_auth_available; then
      echo 'GitHub revision lookup failed. Check your network and WOBBLY_REF (or authenticate with gh for private repos / rate limits).' >&2
      exit 69
    fi
    gh api --hostname github.com "repos/$runner_repo/commits/$runner_ref" > "$runner_tmp/commit.json"
    runner_authenticated=true
  fi

  runner_sha="$("$runner_python" -I - "$runner_tmp/commit.json" "$runner_ref" <<'PYTHON'
import json, re, sys
from pathlib import Path
path, ref = Path(sys.argv[1]), sys.argv[2]
try:
    if path.stat().st_size > 1048576:
        raise ValueError
    sha = json.loads(path.read_bytes()).get("sha")
    if not isinstance(sha, str) or re.fullmatch(r"[a-f0-9]{40}", sha) is None:
        raise ValueError
    if re.fullmatch(r"[a-fA-F0-9]{40}", ref) and sha != ref.lower():
        raise ValueError
except (OSError, AttributeError, ValueError):
    raise SystemExit("Invalid or mismatched GitHub revision response.") from None
print(sha)
PYTHON
  )"
  printf 'Wobbly source revision: %s\n' "$runner_sha"

  runner_archive="$runner_tmp/source.tar.gz"
  if [[ "$runner_authenticated" == true ]]; then
    gh api --hostname github.com "repos/$runner_repo/tarball/$runner_sha" > "$runner_archive"
  elif ! github_download 180 33554432 "https://codeload.github.com/$runner_repo/tar.gz/$runner_sha" "$runner_archive"; then
    if ! github_auth_available; then
      echo 'GitHub archive download failed. Check your network or use an existing authorized gh login.' >&2
      exit 69
    fi
    # Retry the exact same immutable revision; never resolve a moving ref twice.
    gh api --hostname github.com "repos/$runner_repo/tarball/$runner_sha" > "$runner_archive"
  fi

  "$runner_python" -I - "$runner_tmp" "$runner_repo" "$runner_sha" <<'PYTHON'
import inspect, re, sys, tarfile
from pathlib import Path, PurePosixPath

root, repo, sha = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
owner, name_only = repo.split("/", 1)
archive = root / "source.tar.gz"
limit = 32 * 1024 * 1024
if not 0 < archive.stat().st_size <= limit:
    raise SystemExit("GitHub archive is empty or exceeds the source size limit.")

with tarfile.open(archive, "r:gz") as tar:
    paths, roots, total = set(), set(), 0
    entries = []
    for member in tar:
        if member.name == "pax_global_header" or member.type in (tarfile.XGLTYPE, tarfile.XHDTYPE):
            continue
        parts = PurePosixPath(member.name).parts
        canonical = "/".join(parts)
        if (not parts or member.name.startswith("/") or "\\" in member.name or
                canonical != member.name.rstrip("/") or ".." in parts or
                not (member.isfile() or member.isdir()) or canonical in paths):
            raise SystemExit("Unexpected path or entry type in GitHub archive.")
        paths.add(canonical)
        roots.add(parts[0])
        total += member.size
        entries.append(member)
        if len(entries) > 4096 or total > limit:
            raise SystemExit("GitHub archive exceeds the source size limit.")
    if len(roots) != 1:
        raise SystemExit("Unexpected GitHub archive layout.")
    top = next(iter(roots))
    gh_pat = re.escape(f"{owner}-{name_only}-") + r"([a-f0-9]{7,40})"
    match = re.fullmatch(gh_pat, top, re.I)
    if top != f"{name_only}-{sha}" and not (match and sha.startswith(match.group(1).lower())):
        raise SystemExit("GitHub archive name does not match the resolved revision.")
    dest = root / "source"
    dest.mkdir(mode=0o700, parents=True, exist_ok=True)
    if "filter" in inspect.signature(tar.extractall).parameters:
        tar.extractall(dest, members=entries, filter="data")
    else:
        for member in entries:
            target = (dest / PurePosixPath(member.name)).resolve()
            if dest.resolve() not in target.parents and target != dest.resolve():
                raise SystemExit("Unsafe extraction target in GitHub archive.")
        tar.extractall(dest, members=entries)

source = root / "source" / top
if not source.is_dir() or source.is_symlink():
    raise SystemExit("Unexpected GitHub archive layout.")
(root / "source-path.txt").write_text(str(source), encoding="utf-8")
PYTHON
  runner_source="$(cat "$runner_tmp/source-path.txt")"
fi

[[ -f "$runner_source/scripts/installer.py" ]] || {
  echo 'This revision does not contain scripts/installer.py.' >&2
  exit 65
}

# Keep the shell alive so the cleanup trap runs on success, failure, and signals.
"$runner_python" -I -B "$runner_source/scripts/installer.py" \
  --revision "$runner_sha" \
  --work-dir "$runner_tmp" \
  "$@" &
runner_pid=$!
wait "$runner_pid"
runner_pid=''
