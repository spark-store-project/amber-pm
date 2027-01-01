#!/bin/bash
# =============================================================================
# apm-lib.sh —— APM 原生包管理公共库
#
# 2.0.0 起 APM 的包管理不再依赖 apt/dpkg，也不再携带 Ubuntu 管理环境。
# 本文件提供日志、路径、架构、版本比较、下载等基础设施，由 apm-main 以及
# apm-repo.sh / apm-deb.sh / apm-db.sh / apm-install.sh 加载。
#
# 环境变量（调试/测试用）：
#   APM_ROOT        根目录前缀（默认 /，测试时可指向临时目录）
#   APM_STATE_DIR   包数据目录（默认 $APM_ROOT/var/lib/apm）
#   APM_SPARK_URL   星火商店服务地址（默认 https://d.spark-app.store）
#   APM_REPO_URL    直接指定 APM 仓库地址（跳过 aptss 配置探测）
#   APM_KEYRING     仓库签名公钥（默认 $APM_ROOT/etc/apt/trusted.gpg.d/apm.gpg）
#   APM_INSECURE=1  跳过仓库签名校验（不建议）
#   APM_DEBUG=1     输出调试日志
#   APM_NO_TRIGGERS=1 安装/卸载后不执行桌面集成等触发动作
# =============================================================================

APM_ROOT="${APM_ROOT:-/}"
APM_ROOT="${APM_ROOT%/}"

# 运维参数（索引 TTL / 自动更新 / 缓存上限 / 空间预检 / 锁等待）可以从
# /etc/apm/apm.conf 读取：key=value，一行一个，只接受白名单键，不执行任何代码。
# 优先级：环境变量 > 配置文件 > 内置默认值。
APM_CONFIG_FILE="${APM_CONFIG_FILE:-${APM_ROOT}/etc/apm/apm.conf}"
_APM_CFG_KEYS=(APM_REPO_MAX_AGE APM_NO_AUTO_UPDATE APM_CACHE_MAX_MB \
    APM_DISK_MARGIN_MB APM_DISK_CHECK APM_LOCK_TIMEOUT APM_HISTORY_MAX_LINES \
    APM_LIFECYCLE)
declare -A _APM_CFG_ENV_SET=()
for _apm_cfg_key in "${_APM_CFG_KEYS[@]}"; do
    [ -n "${!_apm_cfg_key+x}" ] && _APM_CFG_ENV_SET["$_apm_cfg_key"]=1
done
if [ -r "$APM_CONFIG_FILE" ]; then
    while IFS= read -r _apm_cfg_line || [ -n "$_apm_cfg_line" ]; do
        case "$_apm_cfg_line" in '' | '#'*) continue ;; esac
        _apm_cfg_key="${_apm_cfg_line%%=*}"
        [ "$_apm_cfg_key" != "$_apm_cfg_line" ] || continue
        _apm_cfg_val="${_apm_cfg_line#*=}"
        _apm_cfg_key="${_apm_cfg_key#"${_apm_cfg_key%%[![:space:]]*}"}"
        _apm_cfg_key="${_apm_cfg_key%"${_apm_cfg_key##*[![:space:]]}"}"
        _apm_cfg_val="${_apm_cfg_val#"${_apm_cfg_val%%[![:space:]]*}"}"
        _apm_cfg_val="${_apm_cfg_val%"${_apm_cfg_val##*[![:space:]]}"}"
        case " ${_APM_CFG_KEYS[*]} " in
            *" $_apm_cfg_key "*) ;;
            *) continue ;;
        esac
        case "$_apm_cfg_val" in
            \"*\" | \'*\')
                [ "${#_apm_cfg_val}" -ge 2 ] && _apm_cfg_val="${_apm_cfg_val:1:${#_apm_cfg_val}-2}"
                ;;
        esac
        [ "${_APM_CFG_ENV_SET[$_apm_cfg_key]:-0}" = "1" ] && continue
        export "$_apm_cfg_key=$_apm_cfg_val"
    done < "$APM_CONFIG_FILE"
fi
unset _apm_cfg_key _apm_cfg_val _apm_cfg_line _APM_CFG_KEYS _APM_CFG_ENV_SET

APM_STATE_DIR="${APM_STATE_DIR:-${APM_ROOT}/var/lib/apm}"
# APM 自己的状态/缓存目录（和已安装的软件包目录分开）
APM_CONF_DIR="${APM_CONF_DIR:-${APM_STATE_DIR}/apm-conf}"
APM_DB_DIR="$APM_CONF_DIR/db"
APM_LISTS_DIR="$APM_CONF_DIR/lists"
APM_CACHE_DIR="$APM_CONF_DIR/cache"

# 兼容 2.0.0~alpha1 及更早版本的旧布局（db/lists/cache 直接放在 /var/lib/apm）
# 只读命令会先用旧位置；apm_state_init（需要 root）会迁移到 apm-conf。
for _apm_sub in db lists cache; do
    if [ -d "$APM_STATE_DIR/$_apm_sub" ] && [ ! -d "$APM_CONF_DIR/$_apm_sub" ]; then
        case "$_apm_sub" in
            db) APM_DB_DIR="$APM_STATE_DIR/db" ;;
            lists) APM_LISTS_DIR="$APM_STATE_DIR/lists" ;;
            cache) APM_CACHE_DIR="$APM_STATE_DIR/cache" ;;
        esac
    fi
done
unset _apm_sub
APM_SPARK_URL="${APM_SPARK_URL:-https://d.spark-app.store}"
APM_KEYRING="${APM_KEYRING:-${APM_ROOT}/etc/apt/trusted.gpg.d/apm.gpg}"
APM_INSECURE="${APM_INSECURE:-0}"
APM_DEBUG="${APM_DEBUG:-0}"
# 下载仓库索引/软件包时使用的 UA；APM_VERSION 由 apm-main 设置
APM_USER_AGENT="${APM_USER_AGENT:-apm/${APM_VERSION:-unknown}}"
APM_NO_TRIGGERS="${APM_NO_TRIGGERS:-0}"
APM_DOWNLOAD_ENGINE="${APM_DOWNLOAD_ENGINE:-auto}"
# 运维策略：索引最长多久自动刷新、下载缓存上限、安装空间预检的余量
APM_REPO_MAX_AGE="${APM_REPO_MAX_AGE:-86400}"
APM_CACHE_MAX_MB="${APM_CACHE_MAX_MB:-2048}"
APM_DISK_MARGIN_MB="${APM_DISK_MARGIN_MB:-64}"
APM_HISTORY_MAX_LINES="${APM_HISTORY_MAX_LINES:-10000}"

# 离线模式（APM_NO_AUTO_UPDATE=1）：install/upgrade/ssinstall/ssaudit 等命令
# 不再主动联网——不获取索引/服务配置，也不下载缺失的 deb，只用本地已有的
# 索引和下载缓存；缺索引或缺缓存时直接报错。显式 `apm update` 不受影响。
apm_offline() { [ "${APM_NO_AUTO_UPDATE:-0}" = "1" ]; }

# aptss / apt-fast 加速参数（由 apm_aptss_conf_load 从服务端配置读取）
APM_SPLITCON=8
APM_MINSPLITSZ=1M
APM_PIECEALGO=default
APM_MAXRETRY=2
APM_MAXNUM=5
APM_MAXCONPERSRV=1
# 无数据超时/连接超时：默认值与星火 apt-fast.conf 里 _DOWNLOADER 的一致，
# 配置里改了多少秒，这里就跟着用多少秒（见 _apm_aptss_conf_parse）。
APM_DL_TIMEOUT="${APM_DL_TIMEOUT:-40}"
APM_CONNECT_TIMEOUT="${APM_CONNECT_TIMEOUT:-30}"

# ---------------------------------------------------------------------------
# 多语言
#   APM_LANG=auto|zh_CN|zh_TW|en|de|fr|es|ru|ja|ko|pt|it
#   auto 依次参考 LANGUAGE（GNU 优先级列表，冒号分隔）、
#   LC_ALL、LC_MESSAGES、LANG；最后回退到英文。
#   zh_CN = 简体，zh_TW = 繁体（含 zh_HK/zh_Hant）。
#
# 消息来源（不是两套并行翻译）：
#   * apm_t(zh, en)：默认消息，覆盖全部 zh_CN / en；
#     zh_TW 把 zh 文本经 zh_TW.sed 转成繁体；
#   * apm_tk(key, zh, en)：在默认消息之上再查 i18n/<lang>.sh，
#     供 de/fr/es/ru/ja/ko/pt/it 等增量翻译使用；
#     某个 key 没有翻译时回退英文。
# ---------------------------------------------------------------------------
_APM_I18N_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)/i18n"

