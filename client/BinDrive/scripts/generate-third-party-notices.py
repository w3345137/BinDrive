#!/usr/bin/env python3
"""Build license notices from the exact Go modules linked into bindrive-tsnet."""

import argparse
import json
import plistlib
import re
import subprocess
from pathlib import Path


PROJECT = Path(__file__).resolve().parents[1]
HELPER = PROJECT / "Resources/bindrive-tsnet"
SPARKLE_INFO = PROJECT / "vendor/Sparkle.framework/Versions/B/Resources/Info.plist"
SPARKLE_LICENSE = PROJECT / "third_party/Sparkle-2.10.0-LICENSE.txt"
OUTPUT = PROJECT / "Resources/ThirdPartyNotices.txt"


def linked_modules(build_info: str) -> tuple[str, list[tuple[str, str]]]:
    first_line = build_info.splitlines()[0]
    match = re.search(r"go([0-9]+\.[0-9]+\.[0-9]+)", first_line)
    if not match:
        raise ValueError("无法读取 helper 的 Go 版本")
    modules = []
    for line in build_info.splitlines()[1:]:
        fields = line.split()
        if len(fields) >= 3 and fields[0] == "dep":
            modules.append((fields[1], fields[2]))
    if not modules or len(modules) != len(set(modules)):
        raise ValueError("helper 缺少依赖记录或包含重复模块")
    return match.group(1), sorted(modules)


def license_files(root: Path) -> list[Path]:
    allowed = {"license", "licence", "copying", "notice", "patents"}
    candidates = [
        path for path in root.iterdir()
        if path.is_file() and (
            path.name.lower() in allowed
            or any(path.name.lower().startswith(prefix + ".") for prefix in allowed)
        )
    ]
    return sorted(candidates, key=lambda path: path.name.lower())


def notice_document(sections: list[tuple[str, bytes]]) -> bytes:
    header = (
        "BinDrive 第三方组件许可声明\n"
        "本文件随应用分发。以下文本来自相应版本的原始许可证，组件清单以打包的 helper 为准。\n\n"
    ).encode("utf-8")
    body = bytearray(header)
    for title, contents in sections:
        body.extend(("=" * 76 + "\n" + title + "\n" + "=" * 76 + "\n").encode("utf-8"))
        body.extend(contents)
        if not contents.endswith(b"\n"):
            body.extend(b"\n")
        body.extend(b"\n")
    return bytes(body)


def build_document(helper: Path = HELPER) -> bytes:
    with SPARKLE_INFO.open("rb") as file:
        sparkle_version = plistlib.load(file)["CFBundleShortVersionString"]
    if sparkle_version != "2.10.0":
        raise ValueError("Sparkle 版本已变化，需更新原始许可证文本")
    sections: list[tuple[str, bytes]] = [(f"Sparkle {sparkle_version} — LICENSE", SPARKLE_LICENSE.read_bytes())]

    build_info = subprocess.check_output(["go", "version", "-m", str(helper)], text=True)
    go_version, modules = linked_modules(build_info)
    local_go = subprocess.check_output(["go", "version"], text=True)
    if f"go{go_version}" not in local_go:
        raise ValueError(f"helper 使用 Go {go_version}，当前工具链版本不同")
    go_root = Path(subprocess.check_output(["go", "env", "GOROOT"], text=True).strip())
    # Homebrew keeps the upstream Go LICENSE beside libexec rather than in GOROOT.
    go_license = next((path for path in (go_root / "LICENSE", go_root.parent / "LICENSE") if path.is_file()), None)
    if go_license is None:
        raise ValueError(f"找不到 Go {go_version} 的许可证文本")
    sections.append((f"Go {go_version} — LICENSE", go_license.read_bytes()))
    if (go_root / "PATENTS").is_file():
        sections.append((f"Go {go_version} — PATENTS", (go_root / "PATENTS").read_bytes()))

    for module, version in modules:
        result = subprocess.run(["go", "mod", "download", "-json", f"{module}@{version}"],
                                capture_output=True, text=True, check=True)
        directory = Path(json.loads(result.stdout)["Dir"])
        files = license_files(directory)
        if not files:
            raise ValueError(f"未找到 {module}@{version} 的许可证文本")
        for file in files:
            sections.append((f"{module}@{version} — {file.name}", file.read_bytes()))
    return notice_document(sections)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("write", "check"))
    parser.add_argument("--helper", type=Path, default=HELPER)
    args = parser.parse_args()
    try:
        expected = build_document(args.helper)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        print(f"第三方许可生成失败：{error}")
        return 1
    if args.action == "write":
        OUTPUT.write_bytes(expected)
        print(f"已生成 {OUTPUT}（{len(expected)} 字节）")
        return 0
    if not OUTPUT.is_file() or OUTPUT.read_bytes() != expected:
        print("第三方许可清单与当前 helper 或 Sparkle 不一致；先重新生成并审查")
        return 1
    print("第三方许可清单与当前分发组件一致")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
