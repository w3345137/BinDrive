#!/usr/bin/env python3
"""Check every exported Mach-O before notarizing a public BinDrive DMG."""

import argparse
import re
import subprocess
from pathlib import Path


MACH_O_MAGICS = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
    b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
}


def mach_o_files(app: Path) -> list[Path]:
    found = []
    for path in app.rglob("*"):
        if not path.is_file() or path.is_symlink():
            continue
        with path.open("rb") as file:
            if file.read(4) in MACH_O_MAGICS:
                found.append(path)
    return sorted(found)


def signature_problems(description: str, team: str) -> list[str]:
    problems = []
    if not re.search(r"^Authority=Developer ID Application:", description, re.MULTILINE):
        problems.append("不是 Developer ID Application 签名")
    if not re.search(rf"^TeamIdentifier={re.escape(team)}$", description, re.MULTILINE):
        problems.append("Team ID 不一致")
    if not re.search(r"^CodeDirectory .*flags=0x[0-9a-fA-F]+\([^)]*\bruntime\b", description, re.MULTILINE):
        problems.append("未启用 Hardened Runtime")
    timestamp = re.search(r"^Timestamp=(.+)$", description, re.MULTILINE)
    if not timestamp or timestamp.group(1).strip().lower() in {"none", "unknown"}:
        problems.append("没有安全时间戳")
    return problems


def violations(app: Path, team: str) -> list[str]:
    if (app / "Contents/Resources/bindrive-tsnet").exists():
        return ["Resources 中仍有未分发签名的网络 helper 副本"]
    files = mach_o_files(app)
    if not files or app / "Contents/Helpers/bindrive-tsnet" not in files:
        return ["导出 App 中没有完整的 Mach-O 与网络 helper"]
    problems = []
    for path in files:
        relative = path.relative_to(app)
        checked = subprocess.run(
            ["codesign", "--verify", "--strict", str(path)], capture_output=True
        )
        if checked.returncode != 0:
            problems.append(f"{relative} 签名校验失败")
            continue
        described = subprocess.run(
            ["codesign", "-dvv", str(path)], capture_output=True, text=True
        )
        if described.returncode != 0:
            problems.append(f"{relative} 签名信息不可读取")
            continue
        problems.extend(f"{relative} {problem}" for problem in signature_problems(described.stderr, team))
    return problems


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("team")
    args = parser.parse_args()
    problems = violations(args.app, args.team)
    if problems:
        print("公证前可执行代码检查失败：")
        for problem in problems:
            print(f"- {problem}")
        return 1
    print("公证前可执行代码检查通过")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
