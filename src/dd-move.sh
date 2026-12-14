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

_SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
if [ -f "$_SCRIPT_DIR/VERSION" ]; then
    VERSION=$(tr -d '\r\n' < "$_SCRIPT_DIR/VERSION")
elif [ -f "$_SCRIPT_DIR/../VERSION" ]; then
    VERSION=$(tr -d '\r\n' < "$_SCRIPT_DIR/../VERSION")
else
    VERSION="1.0.1"
fi
PROG="dd-move"
STEAM_ROOT="${STEAM_ROOT:-/root/.local/share/Steam}"
STATE_DIR="${DD_MOVE_STATE:-${XDG_STATE_HOME:-${HOME:-/root}/.local/state}/dd-move}"
VERIFY_FULL_MAX="${DD_MOVE_VERIFY_FULL_MAX:-67108864}"   # 64 MiB: full hash below, sampled above

msg()  { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- safety helpers

valid_appid() {
    [[ "${1:-}" =~ ^[0-9]+$ ]]
}

valid_installdir() {
    local d="${1:-}"
    [ -n "$d" ] || return 1
    case "$d" in
        .|..|*/*|*$'\n'*|*$'\r'*) return 1 ;;
    esac
    return 0
}

safe_find_root() {
    local p="$1"
    case "$p" in
        -*) printf './%s' "$p" ;;
        *)  printf '%s' "$p" ;;
    esac
}

sanitize_field() {
    local s="$1"
    s="${s//$'\r'/}"
    s="${s//$'\n'/ }"
    s="${s//$'\t'/ }"
    printf '%s' "$s"
}

path_dev_ino() {
    stat -Lc '%d:%i' -- "$1" 2>/dev/null
}

same_path() {
    local a="$1" b="$2" da db ra rb
    da=$(path_dev_ino "$a")
    db=$(path_dev_ino "$b")
    if [ -n "$da" ] && [ -n "$db" ]; then
        [ "$da" = "$db" ]
        return
    fi
    ra=$(readlink -f -- "$a" 2>/dev/null || printf '%s' "$a")
    rb=$(readlink -f -- "$b" 2>/dev/null || printf '%s' "$b")
    [ "$ra" = "$rb" ]
}

# ---------------------------------------------------------------- concurrency lock

LOCK_FD=""
LOCK_DIR=""

release_lock() {
    if [ -n "${LOCK_FD:-}" ]; then
        exec 9>&- 2>/dev/null || true
        LOCK_FD=""
    fi
    if [ -n "${LOCK_DIR:-}" ]; then
        rmdir -- "$LOCK_DIR" 2>/dev/null || true
        LOCK_DIR=""
    fi
}

acquire_lock() {
    mkdir -p -- "$STATE_DIR" || die "cannot create state directory: $STATE_DIR"
    if command -v flock >/dev/null 2>&1; then
        { exec 9>"$STATE_DIR/dd-move.lock"; } 2>/dev/null \
            || die "cannot write lock file in $STATE_DIR (read-only?)"
        if ! flock -n 9; then
            exec 9>&- 2>/dev/null || true
            die "another $PROG instance is already running (lock: $STATE_DIR/dd-move.lock)"
        fi
        LOCK_FD=9
    else
        LOCK_DIR="$STATE_DIR/dd-move.lock.d"
        if ! mkdir -- "$LOCK_DIR" 2>/dev/null; then
            die "another $PROG instance is already running (lock: $LOCK_DIR)"
        fi
    fi
    trap release_lock EXIT
}

# ---------------------------------------------------------------- libraries

declare -a LIB_PATH=() LIB_LABEL=()

_add_lib() {
    local p="$1" label="$2" real devino idx i ireal idevino
    # Strip trailing slashes (except root "/")
    while [ "${#p}" -gt 1 ] && [ "${p%/}" != "$p" ]; do
        p="${p%/}"
    done
    [ -d "$p" ] || return 0
    real=$(readlink -f -- "$p" 2>/dev/null || printf '%s' "$p")
    devino=$(path_dev_ino "$p")
    for idx in "${!LIB_PATH[@]}"; do
        i="${LIB_PATH[$idx]}"
        [ -n "$i" ] || continue
        ireal=$(readlink -f -- "$i" 2>/dev/null || printf '%s' "$i")
        if [ "$ireal" = "$real" ]; then
            [ -z "${LIB_LABEL[$idx]}" ] && [ -n "$label" ] && LIB_LABEL[$idx]="$label"
            return 0
        fi
        if [ -n "$devino" ]; then
            idevino=$(path_dev_ino "$i")
            if [ -n "$idevino" ] && [ "$idevino" = "$devino" ]; then
                [ -z "${LIB_LABEL[$idx]}" ] && [ -n "$label" ] && LIB_LABEL[$idx]="$label"
                return 0
            fi
        fi
    done
    LIB_PATH+=("$p")
    LIB_LABEL+=("$label")
}

_vdf_library_entries() {   # <vdf> -> lines of "path<TAB>label"
    awk '
    function unesc(s,    out, i, c, n) {
        out = ""
        n = length(s)
        for (i = 1; i <= n; i++) {
            c = substr(s, i, 1)
            if (c == "\\" && i < n) {
                i++
                out = out substr(s, i, 1)
            } else {
                out = out c
            }
        }
        return out
    }
    function emit() {
        if (cur_path != "") {
            printf "%s\t%s\n", cur_path, cur_label
            cur_path = ""
            cur_label = ""
        }
    }
    {
        sub(/\r$/, "")
        # Tokenize quoted strings and braces so both multi-line and single-line VDF work
        line = $0
        while (length(line) > 0) {
            if (match(line, /^[[:space:]]+/)) {
                line = substr(line, RLENGTH + 1)
                continue
            }
            c = substr(line, 1, 1)
            if (c == "{") {
                depth++
                key = ""
                line = substr(line, 2)
            } else if (c == "}") {
                if (depth == 2) emit()
                depth--
                key = ""
                line = substr(line, 2)
            } else if (c == "\"") {
                # Scan quoted string with backslash escapes
                i = 2; n = length(line); val = ""
                while (i <= n) {
                    ch = substr(line, i, 1)
                    if (ch == "\\" && i < n) {
                        val = val ch substr(line, i + 1, 1)
                        i += 2
                    } else if (ch == "\"") {
                        break
                    } else {
                        val = val ch
                        i++
                    }
                }
                tok = unesc(val)
                line = substr(line, i + 1)
                if (depth == 2) {
                    if (key == "") {
                        key = tolower(tok)
                    } else {
                        if (key == "path") {
                            if (cur_path != "") emit()
                            cur_path = tok
                        } else if (key == "label") {
                            cur_label = tok
                        }
                        key = ""
                    }
                }
            } else {
                # Unquoted token or comment
                if (substr(line, 1, 2) == "//") break
                line = substr(line, 2)
            }
        }
    }
    END { emit() }
    ' "$1" 2>/dev/null
}

_bl_steam_libraries_entries() {   # reads $BL_STEAM_LIBRARIES JSON -> "path<TAB>label"
    local f="$1"
    [ -f "$f" ] || return 0
    awk '
    function extract(s, key,    re, t) {
        re = "\"" key "\"[[:space:]]*:[[:space:]]*\"[^\"]*\""
        if (match(s, re)) {
            t = substr(s, RSTART, RLENGTH)
            sub(/^"[^"]*"[[:space:]]*:[[:space:]]*"/, "", t)
            sub(/"$/, "", t)
            return t
        }
        return ""
    }
    { buf = buf $0 " " }
    END {
        while (match(buf, /\{[^{}]*\}/)) {
            obj = substr(buf, RSTART, RLENGTH)
            buf = substr(buf, RSTART + RLENGTH)
            p = extract(obj, "path")
            l = extract(obj, "label")
            if (p != "") printf "%s\t%s\n", p, l
        }
    }
    ' "$f" 2>/dev/null
}

discover_libraries() {
    LIB_PATH=(); LIB_LABEL=()
    _add_lib "$STEAM_ROOT" "内置存储"

    local vdf line p lbl
    for vdf in "$STEAM_ROOT/config/libraryfolders.vdf" "$STEAM_ROOT/steamapps/libraryfolders.vdf"; do
        [ -f "$vdf" ] || continue
        while IFS= read -r line; do
            p="${line%%$'\t'*}"
            lbl="${line#*$'\t'}"
            [ "$lbl" = "$line" ] && lbl=""
            [ -n "$p" ] && _add_lib "$p" "$(sanitize_field "$lbl")"
        done < <(_vdf_library_entries "$vdf")
    done

    if [ -n "${BL_STEAM_LIBRARIES:-}" ] && [ -f "$BL_STEAM_LIBRARIES" ]; then
        while IFS= read -r line; do
            p="${line%%$'\t'*}"
            lbl="${line#*$'\t'}"
            [ "$lbl" = "$line" ] && lbl=""
            [ -n "$p" ] && _add_lib "$p" "$(sanitize_field "$lbl")"
        done < <(_bl_steam_libraries_entries "$BL_STEAM_LIBRARIES")
    fi

    if [ "${DD_MOVE_NO_AUTOSCAN:-0}" != 1 ]; then
        local d
        if [ -d /mnt/droiddeck-sd/steamapps ]; then
            _add_lib "/mnt/droiddeck-sd" ""
        fi
        for d in /mnt/droiddeck-lib/* /root/Games/*; do
            [ -d "$d/steamapps" ] && _add_lib "$d" ""
        done
    fi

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
    # Also match canonical/same-path library paths (e.g., trailing slash or symlink)
    if [ -d "$want" ]; then
        for i in "${!LIB_PATH[@]}"; do
            if same_path "$want" "${LIB_PATH[$i]}"; then
                printf '%s' "$i"; return 0
            fi
        done
    fi
    return 1
}

# ---------------------------------------------------------------- helpers

acf_get() {   # <acf> <key>
    awk -v target="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')" '
    function unesc(s,    out, i, c, n) {
        out = ""
        n = length(s)
        for (i = 1; i <= n; i++) {
            c = substr(s, i, 1)
            if (c == "\\" && i < n) {
                i++
                out = out substr(s, i, 1)
            } else {
                out = out c
            }
        }
        return out
    }
    {
        sub(/\r$/, "")
        line = $0
        sub(/^[[:space:]]+/, "", line)
        if (substr(line, 1, 1) != "\"") next
        # Parse key
        i = 2; n = length(line); k = ""
        while (i <= n) {
            ch = substr(line, i, 1)
            if (ch == "\\" && i < n) { k = k ch substr(line, i + 1, 1); i += 2 }
            else if (ch == "\"") break
            else { k = k ch; i++ }
        }
        if (tolower(unesc(k)) != target) next
        rest = substr(line, i + 1)
        sub(/^[[:space:]]+/, "", rest)
        if (substr(rest, 1, 1) != "\"") next
        # Parse value
        j = 2; m = length(rest); v = ""
        while (j <= m) {
            ch = substr(rest, j, 1)
            if (ch == "\\" && j < m) { v = v ch substr(rest, j + 1, 1); j += 2 }
            else if (ch == "\"") break
            else { v = v ch; j++ }
        }
        printf "%s", unesc(v)
        exit
    }
    ' "$1" 2>/dev/null
}

app_lib() {   # <appid> -> library path
    local id="$1" lib
    [ "${#LIB_PATH[@]}" -gt 0 ] || return 1
    for lib in "${LIB_PATH[@]}"; do
        if [ -f "$lib/steamapps/appmanifest_$id.acf" ]; then
            printf '%s' "$lib"; return 0
        fi
    done
    return 1
}

other_libs() {  # <appid> -> libraries that also hold an acf for it
    local id="$1" lib
    [ "${#LIB_PATH[@]}" -gt 0 ] || return 0
    for lib in "${LIB_PATH[@]}"; do
        [ -f "$lib/steamapps/appmanifest_$id.acf" ] && printf '%s\n' "$lib"
    done
}

dir_files() {
    local r; r=$(safe_find_root "$1")
    find "$r" -type f -printf '.\n' 2>/dev/null | wc -l
}
dir_links() {
    local r; r=$(safe_find_root "$1")
    find "$r" -type l -printf '.\n' 2>/dev/null | wc -l
}
dir_bytes() {
    local r; r=$(safe_find_root "$1")
    find "$r" \( -type f -o -type l \) -printf '%s\n' 2>/dev/null \
        | awk '{ s += $1 } END { printf "%.0f\n", s + 0 }'
}

human() {
    awk -v b="${1:-0}" 'BEGIN {
        split("B KB MB GB TB", u, " "); i = 1
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        printf (i == 1 ? "%d %s" : "%.1f %s"), b, u[i]
    }'
}

same_device() {
    local d1 d2
    d1=$(stat -c %d -- "$1" 2>/dev/null) || return 1
    d2=$(stat -c %d -- "$2" 2>/dev/null) || return 1
    [ -n "$d1" ] && [ "$d1" = "$d2" ]
}

avail_bytes() {
    local out
    # Try GNU df first (exact bytes)
    out=$(df -B1 --output=avail -- "$1" 2>/dev/null | tail -n 1 | tr -d '[:space:]')
    if [[ "$out" =~ ^[0-9]+$ ]]; then
        printf '%s' "$out"
        return 0
    fi
    # Fallback: POSIX / busybox df -Pk (1024-byte blocks in column 4)
    out=$(df -Pk -- "$1" 2>/dev/null | awk 'NR==2 { print $4 }')
    if [[ "$out" =~ ^[0-9]+$ ]]; then
        awk -v k="$out" 'BEGIN { printf "%.0f", k * 1024 }'
        return 0
    fi
    return 1
}

steam_running() {
    pgrep -x steam          >/dev/null 2>&1 && return 0
    pgrep -x steamwebhelper >/dev/null 2>&1 && return 0
    pgrep -x reaper         >/dev/null 2>&1 && return 0
    pgrep -f 'steamrtarm64/steam|ubuntu12_32/steam' >/dev/null 2>&1 && return 0
    return 1
}

# ---------------------------------------------------------------- journal

jdir() { printf '%s/journals' "$STATE_DIR"; }

j_get() {
    awk -v k="$2=" 'index($0, k) == 1 { print substr($0, length(k) + 1); exit }' "$1" 2>/dev/null
}

j_write() {   # <appid> <step>   (uses J_* globals)
    local id="$1" step="$2" f tmp
    mkdir -p -- "$(jdir)" 2>/dev/null || { warn "cannot create $(jdir)"; return 1; }
    f="$(jdir)/$id.journal"
    tmp="$f.tmp.$$"
    if {
        printf 'APPID=%s\n'          "$J_APPID"
        printf 'NAME=%s\n'           "$(sanitize_field "${J_NAME:-}")"
        printf 'INSTALLDIR=%s\n'     "$J_INSTALLDIR"
        printf 'SRC=%s\n'            "$J_SRC"
        printf 'DST=%s\n'            "$J_DST"
        printf 'PREFIX=%s\n'         "$J_PREFIX"
        printf 'BODY_COPIED=%s\n'    "$J_BODY_COPIED"
        printf 'PREFIX_MOVED=%s\n'   "$J_PREFIX_MOVED"
        printf 'ACF_MOVED=%s\n'      "$J_ACF_MOVED"
        printf 'SOURCE_DELETED=%s\n' "$J_SOURCE_DELETED"
        printf 'STEP=%s\n'           "$step"
        printf 'TS=%s\n'             "$(date +%s)"
        printf 'TOOL=%s\n'           "$VERSION"
    } > "$tmp" 2>/dev/null && mv -f -- "$tmp" "$f" 2>/dev/null; then
        return 0
    fi
    rm -f -- "$tmp" 2>/dev/null || true
    warn "cannot write journal: $f (read-only state directory?)"
    return 1
}

j_load() {   # <appid>
    local id="$1" f
    valid_appid "$id" || return 1
    f="$(jdir)/$id.journal"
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
    if [ "$J_APPID" != "$id" ] || ! valid_installdir "$J_INSTALLDIR" || [ -z "$J_SRC" ] || [ -z "$J_DST" ]; then
        warn "appid $id: corrupted or incomplete journal ($f)"
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------- commands

cmd_libs() {
    local tsv=0 kdlg=0
    case "${1:-}" in
        --tsv) tsv=1 ;;
        --kdialog) kdlg=1 ;;
        "") ;;
        *) die "unknown option: $1" ;;
    esac
    discover_libraries
    [ "${#LIB_PATH[@]}" -gt 0 ] || die "no Steam library found (looked in $STEAM_ROOT)"

    local i f games state
    for i in "${!LIB_PATH[@]}"; do
        games=0
        for f in "${LIB_PATH[$i]}"/steamapps/appmanifest_*.acf; do
            [ -f "$f" ] && games=$((games + 1))
        done
        if [ "$kdlg" = 1 ]; then
            [ "$i" = 0 ] && state="on" || state="off"
            printf '%s\t%s（%s 个游戏）\t%s\n' "$i" "${LIB_LABEL[$i]}" "$games" "$state"
        elif [ "$tsv" = 1 ]; then
            printf '%s\t%s\t%s\t%s\n' "$i" "$(sanitize_field "${LIB_LABEL[$i]}")" "${LIB_PATH[$i]}" "$games"
        else
            printf '[%s] %-10s %-6s  %s\n' "$i" "${LIB_LABEL[$i]}" "$games 个" "${LIB_PATH[$i]}"
        fi
    done
}

_acf_scan_lib() {   # <lib>/steamapps/appmanifest_*.acf ... -> "id<TAB>name<TAB>installdir"
    [ $# -gt 0 ] || return 0
    awk '
    function unesc(s,    out, i, c, n) {
        out = ""
        n = length(s)
        for (i = 1; i <= n; i++) {
            c = substr(s, i, 1)
            if (c == "\\" && i < n) { i++; out = out substr(s, i, 1) }
            else out = out c
        }
        return out
    }
    function clean(s) {
        gsub(/\r/, "", s)
        gsub(/[\n\t]/, " ", s)
        return s
    }
    function flush_file(    base) {
        if (cur_file == "") return
        base = cur_file
        sub(/^.*\//, "", base)
        if (base ~ /^appmanifest_[0-9]+\.acf$/) {
            sub(/^appmanifest_/, "", base)
            sub(/\.acf$/, "", base)
            printf "%s\t%s\t%s\n", base, clean(cur_name), clean(cur_dir)
        }
    }
    FNR == 1 {
        flush_file()
        cur_file = FILENAME
        cur_name = ""
        cur_dir = ""
    }
    {
        if (cur_name != "" && cur_dir != "") next
        sub(/\r$/, "")
        line = $0
        sub(/^[[:space:]]+/, "", line)
        if (substr(line, 1, 1) != "\"") next
        i = 2; n = length(line); k = ""
        while (i <= n) {
            ch = substr(line, i, 1)
            if (ch == "\\" && i < n) { k = k ch substr(line, i + 1, 1); i += 2 }
            else if (ch == "\"") break
            else { k = k ch; i++ }
        }
        kl = tolower(unesc(k))
        if (kl != "name" && kl != "installdir") next
        rest = substr(line, i + 1)
        sub(/^[[:space:]]+/, "", rest)
        if (substr(rest, 1, 1) != "\"") next
        j = 2; m = length(rest); v = ""
        while (j <= m) {
            ch = substr(rest, j, 1)
            if (ch == "\\" && j < m) { v = v ch substr(rest, j + 1, 1); j += 2 }
            else if (ch == "\"") break
            else { v = v ch; j++ }
        }
        val = unesc(v)
        if (kl == "name" && cur_name == "") cur_name = val
        else if (kl == "installdir" && cur_dir == "") cur_dir = val
    }
    END { flush_file() }
    ' "$@" 2>/dev/null
}

cmd_list() {
    local tsv=0 kdlg=0 mode=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --tsv) tsv=1 ;;
            --kdialog) kdlg=1 ;;
            --lib)
                [ $# -ge 2 ] || die "--lib requires an argument"
                shift; mode="$1" ;;
            *) die "unknown option: $1" ;;
        esac
        shift
    done
    discover_libraries
    [ "${#LIB_PATH[@]}" -gt 0 ] || die "no Steam library found (looked in $STEAM_ROOT)"

    local -a indices=()
    local i
    if [ -n "$mode" ]; then
        i=$(lib_index_of "$mode") || die "unknown library: $mode"
        indices=("$i")
    else
        indices=("${!LIB_PATH[@]}")
    fi

    local lib f id name dir prefix dup sname sdir slbl row rest olib cnt
    local -a acfs=()
    for i in "${indices[@]}"; do
        lib="${LIB_PATH[$i]}"
        slbl="${LIB_LABEL[$i]//[$'\r']/}"
        slbl="${slbl//[$'\n\t']/ }"
        [ "$tsv" = 1 ] || [ "$kdlg" = 1 ] || printf '== %s  %s\n' "${LIB_LABEL[$i]}" "$lib"
        acfs=()
        for f in "$lib"/steamapps/appmanifest_*.acf; do
            [ -f "$f" ] && acfs+=("$f")
        done
        [ "${#acfs[@]}" -gt 0 ] || continue
        local off
        while IFS= read -r row; do
            [ -n "$row" ] || continue
            id="${row%%$'\t'*}"
            rest="${row#*$'\t'}"
            name="${rest%%$'\t'*}"
            dir="${rest#*$'\t'}"
            sname="${name:-$id}"
            sdir="$dir"

            if [ "$kdlg" = 1 ]; then
                # TSV on purpose: the caller builds kdialog's (tag, text, state) triples itself, so a
                # game name with spaces or quotes cannot be split into the wrong argument.
                printf '%s\t%s  ·  %s\n' "$id" "$sname" "$sdir"
                continue
            fi

            [ -d "$lib/steamapps/compatdata/$id" ] && prefix=1 || prefix=0
            cnt=0
            for olib in "${LIB_PATH[@]}"; do
                [ -f "$olib/steamapps/appmanifest_$id.acf" ] && cnt=$((cnt + 1))
            done
            [ "$cnt" -gt 1 ] && dup=1 || dup=0

            if [ "$tsv" = 1 ]; then
                printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$sname" "$sdir" "$slbl" "$prefix" "$dup"
            else
                printf '  %-9s %-42s prefix=%s%s\n' "$id" "$sname" \
                    "$([ "$prefix" = 1 ] && echo yes || echo no)" \
                    "$([ "$dup" = 1 ] && echo '  [!] 两个库都有 acf')"
            fi
        done < <(
            for ((off = 0; off < ${#acfs[@]}; off += 500)); do
                _acf_scan_lib "${acfs[@]:off:500}"
            done
        )
    done
}

cmd_preflight() {
    discover_libraries
    local running=0 total_games=0 i f
    steam_running && running=1
    for i in "${!LIB_PATH[@]}"; do
        for f in "${LIB_PATH[$i]}"/steamapps/appmanifest_*.acf; do
            [ -f "$f" ] && total_games=$((total_games + 1))
        done
    done
    printf 'steam_running=%s\n' "$running"
    printf 'libraries=%s\n' "${#LIB_PATH[@]}"
    printf 'games=%s\n' "$total_games"
    printf 'steam_root=%s\n' "$STEAM_ROOT"
    for i in "${!LIB_PATH[@]}"; do
        printf 'lib%s=%s|%s\n' "$i" "${LIB_LABEL[$i]}" "${LIB_PATH[$i]}"
    done
}

cmd_status() {
    local tsv=0
    if [ "${1:-}" = "--tsv" ]; then tsv=1; shift; fi
    local f any=0 base jid jname jstep jsrc jdst jdel
    for f in "$(jdir)"/*.journal; do
        [ -f "$f" ] || continue
        base=$(basename -- "$f" .journal)
        if [ $# -gt 0 ]; then
            [ "$base" = "$1" ] || continue
        fi
        any=1
        jid=$(j_get "$f" APPID)
        jname=$(sanitize_field "$(j_get "$f" NAME)")
        jstep=$(j_get "$f" STEP)
        jsrc=$(j_get "$f" SRC)
        jdst=$(j_get "$f" DST)
        jdel=$(j_get "$f" SOURCE_DELETED)
        [ -n "$jname" ] || jname="${jid:-$base}"
        [ -n "$jdel" ]  || jdel=0
        if [ "$tsv" = 1 ]; then
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$jid" "$jname" "$jstep" "$jsrc" "$jdst" "$jdel"
        else
            printf '%-10s %-38s %-14s %s\n' "$jid" "$jname" "$jstep" "$jsrc -> $jdst"
        fi
    done
    [ "$any" = 1 ] || { [ "$tsv" = 1 ] || msg "no migrations recorded"; }
}

# ---------------------------------------------------------------- move & verify

_dir_manifest() {   # <dir> -> NUL-delimited sorted entries (type, relpath, size/target)
    local r
    r=$(safe_find_root "$1")
    find "$r" -mindepth 1 \( \
        \( -type d -printf 'd\t%P\0' \) -o \
        \( -type f -printf 'f\t%P\t%s\0' \) -o \
        \( -type l -printf 'l\t%P\t%l\0' \) -o \
        \( -printf '%y\t%P\0' \) \
    \) | LC_ALL=C sort -z
}

_hash_slice_file() {   # <file> <size> -> head+mid+tail sha256 fingerprint
    local f="$1" sz="$2" chunk=65536 mid_blk
    if [ "$sz" -le $((chunk * 4)) ]; then
        sha256sum -- "$f" | awk '{ print $1 }'
        return
    fi
    mid_blk=$(( (sz / 2) / chunk ))
    {
        dd bs="$chunk" count=1 status=none < "$f"
        dd bs="$chunk" skip="$mid_blk" count=1 status=none < "$f"
        tail -c "$chunk" -- "$f"
    } | sha256sum | awk '{ print $1 }'
}

copy_verify() {   # <src> <dst>  -> 0 ok
    local src="$1" dst="$2" tmpdir m_src m_dst sf lf sl ll sb lb
    [ -d "$src" ] && [ -d "$dst" ] || { warn "verify: directory missing"; return 1; }

    tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/dd-verify.XXXXXX") || { warn "verify: mktemp failed"; return 1; }
    m_src="$tmpdir/src.manifest"
    m_dst="$tmpdir/dst.manifest"

    # Tier 1: Full structural manifest (every dir including empty dirs, every file+size, every symlink+target)
    if ! _dir_manifest "$src" > "$m_src"; then
        warn "verify: failed to scan source tree: $src"
        rm -rf -- "$tmpdir"
        return 1
    fi
    if ! _dir_manifest "$dst" > "$m_dst"; then
        warn "verify: failed to scan copy tree: $dst"
        rm -rf -- "$tmpdir"
        return 1
    fi
    if ! cmp -s -- "$m_src" "$m_dst"; then
        sf=$(dir_files "$src"); lf=$(dir_files "$dst")
        sl=$(dir_links "$src"); ll=$(dir_links "$dst")
        sb=$(dir_bytes "$src"); lb=$(dir_bytes "$dst")
        if [ "$sf" != "$lf" ]; then
            warn "file count differs: source $sf, copy $lf"
        elif [ "$sl" != "$ll" ]; then
            warn "symlink count differs: source $sl, copy $ll"
        elif [ "$sb" != "$lb" ]; then
            warn "byte count differs: source $sb, copy $lb"
        else
            warn "directory structure, file sizes, or symlink targets differ between source and copy"
        fi
        rm -rf -- "$tmpdir"
        return 1
    fi

    # Tier 2: Content verification (full sha256 for trees <= VERIFY_FULL_MAX; head/mid/tail sampling on top files above)
    local reg_bytes
    reg_bytes=$(find "$(safe_find_root "$src")" -type f -printf '%s\n' 2>/dev/null \
        | awk '{ s += $1 } END { printf "%.0f\n", s + 0 }')

    if [ "${reg_bytes:-0}" -le "$VERIFY_FULL_MAX" ]; then
        local h_src="$tmpdir/src.sha256" h_dst="$tmpdir/dst.sha256"
        if ! ( cd -- "$src" && find . -type f -printf '%P\0' | LC_ALL=C sort -z | xargs -0 -r sha256sum -- ) > "$h_src"; then
            warn "verify: failed to hash source files"
            rm -rf -- "$tmpdir"
            return 1
        fi
        if ! ( cd -- "$dst" && find . -type f -printf '%P\0' | LC_ALL=C sort -z | xargs -0 -r sha256sum -- ) > "$h_dst"; then
            warn "verify: failed to hash copy files"
            rm -rf -- "$tmpdir"
            return 1
        fi
        if ! cmp -s -- "$h_src" "$h_dst"; then
            warn "content checksum mismatch between source and copy"
            rm -rf -- "$tmpdir"
            return 1
        fi
    else
        local entry sz rel hs hd checked=0
        while IFS= read -r -d '' entry; do
            sz="${entry%%$'\t'*}"
            rel="${entry#*$'\t'}"
            hs=$(_hash_slice_file "$src/$rel" "$sz")
            hd=$(_hash_slice_file "$dst/$rel" "$sz")
            if [ -z "$hs" ] || [ "$hs" != "$hd" ]; then
                warn "content mismatch in sampled file: $rel"
                rm -rf -- "$tmpdir"
                return 1
            fi
            checked=$((checked + 1))
            [ "$checked" -ge 16 ] && break
        done < <(cd -- "$src" && find . -type f -printf '%s\t%P\0' | LC_ALL=C sort -z -t $'\t' -k1,1nr)
    fi

    rm -rf -- "$tmpdir"
    return 0
}

move_dir() {   # <src> <dst-parent>  -> moves src into dst-parent, same device = rename
    local src="$1" parent="$2" base tmp old
    base=$(basename -- "$src")
    if [ -e "$parent/$base" ]; then
        warn "destination already exists: $parent/$base"
        return 1
    fi
    if same_device "$src" "$parent"; then
        mv -T -- "$src" "$parent/$base" || return 1
    else
        tmp="$parent/.dd-move-tmp-$base"
        rm -rf -- "$tmp"
        if ! cp -a -- "$src" "$tmp"; then
            rm -rf -- "$tmp"
            return 1
        fi
        if ! copy_verify "$src" "$tmp"; then
            rm -rf -- "$tmp"
            return 1
        fi
        if ! mv -T -- "$tmp" "$parent/$base"; then
            rm -rf -- "$tmp"
            return 1
        fi
        # Atomically hide source before recursive deletion so a kill mid-rm never leaves a half-deleted source
        old="$src.dd-move-old"
        rm -rf -- "$old"
        if mv -T -- "$src" "$old"; then
            rm -rf -- "$old"
        else
            rm -rf -- "$src"
        fi
    fi
    return 0
}

cmd_move() {
    local to="" dry=0 del_src=0 ids=() a
    while [ $# -gt 0 ]; do
        case "$1" in
            --to)
                [ $# -ge 2 ] || die "--to requires an argument"
                shift; to="$1" ;;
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

    if [ "$dry" = 0 ]; then
        acquire_lock
        mkdir -p -- "$dst/steamapps/common" "$dst/steamapps/compatdata" || die "cannot write to $dst"
    fi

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
        msg "汇总：成功 $okn 个，失败 $badn 个。请检查上方输出与 $PROG status。"
    fi
    return $rc
}

move_one() {
    local id="$1" dst="$2" dry="$3" del_src="$4"
    local src f name dir src_body dst_body dst_body_tmp src_pfx dst_pfx src_acf dst_acf
    local body_bytes pfx_bytes need_body need_pfx avail_body avail_pfx

    if ! valid_appid "$id"; then
        warn "invalid appid: $id"
        return 1
    fi
    src=$(app_lib "$id") || { warn "appid $id: no appmanifest in any library"; return 1; }
    if [ "$(other_libs "$id" | wc -l)" -gt 1 ]; then
        warn "appid $id: appmanifest exists in multiple libraries; resolve duplicates first"
        return 1
    fi
    f="$src/steamapps/appmanifest_$id.acf"
    name=$(acf_get "$f" name)
    dir=$(acf_get "$f" installdir)

    if ! valid_installdir "$dir"; then
        warn "appid $id: acf has missing or invalid installdir: '$dir'"
        return 1
    fi
    if [ "$src" = "$dst" ] || same_path "$src" "$dst"; then
        warn "appid $id is already in $dst"
        return 1
    fi

    src_body="$src/steamapps/common/$dir"
    dst_body="$dst/steamapps/common/$dir"
    dst_body_tmp="$dst/steamapps/common/.dd-move-tmp-$dir"
    src_pfx="$src/steamapps/compatdata/$id"
    dst_pfx="$dst/steamapps/compatdata/$id"
    src_acf="$f"
    dst_acf="$dst/steamapps/appmanifest_$id.acf"

    if [ -f "$dst_acf" ]; then warn "appid $id: destination already has $dst_acf"; return 1; fi
    if [ ! -d "$src_body" ]; then warn "appid $id: install directory is missing: $src_body"; return 1; fi
    if [ -e "$dst_body" ]; then warn "appid $id: destination already has $dst_body"; return 1; fi

    J_APPID="$id"; J_NAME="$name"; J_INSTALLDIR="$dir"
    J_SRC="$src"; J_DST="$dst"
    J_PREFIX="$([ -d "$src_pfx" ] && echo 1 || echo 0)"
    J_BODY_COPIED=0; J_PREFIX_MOVED=0; J_ACF_MOVED=0; J_SOURCE_DELETED=0

    if [ "$J_PREFIX" = 1 ] && [ -e "$dst_pfx" ]; then
        warn "appid $id: destination already has prefix $dst_pfx"
        return 1
    fi

    body_bytes=$(dir_bytes "$src_body")
    pfx_bytes=0
    [ "$J_PREFIX" = 1 ] && pfx_bytes=$(dir_bytes "$src_pfx")

    # Compute required free space per target filesystem (handles DroidDeck split-mount compatdata)
    local common_probe="$dst/steamapps/common"
    [ -d "$common_probe" ] || common_probe="$dst/steamapps"
    local pfx_probe="$dst/steamapps/compatdata"
    [ -d "$pfx_probe" ] || pfx_probe="$dst/steamapps"

    need_body="$body_bytes"
    need_pfx=0
    if [ "$J_PREFIX" = 1 ]; then
        if same_device "$src_pfx" "$pfx_probe"; then
            need_pfx=0   # same-device rename costs 0 extra bytes
        elif same_device "$common_probe" "$pfx_probe"; then
            need_body=$((need_body + pfx_bytes))
        else
            need_pfx="$pfx_bytes"
        fi
    fi

    avail_body=$(avail_bytes "$common_probe" || true)
    avail_pfx=""
    [ "$need_pfx" -gt 0 ] && avail_pfx=$(avail_bytes "$pfx_probe" || true)

    msg ""
    msg "== $id  ${name:-?}"
    msg "   安装目录   $dir"
    msg "   源         $src"
    msg "   目标       $dst"
    msg "   需要空间   $(human "$need_body")   可用 $([ -n "$avail_body" ] && human "$avail_body" || echo 未知)"
    if [ "$J_PREFIX" = 1 ]; then
        msg "   Proton 前缀 有，$(human "$pfx_bytes")$([ "$need_pfx" = 0 ] && same_device "$src_pfx" "$pfx_probe" && echo '（同设备直接重命名）')"
    else
        msg "   Proton 前缀 无"
    fi

    if [[ "$avail_body" =~ ^[0-9]+$ ]] && [ "$need_body" -gt "$avail_body" ]; then
        warn "appid $id: not enough free space at destination ($common_probe: need $(human "$need_body"), avail $(human "$avail_body"))"
        return 1
    fi
    if [ "$need_pfx" -gt 0 ] && [[ "$avail_pfx" =~ ^[0-9]+$ ]] && [ "$need_pfx" -gt "$avail_pfx" ]; then
        warn "appid $id: not enough free space for prefix ($pfx_probe: need $(human "$need_pfx"), avail $(human "$avail_pfx"))"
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

    j_write "$id" start || return 1

    # 1. body (stage into temp dir, verify, then rename atomically)
    msg "   -> 复制游戏本体…"
    rm -rf -- "$dst_body_tmp"
    if ! cp -a -- "$src_body" "$dst_body_tmp"; then
        warn "copy failed"
        rm -rf -- "$dst_body_tmp"
        j_write "$id" failed || true
        return 1
    fi
    if ! copy_verify "$src_body" "$dst_body_tmp"; then
        warn "copy does not match the source; removing the copy"
        rm -rf -- "$dst_body_tmp"
        j_write "$id" failed || true
        return 1
    fi
    if ! mv -T -- "$dst_body_tmp" "$dst_body"; then
        warn "failed to finalize game directory move"
        rm -rf -- "$dst_body_tmp"
        j_write "$id" failed || true
        return 1
    fi
    J_BODY_COPIED=1
    j_write "$id" body_copied || warn "journal update failed after body_copied"
    msg "      本体完成，$(dir_files "$dst_body") 个文件"

    # 2. prefix
    if [ "$J_PREFIX" = 1 ]; then
        msg "   -> 移动 Proton 前缀…"
        if ! move_dir "$src_pfx" "$dst/steamapps/compatdata"; then
            warn "prefix move failed; running rollback"
            do_rollback "$id" 0 || warn "appid $id: automatic rollback failed; inspect '$PROG status' and run '$PROG rollback $id'"
            return 1
        fi
        J_PREFIX_MOVED=1
        j_write "$id" prefix_moved || warn "journal update failed after prefix_moved"
        msg "      前缀完成"
    else
        msg "   -> 没有 Proton 前缀，跳过"
    fi

    # 3. acf last
    msg "   -> 移动 appmanifest…"
    if ! mv -T -- "$src_acf" "$dst_acf"; then
        warn "acf move failed; running rollback"
        do_rollback "$id" 0 || warn "appid $id: automatic rollback failed; inspect '$PROG status' and run '$PROG rollback $id'"
        return 1
    fi
    J_ACF_MOVED=1
    j_write "$id" acf_moved || warn "journal update failed after acf_moved"

    # 4. optional source cleanup
    if [ "$del_src" = 1 ]; then
        msg "   -> 删除源副本…"
        if rm -rf -- "$src_body"; then
            J_SOURCE_DELETED=1
        else
            warn "failed to delete source copy: $src_body"
        fi
        j_write "$id" done || true
    else
        j_write "$id" done || true
    fi

    msg "   完成。$([ "$J_SOURCE_DELETED" = 1 ] || echo "源副本仍在 $src_body")"
    return 0
}

# ---------------------------------------------------------------- rollback / cleanup

do_rollback() {   # <appid> <dry>
    local id="$1" dry="$2"
    if ! j_load "$id"; then
        warn "appid $id: no valid journal, nothing to roll back"
        return 1
    fi

    local src="$J_SRC" dst="$J_DST" dir="$J_INSTALLDIR"
    local src_body="$src/steamapps/common/$dir" dst_body="$dst/steamapps/common/$dir"
    local dst_body_tmp="$dst/steamapps/common/.dd-move-tmp-$dir"
    local restore_tmp="$src/steamapps/common/.dd-move-restore-$dir"
    local src_pfx="$src/steamapps/compatdata/$id"  dst_pfx="$dst/steamapps/compatdata/$id"
    local src_acf="$src/steamapps/appmanifest_$id.acf" dst_acf="$dst/steamapps/appmanifest_$id.acf"

    msg "== rollback $id  ${J_NAME:-}  (step=$J_STEP)"
    if [ "$dry" = 1 ]; then
        msg "   [dry-run] 本体: 若源缺失从 $dst_body 拷回，否则清理目标副本"
        msg "   [dry-run] prefix: $dst_pfx -> $src_pfx (如果已移动)"
        msg "   [dry-run] acf: $dst_acf -> $src_acf"
        return 0
    fi

    if [ ! -d "$src/steamapps" ]; then
        warn "appid $id: source library steamapps is missing/unmounted: $src/steamapps"
        return 1
    fi
    if same_path "$src" "$dst"; then
        warn "appid $id: source and destination refer to the same path; refusing"
        return 1
    fi

    mkdir -p -- "$src/steamapps/common" "$src/steamapps/compatdata" || {
        warn "appid $id: cannot prepare source directories in $src"
        return 1
    }

    # Clean up any leftover staging/deleting temp directories from interrupted runs
    rm -rf -- "$dst_body_tmp" \
              "$dst/steamapps/compatdata/.dd-move-tmp-$id" \
              "$src/steamapps/compatdata/.dd-move-tmp-$id" \
              "$restore_tmp" \
              "$dst/steamapps/common/.dd-move-restore-$dir" \
              "$src_pfx.dd-move-old" \
              "$dst_pfx.dd-move-old" 2>/dev/null || true

    local rc=0 body_missing=0

    # 1. Ensure source body exists BEFORE moving acf back or deleting dst_body
    if [ ! -d "$src_body" ]; then
        if [ -d "$dst_body" ]; then
            local need avail
            need=$(dir_bytes "$dst_body")
            avail=$(avail_bytes "$src/steamapps/common" || true)
            if [[ "$avail" =~ ^[0-9]+$ ]] && [ "$need" -gt "$avail" ]; then
                warn "appid $id: not enough free space in $src/steamapps/common to restore body (need $(human "$need"), avail $(human "$avail"))"
                return 1
            fi
            msg "   -> 源本体缺失，正在从目标拷回…"
            if ! cp -a -- "$dst_body" "$restore_tmp"; then
                rm -rf -- "$restore_tmp"
                warn "appid $id: body restore copy failed"
                return 1
            fi
            if ! copy_verify "$dst_body" "$restore_tmp"; then
                rm -rf -- "$restore_tmp"
                warn "appid $id: body restore verification failed"
                return 1
            fi
            if ! mv -T -- "$restore_tmp" "$src_body"; then
                rm -rf -- "$restore_tmp"
                warn "appid $id: body restore finalize failed"
                return 1
            fi
            J_SOURCE_DELETED=0
            j_write "$id" "$J_STEP" || true
            msg "   -> 已把本体拷回源位置"
        else
            warn "appid $id: install directory is missing in BOTH source and destination ($src_body / $dst_body)"
            body_missing=1
            rc=1
        fi
    fi

    # 2. Restore Proton prefix (check real filesystem state, even if crash happened right before J_PREFIX_MOVED=1)
    if [ "$J_PREFIX" = 1 ] || [ "$J_PREFIX_MOVED" = 1 ]; then
        if [ -d "$dst_pfx" ] && [ ! -e "$src_pfx" ]; then
            if ! move_dir "$dst_pfx" "$src/steamapps/compatdata"; then
                warn "appid $id: prefix restore failed"
                return 1
            fi
            msg "   -> 前缀已还原"
            J_PREFIX_MOVED=0
            j_write "$id" "$J_STEP" || true
        elif [ -d "$dst_pfx" ] && [ -d "$src_pfx" ]; then
            if copy_verify "$src_pfx" "$dst_pfx"; then
                rm -rf -- "$dst_pfx"
                msg "   -> 已清理目标重复前缀（源前缀完好）"
                J_PREFIX_MOVED=0
                j_write "$id" "$J_STEP" || true
            else
                warn "appid $id: both source and destination prefixes exist and differ; refusing to delete $dst_pfx"
                return 1
            fi
        elif [ "$J_PREFIX_MOVED" = 1 ] && [ ! -d "$src_pfx" ]; then
            warn "appid $id: prefix missing in both source and destination"
            rc=1
        fi
    fi

    # 3. Restore appmanifest
    if [ -f "$dst_acf" ] && [ ! -f "$src_acf" ]; then
        if ! mv -T -- "$dst_acf" "$src_acf"; then
            warn "appid $id: acf restore failed"
            return 1
        fi
        msg "   -> acf 已还原"
        J_ACF_MOVED=0
        j_write "$id" "$J_STEP" || true
    elif [ "$J_ACF_MOVED" = 1 ] && [ ! -f "$dst_acf" ] && [ ! -f "$src_acf" ]; then
        warn "appid $id: appmanifest missing in both source and destination"
        rc=1
    fi

    # 4. Delete destination body copy ONLY if source body is present and dst_acf is gone
    if [ -d "$dst_body" ]; then
        if [ -d "$src_body" ] && [ ! -f "$dst_acf" ]; then
            if rm -rf -- "$dst_body"; then
                msg "   -> 已删除目标副本（源完好）"
                J_BODY_COPIED=0
            else
                warn "appid $id: failed to delete destination copy $dst_body"
                rc=1
            fi
        else
            warn "appid $id: refusing to remove $dst_body because source body is missing or dst acf still exists"
            rc=1
        fi
    else
        [ "$body_missing" = 0 ] && J_BODY_COPIED=0
    fi

    if [ "$rc" = 0 ]; then
        J_SOURCE_DELETED=0
        j_write "$id" rolled_back || return 1
        msg "   回滚完成"
        return 0
    else
        j_write "$id" failed || true
        warn "appid $id: rollback completed with errors; inspect files manually"
        return 1
    fi
}

cmd_rollback() {
    local dry=0 all=0 ids=() a
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) dry=1 ;;
            --all) all=1 ;;
            -*) die "unknown option: $1" ;;
            *) ids+=("$1") ;;
        esac
        shift
    done

    if [ "$all" = 1 ]; then
        local f
        ids=()
        for f in "$(jdir)"/*.journal; do
            [ -f "$f" ] || continue
            ids+=("$(basename -- "$f" .journal)")
        done
    fi
    [ "${#ids[@]}" -gt 0 ] || die "no appid given"

    if [ "$dry" = 0 ]; then
        steam_running && die "Steam is running. Quit it completely first."
        acquire_lock
    fi
    local rc=0
    for a in "${ids[@]}"; do
        do_rollback "$a" "$dry" || rc=1
    done
    return $rc
}

_other_acf_uses_dir() {   # <lib> <appid> <installdir> -> 0 if another acf in <lib> uses <installdir>
    local lib="$1" skip_id="$2" want_dir="$3" f fid fdir
    for f in "$lib"/steamapps/appmanifest_*.acf; do
        [ -f "$f" ] || continue
        fid=$(basename -- "$f" .acf); fid="${fid#appmanifest_}"
        [ "$fid" = "$skip_id" ] && continue
        fdir=$(acf_get "$f" installdir)
        [ "$fdir" = "$want_dir" ] && return 0
    done
    return 1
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

    if [ "$dry" = 0 ]; then
        steam_running && die "Steam is running. Quit it completely first."
        acquire_lock
    fi

    local rc=0
    for a in "${ids[@]}"; do
        if ! j_load "$a"; then
            warn "appid $a: no valid journal"
            rc=1; continue
        fi
        case "$J_STEP" in
            done|acf_moved) ;;
            *)
                warn "appid $a: migration state is '$J_STEP' (not completed), refusing to delete source"
                rc=1; continue ;;
        esac

        local src_body="$J_SRC/steamapps/common/$J_INSTALLDIR"
        local dst_body="$J_DST/steamapps/common/$J_INSTALLDIR"
        local src_acf="$J_SRC/steamapps/appmanifest_$a.acf"
        local dst_acf="$J_DST/steamapps/appmanifest_$a.acf"

        if [ -f "$src_acf" ]; then
            warn "appid $a: source still has $src_acf — refusing to delete source copy"
            rc=1; continue
        fi
        if [ ! -f "$dst_acf" ]; then
            warn "appid $a: $dst_acf missing — not the destination any more, refusing"
            rc=1; continue
        fi
        local dst_acf_dir
        dst_acf_dir=$(acf_get "$dst_acf" installdir)
        if [ "$dst_acf_dir" != "$J_INSTALLDIR" ]; then
            warn "appid $a: destination acf installdir ('$dst_acf_dir') does not match journal ('$J_INSTALLDIR'), refusing"
            rc=1; continue
        fi
        if [ ! -d "$dst_body" ]; then
            warn "appid $a: destination install directory missing, refusing"
            rc=1; continue
        fi
        if [ "$J_PREFIX" = 1 ] && [ -d "$J_SRC/steamapps/compatdata/$a" ]; then
            warn "appid $a: Proton prefix still exists at source ($J_SRC/steamapps/compatdata/$a), refusing"
            rc=1; continue
        fi
        if [ ! -d "$src_body" ]; then
            msg "appid $a: source copy already gone"
            if [ "$dry" = 0 ] && [ "$J_SOURCE_DELETED" != 1 ]; then
                J_SOURCE_DELETED=1
                j_write "$a" done || true
            fi
            continue
        fi
        if same_path "$src_body" "$dst_body"; then
            warn "appid $a: source and destination resolve to the same directory, refusing"
            rc=1; continue
        fi
        if _other_acf_uses_dir "$J_SRC" "$a" "$J_INSTALLDIR"; then
            warn "appid $a: another appmanifest in $J_SRC references installdir '$J_INSTALLDIR', refusing"
            rc=1; continue
        fi
        local sf df_cnt
        sf=$(dir_files "$src_body")
        df_cnt=$(dir_files "$dst_body")
        if [ "$sf" -gt 0 ] && [ "$df_cnt" -eq 0 ]; then
            warn "appid $a: destination directory is empty while source has $sf files, refusing"
            rc=1; continue
        fi

        if [ "$dry" = 1 ]; then
            msg "[dry-run] rm -rf \"$src_body\"  ($(human "$(dir_bytes "$src_body")"))"
        else
            if rm -rf -- "$src_body"; then
                msg "appid $a: 已删除源副本 $src_body"
                J_SOURCE_DELETED=1
                j_write "$a" done || true
            else
                warn "appid $a: failed to delete $src_body"
                rc=1
            fi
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
