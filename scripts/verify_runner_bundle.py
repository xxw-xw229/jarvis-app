#!/usr/bin/env python3
"""验证 JarvisRunner 打包结构：Runner.app 里必须嵌着 .xctest。

用法: verify_runner_bundle.py <JarvisRunnerUITests-Runner.app 路径>
查: PlugIns/*.xctest 存在、两边 Info.plist 可读、Bundle ID、可执行文件在。
只验结构，不验签名——免费自签能不能把嵌套 .xctest 签对，要真机装了才知道。
"""
import plistlib
import sys
from pathlib import Path


def read_plist(path: Path) -> dict:
    try:
        with path.open("rb") as f:
            return plistlib.load(f)
    except Exception as e:
        print(f"FAIL Info.plist 读不了 {path}: {e}")
        return {}


def main() -> int:
    if len(sys.argv) != 2:
        print("用法: verify_runner_bundle.py <Runner.app 路径>")
        return 2
    app = Path(sys.argv[1])
    errors = []
    if not app.is_dir() or app.suffix != ".app":
        print(f"FAIL 不是 .app 目录: {app}")
        return 1

    app_plist_path = app / "Info.plist"
    if not app_plist_path.exists():
        errors.append("Runner.app 缺 Info.plist")
        app_plist = {}
    else:
        app_plist = read_plist(app_plist_path)
    print(f"Runner.app  Bundle ID: {app_plist.get('CFBundleIdentifier', '?')}")
    print(f"Runner.app  可执行:    {app_plist.get('CFBundleExecutable', '?')}")
    if app_plist.get("CFBundleIdentifier") != "com.xiaoxie.jarvis.uitests.xctrunner":
        errors.append(f"Runner Bundle ID 不对: {app_plist.get('CFBundleIdentifier')}")
    if app_plist.get("CFBundlePackageType") not in (None, "APPL"):
        errors.append(f"Runner 包类型不对: {app_plist.get('CFBundlePackageType')}")
    app_exe = app_plist.get("CFBundleExecutable", "")
    if not app_exe or not (app / app_exe).exists():
        errors.append(f"Runner 可执行文件不存在: {app_exe or '(空)'}")
    # Runner.app 是 Xcode 模板生成的, 版本默认 1.0 不吃 target 设置;
    # 打包前 stamp_runner_version.py 已盖成 1.2/12, 这里严格校验盖章结果。
    print(f"Runner.app  版本:      {app_plist.get('CFBundleShortVersionString', '?')} "
          f"(build {app_plist.get('CFBundleVersion', '?')})")
    if str(app_plist.get("CFBundleShortVersionString", "")) != "1.2":
        errors.append(f"Runner 版本不对: {app_plist.get('CFBundleShortVersionString')}"
                      "（应先跑 stamp_runner_version.py 盖 1.2）")
    if str(app_plist.get("CFBundleVersion", "")) != "12":
        errors.append(f"Runner build 号不对: {app_plist.get('CFBundleVersion')}"
                      "（应先跑 stamp_runner_version.py 盖 11）")

    # dSYM/调试符号绝不能进包: 真机 siboot 会把 .xctest.dSYM 里的
    # DWARF 二进制当普通二进制重签, 报 __LINKEDIT is not the last
    # segment; cannot be re-signed safely, 安装直接停。打包前必须剔除。
    for p in sorted(app.rglob("*")):
        if p.suffix in (".dSYM", ".bcsymbolmap") or p.name == "DWARF":
            errors.append(f"包里残留调试文件（打包前须剔除）: {p.relative_to(app)}")

    plugins = app / "PlugIns"
    xctests = sorted(plugins.glob("*.xctest")) if plugins.is_dir() else []
    if not xctests:
        errors.append("PlugIns/ 里没有 .xctest（签名工具漏签/漏打包就是这个样子）")
    for xc in xctests:
        plist_path = xc / "Info.plist"
        if not plist_path.exists():
            errors.append(f"{xc.name} 缺 Info.plist")
            continue
        plist = read_plist(plist_path)
        exe = plist.get("CFBundleExecutable", "")
        print(f"{xc.name}  Bundle ID: {plist.get('CFBundleIdentifier', '?')}")
        print(f"{xc.name}  包类型:    {plist.get('CFBundlePackageType', '?')}")
        print(f"{xc.name}  可执行:    {exe}")
        if not exe or not (xc / exe).exists():
            errors.append(f"{xc.name} 可执行文件不存在: {exe or '(空)'}")
        if xc.name != "JarvisRunnerUITests.xctest":
            errors.append(f".xctest 名字不对: {xc.name}")
        if plist.get("CFBundleIdentifier") != "com.xiaoxie.jarvis.uitests":
            errors.append(f".xctest Bundle ID 不对: {plist.get('CFBundleIdentifier')}")
        if plist.get("CFBundlePackageType") != "BNDL":
            errors.append(f".xctest 包类型不对: {plist.get('CFBundlePackageType')}")
        print(f"{xc.name}  版本:      {plist.get('CFBundleShortVersionString', '?')} "
              f"(build {plist.get('CFBundleVersion', '?')})")
        if str(plist.get("CFBundleShortVersionString", "")) != "1.2":
            errors.append(f".xctest 版本不对: {plist.get('CFBundleShortVersionString')}")
        if str(plist.get("CFBundleVersion", "")) != "12":
            errors.append(f".xctest build 号不对: {plist.get('CFBundleVersion')}")

    if errors:
        for e in errors:
            print(f"FAIL {e}")
        return 1
    print("OK .xctest 嵌套结构完整（签名是否正确仍需真机验证）")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
