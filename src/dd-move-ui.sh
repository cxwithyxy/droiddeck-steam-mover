#!/bin/bash
# dd-move-ui.sh — kdialog front end (with built-in terminal TUI fallback) for dd-move.sh.
#
# Uses kdialog when installed; on systems without kdialog (such as stock DroidDeck KDE where
# konsole is installed but kdialog is not), automatically opens an interactive TUI in konsole
# (or directly in the current terminal). Never copies or deletes anything itself; delegates all
# file operations to dd-move.sh.
#
# SPDX-License-Identifier: MIT

set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
APP_DIR="${APPDIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"
if [ -n "${DD_MOVE_TOOL:-}" ]; then
    TOOL="$DD_MOVE_TOOL"
elif [ -x "$APP_DIR/usr/share/dd-move/dd-move.sh" ]; then
    TOOL="$APP_DIR/usr/share/dd-move/dd-move.sh"
else
    TOOL="$SCRIPT_DIR/dd-move.sh"
fi

TITLE="Steam 库迁移"
PAGE_SIZE="${DD_MOVE_PAGE_SIZE:-100}"
FORCE_TUI=0
if [ "${1:-}" = "--tui" ]; then
    FORCE_TUI=1
    shift
fi

TMPDIR_UI=$(mktemp -d "${TMPDIR:-/tmp}/dd-move-ui.XXXXXX")
trap 'rm -rf -- "$TMPDIR_UI"' EXIT

D() { kdialog --title "$TITLE" "$@"; }

fail() {
    if [ "$FORCE_TUI" = 0 ] && command -v kdialog >/dev/null 2>&1; then
        D --error "$*"
    else
        printf 'error: %s\n' "$*" >&2
    fi
    exit 1
}

# Split $1 on literal TAB without IFS-whitespace collapsing; populates global TSV_FIELDS array.
declare -a TSV_FIELDS=()
split_tsv() {
    local s="$1"
    TSV_FIELDS=()
    while :; do
        if [[ "$s" == *$'\t'* ]]; then
            TSV_FIELDS+=("${s%%$'\t'*}")
            s="${s#*$'\t'}"
        else
            TSV_FIELDS+=("$s")
            break
        fi
    done
}

# Make a display string safe as a kdialog positional argument (avoid leading '-' parsed as option).
safe_kdialog_text() {
    local s="${1//\"/\'}"
    case "$s" in
        -*) printf ' %s' "$s" ;;
        *)  printf '%s' "$s" ;;
    esac
}

need_tool() {
    if [ ! -x "$TOOL" ]; then
        fail "找不到迁移脚本：$TOOL"
    fi
}

# ---------------------------------------------------------------- pre-flight (kdialog)

preflight() {   # [require_games=0|1] -> 0 ok, 1 blocked (returns to menu)
    local require_games="${1:-0}" out
    if ! out=$("$TOOL" preflight 2>&1); then
        D --error "无法读取 Steam 库：

$out"
        return 1
    fi

    case "$out" in
        *steam_running=1*)
            D --error "Steam 正在运行，不能迁移。

请完全退出 Steam：
  · 在桌面模式下关闭 Steam 客户端
  · 或先退出到桌面模式再运行本程序

迁移过程中 Steam 不能持有库文件，否则会损坏数据。"
            return 1 ;;
    esac

    local n games
    n=$(printf '%s\n' "$out" | sed -n 's/^libraries=//p' | head -n 1)
    if [ "${n:-0}" -lt 2 ]; then
        D --error "只找到 ${n:-0} 个 Steam 库，没有可迁移的目标。

请先在 Steam 里添加一个位于 SD 卡 / 外置存储上的库，再运行本程序。"
        return 1
    fi

    if [ "$require_games" = 1 ]; then
        games=$(printf '%s\n' "$out" | sed -n 's/^games=//p' | head -n 1)
        if [ "${games:-0}" -eq 0 ]; then
            D --sorry "所有 Steam 库里都没有检测到已安装的游戏（未找到 appmanifest_*.acf）。

请先在 Steam 里安装游戏后再迁移。"
            return 1
        fi
    fi
    return 0
}

# ---------------------------------------------------------------- helpers (kdialog)

LAST_RUN_LOG="$TMPDIR_UI/run.log"

