#!/bin/bash
# =============================================================================
# apm-runtime.sh —— 用户级运行时配置与运行计划
#
# 用户配置：${XDG_CONFIG_HOME:-$HOME/.config}/apm/packages/<包名>/config.json
# 配置只影响运行时；不改写 /var/lib/apm/<包名>/ 下的包元数据。
# =============================================================================

declare -ga _APM_RT_LAYER_KIND=()
declare -ga _APM_RT_LAYER_PKG=()
declare -ga _APM_RT_LAYER_PATH=()
declare -ga _APM_RT_LAYER_ID=()
declare -ga _APM_RT_LAYER_ENV=()
declare -ga _APM_RT_LAYER_ORIGIN=()
declare -ga _APM_RT_ADDON_SEEN=()
declare -ga _APM_RT_WARNINGS=()
declare -ga _APM_RT_ENV_KEYS=()
declare -ga _APM_RT_ENV_UNSET=()
declare -gA _APM_RT_ENV_MAP=()
declare -ga _APM_RT_MOUNT_ID=()
declare -ga _APM_RT_MOUNT_KIND=()
declare -ga _APM_RT_MOUNT_SOURCE=()
declare -ga _APM_RT_MOUNT_TARGET=()
declare -ga _APM_RT_MOUNT_MODE=()
declare -ga _APM_RT_MOUNT_ORIGIN=()
declare -ga _APM_RT_MOUNT_LOCKED=()
declare -ga _APM_RT_MOUNT_ACTIVE=()
declare -ga _APM_RT_MOUNT_REMOVABLE=()
_APM_RT_PKG=""
_APM_RT_CONFIG_FILE=""
_APM_RT_APP_ENV=""
_APM_RT_UPPER=""

apm_user_config_dir() { # 包名
    local base="${XDG_CONFIG_HOME:-$HOME/.config}/apm/packages"
    printf '%s/%s\n' "$base" "$1"
}

apm_user_config_file() { # 包名
    printf '%s/config.json\n' "$(apm_user_config_dir "$1")"
}

apm_user_config_path() { # 包名
    printf '%s\n' "$(apm_user_config_file "$1")"
}

apm_runtime_warn() {
    _APM_RT_WARNINGS+=("$*")
}

apm_runtime_log_warnings() {
    local w
    for w in "${_APM_RT_WARNINGS[@]}"; do
        [ -n "$w" ] && log.warn "$w"
    done
}

apm_runtime_reset() {
    _APM_RT_LAYER_KIND=()
    _APM_RT_LAYER_PKG=()
    _APM_RT_LAYER_PATH=()
    _APM_RT_LAYER_ID=()
    _APM_RT_LAYER_ENV=()
    _APM_RT_LAYER_ORIGIN=()
    _APM_RT_ADDON_SEEN=()
    _APM_RT_WARNINGS=()
    _APM_RT_ENV_KEYS=()
    _APM_RT_ENV_UNSET=()
    _APM_RT_ENV_MAP=()
    _APM_RT_MOUNT_ID=()
    _APM_RT_MOUNT_KIND=()
    _APM_RT_MOUNT_SOURCE=()
    _APM_RT_MOUNT_TARGET=()
    _APM_RT_MOUNT_MODE=()
    _APM_RT_MOUNT_ORIGIN=()
    _APM_RT_MOUNT_LOCKED=()
    _APM_RT_MOUNT_ACTIVE=()
    _APM_RT_MOUNT_REMOVABLE=()
    _APM_RT_APP_ENV=""
    _APM_RT_UPPER=""
}

apm_runtime_json_tool() {
    command -v jq >/dev/null 2>&1
}

