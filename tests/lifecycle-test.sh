#!/bin/bash
# =============================================================================
# tests/lifecycle-test.sh —— apm ps / stop / kill 的用户 systemd scope 回归测试
#
# 不需要真实 systemd：用假 systemctl 记录命令、模拟 scope 状态。
# 验证：
#   * 没有可用 systemd 用户实例时命令明确失败，不做 /proc 降级；
#   * 实例元数据能列出，失效元数据会被清理；
#   * stop / kill 能按实例 ID、scope 或包名解析目标，并调用 systemctl；
#   * apm cli ps/stop/kill 输出结构化 JSON，capabilities 列出这些命令。
# =============================================================================
set -u

REPO_ROOT="$(cd -- "$(dirname -- "$(readlink -f -- "$0")")/.." && pwd)"
APM_MAIN="$REPO_ROOT/src/usr/libexec/apm/apm-main"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/apm-lifecycle-test.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$*" >&2; }
assert_eq() {
    if [ "$2" = "$3" ]; then ok; else
        bad "$1"; printf '  expected: %q\n  actual:   %q\n' "$2" "$3" >&2
    fi
}
assert_contains() {
    case "$2" in
        *"$3"*) ok ;;
        *) bad "$1（未找到 $(printf %q "$3")）" ;;
    esac
}
assert_not_contains() {
    case "$2" in
        *"$3"*) bad "$1（不应出现 $(printf %q "$3")）" ;;
        *) ok ;;
    esac
}
assert_file() { if [ -e "$2" ]; then ok; else bad "$1"; fi; }
assert_no_file() { if [ ! -e "$2" ]; then ok; else bad "$1"; fi; }

mkdir -p "$WORK/bin" "$WORK/runtime/apm/instances" "$WORK/state" "$WORK/root"

cat > "$WORK/bin/systemctl" <<'STUB'
#!/bin/bash
log() {
    [ -n "${FAKE_SYSTEMD_LOG:-}" ] || return 0
    printf '%s\n' "$*" >> "$FAKE_SYSTEMD_LOG"
}
[ "${FAKE_SYSTEMD_AVAILABLE:-1}" = "1" ] || exit 1
case "${1:-}" in
    --user) shift ;;
    *) exit 1 ;;
esac
state="${FAKE_SYSTEMD_STATE:-}"
unit=""
for arg in "$@"; do
    unit="$arg"
done
case "${1:-}" in
    show-environment)
        exit 0
        ;;
    is-active)
        if [ -n "${2:-}" ] && [ -n "$state" ] && [ -f "$state/$2" ]; then
            printf 'active\n'
            exit 0
        fi
        printf 'inactive\n'
        exit 3
        ;;
    stop)
        log "stop $unit"
        [ -n "$state" ] && rm -f -- "$state/$unit"
        exit 0
        ;;
    kill)
        log "kill $*"
        exit 0
        ;;
    show)
        printf 'ControlGroup=\n'
        exit 0
        ;;
    cat)
        exit 1
        ;;
    *)
        exit 1
        ;;
esac
STUB
chmod +x "$WORK/bin/systemctl"

export XDG_RUNTIME_DIR="$WORK/runtime"
export APM_ROOT="$WORK/root"
export APM_LANG=zh
export FAKE_SYSTEMD_STATE="$WORK/state"
unset APM_LIFECYCLE
export PATH="$WORK/bin:$PATH"

instances="$WORK/runtime/apm/instances"

new_meta() { # 文件 id package scope 启动指令
    printf 'version=1\nid=%s\npackage=%s\nscope=%s\nstarted=%s\nlauncher_pid=%s\ncommand=%s\n' \
        "$2" "$3" "$4" "$(date +%s)" "9999999" "${5:-}" > "$1"
}
set_scope_active() { : > "$WORK/state/$1"; }

run_apm() {
    env -u APM_LIFECYCLE bash "$APM_MAIN" "$@" 2>&1
}

# --- 1. systemd 用户实例不可用：不提供命令，不做降级 ---------------------
out="$(FAKE_SYSTEMD_AVAILABLE=0 run_apm ps)"
rc=$?
assert_eq "无 user systemd 时 apm ps 失败" "1" "$rc"
assert_contains "无 user systemd 时提示不可用" "$out" "systemd"

