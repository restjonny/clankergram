import plistlib
import subprocess
import sys
from pathlib import Path

APP_GROUP = "6N38VWS5BX.ru.keepcoder.Telegram"


def entitlements(path):
    result = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", str(path)], capture_output=True)
    if result.returncode != 0:
        raise SystemExit(f"{path}: cannot read the signature\n{result.stderr.decode(errors='replace')}")
    data = result.stdout.strip()
    return plistlib.loads(data) if data else {}


def flags(path):
    result = subprocess.run(["/usr/bin/codesign", "-d", "--verbose=4", str(path)], capture_output=True, text=True)
    for line in result.stderr.splitlines():
        if line.startswith("CodeDirectory") and "flags=" in line:
            return line.split("flags=", 1)[1].split()[0]
    return "?"


def main():
    app = Path(sys.argv[1]).resolve()
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", "--verbose=2", str(app)], check=True)
    failures = []
    services = sorted(app.glob("Contents/XPCServices/*.xpc")) + sorted(app.glob("Contents/PlugIns/*.appex/Contents/XPCServices/*.xpc"))
    if not services:
        failures.append("no XPC services found")
    bundles = [app] + sorted(app.glob("Contents/PlugIns/*.appex")) + services
    for bundle in bundles:
        values = entitlements(bundle)
        print(f"== {bundle.relative_to(app.parent)} flags={flags(bundle)}")
        for key in sorted(values):
            print(f"   {key} = {values[key]!r}")
        if bundle in services and values.get("com.apple.security.app-sandbox") is not True:
            failures.append(f"{bundle.name} lacks com.apple.security.app-sandbox")
    groups = entitlements(app).get("com.apple.security.application-groups", [])
    if APP_GROUP not in groups:
        failures.append(f"Telegram.app lacks the {APP_GROUP} application group")
    if failures:
        raise SystemExit("signature check failed:\n" + "\n".join(failures))
    print(f"signature check passed: {len(services)} sandboxed XPC services")


if __name__ == "__main__":
    main()
