#!/bin/bash
# =============================================================================
# apm-repo.sh —— APM 仓库（apt 兼容格式）的原生实现
#
# 仓库仍然是标准的 apt 仓库（InRelease 签名 + Packages 索引 + .deb），
# 因此 Debian 系发行版上的 apt/aptss/spark-store 依旧可以直接使用它；
# APM 自己则不再调用 apt，而是：
#   * 像 aptss 一样从星火服务端获取服务配置（apm-<架构>.list / apt-fast.conf）；
#   * 校验 InRelease 的 GPG 签名与 Packages 的 SHA256；
#   * 解析 Packages 供安装器查询；
#   * 下载走 aria2c 多连接（参数取自 apt-fast.conf），没有 aria2c 时退回 curl。
# =============================================================================

APM_REPO_LIST_FILE="$APM_LISTS_DIR/aptss.list"
APM_APTFAST_CONF="$APM_LISTS_DIR/apt-fast.conf"
APM_INRELEASE_FILE="$APM_LISTS_DIR/InRelease"
APM_PACKAGES_FILE="$APM_LISTS_DIR/Packages"
APM_REPO_META="$APM_LISTS_DIR/repo.meta"
# 本地覆盖配置（优先级高于服务端下载的 apt-fast.conf）
APM_APTFAST_LOCAL="${APM_APTFAST_LOCAL:-${APM_ROOT}/etc/apm/apt-fast.conf}"

# 查找可用的仓库公钥：优先系统 apt keyring（deb 安装时提供），
# 其次随 APM 自带的 keyring（Nix 等没有 /etc/apt 的环境）
apm_repo_keyring() {
    if [ -n "${APM_KEYRING:-}" ] && [ -f "$APM_KEYRING" ]; then
        printf '%s\n' "$APM_KEYRING"
        return 0
    fi
    local cand
    # 相对路径同样支持 Nix 等非 /usr 前缀的安装
    for cand in \
        "$APM_ROOT/etc/apt/trusted.gpg.d/apm.gpg" \
        "$APM_ROOT/etc/apt/trusted.gpg.d/spark-store.gpg" \
        "${_apm_lib_dir:-/usr/libexec/apm}/../../share/apm/apm-archive-keyring.gpg" \
        "/usr/share/apm/apm-archive-keyring.gpg"; do
        if [ -f "$cand" ]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# aptss 兼容：服务端配置
# ---------------------------------------------------------------------------
_apm_conf_value() { # 文件 key
    [ -f "$2" ] || return 1
    awk -v k="$1" '
        index($0, k "=") == 1 {
            v = substr($0, length(k) + 2)
            gsub(/^[ \t]+|[ \t]+$/, "", v)
            # \047 是单引号，避免在 shell 单引号里嵌套引号
            gsub(/^["\047]+|["\047]+$/, "", v)
            print v
            exit
        }' "$2" 2>/dev/null
}

# 有效配置：本地 /etc/apm/apt-fast.conf 优先，其次服务端缓存
_apm_conf_value_effective() { # key
    local v
    if [ -s "$APM_APTFAST_LOCAL" ]; then
        v="$(_apm_conf_value "$1" "$APM_APTFAST_LOCAL")"
        [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
    fi
    [ -s "$APM_APTFAST_CONF" ] && _apm_conf_value "$1" "$APM_APTFAST_CONF"
}

# 从配置的 _DOWNLOADER 里取某个 aria2 参数值（超时/连接超时等只写在这一行里）
_apm_conf_downloader_arg() { # 参数名 默认值
    local key="$1" fallback="$2" raw v
    raw="$(_apm_conf_value_effective _DOWNLOADER)"
    [ -n "$raw" ] || { printf '%s\n' "$fallback"; return 0; }
    v="$(printf '%s\n' "$raw" | sed -n "s/.*$key=\\([0-9][0-9]*\\).*/\\1/p" | head -1)"
    [ -n "$v" ] || v="$fallback"
    printf '%s\n' "$v"
}

# 读取一个非负整数配置项；非法值告警并返回 1，调用方保留默认值
_apm_conf_int() { # key
    local v
    v="$(_apm_conf_value_effective "$1")" || return 1
    [ -n "$v" ] || return 1
    case "$v" in
        *[!0-9]*)
            log.warn "$(printf "$(apm_t "apt-fast.conf 里的 %s 不是数字（%s），已忽略" "apt-fast.conf: %s is not a number (%s); ignored")" "$1" "$v")"
            return 1
            ;;
    esac
    printf '%s\n' "$v"
}

# 把有效配置应用到 APM_* 变量
_apm_aptss_conf_parse() {
    local v
    v="$(_apm_conf_int _SPLITCON)" && APM_SPLITCON="$v"
    v="$(_apm_conf_int _MAX_RETRY)" && APM_MAXRETRY="$v"
    v="$(_apm_conf_int _MAXNUM)" && APM_MAXNUM="$v"
    v="$(_apm_conf_int _MAXCONPERSRV)" && APM_MAXCONPERSRV="$v"
    v="$(_apm_conf_value_effective _MINSPLITSZ)"
    case "$v" in
        '') ;;
        *[!0-9KMGkmg]*) log.warn "$(printf "$(apm_t "apt-fast.conf 里的 _MINSPLITSZ 无效（%s），已忽略" "apt-fast.conf: invalid _MINSPLITSZ (%s); ignored")" "$v")" ;;
        *) APM_MINSPLITSZ="$v" ;;
    esac
    v="$(_apm_conf_value_effective _PIECEALGO)"
    case "$v" in
        '') ;;
        default | inorder | geom | random) APM_PIECEALGO="$v" ;;
        *) log.warn "$(printf "$(apm_t "apt-fast.conf 里的 _PIECEALGO 无效（%s），已忽略" "apt-fast.conf: invalid _PIECEALGO (%s); ignored")" "$v")" ;;
    esac
    # 无数据超时/连接超时也沿用配置里 _DOWNLOADER 的值，避免源挂住时无限等待
    APM_DL_TIMEOUT="$(_apm_conf_downloader_arg '--timeout' "${APM_DL_TIMEOUT:-40}")"
    APM_CONNECT_TIMEOUT="$(_apm_conf_downloader_arg '--connect-timeout' "${APM_CONNECT_TIMEOUT:-30}")"
    [ -s "$APM_APTFAST_LOCAL" ] && log.debug "使用本地配置覆盖: $APM_APTFAST_LOCAL"
    log.debug "下载参数: split=$APM_SPLITCON min-split=$APM_MINSPLITSZ piece=$APM_PIECEALGO retry=$APM_MAXRETRY maxnum=$APM_MAXNUM maxconn=$APM_MAXCONPERSRV timeout=${APM_DL_TIMEOUT}s connect-timeout=${APM_CONNECT_TIMEOUT}s"
}

