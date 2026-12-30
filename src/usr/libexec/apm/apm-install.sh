#!/bin/bash
# =============================================================================
# apm-install.sh —— 安装 / 卸载 / 升级 / 查询（原生实现，不用 apt/dpkg）
#
# 包仍然装在 /var/lib/apm/<包名>/（与旧布局一致，运行时的 overlay 逻辑不变）；
# 状态记录在 /var/lib/apm/apm-conf/db/。安装步骤：解析依赖 → 下载并校验 .deb →
# 解包到 staging 并检查路径 → 写入文件 → base 包执行 ace-init → 记录数据库。
# =============================================================================

# ---------------------------------------------------------------------------
# 小工具
# ---------------------------------------------------------------------------
apm_pkg_root() { printf '%s/var/lib/apm/%s\n' "$APM_ROOT" "$1"; }

# 用户显式指定的版本（apm install <pkg>=<version>）：包名 -> 版本
declare -A _APM_PIN_VERSION=()
# 目标版本：显式指定优先，否则用仓库里的候选版本
_apm_target_version() { # 包名
    local v="${_APM_PIN_VERSION[$1]:-}"
    if [ -n "$v" ]; then
        printf '%s\n' "$v"
    else
        apm_repo_version "$1"
    fi
}

# ---------------------------------------------------------------------------
# 包名通配符（* ? []）
#
# install/remove 等命令的包名参数支持 glob，例如：
#   sudo apm install 'deepin-*'
#   sudo apm remove 'amber-*'
# 建议加引号，避免被当前目录里的同名文件提前展开。不含通配符的参数原样返回。
# ---------------------------------------------------------------------------
_apm_pkg_has_glob() {
    case "$1" in
        *[\*\?\[]*) return 0 ;;
        *) return 1 ;;
    esac
}

# 展开包名通配符：来源 repo / installed / both，结果为每行一个包名（去重）。
# 任一模式匹配不到包时输出错误并返回 1。
apm_expand_pkg_patterns() { # 来源 包名...
    local source="$1"
    shift
    [ $# -gt 0 ] || return 0

    local -a universe=()
    local universe_ready=0
    local -a unmatched=()
    local -A seen=()
    local arg name found

    for arg in "$@"; do
        if ! _apm_pkg_has_glob "$arg"; then
            [ "${seen[$arg]:-0}" = "1" ] && continue
            seen[$arg]=1
            printf '%s\n' "$arg"
            continue
        fi

        # 只在真的用到通配符时才读取索引/数据库
        if [ "$universe_ready" = "0" ]; then
            case "$source" in
                repo) mapfile -t universe < <(apm_repo_names) ;;
                installed) mapfile -t universe < <(apm_db_list) ;;
                removable) mapfile -t universe < <({ apm_db_list; apm_pkg_leftovers; } | sort -u) ;;
                *) mapfile -t universe < <({ apm_db_list; apm_repo_names; } | sort -u) ;;
            esac
            universe_ready=1
        fi

        found=0
        for name in "${universe[@]}"; do
            [ -n "$name" ] || continue
            # shellcheck disable=SC2053 # 右侧必须保留为 glob 模式
            [[ "$name" == $arg ]] || continue
            found=1
            [ "${seen[$name]:-0}" = "1" ] && continue
            seen[$name]=1
            printf '%s\n' "$name"
        done
        [ "$found" = "1" ] || unmatched+=("$arg")
    done

    if [ ${#unmatched[@]} -gt 0 ]; then
        for arg in "${unmatched[@]}"; do
            log.error "$(printf "$(apm_t "没有匹配的软件包: %s" "No packages match: %s")" "$arg")"
        done
        return 1
    fi
    return 0
}

# 当前登录/所有用户的家目录（卸载时清理 ~/.apm/<包名>）
apm_home_dirs() {
    if [ -n "${APM_HOME_DIRS:-}" ]; then
        printf '%s\n' "$APM_HOME_DIRS"
        return 0
    fi
    [ -d /root ] && printf '%s\n' /root
    local h
    for h in /home/*; do
        [ -d "$h" ] && printf '%s\n' "$h"
    done
    return 0
}

# 没有数据库记录、但包目录还在的包（安装失败的残留）。
# 早期版本安装失败只删 staging，已经写进 /var/lib/apm/<包名> 的文件会留下来，
# 而 apm remove 只认数据库记录，于是这些目录永远删不掉。
apm_pkg_leftovers() {
    local d name
    [ -d "$APM_STATE_DIR" ] || return 0
    for d in "$APM_STATE_DIR"/*/; do
        [ -d "$d" ] || continue
        d="${d%/}"
        name="${d##*/}"
        case "$name" in
            apm | apm-conf | .*) continue ;;
        esac
        [ -f "$APM_DB_DIR/$name/status" ] && continue
        printf '%s\n' "$name"
    done
    return 0
}

# 从依赖字符串里提取所有候选包名（忽略版本约束和替代关系）
apm_dep_names() { # "a (>= 1), b | c" -> a / b / c
    [ -n "$1" ] || return 0
    printf '%s\n' "$1" | tr ',' '\n' | while IFS= read -r item; do
        printf '%s\n' "$item" | tr '|' '\n'
    done | while IFS= read -r alt; do
        alt="${alt#"${alt%%[![:space:]]*}"}"
        alt="${alt%"${alt##*[![:space:]]}"}"
        [ -n "$alt" ] || continue
        alt="${alt%%(*}"
        alt="${alt%%:*}"
        alt="${alt%"${alt##*[![:space:]]}"}"
        [ -n "$alt" ] && printf '%s\n' "$alt"
    done
}

# 版本是否满足约束：版本 运算符 要求版本
_apm_ver_satisfies() { # version op required
    local v="$1" op="$2" req="$3" c
    [ -n "$req" ] || return 0
    c="$(apm_vercmp "$v" "$req")"
    case "$op" in
        ">=") [ "$c" -ge 0 ] ;;
        "<=") [ "$c" -le 0 ] ;;
        ">>") [ "$c" -gt 0 ] ;;
        "<<") [ "$c" -lt 0 ] ;;
        "=" | "==") [ "$c" -eq 0 ] ;;
        "!=") [ "$c" -ne 0 ] ;;
        *) return 0 ;;
    esac
}

# 解析一个关系项（可能带版本约束）：输出 name<TAB>op<TAB>req
_apm_rel_parse_item() { # item
    local item="$1" name op="" req="" c ver_re='\(([^)]*)\)'
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    [ -n "$item" ] || return 1
    name="${item%%(*}"
    name="${name%%:*}"
    name="${name#"${name%%[![:space:]]*}"}"
    name="${name%"${name##*[![:space:]]}"}"
    if [[ "$item" =~ $ver_re ]]; then
        c="${BASH_REMATCH[1]}"
        op="$(printf '%s' "$c" | awk '{print $1}')"
        req="$(printf '%s' "$c" | awk '{print $2}')"
    fi
    [ -n "$name" ] || return 1
    printf '%s\t%s\t%s\n' "$name" "$op" "$req"
}

# Provides 字段里是否有满足 target (op req) 的虚拟包声明
_apm_provides_satisfies() { # provides字段 target op req
    local field="$1" target="$2" op="$3" req="$4" item parsed name p_op p_req
    local IFS=','
    [ -n "$field" ] && [ -n "$target" ] || return 1
    for item in $field; do
        parsed="$(_apm_rel_parse_item "$item")" || continue
        IFS=$'\t' read -r name p_op p_req <<< "$parsed"
        [ "$name" = "$target" ] || continue
        if [ -z "$op" ] && [ -z "$req" ]; then
            return 0
        fi
        [ -n "$p_req" ] || continue
        _apm_ver_satisfies "$p_req" "$op" "$req" && return 0
    done
    return 1
}

# 已安装包中是否有 Provides 满足 target 的
_apm_db_provider_satisfies() { # target op req
    local d field
    for d in $(apm_db_list); do
        field="$(apm_db_provides "$d")"
        [ -n "$field" ] || continue
        _apm_provides_satisfies "$field" "$1" "$2" "$3" && return 0
    done
    return 1
}

# 仓库 Provides 反向索引：虚拟名 -> 提供它的包。大仓库里每个虚拟依赖都扫描
# 整个 Packages 会退化成 O(仓库包数 × 依赖数)，这里按进程懒加载一次。
declare -gA _APM_REPO_PROVIDES_INDEX=()
_APM_REPO_PROVIDES_INDEX_READY=0
_apm_repo_provides_index_build() {
    local name pkg
    _APM_REPO_PROVIDES_INDEX=()
    _APM_REPO_PROVIDES_INDEX_READY=1
    [ -s "$APM_PACKAGES_FILE" ] && [ -r "$APM_PACKAGES_FILE" ] || return 0
    while IFS=$'\t' read -r name pkg; do
        [ -n "$name" ] && [ -n "$pkg" ] || continue
        _APM_REPO_PROVIDES_INDEX[$name]+="${_APM_REPO_PROVIDES_INDEX[$name]:+$'\n'}$pkg"
    done < <(awk 'BEGIN { RS=""; FS="\n" } {
        pkg = ""; prov = ""; collecting = 0
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^Package: /) {
                pkg = substr($i, 10)
                collecting = 0
            } else if ($i ~ /^Provides: /) {
                prov = substr($i, 11)
                collecting = 1
            } else if (collecting && $i ~ /^[ \t]/) {
                prov = prov " " $i
            } else {
                collecting = 0
            }
        }
        if (pkg == "" || prov == "") next
        n = split(prov, items, ",")
        for (i = 1; i <= n; i++) {
            item = items[i]
            gsub(/^[ \t]+|[ \t]+$/, "", item)
            name = item
            sub(/\(.*/, "", name)
            sub(/:.*/, "", name)
            gsub(/^[ \t]+|[ \t]+$/, "", name)
            if (name != "") print name "\t" pkg
        }
    }' "$APM_PACKAGES_FILE" | sort -u)
}

# 仓库中提供 target 的所有包（按仓库顺序）
_apm_repo_provider_pkgs() { # target op req
    local p field owners
    [ "$_APM_REPO_PROVIDES_INDEX_READY" = "1" ] || _apm_repo_provides_index_build
    owners="${_APM_REPO_PROVIDES_INDEX[$1]:-}"
    [ -n "$owners" ] || return 0
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        [ "$p" = "$1" ] && continue
        field="$(apm_repo_provides "$p")"
        [ -n "$field" ] || continue
        if _apm_provides_satisfies "$field" "$1" "$2" "$3"; then
            printf '%s\n' "$p"
        fi
    done <<< "$owners"
}

# 仓库中提供 target 的第一个包
_apm_repo_provider_pkg() { # target op req
    _apm_repo_provider_pkgs "$1" "$2" "$3" | head -n 1
}

# 一个已安装包是否满足 name (op req)；支持 Provides
_apm_installed_pkg_satisfies() { # name op req
    local name="$1" op="$2" req="$3"
    [ "$name" = "apm" ] && return 0
    if apm_db_installed "$name" &&
       _apm_ver_satisfies "$(apm_db_version "$name")" "$op" "$req"; then
        return 0
    fi
    _apm_db_provider_satisfies "$name" "$op" "$req"
}

# 一个依赖项（可能带 | 替代）是否已满足（只看已安装包/已安装 Provides）
_apm_dep_item_satisfied() { # item
    local item="$1" alt parsed name op req
    local -a alts=()
    IFS='|' read -ra alts <<< "$item"
    for alt in "${alts[@]}"; do
        parsed="$(_apm_rel_parse_item "$alt")" || continue
        IFS=$'\t' read -r name op req <<< "$parsed"
        [ -n "$name" ] || continue
        _apm_installed_pkg_satisfies "$name" "$op" "$req" && return 0
    done
    return 1
}

