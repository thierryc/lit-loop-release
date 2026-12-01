#!/usr/bin/env python3
"""Prepare a Lit Loop release archive and its signed Sparkle feed for GitHub."""
import argparse
import base64
import os
import plistlib
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path
from urllib.parse import quote
from zipfile import ZipFile

REPO = "thierryc/lit-loop-release"
ACCOUNT = "studio.litsquare.LitLocalLoop"
FEED = f"https://raw.githubusercontent.com/{REPO}/HEAD/appcast.xml"
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE)


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def check_app(info, tools):
    expected_key = run(tools / "generate_keys", "--account", ACCOUNT, "-p")
    if (info.get("CFBundleIdentifier") != ACCOUNT or info.get("SUFeedURL") != FEED
            or not info.get("SURequireSignedFeed") or info.get("SUPublicEDKey") != expected_key):
        raise ValueError("The app must use Lit Loop’s update feed and signing identity.")
    build = str(info["CFBundleVersion"])
    if not build.isascii() or not build.isdigit():
        raise ValueError("Use an integer build number.")
    return build


def validate_product(app, tools, public):
    if app.name != "Lit Loop.app":
        raise ValueError("Select the release product named Lit Loop.app.")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    build = check_app(info, tools)
    run("codesign", "--verify", "--strict", "--deep", "--all-architectures", app)
    for code in [app, app / "Contents/Frameworks/Sparkle.framework", app / "Contents/Helpers/LitTranscriber.app"]:
        details = subprocess.run(["codesign", "-dv", "--verbose=4", code], check=True,
                                 capture_output=True, text=True).stderr.splitlines()
        if "TeamIdentifier=N9U29A4T8J" not in details:
            raise ValueError(f"Release code must use the Lit Loop signing team: {code.name}")
    if any(item.suffix in {".xctest", ".dSYM"} for item in app.rglob("*")):
        raise ValueError("Use a release app without test bundles or debug symbol bundles.")
    if public:
        run("xcrun", "stapler", "validate", app)
        run("spctl", "--assess", "--type", "execute", app)
        root = Path(__file__).resolve().parents[1]
        for source in [root / "LICENSE", root / "Lit Loop/ThirdPartyNotices.txt"]:
            bundled = app / "Contents/Resources" / source.name
            if not bundled.is_file() or bundled.read_bytes() != source.read_bytes():
                raise ValueError(f"Public release needs the current {source.name} in its resources.")
    return build


def pack(app, output, tools, public=False):
    app = app.resolve()
    build = validate_product(app, tools, public)
    output.mkdir(parents=True, exist_ok=True)
    archive = output / f"Lit-Loop-{build}.zip"
    if archive.exists():
        raise FileExistsError(archive)
    with tempfile.TemporaryDirectory(dir=output) as folder:
        temp = Path(folder) / archive.name
        run("ditto", "-c", "-k", "--keepParent", "--sequesterRsrc", app, temp)
        os.link(temp, archive)
    print(archive)


