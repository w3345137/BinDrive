#!/usr/bin/env python3
"""Check that a signed release and its source agree on shared-data identity."""

import argparse
import plistlib
import re
import subprocess
from pathlib import Path


def identity_problems(
    team: str,
    app_entitlements: dict,
    extension_entitlements: dict,
    document_group: str,
    source_app_group: str,
    source_credential_group: str,
) -> list[str]:
    app_group = f"{team}.com.workbuddy.bindrive.shared"
    credential_group = f"{team}.com.workbuddy.bindrive.credentials"
    checks = (
        (app_group in app_entitlements.get("com.apple.security.application-groups", []), "App 的 App Group 与 Team ID 不一致"),
        (app_group in extension_entitlements.get("com.apple.security.application-groups", []), "File Provider 的 App Group 与 Team ID 不一致"),
        (credential_group in app_entitlements.get("keychain-access-groups", []), "App 的钥匙串组与 Team ID 不一致"),
        (credential_group in extension_entitlements.get("keychain-access-groups", []), "File Provider 的钥匙串组与 Team ID 不一致"),
        (document_group == app_group, "File Provider 文档组与 App Group 不一致"),
        (source_app_group == app_group, "源码共享容器标识与签名权限不一致"),
        (source_credential_group == credential_group, "源码钥匙串访问组与签名权限不一致"),
    )
    return [message for passed, message in checks if not passed]


def entitlements(app: Path) -> dict:
    result = subprocess.run(["codesign", "-d", "--entitlements", ":-", str(app)], capture_output=True, check=True)
    return plistlib.loads(result.stdout)


def source_value(path: Path, symbol: str) -> str:
    contents = path.read_text(encoding="utf-8")
    match = re.search(rf"\b{re.escape(symbol)}\s*=\s*\"([^\"]+)\"", contents)
    if match is None:
        raise ValueError(f"找不到源码标识 {symbol}: {path}")
    return match.group(1)


def verify(app: Path, project: Path, team: str) -> list[str]:
    extension = app / "Contents/PlugIns/BinDriveFileProvider.appex"
    with (extension / "Contents/Info.plist").open("rb") as file:
        info = plistlib.load(file)
    document_group = info["NSExtension"]["NSExtensionFileProviderDocumentGroup"]
    return identity_problems(
        team,
        entitlements(app),
        entitlements(extension),
        document_group,
        source_value(project / "Sources/SharedCore/BinDrivePaths.swift", "productionApplicationGroupIdentifier"),
        source_value(project / "Sources/SharedCore/BinDrivePaths.swift", "productionKeychainAccessGroupIdentifier"),
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("project", type=Path)
    parser.add_argument("team")
    args = parser.parse_args()
    try:
        problems = verify(args.app, args.project, args.team)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        print(f"发布身份检查失败：{error}")
        return 1
    if problems:
        for problem in problems:
            print(f"发布身份检查失败：{problem}")
        return 1
    print("发布身份检查通过")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
