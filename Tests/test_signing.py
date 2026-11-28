from contextlib import redirect_stdout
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

    def test_configuration_needs_no_profile_and_ignores_other_keys(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "secrets.json"
            path.write_text(signing.json.dumps({
                "developer_id_cert": "Developer ID Application: Example",
                "team_id": self.team,
                "fskit_profile": "old-unused-profile.provisionprofile",
                "apple_id": "unused-placeholder",
                "app_specific_password": "unused-placeholder",
            }))
            identity, team = signing.configuration(str(path), {})
            self.assertEqual(identity, "Developer ID Application: Example")
            self.assertEqual(team, self.team)
            override = signing.configuration(str(path), {
                "SIGN_IDENTITY": self.identity,
                "SIGN_TEAM_ID": "OTHERTEAM1",
            })
            self.assertEqual(override[0], self.identity)
            self.assertEqual(override[1], "OTHERTEAM1")
            path.write_text(signing.json.dumps({
                "developer_id_cert": "Developer ID Application: Example",
                "team_id": self.team,
            }))
            self.assertEqual(signing.configuration(str(path), {}), (identity, team))

    def test_missing_invalid_and_ad_hoc_configuration_fails_without_values(self):
        for environment in (
            {},
            {"SIGN_IDENTITY": "-", "SIGN_TEAM_ID": self.team},
            {"SIGN_IDENTITY": "PRIVATE-PLACEHOLDER", "SIGN_TEAM_ID": "bad"},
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
                            "/private/local/MacFloppy.app")
        message = str(raised.exception)
        self.assertIn("Signing containing app failed (exit 1)", message)
        self.assertIn("errSecInternalComponent", message)
        self.assertIn("does not distinguish", message)
        self.assertEqual(output.getvalue(), "Signing containing app...\n")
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
             ("-d", "--extract-certificates=/private/local/certificate", "MacFloppy.app"),
             "Extracting signing certificate for containing app"),
            ("/usr/bin/security", ("find-identity",), "security"),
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

    def test_verification_rejects_wrong_team_certificate_and_adhoc(self):
        for mismatch in (None, "team", "certificate", "adhoc"):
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
                    return SimpleNamespace(stdout=b"", stderr=b"")

                with patch.object(signing, "run", side_effect=fake_run):
                    if mismatch is None:
                        signing.verify(Path("Synthetic.app"), self.identity, self.team,
                                       Path(temporary))
                    else:
                        with self.assertRaises(signing.SigningError):
                            signing.verify(Path("Synthetic.app"), self.identity, self.team,
                                           Path(temporary))

    def test_nested_signing_signs_cli_and_helper_before_app(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary) / "MacFloppy.app"
            (app / "Contents").mkdir(parents=True)
            (app / "Contents/Info.plist").write_bytes(
                signing.plistlib.dumps({"CFBundleIdentifier": signing.APP_ID})
            )
            with patch.object(signing, "run") as runner, patch.object(signing, "verify") as verifier:
                signing.sign(app, (self.identity, self.team))
                targets = [call.args[-1] for call in runner.call_args_list if "--sign" in call.args]
                self.assertEqual(targets, [
                    str(app / "Contents/MacOS/macfloppy"),
                    str(app / "Contents/Library/HelperTools/MacFloppyDeviceHelper"),
                    str(app),
                ])
                self.assertTrue(all(
                    "--timestamp" in call.args and "runtime" in call.args
                    for call in runner.call_args_list if "--sign" in call.args
                ))
                self.assertEqual(verifier.call_count, 3)
                helper_sign = next(call for call in runner.call_args_list
                                   if "--sign" in call.args and call.args[-1].endswith("MacFloppyDeviceHelper"))
                self.assertIn("--identifier", helper_sign.args)
                self.assertIn(signing.APP_ID + ".device-helper", helper_sign.args)


if __name__ == "__main__":
    unittest.main()