show_failure_log() {   # <headline> [rc]
    local headline="$1" rc="${2:-1}" summary_line="" body=""
    if [ -s "$LAST_RUN_LOG" ]; then
        summary_line=$(grep -m1 '^汇总：' "$LAST_RUN_LOG" 2>/dev/null || true)
    else
        printf '（未捕获到详细输出，退出码 %s）\n' "$rc" > "$LAST_RUN_LOG"
    fi
    body="$headline"
    if [ -n "$summary_line" ]; then
        body+=$'\n\n'"$summary_line"
    fi
    body+=$'\n\n'"点击确定后将弹出完整日志，可滚动查看或复制。"
    D --error "$body" || true
    D --textbox "$LAST_RUN_LOG" 760 520 || true
}

run_in_terminal() {   # runs "$@", shows live progress in konsole (auto-closes on exit)
    local log="$LAST_RUN_LOG"
    local rcfile="$TMPDIR_UI/run.rc"
    local started="$TMPDIR_UI/run.started"
    rm -f -- "$log" "$rcfile" "$started"

    if command -v konsole >/dev/null 2>&1; then
        cat > "$TMPDIR_UI/run.sh" <<'EOS'
#!/bin/bash
log=$1; rc=$2; started=$3; shift 3
: > "$started"
"$@" 2>&1 | tee "$log"
exit_code=${PIPESTATUS[0]}
printf '%s\n' "$exit_code" > "$rc"
exit "$exit_code"
EOS
        # --nofork without --hold: wait until the command finishes, then konsole closes itself
        konsole --nofork --title "$TITLE" \
            -e bash "$TMPDIR_UI/run.sh" "$log" "$rcfile" "$started" "$@" >/dev/null 2>&1
        local krc=$?
        local rc=""
        [ -f "$rcfile" ] && rc=$(tr -d '[:space:]' < "$rcfile" 2>/dev/null || true)
        if [[ "$rc" =~ ^[0-9]+$ ]]; then
            return "$rc"
        fi
        if [ -f "$started" ]; then
            # Command started inside konsole but terminated before writing rc (e.g. killed/closed)
            printf '\n[dd-move-ui] 命令在完成前被中断（未收到退出码，konsole 退出码 %s）。\n' "$krc" >> "$log"
            [ "$krc" -ne 0 ] && return "$krc"
            return 1
        fi
        # konsole failed to launch or never executed run.sh; inform user and fall back to inline run
        D --error "无法打开终端（konsole），将改为直接执行。请稍候，完成前不要关闭设备。" || true
    fi

    D --passivepopup "正在执行操作，请勿关闭设备…" 0 >/dev/null 2>&1 &
    local pid=$!
    "$@" >"$log" 2>&1
    local rc=$?
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    return "$rc"
}

pick_library() {   # <prompt> [exclude-index]
    local prompt="$1" exclude="${2:-}" out line i label path games
    if ! out=$("$TOOL" libs --tsv 2>&1); then
        D --error "无法读取 Steam 库列表：

$out"
        return 1
    fi

    local -a rows=()
    while IFS= read -r line; do
        [ -n "$line" ] && rows+=("$line")
    done <<< "$out"

    local show_path=0
    [ "${#rows[@]}" -gt 2 ] && show_path=1

    local -a args=()
    local text
    for line in "${rows[@]}"; do
        split_tsv "$line"
        i="${TSV_FIELDS[0]:-}"
        label="${TSV_FIELDS[1]:-}"
        path="${TSV_FIELDS[2]:-}"
        games="${TSV_FIELDS[3]:-0}"
        [ -n "$i" ] || continue
        [ -n "$exclude" ] && [ "$i" = "$exclude" ] && continue
        if [ "$show_path" = 1 ]; then
            text=$(safe_kdialog_text "${label:-库 $i} [$path]（$games 个游戏）")
        else
            text=$(safe_kdialog_text "${label:-库 $i}（$games 个游戏）")
        fi
        if [ "${#args[@]}" -eq 0 ]; then
            args+=("$i" "$text" on)
        else
            args+=("$i" "$text" off)
        fi
    done

    [ "${#args[@]}" -gt 0 ] || return 1
    D --radiolist "$prompt" "${args[@]}"
}

# ---------------------------------------------------------------- actions (kdialog)