apm_aptss_conf_load() { # [--refresh]  只做动作并返回状态，提示由调用方显示
    local refresh="${1:-}"
    local rc=0
    if [ "$refresh" = "--refresh" ] || [ ! -s "$APM_APTFAST_CONF" ]; then
        apm_http_get "$APM_SPARK_URL/apt-fast.conf" "$APM_APTFAST_CONF" 30 0 || rc=1
    fi
    if [ -s "$APM_APTFAST_CONF" ] || [ -s "$APM_APTFAST_LOCAL" ]; then
        _apm_aptss_conf_parse
    fi
    return "$rc"
}

# 从 apt-fast.conf 的 MIRRORS=( ... ) 为某个 URL 找出可用镜像。
# 数组的每个元素是一组逗号分隔的镜像地址，第一项是原始源（不重复下载），
# 其余项与第一项同路径，替换前缀即可得到同一文件的镜像 URL。
# 选择 MIRRORS 的来源：本地文件里定义了 MIRRORS 就优先用它
_apm_mirror_source_file() {
    if [ -s "$APM_APTFAST_LOCAL" ] &&
        grep -q '^[[:space:]]*MIRRORS=(' "$APM_APTFAST_LOCAL" 2>/dev/null; then
        printf '%s\n' "$APM_APTFAST_LOCAL"
    else
        printf '%s\n' "$APM_APTFAST_CONF"
    fi
}