# 一段 Depends/Pre-Depends 是否全部满足（只看已安装包/Provides）
_apm_deps_satisfied() { # deps
    local deps="$1" item
    local -a items=()
    [ -n "$deps" ] || return 0
    IFS=',' read -ra items <<< "$deps"
    for item in "${items[@]}"; do
        item="${item#"${item%%[![:space:]]*}"}"
        item="${item%"${item##*[![:space:]]}"}"
        [ -n "$item" ] || continue
        _apm_dep_item_satisfied "$item" || return 1
    done
    return 0
}

# 以“将要移除的包集合”为视角判断依赖是否还能被剩下的已安装包满足。
# _APM_REMOVAL_SET 由 apm_removal_closure 临时设置。
declare -gA _APM_REMOVAL_SET=()
_apm_db_provider_satisfies_remaining() { # target op req
    local d field
    for d in $(apm_db_list); do
        [ -n "${_APM_REMOVAL_SET[$d]:-}" ] && continue
        field="$(apm_db_provides "$d")"
        [ -n "$field" ] || continue
        _apm_provides_satisfies "$field" "$1" "$2" "$3" && return 0
    done
    return 1
}

_apm_installed_pkg_satisfies_remaining() { # name op req
    local name="$1" op="$2" req="$3"
    [ "$name" = "apm" ] && return 0
    if [ -z "${_APM_REMOVAL_SET[$name]:-}" ] && apm_db_installed "$name" &&
       _apm_ver_satisfies "$(apm_db_version "$name")" "$op" "$req"; then
        return 0
    fi
    _apm_db_provider_satisfies_remaining "$name" "$op" "$req"
}

_apm_dep_item_satisfied_remaining() { # item
    local item="$1" alt parsed name op req
    local -a alts=()
    IFS='|' read -ra alts <<< "$item"
    for alt in "${alts[@]}"; do
        parsed="$(_apm_rel_parse_item "$alt")" || continue
        IFS=$'\t' read -r name op req <<< "$parsed"
        [ -n "$name" ] || continue
        _apm_installed_pkg_satisfies_remaining "$name" "$op" "$req" && return 0
    done
    return 1
}

# 这个已安装包会不会因为当前移除集合而失去依赖？
_apm_pkg_needs_removal() { # 包名
    local d="$1" deps item
    local -a items=()
    for deps in "$(apm_db_pre_depends "$d")" "$(apm_db_depends "$d")"; do
        [ -n "$deps" ] || continue
        IFS=',' read -ra items <<< "$deps"
        for item in "${items[@]}"; do
            item="${item#"${item%%[![:space:]]*}"}"
            item="${item%"${item##*[![:space:]]}"}"
            [ -n "$item" ] || continue
            # 原来就不满足的依赖，不因为本次卸载而算新依赖
            _apm_dep_item_satisfied "$item" || continue
            if ! _apm_dep_item_satisfied_remaining "$item"; then
                return 0
            fi
        done
    done
    return 1
}

# 找安装包与某个 Conflicts/Breaks 字段冲突的已安装包；每行输出 "包名<TAB>冲突名"
_apm_conflicts_with_installed() { # 安装包 Conflicts/Breaks字段
    local pkg="$1" field="$2" item alt parsed name op req q field_provides
    local -a items=() alts=()
    [ -n "$field" ] || return 1
    IFS=',' read -ra items <<< "$field"
    for item in "${items[@]}"; do
        IFS='|' read -ra alts <<< "$item"
        for alt in "${alts[@]}"; do
            parsed="$(_apm_rel_parse_item "$alt")" || continue
            IFS=$'\t' read -r name op req <<< "$parsed"
            [ -n "$name" ] || continue
            for q in $(apm_db_list); do
                [ "$q" = "$pkg" ] && continue
                if [ "$q" = "$name" ] &&
                   _apm_ver_satisfies "$(apm_db_version "$q")" "$op" "$req"; then
                    printf '%s\t%s\n' "$q" "$name"
                    continue
                fi
                field_provides="$(apm_db_provides "$q")"
                [ -n "$field_provides" ] || continue
                if _apm_provides_satisfies "$field_provides" "$name" "$op" "$req"; then
                    printf '%s\t%s\n' "$q" "$name"
                fi
            done
        done
    done
}

# 已安装包声明的 Conflicts/Breaks 是否与候选包冲突（候选包可能通过 Provides 命中）
_apm_installed_conflicts_with_pkg() { # 候选包名 候选版本 Provides字段
    local pkg="$1" version="$2" provides="$3" q label field item alt parsed name op req
    local -a items=() alts=()
    for q in $(apm_db_list); do
        [ "$q" = "$pkg" ] && continue
        for label in Conflicts Breaks; do
            if [ "$label" = "Conflicts" ]; then
                field="$(apm_db_conflicts "$q")"
            else
                field="$(apm_db_breaks "$q")"
            fi
            [ -n "$field" ] || continue
            IFS=',' read -ra items <<< "$field"
            for item in "${items[@]}"; do
                IFS='|' read -ra alts <<< "$item"
                for alt in "${alts[@]}"; do
                    parsed="$(_apm_rel_parse_item "$alt")" || continue
                    IFS=$'\t' read -r name op req <<< "$parsed"
                    [ -n "$name" ] || continue
                    if [ "$name" = "$pkg" ] &&
                       _apm_ver_satisfies "$version" "$op" "$req"; then
                        printf '%s\t%s\n' "$q" "$name"
                    elif _apm_provides_satisfies "$provides" "$name" "$op" "$req"; then
                        printf '%s\t%s\n' "$q" "$name"
                    fi
                done
            done
        done
    done
}

# Replaces 字段是否声明替换 target（可带版本约束，按目标已安装版本判断）
_apm_replaces_matches() { # Replaces字段 目标包名
    local field="$1" target="$2" item alt parsed name op req ver
    local -a items=() alts=()
    [ -n "$field" ] && [ -n "$target" ] || return 1
    IFS=',' read -ra items <<< "$field"
    for item in "${items[@]}"; do
        IFS='|' read -ra alts <<< "$item"
        for alt in "${alts[@]}"; do
            parsed="$(_apm_rel_parse_item "$alt")" || continue
            IFS=$'\t' read -r name op req <<< "$parsed"
            [ "$name" = "$target" ] || continue
            if [ -z "$op" ] && [ -z "$req" ]; then
                return 0
            fi
            ver="$(apm_db_version "$target" 2>/dev/null || true)"
            [ -n "$ver" ] || continue
            _apm_ver_satisfies "$ver" "$op" "$req" && return 0
        done
    done
    return 1
}

# 在批量事务里移除一个已安装包。包目录、数据库、独有目录外文件和用户家目录
# 数据都整体挪进事务备份；成功随批量提交删除，失败随批量回滚恢复。
_apm_batch_remove_pkg_rollback() {
    local tdir="${_APM_TXN_DIR:-}"
    _APM_TXN_DIR=""
    _APM_TXN_ACTIVE=0
    [ -n "$tdir" ] && _apm_txn_rollback_dir "$tdir"
}

_apm_batch_remove_pkg() { # 包名 [历史动作，默认 remove]
    local pkg="$1" action="${2:-remove}" pkgdir dbdir filesfile oldver tdir
    local outside_list other_list f h legacy_link
    [ -n "${APM_BATCH_DIR:-}" ] || {
        log.error "$(apm_t "移除软件包需要批量事务" "Removing a package requires a batch transaction")"
        return 1
    }
    pkgdir="$(apm_pkg_root "$pkg")"
    dbdir="$APM_DB_DIR/$pkg"
    [ -d "$pkgdir" ] || {
        log.error "$(printf "$(apm_t "无法移除 %s：包目录不存在" "Cannot remove %s: package directory does not exist")" "$pkg")"
        return 1
    }
    oldver="$(apm_db_version "$pkg" 2>/dev/null || true)"
    filesfile="$dbdir/files.list"
    outside_list=""
    if [ -f "$filesfile" ]; then
        outside_list="$(awk -v root="$APM_ROOT" -v pkgdir="$pkgdir" '
            $0 == "" { next }
            {
                f = root $0
                if (f == pkgdir || index(f, pkgdir "/") == 1) next
                print $0
            }' "$filesfile")" || {
            log.error "$(printf "$(apm_t "无法读取 %s 的文件清单" "Unable to read file list for %s")" "$pkg")"
            return 1
        }
    fi
    other_list=""
    [ -n "$outside_list" ] && other_list="$(apm_db_other_files "$pkg")"

    _apm_txn_begin "$pkg" "" "" || return 1
    if ! _apm_txn_backup_path "$pkgdir"; then
        _apm_batch_remove_pkg_rollback
        return 1
    fi
    if [ -n "$outside_list" ]; then
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            # 共享文件归其它包所有，保留
            if [ -n "$other_list" ] &&
               printf '%s\n' "$other_list" | grep -Fxq -- "$f"; then
                continue
            fi
            if ! _apm_txn_backup_path "${APM_ROOT}${f}"; then
                _apm_batch_remove_pkg_rollback
                return 1
            fi
        done <<< "$outside_list"
    fi
    legacy_link="${APM_ROOT}/var/lib/apm/apm/files/ace-env/var/lib/apm/${pkg}"
    if [ -L "$legacy_link" ] && ! _apm_txn_backup_path "$legacy_link"; then
        _apm_batch_remove_pkg_rollback
        return 1
    fi
    while IFS= read -r h; do
        [ -n "$h" ] || continue
        if ! _apm_txn_backup_path "${h}/.apm/${pkg}"; then
            _apm_batch_remove_pkg_rollback
            return 1
        fi
    done < <(apm_home_dirs)
    if ! _apm_txn_backup_path "$dbdir"; then
        _apm_batch_remove_pkg_rollback
        return 1
    fi
    tdir="$_APM_TXN_DIR"
    if ! _apm_txn_move_to_batch "$tdir"; then
        _APM_TXN_DIR="$tdir"
        _APM_TXN_ACTIVE=1
        _apm_batch_remove_pkg_rollback
        return 1
    fi
    _APM_TXN_DIR=""
    _APM_TXN_ACTIVE=0
    _apm_history_record "$action" "$pkg" "$oldver" "-"
    return 0
}

# 自动替换：候选包 A 的 Conflicts/Breaks 命中已安装包 B 时，如果 A 的
# Replaces 声明了 B（或冲突里的虚拟名），就先把 B 放进批量备份并移除；
# B 还有反向依赖时，要求 A 的 Provides 能提供 B，否则拒绝。
# 只计算/校验替换目标，不修改系统；安装前展示计划和事务内执行共用。
_apm_replacements_for_candidate() { # 包名 Conflicts Breaks Replaces Provides
    local pkg="$1" conflicts="$2" breaks="$3" replaces="$4" provides="$5"
    local label field hits q name rdeps
    local -A seen=()
    for label in Conflicts Breaks; do
        if [ "$label" = "Conflicts" ]; then field="$conflicts"; else field="$breaks"; fi
        [ -n "$field" ] || continue
        hits="$(_apm_conflicts_with_installed "$pkg" "$field")"
        [ -n "$hits" ] || continue
        while IFS=$'\t' read -r q name; do
            [ -n "$q" ] || continue
            [ "${seen[$q]:-0}" = "1" ] && continue
            seen[$q]=1
            if [ "$(apm_db_held "$q" 2>/dev/null || echo 0)" = "1" ]; then
                log.error "$(printf "$(apm_t "无法自动替换被 hold 的包: %s" "Cannot automatically replace held package: %s")" "$q")"
                return 1
            fi
            if ! _apm_replaces_matches "$replaces" "$q" &&
               ! _apm_replaces_matches "$replaces" "$name"; then
                log.error "$(printf "$(apm_t "冲突包 %s 无法自动替换：%s 的 Replaces 未声明它" "Conflicting package %s cannot be automatically replaced: %s does not declare it in Replaces")" "$q" "$pkg")"
                return 1
            fi
            rdeps="$(apm_installed_rdepends "$q")"
            if [ -n "$rdeps" ]; then
                if ! _apm_provides_satisfies "$provides" "$q" "" "" &&
                   ! _apm_provides_satisfies "$provides" "$name" "" ""; then
                    log.error "$(printf "$(apm_t "冲突包 %s 仍被其它包依赖，且 %s 未 Provides 它，无法自动替换" "Conflicting package %s is still required by other packages, and %s does not Provide it; cannot replace automatically")" "$q" "$pkg")"
                    return 1
                fi
            fi
            printf '%s\n' "$q"
        done <<< "$hits"
    done
    return 0
}

_apm_auto_replace_conflicts() { # 包名 Conflicts Breaks Replaces Provides
    local pkg="$1" replacements q
    # 推荐包阶段绝不允许为了可选包自动移除已安装包
    [ "${APM_INSTALL_OPTIONAL:-0}" = "1" ] && return 0
    replacements="$(_apm_replacements_for_candidate "$@")" || return 1
    while IFS= read -r q; do
        [ -n "$q" ] || continue
        log.info "$(printf "$(apm_t "自动替换：%s 将替换已安装的 %s" "Automatic replacement: %s will replace installed %s")" "$pkg" "$q")"
        _apm_batch_remove_pkg "$q" "replace" || return 1
    done <<< "$replacements"
    return 0
}

# 安装前检查 Conflicts/Breaks 是否与已安装包冲突
_apm_install_check_conflicts() { # 包名 Conflicts Breaks 版本 Provides
    local pkg="$1" conflicts="$2" breaks="$3" version="$4" provides="$5" hits label field reverse
    for label in Conflicts Breaks; do
        if [ "$label" = "Conflicts" ]; then field="$conflicts"; else field="$breaks"; fi
        [ -n "$field" ] || continue
        hits="$(_apm_conflicts_with_installed "$pkg" "$field")"
        if [ -n "$hits" ]; then
            log.error "$(printf "$(apm_t "%s 与以下已安装包冲突（%s），已拒绝安装：" "%s conflicts with installed package(s) (%s); installation refused:")" "$pkg" "$label")"
            printf '%s\n' "$hits" | sed 's/^/    /' >&2
            log.error "$(apm_t "请先卸载冲突的包后重试" "Remove the conflicting package(s) first")"
            return 1
        fi
    done
    # 已安装/本批前序包可能在自己的 Conflicts/Breaks 里声明了本包
    reverse="$(_apm_installed_conflicts_with_pkg "$pkg" "$version" "$provides")"
    if [ -n "$reverse" ]; then
        log.error "$(printf "$(apm_t "%s 与以下已安装包声明的冲突，已拒绝安装：" "%s conflicts with installed package(s) declaring a conflict; installation refused:")" "$pkg")"
        printf '%s\n' "$reverse" | sed 's/^/    /' >&2
        log.error "$(apm_t "请先卸载冲突的包后重试" "Remove the conflicting package(s) first")"
        return 1
    fi
    return 0
}

# 解析一个依赖项（可能带 | 替代项），返回需要安装的包名；无法满足返回 1
_APM_RESOLVE_FAILED=0
_APM_RESOLVE_QUIET=0
_apm_resolve_dep_item() { # 依赖项
    local item="$1" alt name op req ver provider attempted_name=0
    local -a alts=()
    local IFS='|'
    # shellcheck disable=SC2206
    alts=($item)
    unset IFS
    for alt in "${alts[@]}"; do
        alt="${alt#"${alt%%[![:space:]]*}"}"
        alt="${alt%"${alt##*[![:space:]]}"}"
        [ -n "$alt" ] || continue
        attempted_name=0
        name="${alt%%(*}"
        name="${name%%:*}"
        name="${name%"${name##*[![:space:]]}"}"
        op=""
        req=""
        local ver_re='\(([^)]*)\)'
        if [[ "$alt" =~ $ver_re ]]; then
            local c="${BASH_REMATCH[1]}"
            op="$(printf '%s' "$c" | awk '{print $1}')"
            req="$(printf '%s' "$c" | awk '{print $2}')"
        fi
        [ -n "$name" ] || continue

        # 虚拟包：apm 由本工具自身提供
        if [ "$name" = "apm" ]; then
            return 0
        fi

        if apm_db_installed "$name"; then
            ver="$(apm_db_version "$name")"
            if _apm_ver_satisfies "$ver" "$op" "$req"; then
                return 0
            fi
            # 已安装但不满足约束：尝试用仓库里的新版本满足
            if apm_repo_has_pkg "$name"; then
                ver="$(_apm_target_version "$name")"
                if _apm_ver_satisfies "$ver" "$op" "$req"; then
                    attempted_name=1
                    _apm_resolve_pkg_try "$name" && return 0
                fi
            fi
        fi

        # 已安装包的 Provides 可以满足虚拟包
        if _apm_db_provider_satisfies "$name" "$op" "$req"; then
            return 0
        fi

        if [ "$attempted_name" = "0" ] && apm_repo_has_pkg "$name"; then
            ver="$(apm_repo_version "$name")"
            if _apm_ver_satisfies "$ver" "$op" "$req"; then
                _apm_resolve_pkg_try "$name" && return 0
            fi
        fi
        while IFS= read -r provider; do
            [ -n "$provider" ] || continue
            _apm_resolve_pkg_try "$provider" && return 0
        done < <(_apm_repo_provider_pkgs "$name" "$op" "$req")
    done
    if [ "${_APM_RESOLVE_QUIET:-0}" != "1" ]; then
        log.error "$(apm_t "无法满足依赖: $item" "Unable to satisfy dependency: $item")"
    fi
    _APM_RESOLVE_FAILED=1
    return 1
}

_apm_resolve_dep_list() { # 依赖字符串
    local deps="$1" item
    [ -n "$deps" ] || return 0
    local IFS=','
    # shellcheck disable=SC2206
    local -a items=($deps)
    unset IFS
    for item in "${items[@]}"; do
        item="${item#"${item%%[![:space:]]*}"}"
        [ -n "$item" ] || continue
        _apm_resolve_dep_item "$item" || return 1
    done
    return 0
}

# 依赖解析：结果为 _APM_RESOLVE_ORDER（依赖在前）
declare -A _APM_RESOLVE_SEEN=()
declare -A _APM_RESOLVE_EXPLICIT=()
declare -A _APM_RESOLVE_OPTIONAL=()
_APM_RESOLVE_ORDER=()
_APM_RECOMMEND_PENDING=()
_APM_RESOLVE_OPTIONAL_CONTEXT=0
apm_resolve_pkg() { # 包名
    local pkg="$1"
    local recs
    [ -n "$pkg" ] || return 0
    [ "${_APM_RESOLVE_SEEN[$pkg]:-0}" = "1" ] && return 0
    _APM_RESOLVE_SEEN[$pkg]=1
    local deps predeps want
    want="${_APM_PIN_VERSION[$pkg]:-}"
    deps="$(apm_repo_depends "$pkg" "$want")"
    predeps="$(apm_repo_field "$pkg" Pre-Depends "$want")"
    _apm_resolve_dep_list "$predeps" || return 1
    _apm_resolve_dep_list "$deps" || return 1
    _APM_RESOLVE_ORDER+=("$pkg")
    if [ "${APM_INSTALL_RECOMMENDS:-1}" = "1" ] &&
       [ "${_APM_RESOLVE_OPTIONAL_CONTEXT:-0}" != "1" ]; then
        recs="$(apm_repo_recommends "$pkg" "$want")"
        [ -n "$recs" ] && _APM_RECOMMEND_PENDING+=("$recs")
    fi
    return 0
}

_apm_optional_target_version() { # 包名
    local pkg="$1" ver
    ver="${_APM_PIN_VERSION[$pkg]:-}"
    if [ -z "$ver" ]; then
        ver="$(apm_repo_version "$pkg" 2>/dev/null || true)"
    fi
    printf '%s\n' "$ver"
}

_apm_planned_pkg_satisfies() { # name op req
    local name="$1" op="$2" req="$3" q field ver
    [ -n "$name" ] || return 1
    [ "$name" = "apm" ] && return 0
    if [ "${_APM_RESOLVE_SEEN[$name]:-0}" = "1" ]; then
        ver="$(_apm_optional_target_version "$name")"
        _apm_ver_satisfies "$ver" "$op" "$req" && return 0
    fi
    for q in "${!_APM_RESOLVE_SEEN[@]}"; do
        field="$(apm_repo_provides "$q" 2>/dev/null || true)"
        [ -n "$field" ] || continue
        _apm_provides_satisfies "$field" "$name" "$op" "$req" && return 0
    done
    return 1
}

_apm_planned_dep_item_satisfied() { # 依赖项
    local item="$1" alt parsed name op req
    local -a alts=()
    _apm_dep_item_satisfied "$item" && return 0
    IFS='|' read -ra alts <<< "$item"
    for alt in "${alts[@]}"; do
        parsed="$(_apm_rel_parse_item "$alt")" || continue
        IFS=$'\t' read -r name op req <<< "$parsed"
        [ -n "$name" ] || continue
        _apm_planned_pkg_satisfies "$name" "$op" "$req" && return 0
    done
    return 1
}

# 推荐包预检查：与已安装包（含双向 Conflicts/Breaks）冲突就不作为推荐安装
_apm_optional_candidate_conflicts() { # 包名 版本
    local pkg="$1" ver="$2" conflicts breaks provides hits
    conflicts="$(apm_repo_conflicts "$pkg" "$ver")"
    breaks="$(apm_repo_breaks "$pkg" "$ver")"
    provides="$(apm_repo_provides "$pkg" "$ver")"
    [ -n "$conflicts" ] || conflicts=""
    [ -n "$conflicts" ] &&
        hits="$(_apm_conflicts_with_installed "$pkg" "$conflicts")"
    [ -n "${hits:-}" ] && return 0
    [ -n "$breaks" ] &&
        hits="$(_apm_conflicts_with_installed "$pkg" "$breaks")"
    [ -n "${hits:-}" ] && return 0
    hits="$(_apm_installed_conflicts_with_pkg "$pkg" "$ver" "$provides")"
    [ -n "$hits" ] && return 0
    return 1
}

# 尝试把一个包加入计划；失败时恢复解析器状态，调用方可改试另一个 provider。
_apm_resolve_pkg_try() { # 包名 [optional=0/1]
    local pkg="$1" optional="${2:-0}" old_len="${#_APM_RESOLVE_ORDER[@]}"
    local old_context="${_APM_RESOLVE_OPTIONAL_CONTEXT:-0}"
    local -a order_snapshot=("${_APM_RESOLVE_ORDER[@]}")
    local -a pending_snapshot=("${_APM_RECOMMEND_PENDING[@]}")
    local -A seen_snapshot=()
    local k i failed_snapshot="${_APM_RESOLVE_FAILED:-0}"
    local quiet_snapshot="${_APM_RESOLVE_QUIET:-0}"
    for k in "${!_APM_RESOLVE_SEEN[@]}"; do
        seen_snapshot[$k]=1
    done
    _APM_RESOLVE_QUIET=1
    [ "$optional" = "1" ] && _APM_RESOLVE_OPTIONAL_CONTEXT=1
    if apm_resolve_pkg "$pkg"; then
        _APM_RESOLVE_OPTIONAL_CONTEXT="$old_context"
        _APM_RESOLVE_QUIET="$quiet_snapshot"
        if [ "$optional" = "1" ]; then
            for ((i = old_len; i < ${#_APM_RESOLVE_ORDER[@]}; i++)); do
                _APM_RESOLVE_OPTIONAL["${_APM_RESOLVE_ORDER[$i]}"]=1
            done
        fi
        return 0
    fi
    _APM_RESOLVE_OPTIONAL_CONTEXT="$old_context"
    _APM_RESOLVE_QUIET="$quiet_snapshot"
    _APM_RESOLVE_ORDER=("${order_snapshot[@]}")
    _APM_RESOLVE_SEEN=()
    for k in "${!seen_snapshot[@]}"; do
        _APM_RESOLVE_SEEN[$k]=1
    done
    _APM_RECOMMEND_PENDING=("${pending_snapshot[@]}")
    _APM_RESOLVE_FAILED="$failed_snapshot"
    return 1
}

_apm_optional_resolve_pkg() { # 包名
    _apm_resolve_pkg_try "$1" 1
}

# 处理延迟到硬依赖全部解析完成后的 Recommends：只加入可满足且预检查无冲突的包。
_apm_resolve_pending_recommends() {
    local deps item alt parsed name op req ver provider resolved
    local -a items=() alts=() pending=("${_APM_RECOMMEND_PENDING[@]}")
    _APM_RECOMMEND_PENDING=()
    for deps in "${pending[@]}"; do
        IFS=',' read -ra items <<< "$deps"
        for item in "${items[@]}"; do
            item="${item#"${item%%[![:space:]]*}"}"
            item="${item%"${item##*[![:space:]]}"}"
            [ -n "$item" ] || continue
            _apm_planned_dep_item_satisfied "$item" && continue
            resolved=0
            IFS='|' read -ra alts <<< "$item"
            for alt in "${alts[@]}"; do
                parsed="$(_apm_rel_parse_item "$alt")" || continue
                IFS=$'\t' read -r name op req <<< "$parsed"
                [ -n "$name" ] || continue
                if [ "$name" = "apm" ]; then
                    resolved=1
                    break
                fi
                if _apm_installed_pkg_satisfies "$name" "$op" "$req"; then
                    resolved=1
                    break
                fi
                if [ "${_APM_RESOLVE_SEEN[$name]:-0}" = "1" ]; then
                    continue
                fi
                if apm_repo_has_pkg "$name"; then
                    ver="$(_apm_optional_target_version "$name")"
                    if [ -n "$ver" ] && _apm_ver_satisfies "$ver" "$op" "$req" &&
                       ! _apm_optional_candidate_conflicts "$name" "$ver"; then
                        if _apm_optional_resolve_pkg "$name"; then
                            resolved=1
                            break
                        fi
                    fi
                fi
                while IFS= read -r provider; do
                    [ -n "$provider" ] || continue
                    [ "${_APM_RESOLVE_SEEN[$provider]:-0}" = "1" ] && continue
                    ver="$(_apm_optional_target_version "$provider")"
                    [ -n "$ver" ] || continue
                    if _apm_optional_candidate_conflicts "$provider" "$ver"; then
                        continue
                    fi
                    if _apm_optional_resolve_pkg "$provider"; then
                        resolved=1
                        break
                    fi
                done < <(_apm_repo_provider_pkgs "$name" "$op" "$req")
                [ "$resolved" = "1" ] && break
            done
        done
    done
    return 0
}

apm_resolve_targets() { # 包名列表
    _APM_RESOLVE_SEEN=()
    _APM_RESOLVE_EXPLICIT=()
    _APM_RESOLVE_OPTIONAL=()
    _APM_RESOLVE_ORDER=()
    _APM_RECOMMEND_PENDING=()
    _APM_RESOLVE_OPTIONAL_CONTEXT=0
    _APM_RESOLVE_FAILED=0
    _APM_RESOLVE_QUIET=0
    local p
    for p in "$@"; do
        _APM_RESOLVE_EXPLICIT[$p]=1
    done
    for p in "$@"; do
        apm_resolve_pkg "$p" || true
    done
    [ "$_APM_RESOLVE_FAILED" = "1" ] && return 1
    if [ "${APM_INSTALL_RECOMMENDS:-1}" = "1" ]; then
        _apm_resolve_pending_recommends
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 下载
# ---------------------------------------------------------------------------
apm_fetch_deb() { # 包名 [版本] -> 本地 deb 路径
    local pkg="$1" want="${2:-}"
    local fn sha dest
    fn="$(apm_repo_filename "$pkg" "$want")"
    [ -n "$fn" ] || {
        log.error "$(apm_t "仓库里没有 $pkg" "Package not found in repository: $pkg")"
        return 1
    }
    sha="$(apm_repo_sha256 "$pkg" "$want")"
    mkdir -p "$APM_CACHE_DIR"
    dest="$APM_CACHE_DIR/$(basename "$fn")"

    if [ -s "$dest" ]; then
        if [ -z "$sha" ] || [ "$(sha256sum "$dest" | cut -d' ' -f1)" = "$sha" ]; then
            printf '%s\n' "$dest"
            return 0
        fi
        if apm_offline; then
            log.error "$(printf "$(apm_t "离线模式（APM_NO_AUTO_UPDATE=1）：缓存文件校验失败且无法重新下载: %s" "Offline mode (APM_NO_AUTO_UPDATE=1): cached file failed verification and cannot be re-downloaded: %s")" "$(basename "$dest")")"
            return 1
        fi
        log.warn "缓存文件校验失败，重新下载: $(basename "$dest")"
        rm -f -- "$dest"
    fi

    if apm_offline; then
        log.error "$(printf "$(apm_t "离线模式（APM_NO_AUTO_UPDATE=1）：本地缓存里没有 %s（%s），无法下载" "Offline mode (APM_NO_AUTO_UPDATE=1): %s (%s) is not in the local cache and cannot be downloaded")" \
            "$pkg" "$(basename "$fn")")"
        return 1
    fi

    if ! _apm_dl_progress_enabled; then
        log.info "下载 $pkg ($(apm_repo_size_human "$pkg" "$want"))"
    fi
    local url dl_rc
    url="$(apm_repo_pkg_url "$pkg" "$want")"
    apm_download_one "$url" "$dest" "$pkg" "$(apm_repo_size "$pkg" "$want")"
    dl_rc=$?
    if [ "$dl_rc" -ne 0 ]; then
        if [ "$dl_rc" -eq 130 ]; then
            log.warn "$(apm_t "下载已被中断: $pkg" "Download interrupted: $pkg")"
            return 130
        fi
        log.error "$(apm_t "下载失败: $url（源: ${APM_DL_SOURCES:-未知}）" "Download failed: $url (sources: ${APM_DL_SOURCES:-unknown})")"
        return 1
    fi
    if [ -n "$sha" ]; then
        local actual
        actual="$(sha256sum "$dest" | cut -d' ' -f1)"
        if [ "$actual" != "$sha" ]; then
            rm -f -- "$dest"
            log.error "$(apm_t "$pkg 的 SHA256 校验失败" "SHA256 verification failed for $pkg")"
            return 1
        fi
    fi
    printf '%s\n' "$dest"
}

# ---------------------------------------------------------------------------
# 整批下载的整体进度（让进度条反映全部软件包，而不是只看当前文件）
# ---------------------------------------------------------------------------
apm_dl_plan_init() { # 包名...
    local p fn dest size total=0
    for p in "$@"; do
        # 已是最新版本且有缓存的不算进下载总量
        if apm_db_installed "$p" && [ "${APM_REINSTALL:-0}" != "1" ]; then
            local cur nxt
            cur="$(apm_db_version "$p")"
            nxt="$(_apm_target_version "$p")"
            [ -n "$nxt" ] && [ "$(apm_vercmp "$cur" "$nxt")" = "0" ] && continue
        fi
        fn="$(apm_repo_filename "$p" "${_APM_PIN_VERSION[$p]:-}")"
        [ -n "$fn" ] || continue
        dest="$APM_CACHE_DIR/$(basename "$fn")"
        [ -s "$dest" ] && continue
        size="$(apm_repo_size "$p" "${_APM_PIN_VERSION[$p]:-}")"
        case "$size" in '' | *[!0-9]*) size=0 ;; esac
        total=$((total + size))
    done
    APM_DL_PLAN_TOTAL="$total"
    APM_DL_PLAN_DONE=0
    APM_DL_LAST_PCT=0
}

# 记一次下载完成的字节数。apm_fetch_deb 跑在子 shell 里，必须由调用方累加。
apm_dl_plan_account() { # deb 路径
    [ "${APM_DL_PLAN_TOTAL:-0}" -gt 0 ] || return 0
    local size
    size="$(_apm_dl_file_size "$1")"
    case "$size" in '' | *[!0-9]*) size=0 ;; esac
    APM_DL_PLAN_DONE=$((APM_DL_PLAN_DONE + size))
}

# 下载一个包并记入整体进度，路径放在 _APM_DEB_PATH（中断时返回 130）
_apm_fetch_deb_tracked() { # 包名 [版本]
    local out rc
    out="$(apm_fetch_deb "$1" "${2:-}")"
    rc=$?
    _APM_DEB_PATH=""
    if [ "$rc" -eq 0 ] && [ -n "$out" ]; then
        _APM_DEB_PATH="$out"
        apm_dl_plan_account "$out"
    fi
    return "$rc"
}

# ---------------------------------------------------------------------------
# base 包初始化
# ---------------------------------------------------------------------------
# base 环境运行时需要的空目录：ace-run 会把主机目录绑定到这些位置，bwrap 的
# --dev-bind-try 只容忍“源”缺失，目标不存在又无法创建时会让整个启动失败。
# 旧版本升级时曾把这些空目录当垃圾清掉，这里保证它们存在（不存在才创建）。
apm_base_ensure_dirs() { # 包名
    local env dir
    env="$(apm_pkg_root "$1")/files/ace-env"
    [ -d "$env" ] || return 0
    for dir in media mnt data home host dev proc sys run tmp \
               usr/local/share usr/local/share/icons \
               usr/local/share/fonts usr/local/share/themes; do
        [ -d "$env/$dir" ] && continue
        mkdir -p -- "$env/$dir" 2>/dev/null || true
    done
    [ -d "$env/tmp" ] && chmod 1777 "$env/tmp" 2>/dev/null
    return 0
}

apm_base_init() { # 包名
    local pkg="$1"
    local init tarxz
    init="$(apm_pkg_root "$pkg")/files/bin/ace-init"
    tarxz="$(apm_pkg_root "$pkg")/files/ace-env.tar.xz"

    if [ ! -x "$init" ]; then
        if [ -f "$tarxz" ]; then
            log.error "$(apm_t "$pkg 是 base 包但缺少 files/bin/ace-init，无法初始化环境" "$pkg is a base package but is missing files/bin/ace-init; cannot initialize environment")"
            return 1
        fi
        return 0
    fi

    if [ "$(id -u)" != "0" ] ||
       { [ -n "$APM_ROOT" ] && [ "${APM_BASE_INIT_FORCE:-0}" != "1" ]; }; then
        log.warn "$(apm_t "非 root/测试模式：跳过 base 环境初始化（$pkg）" "Non-root/test mode: skipping base environment initialization ($pkg)")"
        return 0
    fi

    log.info "$(apm_t "正在初始化 base 环境 $pkg（解压 rootfs 可能需要几分钟）..." "Initializing base environment $pkg (extracting rootfs may take a few minutes)...")"
    if PACKAGE_NAME="$pkg" "$init"; then
        rm -f -- "$tarxz"
        log.info "$(apm_t "base 环境 $pkg 初始化完成" "Base environment $pkg initialized")"
        return 0
    fi
    log.error "$(apm_t "base 环境 $pkg 初始化失败（可重试: apm install --reinstall $pkg）" "Failed to initialize base environment $pkg (retry: apm install --reinstall $pkg)")"
    return 1
}

# ---------------------------------------------------------------------------
# base/addon 版本保留 / 引用判断
#
# base rootfs / addon core 的当前版本仍在原来的 files/ace-env 或 files/core，
# 老版本放进 files/ace-env-versions/<generation>/ 或 files/core-versions/<generation>/。
# 正在运行的 fuse-overlayfs 在挂载时会打开 lowerdir 目录的 fd；把旧树改名后，
# 它仍通过这个 fd 读取旧树。
# 只要旧树不删除，运行中的应用就不受影响。删除时机由两部分判断：
#   1. 运行时把当前 generation 的锁文件以共享 flock 继承给 fuse-overlayfs；
#   2. 兼容旧 APM 启动的 daemon：检查它的 fd 是否还指向旧 rootfs。
# 旧 generation 只有在所有权都没有时才允许回收。
# ---------------------------------------------------------------------------
apm_base_current_gen() { # 包名
    local file gen=""
    file="$APM_STATE_DIR/$1/files/ace-env-gen"
    [ -f "$file" ] || return 0
    IFS= read -r gen < "$file" || [ -n "$gen" ] || return 0
    case "$gen" in
        '' | *[!A-Za-z0-9._-]*) return 0 ;;
    esac
    printf '%s\n' "$gen"
}

apm_addon_current_gen() { # 包名
    local file gen=""
    file="$APM_STATE_DIR/$1/files/core-gen"
    [ -f "$file" ] || return 0
    IFS= read -r gen < "$file" || [ -n "$gen" ] || return 0
    case "$gen" in
        '' | *[!A-Za-z0-9._-]*) return 0 ;;
    esac
    printf '%s\n' "$gen"
}

_apm_pkg_is_addon() { # 包名 [staging目录]
    local pkg="$1" stage="${2:-}" pkgdir d f name
    local -a dirs files
    pkgdir="$(apm_pkg_root "$pkg")"
    [ -f "$pkgdir/info_addon_base" ] && return 0
    [ -f "$pkgdir/files/core-gen" ] && return 0
    [ -n "$stage" ] && [ -f "$stage/var/lib/apm/$pkg/info_addon_base" ] && return 0
    dirs=("$APM_STATE_DIR"/*/info_layer_addons.d)
    files=("$APM_STATE_DIR"/*/info_layer_addons)
    if [ -n "$stage" ]; then
        dirs+=("$stage"/var/lib/apm/*/info_layer_addons.d)
        files+=("$stage"/var/lib/apm/*/info_layer_addons)
    fi
    for d in "${dirs[@]}"; do
        [ -d "$d" ] || continue
        for f in "$d"/*; do
            [ -e "$f" ] || continue
            name="${f##*/}"
            name="${name#*-}"
            [ "$name" = "$pkg" ] && return 0
        done
    done
    for f in "${files[@]}"; do
        [ -f "$f" ] || continue
        grep -Fxq -- "$pkg" "$f" 2>/dev/null && return 0
    done
    return 1
}

_apm_base_new_gen_id() { # 旧版本
    local version="${1:-unknown}" safe
    safe="$(printf '%s' "$version" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-48)"
    printf '%s-%s-%s-%s\n' "$safe" "$(date +%Y%m%d%H%M%S)" "$$" "$RANDOM"
}

apm_base_lease_root() {
    printf '%s/base-leases\n' "$APM_CONF_DIR"
}

apm_base_lease_file() { # 包名 generation
    printf '%s/%s/%s.lock\n' "$(apm_base_lease_root)" "$1" "$2"
}

apm_base_ensure_lease_file() { # 包名 generation
    local dir lock
    dir="$(apm_base_lease_root)/$1"
    mkdir -p -- "$dir" 2>/dev/null || return 1
    chmod 0755 -- "$(apm_base_lease_root)" "$dir" 2>/dev/null || true
    lock="$dir/$2.lock"
    if [ ! -e "$lock" ]; then
        ( umask 022; : > "$lock" ) 2>/dev/null || return 1
    fi
    chmod 0644 -- "$lock" 2>/dev/null || true
    return 0
}

apm_base_lease_busy() { # 包名 generation；0=有人持有共享锁
    local lock fd
    [ -n "${2:-}" ] || return 1
    command -v flock >/dev/null 2>&1 || return 1
    lock="$(apm_base_lease_file "$1" "$2")"
    [ -f "$lock" ] || return 1
    if ! { exec {fd}<"$lock"; } 2>/dev/null; then
        # 无法检查时保守处理，宁可暂时不回收。
        return 0
    fi
    if flock -n -x "$fd" 2>/dev/null; then
        flock -u "$fd" 2>/dev/null || true
        eval "exec $fd<&-"
        return 1
    fi
    eval "exec $fd<&-"
    return 0
}

_apm_base_fuse_pids() { # rootfs 路径 -> 仍打开其目录/文件的 fuse-overlayfs PID
    local root pid pid_path comm fd link
    root="$(realpath -m -- "$1" 2>/dev/null || printf '%s' "$1")"
    [ -n "$root" ] || return 0
    for pid_path in /proc/[0-9]*; do
        [ -d "$pid_path" ] || continue
        pid="${pid_path#/proc/}"
        { IFS= read -r comm < "$pid_path/comm"; } 2>/dev/null || continue
        case "$comm" in
            fuse-overlayfs*) ;;
            *) continue ;;
        esac
        for fd in "$pid_path"/fd/*; do
            [ -e "$fd" ] || continue
            link="$(readlink -- "$fd" 2>/dev/null)" || continue
            case "$link" in
                "$root" | "$root"/*)
                    printf '%s\n' "$pid"
                    break
                    ;;
            esac
        done
    done
}

_apm_base_active_use_count() { # 包名 rootfs [generation]
    local pkg="$1" root="$2" gen="${3:-}" count=0 pid
    while IFS= read -r pid; do
        [ -n "$pid" ] || continue
        count=$((count + 1))
    done < <(_apm_base_fuse_pids "$root")
    if [ "$count" = "0" ] && [ -n "$gen" ] && apm_base_lease_busy "$pkg" "$gen"; then
        count=1
    fi
    printf '%s\n' "$count"
}

apm_base_versions_gc() {
    local versions_root versions_suffix version_dir pkg pkgdir gen
    local lease_root lease_pkg_dir cur_base cur_addon lock_file file_gen
    # base 的旧 rootfs 和 addon 的旧 core 都放在各自包的 files/*-versions/ 下。
    for versions_suffix in ace-env-versions core-versions; do
        for versions_root in "$APM_STATE_DIR"/*/files/$versions_suffix; do
            [ -d "$versions_root" ] || continue
            pkgdir="${versions_root%/files/$versions_suffix}"
            pkg="${pkgdir##*/}"
            for version_dir in "$versions_root"/*; do
                [ -d "$version_dir" ] || continue
                gen="${version_dir##*/}"
                if apm_base_lease_busy "$pkg" "$gen"; then
                    log.debug "旧层仍被引用，保留: $pkg ($gen)"
                    continue
                fi
                if [ -n "$(_apm_base_fuse_pids "$version_dir" 2>/dev/null | head -n 1)" ]; then
                    log.debug "旧层仍被旧版 fuse-overlayfs 打开，保留: $pkg ($gen)"
                    continue
                fi
                if ! rm -rf -- "$version_dir"; then
                    log.warn "$(printf "$(apm_t "无法清理旧层版本: %s" "Cannot remove old layer version: %s")" "$version_dir")"
                    continue
                fi
                rm -f -- "$(apm_base_lease_file "$pkg" "$gen")" 2>/dev/null || true
                log.debug "已清理旧层版本: $pkg ($gen)"
            done
            rmdir -- "$versions_root" 2>/dev/null || true
            rmdir -- "$(apm_base_lease_root)/$pkg" 2>/dev/null || true
        done
    done
    # 清掉没有对应版本目录、也不是当前 generation 的残留租约文件（例如包早先
    # 被卸载或旧版本在升级前已经清理）。当前版本的租约保留，运行时还要用。
    lease_root="$(apm_base_lease_root)"
    for lease_pkg_dir in "$lease_root"/*; do
        [ -d "$lease_pkg_dir" ] || continue
        pkg="${lease_pkg_dir##*/}"
        cur_base="$(apm_base_current_gen "$pkg")"
        cur_addon="$(apm_addon_current_gen "$pkg")"
        for lock_file in "$lease_pkg_dir"/*.lock; do
            [ -f "$lock_file" ] || continue
            file_gen="${lock_file##*/}"
            file_gen="${file_gen%.lock}"
            [ "$file_gen" = "$cur_base" ] && continue
            [ "$file_gen" = "$cur_addon" ] && continue
            if [ -d "$APM_STATE_DIR/$pkg/files/ace-env-versions/$file_gen" ] ||
               [ -d "$APM_STATE_DIR/$pkg/files/core-versions/$file_gen" ]; then
                continue
            fi
            rm -f -- "$lock_file" 2>/dev/null || true
        done
        rmdir -- "$lease_pkg_dir" 2>/dev/null || true
    done
    return 0
}

