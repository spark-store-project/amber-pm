#!/bin/bash
# =============================================================================
# tests/base-version-test.sh —— base/addon 固定版本、延迟删除和 apm gc
#
# 不需要 root，也不需要真实的 FUSE：用共享 flock 模拟正在运行的
# fuse-overlayfs，验证升级不被阻塞、旧版本保留、引用释放后由 apm gc 回收。
# =============================================================================
set -u

REPO_ROOT="$(cd -- "$(dirname -- "$(readlink -f -- "$0")")/.." && pwd)"
APM_MAIN="$REPO_ROOT/src/usr/libexec/apm/apm-main"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/apm-base-version-test.XXXXXX")"
HOLDERS=()
cleanup() {
    local p
    for p in "${HOLDERS[@]}"; do kill "$p" 2>/dev/null || true; done
    rm -rf -- "$WORK"
}
trap cleanup EXIT

ROOT="$WORK/root"
REPO="$WORK/repo"
SPARK="$WORK/spark"
mkdir -p "$ROOT" "$REPO/pool" "$SPARK" "$WORK/debs" "$WORK/homes"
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
assert_file() {
    if [ -e "$1" ]; then pass; else fail "$2（文件不存在: $1）"; fi
}
assert_no_file() {
    if [ -e "$1" ]; then fail "$2（文件仍存在: $1）"; else pass; fi
}
assert_contains() {
    case "$2" in
        *"$3"*) pass ;;
        *) fail "$1（未找到 %q）" "$3" ;;
    esac
}
state() { printf '%s\n' "$ROOT/var/lib/apm"; }

