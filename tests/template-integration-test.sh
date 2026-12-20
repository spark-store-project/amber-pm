#!/bin/bash
# =============================================================================
# template-integration-test.sh —— entries/templates 与 entries/user-templates 集成测试
# =============================================================================
set -u

REPO_ROOT="$(cd -- "$(dirname -- "$(readlink -f -- "$0")")/.." && pwd)"
DESKTOP_FIX="$REPO_ROOT/src/usr/bin/amber-pm-desktop-fix"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/apm-template-test.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

PASSED=0
FAILED=0
pass() { PASSED=$((PASSED + 1)); }
fail() {
    FAILED=$((FAILED + 1))
    printf 'FAIL: %s\n' "$*" >&2
}
assert_file() {
    if [ -f "$1" ] && [ ! -L "$1" ]; then pass; else fail "$2（普通文件不存在: $1）"; fi
}
assert_no_file() {
    if [ -e "$1" ] || [ -L "$1" ]; then fail "$2（文件仍存在: $1）"; else pass; fi
}
assert_eq() {
    if [ "$2" = "$3" ]; then pass; else
        fail "$1"
        printf '  expected: %q\n  actual:   %q\n' "$2" "$3" >&2
    fi
}

STATE="$WORK/state"
PKG="$STATE/demo"
HOME1="$WORK/home1"
TARGET_APPS="$WORK/applications"
TARGET_ICONS="$WORK/icons"
TARGET_TEMPLATES="$WORK/usr-share-templates"
SKEL="$WORK/skel"
HOST_BIN="$WORK/bin"
FAKE_BIN="$WORK/fake-bin"

mkdir -p "$PKG/entries/templates/.source" \
         "$PKG/entries/user-templates/sub" \
         "$HOME1/.config" "$TARGET_APPS" "$TARGET_ICONS" "$TARGET_TEMPLATES" \
         "$SKEL" "$HOST_BIN" "$FAKE_BIN"
printf 'XDG_TEMPLATES_DIR="$HOME/我的模板"\n' > "$HOME1/.config/user-dirs.dirs"

printf 'desktop-entry\n' > "$PKG/entries/templates/demo.desktop"
printf 'template-doc\n' > "$PKG/entries/templates/.source/foo.doc"
printf 'user-doc\n' > "$PKG/entries/user-templates/DOC 文档.doc"
printf 'nested-doc\n' > "$PKG/entries/user-templates/sub/nested.doc"
printf 'keep-me\n' > "$TARGET_TEMPLATES/existing.desktop"
printf 'conflict\n' > "$PKG/entries/templates/existing.desktop"

cat > "$FAKE_BIN/amber-pm-cache-refresh" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$FAKE_BIN/amber-pm-cache-refresh"

run_fix() {
    PATH="$FAKE_BIN:$PATH" \
        APM_STATE_DIR="$STATE" \
        APP_TARGET_DIR="$TARGET_APPS" \
        ICON_TARGET_DIR="$TARGET_ICONS" \
        TEMPLATE_TARGET_DIR="$TARGET_TEMPLATES" \
        SKEL_DIR="$SKEL" \
        APM_HOME_DIRS="$HOME1" \
        HOST_BIN_DIR="$HOST_BIN" \
        bash "$DESKTOP_FIX" >/dev/null 2>&1
}

run_fix

assert_file "$TARGET_TEMPLATES/demo.desktop" "系统模板复制为普通文件"
assert_file "$TARGET_TEMPLATES/.source/foo.doc" "系统模板保留隐藏 .source 目录"
assert_eq "系统模板内容一致" "desktop-entry" "$(cat "$TARGET_TEMPLATES/demo.desktop")"
assert_file "$HOME1/我的模板/DOC 文档.doc" "用户模板复制到 XDG_TEMPLATES_DIR"
assert_file "$HOME1/我的模板/sub/nested.doc" "用户模板保留子目录"
assert_file "$SKEL/Templates/DOC 文档.doc" "用户模板复制到 /etc/skel"
assert_eq "已有系统模板不被覆盖" "keep-me" "$(cat "$TARGET_TEMPLATES/existing.desktop")"

MANIFEST="$STATE/apm-conf/templates/demo.list"
if [ -f "$MANIFEST" ]; then pass; else fail "模板清单不存在"; fi
for p in "$TARGET_TEMPLATES/demo.desktop" "$HOME1/我的模板/DOC 文档.doc" "$SKEL/Templates/DOC 文档.doc"; do
    if grep -Fxq -- "$p" "$MANIFEST"; then
        pass
    else
        fail "清单未记录 $p"
    fi
done

# 升级后移除一个声明：旧目标应清理，其余保留
rm -f "$PKG/entries/user-templates/sub/nested.doc"
run_fix
assert_no_file "$HOME1/我的模板/sub/nested.doc" "升级移除声明后清理旧用户模板"
assert_file "$HOME1/我的模板/DOC 文档.doc" "其余用户模板保留"

# 卸载：包目录消失后，清单中的目标应全部清理
rm -rf "$PKG"
run_fix
assert_no_file "$TARGET_TEMPLATES/demo.desktop" "卸载后清理系统模板"
assert_no_file "$TARGET_TEMPLATES/.source/foo.doc" "卸载后清理隐藏模板文件"
assert_no_file "$HOME1/我的模板/DOC 文档.doc" "卸载后清理用户模板"
assert_no_file "$SKEL/Templates/DOC 文档.doc" "卸载后清理 skel 模板"
assert_no_file "$MANIFEST" "卸载后删除模板清单"
assert_eq "未管理的系统模板继续保留" "keep-me" "$(cat "$TARGET_TEMPLATES/existing.desktop")"

printf '\n通过 %d 项，失败 %d 项\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]