_apm_layer_version_finalize() { # 包名 旧 generation 环境目录名 gen文件名 versions目录名 元数据前缀
    local pkg="$1" old_gen="${2:-}" env_name="$3" gen_name="$4"
    local versions_name="$5" meta_prefix="$6" tdir="${_APM_TXN_DIR:-}"
    local pkgdir rootfs versions backup target
    local old_gen_file new_gen tmp lock_file version env_meta old_meta
    [ -n "$tdir" ] && [ -d "$tdir" ] || return 0
    pkgdir="$(apm_pkg_root "$pkg")"
    rootfs="$pkgdir/files/$env_name"
    [ -d "$rootfs" ] || return 0
    env_meta="$tdir/$meta_prefix-env-path"
    old_meta="$tdir/$meta_prefix-old-version-path"

    # 1. 旧 rootfs 从事务备份移进版本目录。此时新 rootfs 已生成，旧树不再
    #    是当前版本；事务失败时由 _apm_txn_rollback_dir 把它挪回来。
    if [ -n "$old_gen" ]; then
        backup="$tdir/backup/${rootfs#/}"
        if [ -e "$backup" ] || [ -L "$backup" ]; then
            versions="$pkgdir/files/$versions_name"
            if [ ! -d "$versions" ]; then
                mkdir -p -- "$versions" || return 1
                _apm_txn_note_created "$tdir/created-dirs" "$versions" || true
            fi
            target="$versions/$old_gen"
            if [ -e "$target" ] || [ -L "$target" ]; then
                log.error "$(printf "$(apm_t "%s: 旧层版本目录已存在: %s" "%s: old layer version directory already exists: %s")" "$pkg" "$target")"
                return 1
            fi
            printf '%s\n' "$rootfs" > "$env_meta" || return 1
            printf '%s\n' "$target" > "$old_meta" || return 1
            if ! mv -f -- "$backup" "$target"; then
                log.error "$(printf "$(apm_t "%s: 无法保留旧层版本 %s" "%s: cannot retain old layer version %s")" "$pkg" "$target")"
                return 1
            fi
        else
            log.debug "$pkg: old $env_name backup not found: $backup"
        fi
    fi

    # 2. 当前 generation 的 ID 和租约文件。运行时用这个 ID 打开共享锁，
    #    旧 generation 的锁文件保留到版本目录被回收。
    old_gen_file="$pkgdir/files/$gen_name"
    if [ -e "$old_gen_file" ]; then
        _apm_txn_backup_path "$old_gen_file" || return 1
    else
        _apm_txn_note_created "$tdir/created" "$old_gen_file" || true
    fi
    version="$(apm_db_version "$pkg" 2>/dev/null || true)"
    new_gen="$(_apm_base_new_gen_id "${version:-unknown}")"
    tmp="$old_gen_file.tmp.$$"
    _apm_txn_note_created "$tdir/created" "$tmp" || true
    printf '%s\n' "$new_gen" > "$tmp" || {
        rm -f -- "$tmp" 2>/dev/null || true
        return 1
    }
    if ! mv -f -- "$tmp" "$old_gen_file"; then
        rm -f -- "$tmp" 2>/dev/null || true
        return 1
    fi
    lock_file="$(apm_base_lease_file "$pkg" "$new_gen")"
    if [ ! -e "$lock_file" ]; then
        _apm_txn_note_created "$tdir/created" "$lock_file" || true
    fi
    if ! apm_base_ensure_lease_file "$pkg" "$new_gen"; then
        log.error "$(printf "$(apm_t "%s: 无法创建引用租约 %s" "%s: cannot create reference lease %s")" "$pkg" "$lock_file")"
        return 1
    fi
    return 0
}

_apm_base_version_finalize() { # 包名 旧 generation
    _apm_layer_version_finalize "$1" "${2:-}" ace-env ace-env-gen ace-env-versions base
}

_apm_addon_version_finalize() { # 包名 旧 generation
    _apm_layer_version_finalize "$1" "${2:-}" core core-gen core-versions addon
}

# ---------------------------------------------------------------------------
# 安装事务（失败/中断回滚）
#
# 安装会先把 deb 解到 staging，再合并进系统，然后跑 base 初始化、写数据库。
# 如果后面任何一步失败（或用户 Ctrl+C、进程被杀），只删 staging 是不够的：
# 系统里已经写了一半文件，而数据库里还没有这个包，`apm remove` 会说“未安装”，
# 这些文件就成了删不掉的垃圾。
#
# 所以真正写系统的部分包在事务里，事务目录在 $APM_STATE_DIR/.txn.XXXXXX：
#   created       本次新建的路径（回滚时删除）
#   created-dirs  本次新建的目录（回滚时自底向上 rmdir，不碰宿主原有目录）
#   backed        被覆盖/被清理的旧路径（安装前先挪进 backup/，回滚时挪回）
#   backup/       旧路径的备份（同一文件系统内只是改名，不复制内容）
#   meta          包名、包目录/数据库原先是否存在、staging 位置
#   committed     成功标记；有这个文件说明安装已完成，残留目录直接删除即可
#
# 成功（commit）时连同备份一起删掉事务目录；失败（rollback）时按清单把系统
# 恢复到安装前。被 kill -9 / 断电打断留下的 .txn.* 会在下次
# install / upgrade / remove 时自动回滚。
# ---------------------------------------------------------------------------
_APM_TXN_DIR=""
_APM_TXN_ACTIVE=0

_apm_txn_meta() { # 事务目录 键
    awk -v k="$2" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' \
        "$1/meta" 2>/dev/null
}

# 逆序输出清单：回滚时先删子项、再删父目录
_apm_txn_rev() { # 清单文件
    if command -v tac >/dev/null 2>&1; then
        tac -- "$1" 2>/dev/null
    else
        awk '{ a[NR] = $0 } END { for (i = NR; i >= 1; i--) print a[i] }' "$1" 2>/dev/null
    fi
}

_apm_txn_begin() { # 包名 staging 文件清单
    local pkg="$1" staging="$2" listfile="$3"
    local tdir pkg_existed=0 db_existed=0
    tdir="$(mktemp -d "$APM_STATE_DIR/.txn.XXXXXX" 2>/dev/null)" || {
        log.error "$(apm_t "无法创建安装事务目录" "Unable to create the install transaction directory")"
        return 1
    }
    if ! mkdir -p -- "$tdir/backup" 2>/dev/null ||
       ! : > "$tdir/created" || ! : > "$tdir/created-dirs" || ! : > "$tdir/backed"; then
        rm -rf -- "$tdir"
        log.error "$(apm_t "无法初始化安装事务目录" "Unable to initialize the install transaction directory")"
        return 1
    fi
    if [ -e "$(apm_pkg_root "$pkg")" ]; then pkg_existed=1; fi
    if apm_db_installed "$pkg"; then db_existed=1; fi
    if ! {
        printf 'pkg=%s\n' "$pkg"
        printf 'pkg_existed=%s\n' "$pkg_existed"
        printf 'db_existed=%s\n' "$db_existed"
        printf 'staging=%s\n' "$staging"
        printf 'listfile=%s\n' "$listfile"
    } > "$tdir/meta" 2>/dev/null; then
        rm -rf -- "$tdir"
        log.error "$(apm_t "无法写入安装事务信息" "Unable to write the install transaction metadata")"
        return 1
    fi
    _APM_TXN_DIR="$tdir"
    _APM_TXN_ACTIVE=1
    return 0
}

# 把即将被覆盖/删除的旧路径挪进事务备份（回滚时挪回）
#
# 断电安全：记账（backed）和挪文件必须安排成“任何时刻断电都能恢复”：
#   * 同一文件系统：rename 是原子的，先记账再 rename。断电时要么文件还在原处
#     （回滚跳过不存在的备份），要么备份已经完整（回滚挪回），不会出现
#     “已经挪走但没记账”导致旧文件被当成垃圾删掉的窗口。
#   * 跨文件系统：mv 是复制+删除，可能留下半个备份。先完整复制成 .partial，
#     改名为正式备份、记账，最后才删原文件；任何一步断电都还能保住原文件。
_apm_txn_backup_path() { # 实际路径
    local src="$1" rel dst tmp src_dev backup_dev
    [ -n "${_APM_TXN_DIR:-}" ] && [ -d "$_APM_TXN_DIR" ] || return 0
    [ -e "$src" ] || [ -L "$src" ] || return 0
    rel="${src#/}"
    dst="$_APM_TXN_DIR/backup/$rel"
    mkdir -p -- "$(dirname -- "$dst")" 2>/dev/null || return 1

    src_dev="$(stat -c %d -- "$src" 2>/dev/null)"
    backup_dev="$(stat -c %d -- "$_APM_TXN_DIR/backup" 2>/dev/null)"
    if [ -n "$src_dev" ] && [ "$src_dev" = "$backup_dev" ]; then
        printf '%s\n' "$src" >> "$_APM_TXN_DIR/backed" 2>/dev/null || return 1
        mv -f -- "$src" "$dst" 2>/dev/null || return 1
        return 0
    fi

    tmp="${dst}.partial"
    cp -a -- "$src" "$tmp" 2>/dev/null || {
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    }
    if ! mv -f -- "$tmp" "$dst" 2>/dev/null; then
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    printf '%s\n' "$src" >> "$_APM_TXN_DIR/backed" 2>/dev/null || return 1
    rm -rf -- "$src" 2>/dev/null || true
    return 0
}

_apm_txn_note_created() { # 清单文件 实际路径
    printf '%s\n' "$2" >> "$1" 2>/dev/null
}

# 按事务目录里的清单回滚（live 事务和中断后恢复共用）
_apm_txn_rollback_dir() { # 事务目录
    local tdir="$1"
    [ -d "$tdir" ] || return 0
    local pkg pkg_existed db_existed staged listfile p dbdir
    local layer_prefix layer_env_path layer_old_version_path
    pkg="$(_apm_txn_meta "$tdir" pkg)"
    pkg_existed="$(_apm_txn_meta "$tdir" pkg_existed)"
    db_existed="$(_apm_txn_meta "$tdir" db_existed)"
    staged="$(_apm_txn_meta "$tdir" staging)"
    listfile="$(_apm_txn_meta "$tdir" listfile)"

    # 1. 删除本次新建的文件/软链接/设备节点等（目录留给下一步 rmdir）
    if [ -s "$tdir/created" ]; then
        _apm_txn_rev "$tdir/created" | while IFS= read -r p; do
            [ -n "$p" ] || continue
            rm -rf -- "$p" 2>/dev/null || true
        done
    fi

    # 2. 删除本次新建的空目录（非空说明里面有不是本次安装创建的内容，保留）
    if [ -s "$tdir/created-dirs" ]; then
        _apm_txn_rev "$tdir/created-dirs" | while IFS= read -r p; do
            [ -n "$p" ] || continue
            rmdir -- "$p" 2>/dev/null || true
        done
    fi

    # 3. 数据库：新装时整个删掉（status 是“安装完成”的标记，没写成功就不算安装）；
    #    升级时旧记录已经进了备份，本次新写的文件在 created 清单里，回滚时先删
    #    再恢复旧记录，这里只清掉可能残留的临时文件。
    if [ -n "$pkg" ]; then
        dbdir="$APM_DB_DIR/$pkg"
        if [ "$db_existed" = "1" ]; then
            rm -f -- "$dbdir/.status.tmp" "$dbdir/.files.list.tmp" 2>/dev/null || true
        else
            rm -rf -- "$dbdir" 2>/dev/null || true
        fi
    fi

    # 4. 把安装前挪走的旧文件挪回来（同一文件系统内是改名，不复制内容）
    local restore_failed="$tdir/restore-failed"
    : > "$restore_failed" 2>/dev/null || restore_failed=""
    if [ -s "$tdir/backed" ]; then
        _apm_txn_rev "$tdir/backed" | while IFS= read -r p; do
            [ -n "$p" ] || continue
            local src="$tdir/backup$p" dst="$p"
            [ -e "$src" ] || [ -L "$src" ] || continue
            rm -rf -- "$dst" 2>/dev/null || true
            mkdir -p -- "$(dirname -- "$dst")" 2>/dev/null || true
            if ! mv -f -- "$src" "$dst" 2>/dev/null; then
                if [ -n "$restore_failed" ]; then
                    printf '%s\n' "$p" >> "$restore_failed" 2>/dev/null || true
                fi
            fi
        done
    fi

    # 4.1 固定版本层：升级成功到一半时旧 rootfs 已从备份目录移进
    #     files/*-versions/。这里把它挪回原来的当前路径，并删除本次新生成
    #     的 rootfs；否则旧 base/addon 会丢。
    for layer_prefix in base addon; do
        layer_env_path=""
        layer_old_version_path=""
        if [ -f "$tdir/$layer_prefix-env-path" ]; then
            IFS= read -r layer_env_path < "$tdir/$layer_prefix-env-path" || true
        fi
        if [ -f "$tdir/$layer_prefix-old-version-path" ]; then
            IFS= read -r layer_old_version_path < "$tdir/$layer_prefix-old-version-path" || true
        fi
        [ -n "$layer_env_path" ] && [ -n "$layer_old_version_path" ] || continue
        { [ -e "$layer_old_version_path" ] || [ -L "$layer_old_version_path" ]; } || continue
        rm -rf -- "$layer_env_path" 2>/dev/null || true
        mkdir -p -- "$(dirname -- "$layer_env_path")" 2>/dev/null || true
        if ! mv -f -- "$layer_old_version_path" "$layer_env_path" 2>/dev/null; then
            if [ -n "$restore_failed" ]; then
                printf '%s\n' "$layer_env_path" >> "$restore_failed" 2>/dev/null || true
            fi
        else
            rmdir -- "$(dirname -- "$layer_old_version_path")" 2>/dev/null || true
        fi
    done

    # 5. 新装时包目录整个删除：base 包初始化会往里解压 rootfs，这些文件不在
    #    created 清单里，只靠清单删不干净。
    if [ -n "$pkg" ] && [ "$pkg_existed" = "0" ]; then
        rm -rf -- "$(apm_pkg_root "$pkg")" 2>/dev/null || true
    fi

    # 6. staging、清单和事务目录收尾
    if [ -n "$staged" ]; then rm -rf -- "$staged" "$staged.list" 2>/dev/null || true; fi
    if [ -n "$listfile" ]; then rm -f -- "$listfile" 2>/dev/null || true; fi
    if [ -n "$restore_failed" ] && [ -s "$restore_failed" ]; then
        log.error "$(printf "$(apm_t "回滚时有 %s 个旧文件无法恢复，备份保留在 %s/backup" "Failed to restore %s old file(s) while rolling back; the backup is kept in %s/backup")" \
            "$(wc -l < "$restore_failed" | tr -d ' ')" "$tdir")"
        return 1
    fi
    rm -rf -- "$tdir" 2>/dev/null || true
    return 0
}

_apm_txn_rollback() {
    [ "${_APM_TXN_ACTIVE:-0}" = "1" ] || return 0
    _APM_TXN_ACTIVE=0
    local tdir="${_APM_TXN_DIR:-}"
    _APM_TXN_DIR=""
    [ -n "$tdir" ] || return 0
    log.warn "$(apm_t "安装未完成，正在回滚已写入的文件..." "Installation did not finish; rolling back written files...")"
    if _apm_txn_rollback_dir "$tdir"; then
        log.info "$(apm_t "已回滚到安装前的状态" "Rolled back to the state before installation")"
    else
        log.error "$(apm_t "回滚未完全成功，备份已保留，可重试或手动恢复" "Rollback did not fully succeed; the backup was kept for retry or manual recovery")"
    fi
    return 0
}

apm_batch_begin() {
    [ -n "${APM_BATCH_DIR:-}" ] && return 0
    local d
    d="$(mktemp -d "$APM_STATE_DIR/.batch.XXXXXX" 2>/dev/null)" || {
        log.error "$(apm_t "无法创建批量事务目录" "Unable to create batch transaction directory")"
        return 1
    }
    if ! mkdir -p "$d/committed" 2>/dev/null || ! : > "$d/events" 2>/dev/null; then
        rm -rf -- "$d"
        log.error "$(apm_t "无法初始化批量事务目录" "Unable to initialize batch transaction directory")"
        return 1
    fi
    APM_BATCH_DIR="$d"
    export APM_BATCH_DIR
    return 0
}

apm_batch_commit() {
    [ -n "${APM_BATCH_DIR:-}" ] || return 0
    local d="$APM_BATCH_DIR" line
    if [ -s "$d/events" ]; then
        while IFS= read -r line; do
            [ -n "$line" ] && apm_history_append "$line"
        done < "$d/events"
    fi
    rm -rf -- "$d" 2>/dev/null || true
    unset APM_BATCH_DIR
    return 0
}