_apm_pick_lang() {
    case "$1" in
        zh_TW* | zh_HK* | zh_Hant*) printf 'zh_TW' ;;
        zh_CN* | zh_SG* | zh_Hans* | zh | cn*) printf 'zh_CN' ;;
        en*) printf 'en' ;;
        de*) printf 'de' ;;
        fr*) printf 'fr' ;;
        es*) printf 'es' ;;
        ru*) printf 'ru' ;;
        ja*) printf 'ja' ;;
        ko*) printf 'ko' ;;
        pt*) printf 'pt' ;;
        it*) printf 'it' ;;
        *) return 1 ;;
    esac
}

APM_LANG="${APM_LANG:-auto}"
if [ "$APM_LANG" = "auto" ]; then
    _apm_lang=""
    if [ -n "${LANGUAGE:-}" ]; then
        IFS=':' read -ra _apm_langs <<< "$LANGUAGE"
        for _apm_one in "${_apm_langs[@]}"; do
            case "$_apm_one" in
                "" | C | POSIX) continue ;;
            esac
            if _apm_lang="$(_apm_pick_lang "$_apm_one")"; then
                break
            fi
            _apm_lang=""
        done
    fi
    if [ -z "$_apm_lang" ]; then
        _apm_lang="$(_apm_pick_lang "${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}")" || _apm_lang=""
    fi
    APM_LANG="${_apm_lang:-en}"
    unset _apm_lang _apm_langs _apm_one
else
    APM_LANG="$(_apm_pick_lang "$APM_LANG")" || APM_LANG=en
fi
export APM_LANG

apm_is_zh() {
    [ "$APM_LANG" = "zh_CN" ] || [ "$APM_LANG" = "zh_TW" ]
}

# 简体 -> 繁体（OpenCC 单字表 + APM 常用术语）
apm_to_traditional() {
    local s="$1"
    if [ -r "$_APM_I18N_DIR/zh_TW.sed" ] && command -v sed >/dev/null 2>&1; then
        printf '%s' "$s" | sed -f "$_APM_I18N_DIR/zh_TW.sed"
    else
        printf '%s' "$s"
    fi
}

# 输出中文：zh_TW 自动转繁体
apm_print_zh() {
    if [ "$APM_LANG" = "zh_TW" ]; then
        apm_to_traditional "$1"
    else
        printf '%s' "$1"
    fi
}

# apm_t "中文" "English" —— 中文/英文内联消息
apm_t() {
    case "$APM_LANG" in
        zh_CN) printf '%s' "$1" ;;
        zh_TW) apm_to_traditional "$1" ;;
        *) printf '%s' "$2" ;;
    esac
}

# 其他语言的消息目录，按需加载
_APM_I18N_LOADED=""
_apm_i18n_ensure() {
    case "$APM_LANG" in
        de | fr | es | ru | ja | ko | pt | it) ;;
        *) return 1 ;;
    esac
    [ "$_APM_I18N_LOADED" = "$APM_LANG" ] && return 0
    if [ -r "$_APM_I18N_DIR/$APM_LANG.sh" ]; then
        # shellcheck disable=SC1090
        . "$_APM_I18N_DIR/$APM_LANG.sh"
    fi
    _APM_I18N_LOADED="$APM_LANG"
    return 0
}

# apm_tk key "中文" "English" —— 支持其他语言目录；未翻译时回退英文
apm_tk() {
    local key="$1" zh="$2" en="$3"
    if [ "$APM_LANG" = "zh_CN" ]; then
        printf '%s' "$zh"
        return 0
    fi
    if [ "$APM_LANG" = "zh_TW" ]; then
        apm_to_traditional "$zh"
        return 0
    fi
    if [ "$APM_LANG" = "en" ]; then
        printf '%s' "$en"
        return 0
    fi
    _apm_i18n_ensure || {
        printf '%s' "$en"
        return 0
    }
    case "$APM_LANG" in
        de) printf '%s' "${APM_T_DE[$key]:-$en}" ;;
        fr) printf '%s' "${APM_T_FR[$key]:-$en}" ;;
        es) printf '%s' "${APM_T_ES[$key]:-$en}" ;;
        ru) printf '%s' "${APM_T_RU[$key]:-$en}" ;;
        ja) printf '%s' "${APM_T_JA[$key]:-$en}" ;;
        ko) printf '%s' "${APM_T_KO[$key]:-$en}" ;;
        pt) printf '%s' "${APM_T_PT[$key]:-$en}" ;;
        it) printf '%s' "${APM_T_IT[$key]:-$en}" ;;
        *) printf '%s' "$en" ;;
    esac
}


# 日志：输出到 stderr（stdout 留给数据），非终端时去掉颜色
_APM_LOG_COLOR=0
[ -t 2 ] && _APM_LOG_COLOR=1

log.info() {
    if [ "$_APM_LOG_COLOR" = "1" ]; then
        printf '[\033[96mINFO\033[0m]:  \033[1m%s\033[0m\n' "$*" >&2
    else
        printf '[INFO]:  %s\n' "$*" >&2
    fi
}
log.warn() {
    if [ "$_APM_LOG_COLOR" = "1" ]; then
        printf '[\033[33mWARN\033[0m]:  \033[1m%s\033[0m\n' "$*" >&2
    else
        printf '[WARN]:  %s\n' "$*" >&2
    fi
}
log.error() {
    if [ "$_APM_LOG_COLOR" = "1" ]; then
        printf '[\033[31mERROR\033[0m]: \033[1m%s\033[0m\n' "$*" >&2
    else
        printf '[ERROR]: %s\n' "$*" >&2
    fi
}
log.debug() {
    [ "$APM_DEBUG" = "1" ] || return 0
    if [ "$_APM_LOG_COLOR" = "1" ]; then
        printf '[\033[32mDEBUG\033[0m]: \033[1m%s\033[0m\n' "$*" >&2
    else
        printf '[DEBUG]: %s\n' "$*" >&2
    fi
}

# 查询类命令（list/search/show/policy/depends/rdepends/log）的输出样式：
# 只在 stdout 是终端且未设置 NO_COLOR 时启用；管道/重定向保持纯文本。
APM_C_RESET=""
APM_C_BOLD=""
APM_C_DIM=""
APM_C_KEY=""
APM_C_PKG=""
APM_C_REPO=""
APM_C_VER=""
APM_C_OK=""
APM_C_WARN=""
APM_C_ERR=""
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    APM_C_RESET=$'\033[0m'
    APM_C_BOLD=$'\033[1m'
    APM_C_DIM=$'\033[2m'
    APM_C_KEY=$'\033[36m'
    APM_C_PKG=$'\033[1;32m'
    APM_C_REPO=$'\033[36m'
    APM_C_VER=$'\033[33m'
    APM_C_OK=$'\033[1;32m'
    APM_C_WARN=$'\033[33m'
    APM_C_ERR=$'\033[31m'
fi
die() {
    log.error "$*"
    exit 1
}

# 架构：统一成 Debian 风格，仓库/包名都按它来
apm_detect_arch() {
    case "$(uname -m)" in
        x86_64 | amd64) echo amd64 ;;
        i386 | i486 | i586 | i686) echo i386 ;;
        aarch64 | arm64) echo arm64 ;;
        loongarch64 | loong64) echo loong64 ;;
        riscv64) echo riscv64 ;;
        *) uname -m ;;
    esac
}
APM_ARCH="${APM_ARCH:-$(apm_detect_arch)}"
case "$APM_ARCH" in
    loongarch64) APM_ARCH=loong64 ;;
esac

# 星火商店 APM 仓库目录名（aptss 中 STORE_URL 的取值）
apm_repo_dir_name() {
    case "$APM_ARCH" in
        amd64 | i386) echo "amd64-apm" ;;
        arm64) echo "arm64-apm" ;;
        loong64) echo "loong64-apm" ;;
        riscv64) echo "riscv64-apm" ;;
        *) echo "${APM_ARCH}-apm" ;;
    esac
}

