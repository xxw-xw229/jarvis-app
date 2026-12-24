#!/usr/bin/env python3
"""给 JarvisRunner 打包产物盖版本号 1.1 (build 11)。

为什么要盖: *-Runner.app 是 Xcode 用自带模板生成的测试运行器,
它的 Info.plist 版本默认写死 1.0, 不吃 UITests target 的
MARKETING_VERSION / CURRENT_PROJECT_VERSION (工程里已设 1.0/9)。
打包前把 Runner.app 和里面嵌的 .xctest 两边 Info.plist 都盖成
1.1/11, verify_runner_bundle.py 再严格校验, 避免 ios-runner
构建因 Runner 版本 1.0 被误判失败。未签名包改 plist 无签名问题。

用法: stamp_runner_version.py <JarvisRunnerUITests-Runner.app 路径>
"""
import plistlib
import sys
from pathlib import Path

MARKETING_VERSION = "1.1"
CURRENT_PROJECT_VERSION = "11"


def stamp(plist_path: Path) -> None:
    with plist_path.open("rb") as f:
        plist = plistlib.load(f)
    old = (plist.get("CFBundleShortVersionString"), plist.get("CFBundleVersion"))
    plist["CFBundleShortVersionString"] = MARKETING_VERSION
    plist["CFBundleVersion"] = CURRENT_PROJECT_VERSION
    with plist_path.open("wb") as f:
        plistlib.dump(plist, f)
    print(f"盖章 {plist_path}: {old[0]} ({old[1]}) -> "
          f"{MARKETING_VERSION} ({CURRENT_PROJECT_VERSION})")


def main() -> int:
    if len(sys.argv) != 2:
        print("用法: stamp_runner_version.py <Runner.app 路径>")
        return 2
    app = Path(sys.argv[1])
    if not app.is_dir() or app.suffix != ".app":
        print(f"FAIL 不是 .app 目录: {app}")
        return 1
    targets = [app / "Info.plist"]
    plugins = app / "PlugIns"
    if plugins.is_dir():
        targets += sorted(plugins.glob("*.xctest/Info.plist"))
    for target in targets:
        if not target.exists():
            print(f"FAIL 缺 Info.plist: {target}")
            return 1
        stamp(target)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
