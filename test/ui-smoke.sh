#!/bin/bash
# test/ui-smoke.sh — drive dd-move-ui.sh end to end with a stub kdialog/konsole.
#
# The UI is where the argument-shape bugs live (kdialog wants "-checklist text tag label off ..."),
# and a wrong shape shows up as a game id glued to its label. This test checks both the argv shape
# and the migration that results from a scripted run.
set -uo pipefail

HERE=$(cd "$(dirname "$0")/.." && pwd)
ROOT=$(mktemp -d /tmp/ddmove-ui.XXXXXX)
BIN="$ROOT/bin"
export STEAM_ROOT="$ROOT/Steam"
export DD_MOVE_STATE="$ROOT/state"
export DD_MOVE_TOOL="$HERE/src/dd-move.sh"
export KD_LOG="$ROOT/kdialog.log"
export KD_N="$ROOT/kdialog.n"
export KD_RESP="$ROOT/responses"

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad() { fail=$((fail+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

mkdir -p "$BIN" "$ROOT/Steam/steamapps/common" "$ROOT/Steam/steamapps/compatdata" "$ROOT/Steam/config"
LIB2="$ROOT/lib2"
mkdir -p "$LIB2/steamapps/common" "$LIB2/steamapps/compatdata"

mk_game() {   # <lib> <appid> <name> <dir> <files>
    local lib="$1" id="$2" name="$3" dir="$4" n="$5" i
    mkdir -p "$lib/steamapps/common/$dir"
    for i in $(seq 1 "$n"); do printf 'x%s\n' "$i" > "$lib/steamapps/common/$dir/f$i.bin"; done
    printf '"AppState"\n{\n\t"appid"\t\t"%s"\n\t"name"\t\t"%s"\n\t"StateFlags"\t\t"4"\n\t"installdir"\t\t"%s"\n}\n' \
        "$id" "$name" "$dir" > "$lib/steamapps/appmanifest_$id.acf"
    mkdir -p "$lib/steamapps/compatdata/$id/pfx/drive_c/users/steamuser"
    printf 'save\n' > "$lib/steamapps/compatdata/$id/pfx/drive_c/users/steamuser/save.dat"
}

printf '"libraryfolders"\n{\n\t"0"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n\t"1"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n}\n' \
    "$STEAM_ROOT" "$LIB2" > "$STEAM_ROOT/config/libraryfolders.vdf"

mk_game "$STEAM_ROOT" 1147890 "Bonfire Peaks" "Bonfire Peaks" 3
mk_game "$STEAM_ROOT" 555 "Bob's Game: Deluxe" "Bobs Game Deluxe" 2

# ---- stub kdialog: logs argv with | separators, answers from a script
cat > "$BIN/kdialog" <<'EOS'
#!/bin/bash
printf '%s|' "$@" >> "$KD_LOG"; printf '\n' >> "$KD_LOG"
n=$(cat "$KD_N" 2>/dev/null || echo 0); n=$((n + 1)); printf '%s' "$n" > "$KD_N"
resp=$(sed -n "${n}p" "$KD_RESP")
case "$resp" in
    "") exit 1 ;;                       # ran out of script -> cancel
    __CANCEL__) exit 1 ;;
    __YES__|__OK__) exit 0 ;;
    *) printf '%s\n' "$resp"; exit 0 ;;
esac
EOS

cat > "$BIN/konsole" <<'EOS'
#!/bin/bash
while [ $# -gt 0 ]; do
    if [ "$1" = "-e" ]; then shift; exec "$@"; fi
    shift
done
exit 1
EOS
chmod +x "$BIN/kdialog" "$BIN/konsole"

echo "== UI 端到端（stub kdialog/konsole）"
# menu -> move; src lib 0; pick appid; dst lib 1; yes; msgbox; menu -> exit
cat > "$KD_RESP" <<'EOS'
1
0
1147890
1
__YES__
__OK__
0
EOS

PATH="$BIN:$PATH" bash "$HERE/src/dd-move-ui.sh" >"$ROOT/ui.out" 2>&1
rc=$?
check "UI 正常退出" '[ "$rc" = 0 ]'

echo "--- kdialog 收到的 argv"
sed 's/|/ | /g' "$KD_LOG" | sed 's/^/    /'

if grep -qF '|1147890|' "$KD_LOG"; then ok "checklist 的 tag 是单独的 argv"; else bad "checklist 的 tag 是单独的 argv"; fi
if grep -qF '|1147890|Bonfire Peaks  ·  Bonfire Peaks|off|' "$KD_LOG"; then
    ok "checklist 三件套顺序正确（tag/label/off）"
else
    bad "checklist 三件套顺序正确（tag/label/off）"
fi
if grep -qF "|555|Bob's Game: Deluxe  ·  Bobs Game Deluxe|off|" "$KD_LOG"; then
    ok "带空格与撇号的游戏名原样保留"
else
    bad "带空格与撇号的游戏名原样保留"
fi
if grep -q 'no appmanifest' "$ROOT/ui.out"; then bad "迁移过程无 appid 解析错误"; else ok "迁移过程无 appid 解析错误"; fi

check "本体已迁移"     '[ -d "$LIB2/steamapps/common/Bonfire Peaks" ]'
check "前缀已迁移"     '[ -f "$LIB2/steamapps/compatdata/1147890/pfx/drive_c/users/steamuser/save.dat" ]'
check "acf 已迁移"     '[ -f "$LIB2/steamapps/appmanifest_1147890.acf" ]'

echo "== UI 回滚"
cat > "$KD_RESP" <<'EOS'
3
1147890
__YES__
__OK__
0
EOS
rm -f "$KD_N"
PATH="$BIN:$PATH" bash "$HERE/src/dd-move-ui.sh" >"$ROOT/ui2.out" 2>&1
check "回滚后 acf 回源" '[ -f "$STEAM_ROOT/steamapps/appmanifest_1147890.acf" ]'
check "回滚后前缀回源" '[ -d "$STEAM_ROOT/steamapps/compatdata/1147890/pfx" ]'
check "回滚后目标副本删除" '[ ! -e "$LIB2/steamapps/common/Bonfire Peaks" ]'

echo "== Steam 在跑时必须拒绝"
cat > "$BIN/pgrep" <<'EOS'
#!/bin/bash
exit 0
EOS
chmod +x "$BIN/pgrep"
cat > "$KD_RESP" <<'EOS'
1
__CANCEL__
EOS
rm -f "$KD_N"
PATH="$BIN:$PATH" bash "$HERE/src/dd-move-ui.sh" >"$ROOT/ui3.out" 2>&1
check "拒绝执行并提示 Steam 正在运行" "grep -q 'Steam 正在运行' '$KD_LOG'"
check "拒绝后什么都没动" '[ -f "$STEAM_ROOT/steamapps/appmanifest_1147890.acf" ]'
rm -f "$BIN/pgrep"

echo
printf '结果: %s 通过, %s 失败  (临时目录 %s)\n' "$pass" "$fail" "$ROOT"
[ "$fail" = 0 ] && rm -rf "$ROOT"
exit $([ "$fail" = 0 ] && echo 0 || echo 1)