apm_mirror_urls() { # URL
    local url="$1" src
    src="$(_apm_mirror_source_file)"
    [ -s "$src" ] || return 0
    awk -v url="$url" '
        BEGIN { inmir = 0 }
        /^MIRRORS=\(/ { inmir = 1; next }
        inmir && /^[[:space:]]*\)/ { inmir = 0; next }
        inmir {
            line = $0
            sub(/^[ \t]+/, "", line)
            sub(/[ \t]+$/, "", line)
            if (line == "" || line ~ /^#/) next
            gsub(/^["\047]+/, "", line)
            gsub(/["\047]+$/, "", line)
            n = split(line, u, ",")
            if (n < 2) next
            if (index(url, u[1]) != 1) next
            suffix = substr(url, length(u[1]) + 1)
            for (i = 2; i <= n; i++) {
                if (u[i] == "") continue
                print u[i] suffix
            }
            exit
        }' "$src"
}

# 像 aptss 的 update_list 一样获取 APM 仓库源列表，并解析出仓库基础 URL
apm_aptss_list_lookup() { # [--refresh]
    local refresh="${1:-}"
    if [ "$refresh" = "--refresh" ] || [ ! -s "$APM_REPO_LIST_FILE" ]; then
        local list_name="apm-${APM_ARCH}.list"
        # 离线模式只允许显式 `apm update`（--refresh）联网
        if [ "$refresh" != "--refresh" ] && apm_offline; then
            log.debug "$(apm_t "离线模式：不获取服务源列表 $list_name" "Offline mode: not fetching the service list $list_name")"
            return 1
        fi
        log.info "$(apm_t "获取星火服务源列表 $list_name" "Fetching Spark service list $list_name")"
        if ! apm_http_get "$APM_SPARK_URL/$list_name" "$APM_REPO_LIST_FILE" 30 0; then
            log.debug "获取 $list_name 失败，沿用旧列表或回退到默认仓库地址"
            return 1
        fi
    fi
    if [ ! -s "$APM_REPO_LIST_FILE" ] || [ ! -r "$APM_REPO_LIST_FILE" ]; then
        log.debug "无权读取 $APM_REPO_LIST_FILE，回退到 repo.meta/默认仓库地址"
        return 1
    fi
    awk '
        /^deb[[:space:]]/ {
            for (i = 1; i <= NF; i++) {
                # 支持 http(s):// 以及测试用的 file://
                if ($i ~ /^[A-Za-z][A-Za-z0-9+.-]*:\/\//) { print $i; exit }
            }
        }' "$APM_REPO_LIST_FILE" | head -n 1
}

# 当前使用的仓库地址（进程内缓存，避免每次都探测服务端）
APM_REPO_URL_CACHE=""
apm_repo_url() {
    if [ -n "$APM_REPO_URL_CACHE" ]; then
        printf '%s\n' "$APM_REPO_URL_CACHE"
        return 0
    fi
    if [ -n "${APM_REPO_URL:-}" ]; then
        APM_REPO_URL_CACHE="${APM_REPO_URL%/}"
        printf '%s\n' "$APM_REPO_URL_CACHE"
        return 0
    fi
    local url=""
    url="$(apm_aptss_list_lookup)" || url=""
    if [ -z "$url" ] && [ -f "$APM_REPO_META" ]; then
        url="$(awk -F'=' '$1=="url"{print $2; exit}' "$APM_REPO_META" 2>/dev/null)"
    fi
    [ -n "$url" ] || url="$APM_SPARK_URL/$(apm_repo_dir_name)"
    APM_REPO_URL_CACHE="${url%/}"
    printf '%s\n' "$APM_REPO_URL_CACHE"
}

# ---------------------------------------------------------------------------
# 签名与索引
# ---------------------------------------------------------------------------
_apm_release_hash_for() { # 文件名 releasefile -> "sha256 size"
    awk -v want="$1" '
        /^SHA256:/ { in_sha = 1; next }
        in_sha && /^[^ \t]/ { in_sha = 0 }
        in_sha && $3 == want { print $1, $2; exit }
    ' "$2"
}

_apm_verify_release() { # file repo_url
    local file="$1" repo="$2"
    if [ "$APM_INSECURE" = "1" ]; then
        log.warn "$(apm_t "APM_INSECURE=1：跳过仓库签名校验" "APM_INSECURE=1: skipping repository signature verification")"
        return 0
    fi
    local keyring
    if ! keyring="$(apm_repo_keyring)"; then
        printf '%s\n' "$(apm_t "找不到 APM 仓库公钥（$APM_ROOT/etc/apt/trusted.gpg.d/apm.gpg），如确认可信可设置 APM_INSECURE=1 跳过校验" "Cannot find the APM repository keyring ($APM_ROOT/etc/apt/trusted.gpg.d/apm.gpg); set APM_INSECURE=1 to skip verification if you trust it")" >&2
        return 1
    fi
    if ! command -v gpgv >/dev/null 2>&1; then
        printf '%s\n' "$(apm_t "校验仓库签名需要 gpgv（gnupg 提供），如确认可信可设置 APM_INSECURE=1 跳过校验" "Verifying the repository signature requires gpgv (from gnupg); set APM_INSECURE=1 to skip verification if you trust it")" >&2
        return 1
    fi

    if [ "$(basename "$file")" = "InRelease" ]; then
        gpgv --keyring "$keyring" "$file" >/dev/null 2>&1
        return $?
    fi
    # Release + Release.gpg 分离签名
    gpgv --keyring "$keyring" "${file}.gpg" "$file" >/dev/null 2>&1
}

# 校验文件 SHA256（放在 apm_step 里执行）
_apm_check_sha256() { # 文件 期望值
    [ "$(sha256sum "$1" | cut -d' ' -f1)" = "$2" ]
}

# 解压索引到指定文件（放在 apm_step 里执行）
_apm_decompress_index() { # 索引名 输入 输出
    case "$1" in
        *.gz) gzip -dc "$2" > "$3" ;;
        *.xz) xz -dc "$2" > "$3" ;;
        *) cp -f "$2" "$3" ;;
    esac
}

apm_repo_update() {
    apm_require_root
    # 更新索引也要拿锁：否则安装进程可能正在读/写索引和缓存
    apm_lock || return 1
    apm_state_init

    local refresh="${1:-}"
    printf '\n%s\n\n' "$(apm_t "正在更新 APM 仓库索引..." "Updating APM repository index...")" >&2

    # 服务端下载配置：只在真正需要获取时显示步骤，失败沿用旧配置/默认值
    if [ "$refresh" = "--refresh" ] || [ ! -s "$APM_APTFAST_CONF" ]; then
        apm_step "$(apm_tk repo.fetch_conf "获取星火服务配置 apt-fast.conf" "Fetching Spark service config apt-fast.conf")" \
            apm_aptss_conf_load "$refresh" ||
            log.warn "$(apm_t "无法获取 apt-fast.conf，使用默认下载参数（或沿用旧配置）" "Failed to fetch apt-fast.conf; using defaults (or existing config)")"
    else
        apm_aptss_conf_load "$refresh" || true
    fi

    # apm update 时同步刷新服务源列表（仓库地址/镜像可能变化）；
    # 其它命令只在列表缺失时才下载。刷新失败则沿用旧列表。
    local list_name="apm-${APM_ARCH}.list"
    if [ "$refresh" = "--refresh" ] && [ -z "${APM_REPO_URL:-}" ]; then
        apm_step "$(printf "$(apm_t "刷新服务源列表 %s" "Refreshing service list %s")" "$list_name")" \
            apm_aptss_list_lookup --refresh >/dev/null ||
            log.warn "$(apm_t "无法刷新服务源列表，沿用旧列表" "Failed to refresh the service list; using the existing one")"
    elif [ ! -s "$APM_REPO_LIST_FILE" ]; then
        apm_step "$(printf "$(apm_t "获取服务源列表 %s" "Fetching service list %s")" "$list_name")" \
            apm_aptss_list_lookup >/dev/null ||
            log.warn "$(apm_t "无法获取服务源列表，使用默认仓库地址" "Failed to fetch the service list; using the default repository URL")"
    fi

    local repo
    repo="$(apm_repo_url)"
    [ -n "$repo" ] || die "$(apm_t "无法确定 APM 仓库地址" "Unable to determine APM repository URL")"
    apm_step "$(printf "$(apm_t "仓库地址 %s" "Repository %s")" "$repo")" true

    local tmp
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/apm-repo.XXXXXX")" || die "$(apm_t "无法创建临时目录" "Unable to create temporary directory")"
    # shellcheck disable=SC2064
    trap "rm -rf -- '$tmp'" EXIT

    local release_file=""
    if apm_step "$(apm_t "获取 InRelease" "Fetching InRelease")" \
        apm_http_get "$repo/InRelease" "$tmp/InRelease"; then
        release_file="$tmp/InRelease"
        if [ "$APM_INSECURE" = "1" ]; then
            apm_step "$(apm_t "校验 InRelease 签名（已跳过：APM_INSECURE=1）" "Verifying InRelease signature (skipped: APM_INSECURE=1)")" true
        elif ! apm_step "$(apm_t "校验 InRelease 签名" "Verifying InRelease signature")" \
            _apm_verify_release "$release_file" "$repo"; then
            trap - EXIT
            rm -rf -- "$tmp"
            die "$(apm_t "仓库签名校验失败: $repo/InRelease" "Repository signature verification failed: $repo/InRelease")"
        fi
    else
        log.warn "$(apm_t "无法获取 InRelease，尝试 Release + Release.gpg" "Failed to fetch InRelease; trying Release + Release.gpg")"
        apm_step "$(apm_t "获取 Release" "Fetching Release")" \
            apm_http_get "$repo/Release" "$tmp/Release" ||
            {
                trap - EXIT
                rm -rf -- "$tmp"
                die "$(apm_t "无法获取仓库元数据: $repo" "Failed to fetch repository metadata: $repo")"
            }
        apm_step "$(apm_t "获取 Release.gpg" "Fetching Release.gpg")" \
            apm_http_get "$repo/Release.gpg" "$tmp/Release.gpg" ||
            {
                trap - EXIT
                rm -rf -- "$tmp"
                die "$(apm_t "仓库缺少 Release.gpg，拒绝使用未签名仓库（可用 APM_INSECURE=1 跳过）" "Repository has no Release.gpg; refusing unsigned repository (set APM_INSECURE=1 to skip)")"
            }
        if [ "$APM_INSECURE" = "1" ]; then
            apm_step "$(apm_t "校验 Release 签名（已跳过：APM_INSECURE=1）" "Verifying Release signature (skipped: APM_INSECURE=1)")" true
        elif ! apm_step "$(apm_t "校验 Release 签名" "Verifying Release signature")" \
            _apm_verify_release "$tmp/Release" "$repo"; then
            trap - EXIT
            rm -rf -- "$tmp"
            die "$(apm_t "仓库签名校验失败: $repo/Release" "Repository signature verification failed: $repo/Release")"
        fi
        release_file="$tmp/Release"
    fi

    # 选择索引文件：优先 Packages.xz，其次 Packages.gz / Packages
    local index_name="" index_hash="" index_size=""
    local cand
    for cand in Packages.xz Packages.gz Packages; do
        local info
        info="$(_apm_release_hash_for "$cand" "$release_file")"
        if [ -n "$info" ]; then
            index_name="$cand"
            index_hash="${info%% *}"
            index_size="${info##* }"
            break
        fi
    done
    [ -n "$index_name" ] || {
        trap - EXIT
        rm -rf -- "$tmp"
        die "$(apm_t "仓库元数据中没有 Packages 索引" "Repository metadata has no Packages index")"
    }

    local index_label
    index_label="$(printf "$(apm_tk repo.download_index "下载索引 %s" "Downloading index %s")" "$index_name")"
    if [ -n "$index_size" ] && [ "$index_size" -gt 0 ] 2>/dev/null; then
        index_label="$index_label（$(apm_human_size "$index_size")）"
    fi
    apm_step "$index_label" apm_http_get "$repo/$index_name" "$tmp/$index_name" 600 ||
        {
            trap - EXIT
            rm -rf -- "$tmp"
            die "$(apm_t "下载索引失败: $repo/$index_name" "Failed to download index: $repo/$index_name")"
        }

    apm_step "$(apm_t "校验索引 SHA256" "Verifying index SHA256")" \
        _apm_check_sha256 "$tmp/$index_name" "$index_hash" ||
        {
            trap - EXIT
            rm -rf -- "$tmp"
            die "$(apm_t "索引 SHA256 校验失败: $index_name" "Index SHA256 verification failed: $index_name")"
        }
    if [ -n "$index_size" ]; then
        local actual_size
        actual_size="$(wc -c < "$tmp/$index_name" | tr -d ' ')"
        [ "$actual_size" = "$index_size" ] ||
            log.warn "$(apm_t "索引大小与元数据不一致（$actual_size != $index_size）" "Index size differs from metadata ($actual_size != $index_size)")"
    fi

    # 解压索引时直接写到最终位置所在的分区，不要落在 /tmp（很多发行版是
    # tmpfs，大索引会把内存顶起来）。先写临时文件名，校验完再原子替换。
    mkdir -p "$APM_LISTS_DIR" || die "$(apm_t "无法写入 $APM_LISTS_DIR" "Cannot write to $APM_LISTS_DIR")"
    local packages_tmp="$APM_LISTS_DIR/.Packages.tmp"
    apm_step "$(apm_t "解压索引" "Decompressing index")" \
        _apm_decompress_index "$index_name" "$tmp/$index_name" "$packages_tmp" ||
        {
            rm -f -- "$packages_tmp"
            trap - EXIT
            rm -rf -- "$tmp"
            die "$(apm_t "解压索引失败" "Failed to decompress index")"
        }

    cp -f "$tmp/$index_name" "$APM_LISTS_DIR/$index_name"
    mv -f "$packages_tmp" "$APM_PACKAGES_FILE"
    cp -f "$release_file" "$APM_INRELEASE_FILE"

    local count
    count="$(grep -c '^Package: ' "$APM_PACKAGES_FILE" 2>/dev/null || echo 0)"
    {
        printf 'url=%s\n' "$repo"
        printf 'updated=%s\n' "$(date +%s)"
        printf 'updated_text=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf 'index=%s\n' "$index_name"
        printf 'packages=%s\n' "$count"
    } > "$APM_REPO_META"

    trap - EXIT
    rm -rf -- "$tmp"
    chmod 0644 -- "$APM_LISTS_DIR/$index_name" "$APM_PACKAGES_FILE" \
        "$APM_INRELEASE_FILE" "$APM_REPO_META" 2>/dev/null || true
    declare -F apm_compat_legacy_paths >/dev/null 2>&1 && apm_compat_legacy_paths || true
    printf '\n%s\n' "$(printf "$(apm_tk repo.index_updated "仓库索引已更新（%s 个软件包）" "Repository index updated (%s packages)")" "$count")" >&2
}
# 应用已缓存的下载配置（不联网）。
# apm install/upgrade/download/ssinstall 不会走 apm update，如果只在 update 里
# 解析 apt-fast.conf，这些命令就会一直用内置默认值，本地覆盖也不生效。
apm_aptss_conf_apply() {
    if [ -s "$APM_APTFAST_CONF" ] || [ -s "$APM_APTFAST_LOCAL" ]; then
        _apm_aptss_conf_parse
    fi
}

# 索引年龄（秒）；元数据缺失时退回 Packages 的 mtime。取不到返回 1。
_apm_repo_age_seconds() {
    local updated age
    updated="$(awk -F= '/^updated=/{sub(/^updated=/,""); print; exit}' "$APM_REPO_META" 2>/dev/null)"
    if [ -z "$updated" ]; then
        updated="$(stat -c %Y "$APM_PACKAGES_FILE" 2>/dev/null)"
    fi
    case "$updated" in '' | *[!0-9]*) return 1 ;; esac
    age=$(( $(date +%s) - updated ))
    [ "$age" -ge 0 ] || age=0
    printf '%s\n' "$age"
}

# 索引不存在时自动拉取一次（类似 aptss 首次使用自动 update）；
# 索引超过 APM_REPO_MAX_AGE 秒（默认 24h）或仓库地址变化时也自动刷新。
# 自动刷新失败不会挡住安装：沿用旧索引并告警，避免离线环境被网络问题卡死。
apm_repo_ensure() {
    apm_aptss_conf_apply
    if [ -e "$APM_PACKAGES_FILE" ] && [ ! -r "$APM_PACKAGES_FILE" ]; then
        log.warn "$(apm_t "仓库索引不可读，请运行 sudo apm update 修复权限" "Repository index is not readable; run sudo apm update to repair permissions")"
        return 1
    fi
    if [ ! -s "$APM_PACKAGES_FILE" ]; then
        if apm_offline; then
            log.warn "$(apm_t "离线模式（APM_NO_AUTO_UPDATE=1）且本地没有仓库索引，跳过联网获取；只能安装本地 deb 或缓存里已有的依赖（联网后先执行 sudo apm update）" "Offline mode (APM_NO_AUTO_UPDATE=1) and no local repository index; skipping network fetch. Only local debs or dependencies already in the cache can be installed (run sudo apm update while online first)")"
            return 1
        fi
        log.info "$(apm_tk repo.fetching "本地没有仓库索引，正在获取..." "No local repository index; fetching...")"
        apm_repo_update
        return $?
    fi

    local max_age="${APM_REPO_MAX_AGE:-86400}" age stale=0 repo_now repo_old
    case "$max_age" in '' | *[!0-9]*) max_age=86400 ;; esac
    if [ "$max_age" -gt 0 ]; then
        age="$(_apm_repo_age_seconds)" || age=""
        if [ -z "$age" ] || [ "$age" -gt "$max_age" ]; then
            stale=1
        fi
    fi
    # 仓库地址（服务端列表/本地 aptss 配置）变化时即使索引“新鲜”也要刷新
    repo_now="$(apm_repo_url 2>/dev/null || true)"
    repo_old="$(awk -F= '/^url=/{sub(/^url=/,""); print; exit}' "$APM_REPO_META" 2>/dev/null)"
    if [ -n "$repo_now" ] && [ -n "$repo_old" ] && [ "$repo_now" != "$repo_old" ]; then
        stale=1
    fi

    if [ "$stale" = "1" ]; then
        if apm_offline; then
            log.warn "$(apm_t "仓库索引已过期（或仓库地址已变化），APM_NO_AUTO_UPDATE=1（离线模式），继续使用旧索引" "Repository index is stale (or the repository URL changed); APM_NO_AUTO_UPDATE=1 (offline mode), using the existing index")"
            return 0
        fi
        log.info "$(apm_t "仓库索引已过期（或仓库地址已变化），正在自动刷新..." "Repository index is stale (or the repository URL changed); refreshing automatically...")"
        if ! ( apm_repo_update ); then
            log.warn "$(apm_t "自动刷新索引失败，继续使用旧索引（可手动 sudo apm update 重试）" "Automatic index refresh failed; using the existing index (retry with sudo apm update)")"
        fi
    fi
    return 0
}

apm_repo_has_pkg() {
    [ -s "$APM_PACKAGES_FILE" ] && [ -r "$APM_PACKAGES_FILE" ] || return 1
    awk -v p="$1" 'BEGIN{RS="";FS="\n"} {
        for (i = 1; i <= NF; i++) if ($i == "Package: " p) { found = 1; exit }
    } END { exit found ? 0 : 1 }' "$APM_PACKAGES_FILE"
}

