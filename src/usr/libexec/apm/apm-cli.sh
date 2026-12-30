#!/bin/bash
# =============================================================================
# apm-cli.sh —— apm cli 子命令（给外置 GUI/脚本使用）
#
# 该命名空间不放进默认 help 的命令列表；使用 `apm --help-cli` 查看接口。
# =============================================================================

apm_cli_help() {
    cat <<'EOF'
APM CLI interface (for GUI managers and scripts)

Usage:
  apm cli capabilities
  apm cli list [--installed|--upgradable|--manual-installed|--all] [--json]
  apm cli show <package>... [--json]
  apm cli search <keyword>... [--json]
  apm cli entries <package>... [--json]
  apm cli ps [--json]
  apm cli stop <instance|package|scope>... [--json]
  apm cli kill [-s SIGNAL] <instance|package|scope>... [--json]
  apm cli config show <package> [--json]
  apm cli config validate <package>
  apm cli config apply <package> <config.json|->
  apm cli config reset <package>
  apm cli config path <package>
  apm cli help

Commands print machine-readable JSON on stdout and never include terminal
colors. Errors and warnings go to stderr. `capabilities` reports
the interface schema/version and supported commands so callers can feature
detect newer APM versions. When the interface is unavailable, external
callers should fall back to the previous human-command parsing.

`ps`/`stop`/`kill` manage running instances through the systemd user
instance. They are unavailable when there is no usable systemd user instance
(no `/proc` fallback). `stop` and `kill` accept multiple targets; a package
name matches all running instances of that package. `kill` defaults to
SIGTERM, and `-s`/`--signal` selects another signal.

User config path:
  ${XDG_CONFIG_HOME:-$HOME/.config}/apm/packages/<package>/config.json

The user config is a runtime override only. It does not modify package
metadata in /var/lib/apm. It supports:

  schema
  env.set / env.unset
  mounts.add[{id,source,target,mode:"ro"|"rw"}] / mounts.remove / mounts.order
  layers.base{mode:"replace"|"add",packages}
  layers.addons{add,remove} / layers.extra / layers.remove / layers.order

`show` and `validate` print machine-readable JSON. `apply` validates and
atomically installs a config file. `reset` removes the per-package config.

Layer/mount IDs are stable identifiers shown by `show`; pass those IDs to
`order`/`remove`. Missing packages/layers are reported in `warnings` and skipped
when the package is started.

See docs/apm-cli-api.md for the full interface and composition rules.
EOF
}

