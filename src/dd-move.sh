#!/bin/bash
# dd-move.sh — move a Steam game between two Steam libraries.
#
# Written for DroidDeck on Android, where Steam's own "move install folder" fails on games whose
# Proton prefix contains a CamelCase DriverStore path (Valve/Proton#10270). Nothing here talks to
# Steam: it moves the three things Steam keys a game on — the install directory, the Proton prefix
# and the appmanifest — and lets Steam re-check the result itself.
#
# SPDX-License-Identifier: MIT

set -uo pipefail

VERSION="1.0.0"
PROG="dd-move"
STEAM_ROOT="${STEAM_ROOT:-/root/.local/share/Steam}"
STATE_DIR="${DD_MOVE_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/dd-move}"
TAB=$'\t'

msg()  { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- libraries

declare -a LIB_PATH=() LIB_LABEL=()

_add_lib() {
    local p="$1" label="$2" real i
    [ -d "$p" ] || return 0
    real=$(readlink -f "$p" 2>/dev/null || printf '%s' "$p")
    for i in "${LIB_PATH[@]:-}"; do
        [ -n "$i" ] || continue
        if [ "$(readlink -f "$i" 2>/dev/null || printf '%s' "$i")" = "$real" ]; then
            return 0
        fi
    done
    LIB_PATH+=("$p")
    LIB_LABEL+=("$label")
}

discover_libraries() {
    LIB_PATH=(); LIB_LABEL=()
    _add_lib "$STEAM_ROOT" "内置存储"

    local vdf p
    for vdf in "$STEAM_ROOT/config/libraryfolders.vdf" "$STEAM_ROOT/steamapps/libraryfolders.vdf"; do
        [ -f "$vdf" ] || continue
        while IFS= read -r p; do
            [ -n "$p" ] && _add_lib "$p" ""
        done < <(sed -n 's/^[[:space:]]*"path"[[:space:]]*"\([^"]*\)".*/\1/p' "$vdf")
    done

    local d
    for d in /mnt/droiddeck-lib/*; do
        [ -d "$d/steamapps" ] && _add_lib "$d" ""
    done

    local i n=0
    for i in "${!LIB_PATH[@]}"; do
        if [ -z "${LIB_LABEL[$i]}" ]; then
            n=$((n + 1))
            LIB_LABEL[$i]="外置库 $n"
        fi
    done
}

lib_index_of() {   # path or label -> index
    local want="$1" i
    if [[ "$want" =~ ^[0-9]+$ ]] && [ "$want" -lt "${#LIB_PATH[@]}" ]; then
        printf '%s' "$want"; return 0
    fi
    for i in "${!LIB_PATH[@]}"; do
        if [ "$want" = "${LIB_PATH[$i]}" ] || [ "$want" = "${LIB_LABEL[$i]}" ]; then
            printf '%s' "$i"; return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------- helpers

acf_get() {   # <acf> <key>
    local v
    v=$(grep -m1 -E "^[[:space:]]*\"$2\"[[:space:]]*\"" "$1" 2>/dev/null \
        | sed -e 's/.*"\([^"]*\)"[[:space:]]*$/\1/' -e 's/\r$//')
    printf '%s' "$v"
}

app_lib() {   # <appid> -> library path
    local id="$1" lib
    for lib in "${LIB_PATH[@]}"; do
        if [ -f "$lib/steamapps/appmanifest_$id.acf" ]; then
            printf '%s' "$lib"; return 0
        fi
    done
    return 1
}

other_libs() {  # <appid> -> libraries that also hold an acf for it
    local id="$1" lib
    for lib in "${LIB_PATH[@]}"; do
        [ -f "$lib/steamapps/appmanifest_$id.acf" ] && printf '%s\n' "$lib"
    done
}

dir_files() { find "$1" -type f 2>/dev/null | wc -l; }
dir_links() { find "$1" -type l 2>/dev/null | wc -l; }
dir_bytes() {
    find "$1" \( -type f -o -type l \) -printf '%s\n' 2>/dev/null \
        | awk '{ s += $1 } END { printf "%d\n", s + 0 }'
}

human() {
    awk -v b="${1:-0}" 'BEGIN {
        split("B KB MB GB TB", u, " "); i = 1
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        printf (i == 1 ? "%d %s" : "%.1f %s"), b, u[i]
    }'
}

same_device() { [ "$(stat -c %d "$1" 2>/dev/null)" = "$(stat -c %d "$2" 2>/dev/null)" ]; }

avail_bytes() { df -B1 --output=avail "$1" 2>/dev/null | tail -1 | tr -d ' '; }

steam_running() {
    pgrep -x steam          >/dev/null 2>&1 && return 0
    pgrep -x steamwebhelper >/dev/null 2>&1 && return 0
    pgrep -x reaper         >/dev/null 2>&1 && return 0
    return 1
}

# ---------------------------------------------------------------- journal

jdir() { printf '%s/journals' "$STATE_DIR"; }

j_get() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1; }

j_write() {   # <appid> <step>   (uses J_* globals)
    local f tmp
    mkdir -p "$(jdir)" || die "cannot create $STATE_DIR"
    f="$(jdir)/$1.journal"; tmp="$f.tmp"
    {
        printf 'APPID=%s\n'      "$J_APPID"
        printf 'NAME=%s\n'       "$J_NAME"
        printf 'INSTALLDIR=%s\n' "$J_INSTALLDIR"
        printf 'SRC=%s\n'        "$J_SRC"
        printf 'DST=%s\n'        "$J_DST"
        printf 'PREFIX=%s\n'     "$J_PREFIX"
        printf 'BODY_COPIED=%s\n'   "$J_BODY_COPIED"
        printf 'PREFIX_MOVED=%s\n'  "$J_PREFIX_MOVED"
        printf 'ACF_MOVED=%s\n'     "$J_ACF_MOVED"
        printf 'SOURCE_DELETED=%s\n' "$J_SOURCE_DELETED"
        printf 'STEP=%s\n'       "$2"
        printf 'TS=%s\n'         "$(date +%s)"
        printf 'TOOL=%s\n'       "$VERSION"
    } > "$tmp" && mv -f "$tmp" "$f"
}

j_load() {   # <appid>
    local f="$(jdir)/$1.journal"
    [ -f "$f" ] || return 1
    J_APPID=$(j_get "$f" APPID)
    J_NAME=$(j_get "$f" NAME)
    J_INSTALLDIR=$(j_get "$f" INSTALLDIR)
    J_SRC=$(j_get "$f" SRC)
    J_DST=$(j_get "$f" DST)
    J_PREFIX=$(j_get "$f" PREFIX)
    J_BODY_COPIED=$(j_get "$f" BODY_COPIED)
    J_PREFIX_MOVED=$(j_get "$f" PREFIX_MOVED)
    J_ACF_MOVED=$(j_get "$f" ACF_MOVED)
    J_SOURCE_DELETED=$(j_get "$f" SOURCE_DELETED)
    J_STEP=$(j_get "$f" STEP)
    return 0
}

# ---------------------------------------------------------------- commands

cmd_libs() {
    local tsv=0 kdlg=0
    case "${1:-}" in --tsv) tsv=1 ;; --kdialog) kdlg=1 ;; esac
    discover_libraries
    [ "${#LIB_PATH[@]}" -gt 0 ] || die "no Steam library found (looked in $STEAM_ROOT)"

    local i games
    for i in "${!LIB_PATH[@]}"; do
        games=0
        for f in "${LIB_PATH[$i]}"/steamapps/appmanifest_*.acf; do
            [ -f "$f" ] && games=$((games + 1))
        done
        if [ "$kdlg" = 1 ]; then
            [ "$i" = 0 ] && state="on" || state="off"
            printf '%s %s "%s（%s 个游戏）" %s\n' "$i" "${LIB_PATH[$i]}" "${LIB_LABEL[$i]}" "$games" "$state"
        elif [ "$tsv" = 1 ]; then
            printf '%s\t%s\t%s\t%s\n' "$i" "${LIB_LABEL[$i]}" "${LIB_PATH[$i]}" "$games"
        else
            printf '[%s] %-10s %-6s  %s\n' "$i" "${LIB_LABEL[$i]}" "$games 个" "${LIB_PATH[$i]}"
        fi
    done
}

cmd_list() {
    local only="" tsv=0 kdlg=0 mode=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --tsv) tsv=1 ;;
            --kdialog) kdlg=1 ;;
            --lib) shift; mode="$1" ;;
            *) die "unknown option: $1" ;;
        esac
        shift
    done
    discover_libraries
    [ "${#LIB_PATH[@]}" -gt 0 ] || die "no Steam library found (looked in $STEAM_ROOT)"

    local indices i
    if [ -n "$mode" ]; then
        i=$(lib_index_of "$mode") || die "unknown library: $mode"
        indices="$i"
    else
        indices="${!LIB_PATH[*]}"
    fi

    local lib f id name dir prefix dup
    for i in $indices; do
        lib="${LIB_PATH[$i]}"
        [ "$tsv" = 1 ] || [ "$kdlg" = 1 ] || printf '== %s  %s\n' "${LIB_LABEL[$i]}" "$lib"
        for f in "$lib"/steamapps/appmanifest_*.acf; do
            [ -f "$f" ] || continue
            id=$(basename "$f" .acf); id="${id#appmanifest_}"
            name=$(acf_get "$f" name)
            dir=$(acf_get "$f" installdir)
            [ -d "$lib/steamapps/compatdata/$id" ] && prefix=1 || prefix=0
            [ "$(other_libs "$id" | wc -l)" -gt 1 ] && dup=1 || dup=0

            if [ "$kdlg" = 1 ]; then
                # TSV on purpose: the caller builds kdialog's (tag, text, state) triples itself, so a
                # game name with spaces or quotes cannot be split into the wrong argument.
                printf '%s\t%s\n' "$id" "${name:-$id}  ·  ${dir}"
            elif [ "$tsv" = 1 ]; then
                printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$name" "$dir" "${LIB_LABEL[$i]}" "$prefix" "$dup"
            else
                printf '  %-9s %-42s prefix=%s%s\n' "$id" "${name:-$id}" \
                    "$([ "$prefix" = 1 ] && echo yes || echo no)" \
                    "$([ "$dup" = 1 ] && echo '  [!] 两个库都有 acf')"
            fi
        done
    done
}

cmd_preflight() {
    discover_libraries
    local running=0
    steam_running && running=1
    printf 'steam_running=%s\n' "$running"
    printf 'libraries=%s\n' "${#LIB_PATH[@]}"
    printf 'steam_root=%s\n' "$STEAM_ROOT"
    local i
    for i in "${!LIB_PATH[@]}"; do
        printf 'lib%s=%s|%s\n' "$i" "${LIB_LABEL[$i]}" "${LIB_PATH[$i]}"
    done
}

cmd_status() {
    shopt -s nullglob
    local tsv=0
    if [ "${1:-}" = "--tsv" ]; then tsv=1; shift; fi
    local f any=0
    for f in "$(jdir)"/*.journal; do
        if [ $# -gt 0 ]; then
            [ "$(basename "$f" .journal)" = "$1" ] || continue
        fi
        any=1
        if [ "$tsv" = 1 ]; then
            printf '%s\t%s\t%s\t%s\t%s\n' \
                "$(j_get "$f" APPID)" "$(j_get "$f" NAME)" "$(j_get "$f" STEP)" \
                "$(j_get "$f" SRC)" "$(j_get "$f" DST)"
        else
            printf '%-10s %-38s %-14s %s\n' \
                "$(j_get "$f" APPID)" "$(j_get "$f" NAME)" "$(j_get "$f" STEP)" \
                "$(j_get "$f" SRC) -> $(j_get "$f" DST)"
        fi
    done
    [ "$any" = 1 ] || { [ "$tsv" = 1 ] || msg "no migrations recorded"; }
}

# ---------------------------------------------------------------- move

copy_verify() {   # <src> <dst>  -> 0 ok
    local src="$1" dst="$2" sf lf sb lb
    sf=$(dir_files "$src"); lf=$(dir_files "$dst")
    sb=$(dir_bytes "$src"); lb=$(dir_bytes "$dst")
    if [ "$sf" != "$lf" ]; then
        warn "file count differs: source $sf, copy $lf"
        return 1
    fi
    if [ "$sb" != "$lb" ]; then
        warn "byte count differs: source $sb, copy $lb"
        return 1
    fi
    return 0
}

move_dir() {   # <src> <dst-parent>  -> moves src into dstparent, same device = rename
    local src="$1" parent="$2" base
    base=$(basename "$src")
    if same_device "$src" "$parent"; then
        mv "$src" "$parent/" || return 1
    else
        cp -a "$src" "$parent/.dd-move-tmp-$base" || return 1
        if ! copy_verify "$src" "$parent/.dd-move-tmp-$base"; then
            rm -rf "${parent:?}/.dd-move-tmp-$base"
            return 1
        fi
        mv "$parent/.dd-move-tmp-$base" "$parent/$base" || return 1
        rm -rf "$src"
    fi
    return 0
}

cmd_move() {
    local to="" dry=0 del_src=0 ids=() a
    while [ $# -gt 0 ]; do
        case "$1" in
            --to) shift; to="${1:-}" ;;
            --dry-run) dry=1 ;;
            --delete-source) del_src=1 ;;
            -*) die "unknown option: $1" ;;
            *) ids+=("$1") ;;
        esac
        shift
    done
    [ "${#ids[@]}" -gt 0 ] || die "no appid given"
    [ -n "$to" ] || die "--to is required"

    discover_libraries
    local di
    di=$(lib_index_of "$to") || die "unknown library '$to' (try: $PROG libs)"
    local dst="${LIB_PATH[$di]}"

    if steam_running; then
        die "Steam is running. Quit it completely first (in desktop mode), then run this again."
    fi
    [ -d "$dst/steamapps" ] || die "destination has no steamapps: $dst"
    mkdir -p "$dst/steamapps/common" "$dst/steamapps/compatdata" || die "cannot write to $dst"

    local rc=0 okn=0 badn=0
    for a in "${ids[@]}"; do
        if move_one "$a" "$dst" "$dry" "$del_src"; then
            okn=$((okn + 1))
        else
            badn=$((badn + 1)); rc=1
        fi
    done
    if [ "$badn" -gt 0 ]; then
        msg ""
        msg "汇总：成功 $okn 个，失败 $badn 个。失败的没动过任何文件（或已自动回滚）。"
    fi
    return $rc
}

move_one() {
    local id="$1" dst="$2" dry="$3" del_src="$4"
    local src f name dir src_body dst_body src_pfx dst_pfx src_acf dst_acf need

    src=$(app_lib "$id") || { warn "appid $id: no appmanifest in any library"; return 1; }
    f="$src/steamapps/appmanifest_$id.acf"
    name=$(acf_get "$f" name)
    dir=$(acf_get "$f" installdir)

    if [ -z "$dir" ]; then warn "appid $id: acf has no installdir"; return 1; fi
    if [ "$src" = "$dst" ]; then warn "appid $id is already in $dst"; return 1; fi

    src_body="$src/steamapps/common/$dir"
    dst_body="$dst/steamapps/common/$dir"
    src_pfx="$src/steamapps/compatdata/$id"
    dst_pfx="$dst/steamapps/compatdata/$id"
    src_acf="$f"
    dst_acf="$dst/steamapps/appmanifest_$id.acf"

    if [ -f "$dst_acf" ]; then warn "appid $id: destination already has $dst_acf"; return 1; fi
    if [ ! -d "$src_body" ]; then warn "appid $id: install directory is missing: $src_body"; return 1; fi

    J_APPID="$id"; J_NAME="$name"; J_INSTALLDIR="$dir"
    J_SRC="$src"; J_DST="$dst"
    J_PREFIX="$([ -d "$src_pfx" ] && echo 1 || echo 0)"
    J_BODY_COPIED=0; J_PREFIX_MOVED=0; J_ACF_MOVED=0; J_SOURCE_DELETED=0

    need=$(dir_bytes "$src_body")
    if [ -d "$src_pfx" ]; then
        need=$((need + $(dir_bytes "$src_pfx")))
    fi
    local avail
    avail=$(avail_bytes "$dst/steamapps")
    [ -n "$avail" ] || avail=0

    msg ""
    msg "== $id  ${name:-?}"
    msg "   安装目录   $dir"
    msg "   源         $src"
    msg "   目标       $dst"
    msg "   需要空间   $(human "$need")   可用 $(human "$avail")"
    msg "   Proton 前缀 $([ "$J_PREFIX" = 1 ] && echo "有，$(human "$(dir_bytes "$src_pfx")")" || echo 无)"

    if [ "$avail" -gt 0 ] && [ "$need" -gt "$avail" ]; then
        warn "appid $id: not enough free space at destination"
        return 1
    fi
    if [ -e "$dst_body" ]; then
        warn "appid $id: destination already has $dst_body"
        return 1
    fi

    if [ "$dry" = 1 ]; then
        msg "   [dry-run] 会做："
        msg "     1. cp -a \"$src_body\" -> \"$dst/steamapps/common/\""
        if [ "$J_PREFIX" = 1 ]; then
            msg "     2. mv \"$src_pfx\" -> \"$dst/steamapps/compatdata/\""
        fi
        msg "     3. mv \"$src_acf\" -> \"$dst/steamapps/\""
        msg "     4. $([ "$del_src" = 1 ] && echo '删除源副本' || echo '保留源副本（验证后可 cleanup）')"
        return 0
    fi

    j_write "$id" start

    # 1. body
    msg "   -> 复制游戏本体…"
    if ! cp -a "$src_body" "$dst/steamapps/common/"; then
        warn "copy failed"
        rm -rf "$dst_body"
        j_write "$id" failed
        return 1
    fi
    if ! copy_verify "$src_body" "$dst_body"; then
        warn "copy does not match the source; removing the copy"
        rm -rf "$dst_body"
        j_write "$id" failed
        return 1
    fi
    J_BODY_COPIED=1
    j_write "$id" body_copied
    msg "      本体完成，$(dir_files "$dst_body") 个文件"

    # 2. prefix
    if [ "$J_PREFIX" = 1 ]; then
        msg "   -> 移动 Proton 前缀…"
        if ! move_dir "$src_pfx" "$dst/steamapps/compatdata"; then
            warn "prefix move failed; running rollback"
            do_rollback "$id" 0 || true
            return 1
        fi
        J_PREFIX_MOVED=1
        j_write "$id" prefix_moved
        msg "      前缀完成"
    else
        msg "   -> 没有 Proton 前缀，跳过"
    fi

    # 3. acf last
    msg "   -> 移动 appmanifest…"
    if ! mv "$src_acf" "$dst_acf"; then
        warn "acf move failed; running rollback"
        do_rollback "$id" 0 || true
        return 1
    fi
    J_ACF_MOVED=1
    j_write "$id" acf_moved

    # 4. optional source cleanup
    if [ "$del_src" = 1 ]; then
        msg "   -> 删除源副本…"
        rm -rf "$src_body" && J_SOURCE_DELETED=1
        j_write "$id" done
    else
        j_write "$id" done
    fi

    msg "   完成。$([ "$del_src" = 1 ] || echo "源副本仍在 $src_body")"
    return 0
}

# ---------------------------------------------------------------- rollback / cleanup

do_rollback() {   # <appid> <dry>
    local id="$1" dry="$2"
    j_load "$id" || die "appid $id: no journal, nothing to roll back"

    local src="$J_SRC" dst="$J_DST" dir="$J_INSTALLDIR"
    local src_body="$src/steamapps/common/$dir" dst_body="$dst/steamapps/common/$dir"
    local src_pfx="$src/steamapps/compatdata/$id"  dst_pfx="$dst/steamapps/compatdata/$id"
    local src_acf="$src/steamapps/appmanifest_$id.acf" dst_acf="$dst/steamapps/appmanifest_$id.acf"

    msg "== rollback $id  ${J_NAME:-}  (step=$J_STEP)"
    if [ "$dry" = 1 ]; then
        msg "   [dry-run] acf: $dst_acf -> $src_acf"
        msg "   [dry-run] prefix: $dst_pfx -> $src_pfx (如果已移动)"
        msg "   [dry-run] 本体: $dst_body 删除 / 若源缺失则拷回"
        return 0
    fi

    if [ "$J_ACF_MOVED" = 1 ] && [ -f "$dst_acf" ] && [ ! -f "$src_acf" ]; then
        mv "$dst_acf" "$src_acf" || { warn "acf restore failed"; return 1; }
        msg "   -> acf 已还原"
        J_ACF_MOVED=0
    fi

    if [ "$J_PREFIX_MOVED" = 1 ] && [ -d "$dst_pfx" ] && [ ! -e "$src_pfx" ]; then
        move_dir "$dst_pfx" "$src/steamapps/compatdata" || { warn "prefix restore failed"; return 1; }
        msg "   -> 前缀已还原"
        J_PREFIX_MOVED=0
    fi

    if [ "$J_BODY_COPIED" = 1 ]; then
        if [ -d "$src_body" ]; then
            rm -rf "$dst_body" && msg "   -> 已删除目标副本（源完好）"
        elif [ -d "$dst_body" ]; then
            cp -a "$dst_body" "$dst/steamapps/common/.dd-move-restore-$dir" \
                && mv "$dst/steamapps/common/.dd-move-restore-$dir" "$src_body" \
                && rm -rf "$dst_body" && msg "   -> 已把本体拷回源位置"
        fi
        J_BODY_COPIED=0
    fi

    J_SOURCE_DELETED=0
    j_write "$id" rolled_back
    msg "   回滚完成"
    return 0
}

cmd_rollback() {
    local dry=0 ids=() a
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) dry=1 ;;
            --all) ids+=(--all) ;;
            -*) die "unknown option: $1" ;;
            *) ids+=("$1") ;;
        esac
        shift
    done

    if [ "${ids[0]:-}" = "--all" ]; then
        local f
        ids=()
        shopt -s nullglob
        for f in "$(jdir)"/*.journal; do
            ids+=("$(basename "$f" .journal)")
        done
    fi
    [ "${#ids[@]}" -gt 0 ] || die "no appid given"

    steam_running && [ "$dry" = 0 ] && die "Steam is running. Quit it completely first."
    local rc=0
    for a in "${ids[@]}"; do
        do_rollback "$a" "$dry" || rc=1
    done
    return $rc
}

cmd_cleanup() {
    local dry=0 ids=() a
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) dry=1 ;;
            -*) die "unknown option: $1" ;;
            *) ids+=("$1") ;;
        esac
        shift
    done
    [ "${#ids[@]}" -gt 0 ] || die "no appid given"

    local rc=0
    for a in "${ids[@]}"; do
        j_load "$a" || { warn "appid $a: no journal"; rc=1; continue; }
        local src_body="$J_SRC/steamapps/common/$J_INSTALLDIR"
        local dst_body="$J_DST/steamapps/common/$J_INSTALLDIR"
        local dst_acf="$J_DST/steamapps/appmanifest_$a.acf"

        if [ ! -f "$dst_acf" ]; then
            warn "appid $a: $dst_acf missing — not the destination any more, refusing"
            rc=1; continue
        fi
        if [ ! -d "$dst_body" ]; then
            warn "appid $a: destination install directory missing, refusing"
            rc=1; continue
        fi
        if [ ! -d "$src_body" ]; then
            msg "appid $a: source copy already gone"
            continue
        fi

        if [ "$dry" = 1 ]; then
            msg "[dry-run] rm -rf \"$src_body\"  ($(human "$(dir_bytes "$src_body")"))"
        else
            rm -rf "$src_body" && msg "appid $a: 已删除源副本 $src_body"
            J_SOURCE_DELETED=1
            j_write "$a" done
        fi
    done
    return $rc
}

# ---------------------------------------------------------------- main

usage() {
    cat <<EOF
$PROG $VERSION — 在 Steam 库之间迁移游戏（DroidDeck / Android）

用法:
  $PROG libs                    列出所有 Steam 库
  $PROG list [--lib N] [--tsv]  列出游戏
  $PROG preflight               检查 Steam 是否在运行
  $PROG status [APPID]          查看迁移记录
  $PROG move APPID... --to N    迁移（N = 库序号或路径）
        [--dry-run] [--delete-source]
  $PROG rollback APPID... | --all [--dry-run]
  $PROG cleanup APPID... [--dry-run]

说明:
  · 迁移 = 复制本体 -> 移动 Proton 前缀 -> 最后移动 appmanifest
  · acf 内容不需要改，Steam 自己会校正 StateFlags
  · 默认保留源副本，进 Steam 验证通过后再 cleanup
  · 必须完全退出 Steam（桌面模式）
EOF
}

main() {
    local cmd="${1:-}"
    [ $# -gt 0 ] && shift
    case "$cmd" in
        libs)      cmd_libs "$@" ;;
        list|ls)   cmd_list "$@" ;;
        preflight) cmd_preflight "$@" ;;
        status)    cmd_status "$@" ;;
        move)      cmd_move "$@" ;;
        rollback)  cmd_rollback "$@" ;;
        cleanup)   cmd_cleanup "$@" ;;
        version|-v|--version) msg "$PROG $VERSION" ;;
        ""|-h|--help|help) usage ;;
        *) usage; exit 2 ;;
    esac
}

main "$@"
