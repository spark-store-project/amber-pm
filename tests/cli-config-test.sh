#!/bin/bash
# =============================================================================
# cli-config-test.sh —— `apm cli config` 接口与用户 runtime 配置测试
#
# 不需要 root、bwrap 或 fuse-overlayfs；只验证配置解析、全景图、apply/reset
# 和缺层告警。实际 runtime plan 由 run-quoting-test.sh 覆盖。
# =============================================================================
set -u

REPO_ROOT="$(cd -- "$(dirname -- "$(readlink -f -- "$0")")/.." && pwd)"
APM_MAIN="$REPO_ROOT/src/usr/libexec/apm/apm-main"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/apm-cli-config-test.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

PASSED=0
FAILED=0
pass() { PASSED=$((PASSED + 1)); }
fail() {
    FAILED=$((FAILED + 1))
    printf 'FAIL: %s\n' "$*" >&2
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
assert_eq() {
    if [ "$2" = "$3" ]; then pass; else
        fail "$1"
        printf '  expected: %q\n  actual:   %q\n' "$2" "$3" >&2
    fi
}

STATE="$WORK/state"
XDG="$WORK/xdg"
HOME_DIR="$WORK/home"
mkdir -p "$STATE" "$XDG" "$HOME_DIR"

mkdir -p "$STATE/app/files/core" "$STATE/app/files/work" \
         "$STATE/base/files/ace-env" "$STATE/base/info_layer_addons.d" \
         "$STATE/oldaddon/files/core" "$STATE/newbase/files/ace-env" \
         "$STATE/newaddon/files/core" "$STATE/extra/files/core"
printf 'base\n' > "$STATE/app/info"
touch "$STATE/base/info_layer_addons.d/10-oldaddon"

apm() {
    env -i \
        PATH="$PATH" HOME="$HOME_DIR" TMPDIR="$WORK" \
        APM_STATE_DIR="$STATE" XDG_CONFIG_HOME="$XDG" \
        APM_LANG=en APM_INSECURE=1 \
        bash "$APM_MAIN" "$@" 2>&1
}

out="$(apm --help-cli)"
assert_contains "help-cli 列出 config show" "$out" "apm cli config show"
assert_contains "help-cli 列出 ps" "$out" "apm cli ps"
out="$(apm --help)"
assert_contains "普通 help 提到 --help-cli" "$out" "--help-cli"
assert_not_contains "普通 help 不暴露 cli config 子命令" "$out" "apm cli config show"

out="$(apm cli config show app)"
assert_contains "默认全景图包含 base 层" "$out" '"id": "base:base"'
assert_contains "默认全景图包含 addon 层" "$out" '"id": "addon:oldaddon"'
assert_contains "全景图包含默认挂载" "$out" '"id": "default:home"'
assert_contains "全景图不包含配置时 present=false" "$out" '"present": false'
assert_eq "全景图 locked 为布尔值" "true" "$(printf '%s' "$out" | jq -r '.mounts[] | select(.id=="default:root") | .locked')"

cat > "$WORK/config.json" <<'EOF'
{
  "schema": 1,
  "env": {
    "set": {"CLI_TEST_ENV": "hello", "IS_ACE_ENV": "0", "APM_PKG_NAME": "bad"},
    "unset": ["CLI_TEST_UNSET", "HOME"]
  },
  "mounts": {
    "remove": ["default:root", "default:media"],
    "add": [
      {"id": "user:tmp", "source": "/tmp", "target": "/tmp-user", "mode": "ro"}
    ],
    "order": ["default:home", "user:tmp"]
  },
  "layers": {
    "base": {"mode": "replace", "packages": ["newbase"]},
    "addons": {"add": ["newaddon"], "remove": ["oldaddon"]},
    "extra": ["extra"],
    "order": ["extra:extra", "base:newbase", "addon:newaddon"]
  }
}
EOF
out="$(apm cli config apply app "$WORK/config.json")"
assert_contains "apply 返回成功" "$out" '"applied":true'

out="$(apm cli config show app)"
assert_contains "用户 env 生效" "$out" '"CLI_TEST_ENV": "hello"'
assert_not_contains "用户 unset 生效" "$out" '"CLI_TEST_UNSET"'
assert_eq "保留变量 IS_ACE_ENV 不可覆盖" "1" "$(printf '%s' "$out" | jq -r '.environment.IS_ACE_ENV')"
assert_eq "保留变量 HOME 不可取消" "false" "$(printf '%s' "$out" | jq -r '.environment | has("HOME")')"
assert_contains "保留变量给出 warning" "$out" "Reserved environment variable"
assert_contains "base replace 生效" "$out" '"id": "base:newbase"'
assert_not_contains "旧 base 被替换" "$out" '"id": "base:base"'
assert_not_contains "旧 addon 被移除" "$out" '"id": "addon:oldaddon"'
assert_contains "用户 addon 生效" "$out" '"id": "addon:newaddon"'
assert_contains "用户 extra 生效" "$out" '"id": "extra:extra"'
assert_contains "用户挂载生效" "$out" '"id": "user:tmp"'
assert_contains "受保护的默认挂载不可移除" "$out" "Protected mount cannot be removed: default:root"
assert_not_contains "普通默认挂载可移除" "$out" '"id": "default:media"'
next_after_home="$(printf '%s' "$out" | jq -r '[.mounts[].id] | index("default:home") as $h | .[$h+1]')"
assert_eq "用户挂载顺序可调整" "user:tmp" "$next_after_home"

out="$(apm cli config validate app)"
assert_contains "validate 返回 valid=true" "$out" '"valid":true'

printf '{bad json\n' > "$WORK/bad.json"
if apm cli config apply app "$WORK/bad.json" >/dev/null; then
    fail "无效配置不应 apply 成功"
else
    pass
fi
out="$(apm cli config show app)"
assert_contains "无效 apply 不覆盖旧配置" "$out" '"CLI_TEST_ENV": "hello"'

cat > "$WORK/missing.json" <<'EOF'
{"schema":1,"layers":{"base":{"mode":"replace","packages":["does-not-exist"]}}}
EOF
apm cli config apply app "$WORK/missing.json" >/dev/null
out="$(apm cli config show app)"
assert_contains "缺失 base 给出 warning" "$out" "does-not-exist"
assert_contains "全部 base 缺失时保留默认 base" "$out" '"id": "base:base"'

out="$(apm cli config reset app)"
assert_contains "reset 返回成功" "$out" '"reset":true'
out="$(apm cli config show app)"
assert_contains "reset 后恢复默认 base" "$out" '"id": "base:base"'
out="$(apm cli config path app)"
assert_contains "path 返回配置文件路径" "$out" "apm/packages/app/config.json"

printf '\n通过 %d 项，失败 %d 项\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]