# 取字段值（自动拼接续行）；给出 version 时只匹配该版本的 stanza
apm_repo_field() { # pkg field [version]
    local pkg="$1" field="$2" want="${3:-}"
    [ -s "$APM_PACKAGES_FILE" ] && [ -r "$APM_PACKAGES_FILE" ] || return 1
    # 批量查询（list 等）会先载入版本/架构快照；这两个字段直接查表，
    # 不必为每个包重扫整个 Packages。
    if [ -z "$want" ] && [ "${_APM_IDX_SNAP_READY:-0}" = "1" ]; then
        case "$field" in
            Version) printf '%s\n' "${_APM_IDX_SNAP_VERSION[$pkg]:-}"; return 0 ;;
            Architecture) printf '%s\n' "${_APM_IDX_SNAP_ARCH[$pkg]:-}"; return 0 ;;
        esac
    fi
    apm_repo_stanza "$pkg" "$want" | awk -v p="$pkg" -v f="$field" -v want="$want" '
        BEGIN { RS = ""; FS = "\n" }
        {
            name = ""
            ver = ""
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^Package: /) name = substr($i, 10)
                else if ($i ~ /^Version: /) ver = substr($i, 10)
            }
            if (name != p) next
            if (want != "" && ver != want) next
            started = 0
            val = ""
            for (i = 1; i <= NF; i++) {
                if ($i ~ ("^" f ": ")) {
                    val = substr($i, length(f) + 3)
                    started = 1
                    continue
                }
                if (started && $i ~ /^[ \t]/) {
                    line = $i
                    sub(/^[ \t]+/, "", line)
                    val = val " " line
                    continue
                }
                if (started) break
            }
            print val
            exit
        }'
}