make_ar() { # 输出文件 "名称:路径"...
    local out="$1"
    shift
    {
        printf '!<arch>\n'
        local spec name file size
        for spec in "$@"; do
            name="${spec%%:*}"
            file="${spec#*:}"
            size="$(wc -c < "$file" | tr -d ' ')"
            printf '%-16s%-12s%-6s%-6s%-8s%-10s`\n' "$name" 0 0 0 100644 "$size"
            cat -- "$file"
            if [ $((size % 2)) -eq 1 ]; then printf '\n'; fi
        done
    } > "$out"
}
make_deb() { # 输出deb 包名 版本 依赖 数据目录
    local out="$1" pkg="$2" ver="$3" deps="$4" datadir="$5"
    local workdir="$WORK/debs/$pkg-$ver"
    rm -rf -- "$workdir"
    mkdir -p "$workdir/control" "$workdir/data"
    {
        printf 'Package: %s\n' "$pkg"
        printf 'Version: %s\n' "$ver"
        printf 'Architecture: all\n'
        printf 'Maintainer: APM Test <test@example.com>\n'
        printf 'Installed-Size: 1\n'
        [ -n "$deps" ] && printf 'Depends: %s\n' "$deps"
        printf 'Description: test package %s\n' "$pkg"
    } > "$workdir/control/control"
    tar -cJf "$workdir/control.tar.xz" -C "$workdir/control" .
    cp -a "$datadir"/. "$workdir/data"/
    tar -cJf "$workdir/data.tar.xz" -C "$workdir/data" .
    printf '2.0\n' > "$workdir/debian-binary"
    cp -f "$workdir/control/control" "$out.meta"
    make_ar "$out" \
        "debian-binary:$workdir/debian-binary" \
        "control.tar.xz:$workdir/control.tar.xz" \
        "data.tar.xz:$workdir/data.tar.xz"
}
mkbase() { # 版本 -> 数据目录
    local d="$WORK/data/fake-base-$1"
    rm -rf -- "$d"
    mkdir -p "$d/var/lib/apm/fake-base/files/bin" \
             "$d/var/lib/apm/fake-base/files/amber-ce-tools" \
             "$d/var/lib/apm/fake-base/files/ace-env/etc"
    printf 'fake-rootfs-%s\n' "$1" > "$d/var/lib/apm/fake-base/files/ace-env/etc/os-release"
    printf 'fake-rootfs-%s\n' "$1" | xz -c \
        > "$d/var/lib/apm/fake-base/files/ace-env.tar.xz"
    cat > "$d/var/lib/apm/fake-base/files/bin/ace-init" <<'EOS'
#!/bin/bash
exit 0
EOS
    chmod +x "$d/var/lib/apm/fake-base/files/bin/ace-init"
    printf '%s\n' "$d"
}
mkaddon() { # 版本 -> 数据目录
    local d="$WORK/data/fake-addon-$1"
    rm -rf -- "$d"
    mkdir -p "$d/var/lib/apm/fake-addon/files/core/usr/bin" \
             "$d/var/lib/apm/fake-addon/files/work" \
             "$d/var/lib/apm/fake-base/info_layer_addons.d"
    printf 'base\n' > "$d/var/lib/apm/fake-addon/info"
    printf 'addon-%s\n' "$1" > "$d/var/lib/apm/fake-addon/files/core/usr/bin/addon-tool"
    printf 'fake-addon\n' > "$d/var/lib/apm/fake-base/info_layer_addons.d/50-fake-addon"
    printf '%s\n' "$d"
}
build_packages() {
    local f
    : > "$REPO/Packages"
    for f in "$REPO"/pool/*.deb; do
        [ -e "$f" ] || continue
        local base size sha meta
        base="$(basename "$f")"
        meta="$f.meta"
        [ -f "$meta" ] || meta="$WORK/debs/$base.meta"
        [ -f "$meta" ] || continue
        sha="$(sha256sum "$f" | cut -d' ' -f1)"
        size="$(wc -c < "$f" | tr -d ' ')"
        {
            grep -vE '^(Description| .*)$' "$meta"
            printf 'Filename: ./pool/%s\n' "$base"
            printf 'Size: %s\n' "$size"
            printf 'SHA256: %s\n' "$sha"
            printf 'Description: frozen fixture for %s\n' "$base"
            printf '\n'
        } >> "$REPO/Packages"
    done
}
rebuild_repo() {
    build_packages
    xz -zc "$REPO/Packages" > "$REPO/Packages.xz"
    local sha size
    sha="$(sha256sum "$REPO/Packages.xz" | cut -d' ' -f1)"
    size="$(wc -c < "$REPO/Packages.xz" | tr -d ' ')"
    printf 'Date: %s\nSHA256:\n %s %s Packages.xz\n' \
        "$(date -R)" "$sha" "$size" > "$REPO/InRelease"
}
run_apm() {
    env -u APM_REPO_URL -u APM_STATE_DIR \
        APM_ROOT="$ROOT" \
        APM_LANG=zh \
        APM_APTFAST_LOCAL="$ROOT/etc/apm/apt-fast.conf" \
        APM_INSECURE=1 \
        APM_SPARK_URL="file://$SPARK" \
        APM_HOME_DIRS="$WORK/homes" \
        APM_NO_TRIGGERS=1 \
        APM_BASE_INIT_FORCE=0 \
        APM_DISK_CHECK=0 \
        APM_DOWNLOAD_ENGINE=curl \
        bash "$APM_MAIN" "$@" 2>&1
}
hold_lease() { # 锁文件 -> 启动共享锁进程
    local lock="$1" pid i
    bash -c 'exec 9<"$1"; flock -s 9; sleep 60' _ "$lock" >/dev/null 2>&1 &
    pid=$!
    HOLDERS+=("$pid")
    for ((i = 0; i < 50; i++)); do
        if ! flock -n -x "$lock" true 2>/dev/null; then
            printf '%s\n' "$pid"
            return 0
        fi
        sleep 0.05
    done
    return 1
}

# ---- 初始测试仓库与配置 ----
d="$(mkbase 1.0)"
make_deb "$REPO/pool/fake-base_1.0_all.deb" fake-base 1.0 "" "$d"
rebuild_repo
cat > "$SPARK/apt-fast.conf" <<'EOS'
_MAX_RETRY=1
EOS
printf "MIRRORS=(\n'file://%s/'\n)\n" "$REPO" > "$SPARK/apt-fast.conf"
printf 'deb [signed-by=/nonexistent] file://%s /\n' "$REPO" \
    > "$SPARK/apm-$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/').list"

run_apm update >/dev/null || exit 1

# ---- base：安装、升级、延迟删除 ----
out="$(run_apm install -y fake-base)"
assert_contains "安装 base" "$out" "安装 fake-base 1.0"
assert_file "$(state)/fake-base/files/ace-env-gen" "base 生成 generation 元数据"
gen1="$(cat "$(state)/fake-base/files/ace-env-gen")"
lock1="$(state)/apm-conf/base-leases/fake-base/$gen1.lock"
assert_file "$lock1" "base 生成租约文件"
assert_eq "base 当前内容" "fake-rootfs-1.0" \
    "$(cat "$(state)/fake-base/files/ace-env/etc/os-release")"

holder="$(hold_lease "$lock1")" || fail "无法模拟运行中的 base 引用"
d="$(mkbase 2.0)"
make_deb "$REPO/pool/fake-base_2.0_all.deb" fake-base 2.0 "" "$d"
rm -f "$REPO/pool/fake-base_1.0_all.deb" "$REPO/pool/fake-base_1.0_all.deb.meta"
rebuild_repo
run_apm update >/dev/null

out="$(run_apm upgrade -y)" || fail "base 升级被占用阻塞"
assert_contains "升级提示旧 base 正在使用" "$out" "仍被 1 个运行中的应用使用"
assert_eq "base 升级后当前内容" "fake-rootfs-2.0" \
    "$(cat "$(state)/fake-base/files/ace-env/etc/os-release")"
versions="$(state)/fake-base/files/ace-env-versions"
assert_file "$versions/$gen1" "旧 base rootfs 保留"
assert_eq "旧 base 内容保持为旧版本" "fake-rootfs-1.0" \
    "$(cat "$versions/$gen1/etc/os-release")"

run_apm gc >/dev/null 2>&1
assert_file "$versions/$gen1" "apm gc 不删除仍被引用的旧 base"
kill "$holder" 2>/dev/null || true
wait "$holder" 2>/dev/null || true
run_apm gc >/dev/null 2>&1
assert_no_file "$versions/$gen1" "apm gc 在引用释放后回收旧 base"
assert_no_file "$lock1" "旧 base 租约文件随版本回收"
assert_file "$(state)/fake-base/files/ace-env/etc/os-release" "当前 base 未被 gc 删除"

# 旧布局（没有 generation 文件）升级不崩，并补出 generation 元数据。
rm -f "$(state)/fake-base/files/ace-env-gen"
d="$(mkbase 3.0)"
make_deb "$REPO/pool/fake-base_3.0_all.deb" fake-base 3.0 "" "$d"
rm -f "$REPO/pool/fake-base_2.0_all.deb" "$REPO/pool/fake-base_2.0_all.deb.meta"
rebuild_repo
run_apm update >/dev/null
out="$(run_apm upgrade -y)" || fail "旧布局 base 升级失败"
assert_eq "旧布局升级后当前内容" "fake-rootfs-3.0" \
    "$(cat "$(state)/fake-base/files/ace-env/etc/os-release")"
assert_file "$(state)/fake-base/files/ace-env-gen" "旧布局升级生成 generation 元数据"
assert_no_file "$(state)/fake-base/files/ace-env-versions" "无引用时升级流程自动回收旧 generation"

# 残留租约文件（没有对应版本、也不是当前 generation）会被 gc 清掉。
mkdir -p "$(state)/apm-conf/base-leases/fake-base"
: > "$(state)/apm-conf/base-leases/fake-base/orphan.lock"
run_apm gc >/dev/null 2>&1
assert_no_file "$(state)/apm-conf/base-leases/fake-base/orphan.lock" "apm gc 清理残留租约"

# ---- addon：同样的固定版本与延迟删除 ----
d="$(mkaddon 1.0)"
make_deb "$REPO/pool/fake-addon_1.0_all.deb" fake-addon 1.0 "fake-base" "$d"
rebuild_repo
run_apm update >/dev/null
out="$(run_apm install -y fake-addon)" || fail "install addon failed"
assert_file "$(state)/fake-addon/files/core-gen" "addon 生成 generation 元数据"
agen1="$(cat "$(state)/fake-addon/files/core-gen")"
alock1="$(state)/apm-conf/base-leases/fake-addon/$agen1.lock"
assert_file "$alock1" "addon 生成租约文件"
assert_eq "addon 当前内容" "addon-1.0" \
    "$(cat "$(state)/fake-addon/files/core/usr/bin/addon-tool")"
holder="$(hold_lease "$alock1")" || fail "无法模拟运行中的 addon 引用"
d="$(mkaddon 2.0)"
make_deb "$REPO/pool/fake-addon_2.0_all.deb" fake-addon 2.0 "fake-base" "$d"
rm -f "$REPO/pool/fake-addon_1.0_all.deb" "$REPO/pool/fake-addon_1.0_all.deb.meta"
rebuild_repo
run_apm update >/dev/null
out="$(run_apm upgrade -y)" || fail "addon 升级被占用阻塞"
assert_contains "升级提示旧 addon 正在使用" "$out" "旧 addon"
assert_eq "addon 升级后当前内容" "addon-2.0" \
    "$(cat "$(state)/fake-addon/files/core/usr/bin/addon-tool")"
aversions="$(state)/fake-addon/files/core-versions"
assert_file "$aversions/$agen1" "旧 addon core 保留"
assert_eq "旧 addon 内容保持为旧版本" "addon-1.0" \
    "$(cat "$aversions/$agen1/usr/bin/addon-tool")"
run_apm gc >/dev/null 2>&1
assert_file "$aversions/$agen1" "apm gc 不删除仍被引用的旧 addon"
kill "$holder" 2>/dev/null || true
wait "$holder" 2>/dev/null || true
run_apm gc >/dev/null 2>&1
assert_no_file "$aversions/$agen1" "apm gc 在引用释放后回收旧 addon"
assert_no_file "$alock1" "旧 addon 租约文件随版本回收"

run_apm remove -y fake-addon fake-base >/dev/null 2>&1
assert_no_file "$(state)/apm-conf/base-leases/fake-addon" "卸载 addon 后清理其租约目录"
assert_no_file "$(state)/apm-conf/base-leases/fake-base" "卸载 base 后清理其租约目录"

printf '\nPASS=%s FAIL=%s\n' "$PASSED" "$FAILED"
[ "$FAILED" = 0 ]