action_move() {
    local src
    src=$(pick_library "游戏现在在哪个库？") || return 0
    [ -n "$src" ] || return 0

    local list_out
    if ! list_out=$("$TOOL" list --lib "$src" --kdialog 2>&1); then
        D --error "读取游戏列表失败：

$list_out"
        return 0
    fi

    local -a all_ids=() all_labels=()
    local -A label_by_id=()
    local line id label
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        split_tsv "$line"
        id="${TSV_FIELDS[0]:-}"
        label="${TSV_FIELDS[1]:-}"
        [ -n "$id" ] || continue
        all_ids+=("$id")
        all_labels+=("$label")
        label_by_id["$id"]="$label"
    done <<< "$list_out"

    if [ "${#all_ids[@]}" -eq 0 ]; then
        D --sorry "这个库里没有游戏。"
        return 0
    fi

    local picked=""
    if [ "${#all_ids[@]}" -le "$PAGE_SIZE" ]; then
        local -a items=()
        local idx
        for idx in "${!all_ids[@]}"; do
            items+=("${all_ids[$idx]}" "$(safe_kdialog_text "${all_labels[$idx]}")" off)
        done
        picked=$(D --separate-output --checklist "选择要迁移的游戏（可多选）" "${items[@]}") || return 0
    else
        # Large library (> PAGE_SIZE): offer keyword filter + pagination to avoid ARG_MAX / slow kdialog
        while :; do
            local kw
            kw=$(D --inputbox "这个库共有 ${#all_ids[@]} 个游戏。

输入游戏名或 AppID 关键词筛选（留空则分页浏览）：" "") || return 0

            local -a filt_ids=() filt_labels=()
            local idx kw_lc="${kw,,}" hay
            for idx in "${!all_ids[@]}"; do
                if [ -z "$kw_lc" ]; then
                    filt_ids+=("${all_ids[$idx]}")
                    filt_labels+=("${all_labels[$idx]}")
                else
                    hay="${all_ids[$idx]} ${all_labels[$idx]}"
                    if [[ "${hay,,}" == *"$kw_lc"* ]]; then
                        filt_ids+=("${all_ids[$idx]}")
                        filt_labels+=("${all_labels[$idx]}")
                    fi
                fi
            done

            if [ "${#filt_ids[@]}" -eq 0 ]; then
                D --sorry "没有匹配「$kw」的游戏，请换个关键词。"
                continue
            fi

            local total_f="${#filt_ids[@]}"
            local start=0 end="$total_f"
            if [ "$total_f" -gt "$PAGE_SIZE" ]; then
                local pages=$(( (total_f + PAGE_SIZE - 1) / PAGE_SIZE ))
                local -a pargs=()
                local p p_start p_end state
                for ((p = 1; p <= pages; p++)); do
                    p_start=$(( (p - 1) * PAGE_SIZE + 1 ))
                    p_end=$(( p * PAGE_SIZE ))
                    [ "$p_end" -gt "$total_f" ] && p_end="$total_f"
                    [ "$p" -eq 1 ] && state="on" || state="off"
                    pargs+=("$p" "第 $p 页（第 $p_start - $p_end 项，共 $total_f 项）" "$state")
                done
                local page_pick
                page_pick=$(D --radiolist "匹配到 $total_f 个游戏，选择要浏览的页：" "${pargs[@]}") || continue
                [ -n "$page_pick" ] || continue
                start=$(( (page_pick - 1) * PAGE_SIZE ))
                end=$(( page_pick * PAGE_SIZE ))
                [ "$end" -gt "$total_f" ] && end="$total_f"
            fi

            local -a items=()
            for ((idx = start; idx < end; idx++)); do
                items+=("${filt_ids[$idx]}" "$(safe_kdialog_text "${filt_labels[$idx]}")" off)
            done
            picked=$(D --separate-output --checklist "选择要迁移的游戏（可多选，显示 $((start + 1))-${end} / 共 $total_f）" "${items[@]}") || return 0
            break
        done
    fi
    [ -n "$picked" ] || return 0

    local dst
    dst=$(pick_library "迁移到哪个库？" "$src") || return 0
    [ -n "$dst" ] || return 0

    local -a ids=()
    local summary="" display
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        ids+=("$id")
        display="${label_by_id[$id]:-$id}"
        display="${display%%  ·  *}"
        summary+="  · ${display}  ($id)"$'\n'
    done <<< "$picked"
    [ "${#ids[@]}" -gt 0 ] || return 0

    local libs_out src_path="" dst_path=""
    libs_out=$("$TOOL" libs --tsv 2>/dev/null || true)
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        split_tsv "$line"
        [ "${TSV_FIELDS[0]:-}" = "$src" ] && src_path="${TSV_FIELDS[2]:-}"
        [ "${TSV_FIELDS[0]:-}" = "$dst" ] && dst_path="${TSV_FIELDS[2]:-}"
    done <<< "$libs_out"

    D --yes-label "开始" --no-label "取消" --yesno "即将迁移 ${#ids[@]} 个游戏：

${summary}
从  $src_path
到  $dst_path

步骤：复制游戏本体 → 移动 Proton 前缀（存档在这里）→ 最后移动 appmanifest。
源副本会保留，进 Steam 验证通过后再用「清理源副本」删除。

开始吗？" || return 0

    local rc=0
    run_in_terminal "$TOOL" move "${ids[@]}" --to "$dst" || rc=$?
    if [ "$rc" = 0 ]; then
        D --msgbox "迁移完成。

现在打开 Steam：右键游戏 → 属性 → 已安装文件 → 验证游戏文件完整性。
确认能正常进游戏后，回到本程序点「清理源副本」释放空间。"
    else
        show_failure_log "迁移没有全部成功。需要撤销的话用「回滚迁移」。" "$rc"
    fi
}

action_cleanup() {
    local status_out line id name step jdel
    status_out=$("$TOOL" status --tsv 2>/dev/null || true)

    local -a items=()
    local -A name_by_id=()
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        split_tsv "$line"
        id="${TSV_FIELDS[0]:-}"
        name="${TSV_FIELDS[1]:-}"
        step="${TSV_FIELDS[2]:-}"
        jdel="${TSV_FIELDS[5]:-0}"
        [ -n "$id" ] || continue
        case "$step" in
            done|acf_moved) ;;
            *) continue ;;
        esac
        [ "$jdel" = "1" ] && continue
        name_by_id["$id"]="${name:-$id}"
        items+=("$id" "$(safe_kdialog_text "${name:-$id}  [$step]")" off)
    done <<< "$status_out"

    [ "${#items[@]}" -gt 0 ] || { D --sorry "没有可清理的源副本。"; return 0; }

    local picked
    picked=$(D --separate-output --checklist "删除哪些游戏的源副本？

（前提：已经进 Steam 验证过，游戏能正常启动）" "${items[@]}") || return 0
    [ -n "$picked" ] || return 0

    local -a ids=()
    local summary=""
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        ids+=("$id")
        summary+="  · ${name_by_id[$id]:-$id}  ($id)"$'\n'
    done <<< "$picked"
    [ "${#ids[@]}" -gt 0 ] || return 0

    D --yes-label "删除" --no-label "取消" --yesno "将永久删除源库里的这些游戏本体：

${summary}
前缀和 appmanifest 早已搬走，这里只删多余的副本。确定吗？" || return 0

    local rc=0
    run_in_terminal "$TOOL" cleanup "${ids[@]}" || rc=$?
    if [ "$rc" = 0 ]; then
        D --msgbox "已清理。"
    else
        show_failure_log "清理时出现问题。" "$rc"
    fi
}