# ---------------------------------------------------------------------------
# 索引快照
#
# apm list / apm cli list 会为上百个包查询候选版本与架构；每个包都扫描
# 整个 Packages 时，时间会放大几百倍。批量查询前调用
# _apm_repo_index_versions_load：一次 awk 扫描索引，只把每个包最高版本的
# Version / Architecture 载入关联数组。快照只覆盖这两个字段，其余字段
# 仍走 apm_repo_stanza 的逐包扫描，行为不变。
# 索引文件被替换后（路径相同）需要重新载入：调用方重新 load 即可。
# ---------------------------------------------------------------------------
declare -gA _APM_IDX_SNAP_VERSION=()
declare -gA _APM_IDX_SNAP_ARCH=()
_APM_IDX_SNAP_READY=0
_APM_IDX_SNAP_SRC=""

_apm_repo_index_versions_load() {
    [ -s "$APM_PACKAGES_FILE" ] && [ -r "$APM_PACKAGES_FILE" ] || return 1
    if [ "$_APM_IDX_SNAP_READY" = "1" ] && [ "$_APM_IDX_SNAP_SRC" = "$APM_PACKAGES_FILE" ]; then
        return 0
    fi
    _APM_IDX_SNAP_VERSION=()
    _APM_IDX_SNAP_ARCH=()
    local line pkg rest ver arch TAB=$'\t'
    local -a lines=()
    mapfile -t lines < <(_apm_repo_index_versions_awk)
    for line in "${lines[@]}"; do
        [ -n "$line" ] || continue
        pkg="${line%%"$TAB"*}"
        rest="${line#*"$TAB"}"
        ver="${rest%%"$TAB"*}"
        arch="${rest#*"$TAB"}"
        _APM_IDX_SNAP_VERSION["$pkg"]="$ver"
        _APM_IDX_SNAP_ARCH["$pkg"]="$arch"
    done
    _APM_IDX_SNAP_SRC="$APM_PACKAGES_FILE"
    _APM_IDX_SNAP_READY=1
    return 0
}

