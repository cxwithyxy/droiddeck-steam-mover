#!/bin/bash
# test/smoke.sh — 用假库验证 dd-move.sh 的全部行为。不碰真实 Steam。
set -uo pipefail

HERE=$(cd "$(dirname "$0")/.." && pwd)
TOOL="$HERE/src/dd-move.sh"
ROOT=$(mktemp -d /tmp/ddmove-test.XXXXXX)
export STEAM_ROOT="$ROOT/Steam"
export DD_MOVE_STATE="$ROOT/state"

pass=0; fail=0
ok()   { pass=$((pass+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad()  { fail=$((fail+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

mk_game() {  # <lib> <appid> <name> <dir> <files> <with_prefix>
    local lib="$1" id="$2" name="$3" dir="$4" n="$5" pfx="${6:-1}"
    mkdir -p "$lib/steamapps/common/$dir/sub"
    local i
    for i in $(seq 1 "$n"); do printf 'data-%s-%s\n' "$i" "$(head -c 200 /dev/zero | tr '\0' 'x')" > "$lib/steamapps/common/$dir/sub/f$i.bin"; done
    printf '{"AppState"\n{\n\t"appid"\t\t"%s"\n\t"Universe"\t\t"1"\n\t"name"\t\t"%s"\n\t"StateFlags"\t\t"4"\n\t"installdir"\t\t"%s"\n}}\n' \
        "$id" "$name" "$dir" > "$lib/steamapps/appmanifest_$id.acf"
    if [ "$pfx" = 1 ]; then
        mkdir -p "$lib/steamapps/compatdata/$id/pfx/drive_c/windows/system32/DriverStore/FileRepository/igd_faux.inf_1"
        printf 'dll\n' > "$lib/steamapps/compatdata/$id/pfx/drive_c/windows/system32/DriverStore/FileRepository/igd_faux.inf_1/igd10iumd64.dll"
        mkdir -p "$lib/steamapps/compatdata/$id/pfx/drive_c/users/steamuser"
        printf 'save\n' > "$lib/steamapps/compatdata/$id/pfx/drive_c/users/steamuser/save.dat"
    fi
}

echo "== 准备假环境 $ROOT"
mkdir -p "$STEAM_ROOT/steamapps/common" "$STEAM_ROOT/steamapps/compatdata" "$STEAM_ROOT/config"
LIB2="$ROOT/lib2"
mkdir -p "$LIB2/steamapps/common" "$LIB2/steamapps/compatdata"
cat > "$STEAM_ROOT/config/libraryfolders.vdf" <<EOF
"libraryfolders"
{
	"0"
	{
		"path"		"$STEAM_ROOT"
	}
	"1"
	{
		"path"		"$LIB2"
	}
}
EOF

mk_game "$STEAM_ROOT" 1942280 "Brotato" "Brotato" 5 1
mk_game "$STEAM_ROOT" 1617400 "Some Game: Deluxe" "Some Game Deluxe" 3 0
mk_game "$LIB2" 499170 "Already Moved" "AlreadyMoved" 2 1

echo "-- libs"
"$TOOL" libs || bad "libs 失败"
echo "-- list"
"$TOOL" list
echo "-- list --tsv"
TSV=$("$TOOL" list --tsv)
check "tsv 有 3 行" '[ "$(printf "%s\n" "$TSV" | grep -c .)" = 3 ]'

echo "-- preflight"
"$TOOL" preflight | sed 's/^/   /'

echo "-- dry-run 不动文件"
BEFORE=$(find "$STEAM_ROOT" "$LIB2" | wc -l)
"$TOOL" move 1942280 --to 1 --dry-run | sed 's/^/   /'
check "dry-run 后文件数不变" '[ "$(find "$STEAM_ROOT" "$LIB2" | wc -l)" = "$BEFORE" ]'

echo "-- 迁移无前缀的游戏"
"$TOOL" move 1617400 --to 1 | sed 's/^/   /'
check "acf 已到目标" '[ -f "$LIB2/steamapps/appmanifest_1617400.acf" ]'
check "acf 已离开源" '[ ! -f "$STEAM_ROOT/steamapps/appmanifest_1617400.acf" ]'
check "本体在目标"   '[ -d "$LIB2/steamapps/common/Some Game Deluxe" ]'
check "源副本保留"   '[ -d "$STEAM_ROOT/steamapps/common/Some Game Deluxe" ]'

echo "-- 迁移带前缀的游戏"
"$TOOL" move 1942280 --to 1 | sed 's/^/   /'
check "前缀已到目标" '[ -d "$LIB2/steamapps/compatdata/1942280/pfx/drive_c/windows/system32/DriverStore/FileRepository/igd_faux.inf_1" ]'
check "存档跟着走"   '[ -f "$LIB2/steamapps/compatdata/1942280/pfx/drive_c/users/steamuser/save.dat" ]'
check "前缀离开源"   '[ ! -e "$STEAM_ROOT/steamapps/compatdata/1942280" ]'
check "本体字节一致" '[ "$(find "$LIB2/steamapps/common/Brotato" -type f -printf "%s\n" | awk "{s+=\$1}END{print s}")" = "$(find "$STEAM_ROOT/steamapps/common/Brotato" -type f -printf "%s\n" | awk "{s+=\$1}END{print s}")" ]'

echo "-- 拒绝重复迁移 / 目标已存在"
out=$("$TOOL" move 1942280 --to 1 2>&1)
case "$out" in *'already in'*) ok "拒绝重复迁移" ;; *) bad "拒绝重复迁移: $out" ;; esac

echo "-- status"
"$TOOL" status | sed 's/^/   /'

echo "-- rollback 1942280"
"$TOOL" rollback 1942280 | sed 's/^/   /'
check "acf 回到源"     '[ -f "$STEAM_ROOT/steamapps/appmanifest_1942280.acf" ]'
check "前缀回到源"     '[ -d "$STEAM_ROOT/steamapps/compatdata/1942280/pfx" ]'
check "目标副本已删"   '[ ! -e "$LIB2/steamapps/common/Brotato" ]'
check "源本体还在"     '[ -d "$STEAM_ROOT/steamapps/common/Brotato" ]'

echo "-- cleanup"
"$TOOL" move 1617400 --to 0 >/dev/null 2>&1
"$TOOL" move 1617400 --to 1 --dry-run >/dev/null 2>&1
"$TOOL" cleanup 1617400 --dry-run | sed 's/^/   /'
"$TOOL" cleanup 1617400 | sed 's/^/   /'
check "源副本已清理" '[ ! -e "$STEAM_ROOT/steamapps/common/Some Game Deluxe" ]'
check "目标本体还在" '[ -d "$LIB2/steamapps/common/Some Game Deluxe" ]'

echo "-- --delete-source"
mk_game "$STEAM_ROOT" 777 "Throwaway" "Throwaway" 2 0
mount | grep -q " /dev/shm " && echo "   (跨设备测试可用)"
"$TOOL" move 777 --to 1 --delete-source | sed 's/^/   /'
check "源本体已删"     '[ ! -e "$STEAM_ROOT/steamapps/common/Throwaway" ]'
check "目标本体存在"   '[ -d "$LIB2/steamapps/common/Throwaway" ]'

echo
echo "== 跨设备迁移（cp 路径）"
if [ -d /dev/shm ] && [ "$(stat -c %d /dev/shm)" != "$(stat -c %d "$ROOT")" ]; then
    XROOT=$(mktemp -d /dev/shm/ddmove-x.XXXXXX)
    XLIB="$XROOT/lib"
    mkdir -p "$XLIB/steamapps/common" "$XLIB/steamapps/compatdata"
    OLD_ROOT="$STEAM_ROOT"; OLD_STATE="$DD_MOVE_STATE"
    export STEAM_ROOT="$OLD_ROOT"; export DD_MOVE_STATE="$XROOT/state"
    printf '"libraryfolders"\n{\n\t"0"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n\t"1"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n}\n' \
        "$STEAM_ROOT" "$XLIB" > "$STEAM_ROOT/steamapps/libraryfolders.vdf"
    mk_game "$STEAM_ROOT" 888 "Across" "Across" 4 1
    cp -a "$STEAM_ROOT/steamapps/compatdata/888/pfx" /tmp/.pfx-orig-888 2>/dev/null
    "$TOOL" move 888 --to "$XLIB" | sed 's/^/   /'
    check "跨设备：acf 已到目标" '[ -f "$XLIB/steamapps/appmanifest_888.acf" ]'
    check "跨设备：本体文件数一致" '[ "$(find "$XLIB/steamapps/common/Across" -type f | wc -l)" = 4 ]'
    check "跨设备：前缀成了实体文件" '[ -f "$XLIB/steamapps/compatdata/888/pfx/drive_c/windows/system32/DriverStore/FileRepository/igd_faux.inf_1/igd10iumd64.dll" ]'
    check "跨设备：源前缀已清" '[ ! -e "$STEAM_ROOT/steamapps/compatdata/888" ]'
    check "跨设备：没有残留临时目录" '[ -z "$(find "$XLIB/steamapps/compatdata" -maxdepth 1 -name .dd-move-tmp-*)" ]'
    rm -rf "$XROOT" /tmp/.pfx-orig-888 "$STEAM_ROOT/steamapps/libraryfolders.vdf"
    export STEAM_ROOT="$OLD_ROOT"; export DD_MOVE_STATE="$OLD_STATE"
else
    echo "   跳过（/dev/shm 不可用或同一设备）"
fi

echo
printf '结果: %s 通过, %s 失败  (临时目录 %s)\n' "$pass" "$fail" "$ROOT"
[ "$fail" = 0 ] && rm -rf "$ROOT"
exit $([ "$fail" = 0 ] && echo 0 || echo 1)