# 把逻辑路径（/var/lib/apm/...）映射到带 APM_ROOT 的实际路径
apm_p() {
    printf '%s%s' "$APM_ROOT" "$1"
}

apm_require_root() {
    # APM_ROOT 重定向模式用于测试/离线验证，不对 root 做要求
    [ -n "${APM_ROOT:-}" ] && return 0
    if [ "$(id -u)" != "0" ]; then
        die "$(apm_t "需要 root 权限，请使用 sudo apm ..." "Root privileges required; use: sudo apm ...")"
    fi
}

apm_state_init() {
    mkdir -p "$APM_STATE_DIR" "$APM_CONF_DIR" 2>/dev/null ||
        die "$(apm_t "无法创建 APM 数据目录: $APM_STATE_DIR" "Cannot create APM data directory: $APM_STATE_DIR")"

    # 早期 2.0.x：db/lists/cache 曾直接放在 /var/lib/apm 下
    local sub
    for sub in db lists cache; do
        if [ -e "$APM_STATE_DIR/$sub" ] && [ ! -e "$APM_CONF_DIR/$sub" ]; then
            mv -f -- "$APM_STATE_DIR/$sub" "$APM_CONF_DIR/$sub" 2>/dev/null || true
        fi
    done

    APM_DB_DIR="$APM_CONF_DIR/db"
    APM_LISTS_DIR="$APM_CONF_DIR/lists"
    APM_CACHE_DIR="$APM_CONF_DIR/cache"
    # apm-repo.sh 里根据 APM_LISTS_DIR 拼出的路径也要一起更新
    APM_REPO_LIST_FILE="$APM_LISTS_DIR/aptss.list"
    APM_APTFAST_CONF="$APM_LISTS_DIR/apt-fast.conf"
    APM_INRELEASE_FILE="$APM_LISTS_DIR/InRelease"
    APM_PACKAGES_FILE="$APM_LISTS_DIR/Packages"
    APM_REPO_META="$APM_LISTS_DIR/repo.meta"
    mkdir -p "$APM_DB_DIR" "$APM_LISTS_DIR" "$APM_CACHE_DIR" 2>/dev/null ||
        die "$(apm_t "无法创建 APM 数据目录: $APM_CONF_DIR" "Cannot create APM data directory: $APM_CONF_DIR")"
    # 元数据要让普通用户也能读；root 下顺手修正旧版本留下的 0600 文件
    chmod 0755 "$APM_STATE_DIR" "$APM_CONF_DIR" "$APM_DB_DIR" "$APM_LISTS_DIR" "$APM_CACHE_DIR" 2>/dev/null || true
    local f
    for f in "$APM_REPO_LIST_FILE" "$APM_APTFAST_CONF" "$APM_INRELEASE_FILE" \
        "$APM_PACKAGES_FILE" "$APM_REPO_META"; do
        [ -e "$f" ] && chmod 0644 -- "$f" 2>/dev/null || true
    done
}

# 判断目录是否属于当前用户可写（APM_ROOT 测试场景用）
apm_state_writable() {
    [ -d "$APM_STATE_DIR" ] && [ -w "$APM_STATE_DIR" ]
}

# ---------------------------------------------------------------------------
# 并发锁
#
# 写操作（install/remove/upgrade/update/autoremove/hold/clean/ssinstall/
# ssaudit/migrate）会同时改包目录、数据库、索引和安装事务目录；两个 APM
# 同时跑会互相破坏（例如一边的回滚删掉另一边刚写入的文件）。这里用
# flock(2) 对 $APM_STATE_DIR/.lock 加排他锁：
#   * 锁由内核持有，进程退出（包括 kill -9 / 断电）时自动释放，不会留下死锁；
#   * 拿不到锁时默认一直等（带提示）；APM_LOCK_TIMEOUT=<秒> 可限制等待时间；
#   * 只读命令（list/search/show/run/launch 等）不拿锁，不会因为后台安装卡住；
#   * 锁文件常驻、不要删除：删除正在被 flock 的文件会让新进程建出第二把锁。
# 子进程会继承锁 fd，这是有意的：整个安装过程（含 ace-init）都在同一把锁里。
# ---------------------------------------------------------------------------
APM_LOCK_HELD=0
APM_LOCK_FD=""

apm_lock() {
    [ "${APM_LOCK_HELD:-0}" = "1" ] && return 0
    if ! command -v flock >/dev/null 2>&1; then
        log.debug "flock 不可用，跳过并发锁"
        return 0
    fi
    mkdir -p -- "$APM_STATE_DIR" 2>/dev/null || return 0
    local lockfile="$APM_STATE_DIR/.lock" timeout holder fd=""
    # 用动态 fd（bash 会分配 10 以上），避免和调用方的 9 等 fd 撞车；
    # 注意 2>/dev/null 只能加在命令组上，写成 `exec 9>>f 2>/dev/null` 会把
    # 整个 shell 的 stderr 永久重定向到 /dev/null。
    if ! { exec {fd}>>"$lockfile"; } 2>/dev/null; then
        log.warn "$(apm_t "无法打开并发锁文件，跳过并发保护" "Cannot open the concurrency lock file; skipping concurrency protection")"
        return 0
    fi
    chmod 0644 "$lockfile" 2>/dev/null || true

    if ! flock -n "$fd"; then
        timeout="${APM_LOCK_TIMEOUT:-0}"
        case "$timeout" in '' | *[!0-9]*) timeout=0 ;; esac
        holder="$(head -n 1 "$lockfile" 2>/dev/null)"
        log.info "$(printf "$(apm_t "另一个 APM 操作正在进行（PID %s），等待锁..." "Another APM operation is running (PID %s); waiting for the lock...")" "${holder:-?}")"
        if [ "$timeout" -gt 0 ]; then
            if ! flock -w "$timeout" "$fd"; then
                log.error "$(printf "$(apm_t "等待 APM 并发锁超时（%s 秒），请稍后重试" "Timed out waiting for the APM concurrency lock (%s s); try again later")" "$timeout")"
                eval "exec ${fd}>&-" 2>/dev/null || true
                return 1
            fi
        elif ! flock "$fd"; then
            log.error "$(apm_t "获取 APM 并发锁失败" "Failed to acquire the APM concurrency lock")"
            eval "exec ${fd}>&-" 2>/dev/null || true
            return 1
        fi
    fi

    APM_LOCK_HELD=1
    APM_LOCK_FD="$fd"
    # 把持锁进程的 PID 写在锁文件里，等待方可以显示是谁占着锁
    printf '%s\n' "$$" > "$lockfile" 2>/dev/null || true
    log.debug "已获取 APM 并发锁（PID $$，fd $fd）"
    return 0
}

# 显式释放（一般不需要：进程退出时内核会自动释放）
apm_unlock() {
    [ "${APM_LOCK_HELD:-0}" = "1" ] || return 0
    local fd="${APM_LOCK_FD:-}"
    APM_LOCK_HELD=0
    APM_LOCK_FD=""
    [ -n "$fd" ] || return 0
    flock -u "$fd" 2>/dev/null || true
    eval "exec ${fd}>&-" 2>/dev/null || true
    return 0
}

# 旧版 amber-pm-convert 会把 desktop 的 Icon= 写成
# /var/lib/apm/apm/files/ace-env/var/lib/apm/<pkg>/files/core/...
# APM 2.0 的包实际在 /var/lib/apm/<pkg>/，这里为仍有旧 Icon 引用的包
# 建兼容软链接，让主机桌面环境仍能解析旧绝对路径。
apm_compat_legacy_paths() {
    [ -n "${APM_ROOT:-}" ] || [ "$(id -u)" = "0" ] || return 0
    local legacy="${APM_ROOT}/var/lib/apm/apm/files/ace-env/var/lib/apm"
    local p target link need=0
    local -a links=()
    for p in $(apm_db_list 2>/dev/null); do
        target="${APM_ROOT}/var/lib/apm/$p"
        [ -d "$target" ] || continue
        link="$legacy/$p"
        # 不覆盖旧管理环境里真实存在的包目录
        if [ ! -e "$link" ] || [ -L "$link" ]; then
            if grep -rqs -- '^Icon=/var/lib/apm/apm/files/ace-env/var/lib/apm/' \
                "$target/entries" 2>/dev/null; then
                need=1
                links+=("$p")
            fi
        fi
    done
    if [ "$need" = "0" ]; then
        # 清理已经卸载包的旧链接
        if [ -d "$legacy" ]; then
            for link in "$legacy"/*; do
                [ -L "$link" ] || continue
                p="${link##*/}"
                apm_db_installed "$p" || rm -f -- "$link" 2>/dev/null || true
            done
        fi
        return 0
    fi
    mkdir -p "$legacy" 2>/dev/null || return 0
    for p in "${links[@]}"; do
        target="${APM_ROOT}/var/lib/apm/$p"
        link="$legacy/$p"
        if [ ! -e "$link" ] || [ -L "$link" ]; then
            ln -sfn "$target" "$link" 2>/dev/null || true
        fi
    done
}