# 单次 awk 扫描索引：每个包按 Debian 版本序取最高版本，输出
# "<包名><TAB><版本><TAB><架构>"。包名/版本里不会出现制表符。
_apm_repo_index_versions_awk() {
    awk -f /dev/stdin "$APM_PACKAGES_FILE" 2>/dev/null <<'APM_INDEX_VERSIONS_AWK'
function ord(c,   i) {
    if (!_ord_ready) { for (i = 1; i < 128; i++) _ordc[sprintf("%c", i)] = i; _ord_ready = 1 }
    return _ordc[c]
}
function order(c) {
    if (c == "") return 0
    if (c ~ /[0-9]/) return 0
    if (c ~ /[A-Za-z]/) return ord(c)
    if (c == "~") return -1
    return ord(c) + 256
}
function verrevcmp(s1, s2,   i, j, l1, l2, first, ac, bc, oa, ob) {
    l1 = length(s1); l2 = length(s2); i = 1; j = 1
    while (i <= l1 || j <= l2) {
        first = 0
        while ((i <= l1 && substr(s1, i, 1) !~ /[0-9]/) ||
               (j <= l2 && substr(s2, j, 1) !~ /[0-9]/)) {
            ac = (i <= l1) ? substr(s1, i, 1) : ""
            bc = (j <= l2) ? substr(s2, j, 1) : ""
            oa = order(ac); ob = order(bc)
            if (oa != ob) return (oa < ob) ? -1 : 1
            i++; j++
        }
        while (i <= l1 && substr(s1, i, 1) == "0") i++
        while (j <= l2 && substr(s2, j, 1) == "0") j++
        while (i <= l1 && j <= l2 &&
               substr(s1, i, 1) ~ /[0-9]/ && substr(s2, j, 1) ~ /[0-9]/) {
            if (first == 0) first = ord(substr(s1, i, 1)) - ord(substr(s2, j, 1))
            i++; j++
        }
        if (i <= l1 && substr(s1, i, 1) ~ /[0-9]/) return 1
        if (j <= l2 && substr(s2, j, 1) ~ /[0-9]/) return -1
        if (first != 0) return (first < 0) ? -1 : 1
    }
    return 0
}
function vercmp(a, b,   s1, s2, i, ae, be, au, bu, arev, brev, r) {
    s1 = a; s2 = b; ae = 0; be = 0
    if (match(s1, /^[0-9]+:/)) { ae = substr(s1, 1, RLENGTH - 1) + 0; s1 = substr(s1, RLENGTH + 1) }
    if (match(s2, /^[0-9]+:/)) { be = substr(s2, 1, RLENGTH - 1) + 0; s2 = substr(s2, RLENGTH + 1) }
    au = s1; arev = ""
    for (i = length(s1); i > 0; i--) if (substr(s1, i, 1) == "-") { au = substr(s1, 1, i - 1); arev = substr(s1, i + 1); break }
    bu = s2; brev = ""
    for (i = length(s2); i > 0; i--) if (substr(s2, i, 1) == "-") { bu = substr(s2, 1, i - 1); brev = substr(s2, i + 1); break }
    if (ae != be) return (ae < be) ? -1 : 1
    r = verrevcmp(au, bu); if (r != 0) return r
    return verrevcmp(arev, brev)
}
BEGIN { RS = ""; FS = "\n" }
{
    name = ""; ver = ""; arch = ""
    for (i = 1; i <= NF; i++) {
        if (name == "" && $i ~ /^Package: /) name = substr($i, 10)
        else if (ver == "" && $i ~ /^Version: /) ver = substr($i, 10)
        else if (arch == "" && $i ~ /^Architecture: /) arch = substr($i, 15)
    }
    if (name == "" || ver == "") next
    if (name in best && vercmp(ver, best[name]) != 1) next
    best[name] = ver
    arch_of[name] = arch
}
END { for (name in best) printf "%s\t%s\t%s\n", name, best[name], arch_of[name] }
APM_INDEX_VERSIONS_AWK
}

