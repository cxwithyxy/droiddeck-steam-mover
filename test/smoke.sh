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
echo "== 回归测试：版本 / 特殊字符 / 库去重 / 校验 / 锁 / 回滚 / 清理防护"

# 1. VERSION sync
WANT_VER=$(tr -d '\r\n' < "$HERE/VERSION")
check "VERSION 与脚本一致 ($WANT_VER)" '[ "$("$TOOL" version)" = "dd-move $WANT_VER" ]'

# 2. Special chars: spaces, quotes, $, Chinese, emoji, leading '-', CRLF + space indentation in ACF
WEIRD_DIR="-Weird \$Game's 中文🎮"
mkdir -p "$STEAM_ROOT/steamapps/common/$WEIRD_DIR/empty_dir"
printf 'hello world\n' > "$STEAM_ROOT/steamapps/common/$WEIRD_DIR/a.bin"
ln -s "nonexistent_target" "$STEAM_ROOT/steamapps/common/$WEIRD_DIR/dangling.lnk"
printf '"AppState"\r\n{\r\n    "appid"    "2001"\r\n    "name"     "Game \\"Quoted\\" \$100 中文 🎮"\r\n    "installdir"   "%s"\r\n}\r\n' \
    "$WEIRD_DIR" > "$STEAM_ROOT/steamapps/appmanifest_2001.acf"

KDLG_LINE=$("$TOOL" list --lib 0 --kdialog | grep '^2001	')
check "acf_get 正确解析 CRLF/转义引号/\$/中文/emoji" 'printf "%s" "$KDLG_LINE" | grep -qF "Game \"Quoted\" \$100 中文 🎮"'
"$TOOL" move 2001 --to 1 >/dev/null 2>&1
check "特殊字符与-开头目录迁移成功" '[ -f "$LIB2/steamapps/appmanifest_2001.acf" ] && [ -d "$LIB2/steamapps/common/$WEIRD_DIR/empty_dir" ] && [ -L "$LIB2/steamapps/common/$WEIRD_DIR/dangling.lnk" ]'
"$TOOL" rollback 2001 >/dev/null 2>&1
check "特殊字符游戏回滚成功" '[ -f "$STEAM_ROOT/steamapps/appmanifest_2001.acf" ] && [ ! -e "$LIB2/steamapps/common/$WEIRD_DIR" ]'

# 3. Library discovery: single-line VDF + symlink dedup + BL_STEAM_LIBRARIES JSON
LIB3="$ROOT/lib3"
mkdir -p "$LIB3/steamapps/common" "$LIB3/steamapps/compatdata"
ln -s "$LIB2" "$ROOT/lib2-symlink"
printf '"libraryfolders" { "0" { "path" "%s" } "1" { "path" "%s" } "2" { "path" "%s" "label" "My SD Card" } }\n' \
    "$STEAM_ROOT" "$ROOT/lib2-symlink" "$LIB3" > "$STEAM_ROOT/steamapps/libraryfolders.vdf"
printf '[{"path":"%s","label":"FromJSON"},{"path":"%s","label":"DupLib2"}]\n' "$LIB3" "$LIB2" > "$ROOT/bl_libs.json"
LIB_COUNT=$(BL_STEAM_LIBRARIES="$ROOT/bl_libs.json" "$TOOL" libs --tsv | wc -l)
check "库发现支持单行VDF且符号链接/JSON不去重失败（共3个库）" '[ "$LIB_COUNT" = 3 ]'
check "库发现读取 VDF label" 'BL_STEAM_LIBRARIES="$ROOT/bl_libs.json" "$TOOL" libs --tsv | grep -qF "My SD Card"'
rm -f "$STEAM_ROOT/steamapps/libraryfolders.vdf" "$ROOT/lib2-symlink" "$ROOT/bl_libs.json"

# 4. Multi-game move partial failure + existing destination prefix refusal + invalid appid/installdir
mk_game "$STEAM_ROOT" 2002 "Good Multi" "GoodMulti" 2 1
"$TOOL" move 999999 2002 --to 1 >/dev/null 2>&1
rc_multi=$?
check "多选部分失败返回非零但继续迁移其余游戏" '[ "$rc_multi" != 0 ] && [ -f "$LIB2/steamapps/appmanifest_2002.acf" ]'