# ---------------------------------------------------------------------------
# Debian 版本比较（等价 dpkg --compare-versions，纯 awk 实现）
# 用法：apm_vercmp A B  ->  -1 / 0 / 1
# ---------------------------------------------------------------------------
apm_vercmp() {
    awk -v a="$1" -v b="$2" '
    function _ord(c,   i) {
        # 懒加载 ASCII 码表
        if (!_ord_ready) {
            for (i = 1; i < 128; i++) _ordc[sprintf("%c", i)] = i
            _ord_ready = 1
        }
        return _ordc[c]
    }
    function order(c) {
        if (c == "") return 0
        if (c ~ /[0-9]/) return 0
        if (c ~ /[A-Za-z]/) return _ord(c)
        if (c == "~") return -1
        return _ord(c) + 256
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
                if (first == 0) first = _ord(substr(s1, i, 1)) - _ord(substr(s2, j, 1))
                i++; j++
            }
            if (i <= l1 && substr(s1, i, 1) ~ /[0-9]/) return 1
            if (j <= l2 && substr(s2, j, 1) ~ /[0-9]/) return -1
            if (first != 0) return (first < 0) ? -1 : 1
        }
        return 0
    }
    function split_ver(v,   i, p) {
        _epoch = 0
        if (match(v, /^[0-9]+:/)) {
            _epoch = substr(v, 1, RLENGTH - 1) + 0
            v = substr(v, RLENGTH + 1)
        }
        _rev = ""
        p = 0
        for (i = length(v); i > 0; i--) {
            if (substr(v, i, 1) == "-") { p = i; break }
        }
        if (p > 0) { _rev = substr(v, p + 1); v = substr(v, 1, p - 1) }
        _upstream = v
    }
    BEGIN {
        split_ver(a); ae = _epoch; au = _upstream; arev = _rev
        split_ver(b); be = _epoch; bu = _upstream; brev = _rev
        if (ae != be) { print (ae < be) ? -1 : 1; exit }
        r = verrevcmp(au, bu)
        if (r != 0) { print r; exit }
        print verrevcmp(arev, brev)
    }'
}

# 版本关系判断：apm_vercmp_ge A B
apm_vercmp_ge() { [ "$(apm_vercmp "$1" "$2")" -ge 0 ]; }
apm_vercmp_gt() { [ "$(apm_vercmp "$1" "$2")" -gt 0 ]; }

# ---------------------------------------------------------------------------
# 下载进度显示
# ---------------------------------------------------------------------------
APM_DL_TASK_INDEX=0
APM_DL_TASK_TOTAL=1
APM_DL_ACTIVE=0
# 整批任务的下载总量（字节）与已完成量，由调用方在下载前初始化。
# 有这两个值时进度条显示"整体进度"，而不是只看当前文件（否则每换一个文件就归零）。
APM_DL_PLAN_TOTAL=0
APM_DL_PLAN_DONE=0
APM_DL_LAST_PCT=0
# 单次下载涉及的源主机，便于报告"源连不上"
APM_DL_SOURCES=""

# 进度条会隐藏光标。Ctrl+C 等信号打断时脚本不一定能走到收尾代码，所以进度
# 开始时挂一个 EXIT trap，无论正常结束还是被打断都把光标恢复，避免终端里
# 光标一直消失（要 reset 或重登才能恢复）。
APM_CURSOR_HIDDEN=0

_apm_cursor_show() {
    if [ "${APM_CURSOR_HIDDEN:-0}" = "1" ]; then
        printf '\n\033[?25h' >&2
        APM_CURSOR_HIDDEN=0
    fi
}

_apm_cursor_hide() {
    [ "${APM_CURSOR_HIDDEN:-0}" = "1" ] && return 0
    _apm_dl_progress_enabled || return 0
    APM_CURSOR_HIDDEN=1
    # 先装 trap 再隐藏光标，避免刚隐藏就被信号打断的窗口期。
    # 正常结束、Ctrl+C、kill 都要把光标显示回来；信号 trap 里显式 exit，
    # 否则装了 INT trap 之后 Ctrl+C 只会执行 trap、脚本继续往下跑。
    # shellcheck disable=SC2064
    trap '_apm_cursor_show' EXIT
    trap '_apm_cursor_show; exit 130' INT
    trap '_apm_cursor_show; exit 143' TERM HUP
    printf '\033[?25l' >&2
}

_apm_dl_progress_enabled() {
    [ "${APM_NO_PROGRESS:-0}" = "1" ] && return 1
    [ -t 2 ]
}

# ---------------------------------------------------------------------------
# 步骤显示：TTY 下转圈，结束后打 ✓/✗；非 TTY 退化成普通日志行。
#
# 命令在当前 shell 里执行（像 apm_aptss_conf_load 这种会改 APM_* 变量的步骤
# 不能丢状态），输出先收集到临时文件；成功时只回放其中的 WARN 行，失败时全部回放。
# ---------------------------------------------------------------------------
_apm_spin_loop() { # 标签 父进程PID
    local label="$1" parent="$2" i=0
    local -a frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
    while kill -0 "$parent" 2>/dev/null; do
        printf '\r\033[K\033[36m%s\033[0m %s' "${frames[i]}" "$label" >&2
        i=$(( (i + 1) % 10 ))
        sleep 0.1
    done
}

apm_step() { # 标签 命令...
    local label="$1"
    shift
    local rc log spin
    if ! _apm_dl_progress_enabled; then
        printf '  %s\n' "$label" >&2
        "$@"
        return $?
    fi
    log="$(mktemp "${TMPDIR:-/tmp}/apm-step.XXXXXX" 2>/dev/null || echo /dev/null)"
    _apm_spin_loop "$label" $$ &
    spin=$!
    "$@" >"$log" 2>&1
    rc=$?
    kill "$spin" 2>/dev/null
    wait "$spin" 2>/dev/null
    printf '\r\033[K' >&2
    if [ "$rc" -eq 0 ]; then
        if [ "$log" != "/dev/null" ] && grep -q 'WARN' "$log" 2>/dev/null; then
            grep 'WARN' "$log" | sed 's/^/    /' >&2
        fi
        printf '  \033[32m✓\033[0m %s\n' "$label" >&2
    else
        printf '  \033[31m✗\033[0m %s\n' "$label" >&2
        [ "$log" != "/dev/null" ] && [ -s "$log" ] && sed 's/^/    /' "$log" >&2
    fi
    [ "$log" != "/dev/null" ] && rm -f -- "$log"
    return "$rc"
}

_apm_dl_now_ms() {
    local n
    n="$(date +%s%3N 2>/dev/null)" || n=""
    if [ -n "$n" ] && [ "$n" -eq "$n" ] 2>/dev/null; then
        printf '%s\n' "$n"
    else
        printf '%s000\n' "$(date +%s)"
    fi
}

_apm_dl_file_size() {
    stat -c '%s' -- "$1" 2>/dev/null || printf '0\n'
}

_apm_dl_term_cols() {
    local c="${COLUMNS:-}"
    if [ -z "$c" ] && command -v tput >/dev/null 2>&1; then
        c="$(tput cols 2>/dev/null || true)"
    fi
    case "$c" in
        '' | *[!0-9]*) c=80 ;;
    esac
    [ "$c" -ge 40 ] 2>/dev/null || c=80
    printf '%s\n' "$c"
}