action_rollback() {
    local status_out line id name step
    status_out=$("$TOOL" status --tsv 2>/dev/null || true)

    local -a items=()
    local -A name_by_id=()
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        split_tsv "$line"
        id="${TSV_FIELDS[0]:-}"
        name="${TSV_FIELDS[1]:-}"
        step="${TSV_FIELDS[2]:-}"
        [ -n "$id" ] || continue
        case "$step" in
            rolled_back) continue ;;
        esac
        name_by_id["$id"]="${name:-$id}"
        items+=("$id" "$(safe_kdialog_text "${name:-$id}  [$step]")" off)
    done <<< "$status_out"

    [ "${#items[@]}" -gt 0 ] || { D --sorry "没有可回滚的记录。"; return 0; }

    local picked
    picked=$(D --separate-output --checklist "回滚哪些迁移？（把游戏搬回原来的库）" "${items[@]}") || return 0
    [ -n "$picked" ] || return 0

    local -a ids=()
    local summary=""
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        ids+=("$id")
        summary+="  · ${name_by_id[$id]:-$id}  ($id)"$'\n'
    done <<< "$picked"
    [ "${#ids[@]}" -gt 0 ] || return 0

    D --yes-label "回滚" --no-label "取消" --yesno "把下面这些游戏搬回原来的库？

