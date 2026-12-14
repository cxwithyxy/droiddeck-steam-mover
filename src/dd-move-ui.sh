#!/bin/bash
# dd-move-ui.sh — kdialog front end for dd-move.sh.
#
# Everything it needs is already in the DroidDeck guest image: kdialog, konsole, bash, coreutils.
# It never copies or deletes anything itself; it only asks dd-move.sh to.
#
# SPDX-License-Identifier: MIT

set -uo pipefail

APP_DIR="${APPDIR:-$(cd "$(dirname "$0")/.." && pwd)}"
TOOL="${DD_MOVE_TOOL:-$APP_DIR/usr/share/dd-move/dd-move.sh}"
TITLE="Steam 库迁移"
TMPDIR_UI=$(mktemp -d /tmp/dd-move-ui.XXXXXX)
trap 'rm -rf "$TMPDIR_UI"' EXIT

D() { kdialog --title "$TITLE" "$@"; }
fail() { D --error "$*"; exit 1; }

need_tool() {
    [ -x "$TOOL" ] || fail "找不到迁移脚本：$TOOL"
    if ! command -v kdialog >/dev/null 2>&1; then
        printf 'kdialog is missing; run dd-move.sh from a terminal instead\n' >&2
        exit 127
    fi
}

# ---------------------------------------------------------------- pre-flight

preflight() {
    local out
    out=$("$TOOL" preflight 2>&1) || fail "无法读取 Steam 库：

$out"

    case "$out" in
        *steam_running=1*)
            D --error "Steam 正在运行，不能迁移。

请完全退出 Steam：
  · 在桌面模式下关闭 Steam 客户端
  · 或先退出到桌面模式再运行本程序

迁移过程中 Steam 不能持有库文件，否则会损坏数据。"
            exit 1 ;;
    esac

    local n
    n=$(printf '%s\n' "$out" | sed -n 's/^libraries=//p')
    if [ "${n:-0}" -lt 2 ]; then
        D --error "只找到 ${n:-0} 个 Steam 库，没有可迁移的目标。

请先在 Steam 里添加一个位于 SD 卡 / 外置存储上的库，再运行本程序。"
        exit 1
    fi
}

# ---------------------------------------------------------------- helpers

run_in_terminal() {   # runs "$@", shows it in konsole when available
    local log="$TMPDIR_UI/run.log"
    local rcfile="$TMPDIR_UI/run.rc"
    rm -f "$rcfile"

    if command -v konsole >/dev/null 2>&1; then
        cat > "$TMPDIR_UI/run.sh" <<'EOS'
#!/bin/bash
log=$1; rc=$2; shift 2
"$@" 2>&1 | tee "$log"
exit_code=${PIPESTATUS[0]}
printf '%s\n' "$exit_code" > "$rc"
echo
echo "—— 完成，退出码 $exit_code（关掉这个窗口继续）"
exit $exit_code
EOS
        # --nofork: stay in the foreground so we finish only after the user closes the window
        konsole --nofork --hold --title "$TITLE" \
            -e bash "$TMPDIR_UI/run.sh" "$log" "$rcfile" "$@" >/dev/null 2>&1
        local krc=$?
        local rc
        rc=$(cat "$rcfile" 2>/dev/null)
        [ -n "$rc" ] && return "$rc"
        return "$krc"
    fi

    D --passivepopup "正在迁移，不要关闭设备…" 0 &
    local pid=$!
    "$@" >"$log" 2>&1
    local rc=$?
    kill "$pid" 2>/dev/null
    D --textbox "$log" 32 100
    return $rc
}

pick_library() {   # <prompt> [exclude-index]
    local prompt="$1" exclude="${2:-}" i label path games
    local args=()
    while IFS=$'\t' read -r i label path games; do
        [ -n "$i" ] || continue
        [ -n "$exclude" ] && [ "$i" = "$exclude" ] && continue
        if [ "${#args[@]}" -eq 0 ]; then
            args+=("$i" "$label（$games 个游戏）" on)
        else
            args+=("$i" "$label（$games 个游戏）" off)
        fi
    done < <("$TOOL" libs --tsv)

    [ "${#args[@]}" -gt 0 ] || return 1
    D --radiolist "$prompt" "${args[@]}"
}

game_name() {   # <lib-index> <appid>
    "$TOOL" list --lib "$1" --tsv 2>/dev/null | awk -F'\t' -v a="$2" '$1 == a { print $2; exit }'
}

# ---------------------------------------------------------------- actions

action_move() {
    local src
    src=$(pick_library "游戏现在在哪个库？") || return 0
    [ -n "$src" ] || return 0

    local items=() id label
    while IFS=$'\t' read -r id label; do
        [ -n "$id" ] || continue
        items+=("$id" "${label//\"/\'}" off)
    done < <("$TOOL" list --lib "$src" --kdialog)

    if [ "${#items[@]}" -eq 0 ]; then
        D --sorry "这个库里没有游戏。"
        return 0
    fi

    local picked
    picked=$(D --checklist "选择要迁移的游戏（可多选）" "${items[@]}" --separate-output) || return 0
    [ -n "$picked" ] || return 0

    local dst
    dst=$(pick_library "迁移到哪个库？" "$src") || return 0
    [ -n "$dst" ] || return 0

    local ids=() id name summary=""
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        ids+=("$id")
        name=$(game_name "$src" "$id")
        summary+="  · ${name:-$id}  ($id)"$'\n'
    done <<< "$picked"

    local src_path dst_path
    src_path=$("$TOOL" libs --tsv | awk -F'\t' -v i="$src" '$1 == i { print $3 }')
    dst_path=$("$TOOL" libs --tsv | awk -F'\t' -v i="$dst" '$1 == i { print $3 }')

    D --yesno "即将迁移 ${#ids[@]} 个游戏：

${summary}
从  $src_path
到  $dst_path

步骤：复制游戏本体 → 移动 Proton 前缀（存档在这里）→ 最后移动 appmanifest。
源副本会保留，进 Steam 验证通过后再用「清理源副本」删除。

开始吗？" --yes-label "开始" --no-label "取消" || return 0

    if run_in_terminal "$TOOL" move "${ids[@]}" --to "$dst"; then
        D --msgbox "迁移完成。

现在打开 Steam：右键游戏 → 属性 → 已安装文件 → 验证游戏文件完整性。
确认能正常进游戏后，回到本程序点「清理源副本」释放空间。"
    else
        D --error "迁移没有全部成功。

请查看终端窗口里的输出；需要撤销的话用「回滚迁移」。"
    fi
}