_apm_dl_render() { # label got total servers conns done [speed]
    local label="$1" got="$2" total="$3" servers="$4" conns="$5" done="$6"
    local speed_override="${7:-}"
    local pct=0 speed=0 now dt db
    local cols max_len bar_width=0
    case "$got" in '' | *[!0-9]*) got=0 ;; esac
    case "$total" in '' | *[!0-9]*) total=0 ;; esac

    # 先用"当前文件"的字节差算速度，避免换文件时整体字节跳变导致速度异常
    if [ -n "$speed_override" ]; then
        case "$speed_override" in '' | *[!0-9]*) speed_override=0 ;; esac
        speed="$speed_override"
    else
        now="$(_apm_dl_now_ms)"
        # 换文件后第一次渲染没有上一点，直接记下来，避免出现几 MB/s 的假速度
        if [ -z "${APM_DL_LAST_BYTES:-}" ]; then
            speed=0
        else
            dt=$((now - ${APM_DL_LAST_MS:-$now}))
            db=$((got - ${APM_DL_LAST_BYTES:-0}))
            if [ "$dt" -gt 0 ] && [ "$db" -gt 0 ]; then
                speed=$((db * 1000 / dt))
            fi
        fi
        APM_DL_LAST_MS="$now"
        APM_DL_LAST_BYTES="$got"
    fi

    # 有整批任务总量时，进度条与百分比改成整体进度
    local plan_total="${APM_DL_PLAN_TOTAL:-0}"
    case "$plan_total" in '' | *[!0-9]*) plan_total=0 ;; esac
    if [ "$plan_total" -gt 0 ]; then
        local plan_done="${APM_DL_PLAN_DONE:-0}"
        case "$plan_done" in '' | *[!0-9]*) plan_done=0 ;; esac
        got=$((got + plan_done))
        total="$plan_total"
        [ "$got" -gt "$total" ] && got="$total"
    fi
    if [ "$total" -gt 0 ]; then
        pct=$((got * 100 / total))
        [ "$pct" -gt 100 ] && pct=100
        [ "$pct" -lt "${APM_DL_LAST_PCT:-0}" ] && pct="${APM_DL_LAST_PCT:-0}"
    fi
    APM_DL_LAST_PCT="$pct"

    local got_h total_h speed_h sizes
    got_h="$(apm_human_size "$got")"
    if [ "$total" -gt 0 ]; then
        total_h="$(apm_human_size "$total")"
        if [ "${got_h##* }" = "${total_h##* }" ]; then
            sizes="${got_h% *}/${total_h}"
        else
            sizes="${got_h}/${total_h}"
        fi
    else
        total_h="?"
        sizes="${got_h}/?"
    fi
    speed_h="$(apm_human_size "$speed")"

    # 标签限长，避免长包名把整行挤爆
    if [ "${#label}" -gt 18 ]; then
        label="${label:0:17}…"
    fi

    local pct_s
    if [ "$total" -gt 0 ]; then pct_s="${pct}%"; else pct_s="--%"; fi

    local suffix=""
    [ -n "$servers" ] && suffix="$(apm_t "源" "srv")${servers}"
    [ -n "$conns" ] && suffix="${suffix} $(apm_t "连" "conn")${conns}"
    [ "$done" = "1" ] && suffix="${suffix} $(apm_t "完成" "done")"
    [ "$done" = "2" ] && suffix="${suffix} $(apm_t "失败" "failed")"
    local extra="${8:-}"
    [ -n "$extra" ] && suffix="${suffix:+$suffix }$extra"

    local task=""
    if [ "${APM_DL_TASK_TOTAL:-1}" -gt 1 ] 2>/dev/null; then
        task="[${APM_DL_TASK_INDEX}/${APM_DL_TASK_TOTAL}] "
    fi
    local fixed speed_part
    speed_part="${speed_h}/s"

    cols="$(_apm_dl_term_cols)"
    max_len=$((cols - 6))
    [ "$max_len" -lt 40 ] && max_len=40

    # 空间不够时依次：去掉速度、缩短标签；优先保留进度和源/连接
    fixed="${task}${label} ${pct_s}  ${sizes}  ${speed_part}  ${suffix}"
    if [ "${#fixed}" -gt "$((max_len - 4))" ]; then
        speed_part=""
        fixed="${task}${label} ${pct_s}  ${sizes}  ${suffix}"
    fi
    if [ "${#fixed}" -gt "$((max_len - 4))" ]; then
        local over=$(( ${#fixed} - (max_len - 4) + 2 ))
        local new_len=$(( ${#label} - over ))
        [ "$new_len" -lt 4 ] && new_len=4
        label="${label:0:new_len}"
        fixed="${task}${label} ${pct_s}  ${sizes}  ${suffix}"
    fi

    # 剩余空间给进度条；空间太小就只显示百分比，不强行放进度条
    bar_width=$((max_len - ${#fixed} - 4))
    [ "$bar_width" -gt 20 ] && bar_width=20
    [ "$bar_width" -lt 8 ] && bar_width=0

    if [ "$bar_width" -gt 0 ]; then
        local bar="" empty="" filled empty_n
        filled=$((pct * bar_width / 100))
        [ "$filled" -gt "$bar_width" ] && filled="$bar_width"
        empty_n=$((bar_width - filled))
        printf -v bar '%*s' "$filled" ''
        bar="${bar// /█}"
        printf -v empty '%*s' "$empty_n" ''
        empty="${empty// /░}"
        fixed="${task}${label} ${pct_s} [${bar}${empty}] ${sizes}  ${speed_part:+${speed_part}  }${suffix}"
    else
        fixed="${task}${label} ${pct_s}  ${sizes}  ${speed_part:+${speed_part}  }${suffix}"
    fi

    # 极窄终端兜底，保证绝不换行
    if [ "${#fixed}" -gt "$max_len" ]; then
        fixed="${fixed:0:$max_len}"
    fi
    printf '\r\033[K\033[36m%s\033[0m' "$fixed" >&2
}

_apm_dl_progress_begin() { # label total servers conns [noinc]
    APM_DL_LABEL="$1"
    APM_DL_TOTAL="$2"
    APM_DL_SERVERS="$3"
    APM_DL_CONNS="$4"
    # 调用方（安装/升级/下载的主循环）在父 shell 里预先设定序号时不要重复自增，
    # 否则每个包都会显示 [1/N]
    if [ "${5:-0}" != "1" ] && [ "${APM_DL_INDEX_PRESET:-0}" != "1" ]; then
        APM_DL_TASK_INDEX=$((APM_DL_TASK_INDEX + 1))
    fi
    [ "${APM_DL_TASK_TOTAL:-0}" -ge 1 ] 2>/dev/null || APM_DL_TASK_TOTAL=1
    APM_DL_LAST_BYTES=""
    APM_DL_LAST_PCT=0
    APM_DL_LAST_MS="$(_apm_dl_now_ms)"
    APM_DL_ACTIVE=1
    _apm_cursor_hide
}

_apm_dl_progress_wait() { # pid file
    local pid="$1" file="$2" rc got
    if ! _apm_dl_progress_enabled; then
        wait "$pid"
        rc=$?
        APM_DL_ACTIVE=0
        return "$rc"
    fi
    while kill -0 "$pid" 2>/dev/null; do
        got="$(_apm_dl_file_size "$file")"
        _apm_dl_render "$APM_DL_LABEL" "$got" "$APM_DL_TOTAL" "$APM_DL_SERVERS" "$APM_DL_CONNS" 0
        sleep 0.2
    done
    wait "$pid"
    rc=$?
    got="$(_apm_dl_file_size "$file")"
    if [ "$rc" -eq 0 ]; then
        _apm_dl_render "$APM_DL_LABEL" "$got" "$APM_DL_TOTAL" "$APM_DL_SERVERS" "$APM_DL_CONNS" 1
    else
        _apm_dl_render "$APM_DL_LABEL" "$got" "$APM_DL_TOTAL" "$APM_DL_SERVERS" "$APM_DL_CONNS" 2
    fi
    _apm_cursor_show
    APM_DL_ACTIVE=0
    return "$rc"
}

# curl 后台下载：依次尝试主源和镜像；输出由调用方重定向
_apm_curl_download_worker() { # dest url...
    local dest="$1" u
    shift
    for u in "$@"; do
        rm -f -- "${dest}.part"
        # --speed-limit/--speed-time：多久没有速度就放弃，源挂住时不会一直卡着
        if curl -fL --retry "${APM_MAXRETRY:-2}" --connect-timeout "${APM_CONNECT_TIMEOUT:-30}" \
            --speed-limit 1024 --speed-time "${APM_DL_TIMEOUT:-40}" --max-time 0 \
            --user-agent "$APM_USER_AGENT" \
            --silent --show-error -o "${dest}.part" "$u"; then
            return 0
        fi
    done
    return 1
}

# aria2 RPC：取真实 completedLength / downloadSpeed / connections / numServers
_apm_free_port() {
    local p i
    for i in $(seq 1 30); do
        p=$(( (RANDOM % 40000) + 20000 ))
        if ! (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null; then
            printf '%s\n' "$p"
            return 0
        fi
    done
    printf '6800\n'
}

_apm_json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

_apm_json_field() { # json field
    printf '%s' "$1" | sed -n 's/.*"'"$2"'":"\([^"]*\)".*/\1/p'
}

# 下载失败原因：优先用 aria2 返回的 errorMessage；它为空时（aria2 只给 errorCode 的
# 情况很常见）退到 aria2 自己的日志——只有 --log 里才会记下"某个 URI 失败/errorCode"，
# 最后才用守护进程的 stderr。取不到就返回非 0，交给调用方显示"未知错误"。
_apm_dl_reason() { # 已有原因 daemon日志 aria2日志
    local have="${1:-}" logf="${2:-}" a2log="${3:-}" line=""
    [ -n "$have" ] && { printf '%s' "$have"; return 0; }
    if [ -n "$a2log" ] && [ -s "$a2log" ]; then
        line="$(awk '/\[(ERROR|WARN)\]/ { l = $0 } END { if (l != "") print l }' "$a2log" 2>/dev/null)"
        [ -n "$line" ] || line="$(tail -n 1 "$a2log" 2>/dev/null)"
        case "$line" in
            *'] '*) line="${line#*] }" ;;
        esac
        [ -n "$line" ] && { printf '%s' "$line"; return 0; }
    fi
    if [ -n "$logf" ] && [ "$logf" != "/dev/null" ] && [ -s "$logf" ]; then
        line="$(tail -n 2 "$logf" 2>/dev/null | tr '\n' ' ')"
        [ -n "$line" ] && { printf '%s' "$line"; return 0; }
    fi
    return 1
}

# 直接把 JSON 请求体发到 aria2（system.multicall 用；token 在每个子调用里）
_apm_aria2_rpc_raw() { # port 请求体
    local port="$1" body="$2"
    curl -fsS --max-time 5 -H 'Content-Type: application/json' \
        -d "$body" "http://127.0.0.1:$port/jsonrpc" 2>/dev/null
}

_apm_aria2_rpc() { # port secret method extra_params
    local port="$1" secret="$2" method="$3" extra="${4:-}"
    curl -fsS --max-time 3 -H 'Content-Type: application/json' 2>/dev/null \
        -d "{\"jsonrpc\":\"2.0\",\"id\":\"apm\",\"method\":\"$method\",\"params\":[\"token:$secret\"$extra]}" \
        "http://127.0.0.1:$port/jsonrpc"
}

# 启动 aria2c RPC 守护进程。
# 端口是随机挑的，可能与同时运行的 aptss / 另一个 apm 撞车，所以：
#   - 启动后用带 token 的 getVersion 校验，只有返回 result 的才是我们自己的实例；
#   - 校验失败就换端口重试，绝不会把别人的 RPC 当成自己的。
# 成功时设置 _APM_RPC_PORT / _APM_RPC_SECRET / _APM_RPC_PID
_apm_aria2_start_rpc() { # [并发下载数]
    local maxc="${1:-1}"
    case "$maxc" in '' | *[!0-9]*) maxc=1 ;; esac
    [ "$maxc" -ge 1 ] || maxc=1
    local attempt port secret i resp
    for ((attempt = 1; attempt <= 5; attempt++)); do
        port="$(_apm_free_port)"
        secret="apm${RANDOM}${RANDOM}$$${attempt}"
        aria2c --no-conf --enable-rpc=true --rpc-listen-all=false \
            --rpc-listen-port="$port" --rpc-secret="$secret" \
            --max-concurrent-downloads="$maxc" --summary-interval=0 \
            --console-log-level=error --file-allocation=none \
            --log="${_APM_ARIA2_LOG:-/dev/null}" --log-level=warn \
            >/dev/null 2>>"${_APM_RPC_LOG:-/dev/null}" &
        _APM_RPC_PID=$!
        _APM_RPC_PORT="$port"
        _APM_RPC_SECRET="$secret"
        for i in $(seq 1 50); do
            resp="$(_apm_aria2_rpc "$port" "$secret" aria2.getVersion "")"
            case "$resp" in
                *'"result"'*) return 0 ;;
            esac
            kill -0 "$_APM_RPC_PID" 2>/dev/null || break
            sleep 0.1
        done
        _apm_aria2_stop_rpc
    done
    return 1
}

# 停止 RPC 守护进程，退出码留在 _APM_RPC_RC（>128 表示被信号打断）
_apm_aria2_stop_rpc() {
    [ -n "${_APM_RPC_PID:-}" ] || return 0
    local i
    kill -TERM "$_APM_RPC_PID" 2>/dev/null || true
    for i in 1 2 3 4 5 6 7 8 9 10; do
        kill -0 "$_APM_RPC_PID" 2>/dev/null || break
        sleep 0.05
    done
    kill -KILL "$_APM_RPC_PID" 2>/dev/null || true
    wait "$_APM_RPC_PID" 2>/dev/null
    _APM_RPC_RC=$?
    _APM_RPC_PID=""
}

# 一组下载 URL 里的源主机（去重，诊断提示用）
_apm_dl_url_hosts() {
    local u h hosts=""
    for u in "$@"; do
        [ -n "$u" ] || continue
        h="${u#*://}"
        h="${h%%/*}"
        [ -n "$h" ] || continue
        case ", $hosts," in *", $h,"*) continue ;; esac
        hosts="${hosts:+$hosts, }$h"
    done
    printf '%s' "$hosts"
}

# ---------------------------------------------------------------------------
# aria2 只在 --log 指定的文件里记录"某个 URI 失败"（console 日志不输出），例如：
#   [ERROR] ... Download aborted. URI=http://host/path
#   Exception: ... errorCode=1 创建连接失败，原因：连接被拒绝
# 即使其它源还能继续下载，也把失败过的源提示出来，方便排查服务器问题。
_APM_ARIA2_LOG_OFFSET=0
_APM_MIRROR_REPORTED=" "

_apm_scan_aria2_log() { # 日志文件
    local f="$1"
    [ -n "$f" ] && [ -f "$f" ] || return 0
    local size out host reason
    size="$(wc -c < "$f" 2>/dev/null)" || return 0
    case "$size" in '' | *[!0-9]*) return 0 ;; esac
    [ "$size" -le "$_APM_ARIA2_LOG_OFFSET" ] && return 0
    out="$(
        tail -c "+$((_APM_ARIA2_LOG_OFFSET + 1))" "$f" 2>/dev/null | awk '
            function hostof(u,   h) {
                sub(/^[A-Za-z+.-]+:\/\//, "", u)
                sub(/\/.*$/, "", u)
                sub(/[ \t].*$/, "", u)
                return u
            }
            /URI=/ {
                line = $0
                if (line !~ /\[(ERROR|WARN)\]/ && line !~ /errorCode/) next
                u = line
                sub(/.*URI=/, "", u)
                host = hostof(u)
                if (host == "") next
                if (best[host] == "") best[host] = "连接中断"
            }
            /Exception:|errorCode=/ {
                if (host == "") next
                r = $0
                sub(/.*errorCode=[0-9]+[ \t]*/, "", r)
                sub(/^[ \t]+|[ \t]+$/, "", r)
                sub(/\r$/, "", r)
                if (r != "") best[host] = r
            }
            END { for (h in best) printf "%s\t%s\n", h, best[h] }
        '
    )"
    _APM_ARIA2_LOG_OFFSET="$size"
    while IFS=$'\t' read -r host reason; do
        [ -n "$host" ] || continue
        case "$_APM_MIRROR_REPORTED" in *" $host "*) continue ;; esac
        _APM_MIRROR_REPORTED="$_APM_MIRROR_REPORTED$host "
        log.warn "$(apm_t "源连接失败: $host（${reason:-未知原因}），其它源仍会继续下载" "Source failed: $host (${reason:-unknown}); other mirrors will continue")"
    done <<< "$out"
}

# 下载：优先 aria2c（RPC 读取真实进度），否则 curl
# ---------------------------------------------------------------------------
apm_download_one() { # url dest [label] [total]
    local url="$1" dest="$2" label="${3:-$(basename "$2")}" total="${4:-0}"
    local dir base rc pid log err started=0
    dir="$(dirname "$dest")"
    base="$(basename "$dest")"
    mkdir -p "$dir" || return 1

    # 下载源：主源 + aptss 配置里的镜像（同一文件的多服务器下载）
    local -a urls=("$url")
    local mirror
    if declare -F apm_mirror_urls >/dev/null 2>&1; then
        while IFS= read -r mirror; do
            [ -n "$mirror" ] && urls+=("$mirror")
        done < <(apm_mirror_urls "$url" 2>/dev/null)
    fi
    local servers="${#urls[@]}"


    if [ "$APM_DOWNLOAD_ENGINE" != "curl" ] && command -v aria2c >/dev/null 2>&1; then
        local split="${APM_SPLITCON:-8}"
        local maxconn="${APM_MAXCONPERSRV:-1}"
        case "$split" in '' | *[!0-9]*) split=8 ;; esac
        case "$maxconn" in '' | *[!0-9]*) maxconn=1 ;; esac
        [ "$split" -ge 1 ] || split=8
        [ "$maxconn" -ge 1 ] || maxconn=1
        if [ "$servers" -le 1 ] && [ "$maxconn" -le 1 ]; then
            maxconn="$split"
        fi

        local rpc_port rpc_secret gid resp
        local comp total_len speed conns num_servers status rpc_ok=0 i
        log="$(mktemp "${TMPDIR:-/tmp}/apm-aria2.XXXXXX" 2>/dev/null || echo /dev/null)"
        # aria2 自己的日志（记录失败的具体源），与进程 stderr 分开
        _APM_ARIA2_LOG="${log}.aria2"
        _APM_ARIA2_LOG_OFFSET=0
        _APM_MIRROR_REPORTED=" "
        # 端口冲突时 _apm_aria2_start_rpc 会自动换端口重试
        _APM_RPC_LOG="$log"
        if _apm_aria2_start_rpc; then
            rpc_ok=1
            rpc_port="$_APM_RPC_PORT"
            rpc_secret="$_APM_RPC_SECRET"
        fi
        local sources
        sources="$(_apm_dl_url_hosts "${urls[@]}")"
        APM_DL_SOURCES="$sources"

        if [ "$rpc_ok" = "1" ]; then
            local urls_json="" u
            for u in "${urls[@]}"; do
                [ -n "$urls_json" ] && urls_json+=","
                urls_json+="\"$(_apm_json_escape "$u")\""
            done
            local dir_e out_e ua_e
            dir_e="$(_apm_json_escape "$dir")"
            out_e="$(_apm_json_escape "$base")"
            ua_e="$(_apm_json_escape "$APM_USER_AGENT")"
            local opts
            opts="{\"dir\":\"$dir_e\",\"out\":\"$out_e\",\"split\":\"$split\",\"max-connection-per-server\":\"$maxconn\",\"min-split-size\":\"${APM_MINSPLITSZ:-1M}\",\"continue\":\"true\",\"check-certificate\":\"false\",\"user-agent\":\"$ua_e\",\"max-tries\":\"${APM_MAXRETRY:-2}\",\"retry-wait\":\"1\",\"connect-timeout\":\"${APM_CONNECT_TIMEOUT:-30}\",\"timeout\":\"${APM_DL_TIMEOUT:-40}\",\"stream-piece-selector\":\"${APM_PIECEALGO:-default}\",\"file-allocation\":\"none\"}"
            resp="$(_apm_aria2_rpc "$rpc_port" "$rpc_secret" aria2.addUri ",[$urls_json],$opts")"
            gid="$(_apm_json_field "$resp" result)"
        fi

        if [ "$rpc_ok" != "1" ] || [ -z "$gid" ]; then
            # 失败原因：addUri 失败时看返回体，RPC 没起来时看 aria2/守护进程日志。
            # 必须在删日志之前取，否则日志已经删了，只能报"未知错误"。
            if [ -z "$err" ] && [ "$rpc_ok" = "1" ]; then
                err="$(_apm_json_field "$resp" message)"
            fi
            err="$(_apm_dl_reason "${err:-}" "$log" "${_APM_ARIA2_LOG:-}")"
            _apm_aria2_stop_rpc
            [ "$log" != "/dev/null" ] && rm -f -- "$log" "${log}.aria2"
            log.warn "$(apm_t "aria2 RPC 初始化失败，改用 curl 下载: ${err:-未知错误}" "aria2 RPC initialization failed; falling back to curl: ${err:-unknown error}")"
        else
            _apm_dl_progress_begin "$label" "$total" "$servers" "$maxconn"
            started=1
            local finished=0 progress_closed=0 stall_start=0 stall_last_warn=0
            local stall_since="" last_comp="" abandoned=0 now_s
            local job_stall_timeout=$(( ${APM_DL_TIMEOUT:-40} * (${APM_MAXRETRY:-2} + 1) + 10 ))
            while :; do
                resp="$(_apm_aria2_rpc "$rpc_port" "$rpc_secret" aria2.tellStatus ",\"$gid\",[\"completedLength\",\"totalLength\",\"downloadSpeed\",\"connections\",\"numServers\",\"status\",\"errorMessage\"]")" || break
                comp="$(_apm_json_field "$resp" completedLength)"
                total_len="$(_apm_json_field "$resp" totalLength)"
                speed="$(_apm_json_field "$resp" downloadSpeed)"
                conns="$(_apm_json_field "$resp" connections)"
                num_servers="$(_apm_json_field "$resp" numServers)"
                status="$(_apm_json_field "$resp" status)"
                [ -n "$status" ] || break
                [ -n "$comp" ] || comp=0
                if [ -n "$total_len" ] && [ "$total_len" -gt 0 ] 2>/dev/null; then
                    total="$total_len"
                fi
                [ -n "$num_servers" ] || num_servers="$servers"
                [ -n "$conns" ] || conns="$maxconn"
                case "$status" in
                    complete | error | removed) ;;
                    *)
                        if _apm_dl_progress_enabled; then
                            _apm_dl_render "$label" "$comp" "$total" "$num_servers" "$conns" 0 "$speed"
                        fi
                        ;;
                esac
                case "$status" in
                    complete)
                        if _apm_dl_progress_enabled; then
                            _apm_dl_render "$label" "$comp" "$total" "$num_servers" "$conns" 1 "$speed"
                            _apm_cursor_show
                            progress_closed=1
                        fi
                        finished=1
                        break
                        ;;
                    error | removed)
                        if _apm_dl_progress_enabled; then
                            _apm_dl_render "$label" "$comp" "$total" "$num_servers" "$conns" 2 "$speed"
                            _apm_cursor_show
                            progress_closed=1
                        fi
                        err="$(_apm_json_field "$resp" errorMessage)"
                        break
                        ;;
                esac
                # waiting/paused 的任务还没开始下载，字节数与速度本来就是 0，
                # 不能按"没有下载数据"处理，否则会把排队中的任务误判成源不可用
                if [ "$status" != "active" ]; then
                    _apm_scan_aria2_log "$_APM_ARIA2_LOG"
                    kill -0 "$_APM_RPC_PID" 2>/dev/null || break
                    sleep 0.2
                    continue
                fi
                # 长时间没有速度：多半是源连不上，提示出来方便排查服务器
                now_s="$(date +%s)"
                case "${speed:-0}" in '' | *[!0-9]*) speed=0 ;; esac
                if [ "$speed" -eq 0 ]; then
                    [ "$stall_start" -eq 0 ] && stall_start="$now_s"
                    if [ $((now_s - stall_start)) -ge "${APM_STALL_TIMEOUT:-${APM_DL_TIMEOUT:-40}}" ] &&
                       [ $((now_s - stall_last_warn)) -ge 60 ]; then
                        stall_last_warn="$now_s"
                        log.warn "$(apm_t "已连续 $((now_s - stall_start)) 秒没有下载速度，可能有源无法连接：$label（源: ${sources:-未知}）" "No download speed for $((now_s - stall_start))s, a mirror may be unreachable: $label (sources: ${sources:-unknown})")"
                    fi
                else
                    stall_start=0
                fi
                # 日志里出现"某个源连不上"就提示（下载照常进行）
                _apm_scan_aria2_log "$_APM_ARIA2_LOG"
                # 长时间没有任何字节增长：放弃本包，避免无限等待
                now_s="$(date +%s)"
                if [ "${comp:-0}" != "${last_comp}" ]; then
                    last_comp="$comp"
                    stall_since="$now_s"
                else
                    [ -n "$stall_since" ] || stall_since="$now_s"
                    if [ $((now_s - stall_since)) -ge "$job_stall_timeout" ]; then
                        _apm_aria2_rpc "$rpc_port" "$rpc_secret" aria2.remove ",\"$gid\"" >/dev/null 2>&1
                        abandoned=1
                        log.warn "$(apm_t "$label 已 $((now_s - stall_since)) 秒没有任何下载数据，判定源不可用，放弃该包（源: ${sources:-未知}）" "$label got no data for $((now_s - stall_since))s; giving up on this package (sources: ${sources:-unknown})")"
                        break
                    fi
                fi
                kill -0 "$_APM_RPC_PID" 2>/dev/null || break
                sleep 0.2
            done
            if [ "$progress_closed" = "0" ] && _apm_dl_progress_enabled; then
                _apm_dl_render "$label" "${comp:-0}" "$total" "${num_servers:-$servers}" "${conns:-$maxconn}" 2 "${speed:-0}"
                _apm_cursor_show
            fi
            # 守护进程在我们主动收尾之前就已经消失，说明是外部信号（Ctrl+C）打断的
            local rpc_alive=1
            kill -0 "$_APM_RPC_PID" 2>/dev/null || rpc_alive=0
            _apm_aria2_stop_rpc
            # 收尾前把日志里最后一批源失败也提示出来
            _apm_scan_aria2_log "$_APM_ARIA2_LOG"
            # 没有任何字节增长：已经放弃这个包，不再回退 curl 重试
            if [ "$abandoned" = "1" ]; then
                [ "$log" != "/dev/null" ] && rm -f -- "$log" "${log}.aria2"
                rm -f -- "${dest}.aria2"
                return 1
            fi
            if [ "$finished" = "1" ] && [ -s "$dest" ]; then
                [ "$log" != "/dev/null" ] && rm -f -- "$log" "${log}.aria2"
                log.debug "aria2c 下载完成：源 ${num_servers:-$servers} 个，实际连接 ${conns:-$maxconn}"
                return 0
            fi
            # aria2 的 errorMessage（如"连接被拒绝"）比日志更有用，优先保留；
            # 为空时退到 aria2 日志/守护进程日志，别让用户只看到"未知错误"
            err="$(_apm_dl_reason "${err:-}" "$log" "${_APM_ARIA2_LOG:-}")"
            [ "$log" != "/dev/null" ] && rm -f -- "$log" "${log}.aria2"
            rm -f -- "${dest}.aria2"
            # 被信号打断（Ctrl+C）：绝不能再改用 curl 偷偷重下一遍
            if [ "$rpc_alive" = "0" ]; then
                rm -f -- "${dest}.part"
                log.warn "$(apm_t "下载已被中断: $label" "Download interrupted: $label")"
                return 130
            fi
            log.warn "$(apm_t "aria2c 下载失败，改用 curl 单线程下载: ${err:-未知错误}（源: ${sources:-未知}）" "aria2c download failed; falling back to single-thread curl: ${err:-unknown error} (sources: ${sources:-unknown})")"
        fi
    fi

    # curl：单连接，但会按顺序尝试镜像；显示 1/N 个服务器
    local curl_servers=1
    [ "$servers" -gt 1 ] && curl_servers="1/$servers"
    local noinc=0
    [ "$started" = "1" ] && noinc=1
    _apm_dl_progress_begin "$label" "$total" "$curl_servers" 1 "$noinc"
    log="$(mktemp "${TMPDIR:-/tmp}/apm-curl.XXXXXX" 2>/dev/null || echo /dev/null)"
    _apm_curl_download_worker "$dest" "${urls[@]}" >/dev/null 2>>"$log" &
    pid=$!
    _apm_dl_progress_wait "$pid" "${dest}.part"
    rc=$?
    [ "$log" != "/dev/null" ] && rm -f -- "$log" "${log}.aria2"
    if [ "$rc" -eq 0 ] && [ -s "${dest}.part" ]; then
        mv -f -- "${dest}.part" "$dest"
        return 0
    fi
    rm -f -- "${dest}.part"
    return 1
}