${summary}" || return 0

    local rc=0
    run_in_terminal "$TOOL" rollback "${ids[@]}" || rc=$?
    if [ "$rc" = 0 ]; then
        D --msgbox "回滚完成，回 Steam 里验证一次。"
    else
        show_failure_log "回滚时出现问题。" "$rc"
    fi
}

action_status() {
    local out
    out=$("$TOOL" status 2>&1)
    [ -n "$out" ] || out="没有迁移记录。"
    printf '%s\n' "$out" > "$TMPDIR_UI/status.txt"
    D --textbox "$TMPDIR_UI/status.txt" 720 460 || true
}

help_text() {
    cat <<EOF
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
  · 迁移终端会在完成后自动关闭，不需要手动关窗口；若出错会自动弹出完整日志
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
}

action_help() {
    help_text > "$TMPDIR_UI/help.txt"
    D --textbox "$TMPDIR_UI/help.txt" 760 540 || true
}

# ---------------------------------------------------------------- TUI fallback (no kdialog)

tui_pause() {
    printf '\n按回车继续…'
    IFS= read -r _ || true
}

tui_preflight() {   # [require_games=0|1]
    local require_games="${1:-0}" out n games
    if ! out=$("$TOOL" preflight 2>&1); then
        printf '\n错误：无法读取 Steam 库：\n%s\n' "$out"
        tui_pause
        return 1
    fi
    case "$out" in
        *steam_running=1*)
            printf '\n错误：Steam 正在运行，请完全退出 Steam 后再试。\n'
            tui_pause
            return 1 ;;
    esac
    n=$(printf '%s\n' "$out" | sed -n 's/^libraries=//p' | head -n 1)
    if [ "${n:-0}" -lt 2 ]; then
        printf '\n错误：只找到 %s 个 Steam 库，没有可迁移的目标。\n' "${n:-0}"
        tui_pause
        return 1
    fi
    if [ "$require_games" = 1 ]; then
        games=$(printf '%s\n' "$out" | sed -n 's/^games=//p' | head -n 1)
        if [ "${games:-0}" -eq 0 ]; then
            printf '\n提示：所有 Steam 库里都没有检测到已安装的游戏。\n'
            tui_pause
            return 1
        fi
    fi
    return 0
}

tui_pick_lib() {   # <prompt> [exclude-index] -> prints lib index to stdout (prompts on /dev/tty or stderr)
    local prompt="$1" exclude="${2:-}" out line i label path games
    out=$("$TOOL" libs --tsv 2>&1) || { printf '错误：%s\n' "$out" >&2; return 1; }
    local -a valid_idx=()
    printf '\n%s\n' "$prompt" >&2
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        split_tsv "$line"
        i="${TSV_FIELDS[0]:-}"; label="${TSV_FIELDS[1]:-}"
        path="${TSV_FIELDS[2]:-}"; games="${TSV_FIELDS[3]:-0}"
        [ -n "$i" ] || continue
        [ -n "$exclude" ] && [ "$i" = "$exclude" ] && continue
        valid_idx+=("$i")
        printf '  [%s] %s（%s 个游戏）  %s\n' "$i" "$label" "$games" "$path" >&2
    done <<< "$out"
    [ "${#valid_idx[@]}" -gt 0 ] || return 1
    local ans v
    printf '输入库序号（回车取消）: ' >&2
    IFS= read -r ans || return 1
    [ -n "$ans" ] || return 1
    for v in "${valid_idx[@]}"; do
        if [ "$ans" = "$v" ]; then
            printf '%s' "$ans"
            return 0
        fi
    done
    printf '无效序号：%s\n' "$ans" >&2
    return 1
}