mk_game "$STEAM_ROOT" 2003 "Prefix Collision" "PrefixCollision" 2 1
mkdir -p "$LIB2/steamapps/compatdata/2003/existing"
"$TOOL" move 2003 --to 1 >/dev/null 2>&1
rc_pfxcol=$?
check "目标前缀已存在时在复制本体前即拒绝" '[ "$rc_pfxcol" != 0 ] && [ ! -e "$LIB2/steamapps/common/PrefixCollision" ] && [ -d "$STEAM_ROOT/steamapps/compatdata/2003" ]'
rm -rf "$LIB2/steamapps/compatdata/2003"

printf '"AppState"\n{\n\t"appid"\t"2004"\n\t"name"\t"BadDir"\n\t"installdir"\t"../escape"\n}\n' > "$STEAM_ROOT/steamapps/appmanifest_2004.acf"
"$TOOL" move 2004 --to 1 >/dev/null 2>&1
check "拒绝非法 installdir (../escape)" '[ $? != 0 ] && [ -f "$STEAM_ROOT/steamapps/appmanifest_2004.acf" ]'
rm -f "$STEAM_ROOT/steamapps/appmanifest_2004.acf"

"$TOOL" move "../evil" --to 1 >/dev/null 2>&1
check "拒绝非法 appid (../evil)" '[ $? != 0 ]'

# 5. copy_verify catches content corruption, missing empty dir, symlink target change, and sampled large-file corruption
VSRC="$ROOT/vsrc"; VDST="$ROOT/vdst"
mkdir -p "$VSRC/empty" "$VDST/empty"
printf 'AAAA' > "$VSRC/f1.bin"; printf 'AAAB' > "$VDST/f1.bin"
bash -c 'source <(sed "s/^main \"\$@\"$//" "$1"); copy_verify "$2" "$3"' _ "$TOOL" "$VSRC" "$VDST" >/dev/null 2>&1
check "copy_verify 捕获同大小同数量但内容损坏" '[ $? != 0 ]'

printf 'AAAA' > "$VDST/f1.bin"
rmdir "$VDST/empty"
bash -c 'source <(sed "s/^main \"\$@\"$//" "$1"); copy_verify "$2" "$3"' _ "$TOOL" "$VSRC" "$VDST" >/dev/null 2>&1
check "copy_verify 捕获缺失空目录" '[ $? != 0 ]'

mkdir -p "$VDST/empty"
ln -s "target_a" "$VSRC/lnk"; ln -s "target_b" "$VDST/lnk"
bash -c 'source <(sed "s/^main \"\$@\"$//" "$1"); copy_verify "$2" "$3"' _ "$TOOL" "$VSRC" "$VDST" >/dev/null 2>&1
check "copy_verify 捕获符号链接目标不一致" '[ $? != 0 ]'

rm -f "$VDST/lnk"; ln -s "target_a" "$VDST/lnk"
ln "$VSRC/f1.bin" "$VSRC/f1_hard.bin"; ln "$VDST/f1.bin" "$VDST/f1_hard.bin"
truncate -s 300K "$VSRC/sparse.bin"; truncate -s 300K "$VDST/sparse.bin"
bash -c 'source <(sed "s/^main \"\$@\"$//" "$1"); copy_verify "$2" "$3"' _ "$TOOL" "$VSRC" "$VDST" >/dev/null 2>&1
check "copy_verify 对硬链接/稀疏文件/悬空符号链接正常通过" '[ $? = 0 ]'

# Large-file sampled verify (force DD_MOVE_VERIFY_FULL_MAX=0): flip 1 byte at tail of 300K file
printf 'Z' | dd of="$VDST/sparse.bin" bs=1 seek=307190 conv=notrunc status=none
DD_MOVE_VERIFY_FULL_MAX=0 bash -c 'source <(sed "s/^main \"\$@\"$//" "$1"); copy_verify "$2" "$3"' _ "$TOOL" "$VSRC" "$VDST" >/dev/null 2>&1
check "copy_verify 大文件采样校验捕获尾部字节篡改" '[ $? != 0 ]'

# 6. Concurrency lock & read-only STATE_DIR
mk_game "$STEAM_ROOT" 2005 "LockGame" "LockGame" 2 0
if command -v flock >/dev/null 2>&1; then
    (
        exec 9>"$DD_MOVE_STATE/dd-move.lock"
        flock -x 9
        "$TOOL" move 2005 --to 1 >/dev/null 2>&1
        exit $?
    )
    check "并发实例被文件锁拒绝" '[ $? != 0 ] && [ ! -e "$LIB2/steamapps/common/LockGame" ]'
fi

