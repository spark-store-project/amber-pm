#!/bin/bash
# =============================================================================
# apm-db.sh —— APM 已安装包数据库
#
# 每个包一个目录：$APM_STATE_DIR/db/<包名>/
#   status     包状态（Debian control 风格的单行字段）
#   files.list 该包安装的文件（绝对逻辑路径，一行一个；用于卸载/升级清理）
# 包本体仍然在 /var/lib/apm/<包名>/，数据库只记录状态，删除包目录不代表卸载。
# =============================================================================

apm_db_pkg_dir() {
    printf '%s/%s\n' "$APM_DB_DIR" "$1"
}

# 只读命令（apm check 等）可以一次载入状态快照，避免对每个字段反复启动 awk。
# 快照只在当前进程的只读阶段启用；任何数据库写入都会清掉它。
declare -gA _APM_DB_SNAP_FIELDS=()
declare -gA _APM_DB_SNAP_PKGS=()
_APM_DB_SNAPSHOT_READY=0

_apm_db_snapshot_build() {
    local d pkg line key val
    _APM_DB_SNAP_FIELDS=()
    _APM_DB_SNAP_PKGS=()
    _APM_DB_SNAPSHOT_READY=1
    [ -d "$APM_DB_DIR" ] || return 0
    for d in "$APM_DB_DIR"/*/; do
        [ -f "${d}status" ] || continue
        d="${d%/}"
        pkg="${d##*/}"
        _APM_DB_SNAP_PKGS[$pkg]=1
        while IFS= read -r line; do
            case "$line" in
                *": "*)
                    key="${line%%: *}"
                    val="${line#*: }"
                    _APM_DB_SNAP_FIELDS["$pkg|$key"]="$val"
                    ;;
            esac
        done < "${d}/status"
    done
}

_apm_db_snapshot_clear() {
    _APM_DB_SNAPSHOT_READY=0
    _APM_DB_SNAP_FIELDS=()
    _APM_DB_SNAP_PKGS=()
}

apm_db_installed() {
    if [ "${_APM_DB_SNAPSHOT_READY:-0}" = "1" ]; then
        [ -n "${_APM_DB_SNAP_PKGS[$1]:-}" ]
        return
    fi
    # 热路径（list 等会遍历所有包）：不要用 $(apm_db_pkg_dir ...)，省掉 fork
    [ -f "$APM_DB_DIR/$1/status" ]
}

apm_db_field() { # 包名 字段
    local f
    if [ "${_APM_DB_SNAPSHOT_READY:-0}" = "1" ]; then
        [ -n "${_APM_DB_SNAP_PKGS[$1]:-}" ] || return 1
        printf '%s\n' "${_APM_DB_SNAP_FIELDS[$1|$2]:-}"
        return 0
    fi
    f="$APM_DB_DIR/$1/status"
    [ -f "$f" ] || return 1
    awk -v k="$2" '
        index($0, k ": ") == 1 { print substr($0, length(k) + 3); exit }' "$f"
}

apm_db_version() { apm_db_field "$1" Version; }
apm_db_arch() { apm_db_field "$1" Architecture; }
apm_db_depends() { apm_db_field "$1" Depends; }
apm_db_pre_depends() { apm_db_field "$1" Pre-Depends; }
apm_db_provides() { apm_db_field "$1" Provides; }
apm_db_conflicts() { apm_db_field "$1" Conflicts; }
apm_db_breaks() { apm_db_field "$1" Breaks; }
apm_db_replaces() { apm_db_field "$1" Replaces; }
apm_db_recommends() { apm_db_field "$1" Recommends; }
apm_db_suggests() { apm_db_field "$1" Suggests; }
apm_db_auto() { apm_db_field "$1" Auto; }
apm_db_held() { apm_db_field "$1" Held; }
apm_db_source() { apm_db_field "$1" Source; }
apm_db_installed_at() { apm_db_field "$1" Installed-At; }