tui_action_move() {
    local src
    src=$(tui_pick_lib "游戏现在在哪个库？") || return 0

    local list_out
    if ! list_out=$("$TOOL" list --lib "$src" --kdialog 2>&1); then
        printf '错误：%s\n' "$list_out"
        tui_pause; return 0
    fi
    local -a all_ids=() all_labels=()
    local line id label
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        split_tsv "$line"
        id="${TSV_FIELDS[0]:-}"; label="${TSV_FIELDS[1]:-}"
        [ -n "$id" ] || continue
        all_ids+=("$id"); all_labels+=("$label")
    done <<< "$list_out"
    if [ "${#all_ids[@]}" -eq 0 ]; then
        printf '\n这个库里没有游戏。\n'
        tui_pause; return 0
    fi

    local kw=""
    if [ "${#all_ids[@]}" -gt 30 ]; then
        printf '\n该库共有 %s 个游戏，输入关键词筛选（直接回车显示全部）: ' "${#all_ids[@]}"
        IFS= read -r kw || return 0
    fi

    local -a show_ids=() show_labels=()
    local idx kw_lc="${kw,,}" hay
    for idx in "${!all_ids[@]}"; do
        hay="${all_ids[$idx]} ${all_labels[$idx]}"
        if [ -z "$kw_lc" ] || [[ "${hay,,}" == *"$kw_lc"* ]]; then
            show_ids+=("${all_ids[$idx]}")
            show_labels+=("${all_labels[$idx]}")
        fi
    done
    if [ "${#show_ids[@]}" -eq 0 ]; then
        printf '没有匹配「%s」的游戏。\n' "$kw"
        tui_pause; return 0
    fi

    printf '\n游戏列表：\n'
    for idx in "${!show_ids[@]}"; do
        printf '  [%d] %-10s %s\n' "$((idx + 1))" "${show_ids[$idx]}" "${show_labels[$idx]}"
    done
    printf '\n输入编号或 AppID（多个用空格分隔，回车取消）: '
    local pick_line tok
    IFS= read -r pick_line || return 0
    [ -n "$pick_line" ] || return 0

    local -a ids=()
    for tok in $pick_line; do
        if [[ "$tok" =~ ^[0-9]+$ ]] && [ "$tok" -ge 1 ] && [ "$tok" -le "${#show_ids[@]}" ]; then
            ids+=("${show_ids[$((tok - 1))]}")
        elif [[ "$tok" =~ ^[0-9]+$ ]]; then
            ids+=("$tok")
        fi
    done
    [ "${#ids[@]}" -gt 0 ] || { printf '未选中有效游戏。\n'; tui_pause; return 0; }

    local dst
    dst=$(tui_pick_lib "迁移到哪个库？" "$src") || return 0

    printf '\n即将把 %s 个游戏（%s）迁移到库 [%s]，确认开始？[y/N]: ' "${#ids[@]}" "${ids[*]}" "$dst"
    local yn
    IFS= read -r yn || return 0
    case "$yn" in y|Y|yes|YES) ;; *) return 0 ;; esac

    echo
    "$TOOL" move "${ids[@]}" --to "$dst"
    tui_pause
}

tui_action_cleanup() {
    local status_out line id name step jdel
    status_out=$("$TOOL" status --tsv 2>/dev/null || true)
    local -a ids_all=() names_all=()
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        split_tsv "$line"
        id="${TSV_FIELDS[0]:-}"; name="${TSV_FIELDS[1]:-}"
        step="${TSV_FIELDS[2]:-}"; jdel="${TSV_FIELDS[5]:-0}"
        case "$step" in done|acf_moved) ;; *) continue ;; esac
        [ "$jdel" = "1" ] && continue
        ids_all+=("$id"); names_all+=("${name:-$id}")
    done <<< "$status_out"

    if [ "${#ids_all[@]}" -eq 0 ]; then
        printf '\n没有可清理的源副本。\n'
        tui_pause; return 0
    fi
    printf '\n可清理的源副本：\n'
    local idx
    for idx in "${!ids_all[@]}"; do
        printf '  [%d] %-10s %s\n' "$((idx + 1))" "${ids_all[$idx]}" "${names_all[$idx]}"
    done
    printf '\n输入编号或 AppID（多个用空格分隔，回车取消）: '
    local pick_line tok
    IFS= read -r pick_line || return 0
    [ -n "$pick_line" ] || return 0
    local -a ids=()
    for tok in $pick_line; do
        if [[ "$tok" =~ ^[0-9]+$ ]] && [ "$tok" -ge 1 ] && [ "$tok" -le "${#ids_all[@]}" ]; then
            ids+=("${ids_all[$((tok - 1))]}")
        elif [[ "$tok" =~ ^[0-9]+$ ]]; then
            ids+=("$tok")
        fi
    done
    [ "${#ids[@]}" -gt 0 ] || return 0
    printf '确认永久删除源库副本（%s）？[y/N]: ' "${ids[*]}"
    local yn; IFS= read -r yn || return 0
    case "$yn" in y|Y|yes|YES) ;; *) return 0 ;; esac
    echo
    "$TOOL" cleanup "${ids[@]}"
    tui_pause
}