# 某包在索引中是否存在指定版本
apm_repo_has_pkg_version() { # pkg version
    [ -s "$APM_PACKAGES_FILE" ] && [ -r "$APM_PACKAGES_FILE" ] || return 1
    awk -v p="$1" -v v="$2" 'BEGIN{RS="";FS="\n"} {
        name = ""; ver = ""
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^Package: /) name = substr($i, 10)
            else if ($i ~ /^Version: /) ver = substr($i, 10)
        }
        if (name == p && ver == v) found = 1
    } END { exit found ? 0 : 1 }' "$APM_PACKAGES_FILE"
}

# 索引中某包的全部版本（每行一个，保持索引顺序）
apm_repo_versions() { # pkg
    [ -s "$APM_PACKAGES_FILE" ] && [ -r "$APM_PACKAGES_FILE" ] || return 0
    awk -v p="$1" 'BEGIN{RS="";FS="\n"} {
        name = ""; ver = ""
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^Package: /) name = substr($i, 10)
            else if ($i ~ /^Version: /) ver = substr($i, 10)
        }
        if (name == p && ver != "") print ver
    }' "$APM_PACKAGES_FILE"
}

apm_repo_version() { apm_repo_field "$1" Version "${2:-}"; }
apm_repo_depends() { apm_repo_field "$1" Depends "${2:-}"; }
apm_repo_pre_depends() { apm_repo_field "$1" Pre-Depends "${2:-}"; }
apm_repo_provides() { apm_repo_field "$1" Provides "${2:-}"; }
apm_repo_conflicts() { apm_repo_field "$1" Conflicts "${2:-}"; }
apm_repo_breaks() { apm_repo_field "$1" Breaks "${2:-}"; }
apm_repo_replaces() { apm_repo_field "$1" Replaces "${2:-}"; }
apm_repo_recommends() { apm_repo_field "$1" Recommends "${2:-}"; }
apm_repo_suggests() { apm_repo_field "$1" Suggests "${2:-}"; }
apm_repo_arch() { apm_repo_field "$1" Architecture "${2:-}"; }
apm_repo_filename() { apm_repo_field "$1" Filename "${2:-}"; }
apm_repo_sha256() { apm_repo_field "$1" SHA256 "${2:-}"; }
apm_repo_size() { apm_repo_field "$1" Size "${2:-}"; }
apm_repo_description() { apm_repo_field "$1" Description "${2:-}"; }

