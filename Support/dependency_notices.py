"""Rebuild the bundled notices from the exact two SwiftPM dependency graphs."""
import argparse
import json
from collections import defaultdict
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]
NOTICES = ROOT / "Lit Loop/ThirdPartyNotices.txt"
NOTICE_NAME = re.compile(r"(?:licen[cs]e|notice|copying|copyright|acknowledg(?:e)?ments|third[-_]party[-_]notices)(?:$|[.-].*)", re.I)


def git(repo, *args):
    return subprocess.check_output(["git", "-C", repo, *args])


def collect(project, checkouts, component, inventory, texts):
    lock = project / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    repos = {p.name.lower(): p for p in checkouts.iterdir()}
    for pin in json.loads(lock.read_text())["pins"]:
        name = pin["identity"]
        rev = pin["state"]["revision"]
        repo = repos[name.lower()]
        origin = pin["location"]
        inventory.append(f"{component} | {name} | {rev} | {origin}")
        paths = git(repo, "ls-tree", "-rz", "--name-only", rev).decode().split("\0")
        notices = sorted(p for p in paths if NOTICE_NAME.fullmatch(Path(p).name)
                         and not {"tests", "test"}.intersection(x.lower() for x in Path(p).parts))
        if not notices:
            raise ValueError(f"Missing notice for {name} at {rev}")
        for path in notices:
            lines = git(repo, "show", f"{rev}:{path}").decode().splitlines()
            content = "\n".join(line.rstrip() for line in lines).strip()
            if content:
                texts[content].add(f"{name} @ {rev} / {path}")


def render(app_checkouts, audio_checkouts):
    inventory = []
    texts = defaultdict(set)
    collect(ROOT / "Lit Loop.xcodeproj", app_checkouts, "App", inventory, texts)
    collect(ROOT / "AudioHelper/LitTranscriber.xcodeproj", audio_checkouts, "Speech helper", inventory, texts)
    parts = ["Lit Loop dependency notices",
             "This inventory includes the resolved build dependencies. Identical notices appear once with all applicable sources. Model weights and brand artwork have separate terms.",
             "\n".join(sorted(inventory))]
    for content, origins in sorted(texts.items(), key=lambda item: sorted(item[1])):
        parts.extend(["\n".join(sorted(origins)), content])
    return "\n\n".join(parts) + "\n"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app_checkouts", type=Path)
    parser.add_argument("audio_checkouts", type=Path)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    expected = render(args.app_checkouts, args.audio_checkouts)
    if args.check:
        if NOTICES.read_text() != expected:
            raise SystemExit("Regenerate ThirdPartyNotices.txt before packaging.")
    else:
        NOTICES.write_text(expected)
