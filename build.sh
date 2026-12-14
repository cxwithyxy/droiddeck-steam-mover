#!/bin/bash
# build.sh — assemble an AppImage for DroidDeck's "Add app -> GitHub / file" importer.
#
#   ./build.sh                      # aarch64 (what DroidDeck installs natively)
#   ./build.sh --arch x86_64        # runs through FEX on the device
#   ./build.sh --runtime /path/to/runtime-aarch64
#
# No appimagetool and no cross toolchain: an AppImage type 2 is the type-2 runtime with a squashfs
# appended to it. DroidDeck's importer runs `--appimage-extract`, which the type-2 runtime supports.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
NAME="droiddeck-steam-mover"
VERSION=$(cat "$HERE/VERSION" 2>/dev/null || echo 0.0.0)
ARCH="aarch64"
RUNTIME=""
PROXY="${PROXY:-}"

while [ $# -gt 0 ]; do
    case "$1" in
        --arch) ARCH="$2"; shift ;;
        --version) VERSION="$2"; shift ;;
        --runtime) RUNTIME="$2"; shift ;;
        --proxy) PROXY="$2"; shift ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

case "$ARCH" in
    aarch64|arm64) ARCH=aarch64 ;;
    x86_64|amd64)  ARCH=x86_64 ;;
    *) echo "unsupported arch: $ARCH" >&2; exit 2 ;;
esac

BUILD="$HERE/build"
APPDIR="$BUILD/AppDir-$ARCH"
OUTDIR="$HERE/out"
RTCACHE="$BUILD/runtime-$ARCH"
mkdir -p "$BUILD" "$OUTDIR"

echo "== $NAME $VERSION ($ARCH)"

command -v mksquashfs >/dev/null || { echo "mksquashfs not found (install squashfs-tools)" >&2; exit 1; }

if [ -z "$RUNTIME" ]; then
    if [ ! -s "$RTCACHE" ]; then
        echo "-> 下载 type2 runtime ($ARCH)"
        url="https://github.com/AppImage/type2-runtime/releases/download/continuous/runtime-$ARCH"
        if [ -n "$PROXY" ]; then
            curl -fSL --retry 3 --max-time 120 -x "$PROXY" -o "$RTCACHE.part" "$url"
        else
            curl -fSL --retry 3 --max-time 120 -o "$RTCACHE.part" "$url"
        fi
        mv "$RTCACHE.part" "$RTCACHE"
    else
        echo "-> 使用缓存的 runtime: $RTCACHE"
    fi
    RUNTIME="$RTCACHE"
fi
[ -s "$RUNTIME" ] || { echo "runtime is empty: $RUNTIME" >&2; exit 1; }

echo "-> 组装 AppDir"
rm -rf "$APPDIR"
mkdir -p "$APPDIR/usr/share/dd-move" \
         "$APPDIR/usr/share/icons/hicolor/256x256/apps" \
         "$APPDIR/usr/share/applications"

install -m 0755 "$HERE/appdir/AppRun"                       "$APPDIR/AppRun"
install -m 0644 "$HERE/appdir/$NAME.desktop"                "$APPDIR/$NAME.desktop"
install -m 0644 "$HERE/appdir/$NAME.desktop"                "$APPDIR/usr/share/applications/$NAME.desktop"
install -m 0644 "$HERE/appdir/$NAME.png"                    "$APPDIR/$NAME.png"
install -m 0644 "$HERE/appdir/$NAME.png"                    "$APPDIR/usr/share/icons/hicolor/256x256/apps/$NAME.png"
install -m 0755 "$HERE/src/dd-move.sh"                      "$APPDIR/usr/share/dd-move/dd-move.sh"
install -m 0755 "$HERE/src/dd-move-ui.sh"                   "$APPDIR/usr/share/dd-move/dd-move-ui.sh"
install -m 0644 "$HERE/README.md"                           "$APPDIR/usr/share/dd-move/README.md" 2>/dev/null || true
printf '%s\n' "$VERSION" > "$APPDIR/usr/share/dd-move/VERSION"

echo "-> mksquashfs"
rm -f "$BUILD/$ARCH.squashfs"
mksquashfs "$APPDIR" "$BUILD/$ARCH.squashfs" \
    -root-owned -noappend -comp gzip -no-progress -quiet

TARGET="$OUTDIR/$NAME-$VERSION-$ARCH.AppImage"
cat "$RUNTIME" "$BUILD/$ARCH.squashfs" > "$TARGET"
chmod 0755 "$TARGET"

echo "-> 校验"
python3 - "$TARGET" "$ARCH" <<'PY'
import sys
path, arch = sys.argv[1], sys.argv[2]
want = {"aarch64": 183, "x86_64": 62}[arch]
d = open(path, "rb").read(20)
ok_elf = d[:4] == b"\x7fELF"
ok_magic = d[8:11] == b"AI\x02"
machine = d[18] | (d[19] << 8)
print(f"   ELF={ok_elf}  magic={d[8:11]!r}  machine={machine}  (want {want})")
sys.exit(0 if ok_elf and ok_magic and machine == want else 1)
PY

echo
ls -lh "$TARGET" | awk '{print "   输出: " $9 "  (" $5 ")"}'
echo "   安装: DroidDeck -> 添加应用 -> GitHub（选这个 release）或直接选文件"
