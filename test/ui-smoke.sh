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
export KD_TEXTBOX_DUMP="$ROOT/textbox.dump"
export KONSOLE_LOG="$ROOT/konsole.log"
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

# ---- stub kdialog: logs argv with | separators, dumps --textbox content, answers from a script
cat > "$BIN/kdialog" <<'EOS'
#!/bin/bash
printf '%s|' "$@" >> "$KD_LOG"; printf '\n' >> "$KD_LOG"
# Capture --textbox file contents before tmpdir gets cleaned up
prev=""
for a in "$@"; do
    if [ "$prev" = "--textbox" ] && [ -f "$a" ]; then
        cat "$a" > "$KD_TEXTBOX_DUMP"
    fi
    if [ "$a" = "--passivepopup" ]; then
        exit 0
    fi
    prev="$a"
done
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
printf '%s|' "$@" >> "$KONSOLE_LOG"; printf '\n' >> "$KONSOLE_LOG"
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
check "konsole 不带 --hold（完成后自动关窗）" '! grep -q -- "--hold" "$KONSOLE_LOG" && grep -q -- "--nofork" "$KONSOLE_LOG"'
check "成功路径不要求手动关窗且直接弹 msgbox（无多余 textbox）" '! grep -q "关掉这个窗口" "$ROOT/ui.out" && grep -q -- "--msgbox|迁移完成" "$KD_LOG" && ! grep -q -- "--textbox" "$KD_LOG"'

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

echo "== 回归：>2 个库时 radiolist 选中与排除逻辑"
LIB3="$ROOT/lib3"
mkdir -p "$LIB3/steamapps/common" "$LIB3/steamapps/compatdata"
printf '"libraryfolders"\n{\n\t"0"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n\t"1"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n\t"2"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n}\n' \
    "$STEAM_ROOT" "$LIB2" "$LIB3" > "$STEAM_ROOT/config/libraryfolders.vdf"
: > "$KD_LOG"; rm -f "$KD_N"
cat > "$KD_RESP" <<'EOS'
1
0
1147890
2
__CANCEL__
0
EOS
PATH="$BIN:$PATH" bash "$HERE/src/dd-move-ui.sh" >"$ROOT/ui4.out" 2>&1
check "3库源选择：首个 on 其余 off" "grep -qE -- '--radiolist\|游戏现在在哪个库？\|0\|[^|]+\|on\|1\|[^|]+\|off\|2\|[^|]+\|off\|' '$KD_LOG'"
check "3库目标选择（排除0）：库1为 on 库2为 off" "grep -qE -- '--radiolist\|迁移到哪个库？\|1\|[^|]+\|on\|2\|[^|]+\|off\|' '$KD_LOG'"
check "取消确认后零改动" '[ -f "$STEAM_ROOT/steamapps/appmanifest_1147890.acf" ] && [ ! -e "$LIB3/steamapps/common/Bonfire Peaks" ]'

echo "== 回归：所有库 0 游戏时的 preflight 提示"
EMPTY_ROOT="$ROOT/empty_env"
mkdir -p "$EMPTY_ROOT/Steam/steamapps/common" "$EMPTY_ROOT/Steam/config" "$EMPTY_ROOT/lib2/steamapps/common"
printf '"libraryfolders" { "0" { "path" "%s" } "1" { "path" "%s" } }\n' \
    "$EMPTY_ROOT/Steam" "$EMPTY_ROOT/lib2" > "$EMPTY_ROOT/Steam/config/libraryfolders.vdf"
: > "$KD_LOG"; rm -f "$KD_N"
cat > "$KD_RESP" <<'EOS'
1
__OK__
0
EOS
STEAM_ROOT="$EMPTY_ROOT/Steam" DD_MOVE_STATE="$EMPTY_ROOT/state" PATH="$BIN:$PATH" \
    bash "$HERE/src/dd-move-ui.sh" >"$ROOT/ui5.out" 2>&1
check "0 游戏时给出明确提示并回到主菜单" "grep -q '没有检测到已安装的游戏' '$KD_LOG'"

echo "== 回归：大清单分页/筛选（防 ARG_MAX 溢出）"
BIG_ROOT="$ROOT/big_env"
mkdir -p "$BIG_ROOT/Steam/steamapps/common" "$BIG_ROOT/Steam/config" "$BIG_ROOT/lib2/steamapps/common"
printf '"libraryfolders" { "0" { "path" "%s" } "1" { "path" "%s" } }\n' \
    "$BIG_ROOT/Steam" "$BIG_ROOT/lib2" > "$BIG_ROOT/Steam/config/libraryfolders.vdf"