apm_batch_rollback() {
    [ -n "${APM_BATCH_DIR:-}" ] || return 0
    local d="$APM_BATCH_DIR" t failed=0
    log.warn "$(apm_t "批量操作未完成，正在回滚整批已安装/升级的软件包..." "Batch operation did not finish; rolling back the whole batch...")"
    for t in $(ls -1dt "$d"/committed/* 2>/dev/null); do
        [ -d "$t" ] || continue
        _apm_txn_rollback_dir "$t" || failed=1
    done
    if [ "$failed" = "1" ]; then
        log.error "$(printf "$(apm_t "批量回滚未完全成功，备份保留在 %s" "Batch rollback did not fully succeed; backup kept in %s")" "$d")"
        return 1
    fi
    rm -rf -- "$d" 2>/dev/null || true
    unset APM_BATCH_DIR
    log.info "$(apm_t "已回滚整批操作" "The whole batch was rolled back")"
    return 0
}

apm_batch_on_exit() {
    [ -n "${APM_BATCH_DIR:-}" ] || return 0
    apm_batch_rollback || true
}

_apm_history_record() { # 动作 包名 旧版本 新版本
    local line
    line="$(printf '%s\t%s\t%s\t%s\t%s' \
        "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$1" "$2" "${3:--}" "${4:--}")"
    if [ -n "${APM_BATCH_DIR:-}" ] && [ -d "$APM_BATCH_DIR" ]; then
        printf '%s\n' "$line" >> "$APM_BATCH_DIR/events"
    else
        apm_history_append "$line"
    fi
}

_apm_txn_move_to_batch() { # 事务目录
    [ -n "${APM_BATCH_DIR:-}" ] && [ -d "$APM_BATCH_DIR" ] || return 1
    local tdir="$1" n=0 bpath
    while [ -e "$APM_BATCH_DIR/committed/$n" ]; do n=$((n + 1)); done
    bpath="$APM_BATCH_DIR/committed/$n"
    if ! mv -f -- "$tdir" "$bpath" 2>/dev/null; then
        log.error "$(printf "$(apm_t "无法把事务备份移入批量事务目录: %s" "Unable to move transaction backup into the batch directory: %s")" "$tdir")"
        return 1
    fi
    return 0
}

_apm_txn_commit() {
    _APM_TXN_ACTIVE=0
    trap - EXIT INT TERM HUP 2>/dev/null || true
    [ -n "${_APM_TXN_DIR:-}" ] || return 0
    local tdir="$_APM_TXN_DIR" staged listfile
    _APM_TXN_DIR=""
    staged="$(_apm_txn_meta "$tdir" staging)"
    listfile="$(_apm_txn_meta "$tdir" listfile)"
    # 先打成功标记再删备份：即使删除备份时被中断，下次清理也能知道安装其实
    # 已经完成，不会把成功的安装又回滚掉。
    : > "$tdir/committed" 2>/dev/null || true
    if [ -n "$staged" ]; then rm -rf -- "$staged" "$staged.list" 2>/dev/null || true; fi
    if [ -n "$listfile" ]; then rm -f -- "$listfile" 2>/dev/null || true; fi
    if [ -n "${APM_BATCH_DIR:-}" ] && [ -d "$APM_BATCH_DIR" ]; then
        _apm_txn_move_to_batch "$tdir" || return 1
        return 0
    fi
    rm -rf -- "$tdir/backup" 2>/dev/null || true
    rm -rf -- "$tdir" 2>/dev/null || true
    return 0
}

# 回滚上次被 kill -9/断电打断、没走完收尾的安装事务
apm_txn_recover() {
    local d pkg staged listfile bd bt failed
    [ -d "$APM_STATE_DIR" ] || return 0
    for d in "$APM_STATE_DIR"/.txn.*; do
        [ -d "$d" ] || continue
        pkg="$(_apm_txn_meta "$d" pkg)"
        if [ -e "$d/committed" ]; then
            # 安装其实已经完成，只是删备份时被打断；连带清掉 staging
            staged="$(_apm_txn_meta "$d" staging)"
            listfile="$(_apm_txn_meta "$d" listfile)"
            if [ -n "$staged" ]; then rm -rf -- "$staged" "$staged.list" 2>/dev/null || true; fi
            if [ -n "$listfile" ]; then rm -f -- "$listfile" 2>/dev/null || true; fi
            rm -rf -- "$d" 2>/dev/null || true
            continue
        fi
        log.warn "$(printf "$(apm_t "发现上次未完成的安装（%s），正在回滚..." "Found an unfinished installation of %s; rolling back...")" "${pkg:-?}")"
        _apm_txn_rollback_dir "$d"
        log.info "$(apm_t "上次的残留已回滚" "The previous leftovers have been rolled back")"
    done
    # 批量事务：已经单包提交、但整批还没提交完就中断，需要把整批都回滚
    for bd in "$APM_STATE_DIR"/.batch.*; do
        [ -d "$bd" ] || continue
        log.warn "$(apm_t "发现上次未完成的批量操作，正在回滚整批..." "Found an unfinished batch operation; rolling back the whole batch...")"
        failed=0
        for bt in $(ls -1dt "$bd"/committed/* 2>/dev/null); do
            [ -d "$bt" ] || continue
            _apm_txn_rollback_dir "$bt" || failed=1
        done
        if [ "$failed" = "1" ]; then
            log.error "$(printf "$(apm_t "批量回滚未完全成功，备份保留在 %s" "Batch rollback did not fully succeed; backup kept in %s")" "$bd")"
        else
            rm -rf -- "$bd" 2>/dev/null || true
            log.info "$(apm_t "上次的批量残留已回滚" "The previous batch leftovers have been rolled back")"
        fi
    done
    # 没有事务引用的 staging 目录：解包途中被 kill -9 留下的孤儿
    for d in "$APM_STATE_DIR"/.stage.*; do
        [ -e "$d" ] || continue
        rm -rf -- "$d" 2>/dev/null || true
    done
    # ssinstall/ssaudit 复制 deb 的 root-only 目录（进程被强杀时留下的）
    for d in "$APM_STATE_DIR"/.ssinstall.*; do
        [ -e "$d" ] || continue
        rm -rf -- "$d" 2>/dev/null || true
    done
    return 0
}

# ---------------------------------------------------------------------------
# 应用 staging 到系统
# ---------------------------------------------------------------------------
_apm_apply_staging() { # staging
    # staging 内所有路径已通过白名单检查。
    #
    # 不能写成 `cp -a "$1/." "${APM_ROOT}/"`，也不能只逐个 `cp -a` 顶层子项：
    # GNU cp 在合并目录时会把 staging 目录自身的属性（模式、属主、时间戳、
    # SELinux 标签）写到目标目录上。APM_ROOT 默认是 /，而打包环境 umask 002
    # 时包内 ./var、./var/lib 等目录是 0775、时间戳是打包时间，于是宿主机
    # 的 /、/var、/var/lib 会被改成 0775 并覆盖 mtime（Gitee #IKZA26）；
    # SELinux 系统上 / 还会被标成 var_lib_t，rootless podman 无法 remount /
    # （Gitee #IKZINR）。
    #
    # 和 dpkg 一样：宿主机上已存在的目录不再出现在写入的 tar 流里，因此它们
    # 的权限、属主、时间戳都不会被改写；在其中新建文件时 mtime 由内核自然
    # 更新。只有缺失的目录才按包内属性创建，文件、软链接等仍用包内属性。
    #
    # 同时为安装事务记账：被覆盖的旧路径先挪进事务备份，新建的路径记进清单，
    # 这样任何一步失败都能把系统恢复原样（见上面的安装事务说明）。
    local list rc p rel target
    local -a tar_opts=()
    if tar --help 2>/dev/null | grep -q -- '--no-selinux'; then
        # 不让 staging 的 SELinux 标签覆盖目标路径，新路径按策略得到自己的标签
        tar_opts+=(--no-selinux)
    fi

    list="$(mktemp "${TMPDIR:-/tmp}/apm-apply.XXXXXX")" || return 1
    if ! (
        set -e
        set -o pipefail
        cd "$1" || exit 1
        # 目录：宿主上已存在的目录保持原样；缺失的记为新建（find 保证父目录
        # 先于子目录）；被文件/软链接占位的先挪走，否则 tar 建不了目录。
        find . -mindepth 1 -type d -print0 | while IFS= read -r -d '' p; do
            rel="/${p#./}"
            target="$(apm_p "$rel")"
            if [ -d "$target" ]; then
                continue
            fi
            if [ -e "$target" ] || [ -L "$target" ]; then
                _apm_txn_backup_path "$target" || exit 1
            else
                _apm_txn_note_created "$_APM_TXN_DIR/created-dirs" "$target" || exit 1
            fi
            printf '%s\0' "$p"
        done
        # 文件、软链接、设备节点等：宿主上已存在的先挪进事务备份（回滚时挪回），
        # 不存在的记为新建（回滚时删除）。
        find . -mindepth 1 ! -type d -print0 | while IFS= read -r -d '' p; do
            rel="/${p#./}"
            target="$(apm_p "$rel")"
            if [ -e "$target" ] || [ -L "$target" ]; then
                _apm_txn_backup_path "$target" || exit 1
            else
                _apm_txn_note_created "$_APM_TXN_DIR/created" "$target" || exit 1
            fi
            printf '%s\0' "$p"
        done
    ) > "$list"; then
        rm -f -- "$list"
        return 1
    fi

    (
        set -o pipefail
        tar --null --verbatim-files-from --no-recursion \
            -cf - "${tar_opts[@]}" -C "$1" -T "$list" |
            tar -xf - "${tar_opts[@]}" -C "${APM_ROOT}/" \
                --no-overwrite-dir --no-same-owner --preserve-permissions
    )
    rc=$?
    rm -f -- "$list"
    return "$rc"
}

# 删除升级后不再存在、且不属于其它包的文件
_apm_remove_obsolete_files() { # 包名 新文件清单
    local pkg="$1" new_list="$2" old_list other f
    old_list="$(mktemp "${TMPDIR:-/tmp}/apm-old.XXXXXX")" || return 1
    apm_db_files "$pkg" > "$old_list"
    other="$(mktemp "${TMPDIR:-/tmp}/apm-other.XXXXXX")" || {
        rm -f -- "$old_list"
        return 1
    }
    apm_db_other_files "$pkg" > "$other"
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        grep -Fxq -- "$f" "$new_list" 2>/dev/null && continue
        grep -Fxq -- "$f" "$other" 2>/dev/null && continue
        # 升级失败要能恢复旧版本，所以旧文件先进事务备份而不是直接删掉
        if [ -n "${_APM_TXN_DIR:-}" ] && [ -d "$_APM_TXN_DIR" ]; then
            _apm_txn_backup_path "${APM_ROOT}${f}" || true
        else
            rm -f -- "${APM_ROOT}${f}" 2>/dev/null || true
        fi
    done < "$old_list"
    rm -f -- "$old_list" "$other"
    return 0
}

# ---------------------------------------------------------------------------
# 安装空间预检
#
# 解包后 staging 和最终包目录会同时存在；base 包还要额外算出 rootfs 解压后
# 的大小（从 ace-env.tar.xz 的 xz 索引读，不用真的解压）。提前检查目标文件
# 系统剩余空间，避免装到一半 ENOSPC（回滚能兜底，但提前报错更清楚）。
# ---------------------------------------------------------------------------
_apm_free_bytes() { # 目录 -> 该文件系统可用字节
    stat -f -c '%a %S' -- "$1" 2>/dev/null | awk '{ printf "%.0f\n", $1 * $2 }'
}

_apm_path_bytes() { # 文件/目录 -> apparent 大小（字节）
    local out
    out="$(du -sb -- "$1" 2>/dev/null | cut -f1)"
    case "$out" in '' | *[!0-9]*) out="$(du -sk -- "$1" 2>/dev/null | awk '{ print $1 * 1024 }')" ;; esac
    case "$out" in '' | *[!0-9]*) out=0 ;; esac
    printf '%s\n' "$out"
}

_apm_xz_uncompressed() { # tar.xz -> 解压后 tar 大小
    xz --robot --list "$1" 2>/dev/null | awk -F'\t' '$1=="totals"{ print $5; exit }'
}

_apm_check_install_space() { # staging 包名 is_base
    [ "${APM_DISK_CHECK:-1}" = "0" ] && return 0
    local staging="$1" pkg="$2" isbase="$3"
    local need margin_mb avail avail_min="" dir root_dir tarxz usz
    need="$(_apm_path_bytes "$staging")"
    case "$need" in '' | *[!0-9]*) need=0 ;; esac
    if [ "$isbase" = "1" ]; then
        tarxz="$staging/var/lib/apm/$pkg/files/ace-env.tar.xz"
        if [ -f "$tarxz" ]; then
            usz="$(_apm_xz_uncompressed "$tarxz")"
            case "$usz" in '' | *[!0-9]*) usz=0 ;; esac
            need=$((need + usz))
        fi
    fi
    margin_mb="${APM_DISK_MARGIN_MB:-64}"
    case "$margin_mb" in '' | *[!0-9]*) margin_mb=64 ;; esac
    need=$((need + margin_mb * 1024 * 1024))

    local -a check_dirs=("$APM_STATE_DIR")
    root_dir="$(dirname -- "$(apm_pkg_root "$pkg")")"
    [ -d "$root_dir" ] && check_dirs+=("$root_dir")
    for dir in "${check_dirs[@]}"; do
        avail="$(_apm_free_bytes "$dir")" || continue
        case "$avail" in '' | *[!0-9]*) continue ;; esac
        if [ -z "$avail_min" ] || [ "$avail" -lt "$avail_min" ]; then
            avail_min="$avail"
        fi
    done
    if [ -n "$avail_min" ] && [ "$avail_min" -lt "$need" ]; then
        log.error "$(printf "$(apm_t "磁盘空间不足：安装 %s 预计需要 %s，当前只剩 %s；可用 apm clean 清理缓存后重试" "Not enough disk space: %s needs about %s but only %s is available; run apm clean and retry")" \
            "$pkg" "$(apm_human_size "$need")" "$(apm_human_size "$avail_min")")"
        return 1
    fi
    log.debug "空间预检通过：$pkg 需要约 $(apm_human_size "$need")，可用 $(apm_human_size "${avail_min:-0}")"
    return 0
}

# ---------------------------------------------------------------------------
# 安装一个 deb
# ---------------------------------------------------------------------------
# 参数：deb 包名 [auto] [mode] [force_outside]
# mode: install / upgrade / reinstall
#
# 解包、写文件、base 初始化、写数据库都在子 shell 里完成：这样可以为本次
# 安装单独挂 EXIT/信号 trap，任何失败或 Ctrl+C 都会回滚并把 staging 清掉，
# 又不会污染父 shell 的 trap。
apm_install_deb() {
    local deb="$1" pkg="$2" auto="${3:-0}" mode="${4:-install}"
    local force_outside="${5:-0}"

    [ -f "$deb" ] || {
        log.error "$(apm_t "deb 不存在: $deb" "deb not found: $deb")"
        return 1
    }
    local version arch depends isize ctl_pkg
    local predeps provides conflicts breaks replaces recommends suggests
    ctl_pkg="$(apm_deb_control_field "$deb" Package)"
    if [ -n "$ctl_pkg" ] && [ "$ctl_pkg" != "$pkg" ]; then
        log.error "$(apm_t "deb 内包名（$ctl_pkg）与请求的包名（$pkg）不一致" "Package name in deb ($ctl_pkg) does not match requested package ($pkg)")"
        return 1
    fi
    version="$(apm_deb_control_field "$deb" Version)"
    arch="$(apm_deb_control_field "$deb" Architecture)"
    depends="$(apm_deb_control_field "$deb" Depends)"
    predeps="$(apm_deb_control_field "$deb" Pre-Depends)"
    provides="$(apm_deb_control_field "$deb" Provides)"
    conflicts="$(apm_deb_control_field "$deb" Conflicts)"
    breaks="$(apm_deb_control_field "$deb" Breaks)"
    replaces="$(apm_deb_control_field "$deb" Replaces)"
    recommends="$(apm_deb_control_field "$deb" Recommends)"
    suggests="$(apm_deb_control_field "$deb" Suggests)"
    isize="$(apm_deb_control_field "$deb" Installed-Size)"
    [ -n "$version" ] || {
        log.error "$(apm_t "$pkg: 无法读取版本号" "$pkg: cannot read version")"
        return 1
    }
    case "$arch" in
        "" | all | "$APM_ARCH") ;;
        loong64 | loongarch64)
            case "$APM_ARCH" in
                loong64 | loongarch64) ;;
                *)
                    log.error "$(printf "$(apm_t "%s 的架构 %s 与当前架构 %s 不兼容" "%s has architecture %s, which is incompatible with the current architecture %s")" \
                        "$pkg" "$arch" "$APM_ARCH")"
                    return 1
                    ;;
            esac
            ;;
        *)
            log.error "$(printf "$(apm_t "%s 的架构 %s 与当前架构 %s 不兼容" "%s has architecture %s, which is incompatible with the current architecture %s")" \
                "$pkg" "$arch" "$APM_ARCH")"
            return 1
            ;;
    esac

    log.info "$(printf "$(apm_tk install.installing "安装 %s %s" "Installing %s %s")" "$pkg" "$version")"

    # 注意不能写成 `( ... ) || rc=$?`：那样整个子 shell 处在 || 列表里，
    # 里面的失败处理会被 bash 的 set -e 豁免规则影响，容易漏回滚。
    local rc=0
    (
        _apm_install_deb_transaction "$deb" "$pkg" "$auto" "$mode" "$force_outside" \
            "$version" "$arch" "$depends" "$isize" \
            "$predeps" "$provides" "$conflicts" "$breaks" \
            "$replaces" "$recommends" "$suggests"
    )
    rc=$?

    if [ "$rc" -ne 0 ]; then
        if [ "$rc" -eq 130 ] || [ "$rc" -eq 143 ]; then
            log.warn "$(printf "$(apm_t "%s: 安装被中断，已回滚" "%s: installation interrupted; rolled back")" "$pkg")"
        else
            log.error "$(printf "$(apm_t "%s: 安装失败，已回滚到安装前的状态" "%s: installation failed; rolled back to the previous state")" "$pkg")"
        fi
    fi
    return "$rc"
}

# 事务内的完整安装流程（在子 shell 里运行，见 apm_install_deb）
_apm_install_deb_transaction() { # deb 包名 auto mode force_outside 版本 架构 依赖 大小 预依赖 Provides Conflicts Breaks Replaces Recommends Suggests
    local deb="$1" pkg="$2" auto="$3" mode="$4" force_outside="$5"
    local version="$6" arch="$7" depends="$8" isize="$9"
    local predeps="${10}" provides="${11}" conflicts="${12}" breaks="${13}"
    local replaces="${14}" recommends="${15}" suggests="${16}"
    local staging="" listfile="" violations is_base=0 old_version=""
    local base_old_gen="" base_use_count=0 base_prepared=0 base_can_init=0
    local is_addon=0 addon_old_gen="" addon_use_count=0 addon_prepared=0
    local pkgdir dbdir sha=""
    # EXIT trap 执行时函数的 local 变量已经失效，staging 路径必须放在全局变量里，
    # 否则事务开始前就失败（路径检查/空间预检）时 staging 删不掉。
    _APM_STAGING=""
    _APM_STAGING_LIST=""

    # staging 和事务都挂在 EXIT 上清理：解包到一半 Ctrl+C/失败也不会留下
    # 临时目录或写了一半的文件。
    _apm_install_exit_cleanup() {
        _apm_txn_rollback
        if [ -n "${_APM_STAGING:-}" ]; then
            rm -rf -- "$_APM_STAGING" "$_APM_STAGING.list" 2>/dev/null || true
        fi
        if [ -n "${_APM_STAGING_LIST:-}" ]; then
            rm -f -- "$_APM_STAGING_LIST" 2>/dev/null || true
        fi
    }
    trap '_apm_install_exit_cleanup' EXIT
    trap '_apm_install_abort 130' INT
    trap '_apm_install_abort 143' TERM HUP

    staging="$(mktemp -d "$APM_STATE_DIR/.stage.XXXXXX" 2>/dev/null)" || {
        log.error "$(apm_t "无法创建临时目录" "Unable to create temporary directory")"
        return 1
    }
    _APM_STAGING="$staging"
    listfile="${staging}.list"
    _APM_STAGING_LIST="$listfile"
    violations="$(apm_deb_stage_payload "$deb" "$pkg" "$staging" "$listfile")" || {
        log.error "$(apm_t "$pkg: deb 解包失败" "$pkg: failed to unpack deb")"
        return 1
    }

    if [ -n "$violations" ]; then
        if [ "$force_outside" != "1" ]; then
            log.error "$(apm_t "$pkg 试图写入包目录之外的位置，已拒绝安装：" "$pkg tried to write outside its package directory; installation refused:")"
            printf '%s\n' "$violations" | head -n 20 | sed 's/^/    /' >&2
            printf '%s\n' "$violations" | wc -l | awk '{ if ($1 > 20) print "    ...（共 " $1 " 个）" }' >&2
            log.error "$(apm_t "确认可信后可用 --force-outside-paths 强制安装" "If you trust it, use --force-outside-paths to install")"
            return 1
        fi
        log.warn "$(apm_t "$pkg 将写入包目录之外的位置（--force-outside-paths 已启用）：" "$pkg will write outside its package directory (--force-outside-paths enabled):")"
        printf '%s\n' "$violations" | head -n 20 | sed 's/^/    /' >&2
    fi

    if [ -f "$staging/var/lib/apm/$pkg/files/ace-env.tar.xz" ] &&
       [ -f "$staging/var/lib/apm/$pkg/files/bin/ace-init" ]; then
        is_base=1
    fi

    if apm_db_installed "$pkg"; then
        old_version="$(apm_db_version "$pkg")"
    fi

    # 空间预检放在事务之前：不够就直接报错，不写系统
    _apm_check_install_space "$staging" "$pkg" "$is_base" || return 1

    # 能自动替换的冲突包先放进批量事务备份并移除；不能替换的直接拒绝
    _apm_auto_replace_conflicts "$pkg" "$conflicts" "$breaks" "$replaces" "$provides" || return 1

    # Conflicts/Breaks 与已安装包（含本批已安装的前序包）冲突时拒绝
    _apm_install_check_conflicts "$pkg" "$conflicts" "$breaks" "$version" "$provides" || return 1

    # 从这里开始事务：下面任何一步失败，EXIT trap 都会把系统恢复原样。
    _apm_txn_begin "$pkg" "$staging" "$listfile" || return 1

    pkgdir="$(apm_pkg_root "$pkg")"
    if [ "$is_base" = "0" ] &&
       { [ -d "$staging/var/lib/apm/$pkg/files/core" ] || [ -f "$pkgdir/files/core-gen" ]; } &&
       _apm_pkg_is_addon "$pkg" "$staging"; then
        is_addon=1
    fi
    # 新装但包目录已经存在：只可能是上次失败留下的残留（数据库里没有记录）。
    # 整体挪进事务备份，安装成功后随事务一起删掉；失败则原样恢复。
    if [ "$mode" = "install" ] && [ -d "$pkgdir" ]; then
        log.warn "$(printf "$(apm_t "%s: 检测到上次安装失败留下的目录，先清理再安装" "%s: found a directory left by a previous failed install; cleaning it up first")" "$pkg")"
        _apm_txn_backup_path "$pkgdir" || return 1
    fi

    if [ "$is_base" = "1" ]; then
        if [ "$mode" = "install" ]; then
            base_prepared=1
        elif [ "$(id -u)" = "0" ] &&
             { [ -z "$APM_ROOT" ] || [ "${APM_BASE_INIT_FORCE:-0}" = "1" ]; }; then
            base_can_init=1
        fi
        # base 升级：旧 rootfs 在合并新包文件之前就改名进事务备份。这样正在
        # 运行的应用保留旧目录的 inode，新版本则写到原来的 files/ace-env；
        # 更新不再因为旧应用占用而阻塞，旧树等引用全部结束后再回收。
        if [ "$mode" != "install" ] &&
           { [ -e "$pkgdir/files/ace-env" ] || [ -L "$pkgdir/files/ace-env" ]; } &&
           { [ "$base_can_init" = "1" ] ||
             [ -d "$staging/var/lib/apm/$pkg/files/ace-env" ]; }; then
            base_prepared=1
            base_old_gen="$(apm_base_current_gen "$pkg")"
            if [ -z "$base_old_gen" ]; then
                base_old_gen="$(_apm_base_new_gen_id "${old_version:-legacy}")"
            fi
            base_use_count="$(_apm_base_active_use_count "$pkg" "$pkgdir/files/ace-env" "$base_old_gen")"
            case "$base_use_count" in '' | *[!0-9]*) base_use_count=0 ;; esac
            if [ "$base_use_count" -gt 0 ]; then
                log.warn "$(printf "$(apm_t "检测到旧 base %s 仍被 %s 个运行中的应用使用；升级会继续，旧版本将保留到应用退出" "Old base %s is still in use by %s running application(s); the upgrade will continue and the old version will be kept until they exit")" "$pkg" "$base_use_count")"
            fi
            _apm_txn_backup_path "$pkgdir/files/ace-env" || return 1
        fi
        log.debug "base $pkg: mode=$mode can_init=$base_can_init prepared=$base_prepared old_gen=${base_old_gen:-none} staging_rootfs=$([ -d "$staging/var/lib/apm/$pkg/files/ace-env" ] && echo yes || echo no)"
    fi

    # addon 也是只读 lowerdir（files/core）。和 base 一样，升级前把旧 core
    # 改名保留，正在运行的 fuse-overlayfs 继续通过已经打开的 fd 读旧树。
    if [ "$is_addon" = "1" ]; then
        if [ "$mode" = "install" ]; then
            addon_prepared=1
        elif [ -d "$staging/var/lib/apm/$pkg/files/core" ]; then
            addon_prepared=1
            if [ -e "$pkgdir/files/core" ] || [ -L "$pkgdir/files/core" ]; then
                addon_old_gen="$(apm_addon_current_gen "$pkg")"
                if [ -z "$addon_old_gen" ]; then
                    addon_old_gen="$(_apm_base_new_gen_id "${old_version:-legacy}")"
                fi
                addon_use_count="$(_apm_base_active_use_count "$pkg" "$pkgdir/files/core" "$addon_old_gen")"
                case "$addon_use_count" in '' | *[!0-9]*) addon_use_count=0 ;; esac
                if [ "$addon_use_count" -gt 0 ]; then
                    log.warn "$(printf "$(apm_t "检测到旧 addon %s 仍被 %s 个运行中的应用使用；升级会继续，旧版本将保留到应用退出" "Old addon %s is still in use by %s running application(s); the upgrade will continue and the old version will be kept until they exit")" "$pkg" "$addon_use_count")"
                fi
                _apm_txn_backup_path "$pkgdir/files/core" || return 1
            fi
        fi
        log.debug "addon $pkg: mode=$mode prepared=$addon_prepared old_gen=${addon_old_gen:-none}"
    fi

    _apm_apply_staging "$staging" || {
        log.error "$(apm_t "$pkg: 写入文件失败" "$pkg: failed to write files")"
        return 1
    }

    if [ "$mode" = "upgrade" ] && [ -n "$old_version" ]; then
        _apm_remove_obsolete_files "$pkg" "$listfile" || {
            log.error "$(apm_t "$pkg: 清理旧版本文件失败" "$pkg: failed to clean up files from the old version")"
            return 1
        }
    fi

    if [ "$is_base" = "1" ]; then
        # base 包里的 ace-init 仍按原路径解压/初始化新 rootfs。
        apm_base_init "$pkg" || return 1
        apm_base_ensure_dirs "$pkg"
    fi

    # 数据库最后写：status 是“安装完成”的标记，写到一半不能让它出现。
    # 升级时先备份旧记录，回滚时恢复；新装时若残留半个记录目录也一并挪走。
    dbdir="$APM_DB_DIR/$pkg"
    if apm_db_installed "$pkg"; then
        if [ -f "$dbdir/status" ]; then _apm_txn_backup_path "$dbdir/status" || return 1; fi
        if [ -f "$dbdir/files.list" ]; then _apm_txn_backup_path "$dbdir/files.list" || return 1; fi
        if [ -f "$dbdir/control" ]; then _apm_txn_backup_path "$dbdir/control" || return 1; fi
    elif [ -e "$dbdir" ]; then
        _apm_txn_backup_path "$dbdir" || return 1
    fi
    # 本次新写的数据库文件记进 created（回滚时删掉）；被替换的旧文件已经在
    # 事务备份里，回滚时先删新文件再挪回旧文件。
    if [ ! -e "$dbdir/status" ]; then
        _apm_txn_note_created "$_APM_TXN_DIR/created" "$dbdir/status"
    fi
    if [ ! -e "$dbdir/files.list" ]; then
        _apm_txn_note_created "$_APM_TXN_DIR/created" "$dbdir/files.list"
    fi
    if [ ! -e "$dbdir/control" ]; then
        _apm_txn_note_created "$_APM_TXN_DIR/created" "$dbdir/control"
    fi
    sha="$(sha256sum "$deb" | cut -d' ' -f1)"
    apm_db_write_files "$pkg" "$listfile" || {
        log.error "$(apm_t "$pkg: 写入文件清单失败" "$pkg: failed to write the file list")"
        return 1
    }
    apm_db_write_control "$pkg" "$deb" || {
        log.error "$(apm_t "$pkg: 写入 control 记录失败" "$pkg: failed to write the control record")"
        return 1
    }
    apm_db_write_status "$pkg" "$version" "$arch" "$depends" "$isize" \
        "$(basename "$deb")" "$sha" "$auto" "0" \
        "$predeps" "$provides" "$conflicts" "$breaks" \
        "$replaces" "$recommends" "$suggests" || {
        log.error "$(apm_t "$pkg: 写入数据库失败" "$pkg: failed to write database")"
        return 1
    }

    if [ "$is_base" = "1" ] && [ "$base_prepared" = "1" ]; then
        _apm_base_version_finalize "$pkg" "$base_old_gen" || return 1
    fi
    if [ "$is_addon" = "1" ] && [ "$addon_prepared" = "1" ]; then
        _apm_addon_version_finalize "$pkg" "$addon_old_gen" || return 1
    fi

    _apm_txn_commit || return 1
    _apm_history_record "$mode" "$pkg" "$old_version" "$version"
    return 0
}

# 信号中断：忽略重复的 Ctrl+C，让 EXIT trap 把回滚/清理做完再退出
_apm_install_abort() { # 退出码
    trap '' INT TERM HUP 2>/dev/null || true
    exit "$1"
}

# 安装一段依赖字符串（本地 deb 的 Depends 用）
apm_install_dep_string() { # 依赖字符串 auto
    _APM_RESOLVE_SEEN=()
    _APM_RESOLVE_ORDER=()
    _APM_RESOLVE_EXPLICIT=()
    _APM_RESOLVE_OPTIONAL=()
    _APM_RECOMMEND_PENDING=()
    _APM_RESOLVE_OPTIONAL_CONTEXT=1
    _APM_RESOLVE_FAILED=0
    _APM_RESOLVE_QUIET=0
    _apm_resolve_dep_list "$1" || true
    _APM_RESOLVE_OPTIONAL_CONTEXT=0
    _APM_RECOMMEND_PENDING=()
    [ "$_APM_RESOLVE_FAILED" = "1" ] && return 1
    local t prefetch_rc=0
    # 先下载依赖包，再按依赖顺序安装
    _apm_prefetch_targets "${_APM_RESOLVE_ORDER[@]}" || prefetch_rc=$?
    [ "$prefetch_rc" -eq 0 ] || return "$prefetch_rc"
    for t in "${_APM_RESOLVE_ORDER[@]}"; do
        local t_auto=1
        [ "${_APM_RESOLVE_EXPLICIT[$t]:-0}" = "1" ] && t_auto="$2"
        apm_install_one_target "$t" "$t_auto" || return 1
    done
    return 0
}

# ---------------------------------------------------------------------------
# 安装命令
# ---------------------------------------------------------------------------
apm_install_one_target() { # 包名 auto
    local pkg="$1" auto="$2"
    local version pinned=0 fetch_ver=""
    version="${_APM_PIN_VERSION[$pkg]:-}"
    if [ -n "$version" ]; then
        pinned=1
        fetch_ver="$version"
    else
        version="$(apm_repo_version "$pkg")"
    fi
    [ -n "$version" ] || {
        log.error "$(apm_t "仓库里没有 $pkg" "Package not found in repository: $pkg")"
        return 1
    }
    local inst_version inst
    if apm_db_installed "$pkg"; then
        # 用户显式安装的包标记为手动安装（避免被 autoremove 清理）
        if [ "$auto" = "0" ] && [ "$(apm_db_auto "$pkg")" != "0" ]; then
            apm_db_set_flag "$pkg" Auto 0 || true
        fi
        inst_version="$(apm_db_version "$pkg")"
        inst="$(apm_vercmp "$inst_version" "$version")"
        if [ "$inst" = "0" ]; then
            if [ "${APM_REINSTALL:-0}" = "1" ]; then
                log.info "$(printf "$(apm_tk install.reinstalling "%s: 重新安装 %s" "%s: reinstalling %s")" "$pkg" "$version")"
                local deb f_rc
                _apm_fetch_deb_tracked "$pkg" "$fetch_ver"
                f_rc=$?
                [ "$f_rc" -eq 0 ] || return "$f_rc"
                deb="$_APM_DEB_PATH"
                apm_install_deb "$deb" "$pkg" "$auto" reinstall "$APM_FORCE_OUTSIDE"
                return $?
            fi
            log.info "$(printf "$(apm_tk install.latest "%s 已是最新版本（%s），跳过" "%s is already the newest version (%s), skipping")" "$pkg" "$version")"
            return 0
        fi
        if [ "$pinned" = "0" ] && [ "$inst" = "1" ] && [ "$inst_version" != "unknown" ]; then
            log.warn "$(apm_t "$pkg 已安装更高版本（$inst_version > $version），跳过" "$pkg has a newer version installed ($inst_version > $version), skipping")"
            return 0
        fi
        if [ "$inst" = "1" ]; then
            log.info "$(printf "$(apm_t "%s: 降级 %s -> %s" "%s: downgrading %s -> %s")" "$pkg" "$inst_version" "$version")"
        else
            log.info "$(printf "$(apm_tk install.upgrading "%s: 升级 %s -> %s" "%s: upgrading %s -> %s")" "$pkg" "$inst_version" "$version")"
        fi
        local deb f_rc
        _apm_fetch_deb_tracked "$pkg" "$fetch_ver"
        f_rc=$?
        [ "$f_rc" -eq 0 ] || return "$f_rc"
        deb="$_APM_DEB_PATH"
        apm_install_deb "$deb" "$pkg" "$auto" upgrade "$APM_FORCE_OUTSIDE"
    else
        local deb f_rc
        _apm_fetch_deb_tracked "$pkg" "$fetch_ver"
        f_rc=$?
        [ "$f_rc" -eq 0 ] || return "$f_rc"
        deb="$_APM_DEB_PATH"
        apm_install_deb "$deb" "$pkg" "$auto" install "$APM_FORCE_OUTSIDE"
    fi
}

# 真正安装时这个目标是否需要下载 deb（判断规则与 apm_install_one_target 一致）
_apm_target_needs_fetch() { # 包名
    local pkg="$1" version pinned=0 inst cmp
    version="${_APM_PIN_VERSION[$pkg]:-}"
    if [ -n "$version" ]; then
        pinned=1
    else
        version="$(apm_repo_version "$pkg")"
    fi
    [ -n "$version" ] || return 1
    apm_db_installed "$pkg" || return 0
    [ "${APM_REINSTALL:-0}" = "1" ] && return 0
    inst="$(apm_db_version "$pkg")"
    cmp="$(apm_vercmp "$inst" "$version")"
    [ "$cmp" = "0" ] && return 1
    # 固定版本（pkg=version）时允许降级重装；否则已装更高版本就跳过
    [ "$pinned" = "1" ] && return 0
    [ "$cmp" = "1" ] && [ "$inst" != "unknown" ] && return 1
    return 0
}

# ---------------------------------------------------------------------------
# 整批下载（沿用 aptss 的架构）：
#   一个 aria2 RPC 进程按 _MAXNUM 并发下载，任务用 system.multicall 批量提交、
#   批量查询状态；APM 只负责汇总成一条整体进度。
# 返回 0 成功；1 有包最终失败；2 无法使用 aria2（调用方回退逐个下载）。
# ---------------------------------------------------------------------------
_apm_parallel_fetch() { # 包名...
    local -a pkgs=("$@")
    local p ver fn dest sha sz url total=0
    local -a JOB_PKG=() JOB_URL=() JOB_DEST=() JOB_SIZE=() JOB_SHA=() JOB_VER=()
    for p in "${pkgs[@]}"; do
        ver="${_APM_PIN_VERSION[$p]:-}"
        fn="$(apm_repo_filename "$p" "$ver")"
        [ -n "$fn" ] || return 1
        dest="$APM_CACHE_DIR/$(basename "$fn")"
        sha="$(apm_repo_sha256 "$p" "$ver")"
        sz="$(apm_repo_size "$p" "$ver")"
        case "$sz" in '' | *[!0-9]*) sz=0 ;; esac
        # 缓存里已有且校验通过的直接跳过
        if [ -s "$dest" ] && { [ -z "$sha" ] || [ "$(sha256sum "$dest" | cut -d' ' -f1)" = "$sha" ]; }; then
            continue
        fi
        url="$(apm_repo_pkg_url "$p" "$ver")"
        JOB_PKG+=("$p"); JOB_URL+=("$url"); JOB_DEST+=("$dest")
        JOB_SIZE+=("$sz"); JOB_SHA+=("$sha"); JOB_VER+=("$ver")
        total=$((total + sz))
    done
    local jobs="${#JOB_PKG[@]}"
    [ "$jobs" -gt 0 ] || return 0

    local maxjobs="${APM_MAXNUM:-5}"
    case "$maxjobs" in '' | *[!0-9]*) maxjobs=5 ;; esac
    [ "$maxjobs" -ge 1 ] || maxjobs=1
    [ "$maxjobs" -le "$jobs" ] || maxjobs="$jobs"
    log.debug "并行下载 $jobs 个包（最多 $maxjobs 个并发）"

    local split="${APM_SPLITCON:-8}" maxconn="${APM_MAXCONPERSRV:-1}"
    case "$split" in '' | *[!0-9]*) split=8 ;; esac
    case "$maxconn" in '' | *[!0-9]*) maxconn=1 ;; esac
    [ "$split" -ge 1 ] || split=8
    [ "$maxconn" -ge 1 ] || maxconn=1

    local log
    log="$(mktemp "${TMPDIR:-/tmp}/apm-aria2.XXXXXX" 2>/dev/null || echo /dev/null)"
    _APM_ARIA2_LOG="${log}.aria2"
    _APM_ARIA2_LOG_OFFSET=0
    _APM_MIRROR_REPORTED=" "
    _APM_RPC_LOG="$log"
    if ! _apm_aria2_start_rpc "$maxjobs"; then
        [ "$log" != "/dev/null" ] && rm -f -- "$log" "${log}.aria2"
        return 2
    fi
    local port="$_APM_RPC_PORT" secret="$_APM_RPC_SECRET"

    # 批量提交：一次 system.multicall 把所有 addUri 发过去
    local body urls_json u d e ua_e opts first=1 i
    local -a urls=()
    body='{"jsonrpc":"2.0","id":"apm","method":"system.multicall","params":[['
    for ((i = 0; i < jobs; i++)); do
        urls=("${JOB_URL[$i]}")
        while IFS= read -r u; do
            [ -n "$u" ] && urls+=("$u")
        done < <(apm_mirror_urls "${JOB_URL[$i]}" 2>/dev/null)
        urls_json=""
        for u in "${urls[@]}"; do
            urls_json+="${urls_json:+,}\"$(_apm_json_escape "$u")\""
        done
        d="$(dirname -- "${JOB_DEST[$i]}")"
        e="$(basename -- "${JOB_DEST[$i]}")"
        ua_e="$(_apm_json_escape "$APM_USER_AGENT")"
        opts="{\"dir\":\"$(_apm_json_escape "$d")\",\"out\":\"$(_apm_json_escape "$e")\",\"split\":\"$split\",\"max-connection-per-server\":\"$maxconn\",\"min-split-size\":\"${APM_MINSPLITSZ:-1M}\",\"continue\":\"true\",\"check-certificate\":\"false\",\"user-agent\":\"$ua_e\",\"max-tries\":\"${APM_MAXRETRY:-2}\",\"retry-wait\":\"1\",\"connect-timeout\":\"${APM_CONNECT_TIMEOUT:-30}\",\"timeout\":\"${APM_DL_TIMEOUT:-40}\",\"stream-piece-selector\":\"${APM_PIECEALGO:-default}\",\"file-allocation\":\"none\"}"
        [ "$first" = "1" ] || body+=","
        first=0
        body+="{\"methodName\":\"aria2.addUri\",\"params\":[\"token:$secret\",[$urls_json],$opts]}"
    done
    body+=']]}'

    local resp entry
    resp="$(_apm_aria2_rpc_raw "$port" "$body")"
    if [ -z "$resp" ]; then
        _apm_aria2_stop_rpc
        [ "$log" != "/dev/null" ] && rm -f -- "$log" "${log}.aria2"
        return 2
    fi

    local -a GIDS=() GID_MISSING=()
    while IFS= read -r entry; do
        if [[ "$entry" =~ \"([0-9a-f]{16})\" ]]; then
            GIDS+=("${BASH_REMATCH[1]}")
            GID_MISSING+=(0)
        else
            GIDS+=("")
            GID_MISSING+=(1)
        fi
    done < <(printf '%s' "$resp" | grep -oE '\["[0-9a-f]{16}"\]|\{"code":[0-9]+[^}]*\}')
    while [ "${#GIDS[@]}" -lt "$jobs" ]; do
        GIDS+=("")
        GID_MISSING+=(1)
    done

    # 预先拼好批量状态查询（每轮只发一次请求）
    local status_body='{"jsonrpc":"2.0","id":"apm","method":"system.multicall","params":[['
    first=1
    for i in "${!GIDS[@]}"; do
        [ -n "${GIDS[$i]}" ] || continue
        [ "$first" = "1" ] || status_body+=","
        first=0
        status_body+="{\"methodName\":\"aria2.tellStatus\",\"params\":[\"token:$secret\",\"${GIDS[$i]}\",[\"completedLength\",\"downloadSpeed\",\"status\",\"errorMessage\"]]}"
    done
    status_body+=']]}'

    local label
    label="$(apm_t "总进度" "total")"
    APM_DL_PLAN_TOTAL=0
    APM_DL_PLAN_DONE=0
    APM_DL_TASK_INDEX=1
    APM_DL_TASK_TOTAL=1
    _apm_dl_progress_begin "$label" "$total" "" "" 1

    local comp=0 speed=0 done_n=0 fail_n=0 miss=0 line agg_line parsed suffix
    local last_comp=-1 stall_since=0 now_s stall_timeout
    stall_timeout=$(( ${APM_DL_TIMEOUT:-40} * (${APM_MAXRETRY:-2} + 1) + 10 ))
    while :; do
        resp="$(_apm_aria2_rpc_raw "$port" "$status_body")"
        [ -n "$resp" ] || break

        parsed="$(
            printf '%s' "$resp" | awk '
                function field(s, k,   p, rest, q) {
                    p = index(s, "\"" k "\":\"")
                    if (p == 0) return ""
                    rest = substr(s, p + length(k) + 4)
                    q = index(rest, "\"")
                    if (q == 0) return rest
                    return substr(rest, 1, q - 1)
                }
                { txt = txt $0 }
                END {
                    n = split(txt, ent, /\],[ \t]*\[/)
                    for (i = 1; i <= n; i++) {
                        e = ent[i]
                        st = field(e, "status")
                        if (st == "") continue
                        cl = field(e, "completedLength") + 0
                        sp = field(e, "downloadSpeed") + 0
                        comp += cl
                        spd += sp
                        if (st == "complete") done++
                        else if (st == "error" || st == "removed") {
                            fail++
                            msg = field(e, "errorMessage")
                            printf "FAIL %s\n", (msg == "" ? st : msg)
                        }
                    }
                    printf "AGG %d %d %d %d\n", comp, spd, done, fail
                }
            '
        )"
        agg_line=""
        while IFS= read -r line; do
            case "$line" in
                AGG\ *) agg_line="${line#AGG }" ;;
                FAIL\ *) log.debug "并行下载失败: ${line#FAIL }" ;;
            esac
        done <<< "$parsed"
        [ -n "$agg_line" ] || break
        read -r comp speed done_n fail_n <<< "$agg_line"

        # 提交阶段就失败的也算失败
        miss=0
        for entry in "${GID_MISSING[@]}"; do
            [ "$entry" = "1" ] && miss=$((miss + 1))
        done
        fail_n=$((fail_n + miss))

        if _apm_dl_progress_enabled; then
            suffix="$(printf "$(apm_t "完成 %s/%s" "done %s/%s")" "$((done_n + fail_n))" "$jobs")"
            [ "$fail_n" -gt 0 ] && suffix="${suffix} $(printf "$(apm_t "失败 %s" "failed %s")" "$fail_n")"
            _apm_dl_render "$label" "$comp" "$total" "" "" 0 "$speed" "$suffix"
        fi

        [ $((done_n + fail_n)) -ge "$jobs" ] && break

        now_s="$(date +%s)"
        if [ "$comp" -gt "$last_comp" ]; then
            last_comp="$comp"
            stall_since="$now_s"
        elif [ "$stall_since" -eq 0 ]; then
            stall_since="$now_s"
        elif [ $((now_s - stall_since)) -ge "$stall_timeout" ]; then
            log.warn "$(printf "$(apm_t "已 %s 秒没有任何下载数据，判定源不可用，放弃本批下载" "No data for %ss; giving up on this batch")" "$((now_s - stall_since))")"
            break
        fi
        _apm_scan_aria2_log "$_APM_ARIA2_LOG"
        sleep 0.2
    done

    _apm_aria2_stop_rpc
    if _apm_dl_progress_enabled; then
        suffix="$(printf "$(apm_t "完成 %s/%s" "done %s/%s")" "$jobs" "$jobs")"
        _apm_dl_render "$label" "$total" "$total" "" "" 0 0 "$suffix"
    fi
    _apm_cursor_show
    APM_DL_PLAN_TOTAL=0
    APM_DL_PLAN_DONE=0
    [ "$log" != "/dev/null" ] && rm -f -- "$log" "${log}.aria2"

    # 校验结果：缺失/不完整的包改用 curl 兜底重下
    local -a FAILED=()
    for ((i = 0; i < jobs; i++)); do
        dest="${JOB_DEST[$i]}"
        sha="${JOB_SHA[$i]}"
        if [ -s "$dest" ] && { [ -z "$sha" ] || [ "$(sha256sum "$dest" | cut -d' ' -f1)" = "$sha" ]; }; then
            continue
        fi
        rm -f -- "$dest" "${dest}.aria2" 2>/dev/null || true
        FAILED+=("$i")
    done
    if [ "${#FAILED[@]}" -gt 0 ]; then
        log.warn "$(printf "$(apm_t "%s 个包并行下载失败，改用 curl 重试" "%s package(s) failed to download; retrying with curl")" "${#FAILED[@]}")"
        for i in "${FAILED[@]}"; do
            if ! ( APM_DOWNLOAD_ENGINE=curl apm_fetch_deb "${JOB_PKG[$i]}" "${JOB_VER[$i]}" >/dev/null ); then
                return 1
            fi
        done
    fi
    return 0
}

# 先把整批要安装的 deb 全部下载完（并校验 SHA256），再交给安装阶段。
# 这样下载失败/中断时不会出现“装了一半、剩下的没下下来”的半成品状态，
# 也不用一边安装一边等下载。
_apm_prefetch_targets() { # 包名...
    local p rc
    local -a todo=()
    for p in "$@"; do
        _apm_target_needs_fetch "$p" || continue
        todo+=("$p")
    done
    [ ${#todo[@]} -gt 0 ] || return 0

    local maxjobs="${APM_MAXNUM:-5}"
    case "$maxjobs" in '' | *[!0-9]*) maxjobs=5 ;; esac

    # 多个包且 aria2 可用时，走“一个 aria2 进程并发下载整批”的路子。
    # 离线模式只用缓存，逐个走 apm_fetch_deb 的缓存检查即可。
    if ! apm_offline && [ "${#todo[@]}" -ge 2 ] && [ "$maxjobs" -gt 1 ] &&
        [ "$APM_DOWNLOAD_ENGINE" != "curl" ] && command -v aria2c >/dev/null 2>&1; then
        _apm_parallel_fetch "${todo[@]}"
        rc=$?
        [ "$rc" -eq 2 ] || return "$rc"
        log.debug "并行下载初始化失败，回退到逐个下载"
    fi

    for p in "${todo[@]}"; do
        APM_DL_TASK_INDEX=$(( ${APM_DL_TASK_INDEX:-0} + 1 ))
        _apm_fetch_deb_tracked "$p" "${_APM_PIN_VERSION[$p]:-}"
        rc=$?
        if [ "$rc" -eq 130 ]; then
            return 130
        fi
        [ "$rc" -eq 0 ] || return 1
    done
    return 0
}

# 安装前确认（--yes 跳过；非交互无 -y 时读 EOF 即取消）
_apm_install_confirm() { # total assume_yes
    local assume_yes="$2"
    [ "$assume_yes" = "1" ] && return 0
    printf '%s' "$(apm_t "是否继续？[Y/n] " "Do you want to continue? [Y/n] ")" >&2
    local answer=""
    if ! IFS= read -r answer; then
        printf '\n' >&2
        log.info "$(apm_t "已取消。" "Aborted.")"
        return 1
    fi
    case "$answer" in
        "" | y | Y | yes | YES | Yes) return 0 ;;
        *)
            log.info "$(apm_t "已取消。" "Aborted.")"
            return 1
            ;;
    esac
}

# 同一批本地 deb 之间如果有 Depends 关系，先装被依赖的那个；否则
# `apm install a.deb b.deb` 的结果会受参数顺序影响（a 依赖 b 时，b 还没装就
# 会被当作缺失依赖去仓库找）。
apm_order_local_debs() { # 本地 deb 路径...
    local -a input=("$@") remaining=() result=()
    local -A dep_map=() path_map=()
    local p pkg deps predeps name q dep found
    for p in "${input[@]}"; do
        pkg="$(apm_deb_control_field "$p" Package)"
        [ -n "$pkg" ] || {
            log.error "$(printf "$(apm_t "无法从本地 deb 读取包名: %s" "Cannot read package name from local deb: %s")" "$p")"
            return 1
        }
        predeps="$(apm_deb_control_field "$p" Pre-Depends)"
        deps="$(apm_deb_control_field "$p" Depends)"
        path_map["$pkg"]="$p"
        dep_map["$pkg"]="$predeps,$deps"
        remaining+=("$pkg")
    done
    while [ ${#remaining[@]} -gt 0 ]; do
        found=""
        for pkg in "${remaining[@]}"; do
            dep=0
            for name in $(apm_dep_names "${dep_map["$pkg"]}"); do
                for q in "${remaining[@]}"; do
                    if [ "$q" = "$name" ]; then
                        dep=1
                        break
                    fi
                done
                [ "$dep" = "1" ] && break
            done
            if [ "$dep" = "0" ]; then
                found="$pkg"
                break
            fi
        done
        if [ -z "$found" ]; then
            log.error "$(apm_t "本地 deb 之间存在循环依赖，无法确定安装顺序" "The local debs have a dependency cycle; cannot determine install order")"
            return 1
        fi
        result+=("${path_map["$found"]}")
        local -a next=()
        for pkg in "${remaining[@]}"; do
            [ "$pkg" = "$found" ] || next+=("$pkg")
        done
        remaining=("${next[@]}")
    done
    [ ${#result[@]} -gt 0 ] && printf '%s\n' "${result[@]}"
    return 0
}

apm_cmd_install() {
    local auto=0 force_outside=0 assume_yes=0
    local -a packages=()
    APM_REINSTALL="${APM_REINSTALL:-0}"
    APM_FORCE_OUTSIDE="${APM_FORCE_OUTSIDE:-0}"
    APM_INSTALL_RECOMMENDS="${APM_INSTALL_RECOMMENDS:-1}"
    while [ $# -gt 0 ]; do
        case "$1" in
            -y | --yes) assume_yes=1 ;;
            --auto) auto=1 ;;
            --force-outside-paths | --force) force_outside=1 ;;
            --reinstall) APM_REINSTALL=1 ;;
            --no-install-recommends) APM_INSTALL_RECOMMENDS=0 ;;
            --install-recommends) APM_INSTALL_RECOMMENDS=1 ;;
            --)
                shift
                while [ $# -gt 0 ]; do packages+=("$1"); shift; done
                break
                ;;
            -*) die "$(apm_t "未知选项: $1" "Unknown option: $1")" ;;
            *) packages+=("$1") ;;
        esac
        shift
    done
    [ ${#packages[@]} -gt 0 ] || die "$(apm_t "请指定要安装的软件包" "Please specify package(s) to install")"

    apm_require_root
    # 先拿并发锁，再读数据库/回滚残留/动索引：两个 APM 同时改状态会互相破坏
    apm_lock || return 1
    apm_state_init
    # 上次安装被强杀/断电时留下的事务，先回滚掉再开始新的安装
    apm_txn_recover
    apm_repo_ensure

    local p any_failed=0
    local -a names=() repo_specs=()
    _APM_PIN_VERSION=()
    local p_name p_ver avail
    # 本地 deb 路径不是包名，先挑出来（稍后单独安装）
    for p in "${packages[@]}"; do
        if [ -f "$p" ] && [ "${p##*.}" = "deb" ]; then
            continue
        fi
        repo_specs+=("$p")
    done

    # pkg=version 写法先拆开，通配符只作用在包名部分
    local -a spec_names=() spec_vers=()
    local -A spec_seen=()
    for p in "${repo_specs[@]}"; do
        p_name="$p"
        p_ver=""
        case "$p" in
            *=*)
                p_name="${p%%=*}"
                p_ver="${p#*=}"
                if [ -z "$p_name" ] || [ -z "$p_ver" ]; then
                    log.error "$(apm_t "无效的版本写法: $p（应为 包名=版本）" "Invalid version specification: $p (expected name=version)")"
                    return 1
                fi
                ;;
        esac
        if [ -n "${spec_seen[$p_name]+x}" ] && [ "${spec_seen[$p_name]}" != "$p_ver" ]; then
            log.warn "$(printf "$(apm_t "同一个包指定了多个版本: %s（%s 与 %s），采用最后指定的 %s" "Multiple versions requested for %s (%s and %s); using the last one: %s")" \
                "$p_name" "${spec_seen[$p_name]:-未指定}" "${p_ver:-未指定}" "${p_ver:-仓库最新}")"
        fi
        spec_seen[$p_name]="$p_ver"
        spec_names+=("$p_name")
        spec_vers+=("$p_ver")
    done

    if [ ${#spec_names[@]} -gt 0 ]; then
        local expanded_out i
        expanded_out="$(apm_expand_pkg_patterns both "${spec_names[@]}")" || return 1
        while IFS= read -r p_name; do
            [ -n "$p_name" ] || continue
            # 找到该包对应的参数，以便沿用 pkg=version 的版本要求
            p_ver=""
            for i in "${!spec_names[@]}"; do
                # shellcheck disable=SC2053 # 右侧必须保留为 glob 模式
                [[ "$p_name" == ${spec_names[$i]} ]] || continue
                p_ver="${spec_vers[$i]}"
            done
            if [ -n "$p_ver" ]; then
                if ! apm_repo_has_pkg_version "$p_name" "$p_ver"; then
                    log.error "$(apm_t "仓库里没有 $p_name 的版本 $p_ver" "Version $p_ver of $p_name is not available in the repository")"
                    avail="$(apm_repo_versions "$p_name" | tr '\n' ' ')"
                    [ -n "$avail" ] &&
                        log.error "$(apm_t "可用版本: $avail" "Available versions: $avail")"
                    return 1
                fi
                _APM_PIN_VERSION[$p_name]="$p_ver"
            fi
            names+=("$p_name")
        done <<< "$expanded_out"
    fi

    # 本地 deb：先安装/升级（其依赖随后解析）
    local -a local_debs=()
    for p in "${packages[@]}"; do
        if [ -f "$p" ] && [ "${p##*.}" = "deb" ]; then
            local_debs+=("$p")
        fi
    done
    if [ ${#local_debs[@]} -gt 0 ]; then
        local deduped_out
        deduped_out="$(apm_dedupe_local_debs "${local_debs[@]}")" || return 1
        mapfile -t local_debs <<< "$deduped_out"
        local ordered_out
        ordered_out="$(apm_order_local_debs "${local_debs[@]}")" || return 1
        mapfile -t local_debs <<< "$ordered_out"
        # apt 的语义：本地 deb 显式指定时优先于同名仓库包，不能因为同时写了
        # `./foo.deb foo` 就报错；去掉同名仓库目标，保留本地 deb。
        local lname lrepo local_hit
        local -a remaining_names=()
        for lrepo in "${names[@]}"; do
            local_hit=0
            for p in "${local_debs[@]}"; do
                lname="$(apm_deb_control_field "$p" Package)"
                if [ "$lname" = "$lrepo" ]; then
                    local_hit=1
                    break
                fi
            done
            if [ "$local_hit" = "1" ]; then
                log.info "$(printf "$(apm_t "本地 deb 优先，忽略仓库同名包: %s" "Local deb takes precedence; ignoring repository package: %s")" "$lrepo")"
            else
                remaining_names+=("$lrepo")
            fi
        done
        names=("${remaining_names[@]}")
    fi

    if [ ${#local_debs[@]} -gt 0 ]; then
        local -a local_plan_replace=()
        local -A local_plan_seen=()
        local lp lpkg lver lconflicts lbreaks lreplaces lprovides lout lq
        for lp in "${local_debs[@]}"; do
            lpkg="$(apm_deb_control_field "$lp" Package)"
            lver="$(apm_deb_control_field "$lp" Version)"
            lconflicts="$(apm_deb_control_field "$lp" Conflicts)"
            lbreaks="$(apm_deb_control_field "$lp" Breaks)"
            lreplaces="$(apm_deb_control_field "$lp" Replaces)"
            lprovides="$(apm_deb_control_field "$lp" Provides)"
            lout="$(_apm_replacements_for_candidate "$lpkg" "$lconflicts" "$lbreaks" "$lreplaces" "$lprovides")" || return 1
            while IFS= read -r lq; do
                [ -n "$lq" ] || continue
                [ "${local_plan_seen[$lq]:-0}" = "1" ] && continue
                local_plan_seen[$lq]=1
                local_plan_replace+=("$lq")
            done <<< "$lout"
        done
        if [ ${#local_plan_replace[@]} -gt 0 ]; then
            printf '%s\n' "$(apm_t "将会移除以下被替换的软件包：" "The following packages will be REMOVED (replaced):")" >&2
            for lq in "${local_plan_replace[@]}"; do
                printf '  %s (%s)\n' "$lq" "$(apm_db_version "$lq")" >&2
            done
        fi
        if [ "$assume_yes" != "1" ]; then
            printf '%s\n' "$(apm_t "将会安装以下本地软件包：" "The following local packages will be installed:")" >&2
            for lp in "${local_debs[@]}"; do
                lpkg="$(apm_deb_control_field "$lp" Package)"
                lver="$(apm_deb_control_field "$lp" Version)"
                printf '  %s (%s)\n' "$lpkg" "$lver" >&2
            done
            _apm_install_confirm "${#local_debs[@]}" "$assume_yes" || return 1
        fi
        apm_batch_begin || return 1
        trap 'apm_batch_on_exit' EXIT
        for p in "${local_debs[@]}"; do
            local pkg deps predeps
            pkg="$(apm_deb_control_field "$p" Package)"
            [ -n "$pkg" ] || {
                log.error "$(apm_t "无法从 $p 读取包名" "Cannot read package name from $p")"
                return 1
            }
            predeps="$(apm_deb_control_field "$p" Pre-Depends)"
            deps="$(apm_deb_control_field "$p" Depends)"
            [ -z "$predeps" ] || apm_install_dep_string "$predeps" 1 || return 1
            apm_install_dep_string "$deps" 1 || return 1
            local mode="install"
            apm_db_installed "$pkg" && mode="upgrade"
            apm_install_deb "$p" "$pkg" "$auto" "$mode" "$force_outside" || return 1
        done
    fi

    if [ ${#names[@]} -gt 0 ]; then
        for p in "${names[@]}"; do
            if ! apm_db_installed "$p" && ! apm_repo_has_pkg "$p"; then
                log.error "$(apm_t "未知软件包: $p" "Unknown package: $p")"
                return 1
            fi
        done
        apm_resolve_targets "${names[@]}" || return 1

        # 先展示将要安装/升级/降级/重装的包，再询问确认
        local -a plan_new=() plan_up=() plan_down=() plan_re=()
        local -a plan_replace=()
        local -A plan_replace_seen=()
        local prp prver prconflicts prbreaks prreplaces prprovides prout prq
        for prp in "${_APM_RESOLVE_ORDER[@]}"; do
            # 推荐包阶段不做自动替换，也不应该因为推荐包改变安装计划
            [ "${_APM_RESOLVE_OPTIONAL[$prp]:-0}" = "1" ] && continue
            prver="$(_apm_target_version "$prp")"
            [ -n "$prver" ] || continue
            prconflicts="$(apm_repo_conflicts "$prp" "$prver")"
            prbreaks="$(apm_repo_breaks "$prp" "$prver")"
            prreplaces="$(apm_repo_replaces "$prp" "$prver")"
            prprovides="$(apm_repo_provides "$prp" "$prver")"
            prout="$(_apm_replacements_for_candidate "$prp" "$prconflicts" "$prbreaks" "$prreplaces" "$prprovides")" || return 1
            while IFS= read -r prq; do
                [ -n "$prq" ] || continue
                [ "${plan_replace_seen[$prq]:-0}" = "1" ] && continue
                plan_replace_seen[$prq]=1
                plan_replace+=("$prq")
            done <<< "$prout"
        done
        local p_inst p_repo p_cmp p_pinned
        for p in "${_APM_RESOLVE_ORDER[@]}"; do
            if apm_db_installed "$p"; then
                p_inst="$(apm_db_version "$p")"
                p_repo="$(_apm_target_version "$p")"
                [ -n "$p_repo" ] || continue
                if [ "${APM_REINSTALL:-0}" = "1" ]; then
                    plan_re+=("$p")
                    continue
                fi
                p_cmp="$(apm_vercmp "$p_inst" "$p_repo")"
                if [ "$p_cmp" = "0" ]; then
                    continue
                fi
                p_pinned="${_APM_PIN_VERSION[$p]:-}"
                if [ -n "$p_pinned" ]; then
                    if [ "$p_cmp" = "1" ]; then
                        plan_down+=("$p")
                    else
                        plan_up+=("$p")
                    fi
                    continue
                fi
                [ "$p_cmp" = "1" ] && continue
                plan_up+=("$p")
            else
                plan_new+=("$p")
            fi
        done
        local plan_total=$(( ${#plan_new[@]} + ${#plan_up[@]} + ${#plan_down[@]} + ${#plan_re[@]} ))
        if [ "$plan_total" -gt 0 ]; then
            if [ ${#plan_new[@]} -gt 0 ]; then
                printf '%s\n' "$(apm_t "将会安装以下新软件包：" "The following NEW packages will be installed:")" >&2
                for p in "${plan_new[@]}"; do
                    printf '  %s (%s)\n' "$p" "$(_apm_target_version "$p")" >&2
                done
            fi
            if [ ${#plan_up[@]} -gt 0 ]; then
                printf '%s\n' "$(apm_t "将会升级以下软件包：" "The following packages will be upgraded:")" >&2
                for p in "${plan_up[@]}"; do
                    printf '  %s (%s -> %s)\n' "$p" "$(apm_db_version "$p")" "$(_apm_target_version "$p")" >&2
                done
            fi
            if [ ${#plan_down[@]} -gt 0 ]; then
                printf '%s\n' "$(apm_t "将会降级以下软件包：" "The following packages will be DOWNGRADED:")" >&2
                for p in "${plan_down[@]}"; do
                    printf '  %s (%s -> %s)\n' "$p" "$(apm_db_version "$p")" "$(_apm_target_version "$p")" >&2
                done
            fi
            if [ ${#plan_re[@]} -gt 0 ]; then
                printf '%s\n' "$(apm_t "将会重新安装以下软件包：" "The following packages will be reinstalled:")" >&2
                for p in "${plan_re[@]}"; do
                    printf '  %s (%s)\n' "$p" "$(_apm_target_version "$p")" >&2
                done
            fi
            if [ ${#plan_replace[@]} -gt 0 ]; then
                printf '%s\n' "$(apm_t "将会移除以下被替换的软件包：" "The following packages will be REMOVED (replaced):")" >&2
                for p in "${plan_replace[@]}"; do
                    printf '  %s (%s)\n' "$p" "$(apm_db_version "$p")" >&2
                done
            fi
            printf "$(apm_t "共 %s 个软件包。\n" "%s package(s) will be installed.\n")" "$plan_total" >&2
            _apm_install_confirm "$plan_total" "$assume_yes" || return 1
        fi

        local -a hard_order=() optional_order=()
        for p in "${_APM_RESOLVE_ORDER[@]}"; do
            if [ "${_APM_RESOLVE_OPTIONAL[$p]:-0}" = "1" ]; then
                optional_order+=("$p")
            else
                hard_order+=("$p")
            fi
        done

        APM_FORCE_OUTSIDE="$force_outside"
        # 主计划（显式目标 + 硬依赖）先预取并安装；推荐包在独立阶段处理。
        local dl_count=0
        for p in "${hard_order[@]}"; do
            _apm_target_needs_fetch "$p" || continue
            dl_count=$((dl_count + 1))
        done
        APM_DL_TASK_TOTAL="$dl_count"
        [ "$APM_DL_TASK_TOTAL" -ge 1 ] 2>/dev/null || APM_DL_TASK_TOTAL=1
        if [ ${#hard_order[@]} -gt 0 ]; then
            apm_dl_plan_init "${hard_order[@]}"
        fi
        APM_DL_INDEX_PRESET=1
        APM_DL_TASK_INDEX=0

        local prefetch_rc=0
        if [ ${#hard_order[@]} -gt 0 ]; then
            _apm_prefetch_targets "${hard_order[@]}" || prefetch_rc=$?
        fi
        if [ "$prefetch_rc" -eq 130 ]; then
            log.warn "$(apm_t "安装已被中断" "Installation interrupted")"
            return 130
        fi
        if [ "$prefetch_rc" -ne 0 ]; then
            log.error "$(apm_t "下载失败，未安装任何软件包" "Download failed; no packages were installed")"
            return 1
        fi

        if [ -z "${APM_BATCH_DIR:-}" ]; then
            apm_batch_begin || return 1
            trap 'apm_batch_on_exit' EXIT
        fi
        APM_DL_TASK_INDEX=0
        for p in "${hard_order[@]}"; do
            local p_auto=1 p_rc=0
            APM_DL_TASK_INDEX=$((APM_DL_TASK_INDEX + 1))
            [ "${_APM_RESOLVE_EXPLICIT[$p]:-0}" = "1" ] && p_auto="$auto"
            apm_install_one_target "$p" "$p_auto"
            p_rc=$?
            if [ "$p_rc" -eq 130 ]; then
                log.warn "$(apm_t "安装已被中断" "Installation interrupted")"
                return 130
            fi
            [ "$p_rc" -ne 0 ] && any_failed=1
        done

        # 硬依赖（以及本地 deb）整批提交；推荐包失败不能回滚主安装。
        if [ -n "${APM_BATCH_DIR:-}" ]; then
            if [ "$any_failed" = "0" ]; then
                apm_batch_commit
            else
                apm_batch_rollback
            fi
            trap - EXIT
        fi
        [ "$any_failed" = "0" ] || return 1

        if [ ${#optional_order[@]} -gt 0 ]; then
            local odl_count=0 optional_rc=0 optional_failed=0
            for p in "${optional_order[@]}"; do
                _apm_target_needs_fetch "$p" || continue
                odl_count=$((odl_count + 1))
            done
            APM_DL_TASK_TOTAL="$odl_count"
            [ "$APM_DL_TASK_TOTAL" -ge 1 ] 2>/dev/null || APM_DL_TASK_TOTAL=1
            apm_dl_plan_init "${optional_order[@]}"
            APM_DL_INDEX_PRESET=1
            APM_DL_TASK_INDEX=0
            _apm_prefetch_targets "${optional_order[@]}" || optional_rc=$?
            if [ "$optional_rc" -eq 130 ]; then
                log.warn "$(apm_t "推荐包安装已被中断" "Recommended package installation was interrupted")"
                return 130
            fi
            if [ "$optional_rc" -ne 0 ]; then
                log.warn "$(apm_t "推荐包下载失败，跳过推荐安装；主安装已完成" "Recommended package download failed; skipping recommends; main installation is complete")"
            else
                apm_batch_begin || return 1
                trap 'apm_batch_on_exit' EXIT
                APM_INSTALL_OPTIONAL=1
                export APM_INSTALL_OPTIONAL
                APM_DL_TASK_INDEX=0
                for p in "${optional_order[@]}"; do
                    local o_auto=1 o_rc=0
                    APM_DL_TASK_INDEX=$((APM_DL_TASK_INDEX + 1))
                    [ "${_APM_RESOLVE_EXPLICIT[$p]:-0}" = "1" ] && o_auto="$auto"
                    apm_install_one_target "$p" "$o_auto"
                    o_rc=$?
                    if [ "$o_rc" -eq 130 ]; then
                        log.warn "$(apm_t "推荐包安装已被中断" "Recommended package installation was interrupted")"
                        return 130
                    fi
                    [ "$o_rc" -ne 0 ] && optional_failed=1
                done
                # 失败的推荐包自身事务已经回滚；保留其它成功的推荐包，主安装不受影响
                apm_batch_commit
                if [ "$optional_failed" != "0" ]; then
                    log.warn "$(apm_t "推荐包安装失败，已回滚失败的推荐包；主安装不受影响" "A recommended package failed and was rolled back; the main installation is unaffected")"
                fi
                unset APM_INSTALL_OPTIONAL
                trap - EXIT
            fi
        fi
    fi

    if [ -n "${APM_BATCH_DIR:-}" ]; then
        if [ "$any_failed" = "0" ]; then
            apm_batch_commit
        else
            apm_batch_rollback
        fi
        trap - EXIT
    fi
    [ "$any_failed" = "0" ] || return 1
    apm_base_versions_gc
    apm_run_triggers
    apm_cache_prune
    return 0
}

# ---------------------------------------------------------------------------
# 卸载
# ---------------------------------------------------------------------------
# 单个依赖替代项里的包名（去版本约束/架构）
_apm_dep_alt_name() {
    local n="$1"
    n="${n%%(*}"
    n="${n%%:*}"
    n="${n#"${n%%[![:space:]]*}"}"
    n="${n%"${n##*[![:space:]]}"}"
    printf '%s\n' "$n"
}

# 包 deps 是否真的依赖 target（考虑 | 替代项：其它替代项已安装则不算）
apm_pkg_depends_on() { # 依赖字符串 目标包名
    local deps="$1" target="$2" item alt parsed name op req target_provides q q_provides
    local needs_target satisfied_by_other
    [ -n "$deps" ] || return 1
    local -a items=() alts=()
    target_provides="$(apm_db_provides "$target")"
    IFS=',' read -ra items <<< "$deps"
    for item in "${items[@]}"; do
        needs_target=0
        satisfied_by_other=0
        IFS='|' read -ra alts <<< "$item"
        for alt in "${alts[@]}"; do
            parsed="$(_apm_rel_parse_item "$alt")" || continue
            IFS=$'\t' read -r name op req <<< "$parsed"
            [ -n "$name" ] || continue
            if [ "$name" = "$target" ] &&
               _apm_ver_satisfies "$(apm_db_version "$target")" "$op" "$req"; then
                needs_target=1
            elif [ -n "$target_provides" ] &&
                 _apm_provides_satisfies "$target_provides" "$name" "$op" "$req"; then
                needs_target=1
            fi
            # 其它已安装包（含其它 Provides 提供者）能满足这个替代项吗？
            if [ "$name" != "$target" ] && apm_db_installed "$name" &&
               _apm_ver_satisfies "$(apm_db_version "$name")" "$op" "$req"; then
                satisfied_by_other=1
            fi
            for q in $(apm_db_list); do
                [ "$q" = "$target" ] && continue
                q_provides="$(apm_db_provides "$q")"
                [ -n "$q_provides" ] || continue
                if _apm_provides_satisfies "$q_provides" "$name" "$op" "$req"; then
                    satisfied_by_other=1
                    break
                fi
            done
            if [ "$needs_target" = "1" ] && [ "$satisfied_by_other" = "1" ]; then
                break
            fi
        done
        [ "$needs_target" = "1" ] && [ "$satisfied_by_other" = "0" ] && return 0
    done
    return 1
}

# 依赖它的已安装包（精确处理 | 替代项）
apm_installed_rdepends() {
    local p="$1" d
    for d in $(apm_db_list); do
        [ "$d" = "$p" ] && continue
        apm_pkg_depends_on "$(apm_db_depends "$d")" "$p" && printf '%s\n' "$d"
    done
}

# 递归收集要卸载的包（包含依赖它们的已安装包）。
# 不能只对每个目标单独看反向依赖：D 依赖 B | C，同时卸载 B、C 时，
# 单独看 B 会认为 C 还在、单独看 C 会认为 B 还在，D 会漏掉。
# 这里以“移除集合”做不动点：只要某个包的依赖在当前移除集合下全部消失，
# 就把这个包也加入移除集合，直到不再变化。
apm_removal_closure() { # 包名...
    _apm_db_snapshot_build
    local -a requested=("$@")
    local -A emitted=()
    local p d changed
    _APM_REMOVAL_SET=()
    for p in "${requested[@]}"; do
        _APM_REMOVAL_SET[$p]=1
    done
    changed=1
    while [ "$changed" = "1" ]; do
        changed=0
        for d in $(apm_db_list); do
            [ "${_APM_REMOVAL_SET[$d]:-0}" = "1" ] && continue
            if _apm_pkg_needs_removal "$d"; then
                _APM_REMOVAL_SET[$d]=1
                changed=1
            fi
        done
    done
    for p in "${requested[@]}"; do
        [ "${emitted[$p]:-0}" = "1" ] && continue
        emitted[$p]=1
        printf '%s\n' "$p"
    done
    for d in $(apm_db_list); do
        [ "${_APM_REMOVAL_SET[$d]:-0}" = "1" ] || continue
        [ "${emitted[$d]:-0}" = "1" ] && continue
        emitted[$d]=1
        printf '%s\n' "$d"
    done
    _APM_REMOVAL_SET=()
    _apm_db_snapshot_clear
}

# 卸载顺序：被依赖者最后（依赖它的包先删）
apm_removal_order() { # 包名...
    _apm_db_snapshot_build
    local -a remaining=("$@") result=()
    local p q found dep
    local -a next=()
    while [ ${#remaining[@]} -gt 0 ]; do
        found=""
        for p in "${remaining[@]}"; do
            dep=0
            for q in "${remaining[@]}"; do
                [ "$q" = "$p" ] && continue
                if apm_pkg_depends_on "$(apm_db_depends "$q")" "$p"; then
                    dep=1
                    break
                fi
            done
            if [ "$dep" = "0" ]; then
                found="$p"
                break
            fi
        done
        if [ -z "$found" ]; then
            # 循环依赖兜底
            result+=("${remaining[@]}")
            break
        fi
        result+=("$found")
        next=()
        for p in "${remaining[@]}"; do
            [ "$p" = "$found" ] || next+=("$p")
        done
        remaining=("${next[@]}")
    done
    [ ${#result[@]} -gt 0 ] && printf '%s\n' "${result[@]}"
    _apm_db_snapshot_clear
}

# 清理没有数据库记录的包目录（安装失败留下的残留）
_apm_remove_leftover() { # 包名
    local pkg="$1" pkgdir h d f name legacy_link
    pkgdir="$(apm_pkg_root "$pkg")"
    log.warn "$(printf "$(apm_t "%s: 数据库里没有安装记录，但包目录还在（上次安装失败的残留），正在清理" "%s: no install record in the database, but a package directory exists (leftover from a failed install); cleaning up")" "$pkg")"
    if ! rm -rf -- "$pkgdir" 2>/dev/null; then
        log.error "$(printf "$(apm_t "%s: 无法删除残留目录 %s" "%s: cannot remove leftover directory %s")" "$pkg" "$pkgdir")"
        return 1
    fi
    rm -rf -- "$(apm_base_lease_root)/$pkg" 2>/dev/null || true
    # addons 登记文件名形如 50-<包名>，按名字清掉
    for d in "$APM_ROOT"/var/lib/apm/*/info_layer_addons.d; do
        [ -d "$d" ] || continue
        for f in "$d"/*; do
            [ -e "$f" ] || continue
            name="${f##*/}"
            name="${name#*-}"
            if [ "$name" = "$pkg" ]; then
                rm -f -- "$f" 2>/dev/null || true
            fi
        done
        rmdir -- "$d" 2>/dev/null || true
    done
    # 应用数据（与正常卸载保持一致）
    while IFS= read -r h; do
        [ -n "$h" ] || continue
        rm -rf -- "${h}/.apm/${pkg}" 2>/dev/null || true
    done < <(apm_home_dirs)
    legacy_link="${APM_ROOT}/var/lib/apm/apm/files/ace-env/var/lib/apm/${pkg}"
    [ -L "$legacy_link" ] && rm -f -- "$legacy_link" 2>/dev/null || true
    apm_db_remove "$pkg"
    log.info "$(printf "$(apm_t "%s: 残留已清理" "%s: leftovers cleaned up")" "$pkg")"
    return 0
}

