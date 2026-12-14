import os
import plistlib
import subprocess
import sys
import tempfile
from pathlib import Path

ENHANCED_SECURITY_PREFIX = "com.apple.security.hardened-process"
BUNDLE_SUFFIXES = (".framework", ".app", ".xpc", ".appex", ".bundle", ".plugin")
SYSTEM_PREFIXES = ("/usr/lib/", "/System/")


def run(*command, capture=False):
    result = subprocess.run(command, capture_output=True, text=True)
    if result.returncode != 0:
        sys.stderr.write(result.stdout + result.stderr)
        raise SystemExit(f"command failed: {' '.join(command)}")
    return result.stdout + result.stderr if capture else None


def is_macho(path):
    try:
        with open(path, "rb") as handle:
            magic = handle.read(4)
    except OSError:
        return False
    return magic in (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca")


def sign(path, entitlements=None, runtime=False):
    command = ["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none"]
    if runtime:
        command += ["--options", "runtime"]
    if entitlements is not None:
        command += ["--entitlements", str(entitlements)]
    run(*command, str(path))


def bundle_executable(bundle):
    info = bundle / "Contents/Info.plist"
    if not info.is_file():
        return None
    name = plistlib.loads(info.read_bytes()).get("CFBundleExecutable")
    return bundle / "Contents/MacOS" / name if name else None


def loads_only_system_libraries(executable):
    output = run("/usr/bin/otool", "-arch", "all", "-L", str(executable), capture=True)
    for line in output.splitlines():
        line = line.strip()
        if not line or line.endswith(":") or line.startswith("Archive"):
            continue
        library = line.split(" (")[0]
        if not library.startswith(SYSTEM_PREFIXES):
            return False
    return True


def service_entitlements(project, service, work):
    source = project / "Telegram-Mac" / service.stem / f"{service.stem}.entitlements"
    if not source.is_file():
        raise SystemExit(f"{service.name}: no entitlements file at {source}")
    values = plistlib.loads(source.read_bytes())
    if values.get("com.apple.security.app-sandbox") is not True:
        raise SystemExit(f"{service.name}: {source} does not enable the App Sandbox")
    executable = bundle_executable(service)
    if executable is None or not executable.is_file():
        raise SystemExit(f"{service.name}: executable not found")
    if loads_only_system_libraries(executable):
        return source, True, "upstream entitlements, hardened runtime"
    reduced = {key: value for key, value in values.items() if not key.startswith(ENHANCED_SECURITY_PREFIX)}
    path = work / f"{service.stem}.entitlements"
    path.write_bytes(plistlib.dumps(reduced))
    return path, False, "upstream entitlements without Enhanced Security (loads bundled libraries, which library validation rejects under an ad-hoc signature)"


def nested_code(app):
    bundles = []
    binaries = []
    for root, directories, files in os.walk(app / "Contents"):
        root_path = Path(root)
        for name in directories:
            path = root_path / name
            if not path.is_symlink() and name.endswith(BUNDLE_SUFFIXES):
                bundles.append(path)
        for name in files:
            path = root_path / name
            if not path.is_symlink() and path.is_file() and is_macho(path):
                binaries.append(path)
    return bundles, binaries


def main():
    app = Path(sys.argv[1]).resolve()
    project = Path(sys.argv[2]).resolve()
    main_executable = bundle_executable(app)
    with tempfile.TemporaryDirectory() as temporary:
        work = Path(temporary)
        bundles, binaries = nested_code(app)
        appexes = [bundle for bundle in bundles if bundle.suffix == ".appex"]
        for path in sorted(binaries, key=lambda item: (-len(item.parts), str(item))):
            if path != main_executable:
                sign(path)
        print(f"signed {len(binaries)} nested Mach-O files")
        for bundle in sorted(bundles, key=lambda item: (-len(item.parts), str(item))):
            relative = bundle.relative_to(app)
            if bundle.suffix == ".xpc" and bundle.parent.name == "XPCServices" and bundle.parent.parent.parent in (app, *appexes):
                entitlements, runtime, note = service_entitlements(project, bundle, work)
                sign(bundle, entitlements, runtime)
                print(f"signed {relative}: {note}")
            elif bundle.suffix == ".appex":
                entitlements = project / bundle.stem / f"{bundle.stem}.entitlements"
                if not entitlements.is_file():
                    raise SystemExit(f"{bundle.name}: no entitlements file at {entitlements}")
                sign(bundle, entitlements)
                print(f"signed {relative}: {entitlements.relative_to(project)}")
            elif bundle.suffix in (".bundle", ".plugin") and not (bundle_executable(bundle) or Path("/nonexistent")).is_file():
                continue
            else:
                sign(bundle)
                print(f"signed {relative}")
        sign(app, project / "Telegram-Mac/Telegram-Mac.entitlements")
        print(f"signed {app.name}: Telegram-Mac/Telegram-Mac.entitlements")


if __name__ == "__main__":
    main()
