#!/usr/bin/env python3
"""Sign the assembled app without using notarization credentials."""

import argparse
import datetime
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
EXT_ID = APP_ID + ".filesystem"
FSKIT = "com.apple.developer.fskit.fsmodule"


class SigningError(Exception):
    pass


def codesign_context(command):
    target = Path(command[-1]).name
    product = (
        "embedded CLI" if target == "macfloppy"
        else "FSKit extension" if target.endswith(".appex")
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
            "check your local identity/profile and Keychain access"
        )
    return result


def configuration(config_path, environment):
    values = {}
    base = ROOT
    if config_path:
        path = Path(config_path).expanduser().resolve()
        try:
            values = json.loads(path.read_text())
        except (OSError, ValueError) as error:
            raise SigningError("Cannot read a valid signing JSON file") from error
        if not isinstance(values, dict):
            raise SigningError("Signing JSON must be an object")
        base = path.parent
    identity = environment.get("SIGN_IDENTITY") or values.get("developer_id_cert")
    team = environment.get("SIGN_TEAM_ID") or values.get("team_id")
    profile = environment.get("FSKIT_PROFILE") or values.get("fskit_profile")
    if not all(isinstance(value, str) and value.strip() for value in (identity, team, profile)):
        raise SigningError(
            "Developer signing requires developer_id_cert, team_id and fskit_profile "
            "(or SIGN_IDENTITY, SIGN_TEAM_ID and FSKIT_PROFILE)"
        )
    if identity == "-" or not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise SigningError("A real signing identity and ten-character team ID are required")
    profile_path = Path(profile).expanduser()
    if not profile_path.is_absolute():
        # Environment paths follow the invoking directory; JSON paths follow its file.
        profile_path = (Path.cwd() if environment.get("FSKIT_PROFILE") else base) / profile_path
    return identity, team, profile_path.resolve()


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


def profile_entitlements(profile, team, identity, now=None):
    now = now or datetime.datetime.now(datetime.timezone.utc)
    expiry = profile.get("ExpirationDate")
    if not isinstance(expiry, datetime.datetime):
        raise SigningError("Profile has no valid expiration date")
    if expiry.tzinfo is None:
        expiry = expiry.replace(tzinfo=datetime.timezone.utc)
    if expiry <= now:
        raise SigningError("FSKit provisioning profile has expired")
    if team not in profile.get("TeamIdentifier", []) or "OSX" not in profile.get("Platform", []):
        raise SigningError("Profile must authorize the selected team on macOS")
    authorized = profile.get("Entitlements")
    if not isinstance(authorized, dict) or authorized.get(FSKIT) is not True:
        raise SigningError("Profile does not authorize the FSKit filesystem entitlement")
    if authorized.get("com.apple.developer.team-identifier") != team:
        raise SigningError("Profile entitlement team does not match the configured team")
    app_keys = [
        key for key in ("com.apple.application-identifier", "application-identifier")
        if key in authorized
    ]
    prefixes = profile.get("ApplicationIdentifierPrefix", [])
    if not app_keys or not prefixes or any(
        authorized[key] not in [prefix + "." + EXT_ID for prefix in prefixes]
        for key in app_keys
    ):
        raise SigningError("Profile must explicitly authorize MacFloppy's extension bundle ID")
    certificates = profile.get("DeveloperCertificates", [])
    if not any(
        isinstance(cert, bytes) and hashlib.sha1(cert).hexdigest().upper() == identity
        for cert in certificates
    ):
        raise SigningError("Selected signing certificate is not included in the profile")
    entitlements = {
        "com.apple.security.app-sandbox": True,
        FSKIT: True,
        "com.apple.developer.team-identifier": team,
    }
    entitlements.update({key: authorized[key] for key in app_keys})
    return entitlements


def preflight(config_path):
    requested, team, profile_path = configuration(config_path, os.environ)
    identities = run("/usr/bin/security", "find-identity", "-v", "-p", "codesigning")
    identity = select_identity(requested, identities.stdout.decode())
    try:
        profile_bytes = profile_path.read_bytes()
        decoded = run("/usr/bin/security", "cms", "-D", "-i", str(profile_path))
        profile = plistlib.loads(decoded.stdout)
        if not isinstance(profile, dict):
            raise ValueError("not a dictionary")
        entitlements = profile_entitlements(profile, team, identity)
    except (OSError, ValueError, TypeError, KeyError, plistlib.InvalidFileException) as error:
        raise SigningError("Cannot decode or validate the FSKit provisioning profile") from error
    return identity, team, profile_bytes, entitlements


def verify(target, identity, team, directory, expected_entitlements=None):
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
    if expected_entitlements is not None:
        result = run("/usr/bin/codesign", "-d", "--entitlements", ":-", str(target))
        actual = plistlib.loads(result.stdout)
        if actual != expected_entitlements:
            raise SigningError("Signed extension entitlements differ from the validated entitlements")


def sign(app, inputs):
    identity, team, profile_bytes, entitlements = inputs
    extension = app / "Contents/Extensions/MacFloppyFS.appex"
    for bundle, expected_id in ((app, APP_ID), (extension, EXT_ID)):
        info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
        if info.get("CFBundleIdentifier") != expected_id:
            raise SigningError("Packaged bundle ID differs from the provisioning configuration")
    profile = extension / "Contents/embedded.provisionprofile"
    if profile.is_symlink():
        raise SigningError("Refusing a symlinked embedded provisioning profile")
    profile.write_bytes(profile_bytes)
    with tempfile.TemporaryDirectory(prefix="macfloppy-sign-") as temporary:
        directory = Path(temporary)
        entitlement_file = directory / "entitlements.plist"
        entitlement_file.write_bytes(plistlib.dumps(entitlements))
        flags = ("--force", "--sign", identity, "--options", "runtime", "--timestamp")
        cli = app / "Contents/MacOS/macfloppy"
        run("/usr/bin/codesign", *flags, str(cli))
        run("/usr/bin/codesign", *flags, "--entitlements", str(entitlement_file), str(extension))
        run("/usr/bin/codesign", *flags, str(app))
        print("Verifying nested developer signatures...", flush=True)
        verify(cli, identity, team, directory)
        verify(extension, identity, team, directory, entitlements)
        verify(app, identity, team, directory)
        run("/usr/bin/codesign", "--verify", "--deep", "--strict", str(app))
        if profile.read_bytes() != profile_bytes:
            raise SigningError("Embedded provisioning profile changed during signing")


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
            print("Developer identity and FSKit provisioning inputs are consistent.")
        else:
            sign(args.app, inputs)
            print("Developer signatures, team, certificate, entitlements and embedded profile verified.")
            print("Static checks do not establish macOS launch authorization; test the extension locally.")
    except (SigningError, OSError, ValueError, TypeError) as error:
        message = str(error) if isinstance(error, SigningError) else "Invalid signing input or product"
        print(f"Signing error: {message}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