_apm_cli_pkg_check() { # package
    local pkg="$1"
    [ -n "$pkg" ] || {
        log.error "$(apm_t "缺少包名" "Package name required")"
        return 1
    }
    case "$pkg" in
        */* | *$'\n'* | *$'\t'* | . | ..)
            log.error "$(apm_t "无效的包名" "Invalid package name")"
            return 1
            ;;
    esac
}

apm_cli_config_show() {
    local pkg="" json=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) json=1 ;;
            -*) log.error "$(apm_t "未知选项: $1" "Unknown option: $1")"; return 1 ;;
            *) [ -z "$pkg" ] && pkg="$1" || { log.error "$(apm_t "参数过多" "Too many arguments")"; return 1; } ;;
        esac
        shift
    done
    _apm_cli_pkg_check "$pkg" || return 1
    [ -d "$APM_STATE_DIR/$pkg" ] || {
        log.error "$(printf "$(apm_t "未安装: %s" "Not installed: %s")" "$pkg")"
        return 1
    }
    apm_runtime_build_all "$pkg" "" || return 1
    apm_runtime_print_json "$pkg"
}

apm_cli_config_validate() {
    local pkg="" cfg
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) ;;
            -*) log.error "$(apm_t "未知选项: $1" "Unknown option: $1")"; return 1 ;;
            *) [ -z "$pkg" ] && pkg="$1" || { log.error "$(apm_t "参数过多" "Too many arguments")"; return 1; } ;;
        esac
        shift
    done
    _apm_cli_pkg_check "$pkg" || return 1
    cfg="$(apm_user_config_file "$pkg")"
    if [ -f "$cfg" ] && ! apm_runtime_config_validate_file "$cfg"; then
        printf '{"valid":false,"errors":["invalid JSON or schema"],"warnings":[]}\n'
        return 1
    fi
    if [ -d "$APM_STATE_DIR/$pkg" ]; then
        apm_runtime_build_all "$pkg" "" || return 1
        printf '{"valid":true,"warnings":[' 
        local first=1 w
        for w in "${_APM_RT_WARNINGS[@]}"; do
            [ -n "$w" ] || continue
            [ "$first" = "1" ] || printf ','
            first=0
            jq -Rn --arg m "$w" '$m'
        done
        printf ']}\n'
    else
        printf '{"valid":true,"warnings":[]}\n'
    fi
    return 0
}

apm_cli_config_apply() {
    local pkg="" source="" cfg dir tmp
    [ $# -eq 2 ] || {
        log.error "$(apm_t "用法: apm cli config apply <包名> <config.json|->" "Usage: apm cli config apply <package> <config.json|->")"
        return 1
    }
    pkg="$1"; source="$2"
    _apm_cli_pkg_check "$pkg" || return 1
    dir="$(apm_user_config_dir "$pkg")"
    if ! mkdir -p -- "$dir" 2>/dev/null; then
        log.error "$(apm_t "无法创建配置目录" "Cannot create config directory")"; return 1
    fi
    chmod 0700 -- "$dir" 2>/dev/null || true
    cfg="$dir/config.json"
    tmp="$(mktemp "$dir/.config.json.XXXXXX")" || {
        log.error "$(apm_t "无法创建临时配置文件" "Cannot create temporary config file")"
        return 1
    }
    if [ "$source" = "-" ]; then
        cat > "$tmp" || { rm -f -- "$tmp"; return 1; }
    else
        [ -f "$source" ] || {
            rm -f -- "$tmp"
            log.error "$(printf "$(apm_t "配置文件不存在: %s" "Config file does not exist: %s")" "$source")"
            return 1
        }
        cp -- "$source" "$tmp" || { rm -f -- "$tmp"; return 1; }
    fi
    if ! apm_runtime_config_validate_file "$tmp"; then
        rm -f -- "$tmp"
        log.error "$(apm_t "配置无效（JSON 语法或字段不符合 schema）" "Invalid configuration (JSON syntax or schema mismatch)")"
        return 1
    fi
    if ! mv -f -- "$tmp" "$cfg"; then
        rm -f -- "$tmp"; log.error "$(apm_t "无法写入配置" "Cannot write configuration")"; return 1
    fi
    chmod 0600 -- "$cfg" 2>/dev/null || true
    jq -nc --arg path "$cfg" '{valid:true,applied:true,path:$path}'
}

apm_cli_config_reset() {
    local pkg="" cfg
    [ $# -eq 1 ] || {
        log.error "$(apm_t "用法: apm cli config reset <包名>" "Usage: apm cli config reset <package>")"
        return 1
    }
    pkg="$1"
    _apm_cli_pkg_check "$pkg" || return 1
    cfg="$(apm_user_config_file "$pkg")"
    rm -f -- "$cfg" 2>/dev/null || true
    rmdir -- "$(dirname -- "$cfg")" 2>/dev/null || true
    jq -nc --arg path "$cfg" '{valid:true,reset:true,path:$path}'
}

apm_cli_config_path() {
    local pkg=""
    [ $# -eq 1 ] || {
        log.error "$(apm_t "用法: apm cli config path <包名>" "Usage: apm cli config path <package>")"
        return 1
    }
    pkg="$1"
    _apm_cli_pkg_check "$pkg" || return 1
    apm_user_config_file "$pkg"
}

apm_cli_config() {
    local sub="${1:-}"
    [ -n "$sub" ] || { log.error "$(apm_t "缺少 config 子命令" "Missing config subcommand")"; return 1; }
    shift
    case "$sub" in
        show) apm_cli_config_show "$@" ;;
        validate) apm_cli_config_validate "$@" ;;
        apply) apm_cli_config_apply "$@" ;;
        reset) apm_cli_config_reset "$@" ;;
        path) apm_cli_config_path "$@" ;;
        *) log.error "$(printf "$(apm_t "未知 config 子命令: %s" "Unknown config subcommand: %s")" "$sub")"; return 1 ;;
    esac
}

apm_cli_capabilities() {
    jq -nc --arg version "$APM_VERSION" '{
        schema: 1,
        command: "capabilities",
        apm_version: $version,
        formats: ["json"],
        commands: ["capabilities", "list", "show", "search", "entries", "config", "ps", "stop", "kill"]
    }'
}

apm_cli_list() {
    local mode="all"
    while [ $# -gt 0 ]; do
        case "$1" in
            --installed) mode="installed" ;;
            --upgradable) mode="upgradable" ;;
            --manual-installed) mode="manual" ;;
            --all | --all-versions | -a) mode="all" ;;
            --json) ;;
            -h | --help)
                log.info "$(apm_t "用法: apm cli list [--installed|--upgradable|--manual-installed|--all] [--json]" "Usage: apm cli list [--installed|--upgradable|--manual-installed|--all] [--json]")"
                return 0
                ;;
            *) log.error "$(printf "$(apm_t "未知选项: %s" "Unknown option: %s")" "$1")"; return 1 ;;
        esac
        shift
    done

    _apm_list_records "$mode" | jq -R -s --arg mode "$mode" '
        split("\n")
        | map(select(length > 0) | split("|") | {
            name: .[0],
            repository: (if .[1] == "" then null else .[1] end),
            candidate_version: (if .[2] == "" then null else .[2] end),
            installed_version: (if .[3] == "" then null else .[3] end),
            architecture: (if .[4] == "" then null else .[4] end),
            installed: (.[3] != ""),
            automatic: (.[5] == "1"),
            held: (.[6] == "1"),
            upgradable: (.[7] == "1"),
            local: (.[8] == "1")
        })
        | {schema: 1, command: "list", mode: $mode, packages: .}'
}

apm_cli_show() {
    local -a packages=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) ;;
            -h | --help)
                log.info "$(apm_t "用法: apm cli show <包名>... [--json]" "Usage: apm cli show <package>... [--json]")"
                return 0
                ;;
            -*) log.error "$(printf "$(apm_t "未知选项: %s" "Unknown option: %s")" "$1")"; return 1 ;;
            *) packages+=("$1") ;;
        esac
        shift
    done
    [ ${#packages[@]} -gt 0 ] || {
        log.error "$(apm_t "请指定软件包" "Please specify package(s)")"
        return 1
    }

    local expanded_out
    expanded_out="$(apm_expand_pkg_patterns both "${packages[@]}")" || return 1

    local -a objects=()
    local p line key val cur stanza fields_json obj
    local -a jqargs=() order=()
    local -A fields=()
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        stanza="$(apm_repo_stanza "$p")"
        if [ -z "$stanza" ] && apm_db_installed "$p"; then
            stanza="$(cat "$(apm_db_pkg_dir "$p")/status")"
        elif [ -z "$stanza" ]; then
            log.error "$(printf "$(apm_t "未知软件包: %s" "Unknown package: %s")" "$p")"
            return 1
        fi

        jqargs=()
        order=()
        fields=()
        cur=""
        while IFS= read -r line; do
            case "$line" in
                ' '* | '	'*)
                    [ -n "$cur" ] || continue
                    val="${line#"${line%%[![:space:]]*}"}"
                    fields[$cur]="${fields[$cur]} $val"
                    ;;
                *:*)
                    key="${line%%:*}"
                    val="${line#"$key:"}"
                    val="${val# }"
                    if [ -z "${fields[$key]+x}" ]; then
                        order+=("$key")
                    fi
                    fields[$key]="$val"
                    cur="$key"
                    ;;
            esac
        done <<< "$stanza"
        for key in "${order[@]}"; do
            jqargs+=(--arg "$key" "${fields[$key]}")
        done
        fields_json="$(jq -nc "${jqargs[@]}" '$ARGS.named')" || return 1

        local installed=false instv="" cand="" files_count=0 repo_name=""
        if apm_db_installed "$p"; then
            installed=true
            instv="$(apm_db_version "$p" 2>/dev/null || true)"
            files_count="$(apm_db_files_count "$p" 2>/dev/null || echo 0)"
        fi
        cand="$(apm_repo_version "$p" 2>/dev/null || true)"
        [ -n "$cand" ] && repo_name="$(apm_repo_dir_name)"
        case "$files_count" in '' | *[!0-9]*) files_count=0 ;; esac

        local version="${instv:-$cand}"
        local architecture="${fields[Architecture]:-}"
        if [ -z "$architecture" ]; then
            architecture="$(apm_db_arch "$p" 2>/dev/null || true)"
        fi
        local description="${fields[Description]:-}"
        obj="$(jq -nc \
            --arg name "$p" \
            --argjson installed "$installed" \
            --arg installed_version "$instv" \
            --arg candidate_version "$cand" \
            --arg repository "$repo_name" \
            --arg version "$version" \
            --arg architecture "$architecture" \
            --arg description "$description" \
            --argjson files_count "$files_count" \
            --argjson fields "$fields_json" '{
                name: $name,
                installed: $installed,
                installed_version: (if $installed_version == "" then null else $installed_version end),
                candidate_version: (if $candidate_version == "" then null else $candidate_version end),
                repository: (if $repository == "" then null else $repository end),
                version: $version,
                architecture: $architecture,
                description: $description,
                files_count: $files_count,
                fields: $fields
            }')" || return 1
        objects+=("$obj")
    done <<< "$expanded_out"

    if [ ${#objects[@]} -gt 0 ]; then
        printf '%s\n' "${objects[@]}" | jq -s '{schema: 1, command: "show", packages: .}'
    else
        printf '{"schema":1,"command":"show","packages":[]}\n'
    fi
}

_apm_cli_search_records() { # keyword
    local kw="$1" repo installed_names p instv
    repo="$(apm_repo_dir_name)"
    installed_names="$(apm_db_list 2>/dev/null || true)"
    if [ -s "$APM_PACKAGES_FILE" ] && [ -r "$APM_PACKAGES_FILE" ]; then
        awk -v kw="$kw" -v repo="$repo" -v installed="$installed_names" '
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
                gsub(/[\t\r]/, " ", desc)
                printf "%s\t%s\t%s\t%s\t%s\t0\n", name, repo, ver, desc, \
                    (name in is_installed ? "1" : "0")
            }' "$APM_PACKAGES_FILE"
    fi

    # 只补充不在仓库里的本地已安装包；仓库命中的上面已经输出。
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        [ -n "$(apm_repo_version "$p" 2>/dev/null || true)" ] && continue
        instv="$(apm_db_version "$p" 2>/dev/null || true)"
        printf '%s\t\t%s\t\t1\t1\n' "$p" "$instv"
    done < <(printf '%s\n' "$installed_names" | awk -v kw="$kw" '
        BEGIN { kw = tolower(kw) }
        index(tolower($0), kw) > 0 { print }
    ')
}

apm_cli_search() {
    local -a words=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) ;;
            -h | --help)
                log.info "$(apm_t "用法: apm cli search <关键词>... [--json]" "Usage: apm cli search <keyword>... [--json]")"
                return 0
                ;;
            -*) log.error "$(printf "$(apm_t "未知选项: %s" "Unknown option: %s")" "$1")"; return 1 ;;
            *) words+=("$1") ;;
        esac
        shift
    done
    [ ${#words[@]} -gt 0 ] || {
        log.error "$(apm_t "请给出搜索关键词" "Please provide search keywords")"
        return 1
    }
    local kw="${words[*]}"
    _apm_cli_search_records "$kw" | jq -R -s --arg keyword "$kw" '
        split("\n")
        | map(select(length > 0) | split("\t") | {
            name: .[0],
            repository: (if .[1] == "" then null else .[1] end),
            version: .[2],
            description: .[3],
            installed: (.[4] == "1"),
            local: (.[5] == "1")
        })
        | {schema: 1, command: "search", keyword: $keyword, packages: .}'
}

_apm_cli_entries_one() { # package
    local pkg="$1"
    local apps_dir="$APM_STATE_DIR/$pkg/entries/applications"
    local icons_dir="$APM_STATE_DIR/$pkg/entries/icons"
    local bins_dir="$APM_STATE_DIR/$pkg/entries/bin"
    local applications_dir=false
    [ -d "$apps_dir" ] && applications_dir=true
    local -a app_objects=() icon_paths=() bin_paths=()
    local f desktop_id name icon exec no_display hidden obj
    if [ -d "$apps_dir" ]; then
        while IFS= read -r -d '' f; do
            desktop_id="$(basename -- "$f")"
            name="$(awk -F= '/^Name=/{sub(/^Name=/, ""); print; exit}' "$f" 2>/dev/null || true)"
            icon="$(awk -F= '/^Icon=/{sub(/^Icon=/, ""); print; exit}' "$f" 2>/dev/null || true)"
            exec="$(awk -F= '/^Exec=/{sub(/^Exec=/, ""); print; exit}' "$f" 2>/dev/null || true)"
            no_display=false
            hidden=false
            grep -qi '^NoDisplay=true' "$f" 2>/dev/null && no_display=true
            grep -qi '^Hidden=true' "$f" 2>/dev/null && hidden=true
            obj="$(jq -nc \
                --arg file "$f" \
                --arg desktop_id "$desktop_id" \
                --arg name "$name" \
                --arg icon "$icon" \
                --arg exec "$exec" \
                --argjson no_display "$no_display" \
                --argjson hidden "$hidden" '{
                    file: $file,
                    desktop_id: $desktop_id,
                    name: $name,
                    icon: $icon,
                    exec: $exec,
                    no_display: $no_display,
                    hidden: $hidden
                }')" || return 1
            app_objects+=("$obj")
        done < <(find "$apps_dir" -maxdepth 1 -type f -name '*.desktop' -print0 2>/dev/null | sort -z)
    fi
    if [ -d "$icons_dir" ]; then
        while IFS= read -r -d '' f; do
            icon_paths+=("$f")
        done < <(find "$icons_dir" -type f -print0 2>/dev/null | sort -z)
    fi
    if [ -d "$bins_dir" ]; then
        while IFS= read -r -d '' f; do
            bin_paths+=("$f")
        done < <(find "$bins_dir" -maxdepth 1 -type f -print0 2>/dev/null | sort -z)
    fi

    local apps_json icons_json bins_json
    if [ ${#app_objects[@]} -gt 0 ]; then
        apps_json="$(printf '%s\n' "${app_objects[@]}" | jq -s '.')"
    else
        apps_json='[]'
    fi
    if [ ${#icon_paths[@]} -gt 0 ]; then
        icons_json="$(printf '%s\n' "${icon_paths[@]}" | jq -R -s 'split("\n") | map(select(length > 0))')"
    else
        icons_json='[]'
    fi
    if [ ${#bin_paths[@]} -gt 0 ]; then
        bins_json="$(printf '%s\n' "${bin_paths[@]}" | jq -R -s 'split("\n") | map(select(length > 0))')"
    else
        bins_json='[]'
    fi
    jq -nc \
        --arg package "$pkg" \
        --argjson applications_dir "$applications_dir" \
        --argjson applications "$apps_json" \
        --argjson icons "$icons_json" \
        --argjson bins "$bins_json" '{
            package: $package,
            applications_dir: $applications_dir,
            applications: $applications,
            icons: $icons,
            bins: $bins
        }'
}

apm_cli_entries() {
    local -a packages=()
    local p
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) ;;
            -h | --help)
                log.info "$(apm_t "用法: apm cli entries <包名>... [--json]" "Usage: apm cli entries <package>... [--json]")"
                return 0
                ;;
            -*) log.error "$(printf "$(apm_t "未知选项: %s" "Unknown option: %s")" "$1")"; return 1 ;;
            *) packages+=("$1") ;;
        esac
        shift
    done
    [ ${#packages[@]} -gt 0 ] || {
        log.error "$(apm_t "请指定软件包" "Please specify package(s)")"
        return 1
    }
    for p in "${packages[@]}"; do
        _apm_cli_pkg_check "$p" || return 1
        [ -d "$APM_STATE_DIR/$p" ] || {
            log.error "$(printf "$(apm_t "未安装: %s" "Not installed: %s")" "$p")"
            return 1
        }
    done

    local -a objects=()
    local obj
    for p in "${packages[@]}"; do
        obj="$(_apm_cli_entries_one "$p")" || return 1
        objects+=("$obj")
    done
    printf '%s\n' "${objects[@]}" | jq -s '{
        schema: 1,
        command: "entries",
        packages: .
    }'
}

apm_cli_ps() {
    local arg
    for arg in "$@"; do
        case "$arg" in
            --json) ;;
            -h | --help)
                log.info "$(apm_t "用法: apm cli ps [--json]" "Usage: apm cli ps [--json]")"
                return 0
                ;;
            *)
                log.error "$(apm_t "用法: apm cli ps [--json]" "Usage: apm cli ps [--json]")"
                return 1
                ;;
        esac
    done
    _apm_lifecycle_require || return 1

    _apm_instance_records | jq -R -s --arg sep $'\x1f' '
        split("\n")
        | map(select(length > 0) | split($sep) | {
            id: .[0],
            package: .[1],
            scope: .[2],
            state: .[3],
            pid: (if .[4] == "-" then null else (.[4] | tonumber) end),
            pids: (if .[9] == "" then [] else (.[9] | split(",") | map(tonumber)) end),
            processes: (.[5] | tonumber),
            started: (if .[6] == "" then null else (.[6] | tonumber) end),
            started_at: (if .[7] == "-" then null else .[7] end),
            command: (if .[8] == "-" then null else .[8] end)
        })
        | {schema: 1, command: "ps", instances: .}
    '
}

apm_cli_stop() {
    local -a targets=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) ;;
            -h | --help)
                log.info "$(apm_t "用法: apm cli stop <实例ID|包名|scope>... [--json]" "Usage: apm cli stop <INSTANCE_ID|PACKAGE|SCOPE>... [--json]")"
                return 0
                ;;
            --)
                shift
                targets+=("$@")
                break
                ;;
            -*)
                log.error "$(apm_t "用法: apm cli stop <实例ID|包名|scope>... [--json]" "Usage: apm cli stop <INSTANCE_ID|PACKAGE|SCOPE>... [--json]")"
                return 1
                ;;
            *)
                targets+=("$1")
                ;;
        esac
        shift
    done
    if [ "${#targets[@]}" -eq 0 ]; then
        log.error "$(apm_t "用法: apm cli stop <实例ID|包名|scope>... [--json]" "Usage: apm cli stop <INSTANCE_ID|PACKAGE|SCOPE>... [--json]")"
        return 1
    fi

    _apm_lifecycle_require || return 1

    local dir files file id pkg scope ok rc=0 obj
    local -a results=()
    dir="$(_apm_instance_dir 2>/dev/null || true)"
    if [ -z "$dir" ] || [ ! -d "$dir" ]; then
        log.error "$(apm_t "找不到正在运行的 APM 实例" "No running APM instance found")"
        return 1
    fi
    files="$(_apm_instance_resolve_targets "$dir" "${targets[@]}")" || return 1

    while IFS= read -r file; do
        [ -n "$file" ] || continue
        id="$(_apm_instance_meta_get "$file" id)"
        pkg="$(_apm_instance_meta_get "$file" package)"
        scope="$(_apm_instance_meta_get "$file" scope)"
        ok=true
        if systemctl --user stop "$scope" >/dev/null; then
            if ! _apm_scope_active "$scope"; then
                rm -f -- "$file" 2>/dev/null || true
            fi
        else
            ok=false
            rc=1
        fi
        obj="$(jq -nc --arg id "$id" --arg package "$pkg" --arg scope "$scope" \
            --argjson success "$ok" \
            '{id: $id, package: $package, scope: $scope, success: $success}')" || return 1
        results+=("$obj")
    done <<< "$files"

    if [ ${#results[@]} -gt 0 ]; then
        printf '%s\n' "${results[@]}" | jq -s '{schema: 1, command: "stop", results: .}'
    else
        printf '{"schema":1,"command":"stop","results":[]}\n'
    fi
    return "$rc"
}

apm_cli_kill() {
    local signal="SIGTERM"
    local -a targets=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) ;;
            -h | --help)
                log.info "$(apm_t "用法: apm cli kill [-s 信号] <实例ID|包名|scope>... [--json]" "Usage: apm cli kill [-s SIGNAL] <INSTANCE_ID|PACKAGE|SCOPE>... [--json]")"
                return 0
                ;;
            -s | --signal)
                shift
                [ $# -gt 0 ] || {
                    log.error "$(apm_t "缺少信号名" "Signal name required")"
                    return 1
                }
                signal="$1"
                ;;
            --signal=*)
                signal="${1#--signal=}"
                ;;
            --)
                shift
                targets+=("$@")
                break
                ;;
            -9)
                signal="SIGKILL"
                ;;
            -[0-9]*)
                signal="${1#-}"
                ;;
            -*)
                log.error "$(apm_t "用法: apm cli kill [-s 信号] <实例ID|包名|scope>... [--json]" "Usage: apm cli kill [-s SIGNAL] <INSTANCE_ID|PACKAGE|SCOPE>... [--json]")"
                return 1
                ;;
            *)
                targets+=("$1")
                ;;
        esac
        shift
    done
    if [ "${#targets[@]}" -eq 0 ]; then
        log.error "$(apm_t "用法: apm cli kill [-s 信号] <实例ID|包名|scope>... [--json]" "Usage: apm cli kill [-s SIGNAL] <INSTANCE_ID|PACKAGE|SCOPE>... [--json]")"
        return 1
    fi
    case "$signal" in
        '' | *[!A-Za-z0-9+_-]*)
            log.error "$(apm_t "无效的信号名" "Invalid signal name")"
            return 1
            ;;
    esac

    _apm_lifecycle_require || return 1

    local dir files file id pkg scope ok rc=0 obj
    local -a results=()
    dir="$(_apm_instance_dir 2>/dev/null || true)"
    if [ -z "$dir" ] || [ ! -d "$dir" ]; then
        log.error "$(apm_t "找不到正在运行的 APM 实例" "No running APM instance found")"
        return 1
    fi
    files="$(_apm_instance_resolve_targets "$dir" "${targets[@]}")" || return 1

    while IFS= read -r file; do
        [ -n "$file" ] || continue
        id="$(_apm_instance_meta_get "$file" id)"
        pkg="$(_apm_instance_meta_get "$file" package)"
        scope="$(_apm_instance_meta_get "$file" scope)"
        ok=true
        if ! systemctl --user kill --kill-who=all --signal="$signal" "$scope" >/dev/null; then
            ok=false
            rc=1
        fi
        obj="$(jq -nc --arg id "$id" --arg package "$pkg" --arg scope "$scope" \
            --argjson success "$ok" \
            '{id: $id, package: $package, scope: $scope, success: $success}')" || return 1
        results+=("$obj")
    done <<< "$files"

    if [ ${#results[@]} -gt 0 ]; then
        printf '%s\n' "${results[@]}" | jq -s --arg signal "$signal" \
            '{schema: 1, command: "kill", signal: $signal, results: .}'
    else
        printf '{"schema":1,"command":"kill","signal":%s,"results":[]}\n' \
            "$(jq -Rn --arg signal "$signal" '$signal')"
    fi
    return "$rc"
}

apm_cli() {
    local sub="${1:-}"
    [ -n "$sub" ] || { apm_cli_help; return 1; }
    shift
    case "$sub" in
        capabilities) apm_cli_capabilities ;;
        list) apm_cli_list "$@" ;;
        show) apm_cli_show "$@" ;;
        search) apm_cli_search "$@" ;;
        entries) apm_cli_entries "$@" ;;
        ps) apm_cli_ps "$@" ;;
        stop) apm_cli_stop "$@" ;;
        kill) apm_cli_kill "$@" ;;
        config) apm_cli_config "$@" ;;
        help | --help | -h) apm_cli_help ;;
        *) log.error "$(printf "$(apm_t "未知 cli 子命令: %s" "Unknown cli subcommand: %s")" "$sub")"; return 1 ;;
    esac
}