apm_db_list() {
    local d
    if [ "${_APM_DB_SNAPSHOT_READY:-0}" = "1" ]; then
        for d in "${!_APM_DB_SNAP_PKGS[@]}"; do
            printf '%s\n' "$d"
        done
        return 0
    fi
    [ -d "$APM_DB_DIR" ] || return 0
    for d in "$APM_DB_DIR"/*/; do
        [ -f "${d}status" ] || continue
        # 用参数展开代替 basename，避免每个包启动一个外部进程
        d="${d%/}"
        printf '%s\n' "${d##*/}"
    done
}

apm_db_count() {
    apm_db_list | wc -l | tr -d ' '
}

# 写入状态：参数依次为 包名 版本 架构 依赖 安装大小KB 来源 SHA256 Auto Held
# 以及可选的关系字段 Pre-Depends Provides Conflicts Breaks Replaces Recommends Suggests。
# 先写临时文件再改名：安装途中被打断时，status 要么是旧的、要么是完整的新的，
# 不会出现只有一半内容（或空文件）的“已安装”记录。
apm_db_write_status() {
    local pkg="$1" version="$2" arch="$3" depends="$4" size="$5" source="$6" sha="$7" auto="$8" held="$9"
    local pre="${10:-}" provides="${11:-}" conflicts="${12:-}" breaks="${13:-}"
    local replaces="${14:-}" recommends="${15:-}" suggests="${16:-}"
    local dir tmp
    _apm_db_snapshot_clear
    dir="$(apm_db_pkg_dir "$pkg")"
    mkdir -p "$dir" || return 1
    tmp="$dir/.status.tmp"
    if ! {
        printf 'Package: %s\n' "$pkg"
        printf 'Status: install ok installed\n'
        printf 'Version: %s\n' "$version"
        printf 'Architecture: %s\n' "$arch"
        [ -n "$depends" ] && printf 'Depends: %s\n' "$depends"
        [ -n "$pre" ] && printf 'Pre-Depends: %s\n' "$pre"
        [ -n "$provides" ] && printf 'Provides: %s\n' "$provides"
        [ -n "$conflicts" ] && printf 'Conflicts: %s\n' "$conflicts"
        [ -n "$breaks" ] && printf 'Breaks: %s\n' "$breaks"
        [ -n "$replaces" ] && printf 'Replaces: %s\n' "$replaces"
        [ -n "$recommends" ] && printf 'Recommends: %s\n' "$recommends"
        [ -n "$suggests" ] && printf 'Suggests: %s\n' "$suggests"
        [ -n "$size" ] && printf 'Installed-Size: %s\n' "$size"
        [ -n "$source" ] && printf 'Source: %s\n' "$source"
        [ -n "$sha" ] && printf 'Source-SHA256: %s\n' "$sha"
        printf 'Auto: %s\n' "${auto:-0}"
        printf 'Held: %s\n' "${held:-0}"
        printf 'Installed-At: %s\n' "$(date +%s)"
    } > "$tmp" 2>/dev/null; then
        rm -f -- "$tmp"
        return 1
    fi
    mv -f -- "$tmp" "$dir/status" || {
        rm -f -- "$tmp"
        return 1
    }
    return 0
}

# 写文件清单（同样先写临时文件再改名；清单写不出来就按安装失败处理，
# 否则以后卸载/升级会漏掉这些文件，留下删不掉的垃圾）
apm_db_write_files() { # 包名 文件清单
    local dir tmp
    dir="$(apm_db_pkg_dir "$1")"
    mkdir -p "$dir" || return 1
    tmp="$dir/.files.list.tmp"
    if [ -f "$2" ]; then
        if ! sort -u -- "$2" > "$tmp" 2>/dev/null; then
            rm -f -- "$tmp"
            return 1
        fi
    elif ! : > "$tmp" 2>/dev/null; then
        return 1
    fi
    mv -f -- "$tmp" "$dir/files.list" || {
        rm -f -- "$tmp"
        return 1
    }
    return 0
}

apm_db_files() { # 包名
    local f
    f="$(apm_db_pkg_dir "$1")/files.list"
    [ -f "$f" ] && cat "$f"
}

