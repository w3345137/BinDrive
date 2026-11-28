#!/usr/bin/env python3
"""Copy the helper's exact notices, excluding Sparkle from the Store channel."""

from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "BinDrive/Resources/ThirdPartyNotices.txt"
TARGET = ROOT / "BinDriveStore/Resources/ThirdPartyNotices.txt"
BOUNDARY = "=" * 76 + "\nGo "


def main() -> None:
    source = SOURCE.read_text(encoding="utf-8")
    start = source.find(BOUNDARY)
    if start < 0 or "Sparkle" not in source[:start]:
        raise SystemExit("Cannot isolate Go and helper notices from the checked source")
    result = (
        "BinDrive Mac App Store 第三方组件许可声明\n"
        "本文件随应用分发，列出嵌入的网络 helper 及其依赖。\n\n"
        + source[start:]
    )
    if "Sparkle" in result:
        raise SystemExit("Store notices unexpectedly mention Sparkle")
    TARGET.parent.mkdir(parents=True, exist_ok=True)
    TARGET.write_text(result, encoding="utf-8")


if __name__ == "__main__":
    main()