out="$(FAKE_SYSTEMD_AVAILABLE=0 run_apm stop abc12345)"
rc=$?
assert_eq "无 user systemd 时 apm stop 失败" "1" "$rc"
assert_contains "无 user systemd 时 stop 提示不可用" "$out" "systemd"

out="$(FAKE_SYSTEMD_AVAILABLE=0 run_apm cli ps)"
rc=$?
assert_eq "无 user systemd 时 apm cli ps 失败" "1" "$rc"
assert_contains "无 user systemd 时 cli ps 提示不可用" "$out" "systemd"

out="$(FAKE_SYSTEMD_AVAILABLE=0 run_apm --help)"
assert_not_contains "无 user systemd 时帮助不列出 ps" "$out" "列出正在运行的 APM 实例"
out="$(run_apm --help)"
assert_contains "有 user systemd 时帮助列出 ps" "$out" "列出正在运行的 APM 实例"

mkdir -p "$WORK/root/etc/apm"
printf 'APM_LIFECYCLE=0\n' > "$WORK/root/etc/apm/apm.conf"
out="$(run_apm ps)"
rc=$?
assert_eq "配置文件 APM_LIFECYCLE=0 时 ps 失败" "1" "$rc"
rm -f "$WORK/root/etc/apm/apm.conf"

# --- 2. ps 列出运行实例；失效元数据清理 ----------------------------------
export FAKE_SYSTEMD_LOG="$WORK/systemctl.log"
: > "$FAKE_SYSTEMD_LOG"
new_meta "$instances/aaaa1111.meta" aaaa1111 test-app apm-aaaa1111.scope "/bin/sleep 10 --flag"
new_meta "$instances/bbbb2222.meta" bbbb2222 stale-app apm-bbbb2222.scope
set_scope_active apm-aaaa1111.scope
out="$(run_apm ps)"
rc=$?
assert_eq "apm ps 返回 0" "0" "$rc"
assert_contains "apm ps 列出实例 ID" "$out" "aaaa1111"
assert_contains "apm ps 列出包名" "$out" "test-app"
assert_contains "apm ps 列出状态" "$out" "active"
assert_contains "apm ps 列出启动指令" "$out" "/bin/sleep 10 --flag"
assert_not_contains "apm ps 忽略失效 scope" "$out" "bbbb2222"
assert_no_file "apm ps 清理失效元数据" "$instances/bbbb2222.meta"

# --- 2.1 api 能力与 cli ps JSON ------------------------------------------
out="$(run_apm cli capabilities)"
rc=$?
assert_eq "apm cli capabilities 返回 0" "0" "$rc"
assert_contains "capabilities 列出 ps" "$out" '"ps"'
assert_contains "capabilities 列出 stop" "$out" '"stop"'
assert_contains "capabilities 列出 kill" "$out" '"kill"'

out="$(run_apm cli ps)"
rc=$?
assert_eq "apm cli ps 返回 0" "0" "$rc"
assert_eq "apm cli ps schema" "1" "$(printf '%s' "$out" | jq -r '.schema')"
assert_eq "apm cli ps command" "ps" "$(printf '%s' "$out" | jq -r '.command')"
assert_eq "apm cli ps 实例数" "1" "$(printf '%s' "$out" | jq -r '.instances | length')"
assert_eq "apm cli ps 实例 ID" "aaaa1111" "$(printf '%s' "$out" | jq -r '.instances[0].id')"
assert_eq "apm cli ps 包名" "test-app" "$(printf '%s' "$out" | jq -r '.instances[0].package')"
assert_eq "apm cli ps 状态" "active" "$(printf '%s' "$out" | jq -r '.instances[0].state')"
assert_eq "apm cli ps 启动指令" "/bin/sleep 10 --flag" \
    "$(printf '%s' "$out" | jq -r '.instances[0].command')"
assert_eq "apm cli ps pids 数组" "array" \
    "$(printf '%s' "$out" | jq -r '.instances[0].pids | type')"