# 配置/列表/索引等小文件直接用 curl 下载，写入临时文件后原子替换。
# 不要用 aria2c：它带 -c 时对已存在的完整文件会跳过下载，导致配置无法更新。
apm_http_get() { # url dest [max_time] [retry]
    local url="$1" dest="$2" max_time="${3:-30}" retry="${4:-${APM_MAXRETRY:-2}}" tmp
    case "$max_time" in '' | *[!0-9]*) max_time=30 ;; esac
    case "$retry" in '' | *[!0-9]*) retry="${APM_MAXRETRY:-2}" ;; esac
    local -a copts=(-fL --retry "$retry" --retry-delay 1 \
        --connect-timeout 30 --max-time "$max_time" --user-agent "$APM_USER_AGENT")
    if [ -t 2 ]; then
        copts+=(--progress-bar)
    else
        copts+=(--silent --show-error)
    fi
    mkdir -p "$(dirname -- "$dest")" || return 1
    tmp="$(mktemp "${dest}.tmp.XXXXXX" 2>/dev/null)" || return 1
    if ! curl "${copts[@]}" -o "$tmp" "$url"; then
        rm -f -- "$tmp"
        return 1
    fi
    if [ ! -s "$tmp" ]; then
        rm -f -- "$tmp"
        return 1
    fi
    # mktemp 默认 0600；仓库元数据需要让非 root 的 apm list/download 读取
    chmod 0644 -- "$tmp" 2>/dev/null || true
    mv -f -- "$tmp" "$dest"
}