action_cleanup() {
    local rows=() id name step rest items=()
    while IFS=$'\t' read -r id name step rest; do
        [ -n "$id" ] || continue
        case "$step" in
            done|acf_moved|prefix_moved|body_copied) ;;
            *) continue ;;
        esac
        items+=("$id" "${name:-$id}  [$step]" off)
    done < <("$TOOL" status --tsv)

    [ "${#items[@]}" -gt 0 ] || { D --sorry "没有可清理的源副本。"; return 0; }

    local picked
    picked=$(D --checklist "删除哪些游戏的源副本？

（前提：已经进 Steam 验证过，游戏能正常启动）" "${items[@]}" --separate-output) || return 0
    [ -n "$picked" ] || return 0

    local ids=()
    while IFS= read -r id; do [ -n "$id" ] && ids+=("$id"); done <<< "$picked"

    D --yesno "将永久删除源库里的这些游戏本体：

$picked

前缀和 appmanifest 早已搬走，这里只删多余的副本。确定吗？" \
        --yes-label "删除" --no-label "取消" || return 0

    if run_in_terminal "$TOOL" cleanup "${ids[@]}"; then
        D --msgbox "已清理。"
    else
        D --error "清理时出现问题，请查看终端输出。"
    fi
}

action_rollback() {
    local rows=() id name step src dst items=()
    while IFS=$'\t' read -r id name step src dst; do
        [ -n "$id" ] || continue
        case "$step" in
            rolled_back) continue ;;
        esac
        items+=("$id" "${name:-$id}  [$step]" off)
    done < <("$TOOL" status --tsv)

    [ "${#items[@]}" -gt 0 ] || { D --sorry "没有可回滚的记录。"; return 0; }

    local picked
    picked=$(D --checklist "回滚哪些迁移？（把游戏搬回原来的库）" "${items[@]}" --separate-output) || return 0
    [ -n "$picked" ] || return 0

    local ids=()
    while IFS= read -r id; do [ -n "$id" ] && ids+=("$id"); done <<< "$picked"

    D --yesno "把下面这些游戏搬回原来的库？

$picked" --yes-label "回滚" --no-label "取消" || return 0

    if run_in_terminal "$TOOL" rollback "${ids[@]}"; then
        D --msgbox "回滚完成，回 Steam 里验证一次。"
    else
        D --error "回滚时出现问题，请查看终端输出。"
    fi
}

action_status() {
    local out
    out=$("$TOOL" status 2>&1)
    [ -n "$out" ] || out="没有迁移记录。"
    printf '%s\n' "$out" > "$TMPDIR_UI/status.txt"
    D --textbox "$TMPDIR_UI/status.txt" 26 100
}

action_help() {
    cat > "$TMPDIR_UI/help.txt" <<EOF
Steam 库迁移 $("$TOOL" version | awk '{ print $2 }')

为什么需要它
  DroidDeck 里 Steam 自带的「移动安装文件夹」会在含 CamelCase
  DriverStore 路径的 Proton 前缀上失败（Valve/Proton#10270）。
  本工具绕开 Steam，直接搬文件。

它搬什么（按这个顺序）
  1. 游戏本体    steamapps/common/<目录>
  2. Proton 前缀 steamapps/compatdata/<appid>   ← 存档在这里
  3. appmanifest_<appid>.acf                    ← 最后一步

  acf 里没有绝对路径，不需要改；Steam 自己会校正 StateFlags。

注意事项
  · 必须完全退出 Steam，只能在桌面模式下运行
  · 默认保留源副本；进 Steam 验证通过后再「清理源副本」
  · 中途退出或断电：记录留在 ~/.local/state/dd-move/journals，
    重新打开本程序可以「回滚」

命令行等价用法
  dd-move.sh list
  dd-move.sh move 217200 --to 1 --dry-run
  dd-move.sh move 217200 --to 1
  dd-move.sh cleanup 217200
  dd-move.sh rollback 217200
EOF
    D --textbox "$TMPDIR_UI/help.txt" 34 100
}

# ---------------------------------------------------------------- main

need_tool
cd "$HOME" 2>/dev/null || cd /

while :; do
    choice=$(D --menu "在 Steam 库之间迁移游戏" \
        1 "迁移游戏到另一个库" \
        2 "清理源副本（验证通过后）" \
        3 "回滚迁移" \
        4 "查看迁移记录" \
        5 "说明" \
        0 "退出") || exit 0

    case "$choice" in
        1) preflight; action_move ;;
        2) preflight; action_cleanup ;;
        3) preflight; action_rollback ;;
        4) action_status ;;
        5) action_help ;;
        0|"") exit 0 ;;
    esac
done