for n in $(seq 1 120); do
    printf '"AppState"\n{\n\t"appid"\t"%d"\n\t"name"\t"Bulk Game %03d"\n\t"installdir"\t"BulkGame%03d"\n}\n' \
        "$((10000 + n))" "$n" "$n" > "$BIG_ROOT/Steam/steamapps/appmanifest_$((10000 + n)).acf"
    mkdir -p "$BIG_ROOT/Steam/steamapps/common/BulkGame$(printf '%03d' "$n")"
done
: > "$KD_LOG"; rm -f "$KD_N"
cat > "$KD_RESP" <<'EOS'
1
0
Bulk Game 099
10099
1
__CANCEL__
0
EOS
STEAM_ROOT="$BIG_ROOT/Steam" DD_MOVE_STATE="$BIG_ROOT/state" DD_MOVE_PAGE_SIZE=50 PATH="$BIN:$PATH" \
    bash "$HERE/src/dd-move-ui.sh" >"$ROOT/ui6.out" 2>&1
check "超过 PAGE_SIZE 时先弹出筛选输入框" "grep -q -- '--inputbox' '$KD_LOG'"
check "筛选后 checklist 仅含匹配项（10099）且不含未匹配项" "grep -qF '|10099|Bulk Game 099  ·  BulkGame099|off|' '$KD_LOG' && ! grep -qF '|10001|' '$KD_LOG'"

echo "== 回归：konsole 启动失败回退 & 中途关窗不误报成功"
# Case A: konsole exits 0 without executing run.sh -> notifies user, falls back to direct run, succeeds
cat > "$BIN/konsole" <<'EOS'
#!/bin/bash
exit 0
EOS
chmod +x "$BIN/konsole"
: > "$KD_LOG"; : > "$KD_TEXTBOX_DUMP"; rm -f "$KD_N"
cat > "$KD_RESP" <<'EOS'
1
0
1147890
1
__YES__
__OK__
__OK__
0
EOS
PATH="$BIN:$PATH" bash "$HERE/src/dd-move-ui.sh" >"$ROOT/ui7.out" 2>&1
check "konsole 启动失败时先提示无法打开终端再回退执行并迁移成功" 'grep -q "无法打开终端" "$KD_LOG" && [ -f "$LIB2/steamapps/appmanifest_1147890.acf" ] && grep -q -- "--msgbox|迁移完成" "$KD_LOG"'

