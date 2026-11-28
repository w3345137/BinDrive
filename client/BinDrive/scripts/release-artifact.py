#!/usr/bin/env python3
"""Name immutable release DMGs and generate a matching Sparkle appcast item."""

import argparse
import re
from pathlib import Path
from xml.etree import ElementTree
from xml.sax.saxutils import escape, quoteattr


VERSION_PATTERN = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+(?:[.-][0-9A-Za-z.-]+)?\Z")
BUILD_PATTERN = re.compile(r"[1-9][0-9]*\Z")
SPARKLE_NAMESPACE = "http://www.andymatuschak.org/xml-namespaces/sparkle"


def dmg_filename(version: str, build: str, unnotarized: bool = False) -> str:
    if not VERSION_PATTERN.fullmatch(version) or not BUILD_PATTERN.fullmatch(build):
        raise ValueError("无效的版本号或构建号")
    suffix = "-UNNOTARIZED" if unnotarized else ""
    return f"BinDrive-{version}-{build}{suffix}.dmg"


def release_conflicts(appcast: Path, artifact: Path, version: str, build: str) -> list[str]:
    """Refuse reuse of an already published build or local DMG path."""
    dmg_filename(version, build)
    problems = []
    if artifact.exists():
        problems.append(f"安装镜像已存在：{artifact}")
    if not appcast.is_file():
        problems.append(f"更新清单不存在：{appcast}")
        return problems
    try:
        root = ElementTree.parse(appcast).getroot()
    except ElementTree.ParseError as error:
        problems.append(f"更新清单无法解析：{error}")
        return problems
    if root.tag != "rss" or root.find("channel") is None:
        problems.append("更新清单缺少 rss/channel")
        return problems
    existing_builds = []
    for item in root.findall("./channel/item"):
        item_build = item.findtext(f"{{{SPARKLE_NAMESPACE}}}version")
        if item_build is None or not BUILD_PATTERN.fullmatch(item_build):
            problems.append("更新清单含无效构建号，拒绝继续发布")
            continue
        existing_builds.append(int(item_build))
    if existing_builds and int(build) <= max(existing_builds):
        problems.append(f"新构建号 {build} 必须大于现有最大构建号 {max(existing_builds)}")
    return sorted(set(problems))


def appcast_item(version: str, build: str, pub_date: str, base: str, size: int, signature: str) -> str:
    filename = dmg_filename(version, build)
    if not base.startswith("https://") or size <= 0 or not signature:
        raise ValueError("更新地址、大小或签名无效")
    url = base.rstrip("/") + "/releases/" + filename
    return f"""<item>
  <title>BinDrive {escape(version)}</title>
  <pubDate>{escape(pub_date)}</pubDate>
  <sparkle:version>{escape(build)}</sparkle:version>
  <sparkle:shortVersionString>{escape(version)}</sparkle:shortVersionString>
  <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
  <enclosure
    url={quoteattr(url)}
    length={quoteattr(str(size))}
    type="application/octet-stream"
    sparkle:edSignature={quoteattr(signature)}
  />
</item>
"""


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    name = subparsers.add_parser("filename")
    name.add_argument("version")
    name.add_argument("build")
    name.add_argument("unnotarized", type=int, choices=(0, 1))
    check = subparsers.add_parser("check")
    check.add_argument("appcast", type=Path)
    check.add_argument("artifact", type=Path)
    check.add_argument("version")
    check.add_argument("build")
    item = subparsers.add_parser("item")
    item.add_argument("output", type=Path)
    item.add_argument("version")
    item.add_argument("build")
    item.add_argument("pub_date")
    item.add_argument("base")
    item.add_argument("size", type=int)
    item.add_argument("signature")
    args = parser.parse_args()
    if args.command == "filename":
        print(dmg_filename(args.version, args.build, bool(args.unnotarized)))
    elif args.command == "check":
        problems = release_conflicts(args.appcast, args.artifact, args.version, args.build)
        if problems:
            for problem in problems:
                print(problem)
            raise SystemExit(1)
        print("发行版本与本地镜像未冲突")
    else:
        args.output.write_text(
            appcast_item(args.version, args.build, args.pub_date, args.base, args.size, args.signature),
            encoding="utf-8",
        )


if __name__ == "__main__":
    main()