# --- 3. stop 按包名停止；结束后删除元数据 ---------------------------------
: > "$FAKE_SYSTEMD_LOG"
out="$(run_apm stop test-app)"
rc=$?
assert_eq "apm stop 包名返回 0" "0" "$rc"
assert_contains "apm stop 调用 systemctl stop" "$(cat "$FAKE_SYSTEMD_LOG")" "stop apm-aaaa1111.scope"
assert_contains "apm stop 输出已停止" "$out" "已停止"
assert_no_file "apm stop 结束清理元数据" "$instances/aaaa1111.meta"

# --- 3.1 cli stop ---------------------------------------------------------
new_meta "$instances/dddd4444.meta" dddd4444 cli-stop-app apm-dddd4444.scope "/bin/sleep 20"
set_scope_active apm-dddd4444.scope
: > "$FAKE_SYSTEMD_LOG"
out="$(run_apm cli stop cli-stop-app)"
rc=$?
assert_eq "apm cli stop 返回 0" "0" "$rc"
assert_eq "apm cli stop command" "stop" "$(printf '%s' "$out" | jq -r '.command')"
assert_eq "apm cli stop 结果 ID" "dddd4444" "$(printf '%s' "$out" | jq -r '.results[0].id')"
assert_eq "apm cli stop success" "true" "$(printf '%s' "$out" | jq -r '.results[0].success')"
assert_no_file "apm cli stop 清理元数据" "$instances/dddd4444.meta"

# --- 4. kill -9 按实例 ID 发送 SIGKILL ------------------------------------
new_meta "$instances/cccc3333.meta" cccc3333 kill-app apm-cccc3333.scope
set_scope_active apm-cccc3333.scope
: > "$FAKE_SYSTEMD_LOG"
out="$(run_apm kill -9 cccc3333)"
rc=$?
assert_eq "apm kill -9 返回 0" "0" "$rc"
assert_contains "apm kill 调用 systemctl kill" "$(cat "$FAKE_SYSTEMD_LOG")" "kill --kill-who=all --signal=SIGKILL apm-cccc3333.scope"
assert_contains "apm kill 输出信号" "$out" "SIGKILL"

# --- 4.1 cli kill ---------------------------------------------------------
new_meta "$instances/eeee5555.meta" eeee5555 cli-kill-app apm-eeee5555.scope "/bin/sleep 30"
set_scope_active apm-eeee5555.scope
: > "$FAKE_SYSTEMD_LOG"
out="$(run_apm cli kill -9 eeee5555)"
rc=$?
assert_eq "apm cli kill 返回 0" "0" "$rc"
assert_eq "apm cli kill command" "kill" "$(printf '%s' "$out" | jq -r '.command')"
assert_eq "apm cli kill signal" "SIGKILL" "$(printf '%s' "$out" | jq -r '.signal')"
assert_eq "apm cli kill success" "true" "$(printf '%s' "$out" | jq -r '.results[0].success')"
assert_contains "apm cli kill 调用 systemctl kill" "$(cat "$FAKE_SYSTEMD_LOG")" \
    "kill --kill-who=all --signal=SIGKILL apm-eeee5555.scope"

: > "$FAKE_SYSTEMD_LOG"
out="$(run_apm cli kill --signal=TERM apm-eeee5555.scope)"
rc=$?
assert_eq "apm cli kill 指定信号返回 0" "0" "$rc"
assert_eq "apm cli kill 指定信号" "TERM" "$(printf '%s' "$out" | jq -r '.signal')"
assert_contains "apm cli kill 传指定信号" "$(cat "$FAKE_SYSTEMD_LOG")" \
    "--signal=TERM apm-eeee5555.scope"

# --- 5. kill --signal 按 scope 名发送指定信号 ------------------------------
: > "$FAKE_SYSTEMD_LOG"
out="$(run_apm kill --signal=TERM apm-cccc3333.scope)"
rc=$?
assert_eq "apm kill scope 返回 0" "0" "$rc"
assert_contains "apm kill 传指定信号" "$(cat "$FAKE_SYSTEMD_LOG")" "--signal=TERM apm-cccc3333.scope"

# --- 6. 找不到实例 --------------------------------------------------------
out="$(run_apm stop aaaa1111)"
rc=$?
assert_eq "apm stop 不存在实例失败" "1" "$rc"
assert_contains "apm stop 不存在实例提示" "$out" "找不到"

printf '\nPASS=%d FAIL=%d\n' "$PASS" "$FAIL"
[ "$FAIL" = "0" ]