# Case B: konsole starts run.sh (touches started) then dies without writing rc -> UI reports error + textbox log
cat > "$BIN/konsole" <<'EOS'
#!/bin/bash
# args: --nofork --title TITLE -e bash run.sh log rc started ...
while [ $# -gt 0 ]; do
    if [ "$1" = "-e" ]; then
        shift 5   # -e bash run.sh log rc -> $1 is started
        : > "$1"  # touch started marker
        exit 0
    fi
    shift
done
exit 0
EOS
chmod +x "$BIN/konsole"
: > "$KD_LOG"; : > "$KD_TEXTBOX_DUMP"; rm -f "$KD_N"
cat > "$KD_RESP" <<'EOS'
3
1147890
__YES__
__OK__
__OK__
0
EOS
PATH="$BIN:$PATH" bash "$HERE/src/dd-move-ui.sh" >"$ROOT/ui8.out" 2>&1
check "konsole 中途被关闭（无 rc 文件）时 UI 报错并弹出日志 textbox" 'grep -q "出现问题" "$KD_LOG" && grep -qE -- "--textbox\|[^|]+\|760\|520\|" "$KD_LOG" && grep -q "被中断" "$KD_TEXTBOX_DUMP"'

echo "== 回归：迁移部分失败时展示汇总并弹出完整日志 textbox"
# Restore normal konsole stub
cat > "$BIN/konsole" <<'EOS'
#!/bin/bash
printf '%s|' "$@" >> "$KONSOLE_LOG"; printf '\n' >> "$KONSOLE_LOG"
while [ $# -gt 0 ]; do
    if [ "$1" = "-e" ]; then shift; exec "$@"; fi
    shift
done
exit 1
EOS
chmod +x "$BIN/konsole"
mk_game "$STEAM_ROOT" 666 "Will Fail" "WillFail" 2
mk_game "$STEAM_ROOT" 667 "Will Succeed" "WillSucceed" 2
# Create collision in LIB2 for 666 so 666 fails while 667 succeeds
mkdir -p "$LIB2/steamapps/common/WillFail"
: > "$KD_LOG"; : > "$KD_TEXTBOX_DUMP"; rm -f "$KD_N"
# Stub checklist returns two lines ("666\n667") — teach stub kdialog to interpret \n in scripted response
cat > "$KD_RESP" <<'EOS'
1
0
666\n667
1
__YES__
__OK__
__OK__
0
EOS
# Teach stub kdialog to interpret \n in scripted multi-select response
sed -i 's|printf '\''%s\\n'\'' "\$resp"|printf "%b\\n" "$resp"|' "$BIN/kdialog"
PATH="$BIN:$PATH" bash "$HERE/src/dd-move-ui.sh" >"$ROOT/ui8b.out" 2>&1
check "部分失败时有效游戏（667）仍然搬对了" '[ -f "$LIB2/steamapps/appmanifest_667.acf" ] && [ -d "$LIB2/steamapps/common/WillSucceed" ]'
check "部分失败时 --error 给出成功/失败汇总" 'grep -q "汇总：成功 1 个，失败 1 个" "$KD_LOG"'
check "失败路径用 760x520 textbox 展示日志且含关键报错" 'grep -qE -- "--textbox\|[^|]+\|760\|520\|" "$KD_LOG" && grep -q "destination already has" "$KD_TEXTBOX_DUMP"'
rm -rf "$LIB2/steamapps/common/WillFail" "$LIB2/steamapps/common/WillSucceed" "$LIB2/steamapps/compatdata/667" "$LIB2/steamapps/appmanifest_667.acf" "$DD_MOVE_STATE/journals/667.journal" "$STEAM_ROOT/steamapps/common/WillFail" "$STEAM_ROOT/steamapps/common/WillSucceed" "$STEAM_ROOT/steamapps/compatdata/666" "$STEAM_ROOT/steamapps/compatdata/667" "$STEAM_ROOT/steamapps/appmanifest_666.acf"

echo "== 回归：action_cleanup 隐藏已清理项，且清理确认显示游戏名"
# Clean 1147890
: > "$KD_LOG"; rm -f "$KD_N"
cat > "$KD_RESP" <<'EOS'
2
1147890
__YES__
__OK__
2
__OK__
0
EOS
PATH="$BIN:$PATH" bash "$HERE/src/dd-move-ui.sh" >"$ROOT/ui9.out" 2>&1
check "cleanup 确认框展示游戏名与 AppID" "grep -q 'Bonfire Peaks  (1147890)' '$KD_LOG'"
check "已清理的游戏再次打开 cleanup 时不再出现" "grep -q '没有可清理的源副本' '$KD_LOG'"

echo "== 回归：无 kdialog 环境（DroidDeck KDE）自动回退 TUI"
NOKD_BIN="$ROOT/nokd_bin"
mkdir -p "$NOKD_BIN"
cat > "$NOKD_BIN/konsole" <<'EOS'
#!/bin/bash
printf '%s|' "$@" > "$KD_LOG.konsole"
exit 0
EOS
chmod +x "$NOKD_BIN/konsole"
# Non-tty without kdialog must launch konsole --tui
PATH="$NOKD_BIN:/usr/bin:/bin" bash "$HERE/src/dd-move-ui.sh" </dev/null >"$ROOT/ui10.out" 2>&1
check "无 kdialog 且非 tty 时自动拉起 konsole --tui" "grep -q -- '--tui' '$KD_LOG.konsole'"

# Direct --tui mode end-to-end move of game 555
printf '1\n0\n555\n1\ny\n\n0\n' | PATH="$NOKD_BIN:/usr/bin:/bin" bash "$HERE/src/dd-move-ui.sh" --tui >"$ROOT/ui11.out" 2>&1
check "TUI 模式端到端迁移游戏成功" '[ -f "$LIB2/steamapps/appmanifest_555.acf" ] && [ -d "$LIB2/steamapps/common/Bobs Game Deluxe" ]'

echo
printf '结果: %s 通过, %s 失败  (临时目录 %s)\n' "$pass" "$fail" "$ROOT"
[ "$fail" = 0 ] && rm -rf "$ROOT"
exit $([ "$fail" = 0 ] && echo 0 || echo 1)
