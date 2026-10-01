#!/usr/bin/env python3
"""Regenerate the offline catalog from pinned Unicode Emoji 16.0 / CLDR 46 data."""

import json
from pathlib import Path
import re
import urllib.request
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
DESTINATION = ROOT / "Sources/SayTypeCore/Resources"
EMOJI_URL = "https://www.unicode.org/Public/emoji/16.0/emoji-test.txt"
CLDR_ROOT = "https://raw.githubusercontent.com/unicode-org/cldr/release-46/common"
LICENSE_URL = "https://www.unicode.org/license.txt"


def fetch(url):
    with urllib.request.urlopen(url, timeout=60) as response:
        return response.read().decode("utf-8")


def key(emoji):
    return emoji.replace("\ufe0f", "")


def main():
    annotations = {}
    for directory in ("annotations", "annotationsDerived"):
        root = ET.fromstring(fetch(f"{CLDR_ROOT}/{directory}/en.xml"))
        for annotation in root.iter("annotation"):
            record = annotations.setdefault(key(annotation.attrib["cp"]), {})
            if annotation.attrib.get("type") == "tts":
                record["name"] = annotation.text
            else:
                record["keywords"] = [word.strip() for word in (annotation.text or "").split("|")]

    entries = []
    for line in fetch(EMOJI_URL).splitlines():
        match = re.match(r"^([0-9A-F ]+)\s*; fully-qualified\s*# \S+ E[\d.]+ (.+)$", line)
        if not match:
            continue
        emoji = "".join(chr(int(code, 16)) for code in match[1].split())
        annotation = annotations.get(key(emoji), {})
        entries.append({
            "emoji": emoji,
            "name": annotation.get("name", match[2]),
            "keywords": annotation.get("keywords", []),
        })

    assert len(entries) > 3500, "Unexpectedly incomplete Unicode data"
    assert any(entry["emoji"] == "🇹🇼" for entry in entries)
    DESTINATION.mkdir(parents=True, exist_ok=True)
    (DESTINATION / "emoji-catalog.json").write_text(
        json.dumps(entries, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    (DESTINATION / "UNICODE-LICENSE.txt").write_text(fetch(LICENSE_URL), encoding="utf-8")
    print(f"Generated {len(entries)} emoji entries")


if __name__ == "__main__":
    main()
