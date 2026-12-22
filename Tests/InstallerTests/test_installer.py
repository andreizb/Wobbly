#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER_PATH = REPO_ROOT / "scripts" / "installer.py"
BOOTSTRAP_PATH = REPO_ROOT / "install.sh"

_spec = importlib.util.spec_from_file_location("wobbly_installer", INSTALLER_PATH)
assert _spec and _spec.loader
installer = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(installer)


class InstallerUnitTests(unittest.TestCase):
    def test_select_signing_identity_priority_and_preservation(self):
        certs = [
            "Apple Development: alpha@example.com (AAAAAAAAAA)",
            "Developer ID Application: Example Corp (BBBBBBBBBB)",
            "Apple Development: beta@example.com (CCCCCCCCCC)",
        ]

        # Explicit identity always wins.
        self.assertEqual(
            installer.select_signing_identity(certs, explicit_identity="-"),
            ("-", "explicit ad-hoc"),
        )
        self.assertEqual(
            installer.select_signing_identity(certs, explicit_identity=certs[2]),
            (certs[2], "explicit"),
        )

        # Preserves existing installed app's certificate even when Developer ID is also present.
        self.assertEqual(
            installer.select_signing_identity(certs, existing_authority=certs[2]),
            (certs[2], "preserved from installed app"),
        )

        # Fresh install prefers Developer ID Application over Apple Development.
        self.assertEqual(
            installer.select_signing_identity(certs),
            (certs[1], "Developer ID Application"),
        )

        # Without Developer ID, falls back to Apple Development.
        self.assertEqual(
            installer.select_signing_identity([certs[0]]),
            (certs[0], "Apple Development"),
        )

        # If previously used cert is gone from keychain, falls back cleanly.
        self.assertEqual(
            installer.select_signing_identity(
                [certs[0]],
                existing_authority="Apple Development: old@example.com (DDDDDDDDDD)",
            ),
            (certs[0], "Apple Development"),
        )

        # No keychain certs falls back to ad-hoc.
        self.assertEqual(
            installer.select_signing_identity([]),
            ("-", "ad-hoc (no signing certificate in keychain)"),
        )

    def test_parse_macos_version(self):
        self.assertEqual(installer.parse_macos_version("14.0"), (14, 0))
        self.assertEqual(installer.parse_macos_version("15.6.1"), (15, 6))
        self.assertEqual(installer.parse_macos_version("27.3"), (27, 3))
        self.assertEqual(installer.parse_macos_version("invalid"), (0, 0))

    def test_repository_cleanliness_audit_passes_and_catches_leaks(self):
        issues = installer.audit_repository_cleanliness(REPO_ROOT)
        self.assertEqual(issues, [], f"Unexpected repo cleanliness issues: {issues}")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "leak.txt").write_text("path=/Users/alice/secret\n", encoding="utf-8")
            detected = installer.audit_repository_cleanliness(root)
            self.assertTrue(any("hardcoded /Users/<name> path" in item for item in detected))

    def test_bootstrap_syntax_and_ref_validation(self):
        syntax = subprocess.run(["/bin/bash", "-n", str(BOOTSTRAP_PATH)], capture_output=True, text=True)
        self.assertEqual(syntax.returncode, 0, syntax.stderr)

        for bad_ref in ("../main", "/main", "main/", "main;rm -rf /"):
            env = dict(os.environ, WOBBLY_REF=bad_ref)
            env.pop("WOBBLY_SOURCE_DIR", None)
            res = subprocess.run(["/bin/bash", str(BOOTSTRAP_PATH)], env=env, capture_output=True, text=True)
            self.assertEqual(res.returncode, 64, f"Expected exit 64 for bad ref {bad_ref!r}: {res.stderr}")

        bad_repo_env = dict(os.environ, WOBBLY_REPO="not-a-valid-repo")
        bad_repo_env.pop("WOBBLY_SOURCE_DIR", None)
        res = subprocess.run(["/bin/bash", str(BOOTSTRAP_PATH)], env=bad_repo_env, capture_output=True, text=True)
        self.assertEqual(res.returncode, 64, res.stderr)

    def test_verify_bundle_checks_standard_app_permissions(self):
        # Sanity check that normalize logic is present in assemble_app_bundle.
        src = INSTALLER_PATH.read_text(encoding="utf-8")
        self.assertIn("dest_bundle.chmod(0o755)", src)


if __name__ == "__main__":
    unittest.main()
