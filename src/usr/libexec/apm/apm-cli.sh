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
  apm cli config show <package> [--json]
  apm cli config validate <package>
  apm cli config apply <package> <config.json|->
  apm cli config reset <package>
  apm cli config path <package>
  apm cli help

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

apm_cli() {
    local sub="${1:-}"
    [ -n "$sub" ] || { apm_cli_help; return 1; }
    shift
    case "$sub" in
        config) apm_cli_config "$@" ;;
        help | --help | -h) apm_cli_help ;;
        *) log.error "$(printf "$(apm_t "未知 cli 子命令: %s" "Unknown cli subcommand: %s")" "$sub")"; return 1 ;;
    esac
}
