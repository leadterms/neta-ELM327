"""Package a real unsigned device archive. This tool does not build or sign."""
import argparse
import os
import plistlib
import stat
import struct
import sys
import tempfile
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile


def require_device_executable(path: Path) -> None:
    if not path.is_file() or path.is_symlink():
        raise ValueError("Missing executable")
    if not path.stat().st_mode & stat.S_IXUSR:
        raise ValueError("Bundle executable has no executable bit")
    with path.open("rb") as image:
        header = image.read(32)
        if len(header) != 32:
            raise ValueError("Truncated Mach-O header")
        magic, cpu, _, kind, count, size, _, _ = struct.unpack("<8I", header)
        if (magic, cpu, kind) != (0xFEEDFACF, 0x0100000C, 2):
            raise ValueError("Expected a thin arm64 Mach-O executable")
        if not (8 <= size <= 1_048_576 and 1 <= count <= size // 8):
            raise ValueError("Invalid Mach-O load command table")
        commands = image.read(size)
    if len(commands) != size:
        raise ValueError("Truncated Mach-O load command table")
    pos = 0
    platforms = []
    for _ in range(count):
        if pos + 8 > size:
            raise ValueError("Truncated Mach-O command")
        cmd, length = struct.unpack_from("<2I", commands, pos)
        if length < 8 or pos + length > size:
            raise ValueError("Invalid Mach-O command length")
        if cmd == 0x32:  # LC_BUILD_VERSION
            if length < 24:
                raise ValueError("Invalid Mach-O build version command")
            platforms.append(struct.unpack_from("<I", commands, pos + 8)[0])
        pos += length
    if pos != size or platforms != [2]:  # PLATFORM_IOS, not iOS Simulator
        raise ValueError("Expected Mach-O iOS device platform")


def package(archive: Path, output: Path) -> None:
    app = archive / "Products" / "Applications" / "OBDCollector.app"
    if not app.is_dir() or app.is_symlink():
        raise ValueError("No OBDCollector.app in archive")
    members = []
    for entry in sorted(app.rglob("*")):
        if entry.is_symlink():
            raise ValueError(f"Unexpected symlink: {entry.relative_to(app)}")
        if entry.name in {"_CodeSignature", "embedded.mobileprovision"}:
            raise ValueError("Signing files are not expected in an unsigned archive")
        if entry.is_file():
            members.append(entry)
    with (app / "Info.plist").open("rb") as handle:
        info = plistlib.load(handle)
    if not isinstance(info, dict) or info.get("CFBundlePackageType") != "APPL":
        raise ValueError("Invalid app Info.plist")
    if info.get("CFBundleSupportedPlatforms") != ["iPhoneOS"]:
        raise ValueError("Expected iPhoneOS bundle")
    purpose = info.get("NSBluetoothAlwaysUsageDescription")
    if not isinstance(purpose, str) or not purpose.strip():
        raise ValueError("Missing NSBluetoothAlwaysUsageDescription")
    executable = info.get("CFBundleExecutable")
    if not isinstance(executable, str) or executable != "OBDCollector":
        raise ValueError("Invalid CFBundleExecutable")
    require_device_executable(app / executable)
    output.parent.mkdir(parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(prefix=".ipa-", dir=output.parent)
    os.close(fd)
    temp = Path(name)
    try:
        with ZipFile(temp, "w", compression=ZIP_DEFLATED) as bundle:
            for entry in members:
                bundle.write(entry, f"Payload/{app.name}/{entry.relative_to(app).as_posix()}")
        with ZipFile(temp) as bundle:
            if bundle.testzip() is not None:
                raise ValueError("IPA archive failed CRC verification")
        temp.replace(output)
    finally:
        temp.unlink(missing_ok=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        package(args.archive, args.output)
    except (ValueError, OSError, plistlib.InvalidFileException) as exc:
        print(f"Packaging failed: {exc}", file=sys.stderr)
        return 1
    print(f"Packaged {args.output.name} ({args.output.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
