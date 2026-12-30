#!/bin/bash
# =============================================================================
# cli-query-test.sh —— `apm cli` 机器可读查询接口测试
#
# 验证 capabilities/list/show/search/entries 的 JSON 结构、字段值和错误处理；
# 这些接口供星火商店等外部调用方使用，不依赖人类可读输出格式。
# =============================================================================
set -u

REPO_ROOT="$(cd -- "$(dirname -- "$(readlink -f -- "$0")")/.." && pwd)"
APM_MAIN="$REPO_ROOT/src/usr/libexec/apm/apm-main"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/apm-cli-query-test.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

PASSED=0
FAILED=0
pass() { PASSED=$((PASSED + 1)); }
fail() {
    FAILED=$((FAILED + 1))
    printf 'FAIL: %s\n' "$*" >&2
}
assert_eq() {
    if [ "$2" = "$3" ]; then pass; else
        fail "$1"
        printf '  expected: %q\n  actual:   %q\n' "$2" "$3" >&2
    fi
}
assert_contains() {
    case "$2" in
        *"$3"*) pass ;;
        *) fail "$1（未找到 %q）" "$3" ;;
    esac
}
assert_not_contains() {
    case "$2" in
        *"$3"*) fail "$1（意外出现 %q）" "$3" ;;
        *) pass ;;
    esac
}

ROOT="$WORK/root"
STATE="$ROOT/var/lib/apm"
HOME_DIR="$WORK/home"
mkdir -p "$STATE/apm-conf/lists" "$STATE/apm-conf/db/fake-app" \
         "$STATE/apm-conf/db/local-only" "$STATE/local-only" \
         "$STATE/fake-app/entries/applications" \
         "$STATE/fake-app/entries/icons/hicolor/48x48/apps" \
         "$STATE/fake-app/entries/bin" "$HOME_DIR"

printf 'Package: fake-app\nVersion: 1.0\nArchitecture: all\nDepends: fake-base, libfoo (>= 1.0)\nDescription: A fake application for testing\n long description line\n\nPackage: fake-base\nVersion: 1.0\nArchitecture: all\nDescription: Base package\n' \
    > "$STATE/apm-conf/lists/Packages"
printf 'Package: fake-app\nVersion: 1.0\nArchitecture: all\nAuto: 0\nHeld: 0\n' \
    > "$STATE/apm-conf/db/fake-app/status"
printf 'Package: local-only\nVersion: 0.9\nArchitecture: all\nAuto: 0\nHeld: 0\n' \
    > "$STATE/apm-conf/db/local-only/status"
cat > "$STATE/fake-app/entries/applications/fake-app.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Fake App
Icon=fake-app
Exec=fake-app %U
EOF
touch "$STATE/fake-app/entries/icons/hicolor/48x48/apps/fake-app.png"
printf '#!/bin/sh\n' > "$STATE/fake-app/entries/bin/fake-app"

apm() {
    env -i \
        PATH="$PATH" HOME="$HOME_DIR" TMPDIR="$WORK" \
        APM_ROOT="$ROOT" APM_LANG=en APM_INSECURE=1 \
        bash "$APM_MAIN" "$@" 2>&1
}

out="$(apm cli capabilities)"
assert_eq "capabilities schema" "1" "$(printf '%s' "$out" | jq -r '.schema')"
assert_contains "capabilities 列出 list" "$out" '"list"'
assert_contains "capabilities 列出版本" "$out" '"apm_version"'
assert_contains "capabilities 列出 ps" "$out" '"ps"'
assert_contains "capabilities 列出 stop" "$out" '"stop"'
assert_contains "capabilities 列出 kill" "$out" '"kill"'

out="$(apm cli list --installed)"
assert_eq "list JSON schema" "1" "$(printf '%s' "$out" | jq -r '.schema')"
assert_eq "list mode" "installed" "$(printf '%s' "$out" | jq -r '.mode')"
assert_eq "list 已安装包数量" "2" "$(printf '%s' "$out" | jq -r '.packages | length')"
assert_eq "list 仓库包标记 installed" "true" \
    "$(printf '%s' "$out" | jq -r '.packages[] | select(.name=="fake-app") | .installed')"
assert_eq "list 仓库包版本" "1.0" \
    "$(printf '%s' "$out" | jq -r '.packages[] | select(.name=="fake-app") | .candidate_version')"
assert_eq "list 本地包标记 local" "true" \
    "$(printf '%s' "$out" | jq -r '.packages[] | select(.name=="local-only") | .local')"
assert_eq "list 本地包仓库为 null" "null" \
    "$(printf '%s' "$out" | jq -r '.packages[] | select(.name=="local-only") | .repository')"
assert_not_contains "list 输出没有终端颜色" "$out" $'\033['

out="$(apm cli list --upgradable)"
assert_eq "upgradable 为空" "0" "$(printf '%s' "$out" | jq -r '.packages | length')"

out="$(apm cli show fake-app)"
assert_eq "show 包数量" "1" "$(printf '%s' "$out" | jq -r '.packages | length')"
assert_eq "show 描述合并续行" "A fake application for testing long description line" \
    "$(printf '%s' "$out" | jq -r '.packages[0].description')"
assert_eq "show 架构" "all" "$(printf '%s' "$out" | jq -r '.packages[0].architecture')"
assert_eq "show 安装版本" "1.0" "$(printf '%s' "$out" | jq -r '.packages[0].installed_version')"
assert_eq "show 保留控制字段" "fake-base, libfoo (>= 1.0)" \
    "$(printf '%s' "$out" | jq -r '.packages[0].fields.Depends')"

out="$(apm cli search fake)"
assert_eq "search 命中仓库包" "true" \
    "$(printf '%s' "$out" | jq -r '.packages[] | select(.name=="fake-app") | .installed')"
assert_contains "search 包含描述" "$out" "A fake application for testing"
assert_not_contains "search 输出没有终端颜色" "$out" $'\033['

out="$(apm cli entries fake-app)"
assert_eq "entries 包数量" "1" "$(printf '%s' "$out" | jq -r '.packages | length')"
assert_eq "entries 应用数量" "1" "$(printf '%s' "$out" | jq -r '.packages[0].applications | length')"
assert_eq "entries 应用名称" "Fake App" "$(printf '%s' "$out" | jq -r '.packages[0].applications[0].name')"
assert_eq "entries 应用图标名" "fake-app" "$(printf '%s' "$out" | jq -r '.packages[0].applications[0].icon')"
assert_contains "entries 包含图标路径" "$out" "entries/icons/hicolor/48x48/apps/fake-app.png"
assert_contains "entries 包含主机命令路径" "$out" "entries/bin/fake-app"

out="$(apm cli entries fake-app local-only)"
assert_eq "entries 支持多个包" "2" "$(printf '%s' "$out" | jq -r '.packages | length')"

if apm cli list --bogus >/dev/null; then
    fail "未知选项应失败"
else
    pass
fi
if apm cli entries missing-pkg >/dev/null; then
    fail "未安装包的 entries 应失败"
else
    pass
fi

printf '\n通过 %d 项，失败 %d 项\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]