# 人类可读大小
apm_human_size() {
    awk -v s="${1:-0}" 'BEGIN {
        split("B KiB MiB GiB TiB", u, " "); i = 1
        while (s >= 1024 && i < 5) { s /= 1024; i++ }
        printf (i == 1 ? "%.0f %s" : "%.1f %s"), s, u[i]
    }'
}

# 按 APM_CACHE_MAX_MB 限制下载缓存（默认 2048MB；0 表示不限制），
# 并清掉超过 1 天的 aria2 控制文件/临时文件。多删几次下载缓存只会多花流量，
# 不会影响已安装的包。
apm_cache_prune() {
    local max_mb="${APM_CACHE_MAX_MB:-2048}" total=0 max_bytes removed=0 freed=0
    local row rest size path
    case "$max_mb" in '' | *[!0-9]*) max_mb=2048 ;; esac
    [ -d "$APM_CACHE_DIR" ] || return 0

    find "$APM_CACHE_DIR" -maxdepth 1 -type f \
        \( -name '*.aria2' -o -name '*.tmp' -o -name '.*.tmp*' \) -mtime +1 \
        -delete 2>/dev/null || true

    [ "$max_mb" -gt 0 ] || return 0
    max_bytes=$((max_mb * 1024 * 1024))
    local -a rows=()
    mapfile -t rows < <(find "$APM_CACHE_DIR" -maxdepth 1 -type f -name '*.deb' \
        -printf '%T@\t%s\t%p\n' 2>/dev/null | sort -n)
    [ ${#rows[@]} -gt 0 ] || return 0

    for row in "${rows[@]}"; do
        rest="${row#*$'\t'}"
        size="${rest%%$'\t'*}"
        case "$size" in '' | *[!0-9]*) size=0 ;; esac
        total=$((total + size))
    done
    [ "$total" -le "$max_bytes" ] && return 0

    # 从最旧的开始删（cache 只是下载副本，删了下次重新下载）
    for row in "${rows[@]}"; do
        [ "$total" -le "$max_bytes" ] && break
        rest="${row#*$'\t'}"
        size="${rest%%$'\t'*}"
        path="${row##*$'\t'}"
        case "$size" in '' | *[!0-9]*) size=0 ;; esac
        if rm -f -- "$path" 2>/dev/null; then
            total=$((total - size))
            freed=$((freed + size))
            removed=$((removed + 1))
        fi
    done
    if [ "$removed" -gt 0 ]; then
        log.info "$(printf "$(apm_t "已清理 %s 个旧缓存（释放 %s）" "Pruned %s old cached file(s) (%s freed)")" \
            "$removed" "$(apm_human_size "$freed")")"
    fi
    return 0
}