RO_STATE="$ROOT/ro_state"
mkdir -p "$RO_STATE/journals"
chmod 555 "$RO_STATE/journals" "$RO_STATE"
DD_MOVE_STATE="$RO_STATE" "$TOOL" move 2005 --to 1 >/dev/null 2>&1
rc_ro=$?
chmod 755 "$RO_STATE" "$RO_STATE/journals"
check "STATE_DIR 只读时在复制前报错退出且不动文件" '[ "$rc_ro" != 0 ] && [ ! -e "$LIB2/steamapps/common/LockGame" ]'

# 7. Rollback intermediate states
# 7a: rollback after --delete-source restores body directly into src without leaving temp dirs
mk_game "$STEAM_ROOT" 2006 "RestoreBody" "RestoreBody" 3 1
"$TOOL" move 2006 --to 1 --delete-source >/dev/null 2>&1
"$TOOL" rollback 2006 >/dev/null 2>&1
check "删除源后回滚：本体拷回源且目标已清" '[ -d "$STEAM_ROOT/steamapps/common/RestoreBody" ] && [ ! -e "$LIB2/steamapps/common/RestoreBody" ] && [ -f "$STEAM_ROOT/steamapps/appmanifest_2006.acf" ] && [ -d "$STEAM_ROOT/steamapps/compatdata/2006/pfx" ]'

# 7b: rollback from STEP=start with half-copied dst body and temp dir
mk_game "$STEAM_ROOT" 2007 "HalfCopy" "HalfCopy" 2 1
mkdir -p "$LIB2/steamapps/common/HalfCopy" "$LIB2/steamapps/common/.dd-move-tmp-HalfCopy" "$LIB2/steamapps/compatdata/.dd-move-tmp-2007"
printf 'partial' > "$LIB2/steamapps/common/HalfCopy/partial.bin"
cat > "$DD_MOVE_STATE/journals/2007.journal" <<EOF
APPID=2007
NAME=HalfCopy
INSTALLDIR=HalfCopy
SRC=$STEAM_ROOT
DST=$LIB2
PREFIX=1
BODY_COPIED=0
PREFIX_MOVED=0
ACF_MOVED=0
SOURCE_DELETED=0
STEP=start
TS=1
TOOL=$WANT_VER
EOF
"$TOOL" rollback 2007 >/dev/null 2>&1
check "STEP=start 中断态回滚清理半截目标和临时目录" '[ ! -e "$LIB2/steamapps/common/HalfCopy" ] && [ ! -e "$LIB2/steamapps/common/.dd-move-tmp-HalfCopy" ] && [ ! -e "$LIB2/steamapps/compatdata/.dd-move-tmp-2007" ] && [ -d "$STEAM_ROOT/steamapps/common/HalfCopy" ]'

# 7c: crash right after prefix moved (before J_PREFIX_MOVED=1 written)
mk_game "$STEAM_ROOT" 2008 "CrashPfx" "CrashPfx" 2 1
cp -a "$STEAM_ROOT/steamapps/common/CrashPfx" "$LIB2/steamapps/common/CrashPfx"
mv "$STEAM_ROOT/steamapps/compatdata/2008" "$LIB2/steamapps/compatdata/2008"
cat > "$DD_MOVE_STATE/journals/2008.journal" <<EOF
APPID=2008
NAME=CrashPfx
INSTALLDIR=CrashPfx
SRC=$STEAM_ROOT
DST=$LIB2
PREFIX=1
BODY_COPIED=1
PREFIX_MOVED=0
ACF_MOVED=0
SOURCE_DELETED=0
STEP=body_copied
TS=1
TOOL=$WANT_VER
EOF
"$TOOL" rollback 2008 >/dev/null 2>&1
check "前缀已移但日志未落盘时回滚仍能还原前缀" '[ -d "$STEAM_ROOT/steamapps/compatdata/2008/pfx" ] && [ ! -e "$LIB2/steamapps/compatdata/2008" ] && [ ! -e "$LIB2/steamapps/common/CrashPfx" ]'

# 7d: acf moved & user deleted BOTH src_body and dst_body -> rollback warns & returns non-zero (no silent success)
mk_game "$STEAM_ROOT" 2009 "Vanished" "Vanished" 2 1
"$TOOL" move 2009 --to 1 --delete-source >/dev/null 2>&1
rm -rf "$LIB2/steamapps/common/Vanished"
"$TOOL" rollback 2009 >/dev/null 2>&1
rc_van=$?
check "源和目标本体都丢失时回滚返回非零而非假成功（且抢救前缀）" '[ "$rc_van" != 0 ] && [ -d "$STEAM_ROOT/steamapps/compatdata/2009/pfx" ]'