apm_remove_pkg() { # 包名 [force]
    local pkg="$1" force="${2:-0}"
    local pkgdir oldver
    pkgdir="$(apm_pkg_root "$pkg")"
    if ! apm_db_installed "$pkg"; then
        # 没记录但目录还在：安装失败留下的垃圾，删掉它而不是报“未安装”
        if [ -d "$pkgdir" ] || [ -L "$pkgdir" ]; then
            _apm_remove_leftover "$pkg"
            return $?
        fi
        log.error "$(printf "$(apm_tk remove.not_installed "未安装: %s" "Not installed: %s")" "$pkg")"
        return 1
    fi

    local rdeps
    rdeps="$(apm_installed_rdepends "$pkg")"
    if [ -n "$rdeps" ] && [ "$force" != "1" ]; then
        log.error "$(printf "$(apm_tk remove.refuse "以下已安装的包依赖 %s，已拒绝卸载：" "The following installed packages depend on %s; refusing to remove:")" "$pkg")"
        printf '%s\n' "$rdeps" | sed 's/^/    /' >&2
        log.error "$(apm_tk remove.force_hint "可先卸载它们，或使用 --force 强制卸载" "Remove them first, or use --force to override")"
        return 1
    fi

    log.info "$(printf "$(apm_tk remove.removing "卸载 %s" "Removing %s")" "$pkg")"
    oldver="$(apm_db_version "$pkg")"
    if [ -n "${APM_BATCH_DIR:-}" ]; then
        _apm_batch_remove_pkg "$pkg" "remove"
        return $?
    fi

    # 绝大多数包的文件都在自己的包目录里，直接 rm -rf 即可；
    # 只有 --force-outside-paths / addons 等越界文件才需要逐个判断共享。
    local pkgdir f filesfile
    pkgdir="$(apm_pkg_root "$pkg")"
    local outside
    outside="$(mktemp "${TMPDIR:-/tmp}/apm-outside.XXXXXX")" || return 1
    filesfile="$(apm_db_pkg_dir "$pkg")/files.list"
    if [ -f "$filesfile" ]; then
        # 一次 awk 过滤出包目录之外的文件；不要逐行 shell read（管道读取会
        # 退化成逐字节系统调用，几十万文件的包会慢十几秒）。
        awk -v root="$APM_ROOT" -v pkgdir="$pkgdir" '
            $0 == "" { next }
            {
                f = root $0
                if (f == pkgdir || index(f, pkgdir "/") == 1) next
                print
            }' "$filesfile" > "$outside" || {
            rm -f -- "$outside"
            return 1
        }
    fi

    if [ -s "$outside" ]; then
        local other remove_list
        other="$(mktemp "${TMPDIR:-/tmp}/apm-other.XXXXXX")" || {
            rm -f -- "$outside"
            return 1
        }
        apm_db_other_files "$pkg" > "$other"
        # 一次 awk 建共享文件表，避免对每个文件 grep 整个 other 列表
        remove_list="$(mktemp "${TMPDIR:-/tmp}/apm-remove.XXXXXX")" || {
            rm -f -- "$outside" "$other"
            return 1
        }
        awk 'NR==FNR { seen[$0]=1; next } !($0 in seen)' "$other" "$outside" > "$remove_list"
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            rm -f -- "${APM_ROOT}${f}" 2>/dev/null || true
        done < "$remove_list"
        rm -f -- "$remove_list" "$other"
    fi
    rm -f -- "$outside"

    # 包目录里的未跟踪内容（base rootfs、应用运行期写入）整体删除
    rm -rf -- "$pkgdir"
    rm -rf -- "$(apm_base_lease_root)/$pkg" 2>/dev/null || true
    local legacy_link="${APM_ROOT}/var/lib/apm/apm/files/ace-env/var/lib/apm/${pkg}"
    [ -L "$legacy_link" ] && rm -f -- "$legacy_link" 2>/dev/null || true

    # addons 登记文件所在目录若为空则删除
    local d
    for d in "${APM_ROOT}"/var/lib/apm/*/info_layer_addons.d; do
        [ -d "$d" ] && rmdir -- "$d" 2>/dev/null || true
    done

    # 清理用户家目录里的应用数据（旧 postrm 的行为）
    local h
    while IFS= read -r h; do
        [ -n "$h" ] || continue
        rm -rf -- "${h}/.apm/${pkg}" 2>/dev/null || true
    done < <(apm_home_dirs)

    apm_db_remove "$pkg"
    apm_history_add remove "$pkg" "$oldver" "-"
    return 0
}

apm_cmd_remove() {
    local assume_yes=0 force=0
    local -a packages=()
    while [ $# -gt 0 ]; do
        case "$1" in
            -y | --yes) assume_yes=1 ;;
            --force) force=1 ;;
            --) shift; while [ $# -gt 0 ]; do packages+=("$1"); shift; done; break ;;
            -*) die "$(apm_t "$(apm_t "未知选项: $1" "Unknown option: $1")" "Unknown option: $1")" ;;
            *) packages+=("$1") ;;
        esac
        shift
    done
    [ ${#packages[@]} -gt 0 ] || die "$(apm_t "请指定要卸载的软件包" "Please specify package(s) to remove")"
    apm_require_root
    apm_lock || return 1
    apm_state_init
    apm_txn_recover

    # 包名支持通配符（匹配已安装的包，以及安装失败留下的残留目录）
    local p expanded_out
    expanded_out="$(apm_expand_pkg_patterns removable "${packages[@]}")" || return 1
    packages=()
    while IFS= read -r p; do
        [ -n "$p" ] && packages+=("$p")
    done <<< "$expanded_out"

    for p in "${packages[@]}"; do
        if ! apm_db_installed "$p" &&
           [ ! -e "$(apm_pkg_root "$p")" ] && [ ! -L "$(apm_pkg_root "$p")" ]; then
            log.error "$(apm_t "未安装: $p" "Not installed: $p")"
            return 1
        fi
    done

    # 计算依赖闭包和卸载顺序（依赖它的包先删）
    local -a plan=() order=()
    mapfile -t plan < <(apm_removal_closure "${packages[@]}")
    mapfile -t order < <(apm_removal_order "${plan[@]}")

    {
        printf '%s\n' "$(apm_tk remove.header "将会卸载以下软件包：" "The following packages will be REMOVED:")"
        for p in "${order[@]}"; do
            printf '  %s\n' "$p"
        done
        printf "$(apm_tk remove.count "共 %s 个软件包。" "%s package(s) will be removed.")\n" "${#order[@]}"
    } >&2

    if [ "$assume_yes" != "1" ] && [ "$force" != "1" ]; then
        printf '%s' "$(apm_tk remove.prompt "是否继续？[Y/n] " "Do you want to continue? [Y/n] ")" >&2
        local answer=""
        if ! IFS= read -r answer; then
            printf '\n' >&2
            log.info "$(apm_tk remove.aborted "已取消。" "Aborted.")"
            return 1
        fi
        case "$answer" in
            "" | y | Y | yes | YES | Yes) ;;
            *)
                log.info "$(apm_tk remove.aborted "已取消。" "Aborted.")"
                return 1
                ;;
        esac
    fi

    apm_batch_begin || return 1
    trap 'apm_batch_on_exit' EXIT
    local any_failed=0
    for p in "${order[@]}"; do
        # 顺序已由闭包保证，这里 force=1 避免循环依赖等边界情况再次拒绝
        apm_remove_pkg "$p" 1 || any_failed=1
    done
    if [ "$any_failed" = "0" ]; then
        apm_batch_commit
    else
        apm_batch_rollback
    fi
    trap - EXIT
    [ "$any_failed" = "0" ] || return 1
    apm_base_versions_gc
    apm_run_triggers remove
    return 0
}

# ---------------------------------------------------------------------------
# 无引用 base 回收
#
# base 包（files/ace-env）通常只有 app 在用；app 都卸掉之后 base rootfs 会
# 一直占着磁盘（几 GB），且手动安装的 base（Auto=0）不会被 autoremove 删除。
# 这里提供“无引用”检测：没有被任何已安装包的 Depends/info 引用、没有已安装
# addons 注册在它里面、也没有正在运行的 overlay 使用时，才算可回收。
# 普通 `apm autoremove` 只提示；显式 `autoremove --bases` 才删除。
# ---------------------------------------------------------------------------
_apm_base_in_use() { # 包名
    local pkg="$1" pkgdir rootfs version_dir gen
    pkgdir="$(apm_pkg_root "$pkg")"
    rootfs="$pkgdir/files/ace-env"
    if [ -d "$rootfs" ]; then
        gen="$(apm_base_current_gen "$pkg")"
        if [ "$(_apm_base_active_use_count "$pkg" "$rootfs" "$gen")" -gt 0 ] 2>/dev/null; then
            return 0
        fi
    fi
    for version_dir in "$pkgdir/files/ace-env-versions"/*; do
        [ -d "$version_dir" ] || continue
        gen="${version_dir##*/}"
        if [ "$(_apm_base_active_use_count "$pkg" "$version_dir" "$gen")" -gt 0 ] 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

