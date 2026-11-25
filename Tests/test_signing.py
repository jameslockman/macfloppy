import copy
from contextlib import redirect_stdout
import datetime
import hashlib
import importlib.util
import io
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


SPEC = importlib.util.spec_from_file_location(
    "sign_app", Path(__file__).resolve().parents[1] / "scripts/sign-app.py"
)
signing = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(signing)


class SigningTests(unittest.TestCase):
    def setUp(self):
        self.team = "ABCDEFGHIJ"
        self.certificate = b"synthetic certificate; no real identity"
        self.identity = hashlib.sha1(self.certificate).hexdigest().upper()
        self.now = datetime.datetime(2026, 1, 1, tzinfo=datetime.timezone.utc)
        self.profile = {
            "ExpirationDate": datetime.datetime(2027, 1, 1),
            "Platform": ["OSX"],
            "TeamIdentifier": [self.team],
            "ApplicationIdentifierPrefix": ["OLDPREFIX1"],
            "DeveloperCertificates": [self.certificate],
            "Entitlements": {
                signing.FSKIT: True,
                "com.apple.developer.team-identifier": self.team,
                "com.apple.application-identifier": "OLDPREFIX1." + signing.EXT_ID,
            },
        }

    def entitlements(self, profile=None, identity=None):
        return signing.profile_entitlements(
            self.profile if profile is None else profile,
            self.team, self.identity if identity is None else identity, self.now,
        )

    def test_profile_generates_minimal_entitlements_with_legacy_prefix(self):
        self.profile["Entitlements"]["unused-profile-permission"] = True
        entitlements = self.entitlements()
        self.assertEqual(entitlements, {
            signing.FSKIT: True,
            "com.apple.security.app-sandbox": True,
            "com.apple.developer.team-identifier": self.team,
            "com.apple.application-identifier": "OLDPREFIX1." + signing.EXT_ID,
        })

    def test_rejects_expired_wrong_team_platform_and_certificate(self):
        for key, value in (
            ("ExpirationDate", datetime.datetime(2025, 12, 31)),
            ("TeamIdentifier", ["OTHERTEAM1"]),
            ("Platform", ["iOS"]),
            ("DeveloperCertificates", [b"another certificate"]),
        ):
            with self.subTest(key=key):
                profile = copy.deepcopy(self.profile)
                profile[key] = value
                with self.assertRaises(signing.SigningError):
                    self.entitlements(profile)

    def test_rejects_missing_restricted_entitlement_and_wrong_bundle(self):
        for key, value in (
            (signing.FSKIT, False),
            ("com.apple.developer.team-identifier", "OTHERTEAM1"),
            ("com.apple.application-identifier", "OLDPREFIX1.*"),
            ("com.apple.application-identifier", "OLDPREFIX1.com.example.other"),
        ):
            with self.subTest(key=key, value=value):
                profile = copy.deepcopy(self.profile)
                profile["Entitlements"][key] = value
                with self.assertRaises(signing.SigningError):
                    self.entitlements(profile)

    def test_selects_exact_identity_and_rejects_ambiguity(self):
        output = f'  1) {self.identity} "Developer ID Application: Example"\n'
        self.assertEqual(
            signing.select_identity("Developer ID Application: Example", output), self.identity
        )
        self.assertEqual(signing.select_identity(self.identity.lower(), output), self.identity)
        other_identity = hashlib.sha1(b"another synthetic certificate").hexdigest().upper()
        other_output = f'  2) {other_identity} "Developer ID Application: Example"\n'
        for requested, listing in (
            ("Example", output),
            ("Developer ID Application: Example", output + other_output),
        ):
            with self.assertRaises(signing.SigningError):
                signing.select_identity(requested, listing)
        self.assertEqual(
            signing.select_identity(self.identity, output + other_output), self.identity
        )

    def test_repeated_keychain_entries_for_one_certificate_are_not_ambiguous(self):
        output = (
            f'  1) {self.identity} "Developer ID Application: Example"\n'
            f'  2) {self.identity.lower()} "Developer ID Application: Example"\n'
        )
        for requested in (self.identity, self.identity.lower(), "Developer ID Application: Example"):
            with self.subTest(requested=requested):
                self.assertEqual(signing.select_identity(requested, output), self.identity)

    def test_powermate_json_ignores_notarization_keys_and_resolves_profile(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "secrets.json"
            path.write_text(signing.json.dumps({
                "developer_id_cert": "Developer ID Application: Example",
                "team_id": self.team,
                "fskit_profile": "MacFloppyFS.provisionprofile",
                "apple_id": "unused-placeholder",
                "app_specific_password": "unused-placeholder",
            }))
            identity, team, profile = signing.configuration(str(path), {})
            self.assertEqual(identity, "Developer ID Application: Example")
            self.assertEqual(team, self.team)
            self.assertEqual(profile, (Path(temporary) / "MacFloppyFS.provisionprofile").resolve())
            override = signing.configuration(str(path), {
                "SIGN_IDENTITY": self.identity,
                "FSKIT_PROFILE": str(Path(temporary) / "override.provisionprofile"),
            })
            self.assertEqual(override[0], self.identity)
            self.assertEqual(override[2].name, "override.provisionprofile")

    def test_missing_invalid_and_ad_hoc_configuration_fails_without_values(self):
        for environment in (
            {},
            {"SIGN_IDENTITY": "-", "SIGN_TEAM_ID": self.team, "FSKIT_PROFILE": "x"},
            {"SIGN_IDENTITY": "PRIVATE-PLACEHOLDER", "SIGN_TEAM_ID": "bad",
             "FSKIT_PROFILE": "x"},
        ):
            with self.subTest(environment=environment):
                with self.assertRaises(signing.SigningError) as raised:
                    signing.configuration(None, environment)
                self.assertNotIn("PRIVATE-PLACEHOLDER", str(raised.exception))

    def test_codesign_failure_reports_stage_reason_and_no_local_identity_data(self):
        private_text = "PRIVATE-IDENTITY /private/local/config APP-PASSWORD-PLACEHOLDER"
        result = SimpleNamespace(
            returncode=1, stdout=b"PRIVATE-STDOUT",
            stderr=f"{private_text}: errSecInternalComponent\n".encode(),
        )
        output = io.StringIO()
        with patch.object(signing.subprocess, "run", return_value=result), redirect_stdout(output):
            with self.assertRaises(signing.SigningError) as raised:
                signing.run("/usr/bin/codesign", "--sign", "PRIVATE-HASH",
                            "/private/local/MacFloppyFS.appex")
        message = str(raised.exception)
        self.assertIn("Signing FSKit extension failed (exit 1)", message)
        self.assertIn("errSecInternalComponent", message)
        self.assertIn("does not distinguish", message)
        self.assertEqual(output.getvalue(), "Signing FSKit extension...\n")
        for private_value in private_text.split() + ["PRIVATE-STDOUT", "PRIVATE-HASH"]:
            self.assertNotIn(private_value, message + output.getvalue())

    def test_codesign_diagnostics_distinguish_actionable_failures(self):
        cases = (
            (b"User interaction is not allowed.", "login keychain"),
            (b"unable to build chain to self-signed root", "issuer chain"),
            (b"CSSMERR_TP_CERT_EXPIRED", "expired certificate"),
            (b"no identity found", "corresponding private key"),
            (b"The timestamp service is not available.", "timestamp service"),
            (b"resource fork, Finder information, or similar detritus not allowed",
             "not the source floppy image"),
            (b"bundle format unrecognized, invalid, or unsuitable", "Info.plist"),
            (b"a sealed resource is missing or invalid", "nested signing"),
        )
        for stderr, expected in cases:
            with self.subTest(stderr=stderr):
                self.assertIn(expected, signing.codesign_diagnostic(stderr))
        combined = signing.codesign_diagnostic(
            b"unable to build chain to self-signed root\nerrSecInternalComponent\n"
        )
        self.assertIn("issuer chain", combined)
        self.assertIn("errSecInternalComponent", combined)

    def test_unknown_and_non_codesign_errors_do_not_echo_tool_output(self):
        private_value = b"PRIVATE-UNKNOWN-DIAGNOSTIC"
        for tool, arguments, context in (
            ("/usr/bin/codesign", ("--verify", "MacFloppy.app"), "Verifying containing app"),
            ("/usr/bin/codesign",
             ("-d", "--extract-certificates=/private/local/certificate", "MacFloppyFS.appex"),
             "Extracting signing certificate for FSKit extension"),
            ("/usr/bin/security", ("cms", "-D"), "security"),
        ):
            with self.subTest(tool=tool):
                result = SimpleNamespace(returncode=1, stdout=private_value, stderr=private_value)
                with patch.object(signing.subprocess, "run", return_value=result):
                    with self.assertRaises(signing.SigningError) as raised:
                        signing.run(tool, *arguments)
                message = str(raised.exception)
                self.assertIn(context, message)
                self.assertNotIn(private_value.decode(), message)
                self.assertNotIn("/private/local", message)
                if tool.endswith("codesign"):
                    self.assertIn("raw stderr was withheld", message)

    def test_verification_rejects_wrong_team_certificate_and_entitlements(self):
        expected = self.entitlements()
        for mismatch in (None, "team", "certificate", "entitlements", "adhoc"):
            with self.subTest(mismatch=mismatch), tempfile.TemporaryDirectory() as temporary:
                def fake_run(*command):
                    if "--verbose=4" in command:
                        team = "OTHERTEAM1" if mismatch == "team" else self.team
                        details = f"TeamIdentifier={team}\n"
                        if mismatch == "adhoc":
                            details += "Signature=adhoc\n"
                        return SimpleNamespace(stdout=b"", stderr=details.encode())
                    extraction = next(
                        (argument for argument in command
                         if argument.startswith("--extract-certificates=")), None
                    )
                    if extraction:
                        self.assertEqual(len(command), 4)
                        self.assertEqual(command[1], "-d")
                        certificate = b"wrong" if mismatch == "certificate" else self.certificate
                        Path(extraction.split("=", 1)[1] + "0").write_bytes(certificate)
                    if "--entitlements" in command:
                        actual = {} if mismatch == "entitlements" else expected
                        return SimpleNamespace(stdout=signing.plistlib.dumps(actual), stderr=b"")
                    return SimpleNamespace(stdout=b"", stderr=b"")

                with patch.object(signing, "run", side_effect=fake_run):
                    if mismatch is None:
                        signing.verify(Path("Synthetic.appex"), self.identity, self.team,
                                       Path(temporary), expected)
                    else:
                        with self.assertRaises(signing.SigningError):
                            signing.verify(Path("Synthetic.appex"), self.identity, self.team,
                                           Path(temporary), expected)

    def test_nested_signing_embeds_profile_and_signs_inside_out(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary) / "MacFloppy.app"
            extension = app / "Contents/Extensions/MacFloppyFS.appex"
            for bundle, bundle_id in ((app, signing.APP_ID), (extension, signing.EXT_ID)):
                (bundle / "Contents").mkdir(parents=True)
                (bundle / "Contents/Info.plist").write_bytes(
                    signing.plistlib.dumps({"CFBundleIdentifier": bundle_id})
                )
            profile_bytes = b"synthetic profile"
            with patch.object(signing, "run") as runner, patch.object(signing, "verify") as verifier:
                signing.sign(app, (self.identity, self.team, profile_bytes, self.entitlements()))
                targets = [call.args[-1] for call in runner.call_args_list if "--sign" in call.args]
                self.assertEqual(targets, [
                    str(app / "Contents/MacOS/macfloppy"), str(extension), str(app),
                ])
                self.assertTrue(all(
                    "--timestamp" in call.args and "runtime" in call.args
                    for call in runner.call_args_list if "--sign" in call.args
                ))
                self.assertEqual(verifier.call_count, 3)
            self.assertEqual(
                (extension / "Contents/embedded.provisionprofile").read_bytes(), profile_bytes
            )


if __name__ == "__main__":
    unittest.main()