apm_repo_pkg_url() { # pkg [version]
    local fn
    fn="$(apm_repo_filename "$1" "${2:-}")"
    [ -n "$fn" ] || return 1
    fn="${fn#./}"
    printf '%s/%s\n' "$(apm_repo_url)" "$fn"
}

apm_repo_names() {
    [ -s "$APM_PACKAGES_FILE" ] && [ -r "$APM_PACKAGES_FILE" ] || return 0
    awk 'BEGIN{RS="";FS="\n"} {
        for (i = 1; i <= NF; i++) if ($i ~ /^Package: /) { print substr($i, 10); break }
    }' "$APM_PACKAGES_FILE" | sort -u
}

# 完整 stanza（用于 apm show）；可指定精确版本，否则选择最高版本
apm_repo_stanza() { # pkg [version]
    [ -s "$APM_PACKAGES_FILE" ] && [ -r "$APM_PACKAGES_FILE" ] || return 0
    local want="${2:-}" stanza version best="" best_version=""
    # A standard Packages index can retain several versions in any order.
    # All candidate fields must come from the same newest Debian version,
    # unless the caller explicitly requests a particular version.
    while IFS= read -r -d '' stanza; do
        version="$(printf '%s\n' "$stanza" | awk '/^Version: / { print substr($0, 10); exit }')"
        [ -n "$version" ] || continue
        [ -z "$want" ] || [ "$version" = "$want" ] || continue
        if [ -z "$best" ] || apm_vercmp_gt "$version" "$best_version"; then
            best="$stanza"
            best_version="$version"
        fi
    done < <(awk -v p="$1" 'BEGIN{RS="";FS="\n"} {
        for (i = 1; i <= NF; i++) if ($i == "Package: " p) { printf "%s%c", $0, 0; break }
    }' "$APM_PACKAGES_FILE")
    [ -z "$best" ] || printf '%s\n' "$best"
}

# 搜索（名称或描述，忽略大小写）
apm_repo_search() {
    [ -r "$APM_PACKAGES_FILE" ] || return 1
    local kw
    kw="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    awk -v kw="$kw" 'BEGIN{RS="";FS="\n";ORS="\n\n"} {
        text = tolower($0)
        if (index(text, kw) > 0) print
    }' "$APM_PACKAGES_FILE"
}

# 反向依赖：哪些包依赖 pkg
apm_repo_rdepends() {
    [ -r "$APM_PACKAGES_FILE" ] || return 0
    awk -v p="$1" 'BEGIN{RS="";FS="\n"} {
        name = ""; dep = ""
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^Package: /) name = substr($i, 10)
            if ($i ~ /^Depends: /) dep = $i
        }
        if (name == p) next
        n = split(dep, parts, /[, ]+/)
        for (i = 1; i <= n; i++) {
            alt = parts[i]
            sub(/\(.*/, "", alt)
            if (alt == p) { print name; break }
        }
    }' "$APM_PACKAGES_FILE" | sort -u
}

apm_repo_meta_value() { # key
    [ -f "$APM_REPO_META" ] || return 1
    awk -F'=' -v k="$1" '$1 == k { print substr($0, length(k) + 2); exit }' "$APM_REPO_META"
}

apm_repo_size_human() { apm_human_size "$(apm_repo_size "$1" "${2:-}")"; }