apm_base_unused() {
    local d b p f name used
    [ -d "$APM_STATE_DIR" ] || return 0
    for d in "$APM_STATE_DIR"/*/files/ace-env; do
        [ -d "$d" ] || continue
        b="${d%/files/ace-env}"
        b="${b##*/}"
        apm_db_installed "$b" || continue
        [ "$(apm_db_held "$b")" = "1" ] && continue

        # 1. 有包依赖它（Depends 闭包）
        if [ -n "$(apm_installed_rdepends "$b" 2>/dev/null)" ]; then
            continue
        fi
        # 2. 有应用的 info 里引用了它（运行时的 base 层）
        used=0
        for p in $(apm_db_list); do
            [ "$p" = "$b" ] && continue
            if [ -f "$APM_STATE_DIR/$p/info" ] &&
               grep -Fxq -- "$b" "$APM_STATE_DIR/$p/info" 2>/dev/null; then
                used=1
                break
            fi
        done
        [ "$used" = "1" ] && continue
        # 3. 有已安装的 addons 注册在它里面
        if [ -d "$APM_STATE_DIR/$b/info_layer_addons.d" ]; then
            for f in "$APM_STATE_DIR/$b/info_layer_addons.d"/*; do
                [ -e "$f" ] || continue
                name="${f##*/}"
                name="${name#*-}"
                if apm_db_installed "$name"; then
                    used=1
                    break
                fi
            done
        fi
        [ "$used" = "1" ] && continue
        if [ -f "$APM_STATE_DIR/$b/info_layer_addons" ]; then
            while IFS= read -r name; do
                [ -n "$name" ] || continue
                if apm_db_installed "$name"; then
                    used=1
                    break
                fi
            done < "$APM_STATE_DIR/$b/info_layer_addons"
        fi
        [ "$used" = "1" ] && continue
        # 4. 有正在运行的 app 通过 overlay 使用它
        _apm_base_in_use "$b" && continue

        printf '%s\n' "$b"
    done
}