# 保存原始 deb 的 control（完整保留 Maintainer/Description/Section 等字段），
# 供 apm repack 重建控制信息使用。安装失败由安装事务回滚旧文件/删除新文件。
apm_db_write_control() { # 包名 deb路径
    local pkg="$1" deb="$2" dir tmp
    dir="$(apm_db_pkg_dir "$pkg")"
    mkdir -p "$dir" || return 1
    tmp="$dir/.control.tmp"
    if ! apm_deb_control "$deb" > "$tmp" 2>/dev/null || [ ! -s "$tmp" ]; then
        rm -f -- "$tmp"
        return 1
    fi
    chmod 0644 -- "$tmp" 2>/dev/null || true
    mv -f -- "$tmp" "$dir/control" || {
        rm -f -- "$tmp"
        return 1
    }
}

apm_db_files_count() {
    local f n
    f="$(apm_db_pkg_dir "$1")/files.list"
    [ -f "$f" ] || { echo 0; return; }
    n="$(grep -c . "$f" 2>/dev/null || echo 0)"
    echo "$n"
}

apm_db_remove() { # 包名
    local dir
    _apm_db_snapshot_clear
    dir="$(apm_db_pkg_dir "$1")"
    [ -d "$dir" ] || return 0
    rm -rf -- "$dir"
}

apm_history_file() {
    printf '%s/history.log\n' "${APM_CONF_DIR:-$APM_STATE_DIR/apm-conf}"
}

apm_history_append() { # 已格式化的单行记录
    local f max count tmp
    f="$(apm_history_file)"
    mkdir -p "${APM_CONF_DIR:-$APM_STATE_DIR/apm-conf}" 2>/dev/null || return 1
    printf '%s\n' "$1" >> "$f" 2>/dev/null || return 1
    max="${APM_HISTORY_MAX_LINES:-10000}"
    case "$max" in '' | *[!0-9]*) max=10000 ;; esac
    [ "$max" -gt 0 ] || return 0
    count="$(wc -l < "$f" 2>/dev/null || echo 0)"
    case "$count" in '' | *[!0-9]*) count=0 ;; esac
    [ "$count" -gt "$max" ] || return 0
    tmp="${f}.tmp.$$"
    if tail -n "$max" -- "$f" > "$tmp" 2>/dev/null; then
        mv -f -- "$tmp" "$f" 2>/dev/null || rm -f -- "$tmp"
    else
        rm -f -- "$tmp"
    fi
}

# 记录一条包操作历史：时间、动作、包名、旧版本、新版本
apm_history_add() { # 动作 包名 旧版本 新版本
    apm_history_append "$(printf '%s\t%s\t%s\t%s\t%s' \
        "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$1" "$2" "${3:--}" "${4:--}")"
}

apm_db_set_flag() { # 包名 字段 值
    local f
    _apm_db_snapshot_clear
    f="$(apm_db_pkg_dir "$1")/status"
    [ -f "$f" ] || return 1
    local key="$2" val="$3" tmp
    tmp="${f}.tmp"
    awk -v k="$key" -v v="$val" '
        BEGIN { done = 0 }
        index($0, k ": ") == 1 { print k ": " v; done = 1; next }
        { print }
        END { if (!done) print k ": " v }' "$f" > "$tmp" && mv -f "$tmp" "$f"
}

# 文件属于哪些已安装包（用于卸载时避免删掉共享文件）
apm_db_owner() { # 路径
    local d pkg
    for d in "$APM_DB_DIR"/*/; do
        [ -f "${d}files.list" ] || continue
        pkg="$(basename -- "$d")"
        if grep -Fxq -- "$1" "${d}files.list" 2>/dev/null; then
            printf '%s\n' "$pkg"
        fi
    done
}

# 汇总其它包的全部文件（卸载时构建一次，避免每个文件都 grep 全部包）
apm_db_other_files() { # 要排除的包名（可为空） -> 每行一个路径
    local d pkg
    for d in "$APM_DB_DIR"/*/; do
        [ -f "${d}files.list" ] || continue
        pkg="$(basename -- "$d")"
        [ "$pkg" = "$1" ] && continue
        cat "${d}files.list"
    done | sort -u
}

# 已安装包占用的磁盘（含 rootfs 层）
apm_db_disk_usage() { # 包名
    local dir
    dir="$(apm_p "/var/lib/apm/$1")"
    [ -d "$dir" ] && du -sh -- "$dir" 2>/dev/null | cut -f1
}
