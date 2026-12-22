#!/usr/bin/env python3
"""Verify real NSWindow controls with a Flutter entry point that never opens user data."""
from pathlib import Path
import shutil
import subprocess
import tempfile

from environment import APP, ROOT, tool_environment


def main():
    if shutil.disk_usage(APP).free < 6*1024**3:
        raise SystemExit("Insufficient scratch space to run desktop window checks")
    env, tools = tool_environment()
    env.update(CARGO_NET_OFFLINE="true", CARGO_INCREMENTAL="0", CARGO_BUILD_JOBS="1")
    target = "test_driver/window_lifecycle_app.dart"
    mac = APP / "macos"
    with tempfile.TemporaryDirectory(prefix="orange-exit-") as scratch:
        binary = Path(scratch) / "check-exit"
        subprocess.run(["xcrun", "swiftc", "-warnings-as-errors", mac/"Runner/DesktopExitMenu.swift",
                        ROOT/"scripts/check-desktop-exit.swift", "-o", binary], check=True, env=env)
        subprocess.run([binary], check=True, timeout=30, env=env)
        subprocess.run([tools["flutter"], "--suppress-analytics", "build", "macos", "--debug",
                        "--no-pub", "--config-only", "--target="+target], cwd=APP, env=env, check=True)
        generated = mac/"Flutter/ephemeral/Flutter-Generated.xcconfig"
        if "FLUTTER_TARGET="+target not in generated.read_text().splitlines():
            raise RuntimeError("Refuse to launch a non-test Flutter entry point")
        result = subprocess.run(["xcodebuild", "test", "-workspace", "Runner.xcworkspace", "-scheme", "Runner",
                        "-configuration", "Debug", "-destination", "platform=macOS,arch=arm64",
                        "-derivedDataPath", APP/"build/macos", "-disableAutomaticPackageResolution",
                        "-skipPackageUpdates", "-parallel-testing-enabled", "NO", "-jobs", "1",
                        "-only-testing:RunnerTests/RunnerTests/testCloseCancelHideAndDockRestore",
                        "FLUTTER_TARGET="+target, "FLUTTER_MACOS_ARM64_ONLY=1",
                        "-resultBundlePath", Path(scratch)/"test.xcresult"], cwd=mac, env=env,
                       timeout=1200, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        lines = result.stdout.splitlines()
        for line in lines:
            if any(marker in line for marker in ("Test Case ", "Executed ", "** TEST ", "error:", "Testing failed:")):
                print(line, flush=True)
        result.check_returncode()
        if not any("testCloseCancelHideAndDockRestore" in line and "passed" in line for line in lines):
            raise RuntimeError("Native window test did not report a pass")


if __name__ == "__main__":
    main()