# 计算可自动卸载的包（auto 且不是任何手动包的依赖）
apm_autoremove_plan() {
    _apm_db_snapshot_build
    local -A keep=()
    local changed=1 p d dep q field
    for p in $(apm_db_list); do
        [ "$(apm_db_auto "$p")" = "0" ] && keep[$p]=1
    done
    while [ "$changed" = "1" ]; do
        changed=0
        for p in "${!keep[@]}"; do
            d="$(apm_db_pre_depends "$p"),$(apm_db_depends "$p")"
            while IFS= read -r dep; do
                [ -n "$dep" ] || continue
                if apm_db_installed "$dep" && [ "${keep[$dep]:-0}" = "0" ]; then
                    keep[$dep]=1
                    changed=1
                elif ! apm_db_installed "$dep"; then
                    # 虚拟依赖：保留所有已安装的 Provides 提供者（保守策略）
                    for q in $(apm_db_list); do
                        field="$(apm_db_provides "$q")"
                        [ -n "$field" ] || continue
                        if _apm_provides_satisfies "$field" "$dep" "" "" &&
                           [ "${keep[$q]:-0}" = "0" ]; then
                            keep[$q]=1
                            changed=1
                        fi
                    done
                fi
            done < <(apm_dep_names "$d")
        done
    done
    for p in $(apm_db_list); do
        [ "${keep[$p]:-0}" = "0" ] && printf '%s\n' "$p"
    done
    _apm_db_snapshot_clear
}

apm_cmd_autoremove() {
    local force=0 bases=0 assume_yes=0
    local -a packages=()
    while [ $# -gt 0 ]; do
        case "$1" in
            -y | --yes) assume_yes=1 ;;
            --bases) bases=1 ;;
            --force) force=1 ;;
            -*) die "$(apm_t "未知选项: $1" "Unknown option: $1")" ;;
            *) packages+=("$1") ;;
        esac
        shift
    done
    apm_require_root
    apm_lock || return 1
    apm_state_init
    apm_txn_recover
    apm_batch_begin || return 1
    trap 'apm_batch_on_exit' EXIT
    local any_failed=0 p expanded_out
    if [ ${#packages[@]} -gt 0 ]; then
        expanded_out="$(apm_expand_pkg_patterns installed "${packages[@]}")" || return 1
        packages=()
        while IFS= read -r p; do
            [ -n "$p" ] && packages+=("$p")
        done <<< "$expanded_out"
    fi
    for p in "${packages[@]}"; do
        apm_remove_pkg "$p" "$force" || any_failed=1
    done

    # 迭代删除，直到没有可删除的包（同时保证依赖它的包先被处理）
    local plan progress
    while : ; do
        plan="$(apm_autoremove_plan)"
        [ -n "$plan" ] || break
        progress=0
        for p in $plan; do
            if [ -z "$(apm_installed_rdepends "$p")" ] || [ "$force" = "1" ]; then
                if apm_remove_pkg "$p" "$force"; then
                    progress=1
                else
                    any_failed=1
                    break
                fi
            fi
        done
        [ "$any_failed" = "0" ] || break
        [ "$progress" = "1" ] || break
    done

    if [ "$any_failed" = "0" ]; then
        apm_batch_commit
    else
        apm_batch_rollback
    fi
    trap - EXIT
    [ "$any_failed" = "0" ] || return 1

    if [ "$bases" = "1" ]; then
        local -a base_plan=()
        mapfile -t base_plan < <(apm_base_unused)
        if [ ${#base_plan[@]} -eq 0 ]; then
            log.info "$(apm_t "没有可回收的 base 环境" "No unused base environments to reclaim")"
        else
            {
                printf '%s\n' "$(apm_t "以下 base 环境没有被任何已安装包使用，将会被回收：" "The following base environments are not used by any installed package and will be removed:")"
                for p in "${base_plan[@]}"; do
                    printf '  %s (%s)\n' "$p" "$(apm_db_disk_usage "$p")"
                done
            } >&2
            if [ "$assume_yes" != "1" ]; then
                printf '%s' "$(apm_t "是否继续？[Y/n] " "Do you want to continue? [Y/n] ")" >&2
                local answer=""
                if ! IFS= read -r answer; then
                    printf '\n' >&2
                    log.info "$(apm_t "已取消。" "Aborted.")"
                    return 1
                fi
                case "$answer" in
                    "" | y | Y | yes | YES | Yes) ;;
                    *)
                        log.info "$(apm_t "已取消。" "Aborted.")"
                        return 1
                        ;;
                esac
            fi
            apm_batch_begin || return 1
            trap 'apm_batch_on_exit' EXIT
            for p in "${base_plan[@]}"; do
                apm_remove_pkg "$p" "$force" || any_failed=1
            done
            if [ "$any_failed" = "0" ]; then
                apm_batch_commit
            else
                apm_batch_rollback
            fi
            trap - EXIT
            [ "$any_failed" = "0" ] || return 1
        fi
    else
        local unused_bases=""
        unused_bases="$(apm_base_unused)"
        if [ -n "$unused_bases" ]; then
            log.info "$(apm_t "以下 base 环境没有被任何已安装包使用（可用 sudo apm autoremove --bases 回收）：" "The following base environments are not used by any installed package (run sudo apm autoremove --bases to reclaim):")"
            printf '%s\n' "$unused_bases" | sed 's/^/    /' >&2
        fi
    fi

    apm_run_triggers
    [ "$any_failed" = "0" ] || return 1
    apm_base_versions_gc
    apm_cache_prune
    return 0
}

# ---------------------------------------------------------------------------
# 升级
# ---------------------------------------------------------------------------
apm_cmd_upgrade() {
    local -a only=()
    APM_INSTALL_RECOMMENDS="${APM_INSTALL_RECOMMENDS:-1}"
    while [ $# -gt 0 ]; do
        case "$1" in
            -y | --yes) ;;
            --no-install-recommends) APM_INSTALL_RECOMMENDS=0 ;;
            --install-recommends) APM_INSTALL_RECOMMENDS=1 ;;
            *) only+=("$1") ;;
        esac
        shift
    done
    apm_require_root
    apm_lock || return 1
    apm_state_init
    apm_txn_recover
    apm_repo_ensure

    local -a targets=()
    local p expanded_out
    if [ ${#only[@]} -gt 0 ]; then
        # 指定包名（可含通配符）时只在已安装的包里匹配
        expanded_out="$(apm_expand_pkg_patterns installed "${only[@]}")" || return 1
        while IFS= read -r p; do
            [ -n "$p" ] && targets+=("$p")
        done <<< "$expanded_out"
    else
        while IFS= read -r p; do
            [ -n "$p" ] || continue
            [ "$(apm_db_held "$p")" = "1" ] && {
                log.debug "$p 被 hold，跳过升级"
                continue
            }
            local cand
            cand="$(apm_repo_version "$p")"
            [ -n "$cand" ] || continue
            if [ "$(apm_db_version "$p")" = "unknown" ] ||
               [ "$(apm_vercmp "$(apm_db_version "$p")" "$cand")" = "-1" ]; then
                targets+=("$p")
            fi
        done < <(apm_db_list)
    fi

    [ ${#targets[@]} -gt 0 ] || {
        log.info "$(apm_tk install.no_upgrades "没有需要升级的软件包" "No packages need upgrading")"
        return 0
    }

    apm_resolve_targets "${targets[@]}" || return 1
    local -a hard_order=() optional_order=()
    local p
    for p in "${_APM_RESOLVE_ORDER[@]}"; do
        if [ "${_APM_RESOLVE_OPTIONAL[$p]:-0}" = "1" ]; then
            optional_order+=("$p")
        else
            hard_order+=("$p")
        fi
    done
    local any_failed=0
    # 进度条的任务总数只算真正要下载的包
    local dl_count=0
    for p in "${hard_order[@]}"; do
        _apm_target_needs_fetch "$p" || continue
        dl_count=$((dl_count + 1))
    done
    APM_DL_TASK_TOTAL="$dl_count"
    [ "$APM_DL_TASK_TOTAL" -ge 1 ] 2>/dev/null || APM_DL_TASK_TOTAL=1
    if [ ${#hard_order[@]} -gt 0 ]; then
        apm_dl_plan_init "${hard_order[@]}"
    fi
    APM_DL_INDEX_PRESET=1
    APM_DL_TASK_INDEX=0
    # 同安装：先把整批要升级的包下载完，再按依赖顺序升级
    local prefetch_rc=0
    if [ ${#hard_order[@]} -gt 0 ]; then
        _apm_prefetch_targets "${hard_order[@]}" || prefetch_rc=$?
    fi
    if [ "$prefetch_rc" -eq 130 ]; then
        log.warn "$(apm_t "升级已被中断" "Upgrade interrupted")"
        return 130
    fi
    if [ "$prefetch_rc" -ne 0 ]; then
        log.error "$(apm_t "下载失败，未升级任何软件包" "Download failed; no packages were upgraded")"
        return 1
    fi
    apm_batch_begin || return 1
    trap 'apm_batch_on_exit' EXIT
    APM_DL_TASK_INDEX=0
    for p in "${hard_order[@]}"; do
        local up_rc=0
        APM_DL_TASK_INDEX=$((APM_DL_TASK_INDEX + 1))
        apm_install_one_target "$p" 1
        up_rc=$?
        if [ "$up_rc" -eq 130 ]; then
            log.warn "$(apm_t "升级已被中断" "Upgrade interrupted")"
            return 130
        fi
        [ "$up_rc" -ne 0 ] && any_failed=1
    done
    if [ "$any_failed" = "0" ]; then
        apm_batch_commit
    else
        apm_batch_rollback
    fi
    trap - EXIT
    [ "$any_failed" = "0" ] || return 1

    if [ ${#optional_order[@]} -gt 0 ]; then
        local odl_count=0 optional_rc=0 optional_failed=0
        for p in "${optional_order[@]}"; do
            _apm_target_needs_fetch "$p" || continue
            odl_count=$((odl_count + 1))
        done
        APM_DL_TASK_TOTAL="$odl_count"
        [ "$APM_DL_TASK_TOTAL" -ge 1 ] 2>/dev/null || APM_DL_TASK_TOTAL=1
        apm_dl_plan_init "${optional_order[@]}"
        APM_DL_INDEX_PRESET=1
        APM_DL_TASK_INDEX=0
        _apm_prefetch_targets "${optional_order[@]}" || optional_rc=$?
        if [ "$optional_rc" -eq 130 ]; then
            log.warn "$(apm_t "推荐包升级已被中断" "Recommended package upgrade was interrupted")"
            return 130
        fi
        if [ "$optional_rc" -ne 0 ]; then
            log.warn "$(apm_t "推荐包下载失败，跳过推荐升级；主升级已完成" "Recommended package download failed; skipping recommends; main upgrade is complete")"
        else
            apm_batch_begin || return 1
            trap 'apm_batch_on_exit' EXIT
            APM_INSTALL_OPTIONAL=1
            export APM_INSTALL_OPTIONAL
            APM_DL_TASK_INDEX=0
            for p in "${optional_order[@]}"; do
                local o_rc=0
                APM_DL_TASK_INDEX=$((APM_DL_TASK_INDEX + 1))
                apm_install_one_target "$p" 1
                o_rc=$?
                if [ "$o_rc" -eq 130 ]; then
                    log.warn "$(apm_t "推荐包升级已被中断" "Recommended package upgrade was interrupted")"
                    return 130
                fi
                [ "$o_rc" -ne 0 ] && optional_failed=1
            done
            apm_batch_commit
            if [ "$optional_failed" != "0" ]; then
                log.warn "$(apm_t "推荐包升级失败，已回滚失败的推荐包；主升级不受影响" "A recommended package upgrade failed and was rolled back; the main upgrade is unaffected")"
            fi
            unset APM_INSTALL_OPTIONAL
            trap - EXIT
        fi
    fi
    apm_base_versions_gc
    apm_run_triggers
    apm_cache_prune
    return 0
}

# ---------------------------------------------------------------------------
# hold / unhold
# ---------------------------------------------------------------------------
apm_cmd_hold() {
    apm_require_root
    apm_lock || return 1
    apm_state_init
    local p any_failed=0 expanded_out
    expanded_out="$(apm_expand_pkg_patterns installed "$@")" || return 1
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        apm_db_installed "$p" || {
            log.error "$(printf "$(apm_tk remove.not_installed "未安装: %s" "Not installed: %s")" "$p")"
            any_failed=1
            continue
        }
        apm_db_set_flag "$p" Held 1 && log.info "$(apm_t "已锁定 $p" "Held $p")"
    done <<< "$expanded_out"
    return "$any_failed"
}

apm_cmd_unhold() {
    apm_require_root
    apm_lock || return 1
    apm_state_init
    local p any_failed=0 expanded_out
    expanded_out="$(apm_expand_pkg_patterns installed "$@")" || return 1
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        apm_db_installed "$p" || {
            log.error "$(printf "$(apm_tk remove.not_installed "未安装: %s" "Not installed: %s")" "$p")"
            any_failed=1
            continue
        }
        apm_db_set_flag "$p" Held 0 && log.info "$(apm_t "已解锁 $p" "Unheld $p")"
    done <<< "$expanded_out"
    return "$any_failed"
}

# ---------------------------------------------------------------------------
# 查询类命令
# ---------------------------------------------------------------------------
# 输出 list 查询的原始记录（| 分隔），供人类可读输出与 apm cli 共用：
#   name repository candidate_version installed_version architecture automatic held upgradable local
_apm_list_records() { # mode
    local mode="$1" repo have_index=0
    repo="$(apm_repo_dir_name)"
    [ -s "$APM_PACKAGES_FILE" ] && [ -r "$APM_PACKAGES_FILE" ] && have_index=1
    # 批量取版本/架构先载入索引快照（一次解析整个 Packages），避免每个包重扫。
    # 快照载入失败时保持未就绪，apm_repo_field 自动走逐包扫描。
    [ "$have_index" = "1" ] && _apm_repo_index_versions_load 2>/dev/null || true
    if [ "$have_index" = "0" ] && [ "$mode" != "installed" ] && [ "$mode" != "manual" ]; then
        log.warn "$(apm_t "本地还没有仓库索引，仅列出已安装的软件包（sudo apm update 可获取索引）" "No local repository index; listing installed packages only (run sudo apm update to fetch the index)")"
    fi

    local names name instv cand arch auto held upgradable local_only repo_field
    if [ "$mode" = "all" ] && [ "$have_index" = "1" ]; then
        names="$( { apm_repo_names; apm_db_list; } | sort -u )"
    else
        names="$(apm_db_list | sort -u)"
    fi

    while IFS= read -r name; do
        [ -n "$name" ] || continue
        instv=""
        auto="0"
        arch=""
        held="0"
        if apm_db_installed "$name"; then
            instv="$(apm_db_version "$name")"
            arch="$(apm_db_arch "$name")"
            auto="$(apm_db_auto "$name" 2>/dev/null || echo 0)"
            held="$(apm_db_held "$name" 2>/dev/null || echo 0)"
        fi
        cand=""
        if [ "$have_index" = "1" ]; then
            if [ "${_APM_IDX_SNAP_READY:-0}" = "1" ]; then
                # 快照已载入：直接查数组，避免每个包两次命令替换（fork）
                cand="${_APM_IDX_SNAP_VERSION[$name]:-}"
                [ -n "$arch" ] || arch="${_APM_IDX_SNAP_ARCH[$name]:-}"
            else
                cand="$(apm_repo_version "$name" 2>/dev/null)"
                [ -n "$arch" ] || arch="$(apm_repo_arch "$name" 2>/dev/null)"
            fi
        fi

        upgradable="0"
        if [ -n "$instv" ] && [ -n "$cand" ] && [ "$held" != "1" ] &&
            [ "$(apm_vercmp "$instv" "$cand")" = "-1" ]; then
            upgradable="1"
        fi
        local_only="0"
        [ -n "$instv" ] && [ -z "$cand" ] && local_only="1"
        repo_field=""
        [ -n "$cand" ] && repo_field="$repo"

        case "$mode" in
            installed | manual)
                [ -n "$instv" ] || continue
                [ "$mode" = "manual" ] && [ "$auto" = "1" ] && continue
                ;;
            upgradable)
                [ "$upgradable" = "1" ] || continue
                ;;
            all)
                [ -n "$instv" ] || [ -n "$cand" ] || continue
                ;;
        esac
        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$name" "$repo_field" "$cand" "$instv" "$arch" \
            "$auto" "$held" "$upgradable" "$local_only"
    done <<< "$names"
}

apm_cmd_list() {
    # 行为对齐 apt list：默认列出所有可用软件包（已安装的带状态标记）
    local mode="all"
    while [ $# -gt 0 ]; do
        case "$1" in
            --installed) mode="installed" ;;
            --upgradable) mode="upgradable" ;;
            --manual-installed) mode="manual" ;;
            --all | --all-versions | -a) mode="all" ;;
            -h | --help)
                log.info "$(apm_t "用法: apm list [--installed|--upgradable|--manual-installed|--all-versions]" "Usage: apm list [--installed|--upgradable|--manual-installed|--all-versions]")"
                return 0
                ;;
            *) die "$(apm_t "未知选项: $1" "Unknown option: $1")" ;;
        esac
        shift
    done

    local repo
    repo="$(apm_repo_dir_name)"
    # apt list 输出的第一行
    printf '%sListing...%s\n' "$APM_C_DIM" "$APM_C_RESET"

    local name repository cand instv arch auto held upgradable local_only
    while IFS='|' read -r name repository cand instv arch auto held upgradable local_only; do
        [ -n "$name" ] || continue
        case "$mode" in
            installed | manual)
                if [ -n "$cand" ]; then
                    printf '%s%s%s/%s%s%s,now %s%s%s %s %s[installed%s]%s\n' \
                        "$APM_C_PKG" "$name" "$APM_C_RESET" \
                        "$APM_C_REPO" "$repo" "$APM_C_RESET" \
                        "$APM_C_VER" "$instv" "$APM_C_RESET" "$arch" \
                        "$APM_C_OK" "$([ "$auto" = "1" ] && printf ',automatic')" "$APM_C_RESET"
                else
                    printf '%s%s%s%s/now%s %s%s%s %s %s[installed%s,local]%s\n' \
                        "$APM_C_PKG" "$name" "$APM_C_RESET" "$APM_C_DIM" "$APM_C_RESET" \
                        "$APM_C_VER" "$instv" "$APM_C_RESET" "$arch" \
                        "$APM_C_OK" "$([ "$auto" = "1" ] && printf ',automatic')" "$APM_C_RESET"
                fi
                ;;
            upgradable)
                printf '%s%s%s/%s%s%s %s%s%s %s %s[upgradable from: %s]%s\n' \
                    "$APM_C_PKG" "$name" "$APM_C_RESET" \
                    "$APM_C_REPO" "$repo" "$APM_C_RESET" \
                    "$APM_C_VER" "$cand" "$APM_C_RESET" "$arch" \
                    "$APM_C_WARN" "$instv" "$APM_C_RESET"
                ;;
            all)
                if [ -z "$instv" ]; then
                    printf '%s%s%s/%s%s%s %s%s%s %s\n' \
                        "$APM_C_PKG" "$name" "$APM_C_RESET" \
                        "$APM_C_REPO" "$repo" "$APM_C_RESET" \
                        "$APM_C_VER" "$cand" "$APM_C_RESET" "$arch"
                elif [ "$upgradable" = "1" ]; then
                    printf '%s%s%s/%s%s%s %s%s%s %s %s[upgradable from: %s]%s\n' \
                        "$APM_C_PKG" "$name" "$APM_C_RESET" \
                        "$APM_C_REPO" "$repo" "$APM_C_RESET" \
                        "$APM_C_VER" "$cand" "$APM_C_RESET" "$arch" \
                        "$APM_C_WARN" "$instv" "$APM_C_RESET"
                elif [ -n "$cand" ]; then
                    printf '%s%s%s/%s%s%s,now %s%s%s %s %s[installed%s]%s\n' \
                        "$APM_C_PKG" "$name" "$APM_C_RESET" \
                        "$APM_C_REPO" "$repo" "$APM_C_RESET" \
                        "$APM_C_VER" "$instv" "$APM_C_RESET" "$arch" \
                        "$APM_C_OK" "$([ "$auto" = "1" ] && printf ',automatic')" "$APM_C_RESET"
                else
                    printf '%s%s%s%s/now%s %s%s%s %s %s[installed%s,local]%s\n' \
                        "$APM_C_PKG" "$name" "$APM_C_RESET" "$APM_C_DIM" "$APM_C_RESET" \
                        "$APM_C_VER" "$instv" "$APM_C_RESET" "$arch" \
                        "$APM_C_OK" "$([ "$auto" = "1" ] && printf ',automatic')" "$APM_C_RESET"
                fi
                ;;
        esac
    done < <(_apm_list_records "$mode")
}

