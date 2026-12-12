#!/usr/bin/env python3
"""Release checks for the native Reef app (Python standard library only; run with `python3 -I`).

Subcommands, each failing (exit 1) with every problem it found:

  project   the Xcode project's Release build settings (`xcodebuild -showBuildSettings -json`), the source
            Info.plist and the absence of package managers: locked identity, Swift 6 strict, optimized Release
            without DEBUG or testability, exact-IP ATS exception, background audio only.
  app       a built Reef.app: the same identity and plist rules on the processed Info.plist, no test bundles,
            debug dylibs or fixture code, and whether it is signed (`--require-unsigned` makes a signature fail).
  build-log the xcodebuild log of a Release build: the app module compiled with -O, without -Onone or DEBUG.
  manifest  writes the release manifest (JSON) for an archive directory.
  profile   reads a decoded provisioning profile (`security cms -D`): team, app id, development entitlement,
            actual creation/expiration dates, devices and that it holds the existing identity's certificate;
            fails when expired or for another team, app or certificate. Prints `UUID=<uuid>` for scripts.
  export-options  writes ExportOptions.plist from the template with the existing profile's UUID filled in.
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
import plistlib
import re
import shlex
import sys
from pathlib import Path

# The owner's existing Apple Development identity (SHA-1 of its certificate); never replaced. Its subject
# OU=73ZXCGB2HV is the team; the "(JUGT636994)" suffix in its common name is not a team ID.
SIGNING_IDENTITY_SHA1 = "4D2B26B4F98FB2A974080181572E3199DD595587"
IDENTITY = {
    "PRODUCT_NAME": "Reef",
    "PRODUCT_BUNDLE_IDENTIFIER": "com.dreamingofu.reef",
    "MARKETING_VERSION": "1.0.0",
    "CURRENT_PROJECT_VERSION": "1",
    "DEVELOPMENT_TEAM": "73ZXCGB2HV",
    "IPHONEOS_DEPLOYMENT_TARGET": "26.0",
    "TARGETED_DEVICE_FAMILY": "1",
    "SWIFT_VERSION": "6.0",
    "SWIFT_STRICT_CONCURRENCY": "complete",
    "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES",
    "INFOPLIST_FILE": "Config/Reef-Info.plist",
    "INFOPLIST_KEY_CFBundleDisplayName": "Reef",
}
RELEASE = {
    "ENABLE_TESTABILITY": "NO",
    "SWIFT_COMPILATION_MODE": "wholemodule",
    "ENABLE_DEBUG_DYLIB": "NO",
}
# Unset means Xcode's default for the setting, which is -O.
OPTIMIZATION_LEVELS = {None, "-O", "-Osize"}
ATS = {"NSExceptionDomains": {"100.78.71.110": {"NSExceptionAllowsInsecureHTTPLoads": True}}}
BACKGROUND_MODES = ["audio"]
PACKAGE_FILES = ("Package.swift", "Package.resolved", "Podfile", "Podfile.lock", "Cartfile", "Cartfile.resolved")
# Strings only the DEBUG fixture code carries (type names and canned fixture data).
FIXTURE_MARKERS = (b"FixtureServer", b"FixtureTransport", b"SimulatedMediaEngine", b"Fixture Tide",
                   b"reef-uitest-sessions", b"uitest-fixtures")


class Problems:
    def __init__(self, what: str):
        self.what = what
        self.items: list[str] = []

    def expect(self, condition: bool, message: str) -> None:
        if not condition:
            self.items.append(message)

    def finish(self) -> int:
        if self.items:
            for item in self.items:
                print(f"FAIL {self.what}: {item}", file=sys.stderr)
            return 1
        print(f"OK {self.what}")
        return 0


def load_plist(path: Path) -> dict:
    with path.open("rb") as handle:
        value = plistlib.load(handle)
    if not isinstance(value, dict):
        raise ValueError(f"{path} is not a dictionary plist")
    return value


def check_plist_policy(plist: dict, problems: Problems, where: str) -> None:
    problems.expect(plist.get("NSAppTransportSecurity") == ATS,
                    f"{where}: NSAppTransportSecurity must be exactly {ATS!r}, "
                    f"found {plist.get('NSAppTransportSecurity')!r}")
    problems.expect(plist.get("UIBackgroundModes") == BACKGROUND_MODES,
                    f"{where}: UIBackgroundModes must be exactly {BACKGROUND_MODES!r}, "
                    f"found {plist.get('UIBackgroundModes')!r}")


def command_project(args: argparse.Namespace) -> int:
    problems = Problems("project")
    entries = json.loads(Path(args.settings_json).read_text())
    apps = [entry for entry in entries if entry.get("target") == "Reef"]
    problems.expect(len(apps) == 1, f"expected one Reef target in the settings, found {len(apps)}")
    if len(apps) == 1:
        settings = apps[0].get("buildSettings", {})
        for key, wanted in {**IDENTITY, **RELEASE}.items():
            problems.expect(settings.get(key) == wanted, f"{key} must be {wanted!r}, found {settings.get(key)!r}")
        problems.expect(settings.get("CONFIGURATION") == "Release",
                        f"settings must be for Release, found {settings.get('CONFIGURATION')!r}")
        level = settings.get("SWIFT_OPTIMIZATION_LEVEL")
        problems.expect(level in OPTIMIZATION_LEVELS, f"SWIFT_OPTIMIZATION_LEVEL must optimize, found {level!r}")
        conditions = (settings.get("SWIFT_ACTIVE_COMPILATION_CONDITIONS") or "").split()
        problems.expect("DEBUG" not in conditions, "SWIFT_ACTIVE_COMPILATION_CONDITIONS must not define DEBUG")
        flags = settings.get("OTHER_SWIFT_FLAGS") or ""
        problems.expect("-Onone" not in flags and "DEBUG" not in flags,
                        f"OTHER_SWIFT_FLAGS must not disable optimization or define DEBUG: {flags!r}")
    ios_dir = Path(args.ios_dir)
    check_plist_policy(load_plist(ios_dir / IDENTITY["INFOPLIST_FILE"]), problems, "source Info.plist")
    pbxproj = (ios_dir / "Reef.xcodeproj" / "project.pbxproj").read_text()
    problems.expect("XCRemoteSwiftPackageReference" not in pbxproj and "XCLocalSwiftPackageReference" not in pbxproj,
                    "the project must not reference Swift packages")
    found = sorted(str(path.relative_to(ios_dir)) for name in PACKAGE_FILES for path in ios_dir.rglob(name))
    problems.expect(not found, f"no package manager files allowed: {found}")
    return problems.finish()


def command_app(args: argparse.Namespace) -> int:
    problems = Problems("app")
    app = Path(args.app)
    if not (app / "Info.plist").is_file():
        print(f"FAIL app: {app} has no Info.plist", file=sys.stderr)
        return 1
    info = load_plist(app / "Info.plist")
    expected = {
        "CFBundleIdentifier": IDENTITY["PRODUCT_BUNDLE_IDENTIFIER"],
        "CFBundleShortVersionString": IDENTITY["MARKETING_VERSION"],
        "CFBundleVersion": IDENTITY["CURRENT_PROJECT_VERSION"],
        "CFBundleDisplayName": "Reef",
        "CFBundleExecutable": "Reef",
        "MinimumOSVersion": IDENTITY["IPHONEOS_DEPLOYMENT_TARGET"],
        "UIDeviceFamily": [1],
    }
    for key, wanted in expected.items():
        problems.expect(info.get(key) == wanted, f"{key} must be {wanted!r}, found {info.get(key)!r}")
    problems.expect(info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"],
                    f"must be a device build, found {info.get('CFBundleSupportedPlatforms')!r}")
    check_plist_policy(info, problems, "built Info.plist")
    executable = app / "Reef"
    problems.expect(executable.is_file(), "the Reef executable is missing")
    if executable.is_file():
        data = executable.read_bytes()
        present = [marker.decode() for marker in FIXTURE_MARKERS if marker in data]
        problems.expect(not present, f"DEBUG fixture code is in the executable: {present}")
    plugins = sorted(path.name for path in (app / "PlugIns").glob("*")) if (app / "PlugIns").is_dir() else []
    problems.expect(not plugins, f"no plug-ins (test bundles) allowed: {plugins}")
    frameworks = sorted(path.name for path in (app / "Frameworks").glob("*")) if (app / "Frameworks").is_dir() else []
    problems.expect(not frameworks, f"no embedded frameworks allowed (Apple frameworks only): {frameworks}")
    for name in ("Reef.debug.dylib", "__preview.dylib"):
        problems.expect(not (app / name).exists(), f"{name} must not be in a Release app")
    signed = (app / "_CodeSignature").exists()
    if args.require_unsigned:
        problems.expect(not signed, "the app is signed; this build must be unsigned (CODE_SIGNING_ALLOWED=NO)")
        problems.expect(not (app / "embedded.mobileprovision").exists(), "an unsigned build carries no profile")
    print(f"INFO app: {'signed' if signed else 'unsigned'}")
    return problems.finish()


def command_build_log(args: argparse.Namespace) -> int:
    problems = Problems("build-log")
    text = Path(args.log).read_text(errors="replace")
    invocations = []
    for line in text.splitlines():
        if "swiftc" not in line or "-module-name Reef " not in line:
            continue
        try:
            invocations.append(shlex.split(line.strip()))
        except ValueError:
            invocations.append(line.split())
    problems.expect(bool(invocations), "no swiftc invocation for module Reef found (was it a clean build?)")
    for words in invocations:
        problems.expect("-O" in words or "-Osize" in words, "Reef compiled without -O/-Osize")
        problems.expect("-Onone" not in words, "Reef compiled with -Onone")
        defines = [word[2:] for word in words if word.startswith("-D") and len(word) > 2]
        defines += [words[index + 1] for index, word in enumerate(words[:-1]) if word == "-D"]
        problems.expect("DEBUG" not in defines, "Reef compiled with DEBUG defined (-DDEBUG or -D DEBUG)")
        problems.expect("-enable-testing" not in words, "Reef compiled with -enable-testing")
        problems.expect("-warnings-as-errors" in words, "Reef compiled without -warnings-as-errors")
        problems.expect("-swift-version" in words and words[words.index("-swift-version") + 1] == "6",
                        "Reef not compiled in Swift 6 language mode")
    problems.expect("BUILD FAILED" not in text and "ARCHIVE FAILED" not in text, "the log reports a failure")
    problems.expect("** ARCHIVE SUCCEEDED **" in text or "** BUILD SUCCEEDED **" in text, "no success line")
    print(f"INFO build-log: {len(invocations)} Reef swiftc invocation(s)")
    return problems.finish()


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def utc(value: datetime.datetime) -> datetime.datetime:
    return value if value.tzinfo else value.replace(tzinfo=datetime.timezone.utc)


def plist_json(value: object) -> object:
    """A plist value as JSON: dates as ISO 8601 UTC."""
    if isinstance(value, datetime.datetime):
        return utc(value).strftime("%Y-%m-%dT%H:%M:%SZ")
    return value


def command_manifest(args: argparse.Namespace) -> int:
    out = Path(args.out_dir)
    app = out / "Reef.xcarchive" / "Products" / "Applications" / "Reef.app"
    info = load_plist(app / "Info.plist")
    archive_info = load_plist(out / "Reef.xcarchive" / "Info.plist")
    artifacts = sorted(path for path in out.iterdir() if path.is_file() and path.name not in ("manifest.json", "SHA256SUMS"))
    manifest = {
        "app": "Reef",
        "bundle_id": info.get("CFBundleIdentifier"),
        "version": info.get("CFBundleShortVersionString"),
        "build": info.get("CFBundleVersion"),
        "team": IDENTITY["DEVELOPMENT_TEAM"],
        "minimum_os": info.get("MinimumOSVersion"),
        "configuration": "Release",
        "signing": "UNSIGNED (CODE_SIGNING_ALLOWED=NO). Not an installable IPA; no provisioning profile, so no "
                   "profile expiration exists. The existing account is signed in; development signing is a "
                   "separate manual step (export-development.sh with an installed Reef development profile).",
        "ready": False,
        "source": {
            "commit": args.source_commit,
            "branch": args.branch,
            "ios_tree_clean": True,
        },
        "toolchain": {
            "xcode": args.xcode,
            "ios_sdk": args.sdk,
            "swift": args.swift,
            "archive_info": {key: plist_json(archive_info.get(key))
                             for key in ("CreationDate", "SchemeName", "ArchiveVersion")},
        },
        "command": args.command_line,
        "created_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "artifacts": [{"file": path.name, "bytes": path.stat().st_size, "sha256": sha256(path)} for path in artifacts],
        "app_executable_sha256": sha256(app / "Reef"),
        "evidence": [os.path.abspath(path) for path in args.evidence],
        "gates_open": [
            "Signed development archive/IPA: separate manual development signing required (team 73ZXCGB2HV, "
            "existing identity, Reef development profile).",
            "Physical iPhone connected; install/launch/real playback and "
            "physical gates pending a signed delivery.",
        ],
    }
    (out / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"OK manifest: {out / 'manifest.json'}")
    return 0


def command_profile(args: argparse.Namespace) -> int:
    problems = Problems("profile")
    profile = load_plist(Path(args.decoded))
    team = (profile.get("TeamIdentifier") or [None])[0]
    entitlements = profile.get("Entitlements") or {}
    app_id = entitlements.get("application-identifier")
    devices = profile.get("ProvisionedDevices") or []
    created, expires = profile.get("CreationDate"), profile.get("ExpirationDate")
    now = datetime.datetime.now(datetime.timezone.utc)
    print(f"INFO profile: name {profile.get('Name')!r}, UUID {profile.get('UUID')}, team {team}, app id {app_id}")
    if isinstance(created, datetime.datetime) and isinstance(expires, datetime.datetime):
        left = (utc(expires) - now).total_seconds() / 86400
        print(f"INFO profile: created {utc(created).isoformat()}, EXPIRES {utc(expires).isoformat()} "
              f"({left:.1f} days from now)")
        problems.expect(utc(expires) > now, "the profile has expired")
    else:
        problems.expect(False, "the profile has no creation/expiration dates")
    print(f"INFO profile: get-task-allow {entitlements.get('get-task-allow')!r}, {len(devices)} provisioned device(s)")
    problems.expect(team == args.expect_team, f"team must be {args.expect_team}, found {team!r}")
    bundle = IDENTITY["PRODUCT_BUNDLE_IDENTIFIER"]
    problems.expect(app_id in (f"{args.expect_team}.{bundle}", f"{args.expect_team}.*"),
                    f"application-identifier must cover {bundle}, found {app_id!r}")
    problems.expect(entitlements.get("get-task-allow") is True, "not a development (debugging) profile")
    if args.expect_device:
        problems.expect(args.expect_device in devices, f"device {args.expect_device} is not provisioned")
    certificates = profile.get("DeveloperCertificates") or []
    hashes = [hashlib.sha1(certificate).hexdigest().upper() for certificate in certificates]
    problems.expect(args.expect_certificate.upper() in hashes,
                    f"the profile does not hold certificate {args.expect_certificate} (has {hashes})")
    if args.cert_dir:
        for index, certificate in enumerate(certificates):
            (Path(args.cert_dir) / f"certificate-{index}.der").write_bytes(certificate)
    status = problems.finish()
    if status == 0:
        print(f"UUID={profile.get('UUID')}")
    return status


PROFILE_PLACEHOLDER = "EXISTING_REEF_DEVELOPMENT_PROFILE_UUID"


def command_export_options(args: argparse.Namespace) -> int:
    options = load_plist(Path(args.template))
    problems = Problems("export-options")
    problems.expect(re.fullmatch(r"[0-9A-Fa-f-]{36}", args.profile_uuid) is not None,
                    f"not a profile UUID: {args.profile_uuid!r}")
    profiles = options.get("provisioningProfiles") or {}
    bundle = IDENTITY["PRODUCT_BUNDLE_IDENTIFIER"]
    problems.expect(profiles.get(bundle) == PROFILE_PLACEHOLDER, f"template must map {bundle} to the placeholder")
    problems.expect(options.get("signingStyle") == "manual", "template must sign manually")
    problems.expect(options.get("teamID") == IDENTITY["DEVELOPMENT_TEAM"],
                    f"template team must be {IDENTITY['DEVELOPMENT_TEAM']}")
    problems.expect(options.get("signingCertificate") == SIGNING_IDENTITY_SHA1,
                    "template must pin the existing identity")
    problems.expect(options.get("method") == "debugging", "template method must be debugging")
    if problems.items:
        return problems.finish()
    options["provisioningProfiles"] = {bundle: args.profile_uuid}
    with Path(args.out).open("wb") as handle:
        plistlib.dump(options, handle)
    return problems.finish()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="check", required=True)
    project = commands.add_parser("project")
    project.add_argument("--settings-json", required=True)
    project.add_argument("--ios-dir", required=True)
    app = commands.add_parser("app")
    app.add_argument("--app", required=True)
    app.add_argument("--require-unsigned", action="store_true")
    log = commands.add_parser("build-log")
    log.add_argument("--log", required=True)
    manifest = commands.add_parser("manifest")
    for name in ("--out-dir", "--source-commit", "--branch", "--xcode", "--sdk", "--swift"):
        manifest.add_argument(name, required=True)
    manifest.add_argument("--command", dest="command_line", required=True)
    manifest.add_argument("--evidence", action="append", default=[])
    profile = commands.add_parser("profile")
    profile.add_argument("--decoded", required=True)
    profile.add_argument("--expect-team", default=IDENTITY["DEVELOPMENT_TEAM"])
    profile.add_argument("--expect-device")
    profile.add_argument("--cert-dir")
    profile.add_argument("--expect-certificate", default=SIGNING_IDENTITY_SHA1)
    export_options = commands.add_parser("export-options")
    export_options.add_argument("--template", required=True)
    export_options.add_argument("--profile-uuid", required=True)
    export_options.add_argument("--out", required=True)
    args = parser.parse_args()
    if args.check == "manifest" and not re.fullmatch(r"[0-9a-f]{40}", args.source_commit):
        parser.error("--source-commit must be a full 40-character commit id")
    handler = {"project": command_project, "app": command_app, "build-log": command_build_log,
               "manifest": command_manifest, "profile": command_profile,
               "export-options": command_export_options}[args.check]
    try:
        return handler(args)
    except (OSError, ValueError, json.JSONDecodeError, plistlib.InvalidFileException) as error:
        print(f"FAIL {args.check}: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