apm_runtime_config_validate_file() { # 配置文件
    local file="$1"
    [ -f "$file" ] || return 0
    apm_runtime_json_tool || {
        log.error "$(apm_t "读取用户配置需要 jq" "Reading user configuration requires jq")"
        return 1
    }
    jq -e '
      def isstr: type == "string";
      def pkg: isstr and test("^[A-Za-z0-9][A-Za-z0-9+._-]*$");
      def envkey: isstr and test("^[A-Za-z_][A-Za-z0-9_]*$");
      def strarr: type == "array" and all(.[]; isstr);
      def pkgarr: type == "array" and all(.[]; pkg);
      def mountobj:
        type == "object" and
        ((.source | isstr)) and
        ((.target | isstr)) and
        ((.mode == "ro") or (.mode == "rw")) and
        ((.id == null) or (.id | isstr));
      try (
        (type == "object") and
        ((.schema // 1) == 1) and
        ((.env == null) or ((.env | type) == "object")) and
        ((.env == null) or (.env.set == null) or
          (((.env.set | type) == "object") and
           all((.env.set | keys[]); envkey) and
           all(.env.set[]; isstr))) and
        ((.env == null) or (.env.unset == null) or
          (((.env.unset | type) == "array") and all(.env.unset[]; envkey))) and
        ((.mounts == null) or ((.mounts | type) == "object")) and
        ((.mounts == null) or (.mounts.add == null) or
          (((.mounts.add | type) == "array") and all(.mounts.add[]; mountobj))) and
        ((.mounts == null) or (.mounts.remove == null) or
          (((.mounts.remove | type) == "array") and all(.mounts.remove[]; isstr))) and
        ((.mounts == null) or (.mounts.order == null) or
          (((.mounts.order | type) == "array") and all(.mounts.order[]; isstr))) and
        ((.layers == null) or ((.layers | type) == "object")) and
        ((.layers == null) or (.layers.base == null) or (
          ((.layers.base | type) == "object") and
          ((.layers.base.mode == null) or (.layers.base.mode == "replace") or (.layers.base.mode == "add")) and
          ((.layers.base.packages == null) or (.layers.base.packages | pkgarr))
        )) and
        ((.layers == null) or (.layers.addons == null) or (
          ((.layers.addons | type) == "object") and
          ((.layers.addons.add == null) or (.layers.addons.add | pkgarr)) and
          ((.layers.addons.remove == null) or (.layers.addons.remove | pkgarr))
        )) and
        ((.layers == null) or (.layers.extra == null) or ((.layers.extra | pkgarr))) and
        ((.layers == null) or (.layers.remove == null) or ((.layers.remove | strarr))) and
        ((.layers == null) or (.layers.order == null) or ((.layers.order | strarr)))
      ) catch false
    ' "$file" >/dev/null 2>&1
}

# 用户 config 中某个 jq 表达式的结果；没有配置文件时返回空。
_apm_rt_cfg() { # jq filter
    local filter="$1"
    [ -n "$_APM_RT_CONFIG_FILE" ] && [ -f "$_APM_RT_CONFIG_FILE" ] || return 0
    jq -r "$filter" "$_APM_RT_CONFIG_FILE"
}

_apm_rt_cfg_b64() { # jq filter，输出一行一个 base64 字符串，解成一行一个值
    local filter="$1" line value
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        value="$(printf '%s' "$line" | base64 -d 2>/dev/null)" || continue
        printf '%s\n' "$value"
    done < <(_apm_rt_cfg "$filter")
}

_apm_rt_layer_add() { # kind pkg origin [front=0]
    local kind="$1" pkg="$2" origin="${3:-package}" front="${4:-0}"
    local path envfile existing i
    path=""
    if [ -d "$APM_STATE_DIR/$pkg/files/ace-env" ]; then
        path="$APM_STATE_DIR/$pkg/files/ace-env"
    elif [ -d "$APM_STATE_DIR/$pkg/files/core" ]; then
        path="$APM_STATE_DIR/$pkg/files/core"
    fi
    if [ -z "$path" ]; then
        apm_runtime_warn "$(printf "$(apm_t "层不存在，已跳过: %s" "Layer not found; skipping: %s")" "$pkg")"
        return 1
    fi
    for existing in "${_APM_RT_LAYER_PATH[@]}"; do
        [ "$existing" = "$path" ] && return 0
    done
    envfile=""
    [ -f "$APM_STATE_DIR/$pkg/info_env" ] && envfile="$APM_STATE_DIR/$pkg/info_env"
    if [ "$front" = "1" ]; then
        _APM_RT_LAYER_KIND=("$kind" "${_APM_RT_LAYER_KIND[@]}")
        _APM_RT_LAYER_PKG=("$pkg" "${_APM_RT_LAYER_PKG[@]}")
        _APM_RT_LAYER_PATH=("$path" "${_APM_RT_LAYER_PATH[@]}")
        _APM_RT_LAYER_ID=("$kind:$pkg" "${_APM_RT_LAYER_ID[@]}")
        _APM_RT_LAYER_ENV=("$envfile" "${_APM_RT_LAYER_ENV[@]}")
        _APM_RT_LAYER_ORIGIN=("$origin" "${_APM_RT_LAYER_ORIGIN[@]}")
    else
        _APM_RT_LAYER_KIND+=("$kind")
        _APM_RT_LAYER_PKG+=("$pkg")
        _APM_RT_LAYER_PATH+=("$path")
        _APM_RT_LAYER_ID+=("$kind:$pkg")
        _APM_RT_LAYER_ENV+=("$envfile")
        _APM_RT_LAYER_ORIGIN+=("$origin")
    fi
    return 0
}

_apm_rt_resolve_addons() { # pkg origin
    local pkg="$1" origin="${2:-package}"
    local d f name addon seen
    for seen in "${_APM_RT_ADDON_SEEN[@]}"; do
        [ "$seen" = "$pkg" ] && return 0
    done
    _APM_RT_ADDON_SEEN+=("$pkg")
    if [ -d "$APM_STATE_DIR/$pkg/info_layer_addons.d" ]; then
        for f in "$APM_STATE_DIR/$pkg/info_layer_addons.d"/*; do
            [ -e "$f" ] || continue
            name="${f##*/}"
            name="${name#*-}"
            [ -n "$name" ] && _apm_rt_layer_add addon "$name" "$origin"
        done
    fi
    if [ -f "$APM_STATE_DIR/$pkg/info_layer_addons" ]; then
        while IFS= read -r addon; do
            [ -n "$addon" ] && _apm_rt_layer_add addon "$addon" "$origin"
        done < "$APM_STATE_DIR/$pkg/info_layer_addons"
    fi
}

# 把 root 的 info / addons 链加入层栈。add_root=1 时把 root 自己也作为 base 层
# （用于用户选择的 base）；app 自己通常只通过 info 引用 base，不把自己放进 lowerdir。
_apm_rt_add_base_chain() { # root add_root origin
    local root="$1" add_root="${2:-0}" origin="${3:-package}"
    local current_dir current_pkg first=1 info basedir next
    current_pkg="$root"
    current_dir="$APM_STATE_DIR/$root"
    [ -d "$current_dir" ] || {
        apm_runtime_warn "$(printf "$(apm_t "base/层包不存在，已跳过: %s" "Base/layer package missing; skipping: %s")" "$root")"
        return 0
    }
    if [ "$add_root" = "1" ]; then
        _apm_rt_resolve_addons "$current_pkg" "$origin"
        _apm_rt_layer_add base "$current_pkg" "$origin"
    fi
    while : ; do
        info="$current_dir/info"
        if [ ! -f "$info" ]; then
            _apm_rt_resolve_addons "$current_pkg" "$origin"
            _apm_rt_layer_add base "$current_pkg" "$origin"
            break
        fi
        first=0
        while IFS= read -r basedir; do
            [ -n "$basedir" ] || continue
            _apm_rt_resolve_addons "$basedir" "$origin"
            _apm_rt_layer_add base "$basedir" "$origin"
        done < "$info"
        next="$(tail -n 1 "$info" 2>/dev/null)"
        if [ -z "$next" ] || [ ! -d "$APM_STATE_DIR/$next" ]; then
            break
        fi
        current_pkg="$next"
        current_dir="$APM_STATE_DIR/$next"
    done
}

_apm_rt_filter_layers() { # mode(kind|id) value
    local mode="$1" value="$2"
    local i
    local -a kinds=() pkgs=() paths=() ids=() envs=() origins=()
    for i in "${!_APM_RT_LAYER_KIND[@]}"; do
        if { [ "$mode" = "kind" ] && [ "${_APM_RT_LAYER_KIND[$i]}" = "$value" ]; } ||
           { [ "$mode" = "id" ] && [ "${_APM_RT_LAYER_ID[$i]}" = "$value" ]; }; then
            continue
        fi
        kinds+=("${_APM_RT_LAYER_KIND[$i]}")
        pkgs+=("${_APM_RT_LAYER_PKG[$i]}")
        paths+=("${_APM_RT_LAYER_PATH[$i]}")
        ids+=("${_APM_RT_LAYER_ID[$i]}")
        envs+=("${_APM_RT_LAYER_ENV[$i]}")
        origins+=("${_APM_RT_LAYER_ORIGIN[$i]}")
    done
    _APM_RT_LAYER_KIND=("${kinds[@]}")
    _APM_RT_LAYER_PKG=("${pkgs[@]}")
    _APM_RT_LAYER_PATH=("${paths[@]}")
    _APM_RT_LAYER_ID=("${ids[@]}")
    _APM_RT_LAYER_ENV=("${envs[@]}")
    _APM_RT_LAYER_ORIGIN=("${origins[@]}")
}

_apm_rt_reorder_layers() { # id...
    local -a wanted=("$@")
    local -a kinds=() pkgs=() paths=() ids=() envs=() origins=()
    local -A used=()
    local i id
    for id in "${wanted[@]}"; do
        [ -n "$id" ] || continue
        [ "${used[$id]:-0}" = "1" ] && continue
        for i in "${!_APM_RT_LAYER_ID[@]}"; do
            if [ "${_APM_RT_LAYER_ID[$i]}" = "$id" ] && [ "${used[$id]:-0}" != "1" ]; then
                kinds+=("${_APM_RT_LAYER_KIND[$i]}")
                pkgs+=("${_APM_RT_LAYER_PKG[$i]}")
                paths+=("${_APM_RT_LAYER_PATH[$i]}")
                ids+=("${_APM_RT_LAYER_ID[$i]}")
                envs+=("${_APM_RT_LAYER_ENV[$i]}")
                origins+=("${_APM_RT_LAYER_ORIGIN[$i]}")
                used[$id]=1
                break
            fi
        done
    done
    for i in "${!_APM_RT_LAYER_ID[@]}"; do
        id="${_APM_RT_LAYER_ID[$i]}"
        [ "${used[$id]:-0}" = "1" ] && continue
        kinds+=("${_APM_RT_LAYER_KIND[$i]}")
        pkgs+=("${_APM_RT_LAYER_PKG[$i]}")
        paths+=("${_APM_RT_LAYER_PATH[$i]}")
        ids+=("${_APM_RT_LAYER_ID[$i]}")
        envs+=("${_APM_RT_LAYER_ENV[$i]}")
        origins+=("${_APM_RT_LAYER_ORIGIN[$i]}")
    done
    _APM_RT_LAYER_KIND=("${kinds[@]}")
    _APM_RT_LAYER_PKG=("${pkgs[@]}")
    _APM_RT_LAYER_PATH=("${paths[@]}")
    _APM_RT_LAYER_ID=("${ids[@]}")
    _APM_RT_LAYER_ENV=("${envs[@]}")
    _APM_RT_LAYER_ORIGIN=("${origins[@]}")
}

apm_runtime_build_layers() { # 包名
    local pkg="$1" cfg base_mode base_pkg addon extra id i base_defined=0 valid_base=0
    local -a base_packages=() addons_add=() addons_remove=() extras=() remove_ids=() order_ids=() override_pkgs=()
    apm_runtime_reset
    _APM_RT_PKG="$pkg"
    _APM_RT_CONFIG_FILE="$(apm_user_config_file "$pkg")"
    if [ -f "$_APM_RT_CONFIG_FILE" ] && ! apm_runtime_config_validate_file "$_APM_RT_CONFIG_FILE"; then
        log.error "$(printf "$(apm_t "用户配置无效: %s" "Invalid user configuration: %s")" "$_APM_RT_CONFIG_FILE")"
        return 1
    fi
    _apm_rt_add_base_chain "$pkg" 0 package
    if [ -f "$APM_STATE_DIR/$pkg/info_layer_override" ]; then
        while IFS= read -r id; do
            [ -n "$id" ] && override_pkgs+=("$id")
        done < "$APM_STATE_DIR/$pkg/info_layer_override"
        for ((i = ${#override_pkgs[@]} - 1; i >= 0; i--)); do
            _apm_rt_layer_add override "${override_pkgs[$i]}" package 1
        done
    fi
    if [ -d "$APM_STATE_DIR/$pkg/files/core" ]; then
        _APM_RT_UPPER="$APM_STATE_DIR/$pkg/files/core"
    else
        _APM_RT_UPPER=""
    fi
    if [ -f "$APM_STATE_DIR/$pkg/info" ] && [ -f "$APM_STATE_DIR/$pkg/info_env" ]; then
        _APM_RT_APP_ENV="$APM_STATE_DIR/$pkg/info_env"
    fi
    [ -n "$_APM_RT_CONFIG_FILE" ] && [ -f "$_APM_RT_CONFIG_FILE" ] || return 0

    base_mode="$(_apm_rt_cfg '.layers.base.mode // "replace"')"
    [ "$(_apm_rt_cfg 'if .layers.base == null then "0" else "1" end')" = "1" ] && base_defined=1
    while IFS= read -r base_pkg; do
        [ -n "$base_pkg" ] && base_packages+=("$base_pkg")
    done < <(_apm_rt_cfg '.layers.base.packages[]? // empty')
    for base_pkg in "${base_packages[@]}"; do
        [ -d "$APM_STATE_DIR/$base_pkg" ] && valid_base=$((valid_base + 1))
    done
    while IFS= read -r addon; do [ -n "$addon" ] && addons_add+=("$addon"); done < <(_apm_rt_cfg '.layers.addons.add[]? // empty')
    while IFS= read -r addon; do [ -n "$addon" ] && addons_remove+=("$addon"); done < <(_apm_rt_cfg '.layers.addons.remove[]? // empty')
    while IFS= read -r extra; do [ -n "$extra" ] && extras+=("$extra"); done < <(_apm_rt_cfg '.layers.extra[]? // empty')
    while IFS= read -r id; do [ -n "$id" ] && remove_ids+=("$id"); done < <(_apm_rt_cfg '.layers.remove[]? // empty')
    while IFS= read -r id; do [ -n "$id" ] && order_ids+=("$id"); done < <(_apm_rt_cfg '.layers.order[]? // empty')

    if [ "$base_mode" = "replace" ] && [ "$base_defined" = "1" ] && [ "$valid_base" -gt 0 ]; then
        _apm_rt_filter_layers kind base
        _apm_rt_filter_layers kind addon
    fi
    if [ "$base_mode" = "replace" ] && [ "$base_defined" = "1" ] && [ "$valid_base" = "0" ] &&
       [ "${#base_packages[@]}" -gt 0 ]; then
        apm_runtime_warn "$(apm_t "配置的 base 都不存在，已保留包默认 base" "Configured base packages are all missing; keeping the package default base")"
    fi
    if [ "$base_mode" = "replace" ] || [ "$base_mode" = "add" ]; then
        for base_pkg in "${base_packages[@]}"; do
            _apm_rt_add_base_chain "$base_pkg" 1 user
        done
    fi
    for addon in "${addons_remove[@]}"; do
        for i in "${!_APM_RT_LAYER_ID[@]}"; do
            if [ "${_APM_RT_LAYER_KIND[$i]}" = "addon" ] &&
               [ "${_APM_RT_LAYER_PKG[$i]}" = "$addon" ]; then
                id="${_APM_RT_LAYER_ID[$i]}"
                _apm_rt_filter_layers id "$id"
                break
            fi
        done
    done
    for addon in "${addons_add[@]}"; do
        _apm_rt_layer_add addon "$addon" user
    done
    for extra in "${extras[@]}"; do
        _apm_rt_layer_add extra "$extra" user
    done
    for id in "${remove_ids[@]}"; do
        _apm_rt_filter_layers id "$id"
    done
    if [ ${#order_ids[@]} -gt 0 ]; then
        _apm_rt_reorder_layers "${order_ids[@]}"
    fi
    return 0
}

_apm_rt_root_path() { # 绝对容器路径 -> 是否存在于 chroot 或任意层
    local rel="$1" layer
    if [ -n "${APM_RT_CHROOT:-}" ]; then
        [ -e "${APM_RT_CHROOT%/}$rel" ]
        return
    fi
    for layer in "${_APM_RT_LAYER_PATH[@]}"; do
        [ -e "${layer%/}$rel" ] && return 0
    done
    [ -n "${_APM_RT_UPPER:-}" ] && [ -e "${_APM_RT_UPPER%/}$rel" ] && return 0
    return 1
}

_apm_rt_env_set() { # key value
    local key="$1" value="$2" known=0 k
    [ -n "$key" ] || return 0
    for k in "${_APM_RT_ENV_KEYS[@]}"; do
        [ "$k" = "$key" ] && { known=1; break; }
    done
    [ "$known" = "1" ] || _APM_RT_ENV_KEYS+=("$key")
    _APM_RT_ENV_MAP[$key]="$value"
}

_apm_rt_env_reserved() { # key
    case "$1" in
        HOME | APM_PKG_NAME | IS_ACE_ENV | chrootEnvPath | APM_*) return 0 ;;
    esac
    return 1
}

_apm_rt_env_unset() { # key
    local key="$1" i
    local -a keys=()
    [ -n "$key" ] || return 0
    unset "_APM_RT_ENV_MAP[$key]"
    for i in "${_APM_RT_ENV_KEYS[@]}"; do
        [ "$i" = "$key" ] || keys+=("$i")
    done
    _APM_RT_ENV_KEYS=("${keys[@]}")
    for i in "${!_APM_RT_ENV_UNSET[@]}"; do
        [ "${_APM_RT_ENV_UNSET[$i]}" = "$key" ] && return 0
    done
    _APM_RT_ENV_UNSET+=("$key")
}

_apm_rt_apply_env_file() { # 文件
    local file="$1" line key val
    [ -f "$file" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] || continue
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || continue
        key="${line%%=*}"
        val="${line#*=}"
        val="${val#"${val%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"
        if [[ "$val" =~ ^\".*\"$ || "$val" =~ ^\'.*\'$ ]]; then
            val="${val:1:-1}"
        fi
        if _apm_rt_env_reserved "$key"; then
            apm_runtime_warn "$(printf "$(apm_t "保留环境变量不可覆盖，已跳过: %s" "Reserved environment variable cannot be overridden; skipping: %s")" "$key")"
            continue
        fi
        _apm_rt_env_set "$key" "$val"
    done < "$file"
}

_apm_rt_needs_host_pipewire() { # chroot 或空（预览）
    local root="${1:-}" d
    if [ -n "$root" ]; then
        [ -d "${root%/}/usr/share/pipewire" ] || return 1
        for d in "${root%/}"/usr/lib/*-linux-gnu/pipewire-0.3 \
                 "${root%/}"/usr/lib64/pipewire-0.3 \
                 "${root%/}"/usr/lib/pipewire-0.3; do
            [ -d "$d" ] && return 1
        done
        return 0
    fi
    _apm_rt_root_path /usr/share/pipewire || return 1
    for d in /usr/lib/*-linux-gnu/pipewire-0.3 /usr/lib64/pipewire-0.3 /usr/lib/pipewire-0.3; do
        _apm_rt_root_path "$d" && return 1
    done
    return 0
}

apm_runtime_build_env() { # chroot（可空，仅预览）
    local chroot_root="${1:-}" home uid i key value
    local -a layer_envs=()
    _APM_RT_ENV_KEYS=()
    _APM_RT_ENV_UNSET=()
    _APM_RT_ENV_MAP=()
    home="$(ace_home 2>/dev/null || printf '%s' "${HOME:-/root}")"
    uid="$(ace_runtime_uid 2>/dev/null || id -u)"
    _apm_rt_env_set FAKEROOTDONTTRYCHOWN 1
    _apm_rt_env_set PULSE_SERVER "/run/user/${uid}/pulse/native"
    if declare -F ace_container_path >/dev/null 2>&1; then
        _apm_rt_env_set PATH "$(ace_container_path)"
    else
        _apm_rt_env_set PATH "${PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
    fi
    _apm_rt_env_set IS_ACE_ENV 1
    _apm_rt_env_set GTK_USE_PORTAL 1
    _apm_rt_env_set XDG_DATA_DIRS "/amber-ce-tools/additional-data-dir-in-container:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
    _apm_rt_env_set XCURSOR_PATH "/host/usr/share/icons:/host/usr/share/cursors:/usr/share/icons:/usr/share/cursors:${XCURSOR_PATH:-}"
    if _apm_rt_needs_host_pipewire "$chroot_root"; then
        [ -f /usr/share/pipewire/client.conf ] && _apm_rt_env_set PIPEWIRE_CONFIG_DIR /host/usr/share/pipewire
        for d in /usr/lib/*-linux-gnu/pipewire-0.3 /usr/lib64/pipewire-0.3 /usr/lib/pipewire-0.3; do
            if [ -d "$d" ]; then
                _apm_rt_env_set PIPEWIRE_MODULE_DIR "/host$d"
                break
            fi
        done
        for d in /usr/lib/*-linux-gnu/spa-0.2 /usr/lib64/spa-0.2 /usr/lib/spa-0.2; do
            if [ -d "$d" ]; then
                _apm_rt_env_set SPA_PLUGIN_DIR "/host$d"
                break
            fi
        done
    fi
    for ((i = ${#_APM_RT_LAYER_ENV[@]} - 1; i >= 0; i--)); do
        layer_envs+=("${_APM_RT_LAYER_ENV[$i]}")
    done
    for i in "${layer_envs[@]}"; do
        [ -n "$i" ] && _apm_rt_apply_env_file "$i"
    done
    [ -n "$_APM_RT_APP_ENV" ] && _apm_rt_apply_env_file "$_APM_RT_APP_ENV"

    if [ -n "$_APM_RT_CONFIG_FILE" ] && [ -f "$_APM_RT_CONFIG_FILE" ]; then
        while IFS=$'\t' read -r key value; do
            [ -n "$key" ] || continue
            value="$(printf '%s' "$value" | base64 -d 2>/dev/null)" || continue
            if _apm_rt_env_reserved "$key"; then
                apm_runtime_warn "$(printf "$(apm_t "保留环境变量不可覆盖，已跳过: %s" "Reserved environment variable cannot be overridden; skipping: %s")" "$key")"
                continue
            fi
            _apm_rt_env_set "$key" "$value"
        done < <(jq -r '.env.set // {} | to_entries[] | [.key, (.value|@base64)] | @tsv' "$_APM_RT_CONFIG_FILE")
        while IFS= read -r key; do
            [ -n "$key" ] || continue
            if _apm_rt_env_reserved "$key"; then
                apm_runtime_warn "$(printf "$(apm_t "保留环境变量不可取消，已跳过: %s" "Reserved environment variable cannot be unset; skipping: %s")" "$key")"
                continue
            fi
            _apm_rt_env_unset "$key"
        done < <(jq -r '.env.unset[]? // empty' "$_APM_RT_CONFIG_FILE")
    fi
    return 0
}

apm_runtime_mount_add() { # id kind source target mode locked origin active removable
    local id="$1" kind="$2" source="$3" target="$4" mode="$5"
    local locked="${6:-0}" origin="${7:-runtime}" active="${8:-1}" removable="${9:-1}"
    _APM_RT_MOUNT_ID+=("$id")
    _APM_RT_MOUNT_KIND+=("$kind")
    _APM_RT_MOUNT_SOURCE+=("$source")
    _APM_RT_MOUNT_TARGET+=("$target")
    _APM_RT_MOUNT_MODE+=("$mode")
    _APM_RT_MOUNT_ORIGIN+=("$origin")
    _APM_RT_MOUNT_LOCKED+=("$locked")
    _APM_RT_MOUNT_ACTIVE+=("$active")
    _APM_RT_MOUNT_REMOVABLE+=("$removable")
}

_apm_rt_host_exists() { [ -e "$1" ]; }

apm_runtime_build_mounts() { # chroot（可空，仅预览）
    local chroot_root="${1:-}" home uid source active i id
    local -a sandbox_xdg=()
    local sandbox="${APM_USE_SANDBOX:-0}"
    home="$(ace_home 2>/dev/null || printf '%s' "${HOME:-/root}")"
    uid="$(ace_runtime_uid 2>/dev/null || id -u)"
    APM_RT_CHROOT="$chroot_root"
    _APM_RT_MOUNT_ID=()
    _APM_RT_MOUNT_KIND=()
    _APM_RT_MOUNT_SOURCE=()
    _APM_RT_MOUNT_TARGET=()
    _APM_RT_MOUNT_MODE=()
    _APM_RT_MOUNT_ORIGIN=()
    _APM_RT_MOUNT_LOCKED=()
    _APM_RT_MOUNT_ACTIVE=()
    _APM_RT_MOUNT_REMOVABLE=()
    source="$chroot_root"
    [ -n "$source" ] || source="<overlay>"
    apm_runtime_mount_add default:root dev-bind "$source" / rw 1 runtime 1 0
    active=1; [ -e /media ] || active=0
    apm_runtime_mount_add default:media dev-bind-try /media /media rw 0 runtime "$active" 1
    active=1; [ -e /mnt ] || active=0
    apm_runtime_mount_add default:mnt dev-bind-try /mnt /mnt rw 0 runtime "$active" 1
    active=1; [ -e /tmp ] || active=0
    apm_runtime_mount_add default:tmp dev-bind-try /tmp /tmp rw 0 runtime "$active" 1
    active=1; [ -e /data ] || active=0
    apm_runtime_mount_add default:data dev-bind-try /data /data rw 0 runtime "$active" 1
    apm_runtime_mount_add default:dev dev-bind /dev /dev rw 1 runtime 1 0
    apm_runtime_mount_add default:proc proc "" /proc rw 1 runtime 1 0
    apm_runtime_mount_add default:sys dev-bind /sys /sys rw 1 runtime 1 0
    apm_runtime_mount_add default:run dev-bind /run /run rw 1 runtime 1 0
    active=1; [ -e "/run/user/$uid/pulse" ] || active=0
    apm_runtime_mount_add default:pulse dev-bind-try "/run/user/$uid/pulse" "/run/user/$uid/pulse" rw 0 runtime "$active" 1
    apm_runtime_mount_add default:host dev-bind / /host rw 1 runtime 1 0
    active=1; [ -e /etc/resolv.conf ] || active=0
    apm_runtime_mount_add default:resolv_conf dev-bind-try /etc/resolv.conf /etc/resolv.conf rw 0 runtime "$active" 1
    active=1; [ -e /home ] || active=0
    apm_runtime_mount_add default:home dev-bind-try /home /home rw 0 runtime "$active" 1
    active=1; [ -e "$home/.apm/$_APM_RT_PKG/.deepinwine" ] || active=0
    apm_runtime_mount_add default:deepinwine dev-bind-try "$home/.apm/$_APM_RT_PKG/.deepinwine" "$home/.deepinwine" rw 0 runtime "$active" 1
    for id in icons fonts themes; do
        case "$id" in
            icons) source="/usr/share/icons"; target="/usr/local/share/icons" ;;
            fonts) source="/usr/share/fonts"; target="/usr/local/share/fonts" ;;
            themes) source="/usr/share/themes"; target="/usr/share/themes" ;;
        esac
        active=0
        _apm_rt_root_path "$target" && active=1
        apm_runtime_mount_add "default:$id" dev-bind-try "$source" "$target" rw 0 runtime "$active" 1
    done
    if [ "$sandbox" = "1" ]; then
        apm_runtime_mount_add sandbox:home dev-bind-try "$home/.apm/$_APM_RT_PKG/" "$home/" rw 1 runtime 1 0
        while IFS= read -r source; do
            [ -n "$source" ] || continue
            id="sandbox:$(basename -- "$source" | tr '[:upper:]' '[:lower:]')"
            [ -e "$source" ] || continue
            sandbox_xdg+=("$id|$source")
        done < <(for name in DESKTOP DOCUMENTS PICTURES DOWNLOAD VIDEOS MUSIC; do xdg-user-dir "$name" 2>/dev/null; done)
        for id in "${sandbox_xdg[@]}"; do
            apm_runtime_mount_add "${id%%|*}" dev-bind-try "${id#*|}" "${id#*|}" rw 0 runtime 1 1
        done
    fi
    _apm_rt_apply_user_mounts
}

_apm_rt_apply_user_mounts() {
    local cfg="$_APM_RT_CONFIG_FILE" id source target mode i found counter=0
    local -a ids=() sources=() targets=() modes=() removes=() orders=()
    [ -n "$cfg" ] && [ -f "$cfg" ] || return 0
    while IFS=$'\t' read -r id source target mode; do
        [ -n "$source" ] || continue
        id="$(printf '%s' "$id" | base64 -d 2>/dev/null)"
        source="$(printf '%s' "$source" | base64 -d 2>/dev/null)"
        target="$(printf '%s' "$target" | base64 -d 2>/dev/null)"
        [ -n "$id" ] || { id="user:$counter"; counter=$((counter + 1)); }
        ids+=("$id"); sources+=("$source"); targets+=("$target"); modes+=("$mode")
    done < <(jq -r '.mounts.add[]? | [((.id // "")|@base64), (.source|@base64), (.target|@base64), .mode] | @tsv' "$cfg")
    while IFS= read -r id; do [ -n "$id" ] && removes+=("$id"); done < <(jq -r '.mounts.remove[]? // empty' "$cfg")
    while IFS= read -r id; do [ -n "$id" ] && orders+=("$id"); done < <(jq -r '.mounts.order[]? // empty' "$cfg")
    local j
    for i in "${!ids[@]}"; do
        id="${ids[$i]}"; source="${sources[$i]}"; target="${targets[$i]}"; mode="${modes[$i]}"
        case "$id" in
            */* | "") apm_runtime_warn "$(apm_t "无效的挂载 ID，已跳过" "Invalid mount ID; skipping")"; continue ;;
        esac
        found=0
        for j in "${!_APM_RT_MOUNT_ID[@]}"; do
            [ "${_APM_RT_MOUNT_ID[$j]}" = "$id" ] && { found=1; break; }
        done
        if [ "$found" = "1" ]; then
            apm_runtime_warn "$(printf "$(apm_t "重复的挂载 ID，已跳过: %s" "Duplicate mount ID; skipping: %s")" "$id")"
            continue
        fi
        case "$source" in /*) ;; *) apm_runtime_warn "$(apm_t "挂载源必须是绝对路径，已跳过" "Mount source must be absolute; skipping")"; continue ;; esac
        case "$target" in /*) ;; *) apm_runtime_warn "$(apm_t "挂载目标必须是绝对路径，已跳过" "Mount target must be absolute; skipping")"; continue ;; esac
        case "/$source/$target/" in */../*) apm_runtime_warn "$(apm_t "挂载路径不能包含 ..，已跳过" "Mount path must not contain ..; skipping")"; continue ;; esac
        case "$target" in /|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/run|/run/*|/host|/host/*)
            apm_runtime_warn "$(printf "$(apm_t "不能覆盖受保护的挂载目标: %s" "Protected mount target cannot be overridden: %s")" "$target")"
            continue ;;
        esac
        [ -e "$source" ] || {
            apm_runtime_warn "$(printf "$(apm_t "挂载源不存在，已跳过: %s" "Mount source missing; skipping: %s")" "$source")"
            continue
        }
        if [ "$mode" = "rw" ]; then
            apm_runtime_mount_add "$id" bind "$source" "$target" rw 0 user 1 1
        else
            apm_runtime_mount_add "$id" ro-bind "$source" "$target" ro 0 user 1 1
        fi
    done
    local -a valid_removes=()
    for id in "${removes[@]}"; do
        for j in "${!_APM_RT_MOUNT_ID[@]}"; do
            [ "${_APM_RT_MOUNT_ID[$j]}" = "$id" ] || continue
            if [ "${_APM_RT_MOUNT_LOCKED[$j]}" = "1" ]; then
                apm_runtime_warn "$(printf "$(apm_t "受保护的挂载不能移除: %s" "Protected mount cannot be removed: %s")" "$id")"
                break
            fi
            valid_removes+=("$id")
            break
        done
    done
    _apm_rt_rebuild_mounts_without "${valid_removes[@]}" -- "${orders[@]}"
}

_apm_rt_rebuild_mounts_without() { # remove IDs... -- order IDs...
    local -a removes=() orders=()
    local i id seen_order=0
    for i in "$@"; do
        if [ "$i" = "--" ]; then seen_order=1; continue; fi
        if [ "$seen_order" = "1" ]; then orders+=("$i"); else removes+=("$i"); fi
    done
    local -A remove_set=() order_set=()
    for id in "${removes[@]}"; do remove_set[$id]=1; done
    for id in "${orders[@]}"; do order_set[$id]=1; done
    local -a ids=() kinds=() sources=() targets=() modes=() origins=() locked=() active=() removable=()
    local -a unlocked_order=()
    for i in "${!_APM_RT_MOUNT_ID[@]}"; do
        id="${_APM_RT_MOUNT_ID[$i]}"
        [ "${remove_set[$id]:-0}" = "1" ] && continue
        ids+=("$id"); kinds+=("${_APM_RT_MOUNT_KIND[$i]}"); sources+=("${_APM_RT_MOUNT_SOURCE[$i]}")
        targets+=("${_APM_RT_MOUNT_TARGET[$i]}"); modes+=("${_APM_RT_MOUNT_MODE[$i]}")
        origins+=("${_APM_RT_MOUNT_ORIGIN[$i]}"); locked+=("${_APM_RT_MOUNT_LOCKED[$i]}")
        active+=("${_APM_RT_MOUNT_ACTIVE[$i]}"); removable+=("${_APM_RT_MOUNT_REMOVABLE[$i]}")
    done
    if [ ${#orders[@]} -gt 0 ]; then
        local -A used=()
        for id in "${orders[@]}"; do
            [ -n "$id" ] || continue
            [ "${used[$id]:-0}" = "1" ] && continue
            for i in "${!ids[@]}"; do
                if [ "${ids[$i]}" = "$id" ] && [ "${locked[$i]}" != "1" ]; then
                    unlocked_order+=("$i"); used[$id]=1; break
                fi
            done
        done
        for i in "${!ids[@]}"; do
            [ "${locked[$i]}" = "1" ] && continue
            [ "${used[${ids[$i]}]:-0}" = "1" ] && continue
            unlocked_order+=("$i")
        done
        local -a new_ids=() new_kinds=() new_sources=() new_targets=() new_modes=() new_origins=() new_locked=() new_active=() new_removable=()
        local ui=0
        for i in "${!ids[@]}"; do
            if [ "${locked[$i]}" = "1" ]; then
                new_ids+=("${ids[$i]}"); new_kinds+=("${kinds[$i]}"); new_sources+=("${sources[$i]}")
                new_targets+=("${targets[$i]}"); new_modes+=("${modes[$i]}"); new_origins+=("${origins[$i]}")
                new_locked+=("${locked[$i]}"); new_active+=("${active[$i]}"); new_removable+=("${removable[$i]}")
            else
                local oi="${unlocked_order[$ui]}"
                ui=$((ui + 1))
                new_ids+=("${ids[$oi]}"); new_kinds+=("${kinds[$oi]}"); new_sources+=("${sources[$oi]}")
                new_targets+=("${targets[$oi]}"); new_modes+=("${modes[$oi]}"); new_origins+=("${origins[$oi]}")
                new_locked+=("${locked[$oi]}"); new_active+=("${active[$oi]}"); new_removable+=("${removable[$oi]}")
            fi
        done
        _APM_RT_MOUNT_ID=("${new_ids[@]}"); _APM_RT_MOUNT_KIND=("${new_kinds[@]}")
        _APM_RT_MOUNT_SOURCE=("${new_sources[@]}"); _APM_RT_MOUNT_TARGET=("${new_targets[@]}")
        _APM_RT_MOUNT_MODE=("${new_modes[@]}"); _APM_RT_MOUNT_ORIGIN=("${new_origins[@]}")
        _APM_RT_MOUNT_LOCKED=("${new_locked[@]}"); _APM_RT_MOUNT_ACTIVE=("${new_active[@]}")
        _APM_RT_MOUNT_REMOVABLE=("${new_removable[@]}")
    else
        local -a new_ids=() new_kinds=() new_sources=() new_targets=() new_modes=() new_origins=() new_locked=() new_active=() new_removable=()
        for i in "${!ids[@]}"; do
            id="${ids[$i]}"; [ "${remove_set[$id]:-0}" = "1" ] && continue
            new_ids+=("$id"); new_kinds+=("${kinds[$i]}"); new_sources+=("${sources[$i]}")
            new_targets+=("${targets[$i]}"); new_modes+=("${modes[$i]}"); new_origins+=("${origins[$i]}")
            new_locked+=("${locked[$i]}"); new_active+=("${active[$i]}"); new_removable+=("${removable[$i]}")
        done
        _APM_RT_MOUNT_ID=("${new_ids[@]}"); _APM_RT_MOUNT_KIND=("${new_kinds[@]}")
        _APM_RT_MOUNT_SOURCE=("${new_sources[@]}"); _APM_RT_MOUNT_TARGET=("${new_targets[@]}")
        _APM_RT_MOUNT_MODE=("${new_modes[@]}"); _APM_RT_MOUNT_ORIGIN=("${new_origins[@]}")
        _APM_RT_MOUNT_LOCKED=("${new_locked[@]}"); _APM_RT_MOUNT_ACTIVE=("${new_active[@]}")
        _APM_RT_MOUNT_REMOVABLE=("${new_removable[@]}")
    fi
}

apm_runtime_write_exec_plan() { # 输出文件
    local out="$1" i key
    : > "$out" || return 1
    chmod 0600 "$out" 2>/dev/null || true
    for key in "${_APM_RT_ENV_KEYS[@]}"; do
        printf '%s\0' --setenv "$key" "${_APM_RT_ENV_MAP[$key]}" >> "$out" || return 1
    done
    for key in "${_APM_RT_ENV_UNSET[@]}"; do
        printf '%s\0' --unsetenv "$key" >> "$out" || return 1
    done
    for i in "${!_APM_RT_MOUNT_ID[@]}"; do
        [ "${_APM_RT_MOUNT_ACTIVE[$i]}" = "1" ] || continue
        case "${_APM_RT_MOUNT_KIND[$i]}" in
            proc) printf '%s\0' --proc "${_APM_RT_MOUNT_TARGET[$i]}" >> "$out" || return 1 ;;
            dev-bind|dev-bind-try|bind|ro-bind)
                printf '%s\0' "--${_APM_RT_MOUNT_KIND[$i]}" \
                    "${_APM_RT_MOUNT_SOURCE[$i]}" "${_APM_RT_MOUNT_TARGET[$i]}" >> "$out" || return 1
                ;;
        esac
    done
    return 0
}

# JSON 全景图公共部分；调用前需已完成 layers/env/mounts 构建。
_apm_rt_json_record() { # 类别
    local kind="$1"
    local i key
    case "$kind" in
        layers)
            for i in "${!_APM_RT_LAYER_ID[@]}"; do
                jq -nc --arg id "${_APM_RT_LAYER_ID[$i]}" --arg kind "${_APM_RT_LAYER_KIND[$i]}" \
                    --arg package "${_APM_RT_LAYER_PKG[$i]}" --arg path "${_APM_RT_LAYER_PATH[$i]}" \
                    --arg origin "${_APM_RT_LAYER_ORIGIN[$i]}" --argjson priority "$i" \
                    '{id:$id,kind:$kind,package:$package,path:$path,origin:$origin,priority:$priority,present:true}'
            done
            ;;
        mounts)
            for i in "${!_APM_RT_MOUNT_ID[@]}"; do
                jq -nc --arg id "${_APM_RT_MOUNT_ID[$i]}" --arg kind "${_APM_RT_MOUNT_KIND[$i]}" \
                    --arg source "${_APM_RT_MOUNT_SOURCE[$i]}" --arg target "${_APM_RT_MOUNT_TARGET[$i]}" \
                    --arg mode "${_APM_RT_MOUNT_MODE[$i]}" --arg origin "${_APM_RT_MOUNT_ORIGIN[$i]}" \
                    --argjson locked "${_APM_RT_MOUNT_LOCKED[$i]}" \
                    --argjson active "${_APM_RT_MOUNT_ACTIVE[$i]}" \
                    --argjson removable "${_APM_RT_MOUNT_REMOVABLE[$i]}" \
                    '{id:$id,kind:$kind,source:$source,target:$target,mode:$mode,origin:$origin,locked:($locked == 1),active:($active == 1),removable:($removable == 1)}'
            done
            ;;
        env)
            for key in "${_APM_RT_ENV_KEYS[@]}"; do
                jq -nc --arg key "$key" --arg value "${_APM_RT_ENV_MAP[$key]}" '{key:$key,value:$value}'
            done
            ;;
        warnings)
            for key in "${_APM_RT_WARNINGS[@]}"; do
                jq -nc --arg message "$key" '{message:$message}'
            done
            ;;
    esac
}

apm_runtime_print_json() { # 包名
    local pkg="$1" layers mounts envs warnings upper temp_dir cfg schema present
    cfg="$(apm_user_config_file "$pkg")"
    if [ -f "$cfg" ]; then present=true; schema="$(jq -r '.schema // 1' "$cfg" 2>/dev/null || printf 1)"; else present=false; schema=1; fi
    upper="${_APM_RT_UPPER:-}"
    temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/apm-rt-json.XXXXXX")" || return 1
    layers="$temp_dir/layers.ndjson"; mounts="$temp_dir/mounts.ndjson"
    envs="$temp_dir/env.ndjson"; warnings="$temp_dir/warnings.ndjson"
    : > "$layers"; : > "$mounts"; : > "$envs"; : > "$warnings"
    _apm_rt_json_record layers >> "$layers" || return 1
    _apm_rt_json_record mounts >> "$mounts" || return 1
    _apm_rt_json_record env >> "$envs" || return 1
    _apm_rt_json_record warnings >> "$warnings" || return 1
    jq -n --arg package "$pkg" --arg config "$cfg" --argjson present "$present" \
       --argjson schema "$schema" --arg upper "$upper" \
       --slurpfile layers "$layers" --slurpfile mounts "$mounts" \
       --slurpfile envs "$envs" --slurpfile warnings "$warnings" \
       '{
          schema: 1,
          package: $package,
          config: {path: $config, present: $present, schema: $schema},
          upper: (if $upper == "" then null else {path: $upper, present: true} end),
          layers: $layers,
          mounts: $mounts,
          environment: (reduce $envs[] as $e ({}; .[$e.key] = $e.value)),
          warnings: $warnings
        }'
    local rc=$?
    rm -rf -- "$temp_dir"
    return $rc
}

apm_runtime_build_all() { # 包名 [chroot]
    apm_runtime_build_layers "$1" || return 1
    apm_runtime_build_env "${2:-}" || return 1
    apm_runtime_build_mounts "${2:-}" || return 1
    return 0
}