# 7e: multi-game rollback continues after missing journal
mk_game "$STEAM_ROOT" 2010 "MultiRB" "MultiRB" 2 0
"$TOOL" move 2010 --to 1 >/dev/null 2>&1
"$TOOL" rollback 999999 2010 >/dev/null 2>&1
rc_mrb=$?
check "多选 rollback 遇到无日志项不中断其余游戏" '[ "$rc_mrb" != 0 ] && [ -f "$STEAM_ROOT/steamapps/appmanifest_2010.acf" ] && [ ! -e "$LIB2/steamapps/common/MultiRB" ]'

# 8. Cleanup safety protections
# 8a: empty INSTALLDIR in corrupted journal MUST NOT wipe steamapps/common
cat > "$DD_MOVE_STATE/journals/2011.journal" <<EOF
APPID=2011
NAME=Corrupt
INSTALLDIR=
SRC=$STEAM_ROOT
DST=$LIB2
PREFIX=0
BODY_COPIED=1
PREFIX_MOVED=0
ACF_MOVED=1
SOURCE_DELETED=0
STEP=done
TS=1
TOOL=$WANT_VER
EOF
printf '"AppState"\n{\n\t"appid"\t"2011"\n\t"installdir"\t""\n}\n' > "$LIB2/steamapps/appmanifest_2011.acf"
"$TOOL" cleanup 2011 >/dev/null 2>&1
check "cleanup 拒绝空 INSTALLDIR 防止误删 steamapps/common" '[ $? != 0 ] && [ -d "$STEAM_ROOT/steamapps/common/Brotato" ]'
rm -f "$LIB2/steamapps/appmanifest_2011.acf" "$DD_MOVE_STATE/journals/2011.journal"

# 8b: cleanup refuses incomplete STEP, duplicate src acf, and empty dst body
mk_game "$STEAM_ROOT" 2012 "GuardClean" "GuardClean" 2 0
"$TOOL" move 2012 --to 1 >/dev/null 2>&1
check "status --tsv 第 6 列清理前为 0" '[ "$("$TOOL" status --tsv 2012 | awk -F"\t" "{print \$6}")" = "0" ]'
cp "$LIB2/steamapps/appmanifest_2012.acf" "$STEAM_ROOT/steamapps/appmanifest_2012.acf"
"$TOOL" cleanup 2012 >/dev/null 2>&1
check "cleanup 拒绝源库仍有 acf 的情况" '[ $? != 0 ] && [ -d "$STEAM_ROOT/steamapps/common/GuardClean" ]'
rm -f "$STEAM_ROOT/steamapps/appmanifest_2012.acf"
rm -rf "$LIB2/steamapps/common/GuardClean"/*
"$TOOL" cleanup 2012 >/dev/null 2>&1
check "cleanup 拒绝目标目录为空的情况" '[ $? != 0 ] && [ -d "$STEAM_ROOT/steamapps/common/GuardClean" ]'
cp -a "$STEAM_ROOT/steamapps/common/GuardClean/." "$LIB2/steamapps/common/GuardClean/"
"$TOOL" cleanup 2012 >/dev/null 2>&1
check "cleanup 正常完成后 status --tsv 第 6 列变为 1" '[ $? = 0 ] && [ ! -e "$STEAM_ROOT/steamapps/common/GuardClean" ] && [ "$("$TOOL" status --tsv 2012 | awk -F"\t" "{print \$6}")" = "1" ]'

# 9. avail_bytes busybox df -Pk fallback + 0 bytes free enforcement
STUBBIN="$ROOT/stubbin"
mkdir -p "$STUBBIN"
cat > "$STUBBIN/df" <<'EOS'
#!/bin/bash
for a in "$@"; do
    case "$a" in --output=*|-B*) exit 1 ;; esac
done
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/fake 1000 1000 0 100%% /mnt\n'
EOS
chmod +x "$STUBBIN/df"
mk_game "$STEAM_ROOT" 2013 "NoSpace" "NoSpace" 2 0
PATH="$STUBBIN:$PATH" "$TOOL" move 2013 --to 1 >/dev/null 2>&1
check "busybox df 回退且可用空间为 0 时拒绝迁移" '[ $? != 0 ] && [ ! -e "$LIB2/steamapps/common/NoSpace" ]'

echo
printf '结果: %s 通过, %s 失败  (临时目录 %s)\n' "$pass" "$fail" "$ROOT"
[ "$fail" = 0 ] && rm -rf "$ROOT"
exit $([ "$fail" = 0 ] && echo 0 || echo 1)
