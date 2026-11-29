#!/usr/bin/env python3
"""Check that a site directory carries every Sparkle feed the app asks for.

Every installed copy of Tecolot (Stable and Preview) reads its feed from the
SUFeedURL baked into its Info.plist, and there is no way to tell an installed
copy about a different address. Publishing a site without those feeds at their
exact paths would stop updates, so the website workflow runs this first and
refuses to deploy.
"""

import argparse
import pathlib
import plistlib
import re
import sys
import xml.etree.ElementTree as ElementTree

REQUIRED_CONFIGURATIONS = ("Release", "Preview")


def resolve_feed_urls(info_plist_path, pbxproj_path):
    info = plistlib.loads(info_plist_path.read_bytes())
    raw_feed_url = info.get("SUFeedURL")
    if not raw_feed_url:
        sys.exit(f"error: {info_plist_path} has no SUFeedURL.")

    match = re.fullmatch(r"\$\(([A-Za-z0-9_]+)\)", raw_feed_url.strip())
    if not match:
        return [("Info.plist", raw_feed_url)]

    setting_name = match.group(1)
    if not pbxproj_path.is_file():
        sys.exit(f"error: {info_plist_path} references {raw_feed_url}, "
                 f"but {pbxproj_path} does not exist.")

    pbxproj = pbxproj_path.read_text(encoding="utf-8")
    # Match XCBuildConfiguration blocks that define this build setting.
    block_pattern = re.compile(
        r"isa = XCBuildConfiguration;\s*buildSettings = \{(?P<settings>.*?)\};\s*name = (?P<name>[A-Za-z0-9_\" ]+);",
        re.DOTALL,
    )
    setting_pattern = re.compile(
        rf"\b{re.escape(setting_name)}\s*=\s*\"?(?P<value>[^\";]+)\"?;"
    )

    found = {}
    for block in block_pattern.finditer(pbxproj):
        config_name = block.group("name").strip().strip('"')
        setting_match = setting_pattern.search(block.group("settings"))
        if setting_match:
            value = setting_match.group("value").strip()
            if value:
                found[config_name] = value

    missing = [name for name in REQUIRED_CONFIGURATIONS if name not in found]
    if missing:
        sys.exit(
            f"error: {pbxproj_path} is missing a non-empty {setting_name} "
            f"for configuration(s): {', '.join(missing)}."
        )

    return [(name, found[name]) for name in REQUIRED_CONFIGURATIONS]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("publish_directory", type=pathlib.Path)
    parser.add_argument("--info-plist", type=pathlib.Path,
                        default=pathlib.Path("Tecolot/Info.plist"))
    parser.add_argument("--pbxproj", type=pathlib.Path,
                        default=pathlib.Path("Tecolot.xcodeproj/project.pbxproj"))
    arguments = parser.parse_args()

    feed_urls = resolve_feed_urls(arguments.info_plist, arguments.pbxproj)
    for config_name, feed_url in feed_urls:
        feed_file = arguments.publish_directory / feed_url.rsplit("/", 1)[-1]
        if not feed_file.is_file():
            sys.exit(f"error: {config_name} points at {feed_url}, "
                     f"but {feed_file} does not exist.")

        try:
            tree = ElementTree.parse(feed_file)
        except ElementTree.ParseError as error:
            sys.exit(f"error: {feed_file} is not well formed XML: {error}")

        if tree.getroot().find("channel") is None:
            sys.exit(f"error: {feed_file} has no <channel> element.")

        print(f"{config_name}: {feed_url} will be served from {feed_file}.")


if __name__ == "__main__":
    main()