def make_dmg(app, output, tools, rehearsal):
    import dmgbuild

    app = app.resolve()
    build = validate_product(app, tools, public=not rehearsal)
    signing = subprocess.run(["codesign", "-dvv", app], check=True, capture_output=True, text=True)
    identity = next((line.removeprefix("Authority=") for line in signing.stderr.splitlines()
                     if line.startswith("Authority=Developer ID Application: ")), None)
    if not identity:
        raise ValueError("Export the app with Developer ID before making the installer.")
    output = output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    suffix = "-rehearsal" if rehearsal else ""
    target = output / f"Lit-Loop-{build}{suffix}.dmg"
    if target.exists():
        raise FileExistsError(target)
    with tempfile.TemporaryDirectory(dir=output) as folder:
        work = Path(folder)
        image = work / target.name
        support = Path(__file__).resolve().parent
        run("swift", support / "installer_background.swift", work)
        readme = work / "Read Me.txt"
        readme.write_bytes((support / "installer_readme.txt").read_bytes().rstrip() + b"\n\n"
                           + (support.parent / "LICENSE").read_bytes())
        locations = {app.name: (142, 130), "Applications": (434, 130), readme.name: (288, 213)}
        dmgbuild.build_dmg(str(image), "Lit Loop", settings={
            "format": "UDZO", "files": [str(app), str(readme)], "symlinks": {"Applications": "/Applications"},
            "window_rect": ((140, 140), (576, 300)), "icon_size": 96, "text_size": 13,
            "icon_locations": locations,
            "background": str(work / "background.png"),
        })
        run("hdiutil", "verify", image)
        mount = work / "mounted"
        mount.mkdir()
        run("hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount, image)
        try:
            from ds_store import DSStore
            with DSStore.open(str(mount / ".DS_Store"), "r") as store:
                if (store["."]["icvp"]["backgroundType"] != 2
                        or any(tuple(store[name]["Iloc"]) != point for name, point in locations.items())):
                    raise ValueError("Finder installer layout verification failed.")
            if (not (mount / ".background.tiff").is_file()
                    or os.readlink(mount / "Applications") != "/Applications"):
                raise ValueError("The installer background or Applications shortcut is missing.")
            if (mount / readme.name).read_bytes() != readme.read_bytes():
                raise ValueError("The installer Read Me or MIT license is incomplete.")
            validate_product(mount / app.name, tools, public=not rehearsal)
        finally:
            run("hdiutil", "detach", mount)
        run("codesign", "--sign", identity, "--identifier", ACCOUNT + ".dmg", "--timestamp", image)
        run("codesign", "--verify", "--strict", image)
        os.link(image, target)
    print(target)


def make_feed(archive, asset_id, destination, tools, release_tag=None):
    with ZipFile(archive) as bundle:
        info = plistlib.loads(bundle.read("Lit Loop.app/Contents/Info.plist"))
    build = check_app(info, tools)
    if asset_id <= 0 or archive.name != f"Lit-Loop-{build}.zip":
        raise ValueError("Use the uploaded release ZIP and its numeric GitHub asset ID.")
    sign = tools / "sign_update"
    signature = run(sign, "--account", ACCOUNT, "-p", archive)
    if len(base64.b64decode(signature, validate=True)) != 64:
        raise ValueError("Unexpected update signature.")
    run(sign, "--account", ACCOUNT, "--verify", archive, signature)
    root = ET.Element("rss", version="2.0")
    channel = ET.SubElement(root, "channel")
    ET.SubElement(channel, "title").text = "Lit Loop Updates"
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"Lit Loop {info['CFBundleShortVersionString']} (build {build})"
    for key, value in [("version", build), ("shortVersionString", info["CFBundleShortVersionString"]),
                       ("minimumSystemVersion", info["LSMinimumSystemVersion"])]:
        ET.SubElement(item, f"{{{SPARKLE}}}{key}").text = value
    download_url = f"https://api.github.com/repos/{REPO}/releases/assets/{asset_id}"
    if release_tag:
        download_url = f"https://github.com/{REPO}/releases/download/{quote(release_tag, safe='')}/{archive.name}"
    ET.SubElement(item, "enclosure", {
        "url": download_url,
        "length": str(archive.stat().st_size), "type": "application/zip",
        f"{{{SPARKLE}}}edSignature": signature})
    ET.indent(root)
    with tempfile.TemporaryDirectory(dir=destination.parent) as folder:
        temp = Path(folder) / "appcast.xml"
        ET.ElementTree(root).write(temp, encoding="utf-8", xml_declaration=True)
        run(sign, "--account", ACCOUNT, temp)
        run(sign, "--account", ACCOUNT, "--verify", temp)
        temp.replace(destination)
    print(destination)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tools", required=True, type=Path, help="Sparkle bin folder")
    commands = parser.add_subparsers(dest="command", required=True)
    packer = commands.add_parser("pack")
    packer.add_argument("--public", action="store_true", help="Require a stapled, Gatekeeper-accepted app and bundled dependency notices")
    packer.add_argument("app", type=Path)
    packer.add_argument("output", type=Path)
    installer = commands.add_parser("dmg", help="Build a signed drag-to-Applications disk image")
    installer.add_argument("--rehearsal", action="store_true", help="Allow a signed app awaiting notarization")
    installer.add_argument("app", type=Path)
    installer.add_argument("output", type=Path)
    feed = commands.add_parser("feed")
    feed.add_argument("--release-tag", help="Use the published GitHub download URL for this tag")
    feed.add_argument("archive", type=Path)
    feed.add_argument("asset_id", type=int)
    feed.add_argument("destination", type=Path)
    args = parser.parse_args()
    if args.command == "pack":
        pack(args.app, args.output, args.tools.resolve(), args.public)
    elif args.command == "dmg":
        make_dmg(args.app, args.output, args.tools.resolve(), args.rehearsal)
    else:
        make_feed(args.archive, args.asset_id, args.destination, args.tools.resolve(), args.release_tag)