apm_cmd_search() {
    [ $# -gt 0 ] || die "$(apm_t "请给出搜索关键词" "Please provide search keywords")"
    local kw="$*" repo installed_names p
    repo="$(apm_repo_dir_name)"
    installed_names="$(apm_db_list 2>/dev/null || true)"

    local c_pkg="$APM_C_PKG" c_repo="$APM_C_REPO" c_ver="$APM_C_VER" \
        c_inst="$APM_C_OK" c_reset="$APM_C_RESET"

    # 一次 awk 扫描仓库索引并直接输出结果，避免“先输出完整 stanza、再解析一遍”
    if [ -s "$APM_PACKAGES_FILE" ] && [ -r "$APM_PACKAGES_FILE" ]; then
        awk -v kw="$kw" -v repo="$repo" -v installed="$installed_names" \
            -v c_pkg="$c_pkg" -v c_repo="$c_repo" -v c_ver="$c_ver" \
            -v c_inst="$c_inst" -v c_reset="$c_reset" '
            BEGIN {
                RS = ""; FS = "\n"; kw = tolower(kw)
                n = split(installed, names, "\n")
                for (i = 1; i <= n; i++) {
                    if (names[i] != "") is_installed[names[i]] = 1
                }
            }
            {
                if (index(tolower($0), kw) == 0) next
                name = ""; ver = ""; desc = ""; indesc = 0
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^Package: /) {
                        name = substr($i, 10)
                        indesc = 0
                    } else if ($i ~ /^Version: /) {
                        ver = substr($i, 10)
                        indesc = 0
                    } else if ($i ~ /^Description: /) {
                        desc = substr($i, 14)
                        indesc = 1
                    } else if (indesc && $i ~ /^[ \t]/) {
                        line = $i
                        sub(/^[ \t]+/, "", line)
                        desc = desc " " line
                    } else if (indesc) {
                        indesc = 0
                    }
                }
                if (name == "") next
                tag = ""
                if (name in is_installed) tag = " " c_inst "[installed]" c_reset
                printf "%s%s%s/%s%s%s %s%s%s%s\n", \
                    c_pkg, name, c_reset, c_repo, repo, c_reset, c_ver, ver, c_reset, tag
                if (desc != "") printf "  %s\n", desc
                printf "\n"
            }' "$APM_PACKAGES_FILE"
    fi

    # 只提示不在仓库里的已安装包；仓库里命中的上面已经带 [installed] 显示。
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        [ -n "$(apm_repo_version "$p" 2>/dev/null || true)" ] && continue
        printf '%s%s%s %s%s%s%s [installed]%s\n\n' \
            "$c_pkg" "$p" "$c_reset" "$c_ver" \
            "$(apm_db_version "$p" 2>/dev/null || true)" "$c_reset" \
            "$c_inst" "$c_reset"
    done < <(printf '%s\n' "$installed_names" | awk -v kw="$kw" '
        BEGIN { kw = tolower(kw) }
        index(tolower($0), kw) > 0 { print }
    ')
}

apm_cmd_show() {
    [ $# -gt 0 ] || die "$(apm_t "请指定软件包" "Please specify package(s)")"
    local p expanded_out
    expanded_out="$(apm_expand_pkg_patterns both "$@")" || return 1
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        local stanza line key val vc
        stanza="$(apm_repo_stanza "$p")"
        if [ -z "$stanza" ] && apm_db_installed "$p"; then
            stanza="$(cat "$(apm_db_pkg_dir "$p")/status")"
        elif [ -z "$stanza" ]; then
            log.error "$(apm_t "未知软件包: $p" "Unknown package: $p")"
            return 1
        fi
        while IFS= read -r line; do
            case "$line" in
                ' '* | '	'*)
                    printf '%s%s%s\n' "$APM_C_DIM" "$line" "$APM_C_RESET"
                    ;;
                *:*)
                    key="${line%%:*}"
                    val="${line#"$key:"}"
                    val="${val# }"
                    case "$key" in
                        Package) vc="$APM_C_PKG" ;;
                        Version) vc="$APM_C_VER" ;;
                        *) vc="" ;;
                    esac
                    printf '%s%s%s: %s%s%s\n' \
                        "$APM_C_KEY" "$key" "$APM_C_RESET" "$vc" "$val" "$APM_C_RESET"
                    ;;
                *)
                    printf '%s\n' "$line"
                    ;;
            esac
        done <<< "$stanza"
        if apm_db_installed "$p"; then
            printf '%sInstalled:%s %syes%s（%s%s%s，%s 个文件）\n\n' \
                "$APM_C_KEY" "$APM_C_RESET" "$APM_C_OK" "$APM_C_RESET" \
                "$APM_C_VER" "$(apm_db_version "$p")" "$APM_C_RESET" \
                "$(apm_db_files_count "$p")"
        else
            printf '%sInstalled:%s %sno%s\n\n' \
                "$APM_C_KEY" "$APM_C_RESET" "$APM_C_ERR" "$APM_C_RESET"
        fi
    done <<< "$expanded_out"
}

apm_cmd_policy() {
    [ $# -gt 0 ] || die "$(apm_t "请指定软件包" "Please specify package(s)")"
    local p expanded_out
    expanded_out="$(apm_expand_pkg_patterns both "$@")" || return 1
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        local inst cand
        inst="$(apm_db_version "$p" 2>/dev/null || true)"
        cand="$(apm_repo_version "$p")"
        printf '%s%s%s:\n' "$APM_C_PKG" "$p" "$APM_C_RESET"
        [ -n "$inst" ] && printf '  %s%s:%s %s%s%s\n' \
            "$APM_C_DIM" "$(apm_t "已安装" "Installed")" "$APM_C_RESET" \
            "$APM_C_VER" "$inst" "$APM_C_RESET"
        [ -n "$cand" ] && printf '  %s%s:%s   %s%s%s\n' \
            "$APM_C_DIM" "$(apm_t "候选" "Candidate")" "$APM_C_RESET" \
            "$APM_C_VER" "$cand" "$APM_C_RESET"
        if [ -z "$inst" ] && [ -z "$cand" ]; then
            printf '  %s%s%s\n' "$APM_C_DIM" "$(apm_t "未找到" "Not found")" "$APM_C_RESET"
        fi
    done <<< "$expanded_out"
}

apm_cmd_depends() {
    [ $# -gt 0 ] || die "$(apm_t "请指定软件包" "Please specify package(s)")"
    local p d expanded_out
    expanded_out="$(apm_expand_pkg_patterns both "$@")" || return 1
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        d="$(apm_repo_depends "$p")"
        printf '%s%s%s:\n' "$APM_C_PKG" "$p" "$APM_C_RESET"
        if [ -n "$d" ]; then
            printf '%s\n' "$d" | tr ',' '\n' | while IFS= read -r dep; do
                dep="${dep#"${dep%%[![:space:]]*}"}"
                dep="${dep%"${dep##*[![:space:]]}"}"
                [ -n "$dep" ] || continue
                printf '  %s\n' "$dep"
            done
        else
            printf '  %s%s%s\n' "$APM_C_DIM" \
                "$(apm_t "无依赖" "No dependencies")" "$APM_C_RESET"
        fi
    done <<< "$expanded_out"
}

apm_cmd_rdepends() {
    [ $# -gt 0 ] || die "$(apm_t "请指定软件包" "Please specify package(s)")"
    local p r expanded_out
    expanded_out="$(apm_expand_pkg_patterns both "$@")" || return 1
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        r="$(apm_repo_rdepends "$p")"
        printf '%s%s%s:\n' "$APM_C_PKG" "$p" "$APM_C_RESET"
        if [ -n "$r" ]; then
            printf '%s\n' "$r" | while IFS= read -r dep; do
                printf '  %s%s%s\n' "$APM_C_PKG" "$dep" "$APM_C_RESET"
            done
        else
            printf '  %s%s%s\n' "$APM_C_DIM" \
                "$(apm_t "没有软件包依赖它" "No packages depend on it")" "$APM_C_RESET"
        fi
    done <<< "$expanded_out"
}

apm_cmd_download() {
    local dir="." dry_run=0 print_uris=0
    local -a packages=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run | -s | --simulate) dry_run=1 ;;
            --print-uris | --print-uri) print_uris=1 ;;
            --directory=*) dir="${1#*=}" ;;
            --) shift; while [ $# -gt 0 ]; do packages+=("$1"); shift; done; break ;;
            -*) die "$(apm_t "未知选项: $1" "Unknown option: $1")" ;;
            *) packages+=("$1") ;;
        esac
        shift
    done
    [ ${#packages[@]} -gt 0 ] || die "$(apm_t "请指定软件包" "Please specify package(s)")"
    apm_repo_ensure || return 1

    # 包名支持通配符（只匹配仓库里的包）
    local expanded_out p dl_rc
    expanded_out="$(apm_expand_pkg_patterns repo "${packages[@]}")" || return 1
    packages=()
    while IFS= read -r p; do
        [ -n "$p" ] && packages+=("$p")
    done <<< "$expanded_out"

    APM_DL_TASK_TOTAL="${#packages[@]}"
    [ "$APM_DL_TASK_TOTAL" -ge 1 ] 2>/dev/null || APM_DL_TASK_TOTAL=1
    apm_dl_plan_init "${packages[@]}"
    APM_DL_INDEX_PRESET=1
    APM_DL_TASK_INDEX=0
    for p in "${packages[@]}"; do
        local fn dest url
        APM_DL_TASK_INDEX=$((APM_DL_TASK_INDEX + 1))
        fn="$(apm_repo_filename "$p")"
        [ -n "$fn" ] || {
            log.error "$(apm_t "仓库里没有 $p" "Package not found in repository: $p")"
            return 1
        }
        dest="$dir/$(basename "$fn")"
        url="$(apm_repo_pkg_url "$p")"
        if [ "$print_uris" = "1" ]; then
            printf "'%s' %s %s\n" "$url" "$dest" "$(apm_repo_size "$p")"
            continue
        fi
        if [ "$dry_run" = "1" ]; then
            log.info "$(apm_t "将下载 $p -> $dest" "Would download $p -> $dest")"
            continue
        fi
        if ! _apm_dl_progress_enabled; then
            log.info "$(apm_t "下载 $p -> $dest" "Downloading $p -> $dest")"
        fi
        apm_download_one "$url" "$dest" "$p" "$(apm_repo_size "$p")"
        dl_rc=$?
        [ "$dl_rc" -eq 0 ] || return "$dl_rc"
        apm_dl_plan_account "$dest"
    done
}

apm_cmd_check() {
    local p field deps hits label
    local missing=0 conflicts=0 recommends_missing=0
    local -a items=()
    _apm_db_snapshot_build
    for p in $(apm_db_list); do
        deps="$(apm_db_pre_depends "$p")"
        if [ -n "$deps" ] && ! _apm_deps_satisfied "$deps"; then
            log.error "$(printf "$(apm_t "%s: Pre-Depends 不满足: %s" "%s: Pre-Depends not satisfied: %s")" "$p" "$deps")"
            missing=1
        fi
        deps="$(apm_db_depends "$p")"
        if [ -n "$deps" ] && ! _apm_deps_satisfied "$deps"; then
            log.error "$(printf "$(apm_t "%s: 依赖不满足: %s" "%s: dependency not satisfied: %s")" "$p" "$deps")"
            missing=1
        fi
        for label in Conflicts Breaks; do
            if [ "$label" = "Conflicts" ]; then
                field="$(apm_db_conflicts "$p")"
            else
                field="$(apm_db_breaks "$p")"
            fi
            [ -n "$field" ] || continue
            hits="$(_apm_conflicts_with_installed "$p" "$field")"
            if [ -n "$hits" ]; then
                log.error "$(printf "$(apm_t "%s 声明了冲突（%s），但相关包已安装：" "%s declares a conflict (%s), but the package(s) are installed:")" "$p" "$label")"
                printf '%s\n' "$hits" | sed 's/^/    /' >&2
                conflicts=1
            fi
        done
        field="$(apm_db_recommends "$p")"
        if [ -n "$field" ]; then
            IFS=',' read -ra items <<< "$field"
            for deps in "${items[@]}"; do
                deps="${deps#"${deps%%[![:space:]]*}"}"
                deps="${deps%"${deps##*[![:space:]]}"}"
                [ -n "$deps" ] || continue
                if ! _apm_dep_item_satisfied "$deps"; then
                    log.warn "$(printf "$(apm_t "%s: 推荐包未安装: %s" "%s: recommended package not installed: %s")" "$p" "$deps")"
                    recommends_missing=1
                fi
            done
        fi
    done
    if [ "$missing" = "0" ] && [ "$conflicts" = "0" ]; then
        log.info "$(apm_t "依赖关系和冲突检查通过" "Dependency and conflict checks passed")"
    else
        log.error "$(apm_t "发现依赖或冲突问题，请先修复" "Dependency/conflict problems were found; fix them first")"
    fi
    [ "$recommends_missing" = "0" ] ||
        log.info "$(apm_t "缺少的推荐包不影响包完整性，但可能缺少可选功能" "Missing recommended packages do not affect package integrity, but optional features may be unavailable")"
    _apm_db_snapshot_clear
    [ "$missing" = "0" ] && [ "$conflicts" = "0" ]
}

apm_cmd_log() {
    local n=50 f
    if [ $# -gt 0 ]; then
        case "$1" in
            '' | *[!0-9]*) die "$(apm_t "用法: apm log [显示条数]" "Usage: apm log [number of entries]")" ;;
            *) n="$1" ;;
        esac
    fi
    f="$(apm_history_file)"
    if [ ! -s "$f" ]; then
        log.info "$(apm_t "暂无操作历史" "No operation history yet")"
        return 0
    fi
    tail -n "$n" -- "$f" | while IFS=$'\t' read -r ts action pkg old new; do
        local ac="$APM_C_KEY"
        case "$action" in
            install*) ac="$APM_C_OK" ;;
            upgrade*) ac="$APM_C_WARN" ;;
            remove* | purge* | autoremove*) ac="$APM_C_ERR" ;;
        esac
        printf '%s%s%s  %s%-10s%s %s%-30s%s %s%s%s -> %s%s%s\n' \
            "$APM_C_DIM" "$ts" "$APM_C_RESET" \
            "$ac" "$action" "$APM_C_RESET" \
            "$APM_C_PKG" "$pkg" "$APM_C_RESET" \
            "$APM_C_VER" "$old" "$APM_C_RESET" \
            "$APM_C_VER" "$new" "$APM_C_RESET"
    done
}

apm_cmd_clean() {
    apm_require_root
    apm_lock || return 1
    apm_state_init
    # 顺便处理被强杀/断电打断的安装事务
    apm_txn_recover
    local n=0 f
    if [ -d "$APM_CACHE_DIR" ]; then
        for f in "$APM_CACHE_DIR"/*.deb; do
            [ -e "$f" ] || continue
            rm -f -- "$f" && n=$((n + 1))
        done
    fi
    log.info "$(apm_t "已清理 $n 个缓存文件" "Cleaned $n cached file(s)")"
    apm_base_versions_gc
}

apm_cmd_gc() {
    apm_require_root
    apm_lock || return 1
    apm_state_init
    # gc 也会恢复被强杀/断电打断的事务，再回收旧 base 版本并用缓存上限清理缓存。
    apm_txn_recover
    apm_base_versions_gc
    apm_cache_prune
    return 0
}

# ---------------------------------------------------------------------------
# 触发动作：桌面集成 / 链接修复 / NVIDIA 配置
# （对应旧 apm 仓库包的 dpkg trigger）
# ---------------------------------------------------------------------------
apm_run_triggers() { # [remove]
    local mode="${1:-all}"
    declare -F apm_compat_legacy_paths >/dev/null 2>&1 && apm_compat_legacy_paths || true
    [ "$APM_NO_TRIGGERS" = "1" ] && return 0
    if [ -n "$APM_ROOT" ]; then
        log.debug "测试模式：跳过安装后集成动作"
        return 0
    fi

    if command -v amber-pm-dstore-patch >/dev/null 2>&1; then
        amber-pm-dstore-patch >/dev/null 2>&1 || log.warn "$(apm_t "amber-pm-dstore-patch 执行失败" "amber-pm-dstore-patch failed")"
    fi
    if command -v amber-pm-desktop-fix >/dev/null 2>&1; then
        APM_LOCK_FD="${APM_LOCK_FD:-}" amber-pm-desktop-fix >/dev/null 2>&1 ||
            log.warn "$(apm_t "amber-pm-desktop-fix 执行失败" "amber-pm-desktop-fix failed")"
    fi
    # 为所有带 rootfs 的包配置 NVIDIA 驱动
    local d
    for d in "$APM_STATE_DIR"/*/files/ace-env; do
        [ -d "$d" ] || continue
        if [ "$mode" != "remove" ] && command -v amber-pm-configure-nvidia >/dev/null 2>&1; then
            amber-pm-configure-nvidia "$d" >/dev/null 2>&1 || true
        fi
        if [ "$mode" != "remove" ] && command -v amber-pm-configure-maleoon910 >/dev/null 2>&1; then
            # 保持 stderr 可见：ABI 不兼容的 base 会跳过并告警
            amber-pm-configure-maleoon910 "$d" >/dev/null || true
        fi
    done
    return 0
}