tui_action_rollback() {
    local status_out line id name step
    status_out=$("$TOOL" status --tsv 2>/dev/null || true)
    local -a ids_all=() names_all=() steps_all=()
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        split_tsv "$line"
        id="${TSV_FIELDS[0]:-}"; name="${TSV_FIELDS[1]:-}"; step="${TSV_FIELDS[2]:-}"
        [ -n "$id" ] || continue
        [ "$step" = "rolled_back" ] && continue
        ids_all+=("$id"); names_all+=("${name:-$id}"); steps_all+=("$step")
    done <<< "$status_out"

    if [ "${#ids_all[@]}" -eq 0 ]; then
        printf '\n没有可回滚的记录。\n'
        tui_pause; return 0
    fi
    printf '\n可回滚的迁移记录：\n'
    local idx
    for idx in "${!ids_all[@]}"; do
        printf '  [%d] %-10s %s [%s]\n' "$((idx + 1))" "${ids_all[$idx]}" "${names_all[$idx]}" "${steps_all[$idx]}"
    done
    printf '\n输入编号或 AppID（多个用空格分隔，回车取消）: '
    local pick_line tok
    IFS= read -r pick_line || return 0
    [ -n "$pick_line" ] || return 0
    local -a ids=()
    for tok in $pick_line; do
        if [[ "$tok" =~ ^[0-9]+$ ]] && [ "$tok" -ge 1 ] && [ "$tok" -le "${#ids_all[@]}" ]; then
            ids+=("${ids_all[$((tok - 1))]}")
        elif [[ "$tok" =~ ^[0-9]+$ ]]; then
            ids+=("$tok")
        fi
    done
    [ "${#ids[@]}" -gt 0 ] || return 0
    printf '确认回滚（%s）？[y/N]: ' "${ids[*]}"
    local yn; IFS= read -r yn || return 0
    case "$yn" in y|Y|yes|YES) ;; *) return 0 ;; esac
    echo
    "$TOOL" rollback "${ids[@]}"
    tui_pause
}

tui_main() {
    local choice
    while :; do
        printf '\n================ %s ================\n' "$TITLE"
        printf '  1) 迁移游戏到另一个库\n'
        printf '  2) 清理源副本（验证通过后）\n'
        printf '  3) 回滚迁移\n'
        printf '  4) 查看迁移记录\n'
        printf '  5) 说明\n'
        printf '  0) 退出\n'
        printf '请选择 [0-5]: '
        IFS= read -r choice || exit 0
        case "$choice" in
            1) tui_preflight 1 && tui_action_move ;;
            2) tui_preflight 0 && tui_action_cleanup ;;
            3) tui_preflight 0 && tui_action_rollback ;;
            4) echo; "$TOOL" status; tui_pause ;;
            5) echo; help_text; tui_pause ;;
            0|q|Q) exit 0 ;;
            *) printf '无效选项：%s\n' "$choice" ;;
        esac
    done
}

# ---------------------------------------------------------------- main

need_tool
cd "${HOME:-/}" 2>/dev/null || cd /

if [ "$FORCE_TUI" = 1 ] || ! command -v kdialog >/dev/null 2>&1; then
    if [ "$FORCE_TUI" = 0 ] && { [ ! -t 0 ] || [ ! -t 1 ]; }; then
        if command -v konsole >/dev/null 2>&1; then
            exec konsole --nofork --title "$TITLE" -e bash "$0" --tui
        elif command -v qterminal >/dev/null 2>&1; then
            exec qterminal -e bash "$0" --tui
        else
            if command -v notify-send >/dev/null 2>&1; then
                notify-send "$TITLE" "缺少 kdialog 与终端模拟器，请在终端中运行 dd-move.sh" 2>/dev/null || true
            fi
            printf 'kdialog and terminal emulator are missing; run %s from a terminal instead\n' "$TOOL" >&2
            exit 127
        fi
    fi
    tui_main
    exit 0
fi

while :; do
    choice=$(D --menu "在 Steam 库之间迁移游戏" \
        1 "迁移游戏到另一个库" \
        2 "清理源副本（验证通过后）" \
        3 "回滚迁移" \
        4 "查看迁移记录" \
        5 "说明" \
        0 "退出") || exit 0

    case "$choice" in
        1) preflight 1 && action_move ;;
        2) preflight 0 && action_cleanup ;;
        3) preflight 0 && action_rollback ;;
        4) action_status ;;
        5) action_help ;;
        0|"") exit 0 ;;
    esac
done
