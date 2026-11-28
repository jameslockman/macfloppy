#!/usr/bin/env python3
"""Sign the assembled app without using notarization credentials."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parent.parent
APP_ID = "com.jameslockman.MacFloppy"


class SigningError(Exception):
    pass


def codesign_context(command):
    target = Path(command[-1]).name
    product = (
        "embedded CLI" if target == "macfloppy"
        else "physical device helper" if target == "MacFloppyDeviceHelper"
        else "containing app"
    )
    if any(argument.startswith("--extract-certificates") for argument in command):
        action = "Extracting signing certificate for"
    else:
        action = "Signing" if "--sign" in command else "Inspecting" if "-d" in command else "Verifying"
    return f"{action} {product}"


def codesign_diagnostic(stderr):
    text = stderr.decode(errors="replace").casefold()
    # Emit known reasons only; raw diagnostics can include identity names and paths.
    reasons = (
        (("errsecinteractionnotallowed", "user interaction is not allowed"),
         "Keychain interaction was not allowed; check that your login keychain is unlocked "
         "and handle any signing-access prompt locally"),
        (("errsecinternalcomponent",),
         "codesign reported errSecInternalComponent; inspect certificate trust and private-key "
         "access in Keychain Access (the code alone does not distinguish these causes)"),
        (("unable to build chain to self-signed root", "cssmerr_tp_not_trusted"),
         "codesign could not establish certificate trust; check the signing certificate's "
         "issuer chain and Apple intermediate certificates"),
        (("cssmerr_tp_cert_expired", "errseccertificateexpired", "certificate has expired"),
         "codesign reported an expired certificate; check the selected certificate and its chain"),
        (("no identity found", "the specified item could not be found in the keychain"),
         "codesign could not locate the signing identity or its key; check that the selected "
         "certificate has its corresponding private key in the accessible keychain"),
        (("timestamp service is not available", "a timestamp was expected but was not found"),
         "codesign could not obtain the required secure timestamp; check connectivity to "
         "Apple's timestamp service without disabling timestamp verification"),
        (("resource fork, finder information, or similar detritus not allowed",),
         "codesign rejected resource-fork/Finder metadata in the assembled app; inspect the "
         "build output's extended attributes, not the source floppy image"),
        (("bundle format unrecognized, invalid, or unsuitable",),
         "codesign rejected the bundle format; check the assembled bundle layout and Info.plist"),
        (("a sealed resource is missing or invalid", "code object is not signed at all"),
         "codesign found an unsigned object or invalid sealed resource; check nested signing "
         "order and whether the app changed after signing"),
    )
    messages = [message for patterns, message in reasons if any(pattern in text for pattern in patterns)]
    return "; ".join(messages) if messages else (
        "Unrecognized codesign diagnostic; raw stderr was withheld to protect local signing data. "
        "The failing step must be inspected locally"
    )


def run(*command):
    tool = Path(command[0]).name
    context = codesign_context(command) if tool == "codesign" else tool
    if tool == "codesign" and "--sign" in command:
        print(f"{context}...", flush=True)
    try:
        result = subprocess.run(command, capture_output=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise SigningError(f"{context} could not complete") from error
    if result.returncode:
        if tool == "codesign":
            raise SigningError(
                f"{context} failed (exit {result.returncode}): {codesign_diagnostic(result.stderr)}"
            )
        # Tool output and arguments can contain local configuration or identity data.
        raise SigningError(
            f"{tool} failed (exit {result.returncode}); "
            "check your local identity and Keychain access"
        )
    return result


def configuration(config_path, environment):
    values = {}
    if config_path:
        path = Path(config_path).expanduser().resolve()
        try:
            values = json.loads(path.read_text())
        except (OSError, ValueError) as error:
            raise SigningError("Cannot read a valid signing JSON file") from error
        if not isinstance(values, dict):
            raise SigningError("Signing JSON must be an object")
    identity = environment.get("SIGN_IDENTITY") or values.get("developer_id_cert")
    team = environment.get("SIGN_TEAM_ID") or values.get("team_id")
    if not all(isinstance(value, str) and value.strip() for value in (identity, team)):
        raise SigningError(
            "Developer signing requires developer_id_cert and team_id "
            "(or SIGN_IDENTITY and SIGN_TEAM_ID)"
        )
    if identity == "-" or not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise SigningError("A real signing identity and ten-character team ID are required")
    return identity, team


def select_identity(requested, output):
    identities = re.findall(r'^\s*\d+\)\s+([A-Fa-f0-9]{40})\s+"([^"\n]+)"', output, re.M)
    matches = {
        digest.upper() for digest, name in identities
        if requested == name or requested.upper() == digest.upper()
    }
    if not matches:
        raise SigningError(
            "No matching code-signing identity; use its exact name or 40-character SHA-1. "
            "SIGN_IDENTITY overrides developer_id_cert in JSON"
        )
    if len(matches) != 1:
        raise SigningError(
            "Multiple distinct signing certificates match this name; select a 40-character SHA-1"
        )
    return next(iter(matches))


def preflight(config_path):
    requested, team = configuration(config_path, os.environ)
    identities = run("/usr/bin/security", "find-identity", "-v", "-p", "codesigning")
    identity = select_identity(requested, identities.stdout.decode())
    return identity, team


def verify(target, identity, team, directory):
    run("/usr/bin/codesign", "--verify", "--strict", str(target))
    metadata = run("/usr/bin/codesign", "-d", "--verbose=4", str(target))
    details = (metadata.stdout + metadata.stderr).decode()
    if "Signature=adhoc" in details or f"TeamIdentifier={team}" not in details.splitlines():
        raise SigningError("Signed product has an ad-hoc or mismatched team signature")
    prefix = directory / "certificate"
    run("/usr/bin/codesign", "-d", f"--extract-certificates={prefix}", str(target))
    certificate = Path(str(prefix) + "0")
    if hashlib.sha1(certificate.read_bytes()).hexdigest().upper() != identity:
        raise SigningError("Signed product does not use the selected certificate")
def sign(app, inputs):
    identity, team = inputs
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != APP_ID:
        raise SigningError("Packaged bundle ID differs from the expected app ID")
    with tempfile.TemporaryDirectory(prefix="macfloppy-sign-") as temporary:
        directory = Path(temporary)
        flags = ("--force", "--sign", identity, "--options", "runtime", "--timestamp")
        cli = app / "Contents/MacOS/macfloppy"
        helper = app / "Contents/Library/HelperTools/MacFloppyDeviceHelper"
        run("/usr/bin/codesign", *flags, str(cli))
        run("/usr/bin/codesign", *flags, "--identifier", APP_ID + ".device-helper", str(helper))
        run("/usr/bin/codesign", *flags, str(app))
        print("Verifying nested developer signatures...", flush=True)
        verify(cli, identity, team, directory)
        verify(helper, identity, team, directory)
        verify(app, identity, team, directory)
        run("/usr/bin/codesign", "--verify", "--deep", "--strict", str(app))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", default=os.environ.get("SIGNING_CONFIG"))
    parser.add_argument("--check", action="store_true", help="Validate without signing")
    parser.add_argument("--app", type=Path, default=ROOT / ".build/release/MacFloppy.app")
    args = parser.parse_args()
    if args.config is None:
        args.config = next(
            (str(ROOT / name) for name in ("signing-details.json", "secrets.json")
             if (ROOT / name).is_file()), None
        )
    try:
        inputs = preflight(args.config)
        if args.check:
            print("Developer signing identity selected.")
        else:
            sign(args.app, inputs)
            print("Developer signatures, team and certificate verified.")
    except (SigningError, OSError, ValueError, TypeError) as error:
        message = str(error) if isinstance(error, SigningError) else "Invalid signing input or product"
        print(f"Signing error: {message}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
