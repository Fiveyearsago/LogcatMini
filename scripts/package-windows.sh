#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DOTNET_BIN="$(command -v dotnet || true)"
if [[ -z "$DOTNET_BIN" && -x "$HOME/Library/Caches/LogcatMini/dotnet/dotnet" ]]; then
    DOTNET_BIN="$HOME/Library/Caches/LogcatMini/dotnet/dotnet"
fi
if [[ ! -x "$DOTNET_BIN" ]]; then
    echo "Install .NET SDK 10.0.401 and add dotnet to PATH." >&2
    exit 1
fi
if [[ -n "${LOGCAT_MINI_SCRCPY_ZIP:-}" ]]; then
    python3 "$PROJECT_DIR/scripts/prepare-windows-recording.py" "$LOGCAT_MINI_SCRCPY_ZIP"
else
    python3 "$PROJECT_DIR/scripts/prepare-windows-recording.py"
fi
export DOTNET_CLI_TELEMETRY_OPTOUT=1
cd "$PROJECT_DIR/windows"
"$DOTNET_BIN" run --project LogcatMini.Checks -c Release
"$DOTNET_BIN" run --project LogcatMini.UiChecks -c Release
mkdir -p "$PROJECT_DIR/dist"
STAGING_DIR="$(mktemp -d "$PROJECT_DIR/dist/windows-package.XXXXXX")"
trap 'rm -rf "$STAGING_DIR"' EXIT
VERSION="$(python3 -c 'from xml.etree import ElementTree as ET; print(ET.parse("LogcatMini.Desktop/LogcatMini.Desktop.csproj").findtext(".//Version"))')"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
PACKAGE_NAME="LogcatMini-$VERSION-Windows-x64"
PACKAGE_DIR="$STAGING_DIR/$PACKAGE_NAME"
"$DOTNET_BIN" publish LogcatMini.Desktop -c Release -r win-x64 --self-contained true -p:PublishTrimmed=false -p:RestoreLockedMode=true -o "$PACKAGE_DIR"
cp "$PROJECT_DIR/windows/使用说明.txt" "$PACKAGE_DIR/使用说明.txt"
cp -R "$PROJECT_DIR/windows/licenses" "$PACKAGE_DIR/licenses"
python3 - "$PACKAGE_DIR" "$PROJECT_DIR/dist/$PACKAGE_NAME.zip" <<'PY'
import hashlib, pathlib, sys, zipfile
source, output = map(pathlib.Path, sys.argv[1:])
required = {'LogcatMini.exe', 'LogcatMini.dll', 'LogcatMini.Core.dll', 'coreclr.dll', 'hostfxr.dll',
            'AppMetadata.jar', 'DeviceInfo.apk', 'Recording/scrcpy.exe', 'Recording/scrcpy-server', '使用说明.txt'}
files = [f for f in sorted(source.rglob('*')) if f.is_file() and f.suffix.lower() != '.pdb']
missing = required.difference(f.relative_to(source).as_posix() for f in files)
if missing:
    raise SystemExit(f'Missing Windows runtime files: {sorted(missing)}')
for f in files:
    if (f.is_symlink() or f.name.lower() in {'adb.exe', 'adbkey', 'adbkey.pub', 'settings.json', 'media.json', 'request-history.json', '.ds_store'}
            or f.suffix.lower() in {'.log', '.png', '.mp4', '.pem', '.key', '.jks', '.keystore', '.pfx'}):
        raise SystemExit(f'Unexpected file in distribution: {f.name}')
exe = (source / 'LogcatMini.exe').read_bytes()
offset = int.from_bytes(exe[60:64], 'little')
if exe[:2] != b'MZ' or exe[offset:offset+6] != bytes.fromhex('50 45 00 00 64 86'):
    raise SystemExit('LogcatMini.exe is not a Windows x64 PE executable')
with zipfile.ZipFile(output, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as z:
    for f in files:
        z.write(f, f.relative_to(source.parent))
digest = hashlib.sha256(output.read_bytes()).hexdigest()
output.with_suffix('.zip.sha256').write_text(digest + '  ' + output.name + '\n')
print(f'{output}\nSHA256 {digest}\n{output.stat().st_size / 1024 / 1024:.1f} MiB')
PY
