#!/bin/bash
# =============================================================================
# tests/native-pkg-test.sh —— 原生包管理（不依赖 apt/dpkg）回归测试
#
# 用一个本地假仓库（file://）和脚本生成的 .deb 覆盖：
#   仓库索引/aptss 配置读取、依赖解析、安装/升级/卸载、addons 登记、
#   路径越界拒绝与强制安装、hold、autoremove、ssinstall/ssaudit、
#   迁移旧管理环境、apm debug、多包 aria2 批量下载与 host-spawn 的 GUI 生命周期。
#
# 用法：bash tests/native-pkg-test.sh
# 不需要 root，也不需要真实的 bwrap/fuse-overlayfs/apt/dpkg。
# =============================================================================
set -u
# 测试中不创建真实的 systemd 用户 scope；生命周期另有专门测试。
export APM_LIFECYCLE=0

REPO_ROOT="$(cd -- "$(dirname -- "$(readlink -f -- "$0")")/.." && pwd)"
APM_MAIN="$REPO_ROOT/src/usr/libexec/apm/apm-main"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/apm-native-test.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

ROOT="$WORK/root"
REPO="$WORK/repo"
SPARK="$WORK/spark"
HOMES="$WORK/homes/user1"
mkdir -p "$ROOT" "$REPO/pool" "$SPARK" "$HOMES" "$WORK/debs"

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
assert_file() {
    if [ -e "$1" ]; then pass; else fail "$2（文件不存在: $1）"; fi
}
assert_no_file() {
    if [ -e "$1" ]; then fail "$2（文件仍存在: $1）"; else pass; fi
}
assert_no_link() {
    if [ -L "$1" ]; then fail "$2（链接仍存在: $1）"; else pass; fi
}

# ---------------------------------------------------------------------------
# host-spawn lifecycle regression: the transient systemd scope must not kill a
# GUI application spawned by xdg-open/gio after the short-lived opener exits.
# ---------------------------------------------------------------------------
HOST_SPAWN="$REPO_ROOT/src/var/lib/apm/apm/files/amber-ce-tools/bin-override/host-spawn"
mkdir -p "$WORK/fakebin"
cat > "$WORK/fakebin/systemd-run" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" > "$APM_SYSTEMD_RUN_ARGS"
# The real host-spawn appends: -- /usr/bin/env COMMAND ...
while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do shift; done
[ "$#" -gt 0 ] || exit 99
shift
exec "$@"
EOF
chmod +x "$WORK/fakebin/systemd-run"
APM_SYSTEMD_RUN_ARGS="$WORK/systemd-run.args" PATH="$WORK/fakebin:$PATH" \
    "$HOST_SPAWN" /bin/true >/dev/null 2>&1
assert_contains "host-spawn 保留 GUI 子进程生命周期" "$(cat "$WORK/systemd-run.args")" "--property=KillMode=process"

# 容器内 bin-override/apm：警告并转发参数给主机 APM（通过 host-spawn）
APM_WRAPPER="$REPO_ROOT/src/var/lib/apm/apm/files/amber-ce-tools/bin-override/apm"
assert_file "$APM_WRAPPER" "容器内 apm 包装脚本存在"
cat > "$WORK/fakebin/host-spawn" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" > "$APM_WRAPPER_ARGS"
EOF
chmod +x "$WORK/fakebin/host-spawn"
wrapper_out="$(APM_WRAPPER_ARGS="$WORK/apm-wrapper.args" PATH="$WORK/fakebin:$PATH" \
    "$APM_WRAPPER" list --installed 2>"$WORK/apm-wrapper.err")"
assert_eq "容器内 apm 包装透传参数给主机 APM" "apm list --installed" \
    "$(cat "$WORK/apm-wrapper.args" 2>/dev/null)"
assert_contains "容器内 apm 包装提示使用的是主机 APM" \
    "$(cat "$WORK/apm-wrapper.err" 2>/dev/null)" "主机 APM"
assert_eq "容器内 apm 包装的 WARN 不写入 stdout" "" "$wrapper_out"

# ---------------------------------------------------------------------------
# 构造 .deb（ar + tar -J，不依赖 dpkg-deb/ar 命令）
# ---------------------------------------------------------------------------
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

make_deb() { # 输出deb 包名 版本 依赖 数据目录 [额外control行] [架构]
    local out="$1" pkg="$2" ver="$3" deps="$4" datadir="$5"
    local extra="${6:-}" arch="${7:-all}"
    local workdir="$WORK/debs/$pkg-$ver"
    rm -rf -- "$workdir"
    mkdir -p "$workdir/control" "$workdir/data"
    {
        printf 'Package: %s\n' "$pkg"
        printf 'Version: %s\n' "$ver"
        printf 'Architecture: %s\n' "$arch"
        printf 'Maintainer: APM Test <test@example.com>\n'
        printf 'Installed-Size: 1\n'
        [ -n "$deps" ] && printf 'Depends: %s\n' "$deps"
        printf 'Description: test package %s\n' "$pkg"
        [ -n "$extra" ] && printf '%s\n' "$extra"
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

pkg_data() { # 包名 -> 输出数据目录路径（自动创建）
    local d="$WORK/data/$1"
    mkdir -p "$d/var/lib/apm/$1"
    printf '%s\n' "$d"
}

# ---- fake-base（base 包：带 rootfs tarball 和 ace-init） ----
d="$(pkg_data fake-base)"
mkdir -p "$d/var/lib/apm/fake-base/files/bin" "$d/var/lib/apm/fake-base/files/amber-ce-tools" \
         "$d/var/lib/apm/fake-base/files/ace-env/etc"
printf 'fake-rootfs\n' > "$d/var/lib/apm/fake-base/files/ace-env/etc/os-release"
printf 'this-is-a-fake-rootfs\n' | xz -c > "$d/var/lib/apm/fake-base/files/ace-env.tar.xz"
cat > "$d/var/lib/apm/fake-base/files/bin/ace-init" <<'EOF'
#!/bin/bash
echo "fake ace-init for $PACKAGE_NAME" > "$APM_TEST_INIT_MARKER"
exit 0
EOF
chmod +x "$d/var/lib/apm/fake-base/files/bin/ace-init"
# 模拟 umask 002 打出来的 deb：顶层目录是 0775、时间戳是打包时间
chmod 0775 "$d/var" "$d/var/lib"
touch -d '2021-06-07 08:09:10' "$d/var" "$d/var/lib"
make_deb "$REPO/pool/fake-base_1.0_all.deb" fake-base 1.0 "" "$d"

# ---- fake-app 1.0（依赖 base） ----
d="$(pkg_data fake-app)"
mkdir -p "$d/var/lib/apm/fake-app/files/core/opt/fake" \
         "$d/var/lib/apm/fake-app/entries/applications"
printf 'base\n' > "$d/var/lib/apm/fake-app/info"
printf '1.0\n' > "$d/var/lib/apm/fake-app/files/core/opt/fake/version.txt"
printf 'old\n' > "$d/var/lib/apm/fake-app/files/core/opt/fake/only-in-1.0"
cat > "$d/var/lib/apm/fake-app/entries/applications/fake-app.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Fake App
Icon=/var/lib/apm/apm/files/ace-env/var/lib/apm/fake-app/files/core/icon.png
Exec=apm run fake-app /opt/fake/fake-app
EOF
chmod 0775 "$d/var" "$d/var/lib"
touch -d '2021-06-07 08:09:10' "$d/var" "$d/var/lib"
# 新目录仍要沿用包内权限（不能一律按 umask 生成）
chmod 0750 "$d/var/lib/apm/fake-app"
make_deb "$REPO/pool/fake-app_1.0_all.deb" fake-app 1.0 "fake-base" "$d"

# ---- fake-app 2.0（升级：去掉 only-in-1.0，新增 only-in-2.0） ----
rm -rf "$WORK/data/fake-app"
d="$(pkg_data fake-app)"
mkdir -p "$d/var/lib/apm/fake-app/files/core/opt/fake" \
         "$d/var/lib/apm/fake-app/entries/applications"
printf 'base\n' > "$d/var/lib/apm/fake-app/info"
printf '2.0\n' > "$d/var/lib/apm/fake-app/files/core/opt/fake/version.txt"
printf 'new\n' > "$d/var/lib/apm/fake-app/files/core/opt/fake/only-in-2.0"
cat > "$d/var/lib/apm/fake-app/entries/applications/fake-app.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Fake App
Icon=/var/lib/apm/apm/files/ace-env/var/lib/apm/fake-app/files/core/icon.png
Exec=apm run fake-app /opt/fake/fake-app
EOF
make_deb "$WORK/debs/fake-app_2.0_all.deb" fake-app 2.0 "fake-base" "$d"

# ---- fake-addon（写 <base>/info_layer_addons.d 登记） ----
d="$(pkg_data fake-addon)"
mkdir -p "$d/var/lib/apm/fake-addon/files/core/usr/bin" \
         "$d/var/lib/apm/fake-base/info_layer_addons.d"
printf 'base\n' > "$d/var/lib/apm/fake-addon/info"
printf 'addon\n' > "$d/var/lib/apm/fake-addon/files/core/usr/bin/addon-tool"
printf 'fake-addon\n' > "$d/var/lib/apm/fake-base/info_layer_addons.d/50-fake-addon"
make_deb "$REPO/pool/fake-addon_1.0_all.deb" fake-addon 1.0 "fake-base" "$d"

# ---- evil-path（写 /usr/bin，默认应被拒绝） ----
d="$(pkg_data evil-path)"
mkdir -p "$d/usr/bin"
printf 'evil\n' > "$d/usr/bin/apm-evil"
chmod 0775 "$d/usr" "$d/usr/bin"
touch -d '2021-06-07 08:09:10' "$d/usr" "$d/usr/bin"
make_deb "$REPO/pool/evil-path_1.0_all.deb" evil-path 1.0 "" "$d"

# ---- big-app（大 payload：解包必须流式，不能把 data.tar 解压到 TMPDIR） ----
# data.tar 解压后 16 MiB；旧实现会在 TMPDIR 里生成同样大的临时 tar，
# 而多数发行版 /tmp 是 tmpfs，装大软件（如 wps-office 解压后约 3 GiB）时会把内存打爆。
d="$(pkg_data big-app)"
mkdir -p "$d/var/lib/apm/big-app/files/core"
for i in $(seq -w 0 15); do
    head -c 1048576 /dev/zero > "$d/var/lib/apm/big-app/files/core/blob-$i"
done
make_deb "$REPO/pool/big-app_1.0_all.deb" big-app 1.0 "" "$d"
rm -rf "$WORK/data/big-app"

# ---------------------------------------------------------------------------
# 假仓库索引 + aptss 服务配置
# ---------------------------------------------------------------------------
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
    printf 'Date: %s\nSHA256:\n %s %s Packages.xz\n' "$(date -R)" "$sha" "$size" > "$REPO/InRelease"
}

rebuild_repo

# 模拟 aptss 的服务配置
cat > "$SPARK/apt-fast.conf" <<'EOF'
_MIRRORS_PLACEHOLDER
_MAX_RETRY=1
_SPLITCON=4
_MINSPLITSZ=1M
_PIECEALGO=default
_MAXNUM=2
_MAXCONPERSRV=1
EOF
# 用假仓库地址生成镜像组（第一项是原始源）
REPO_URL="file://$REPO"
printf "MIRRORS=(\n'%s/,http://mirror1.example/apm/,http://mirror2.example/apm/'\n)\n" "$REPO_URL" > "$SPARK/mirrors.tmp"
sed -i "/_MIRRORS_PLACEHOLDER/d" "$SPARK/apt-fast.conf"
cat "$SPARK/mirrors.tmp" "$SPARK/apt-fast.conf" > "$SPARK/apt-fast.new" && mv "$SPARK/apt-fast.new" "$SPARK/apt-fast.conf" && rm -f "$SPARK/mirrors.tmp"
printf 'deb [signed-by=/nonexistent] file://%s /\n' "$REPO" > "$SPARK/apm-$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/').list"

# ---------------------------------------------------------------------------
# 运行 APM（APM_ROOT 重定向，不需要 root）
# ---------------------------------------------------------------------------
run_apm() {
    env -u APM_REPO_URL -u APM_STATE_DIR \
        APM_ROOT="$ROOT" \
        APM_LANG="${APM_TEST_LANG:-zh}" \
        APM_APTFAST_LOCAL="$ROOT/etc/apm/apt-fast.conf" \
        APM_INSECURE=1 \
        APM_SPARK_URL="file://$SPARK" \
        APM_HOME_DIRS="$HOMES" \
        APM_NO_TRIGGERS=1 \
        APM_DEBUG="${APM_DEBUG:-0}" \
        APM_BASE_INIT_FORCE=1 \
        APM_TEST_INIT_MARKER="$WORK/init.marker" \
        APM_LOCK_TIMEOUT="${APM_LOCK_TIMEOUT:-}" \
        APM_REPO_MAX_AGE="${APM_REPO_MAX_AGE:-}" \
        APM_NO_AUTO_UPDATE="${APM_NO_AUTO_UPDATE:-}" \
        APM_CACHE_MAX_MB="${APM_CACHE_MAX_MB:-}" \
        APM_DISK_MARGIN_MB="${APM_DISK_MARGIN_MB:-}" \
        APM_DISK_CHECK="${APM_DISK_CHECK:-}" \
        APM_DOWNLOAD_ENGINE="${APM_DOWNLOAD_ENGINE:-curl}" \
        bash "$APM_MAIN" "$@" 2>&1
}
state() { printf '%s\n' "$ROOT/var/lib/apm"; }

# ===========================================================================
# 0. aptss 镜像解析
# ===========================================================================
mirror_out="$(APM_APTFAST_LOCAL="$WORK/no-such-local.conf" APM_APTFAST_CONF="$SPARK/apt-fast.conf" bash -c '
    . "'"$REPO_ROOT"'/src/usr/libexec/apm/apm-lib.sh"
    . "'"$REPO_ROOT"'/src/usr/libexec/apm/apm-repo.sh"
    APM_APTFAST_CONF="'"$SPARK"'/apt-fast.conf" apm_mirror_urls "file://'"$REPO"'/pool/x.deb"
')"
assert_eq "镜像 1 生成正确" "http://mirror1.example/apm/pool/x.deb" "$(printf '%s\n' "$mirror_out" | sed -n 1p)"
assert_eq "镜像 2 生成正确" "http://mirror2.example/apm/pool/x.deb" "$(printf '%s\n' "$mirror_out" | sed -n 2p)"

# 0.1 配置刷新：远端内容变化（大小相同）时必须替换旧配置
refresh_src="$WORK/refresh-src.conf"
refresh_target="$(state)/apm-conf/lists/refresh-test.conf"
mkdir -p "$(dirname "$refresh_target")"
printf 'OLD\n' > "$refresh_src"
printf 'OLD\n' > "$refresh_target"
printf 'NEW\n' > "$refresh_src"
bash -c '
    APM_STATE_DIR="'"$WORK"'/tmp-http-state"
    . "'"$REPO_ROOT"'/src/usr/libexec/apm/apm-lib.sh"
    . "'"$REPO_ROOT"'/src/usr/libexec/apm/apm-repo.sh"
    apm_http_get "file://'"$refresh_src"'" "'"$refresh_target"'"
' 2>/dev/null
assert_eq "配置刷新不会被旧文件跳过" "NEW" "$(cat "$refresh_target")"

# ===========================================================================
# 1. update（读取 aptss 服务配置 + 仓库索引）
# ===========================================================================
reset_all() { rm -rf "$ROOT/var/lib/apm"; }
reset_all
# 旧布局：db/lists/cache 直接在 /var/lib/apm 下，应由 apm_state_init 迁移
mkdir -p "$ROOT/var/lib/apm/db" "$ROOT/var/lib/apm/lists" "$ROOT/var/lib/apm/cache"
printf 'probe\n' > "$ROOT/var/lib/apm/db/legacy-marker"
printf 'probe\n' > "$ROOT/var/lib/apm/lists/legacy-marker"
printf 'probe\n' > "$ROOT/var/lib/apm/cache/legacy-marker"
out="$(run_apm update)"
assert_file "$(state)/apm-conf/db/legacy-marker" "旧 db 目录迁移到 apm-conf"
assert_file "$(state)/apm-conf/lists/legacy-marker" "旧 lists 目录迁移到 apm-conf"
assert_file "$(state)/apm-conf/cache/legacy-marker" "旧 cache 目录迁移到 apm-conf"
assert_no_file "$ROOT/var/lib/apm/db" "旧 db 目录已移除"
assert_contains "apm update 成功" "$out" "校验 InRelease 签名"
assert_contains "读取 aptss 服务配置" "$out" "获取星火服务配置"
assert_contains "索引更新完成" "$out" "仓库索引已更新"
assert_contains "步骤：获取 InRelease" "$out" "获取 InRelease"
assert_contains "步骤：下载索引" "$out" "下载索引 Packages.xz"
assert_contains "步骤：解压索引" "$out" "解压索引"
assert_file "$(state)/apm-conf/lists/Packages" "索引文件已保存"
assert_file "$SPARK/apt-fast.conf" "服务配置已缓存"
assert_eq "Packages 对普通用户可读" "644" "$(stat -c %a "$(state)/apm-conf/lists/Packages")"
assert_eq "aptss.list 对普通用户可读" "644" "$(stat -c %a "$(state)/apm-conf/lists/aptss.list")"
assert_eq "apt-fast.conf 对普通用户可读" "644" "$(stat -c %a "$(state)/apm-conf/lists/apt-fast.conf")"
out="$(LANGUAGE=de APM_TEST_LANG=auto run_apm update)"
assert_contains "德语环境更新提示" "$out" "Repository-Index"

# 1.1 本地覆盖 /etc/apm/apt-fast.conf
mkdir -p "$ROOT/etc/apm"
cat > "$ROOT/etc/apm/apt-fast.conf" <<EOF
_SPLITCON=6
_MAXNUM=9
MIRRORS=(
'file://$REPO,http://local-mirror.example/apm'
)
EOF
out="$(run_apm debug)"
assert_contains "本地配置覆盖路径" "$out" "配置覆盖"
assert_contains "本地配置覆盖 split" "$out" "split=6"
assert_contains "本地配置覆盖 maxnum" "$out" "maxnum=9"
assert_contains "本地配置未写的 key 沿用服务端" "$out" "retry=1"
assert_contains "本地 MIRRORS 生效" "$out" "local-mirror.example"
# 下载类命令（不经过 apm update）也必须应用缓存的配置，而不是一直用内置默认值
out="$( cd "$WORK" && APM_DEBUG=1 run_apm download --dry-run --print-uris fake-app )"
assert_contains "下载时应用本地配置覆盖" "$out" "split=6"
rm -f "$ROOT/etc/apm/apt-fast.conf"

# ===========================================================================
# 2. install（依赖解析 + base 初始化 + 数据库）
# ===========================================================================
out="$(run_apm install fake-app)"
assert_contains "安装计划包含目标" "$out" "fake-app"
assert_contains "安装计划包含依赖" "$out" "fake-base"
assert_contains "安装前询问确认" "$out" "是否继续"
assert_no_file "$(state)/fake-app" "未确认时不安装应用"
assert_no_file "$(state)/fake-base" "未确认时不安装依赖"
# 安装根目录（真实系统的 /）自身的属性不能被写入：SELinux 系统上把 /
# 标成 var_lib_t 会让 rootless podman 无法 remount /（Gitee #IKZINR）。
# staging 里的 /var、/var/lib 等目录可能是 0775 且带着打包时间，合并时也不能
# 覆盖宿主机已有目录的权限和时间戳（Gitee #IKZA26）。
chmod 750 "$ROOT"
chmod 751 "$ROOT/var"
chmod 700 "$ROOT/var/lib"
touch -d '2020-01-02 03:04:05' "$ROOT" "$ROOT/var" "$ROOT/var/lib"
out="$(run_apm install -y fake-app)"
assert_eq "安装不改动安装根目录权限" "750" "$(stat -c %a "$ROOT")"
assert_eq "安装不改动安装根目录时间戳" "2020-01-02 03:04:05" "$(stat -c %y "$ROOT" | cut -d. -f1)"
assert_eq "安装不改动 /var 权限" "751" "$(stat -c %a "$ROOT/var")"
assert_eq "安装不改动 /var 时间戳" "2020-01-02 03:04:05" "$(stat -c %y "$ROOT/var" | cut -d. -f1)"
assert_eq "安装不改动 /var/lib 权限" "700" "$(stat -c %a "$ROOT/var/lib")"
assert_eq "安装不改动 /var/lib 时间戳" "2020-01-02 03:04:05" "$(stat -c %y "$ROOT/var/lib" | cut -d. -f1)"
assert_contains "安装 fake-app" "$out" "安装 fake-app 1.0"
assert_contains "先安装依赖 fake-base" "$out" "安装 fake-base 1.0"
assert_contains "解包前提示校验" "$out" "校验 fake-base 的包内容"
assert_contains "解包前提示解包" "$out" "解包 fake-base"
# 先把整批包下载完，再按依赖顺序安装
last_dl="$(printf '%s\n' "$out" | grep -n '下载 ' | tail -1 | cut -d: -f1)"
first_inst="$(printf '%s\n' "$out" | grep -n '安装 fake-base 1.0' | head -1 | cut -d: -f1)"
if [ -n "$last_dl" ] && [ -n "$first_inst" ] && [ "$last_dl" -lt "$first_inst" ]; then
    pass
else
    fail "下载与安装顺序不对（最后下载在第 ${last_dl:-?} 行，首次安装在第 ${first_inst:-?} 行）"
fi
assert_file "$(state)/fake-app/files/core/opt/fake/version.txt" "应用文件已安装"
assert_eq "新目录沿用包内权限" "750" "$(stat -c %a "$(state)/fake-app")"
legacy_icon_link="$(state)/apm/files/ace-env/var/lib/apm/fake-app"
assert_eq "旧版 Icon 路径已有兼容软链" "$ROOT/var/lib/apm/fake-app" "$(readlink "$legacy_icon_link")"
assert_file "$(state)/fake-base/files/ace-env.tar.xz" "base 包 rootfs 保留（测试模式跳过 init）"
assert_eq "数据库记录版本" "1.0" "$(run_apm show fake-app | awk '$1=="Version:"{print $2; exit}')"
assert_eq "依赖包标记为 auto" "1" "$(awk '$1=="Auto:"{print $2}' "$(state)/apm-conf/db/fake-base/status")"
assert_eq "直接安装的包标记为 manual" "0" "$(awk '$1=="Auto:"{print $2}' "$(state)/apm-conf/db/fake-app/status")"
out="$(APM_TEST_LANG=en run_apm install fake-app)"
assert_contains "英文环境安装提示" "$out" "already the newest version"
out="$(LANGUAGE=ja APM_TEST_LANG=auto run_apm install fake-app)"
assert_contains "日语环境安装提示" "$out" "既に最新バージョン"

out="$(run_apm list)"
assert_contains "list 显示已安装包" "$out" "fake-app/"
assert_contains "list 标记 installed" "$out" "1.0 all [installed]"
assert_contains "list 显示依赖包" "$out" "fake-base/"
assert_contains "list 标记 automatic" "$out" "[installed,automatic]"
assert_contains "list 有 Listing... 头" "$out" "Listing..."
out="$(run_apm list --all)"
assert_contains "list --all 显示可用包" "$out" "fake-addon/"
out="$(run_apm list --manual-installed)"
assert_contains "list --manual-installed 含手动包" "$out" "fake-app/"
assert_not_contains "list --manual-installed 不含自动依赖" "$out" "fake-base/"
assert_contains "search 命中" "$(run_apm search fake)" "fake-app/"
assert_contains "show 输出控制字段" "$(run_apm show fake-app)" "Package: fake-app"
assert_contains "depends 输出依赖" "$(run_apm depends fake-app)" "fake-base"
assert_contains "rdepends 输出反向依赖" "$(run_apm rdepends fake-base)" "fake-app"
assert_contains "policy 输出版本" "$(run_apm policy fake-app)" "候选"

# ===========================================================================
# 3. 重复安装与 reinstall
# ===========================================================================
out="$(run_apm install fake-app)"
assert_contains "重复安装提示已是最新" "$out" "已是最新版本"
out="$(run_apm reinstall -y fake-app)"
assert_contains "reinstall 重新安装" "$out" "重新安装 1.0"
# 并行下载路径（一个 aria2 进程 + 批量提交/查询）：清掉缓存让两个包都要重新下载
rm -f "$(state)/apm-conf/cache/"*.deb
out="$(APM_DOWNLOAD_ENGINE=aria2 APM_DEBUG=1 run_apm reinstall -y fake-app fake-base)"
assert_contains "并行下载路径生效" "$out" "并行下载"
assert_contains "并行下载后重装成功" "$out" "重新安装 1.0"

# ===========================================================================
# 4. addon 安装/卸载（登记文件在 base 目录里，靠文件清单清理）
# ===========================================================================
out="$(run_apm install -y fake-addon)"
assert_contains "安装 addon" "$out" "安装 fake-addon 1.0"
assert_file "$(state)/fake-base/info_layer_addons.d/50-fake-addon" "addon 登记写入 base 目录"
run_apm remove -y fake-addon >/dev/null
assert_no_file "$(state)/fake-addon" "addon 包目录已删除"
assert_no_file "$(state)/fake-base/info_layer_addons.d/50-fake-addon" "addon 登记文件已删除"
assert_no_file "$(state)/apm-conf/db/fake-addon" "addon 数据库记录已删除"
assert_file "$(state)/fake-base/files/ace-env.tar.xz" "base 包本身未被破坏"

# ===========================================================================
# 5. 路径越界：默认拒绝，--force-outside-paths 强制安装
# ===========================================================================
out="$(run_apm install -y evil-path)"
assert_contains "越界包被拒绝" "$out" "试图写入包目录之外"
assert_no_file "$ROOT/usr/bin/apm-evil" "越界文件未写入"
assert_not_contains "拒绝时不写数据库" "$(run_apm list --installed)" "evil-path"
# --force-outside-paths 写入 /usr 时同样不能改动宿主已有目录的属性
mkdir -p "$ROOT/usr/bin"
chmod 755 "$ROOT/usr" "$ROOT/usr/bin"
touch -d '2020-01-02 03:04:05' "$ROOT/usr"
out="$(run_apm install -y --force-outside-paths evil-path)"
assert_contains "强制安装成功" "$out" "安装 evil-path 1.0"
assert_file "$ROOT/usr/bin/apm-evil" "强制安装写入越界路径"
assert_eq "强制安装不改动 /usr 权限" "755" "$(stat -c %a "$ROOT/usr")"
assert_eq "强制安装不改动 /usr 时间戳" "2020-01-02 03:04:05" "$(stat -c %y "$ROOT/usr" | cut -d. -f1)"
assert_eq "强制安装不改动 /usr/bin 权限" "755" "$(stat -c %a "$ROOT/usr/bin")"
run_apm remove -y evil-path >/dev/null
assert_no_file "$ROOT/usr/bin/apm-evil" "卸载时删除越界文件"

# ===========================================================================
# 5.1 大包解包必须流式：不能把 data.tar 解压到 TMPDIR
#     （多数发行版 /tmp 是 tmpfs，整包解压等于把包内容塞进内存）
# ===========================================================================
# 用 RLIMIT_FSIZE 给单文件大小加个上限：流式实现只写 1 MiB 的包内文件和
# 很小的清单；旧实现会在 TMPDIR 里解出 16 MiB 的临时 tar，直接写失败。
big_tmpdir="$WORK/tmpdir-big"
mkdir -p "$big_tmpdir"
if ( ulimit -f 4096; TMPDIR="$big_tmpdir" run_apm install -y big-app ) > "$WORK/big-app.out" 2>&1; then
    pass
else
    fail "大包安装失败：解包时把 data.tar 解压到了 TMPDIR（/tmp 常为 tmpfs，会打爆内存）"
fi
out="$(cat "$WORK/big-app.out")"
assert_contains "安装 big-app" "$out" "安装 big-app 1.0"
assert_file "$(state)/big-app/files/core/blob-00" "大包文件已安装"
assert_eq "大包文件大小正确" "1048576" "$(stat -c %s "$(state)/big-app/files/core/blob-00")"
assert_eq "TMPDIR 里没有大文件" "" "$(find "$big_tmpdir" -type f -size +4M -print -quit)"
run_apm remove -y big-app >/dev/null
assert_no_file "$(state)/big-app" "大包卸载后目录已删除"

# ===========================================================================
# 6. 升级（旧文件清理 + 版本更新）
# ===========================================================================
# 发布 fake-app 2.0：替换仓库里的 1.0 并重建索引
rm -f "$REPO/pool/fake-app_1.0_all.deb" "$REPO/pool/fake-app_1.0_all.deb.meta"
cp "$WORK/debs/fake-app_2.0_all.deb" "$WORK/debs/fake-app_2.0_all.deb.meta" "$REPO/pool/"
rebuild_repo
run_apm update >/dev/null

out="$(run_apm upgrade)"
assert_contains "升级 fake-app 到 2.0" "$out" "升级 1.0 -> 2.0"
# 升级同样是先下载完再安装
last_dl="$(printf '%s\n' "$out" | grep -n '下载 ' | tail -1 | cut -d: -f1)"
first_inst="$(printf '%s\n' "$out" | grep -n '安装 fake-app 2.0' | head -1 | cut -d: -f1)"
if [ -n "$last_dl" ] && [ -n "$first_inst" ] && [ "$last_dl" -lt "$first_inst" ]; then
    pass
else
    fail "升级时下载与安装顺序不对（最后下载在第 ${last_dl:-?} 行，首次安装在第 ${first_inst:-?} 行）"
fi
assert_eq "数据库版本已更新" "2.0" "$(awk '$1=="Version:"{print $2; exit}' "$(state)/apm-conf/db/fake-app/status")"
assert_file "$(state)/fake-app/files/core/opt/fake/only-in-2.0" "新版本文件已安装"
assert_no_file "$(state)/fake-app/files/core/opt/fake/only-in-1.0" "旧版本文件已清理"
assert_contains "无升级时提示" "$(run_apm upgrade)" "没有需要升级的软件包"

# ===========================================================================
# 7. hold / unhold
# ===========================================================================
run_apm hold fake-app >/dev/null
assert_eq "hold 标记" "1" "$(awk '$1=="Held:"{print $2}' "$(state)/apm-conf/db/fake-app/status")"
run_apm unhold fake-app >/dev/null
assert_eq "unhold 标记" "0" "$(awk '$1=="Held:"{print $2}' "$(state)/apm-conf/db/fake-app/status")"

# ===========================================================================
# 8. 卸载：自动解析依赖 + y/n 确认 + 按序卸载
# ===========================================================================
out="$(run_apm remove fake-base)"
assert_contains "卸载计划包含依赖它的包" "$out" "fake-app"
assert_contains "卸载前询问确认" "$out" "是否继续"
assert_file "$(state)/fake-app" "未确认时应用仍存在"
assert_file "$(state)/fake-base" "未确认时 base 仍存在"

out="$(APM_TEST_LANG=en run_apm remove fake-base)"
assert_contains "英文环境使用英文提示" "$out" "Do you want to continue"
assert_contains "英文环境使用英文计划" "$out" "will be REMOVED"
out="$(LANGUAGE=ja APM_TEST_LANG=auto run_apm remove fake-base)"
assert_contains "日语环境使用日语提示" "$out" "続行しますか"
assert_contains "日语环境使用日语计划" "$out" "以下のパッケージ"
out="$(LANGUAGE=zh_TW APM_TEST_LANG=auto run_apm remove fake-base)"
assert_contains "繁体中文卸载提示" "$out" "繼續"
assert_contains "繁体中文卸载计划" "$out" "解除安裝"

out="$(run_apm remove -y fake-base)"
assert_contains "先卸载依赖方" "$out" "卸载 fake-app"
assert_contains "再卸载 base" "$out" "卸载 fake-base"
assert_no_file "$(state)/fake-app" "应用包目录已删除"
assert_no_file "$(state)/fake-base" "base 目录已删除"
[ -L "$legacy_icon_link" ] && echo "legacy link still exists: $legacy_icon_link" >&2
assert_no_file "$(state)/apm/files/ace-env/var/lib/apm/fake-app" "旧版 Icon 兼容软链已清理"

# 重新安装，验证 autoremove 仍能清理自动依赖
run_apm install -y fake-app >/dev/null
mkdir -p "$HOMES/.apm/fake-app"
run_apm remove -y fake-app >/dev/null
assert_no_file "$(state)/fake-app" "应用包目录已删除"
assert_no_file "$HOMES/.apm/fake-app" "用户目录 ~/.apm/<pkg> 已清理"
out="$(run_apm autoremove)"
assert_contains "autoremove 清理自动依赖" "$out" "卸载 fake-base"
assert_eq "已安装列表为空" "Listing..." "$(run_apm list --installed)"

# ===========================================================================
# 8.1 包名通配符：install/remove/查询等命令支持 * ? []（建议加引号）
# ===========================================================================
out="$(run_apm install -y 'fake-a*')"
assert_contains "通配符安装 fake-app" "$out" "安装 fake-app 2.0"
assert_contains "通配符安装 fake-addon" "$out" "安装 fake-addon 1.0"
assert_file "$(state)/fake-app" "通配符安装应用"
assert_file "$(state)/fake-addon" "通配符安装 addon"

installed_before="$(run_apm list --installed)"
out="$(run_apm install -y 'no-such-*')"
assert_contains "安装时无匹配包给出提示" "$out" "没有匹配的软件包: no-such-*"
assert_eq "无匹配时不改变已安装列表" "$installed_before" "$(run_apm list --installed)"

out="$(run_apm install -y 'fake-app*=1.0')"
assert_contains "通配符+版本按展开后的包名校验" "$out" "仓库里没有 fake-app 的版本 1.0"

assert_contains "show 支持通配符" "$(run_apm show 'fake-app*')" "Package: fake-app"
assert_contains "policy 支持 * 通配符" "$(run_apm policy 'fake-app*')" "fake-app:"
assert_contains "policy 支持 ? 通配符" "$(run_apm policy 'fake-ap?')" "fake-app:"
assert_contains "policy 支持 [] 通配符" "$(run_apm policy 'fake-[ab]*')" "fake-addon:"
assert_contains "depends 支持通配符" "$(run_apm depends 'fake-app*')" "fake-base"
assert_contains "rdepends 支持通配符" "$(run_apm rdepends 'fake-b*')" "fake-app"
assert_contains "download 支持通配符" \
    "$( cd "$WORK" && run_apm download --dry-run --print-uris 'fake-a*' )" "fake-app_2.0_all.deb"
out="$(run_apm upgrade 'fake-*')"
assert_contains "upgrade 支持通配符" "$out" "fake-app 已是最新版本"

run_apm hold 'fake-*' >/dev/null
assert_eq "hold 支持通配符" "1" "$(awk '$1=="Held:"{print $2}' "$(state)/apm-conf/db/fake-app/status")"
run_apm unhold 'fake-*' >/dev/null
assert_eq "unhold 支持通配符" "0" "$(awk '$1=="Held:"{print $2}' "$(state)/apm-conf/db/fake-app/status")"

out="$(run_apm remove -y 'fake-*')"
assert_contains "通配符卸载 fake-app" "$out" "卸载 fake-app"
assert_contains "通配符卸载 fake-addon" "$out" "卸载 fake-addon"
assert_no_file "$(state)/fake-app" "通配符卸载后应用目录已删除"
assert_no_file "$(state)/fake-addon" "通配符卸载后 addon 目录已删除"
assert_eq "通配符卸载后没有残留包" "Listing..." "$(run_apm list --installed)"

out="$(run_apm remove -y 'no-such-*')"
assert_contains "卸载时无匹配包给出提示" "$out" "没有匹配的软件包: no-such-*"

# ===========================================================================
# 9. ssinstall / ssaudit（本地 deb 校验）
# ===========================================================================
run_apm install -y fake-app >/dev/null   # 重新装回
mkdir -p "$WORK/verify"
cp "$REPO/pool/fake-app_2.0_all.deb" "$WORK/verify/fake-app_2.0_all.deb"

# ssaudit：本地安装本地包，校验失败也继续
out="$(run_apm ssaudit "$WORK/verify/fake-app_2.0_all.deb")"
assert_contains "ssaudit 校验通过并安装" "$out" "已按星火仓库校验"
assert_file "$(state)/fake-app/files/core/opt/fake/version.txt" "ssaudit 安装文件存在"
cp "$REPO/pool/fake-app_2.0_all.deb" "$WORK/verify/fake-app_2.0_all_tampered.deb"
printf 'x' >> "$WORK/verify/fake-app_2.0_all_tampered.deb"
out="$(run_apm ssaudit "$WORK/verify/fake-app_2.0_all_tampered.deb")"
assert_contains "ssaudit 校验失败先刷新索引" "$out" "正在刷新仓库索引"
assert_contains "ssaudit 校验失败仍继续安装" "$out" "校验失败，继续安装"
assert_file "$(state)/fake-app/files/core/opt/fake/version.txt" "ssaudit 失败后仍安装"

# ssaudit 不接受在线包名
out="$(run_apm ssaudit fake-addon)"
assert_contains "ssaudit 拒绝在线包名" "$out" "只支持本地 .deb"

# ssinstall：本地安装，校验失败拒绝
run_apm remove -y fake-app >/dev/null
# 模拟旧索引：删掉 fake-app 的 stanza，ssinstall 应自动 update 后重试成功
cp "$(state)/apm-conf/lists/Packages" "$WORK/Packages.full"
awk 'BEGIN { RS=""; ORS="\n\n" } !($0 ~ /^Package: fake-app\n/) { print }' \
    "$WORK/Packages.full" > "$(state)/apm-conf/lists/Packages"
out="$(run_apm ssinstall "$REPO/pool/fake-app_2.0_all.deb")"
assert_contains "ssinstall 校验失败先刷新索引" "$out" "正在刷新仓库索引"
assert_contains "ssinstall 校验并安装" "$out" "已按星火仓库校验"
assert_file "$(state)/fake-app/files/core/opt/fake/version.txt" "ssinstall 安装文件存在"
assert_eq "ssinstall 不残留 root-only 副本" "" \
    "$(find "$(state)" -maxdepth 1 -name '.ssinstall.*' -print 2>/dev/null)"
out="$(run_apm ssinstall "$REPO/pool/fake-app_2.0_all.deb" "$REPO/pool/fake-app_2.0_all.deb")"
assert_eq "ssinstall 重复 deb 只校验安装一次" "1" \
    "$(printf '%s\n' "$out" | grep -c '已按星火仓库校验')"
out="$(run_apm ssinstall fake-addon)"
assert_contains "ssinstall 拒绝在线包名" "$out" "只支持本地 .deb"
assert_not_contains "ssinstall 不询问确认" "$out" "是否继续"

# ssinstall 校验失败拒绝
run_apm remove -y fake-app >/dev/null
out="$(run_apm ssinstall "$WORK/verify/fake-app_2.0_all_tampered.deb")"
assert_contains "ssinstall 校验失败先刷新索引" "$out" "正在刷新仓库索引"
assert_contains "ssinstall 校验失败拒绝安装" "$out" "校验失败，已拒绝安装"
assert_no_file "$(state)/fake-app" "ssinstall 失败后未安装"

# ===========================================================================
# 10. download / clean / debug
# ===========================================================================
rm -f "$WORK/fake-app_2.0_all.deb"
out="$( cd "$WORK" && run_apm download --dry-run --print-uris fake-app )"
assert_contains "download --print-uris 输出 URL" "$out" "fake-app_2.0_all.deb"
assert_no_file "$WORK/fake-app_2.0_all.deb" "download --dry-run 不写文件"
out="$( cd "$WORK" && run_apm download fake-app 2>/dev/null )" || true
assert_file "$WORK/fake-app_2.0_all.deb" "download 下载到当前目录"
run_apm clean >/dev/null
assert_eq "clean 后缓存为空" "0" "$(find "$(state)/apm-conf/cache" -name '*.deb' 2>/dev/null | wc -l)"
out="$(run_apm debug)"
assert_contains "debug 打印主机信息" "$out" "== 主机 =="
assert_contains "debug 打印 APM 信息" "$out" "== APM =="
assert_contains "debug 打印仓库地址" "$out" "仓库地址"
assert_not_contains "debug 不再进入交互环境" "$out" "apt "
out="$(APM_TEST_LANG=en run_apm debug)"
assert_contains "debug 英文主机信息" "$out" "== Host =="
assert_contains "debug 英文仓库地址" "$out" "Repository:"
assert_contains "debug 英文下载参数" "$out" "Download params:"
assert_contains "debug 英文权限" "$out" "Privileges:"
assert_not_contains "debug 英文输出不含中文标签" "$out" "仓库地址"

# ===========================================================================
# 11. 迁移（旧管理环境 → 新布局）
# ===========================================================================
MIG="$ROOT/migrate-root"
rm -rf "$MIG"
oldenv="$MIG/var/lib/apm/apm/files/ace-env"
mkdir -p "$oldenv/var/lib/apm/legacy-app/files/core/opt/legacy" \
         "$oldenv/var/lib/apm/legacy-app/entries/applications" \
         "$oldenv/var/lib/dpkg/info"
printf 'legacy\n' > "$oldenv/var/lib/apm/legacy-app/info"
printf 'old\n' > "$oldenv/var/lib/apm/legacy-app/files/core/opt/legacy/file"
cat > "$oldenv/var/lib/apm/legacy-app/entries/applications/legacy.desktop" <<'EOF'
[Desktop Entry]
Icon=/var/lib/apm/apm/files/ace-env/var/lib/apm/legacy-app/files/core/icon.png
EOF
cat > "$oldenv/var/lib/dpkg/status" <<'EOF'
Package: legacy-app
Status: install ok installed
Version: 0.9
Architecture: all
Depends: fake-base
Installed-Size: 42
Description: old package

EOF
cat > "$oldenv/var/lib/dpkg/info/legacy-app.list" <<'EOF'
/.
/var
/var/lib
/var/lib/apm
/var/lib/apm/legacy-app
/var/lib/apm/legacy-app/info
/var/lib/apm/legacy-app/files
/var/lib/apm/legacy-app/files/core/opt/legacy/file
EOF
out="$(
    env -u APM_REPO_URL APM_ROOT="$MIG" APM_INSECURE=1 APM_SPARK_URL="file://$SPARK" \
        APM_NO_TRIGGERS=1 APM_HOME_DIRS="$HOMES" APM_DOWNLOAD_ENGINE=curl \
        bash "$APM_MAIN" migrate 2>&1
)"
assert_contains "迁移命令成功" "$out" "迁移完成"
assert_file "$MIG/var/lib/apm/legacy-app/files/core/opt/legacy/file" "包目录已迁移"
assert_file "$MIG/var/lib/apm/apm-conf/db/legacy-app/status" "迁移生成数据库"
assert_eq "迁移保留版本号" "0.9" "$(awk '$1=="Version:"{print $2; exit}' "$MIG/var/lib/apm/apm-conf/db/legacy-app/status")"
assert_no_file "$oldenv" "旧管理环境已删除"
assert_not_contains "桌面文件旧路径已重写" "$(cat "$MIG/var/lib/apm/legacy-app/entries/applications/legacy.desktop")" "ace-env"
assert_contains "桌面文件路径改为宿主路径" "$(cat "$MIG/var/lib/apm/legacy-app/entries/applications/legacy.desktop")" "Icon=/var/lib/apm/legacy-app"

# ===========================================================================
# 12. 依赖错误提示
# ===========================================================================
cat >> "$REPO/Packages" <<'EOF'

Package: broken-dep
Version: 1.0
Architecture: all
Depends: libdoesnotexist (>= 9)
Filename: ./pool/nonexistent.deb
Size: 1
SHA256: 0000
Description: broken
EOF
xz -zc "$REPO/Packages" > "$REPO/Packages.xz"
local_sha="$(sha256sum "$REPO/Packages.xz" | cut -d' ' -f1)"
local_size="$(wc -c < "$REPO/Packages.xz" | tr -d ' ')"
printf 'Date: %s\nSHA256:\n %s %s Packages.xz\n' "$(date -R)" "$local_sha" "$local_size" > "$REPO/InRelease"
run_apm update >/dev/null
out="$(run_apm install -y broken-dep)"
assert_contains "无法满足依赖时给出明确错误" "$out" "无法满足依赖"

# ===========================================================================
# 13. 多版本索引：版本顺序任意，候选及下载字段必须来自同一最新 stanza
# ===========================================================================
MULTI="$WORK/multi-root"
mkdir -p "$MULTI/var/lib/apm/apm-conf/lists"
cat > "$MULTI/var/lib/apm/apm-conf/lists/Packages" <<'EOF'
Package: multi-version
Version: 1.9
Architecture: all
Depends: dep-old
Filename: ./pool/old.deb
Size: 10
SHA256: old-hash
Description: old candidate

Package: multi-version
Version: 1:1.0-1
Architecture: all
Depends: dep-new
Filename: ./pool/new.deb
Size: 30
SHA256: new-hash
Description: newest candidate

Package: multi-version
Version: 1.10
Architecture: all
Depends: dep-middle
Filename: ./pool/middle.deb
Size: 20
SHA256: middle-hash
Description: middle candidate
EOF
multi_query() {
    env APM_ROOT="$MULTI" APM_REPO_URL=https://repo.example.test \
        APM_LANG=en APM_NO_TRIGGERS=1 bash "$APM_MAIN" "$@" 2>&1
}
assert_contains "候选按 Debian epoch 比较而非索引顺序" "$(multi_query policy multi-version)" "1:1.0-1"
out="$(multi_query show multi-version)"
assert_contains "show 来自最新候选版本" "$out" "Version: 1:1.0-1"
assert_contains "show 描述与版本一致" "$out" "Description: newest candidate"
assert_contains "下载 URL、文件名及大小属于同一最新版本" \
    "$(multi_query download --print-uris multi-version)" \
    "'https://repo.example.test/pool/new.deb' ./new.deb 30"
out="$(multi_query depends multi-version)"
assert_contains "依赖来自最新候选" "$out" "dep-new"
assert_not_contains "不混入旧候选依赖" "$out" "dep-old"
assert_contains "列表使用同一最新候选" "$(multi_query list --all)" "1:1.0-1"
out="$(APM_ROOT="$MULTI" bash -c '
    source "$1/src/usr/libexec/apm/apm-lib.sh"
    source "$1/src/usr/libexec/apm/apm-repo.sh"
    apm_repo_sha256 multi-version
' -- "$REPO_ROOT")"
assert_eq "校验哈希来自最新候选" "new-hash" "$out"
out="$(APM_ROOT="$MULTI" bash -c '
    source "$1/src/usr/libexec/apm/apm-lib.sh"
    source "$1/src/usr/libexec/apm/apm-repo.sh"
    printf "%s|%s|%s|%s|%s\n" \
        "$(apm_repo_version multi-version 1.9)" \
        "$(apm_repo_depends multi-version 1.9)" \
        "$(apm_repo_sha256 multi-version 1.9)" \
        "$(apm_repo_filename multi-version 1.9)" \
        "$(apm_repo_size multi-version 1.9)"
' -- "$REPO_ROOT")"
assert_eq "显式旧版本的版本、依赖、哈希、路径和大小一致" \
    "1.9|dep-old|old-hash|./pool/old.deb|10" "$out"

# 实际安装验证：默认选最新，显式降级/通配符指定版本，再回到最新候选。
PINREPO="$WORK/pin-repo"
PINROOT="$WORK/pin-root"
mkdir -p "$PINREPO/pool"
d="$(pkg_data version-choice)"
for version in 1.0 2.0; do
    printf '%s\n' "$version" > "$d/var/lib/apm/version-choice/version.txt"
    make_deb "$PINREPO/pool/version-choice_${version}_all.deb" version-choice "$version" "" "$d"
done
(REPO="$PINREPO"; rebuild_repo)
pin_query() {
    env -u APM_STATE_DIR -u APM_CONF_DIR \
        APM_ROOT="$PINROOT" APM_REPO_URL="file://$PINREPO" \
        APM_LANG=en APM_INSECURE=1 APM_SPARK_URL="file://$SPARK" \
        APM_NO_TRIGGERS=1 APM_DOWNLOAD_ENGINE=curl \
        bash "$APM_MAIN" "$@" 2>&1
}
pin_query install -y version-choice > "$WORK/pin-install.out"
assert_eq "乱序索引默认安装最高版本" "2.0" "$(cat "$PINROOT/var/lib/apm/version-choice/version.txt")"
pin_query install -y version-choice=1.0 > "$WORK/pin-install.out"
assert_eq "显式旧版本实际安装对应 payload" "1.0" "$(cat "$PINROOT/var/lib/apm/version-choice/version.txt")"
assert_eq "显式旧版本数据库记录一致" "1.0" \
    "$(awk '$1=="Version:"{print $2; exit}' "$PINROOT/var/lib/apm/apm-conf/db/version-choice/status")"
pin_query upgrade > "$WORK/pin-install.out"
assert_eq "降级后 upgrade 回到最高候选" "2.0" "$(cat "$PINROOT/var/lib/apm/version-choice/version.txt")"
pin_query install -y 'version-*=1.0' > "$WORK/pin-install.out"
assert_eq "通配符指定版本实际安装旧版本" "1.0" "$(cat "$PINROOT/var/lib/apm/version-choice/version.txt")"
if pin_query install -y version-choice=9.9 > "$WORK/pin-install.out"; then
    fail "不存在的显式版本应返回失败"
else
    pass
fi
assert_eq "不存在的显式版本不改动已安装内容" "1.0" "$(cat "$PINROOT/var/lib/apm/version-choice/version.txt")"

# ===========================================================================
# 14. convert 生成的 Icon 路径 + desktop-fix 修复历史坏路径
# ===========================================================================
# 从 amber-pm-convert 里抽出桌面文件处理函数，模拟一次转换，防止 "files/core"
# 后面漏掉斜杠生成 .../files/coreusr/... 这种宿主上不存在的路径。
convert_fns="$WORK/convert-icon-fns.sh"
awk '/^_icon_in_package\(\)/{p=1} /^# 4\. 如果有 DEB 文件/{p=0} p' \
    "$REPO_ROOT/src/usr/bin/amber-pm-convert" > "$convert_fns"
CONVWORK="$WORK/convert-icon"
rm -rf "$CONVWORK"
mkdir -p "$CONVWORK/extract/usr/share/applications" \
         "$CONVWORK/extract/usr/share/icons/hicolor/512x512/apps"
printf 'png\n' > "$CONVWORK/extract/usr/share/icons/hicolor/512x512/apps/qq.png"
cat > "$CONVWORK/extract/usr/share/applications/qq.desktop" <<'EOF'
[Desktop Entry]
Name=QQ
Exec=/opt/QQ/qq %U
Icon=/usr/share/icons/hicolor/512x512/apps/qq.png
EOF
(
    . "$convert_fns"
    is_nixos() { return 1; }
    log.debug() { :; }
    log.info() { :; }
    log.warn() { :; }
    EXTRACT_DIR="$CONVWORK/extract"
    ORIG_PKGNAME=linuxqq
    process_desktop_file "$CONVWORK/extract/usr/share/applications/qq.desktop" linuxqq
)
assert_eq "convert 改写 Icon 时保留 files/core 后的斜杠" \
    "/var/lib/apm/linuxqq/files/core/usr/share/icons/hicolor/512x512/apps/qq.png" \
    "$(sed -n 's/^Icon=//p' "$CONVWORK/extract/usr/share/applications/qq.desktop" | head -n 1)"
assert_eq "convert 仍为 Exec 添加 apm run 前缀" \
    "apm run linuxqq /opt/QQ/qq %U" \
    "$(sed -n 's/^Exec=//p' "$CONVWORK/extract/usr/share/applications/qq.desktop" | head -n 1)"

# converter 的 Description 默认沿用原 deb 的字段（包括多行续行），
# 只有手动模式没有原 deb 时才用自动生成的说明兜底。
desc_fns="$WORK/convert-description-fns.sh"
awk '/^control_description_lines\(\)/{p=1} p{print; if ($0 == "}") exit}' \
    "$REPO_ROOT/src/usr/bin/amber-pm-convert" > "$desc_fns"
desc_expected=$'Description: Original summary\n Detailed second line\n Detailed third line'
desc_out="$(
    . "$desc_fns"
    ORIG_DESCRIPTION=$'Original summary\n Detailed second line\n Detailed third line'
    ORIG_PKGNAME=linuxqq
    BASENAMES_ORIG=(amber-pm-trixie)
    control_description_lines
)"
assert_eq "convert 默认保留原 deb 的 Description" "$desc_expected" "$desc_out"
desc_fallback="$(
    . "$desc_fns"
    ORIG_DESCRIPTION=""
    ORIG_PKGNAME=linuxqq
    BASENAMES_ORIG=(amber-pm-trixie)
    control_description_lines
)"
assert_contains "convert 无原 deb 时保留兜底 Description" "$desc_fallback" \
    "APM converted package from linuxqq"
assert_contains "convert 兜底 Description 仍列出 base" "$desc_fallback" \
    "Based on: amber-pm-trixie"

# entries/bin：转换器生成的主机命令包装脚本
hostbin_fns="$WORK/hostbin-fns.sh"
{
    awk '/^host_bin_name_valid\(\)/{p=1} /^# 简单参数解析/{p=0} p' \
        "$REPO_ROOT/src/usr/bin/amber-pm-convert"
    awk '/^infer_host_bins_from_desktop\(\)/{p=1} /^# 4\. 如果有 DEB/{p=0} p' \
        "$REPO_ROOT/src/usr/bin/amber-pm-convert"
} > "$hostbin_fns"
HOSTBIN_ROOT="$WORK/hostbin-pkg"
rm -rf "$HOSTBIN_ROOT"
mkdir -p "$HOSTBIN_ROOT/var/lib/apm/steam/entries/applications"
cat > "$HOSTBIN_ROOT/var/lib/apm/steam/entries/applications/steam.desktop" <<'EOF'
[Desktop Entry]
Name=Steam
Exec=/usr/bin/steam %U
EOF
cat > "$HOSTBIN_ROOT/var/lib/apm/steam/entries/applications/helper.desktop" <<'EOF'
[Desktop Entry]
Name=Steam Helper
Exec=apm run steam /usr/bin/steam-helper %U
EOF
(
    . "$hostbin_fns"
    HOST_BINS=()
    log.info() { :; }
    log.warn() { :; }
    log.error() { :; }
    PKG_BUILD_DIR="$HOSTBIN_ROOT"
    NEW_PKGNAME=steam
    infer_host_bins_from_desktop
    printf '%s\n' "${HOST_BINS[@]}" > "$WORK/hostbin-inferred"
    add_host_bin "steam,steamlink" || exit 1
    create_host_bins || exit 1
)
assert_eq "convert 从 desktop Exec 推断主机命令" "steam" \
    "$(cat "$WORK/hostbin-inferred")"
assert_file "$HOSTBIN_ROOT/var/lib/apm/steam/entries/bin/steam" \
    "convert 生成 entries/bin/steam"
assert_file "$HOSTBIN_ROOT/var/lib/apm/steam/entries/bin/steamlink" \
    "convert 支持逗号分隔的 --host-bin"
assert_eq "convert 主机命令调用 apm launch" \
    "exec apm launch 'steam' \"\$@\"" \
    "$(grep '^exec apm launch' "$HOSTBIN_ROOT/var/lib/apm/steam/entries/bin/steam")"
if (
    . "$hostbin_fns"
    HOST_BINS=()
    ! add_host_bin "bad/name"
); then
    pass
else
    fail "convert 应拒绝带斜杠的 --host-bin 命令名"
fi

# desktop-fix 要能修复 2.0.2 已经装坏的路径，且不动正确路径/系统图标。
FIXROOT="$WORK/desktop-fix"
rm -rf "$FIXROOT"
FAKE_APM="$FIXROOT/var/lib/apm"
mkdir -p "$FAKE_APM/fake-app/entries/applications" "$FIXROOT/apps" "$FIXROOT/icons"
cat > "$FAKE_APM/fake-app/entries/applications/broken.desktop" <<'EOF'
[Desktop Entry]
Name=Broken
Icon=/var/lib/apm/fake-app/files/coreusr/share/icons/hicolor/512x512/apps/qq.png
EOF
cat > "$FAKE_APM/fake-app/entries/applications/double.desktop" <<'EOF'
[Desktop Entry]
Name=Double
Icon=/var/lib/apm/fake-app/files/core//usr/share/icons/hicolor/512x512/apps/qq.png
EOF
cat > "$FAKE_APM/fake-app/entries/applications/good.desktop" <<'EOF'
[Desktop Entry]
Name=Good
Icon=/var/lib/apm/fake-app/files/core/usr/share/icons/hicolor/512x512/apps/qq.png
EOF
cat > "$FAKE_APM/fake-app/entries/applications/host.desktop" <<'EOF'
[Desktop Entry]
Name=Host
Icon=/usr/share/icons/hicolor/512x512/apps/qq.png
EOF
# 模拟旧 KDE 分支留下的 applications/apm 子目录链接，以及一个用户自己的文件
mkdir -p "$FIXROOT/apps/apm"
ln -s "$FAKE_APM/fake-app/entries/applications/broken.desktop" \
    "$FIXROOT/apps/apm/old-kde.desktop"
printf 'user file\n' > "$FIXROOT/apps/apm/user.desktop"
# entries/bin 会链接到主机 /usr/local/bin（测试里用 HOST_BIN_DIR 替代）
mkdir -p "$FAKE_APM/fake-app/entries/bin" "$FIXROOT/bin"
cat > "$FAKE_APM/fake-app/entries/bin/fakecmd" <<'EOF'
#!/bin/sh
echo fake
EOF
chmod 0755 "$FAKE_APM/fake-app/entries/bin/fakecmd"
ln -s "$FAKE_APM/missing/entries/bin/gone" "$FIXROOT/bin/gone"
for _pass in 1 2; do
    APM_STATE_DIR="$FAKE_APM" APP_TARGET_DIR="$FIXROOT/apps" ICON_TARGET_DIR="$FIXROOT/icons" \
        HOST_BIN_DIR="$FIXROOT/bin" \
        bash "$REPO_ROOT/src/usr/bin/amber-pm-desktop-fix" >/dev/null 2>&1 || true
done
assert_no_file "$FIXROOT/apps/apm/old-kde.desktop" \
    "desktop-fix 迁移旧 KDE apm 子目录里的 APM 链接"
assert_file "$FIXROOT/apps/apm/user.desktop" \
    "desktop-fix 不删除 apm 子目录里的非 APM 文件"
assert_file "$FIXROOT/bin/fakecmd" \
    "desktop-fix 把 entries/bin 链接到主机命令目录"
assert_eq "desktop-fix 主机命令指向包内脚本" \
    "$(realpath "$FAKE_APM/fake-app/entries/bin/fakecmd")" \
    "$(readlink -f "$FIXROOT/bin/fakecmd")"
assert_no_link "$FIXROOT/bin/gone" \
    "desktop-fix 清理失效的主机命令链接"
assert_eq "desktop-fix 修复 files/core 缺斜杠的 Icon" \
    "Icon=/var/lib/apm/fake-app/files/core/usr/share/icons/hicolor/512x512/apps/qq.png" \
    "$(grep '^Icon=' "$FAKE_APM/fake-app/entries/applications/broken.desktop")"
assert_eq "desktop-fix 把 files/core// 归一成单斜杠" \
    "Icon=/var/lib/apm/fake-app/files/core/usr/share/icons/hicolor/512x512/apps/qq.png" \
    "$(grep '^Icon=' "$FAKE_APM/fake-app/entries/applications/double.desktop")"
assert_eq "desktop-fix 不改动正确的 files/core/ 路径" \
    "Icon=/var/lib/apm/fake-app/files/core/usr/share/icons/hicolor/512x512/apps/qq.png" \
    "$(grep '^Icon=' "$FAKE_APM/fake-app/entries/applications/good.desktop")"
assert_eq "desktop-fix 不改动系统图标路径" \
    "Icon=/usr/share/icons/hicolor/512x512/apps/qq.png" \
    "$(grep '^Icon=' "$FAKE_APM/fake-app/entries/applications/host.desktop")"

# ===========================================================================
# 15. 帮助信息：默认只列常用命令，高级命令/ssinstall/ssaudit/彩蛋进 --help-all
# ===========================================================================
help_out="$(run_apm --help)"
assert_contains "默认帮助包含常用安装命令" "$help_out" "install <包>"
assert_contains "默认帮助包含运行命令" "$help_out" "run <包>"
assert_contains "默认帮助提示 --help-all" "$help_out" "--help-all"
assert_not_contains "默认帮助不展开 ssinstall" "$help_out" "ssinstall"
assert_not_contains "默认帮助不展开 ssaudit" "$help_out" "ssaudit"
assert_not_contains "默认帮助不展开 autoremove" "$help_out" "autoremove"
assert_not_contains "默认帮助不展开 repack" "$help_out" "repack"
assert_not_contains "默认帮助不展开彩蛋" "$help_out" "彩蛋"
all_help="$(run_apm --help-all)"
assert_contains "--help-all 包含 reinstall" "$all_help" "reinstall"
assert_contains "--help-all 包含 autoremove" "$all_help" "autoremove"
assert_contains "--help-all 包含 ssinstall" "$all_help" "ssinstall"
assert_contains "--help-all 包含 ssaudit" "$all_help" "ssaudit"
assert_contains "--help-all 包含 repack" "$all_help" "repack"
assert_contains "--help-all 包含 repack 功能说明" "$all_help" "dpkg-repack"
assert_contains "--help-all 说明 repack 默认输出文件名" "$all_help" "<包名>_<版本>_<架构>.deb"
assert_contains "--help-all 包含彩蛋" "$all_help" "彩蛋"
assert_contains "--help-all 列出 snowflake 彩蛋" "$all_help" "snowflake"
snowflake_out="$(run_apm snowflake)"
assert_contains "snowflake 彩蛋输出留言" "$snowflake_out" "看，雪花！Do u wanna build a snowman~"
assert_contains "snowflake 彩蛋致谢 NixOS 适配者" "$snowflake_out" "SunnyPai"
assert_not_contains "重定向 snowflake 输出时不带颜色转义" "$snowflake_out" $'\033['
assert_eq "直接运行 apm 等价于 --help" "$help_out" "$(run_apm)"

# 进度条隐藏光标后，正常收尾和 Ctrl+C/异常退出都必须把光标显示回来
cursor_out="$(bash -c '
    . "'"$REPO_ROOT"'/src/usr/libexec/apm/apm-lib.sh"
    APM_CURSOR_HIDDEN=1
    _apm_cursor_show
    printf " flag=%s" "$APM_CURSOR_HIDDEN"
' 2>&1)"
assert_contains "光标恢复输出显示序列" "$cursor_out" "?25h"
assert_contains "光标恢复后状态清零" "$cursor_out" "flag=0"
trap_out="$(bash -c '
    . "'"$REPO_ROOT"'/src/usr/libexec/apm/apm-lib.sh"
    _apm_dl_progress_enabled() { return 0; }
    _apm_cursor_hide
    exit 0
' 2>&1)"
assert_contains "退出时 EXIT trap 恢复光标" "$trap_out" "?25h"
int_out="$(bash -c '
    . "'"$REPO_ROOT"'/src/usr/libexec/apm/apm-lib.sh"
    _apm_dl_progress_enabled() { return 0; }
    _apm_cursor_hide
    kill -INT $$
    sleep 1
    echo still-running
' 2>&1)"
assert_contains "Ctrl+C 时恢复光标" "$int_out" "?25h"
assert_not_contains "Ctrl+C 后不再继续执行" "$int_out" "still-running"
noshow="$(bash -c '
    . "'"$REPO_ROOT"'/src/usr/libexec/apm/apm-lib.sh"
    _apm_cursor_hide
    printf "%s" "$APM_CURSOR_HIDDEN"
' 2>/dev/null)"
assert_eq "非 TTY 不隐藏光标" "0" "$noshow"

# ===========================================================================
# 16. 安装失败回滚：不能留下数据库里没有记录、apm remove 删不掉的垃圾
# ===========================================================================
# fake-blocked 2.0 会写入包目录之外的一个只读目录：解包到一半 tar 会失败，
# 正好覆盖“文件已经写进系统、后面才失败”的路径，用来验证失败回滚。
build_blocked_deb() { # 版本 是否越界(0/1) 输出 deb
    rm -rf "$WORK/data/fake-blocked"
    local d
    d="$(pkg_data fake-blocked)"
    mkdir -p "$d/var/lib/apm/fake-blocked/files/core/opt/fb" \
             "$d/var/lib/apm/fake-blocked/entries/applications"
    printf 'fake-base\n' > "$d/var/lib/apm/fake-blocked/info"
    printf '%s\n' "$1" > "$d/var/lib/apm/fake-blocked/files/core/opt/fb/version.txt"
    printf '%s\n' "$1" > "$d/var/lib/apm/fake-blocked/files/core/opt/fb/only-in-$1"
    printf 'desktop\n' > "$d/var/lib/apm/fake-blocked/entries/applications/fake-blocked.desktop"
    if [ "$2" = "1" ]; then
        mkdir -p "$d/opt/readonly"
        printf 'outside\n' > "$d/opt/readonly/blocked"
    fi
    make_deb "$3" fake-blocked "$1" "" "$d"
}

# 1.0：干净版本，可以正常安装
build_blocked_deb 1.0 0 "$WORK/debs/fake-blocked_1.0_all.deb"
cp "$WORK/debs/fake-blocked_1.0_all.deb" "$REPO/pool/"
rebuild_repo
run_apm update >/dev/null
run_apm install -y fake-blocked >/dev/null
assert_eq "回滚测试包基线版本" "1.0" \
    "$(cat "$(state)/fake-blocked/files/core/opt/fb/version.txt" 2>/dev/null)"

# 2.0：新增文件 + 一个越界路径（只读目录里写不进去）
build_blocked_deb 2.0 1 "$WORK/debs/fake-blocked_2.0_all.deb"
rm -f "$REPO/pool/fake-blocked_1.0_all.deb"
cp "$WORK/debs/fake-blocked_2.0_all.deb" "$REPO/pool/"
rebuild_repo
run_apm update >/dev/null
mkdir -p "$ROOT/opt/readonly"

# 16.1 升级失败：旧版本的文件和数据库记录都要恢复，新版本文件不能残留
chmod 0555 "$ROOT/opt/readonly"
out="$(run_apm install -y --force-outside-paths 'fake-blocked=2.0')" || true
chmod 0755 "$ROOT/opt/readonly"
assert_contains "升级失败时提示回滚" "$out" "正在回滚已写入的文件"
assert_contains "升级失败时报告已回滚" "$out" "安装失败，已回滚到安装前的状态"
assert_eq "升级失败后数据库版本仍是 1.0" "1.0" \
    "$(awk '$1=="Version:"{print $2; exit}' "$(state)/apm-conf/db/fake-blocked/status")"
assert_contains "升级失败后 control 快照恢复为旧版本" \
    "$(cat "$(state)/apm-conf/db/fake-blocked/control" 2>/dev/null)" "Version: 1.0"
assert_eq "升级失败后文件内容恢复为 1.0" "1.0" \
    "$(cat "$(state)/fake-blocked/files/core/opt/fb/version.txt" 2>/dev/null)"
assert_file "$(state)/fake-blocked/files/core/opt/fb/only-in-1.0" \
    "升级失败后旧版本独有文件恢复"
assert_no_file "$(state)/fake-blocked/files/core/opt/fb/only-in-2.0" \
    "升级失败后新版本文件不残留"
assert_no_file "$ROOT/opt/readonly/blocked" "升级失败后越界文件不残留"
assert_eq "升级失败后没有事务残留" "" \
    "$(find "$(state)" -maxdepth 1 -name '.txn.*' -print 2>/dev/null)"

# 16.2 重新安装时自动清理上次失败留下的目录
run_apm remove -y fake-blocked >/dev/null
mkdir -p "$(state)/fake-blocked/files/core/opt/fb"
printf 'junk\n' > "$(state)/fake-blocked/files/core/opt/fb/junk"
out="$(run_apm install -y --force-outside-paths fake-blocked)"
assert_contains "安装时提示清理残留" "$out" "上次安装失败留下的目录"
assert_no_file "$(state)/fake-blocked/files/core/opt/fb/junk" "残留垃圾被清理"
assert_eq "重新安装成功" "2.0" \
    "$(cat "$(state)/fake-blocked/files/core/opt/fb/version.txt" 2>/dev/null)"

# 16.3 新装失败：包目录、数据库、staging、事务目录都不能残留
run_apm remove -y fake-blocked >/dev/null
chmod 0555 "$ROOT/opt/readonly"
out="$(run_apm install -y --force-outside-paths fake-blocked)" || true
chmod 0755 "$ROOT/opt/readonly"
assert_contains "新装失败时提示回滚" "$out" "正在回滚已写入的文件"
assert_contains "新装失败时报告已回滚" "$out" "安装失败，已回滚到安装前的状态"
assert_no_file "$(state)/fake-blocked" "新装失败后包目录不残留"
assert_no_file "$(state)/apm-conf/db/fake-blocked" "新装失败后数据库记录不残留"
assert_no_file "$ROOT/opt/readonly/blocked" "新装失败后越界文件不残留"
assert_eq "新装失败后没有 staging/事务残留" "" \
    "$(find "$(state)" -maxdepth 1 \( -name '.txn.*' -o -name '.stage.*' \) -print 2>/dev/null)"

# 16.4 数据库里没有记录、但目录还在的残留：apm remove 必须能清理
mkdir -p "$(state)/ghost-app/files/core" "$HOMES/.apm/ghost-app"
printf 'junk\n' > "$(state)/ghost-app/files/core/junk"
out="$(run_apm remove -y ghost-app)"
assert_contains "残留目录会被识别" "$out" "残留"
assert_no_file "$(state)/ghost-app" "apm remove 清掉残留包目录"
assert_no_file "$HOMES/.apm/ghost-app" "apm remove 清掉残留的用户数据"
mkdir -p "$(state)/ghost-two"
out="$(run_apm remove -y 'ghost-*')"
assert_no_file "$(state)/ghost-two" "通配符也能匹配残留目录"

# 16.5 被 kill -9/断电打断的事务：下次命令自动回滚
tdir="$(state)/.txn.recover-test"
mkdir -p "$tdir/backup$(state)/restore-pkg"
printf 'pkg=restore-pkg\npkg_existed=1\ndb_existed=0\nstaging=\nlistfile=\n' > "$tdir/meta"
printf 'old\n' > "$tdir/backup$(state)/restore-pkg/old.txt"
printf '%s\n' "$(state)/restore-pkg/old.txt" > "$tdir/backed"
printf '%s\n' "$(state)/restore-pkg/new.txt" > "$tdir/created"
mkdir -p "$(state)/restore-pkg"
printf 'half\n' > "$(state)/restore-pkg/new.txt"
out="$(run_apm clean)"
assert_contains "发现中断的事务并回滚" "$out" "上次未完成的安装"
assert_eq "事务备份的旧文件已挪回" "old" \
    "$(cat "$(state)/restore-pkg/old.txt" 2>/dev/null)"
assert_no_file "$(state)/restore-pkg/new.txt" "事务新建的半成品已删除"
assert_no_file "$tdir" "事务目录已清理"
run_apm remove -y restore-pkg >/dev/null

# 16.6 解包途中被 kill -9：没有事务引用的 staging 也要清掉
mkdir -p "$(state)/.stage.orphan"
printf 'half\n' > "$(state)/.stage.orphan/half"
printf 'x\n' > "$(state)/.stage.orphan.list"
out="$(run_apm clean)"
assert_no_file "$(state)/.stage.orphan" "孤儿 staging 目录已清理"
assert_no_file "$(state)/.stage.orphan.list" "孤儿 staging 清单已清理"

# 16.7 事务单元测试：直接验证“覆盖的旧文件恢复、新建的文件/目录删除”
TXNROOT="$WORK/txn-unit"
rm -rf "$TXNROOT"
mkdir -p "$TXNROOT/root/var/lib/apm/demo/files" "$TXNROOT/state" \
         "$TXNROOT/stage/var/lib/apm/demo/files/newdir"
printf 'old-content\n' > "$TXNROOT/root/var/lib/apm/demo/files/keep"
printf 'new-content\n' > "$TXNROOT/stage/var/lib/apm/demo/files/keep"
printf 'added\n' > "$TXNROOT/stage/var/lib/apm/demo/files/added"
printf 'nested\n' > "$TXNROOT/stage/var/lib/apm/demo/files/newdir/nested"
env APM_ROOT="$TXNROOT/root" APM_STATE_DIR="$TXNROOT/state" APM_LANG=en bash -c '
    . "$1/src/usr/libexec/apm/apm-lib.sh"
    . "$1/src/usr/libexec/apm/apm-install.sh"
    _apm_txn_begin demo "$2" "$2.list" || exit 1
    trap "_apm_txn_rollback" EXIT
    _apm_apply_staging "$2" || exit 1
    exit 1   # 模拟写入之后失败，EXIT trap 负责回滚
' _ "$REPO_ROOT" "$TXNROOT/stage" > "$WORK/txn-unit.out" 2>&1 || true
assert_eq "事务回滚恢复被覆盖的旧文件" "old-content" \
    "$(cat "$TXNROOT/root/var/lib/apm/demo/files/keep" 2>/dev/null)"
assert_no_file "$TXNROOT/root/var/lib/apm/demo/files/added" "事务回滚删除本次新建的文件"
assert_no_file "$TXNROOT/root/var/lib/apm/demo/files/newdir" "事务回滚删除本次新建的目录"
assert_eq "事务回滚后没有事务目录" "" \
    "$(find "$TXNROOT/state" -maxdepth 1 -name '.txn.*' -print 2>/dev/null)"
assert_eq "事务回滚后没有 staging 残留" "" \
    "$(find "$TXNROOT/state" -maxdepth 1 -name '.stage.*' -print 2>/dev/null)"

# ===========================================================================
# 17. 并发锁：写操作互斥、可等待/超时，只读命令不受影响
# ===========================================================================
lockfile="$(state)/.lock"
mkdir -p "$(state)"
rm -f "$WORK/lock-ready"
( flock 9; : > "$WORK/lock-ready"; sleep 30 ) 9>>"$lockfile" &
lock_holder=$!
for _i in $(seq 1 200); do [ -e "$WORK/lock-ready" ] && break; sleep 0.02; done
assert_file "$WORK/lock-ready" "测试进程已占用 APM 锁"

# 17.1 写操作默认等待；APM_LOCK_TIMEOUT 可以限制等待时间并报错
SECONDS=0
out="$(APM_LOCK_TIMEOUT=1 run_apm clean)" || true
elapsed=$SECONDS
assert_contains "写操作等待并发锁" "$out" "另一个 APM 操作正在进行"
assert_contains "写操作等待并发锁超时" "$out" "等待 APM 并发锁超时"
if [ "$elapsed" -ge 1 ]; then pass; else fail "并发锁超时没有等待（elapsed=$elapsed）"; fi

# 17.2 只读命令不拿锁：锁被占用时仍然可用
out="$(run_apm list --installed)"
assert_contains "只读命令不受并发锁影响" "$out" "Listing..."

# 17.3 写操作会一直等到锁释放（默认无超时），然后正常执行
wait_out="$WORK/lock-wait.out"
( run_apm clean > "$wait_out" 2>&1 ) &
lock_waiter=$!
wait_msg=0
for _i in $(seq 1 200); do
    if grep -q '另一个 APM 操作正在进行' "$wait_out" 2>/dev/null; then
        wait_msg=1
        break
    fi
    sleep 0.02
done
if [ "$wait_msg" = "1" ]; then pass; else fail "写操作没有提示正在等待锁"; fi
kill "$lock_holder" 2>/dev/null || true
wait "$lock_holder" 2>/dev/null || true
wait "$lock_waiter" 2>/dev/null || true
assert_contains "锁释放后等待的写操作继续执行" "$(cat "$wait_out" 2>/dev/null)" "已清理"

# 17.4 锁完全释放后，普通写操作不再等待
out="$(APM_LOCK_TIMEOUT=5 run_apm clean)"
assert_contains "锁释放后写操作直接成功" "$out" "已清理"
assert_file "$lockfile" "锁文件常驻（删除会让并发进程各拿一把锁）"

# ===========================================================================
# 18. 运维策略：索引 TTL、缓存上限、空间预检、无引用 base 回收
# ===========================================================================
# 清掉前面测试可能留下的包，保证本节从干净状态开始
run_apm remove -y fake-app >/dev/null 2>&1 || true
run_apm remove -y fake-addon >/dev/null 2>&1 || true
run_apm remove -y fake-base >/dev/null 2>&1 || true

# 18.1 索引 TTL：超过 APM_REPO_MAX_AGE 时自动刷新；可显式关闭
sleep 2
out="$(APM_REPO_MAX_AGE=1 run_apm install -y fake-app)"
assert_contains "索引过期会自动刷新" "$out" "仓库索引已过期"
assert_file "$(state)/fake-app/files/core/opt/fake/version.txt" "TTL 自动刷新后安装成功"
assert_file "$(state)/fake-base" "依赖 base 随应用安装"

sleep 2
out="$(APM_REPO_MAX_AGE=1 APM_NO_AUTO_UPDATE=1 run_apm install -y fake-app)"
assert_contains "APM_NO_AUTO_UPDATE=1 时不自动刷新" "$out" "APM_NO_AUTO_UPDATE=1"
assert_contains "关闭自动刷新后仍使用旧索引" "$out" "已是最新版本"

# 18.2 缓存上限：超过 APM_CACHE_MAX_MB 时从最旧的缓存开始清理
cache_dir="$(state)/apm-conf/cache"
mkdir -p "$cache_dir"
head -c 2097152 /dev/zero > "$cache_dir/old-cache-test.deb"
touch -d '2020-01-01 00:00:00' "$cache_dir/old-cache-test.deb"
out="$(APM_CACHE_MAX_MB=1 run_apm install -y fake-app)"
assert_no_file "$cache_dir/old-cache-test.deb" "超过缓存上限时清理最旧的缓存"
assert_contains "清理旧缓存有提示" "$out" "旧缓存"

# 18.3 空间预检：余量要求超过可用空间时，在写系统之前就报错
out="$(APM_DISK_MARGIN_MB=10000000 run_apm install -y fake-addon)" || true
assert_contains "空间不足时提前报错" "$out" "磁盘空间不足"
assert_no_file "$(state)/fake-addon" "空间不足时不写包目录"
assert_no_file "$(state)/apm-conf/db/fake-addon" "空间不足时不写数据库"
assert_eq "空间预检失败后没有 staging/事务残留" "" \
    "$(find "$(state)" -maxdepth 1 \( -name '.txn.*' -o -name '.stage.*' \) -print 2>/dev/null)"

# 18.4 无引用 base 回收：有应用引用时不动；普通 autoremove 只提示；
#      --bases 才真正回收手动安装、无人引用的 base
run_apm install -y fake-base >/dev/null   # 已安装，显式安装会把 Auto 置回 0
run_apm install -y fake-app >/dev/null
out="$(run_apm autoremove --bases -y)"
assert_file "$(state)/fake-base/files/ace-env/etc/os-release" "被应用引用的 base 不会被回收"

run_apm remove -y fake-app >/dev/null
out="$(run_apm autoremove)"
assert_contains "普通 autoremove 提示可回收 base" "$out" "没有被任何已安装包使用"
assert_file "$(state)/fake-base/files/ace-env/etc/os-release" "普通 autoremove 不删手动 base"

out="$(run_apm autoremove --bases -y)"
assert_contains "回收 base 时输出卸载信息" "$out" "fake-base"
assert_no_file "$(state)/fake-base" "无引用 base 目录已删除"
assert_no_file "$(state)/apm-conf/db/fake-base" "无引用 base 数据库记录已删除"

# 18.5 /etc/apm/apm.conf：配置文件生效，环境变量优先
mkdir -p "$ROOT/etc/apm"
printf 'APM_CACHE_MAX_MB=7\nAPM_NO_AUTO_UPDATE=1\n' > "$ROOT/etc/apm/apm.conf"
conf_val="$(env -u APM_CACHE_MAX_MB -u APM_NO_AUTO_UPDATE APM_ROOT="$ROOT" bash -c '
    . "$1/src/usr/libexec/apm/apm-lib.sh"
    printf "%s|%s" "$APM_CACHE_MAX_MB" "$APM_NO_AUTO_UPDATE"
' _ "$REPO_ROOT")"
assert_eq "配置文件里的运维参数生效" "7|1" "$conf_val"
conf_val="$(env -u APM_NO_AUTO_UPDATE APM_ROOT="$ROOT" APM_CACHE_MAX_MB=9 bash -c '
    . "$1/src/usr/libexec/apm/apm-lib.sh"
    printf "%s|%s" "$APM_CACHE_MAX_MB" "$APM_NO_AUTO_UPDATE"
' _ "$REPO_ROOT")"
assert_eq "环境变量优先于配置文件" "9|1" "$conf_val"
rm -f "$ROOT/etc/apm/apm.conf"

# 18.6 下载 UA：apm/<版本号>，索引/配置与软件包下载都要带
UA_WORK="$WORK/ua"
rm -rf "$UA_WORK"
mkdir -p "$UA_WORK/bin"
cat > "$UA_WORK/bin/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" > "$UA_ARGS_FILE"
out=""
prev=""
for a in "$@"; do
    [ "$prev" = "-o" ] && out="$a"
    prev="$a"
done
[ -n "$out" ] || exit 22
printf 'ok\n' > "$out"
EOF
chmod 0755 "$UA_WORK/bin/curl"
PATH="$UA_WORK/bin:$PATH" UA_ARGS_FILE="$UA_WORK/args" APM_VERSION=9.9.9 \
    bash -c '. "$1/src/usr/libexec/apm/apm-lib.sh"; apm_http_get "https://example.invalid/x" "$2"' \
    _ "$REPO_ROOT" "$UA_WORK/dest"
assert_contains "索引/配置下载带 apm 版本 UA" "$(cat "$UA_WORK/args")" "--user-agent"
assert_contains "索引/配置下载 UA 为 apm/9.9.9" "$(cat "$UA_WORK/args")" "apm/9.9.9"

# 18.7 下载失败原因：errorMessage 为空时从 aria2 日志兜底，不再只显示"未知错误"
A2_LOG="$WORK/aria2.log"
printf '12/12 10:00:00 [NOTICE] ok\n12/12 10:00:01 [ERROR] CUID#7 - Download aborted. URI=http://host/x.deb\n' > "$A2_LOG"
reason="$(bash -c '. "$1/src/usr/libexec/apm/apm-lib.sh"; _apm_dl_reason "" "" "$2"' _ "$REPO_ROOT" "$A2_LOG")"
assert_contains "失败原因回退到 aria2 日志" "$reason" "Download aborted"
reason="$(bash -c '. "$1/src/usr/libexec/apm/apm-lib.sh"; _apm_dl_reason "超时。" "" "$2"' _ "$REPO_ROOT" "$A2_LOG")"
assert_eq "已有 errorMessage 时原样保留" "超时。" "$reason"

# 19. 本地 deb 参数去重与同包名冲突
DUP_DIR="$WORK/dup-local"
rm -rf "$DUP_DIR"
mkdir -p "$DUP_DIR"
DUP_DATA="$(pkg_data dup-local)"
mkdir -p "$DUP_DATA/var/lib/apm/dup-local/files/core"
printf 'hello\n' > "$DUP_DATA/var/lib/apm/dup-local/files/core/hello.txt"
make_deb "$DUP_DIR/dup-local_1.0_all.deb" dup-local 1.0 "" "$DUP_DATA"
out="$(run_apm install -y "$DUP_DIR/dup-local_1.0_all.deb" "$DUP_DIR/dup-local_1.0_all.deb")"
assert_eq "重复本地 deb 只安装一次" "1" \
    "$(printf '%s\n' "$out" | grep -c '安装 dup-local 1.0')"
assert_file "$(state)/dup-local/files/core/hello.txt" "去重后本地包已安装"
run_apm remove -y dup-local >/dev/null

cp "$DUP_DIR/dup-local_1.0_all.deb" "$DUP_DIR/a.deb"
cp "$DUP_DIR/dup-local_1.0_all.deb" "$DUP_DIR/b.deb"
out="$(run_apm install -y "$DUP_DIR/a.deb" "$DUP_DIR/b.deb" 2>&1)" || true
assert_eq "版本相同且内容相同的本地 deb 只装一次" "1" \
    "$(printf '%s\n' "$out" | grep -c '安装 dup-local 1.0')"
assert_file "$(state)/dup-local/files/core/hello.txt" "同版本本地 deb 去重后已安装"
run_apm remove -y dup-local >/dev/null

# 同包名不同版本：按 apt 的候选选择，取最高版本
DUP2_DATA="$(pkg_data dup-local)"
mkdir -p "$DUP2_DATA/var/lib/apm/dup-local/files/core"
rm -f "$DUP2_DATA/var/lib/apm/dup-local/files/core/hello.txt"
printf 'hello 2\n' > "$DUP2_DATA/var/lib/apm/dup-local/files/core/hello2.txt"
make_deb "$DUP_DIR/dup-local_2.0_all.deb" dup-local 2.0 "" "$DUP2_DATA"
out="$(run_apm install -y "$DUP_DIR/dup-local_1.0_all.deb" "$DUP_DIR/dup-local_2.0_all.deb" 2>&1)"
assert_contains "同包名本地 deb 取最高版本" "$out" "选择较高版本 2.0"
assert_file "$(state)/dup-local/files/core/hello2.txt" "最高版本本地包已安装"
assert_no_file "$(state)/dup-local/files/core/hello.txt" "较低版本内容未安装"
run_apm remove -y dup-local >/dev/null

# 本地 deb 与同名仓库包同时指定时，本地 deb 优先（apt 的行为）
out="$(run_apm install -y "$DUP_DIR/dup-local_1.0_all.deb" dup-local 2>&1)"
assert_contains "本地 deb 优先于同名仓库包" "$out" "本地 deb 优先"
assert_file "$(state)/dup-local/files/core/hello.txt" "本地 deb 覆盖仓库候选"
run_apm remove -y dup-local >/dev/null

# 本地 deb 之间的依赖要自动排在前面，不能依赖参数顺序
DEP_DATA="$(pkg_data localdep)"
mkdir -p "$DEP_DATA/var/lib/apm/localdep/files/core"
printf 'dep\n' > "$DEP_DATA/var/lib/apm/localdep/files/core/dep.txt"
make_deb "$DUP_DIR/localdep_1.0_all.deb" localdep 1.0 "" "$DEP_DATA"
APP_DATA="$(pkg_data localapp)"
mkdir -p "$APP_DATA/var/lib/apm/localapp/files/core"
printf 'app\n' > "$APP_DATA/var/lib/apm/localapp/files/core/app.txt"
make_deb "$DUP_DIR/localapp_1.0_all.deb" localapp 1.0 "localdep" "$APP_DATA"
out="$(run_apm install -y "$DUP_DIR/localapp_1.0_all.deb" "$DUP_DIR/localdep_1.0_all.deb")"
assert_contains "本地 deb 依赖被自动先装" "$out" "安装 localdep 1.0"
assert_file "$(state)/localdep/files/core/dep.txt" "本地依赖包已安装"
assert_file "$(state)/localapp/files/core/app.txt" "依赖它的本地包已安装"
run_apm remove -y localapp localdep >/dev/null

out="$(run_apm install -y 'fake-app=1.0' 'fake-app=2.0' 2>&1)" || true
assert_contains "同一包名指定多个版本时采用最后一个" "$out" "采用最后指定的"
assert_file "$(state)/fake-app" "最后指定的版本参数生效"

# 20. Provides / Conflicts / Recommends / apm check
REL_DIR="$WORK/rel"
rm -rf "$REL_DIR"
mkdir -p "$REL_DIR"
rel_data() { # 包名
    local pkg="$1" d
    d="$(pkg_data "$pkg")"
    mkdir -p "$d/var/lib/apm/$pkg/files/core"
    printf '%s\n' "$pkg" > "$d/var/lib/apm/$pkg/files/core/name.txt"
    printf '%s\n' "$d"
}
rel_provider_data="$(rel_data rel-provider)"
make_deb "$REL_DIR/rel-provider_1.0_all.deb" rel-provider 1.0 "" "$rel_provider_data" \
    "Provides: rel-virt"
rel_consumer_data="$(rel_data rel-consumer)"
make_deb "$REL_DIR/rel-consumer_1.0_all.deb" rel-consumer 1.0 "rel-virt" "$rel_consumer_data"
rel_conflict_a_data="$(rel_data rel-conflict-a)"
make_deb "$REL_DIR/rel-conflict-a_1.0_all.deb" rel-conflict-a 1.0 "" "$rel_conflict_a_data"
rel_conflict_b_data="$(rel_data rel-conflict-b)"
make_deb "$REL_DIR/rel-conflict-b_1.0_all.deb" rel-conflict-b 1.0 "" "$rel_conflict_b_data" \
    "Conflicts: rel-conflict-a"
rel_conflict_c_data="$(rel_data rel-conflict-c)"
make_deb "$REL_DIR/rel-conflict-c_1.0_all.deb" rel-conflict-c 1.0 "" "$rel_conflict_c_data" \
    "Conflicts: rel-conflict-a"
rel_recommend_data="$(rel_data rel-recommend)"
make_deb "$REL_DIR/rel-recommend_1.0_all.deb" rel-recommend 1.0 "" "$rel_recommend_data" \
    "Recommends: rel-provider"
cp "$REL_DIR"/*.deb "$REL_DIR"/*.deb.meta "$REPO/pool/"
rebuild_repo
run_apm update >/dev/null

out="$(run_apm install -y rel-consumer)"
assert_file "$(state)/rel-provider/files/core/name.txt" "Provides 虚拟包依赖已安装提供者"
assert_file "$(state)/rel-consumer/files/core/name.txt" "依赖虚拟包的包已安装"
out="$(run_apm check)"
assert_contains "apm check 正常通过" "$out" "检查通过"
run_apm remove -y rel-provider >/dev/null
assert_no_file "$(state)/rel-provider" "卸载 Provides 提供者时包含虚拟依赖方"
assert_no_file "$(state)/rel-consumer" "虚拟依赖方随提供者一起卸载"

run_apm install -y rel-conflict-a >/dev/null
out="$(run_apm install -y rel-conflict-b 2>&1)" || true
assert_contains "Conflicts 与已安装包冲突时拒绝" "$out" "冲突"
assert_no_file "$(state)/rel-conflict-b" "冲突包未安装"
run_apm remove -y rel-conflict-a >/dev/null

# 批量安装中第二个包冲突时，整批回滚（第一个包也不能留下）
out="$(run_apm install -y rel-conflict-a rel-conflict-b 2>&1)" || true
assert_contains "批量失败时报告冲突" "$out" "冲突"
assert_no_file "$(state)/rel-conflict-a" "批量失败后已安装的第一个包已回滚"
assert_no_file "$(state)/rel-conflict-b" "批量失败后第二个包未安装"

# 已安装的前序包声明的 Conflicts 也要反向限制本包
out="$(run_apm install -y rel-conflict-c rel-conflict-a 2>&1)" || true
assert_contains "反向声明冲突时拒绝" "$out" "冲突"
assert_no_file "$(state)/rel-conflict-c" "反向冲突拒绝后第一个包已回滚"
assert_no_file "$(state)/rel-conflict-a" "反向冲突拒绝后第二个包未安装"

# 破坏依赖后 apm check 能发现
run_apm install -y rel-consumer >/dev/null
rm -rf "$(state)/rel-provider" "$(state)/apm-conf/db/rel-provider"
out="$(run_apm check 2>&1)" || true
assert_contains "apm check 报告缺失依赖" "$out" "依赖不满足"
run_apm remove -y rel-consumer >/dev/null

out="$(run_apm install -y rel-recommend)"
assert_file "$(state)/rel-provider/files/core/name.txt" "默认安装 Recommends"
run_apm remove -y rel-recommend rel-provider >/dev/null
out="$(run_apm install -y --no-install-recommends rel-recommend)"
assert_no_file "$(state)/rel-provider" "--no-install-recommends 不安装推荐包"
assert_file "$(state)/rel-recommend/files/core/name.txt" "不装推荐包时主包仍安装"
run_apm remove -y rel-recommend >/dev/null

# 本地 deb 的 Pre-Depends
predep_data="$(rel_data local-predep)"
make_deb "$REL_DIR/local-predep_1.0_all.deb" local-predep 1.0 "" "$predep_data" \
    "Pre-Depends: localdep"
out="$(run_apm install -y "$REL_DIR/local-predep_1.0_all.deb" "$DUP_DIR/localdep_1.0_all.deb")"
assert_file "$(state)/localdep/files/core/dep.txt" "本地 Pre-Depends 被先安装"
assert_file "$(state)/local-predep/files/core/name.txt" "本地预依赖包已安装"
run_apm remove -y local-predep localdep >/dev/null

out="$(run_apm install -y rel-conflict-a >/dev/null; run_apm log 20)"
assert_contains "apm log 记录安装操作" "$out" "install"
assert_contains "apm log 记录包名" "$out" "rel-conflict-a"
run_apm remove -y rel-conflict-a >/dev/null
out="$(run_apm log 20)"
assert_contains "apm log 记录卸载操作" "$out" "remove"

# 21. Provides + Conflicts + Replaces 的自动包替换
old_repl_data="$(rel_data old-repl)"
make_deb "$REL_DIR/old-repl_1.0_all.deb" old-repl 1.0 "" "$old_repl_data"
old_user_data="$(rel_data old-user)"
make_deb "$REL_DIR/old-user_1.0_all.deb" old-user 1.0 "old-repl" "$old_user_data"
new_repl_data="$(rel_data new-repl)"
make_deb "$REL_DIR/new-repl_2.0_all.deb" new-repl 2.0 "" "$new_repl_data" \
    "Conflicts: old-repl
Replaces: old-repl
Provides: old-repl"
new_bad_data="$(rel_data new-bad)"
make_deb "$REL_DIR/new-bad_2.0_all.deb" new-bad 2.0 "" "$new_bad_data" \
    "Conflicts: old-repl
Replaces: old-repl"
cp "$REL_DIR/old-repl_1.0_all.deb" "$REL_DIR/old-user_1.0_all.deb" \
   "$REL_DIR/new-repl_2.0_all.deb" "$REL_DIR/new-bad_2.0_all.deb" \
   "$REL_DIR"/*.deb.meta "$REPO/pool/"
rebuild_repo
run_apm update >/dev/null

out="$(run_apm install -y old-repl old-user)"
assert_file "$(state)/old-repl/files/core/name.txt" "替换前旧包已安装"
assert_file "$(state)/old-user/files/core/name.txt" "依赖旧包的包已安装"
mkdir -p "$HOMES/.apm/old-repl"
printf 'old-data\n' > "$HOMES/.apm/old-repl/marker"
out="$(run_apm install -y new-repl)"
assert_contains "自动替换提示" "$out" "自动替换"
assert_contains "替换计划提前展示" "$out" "将会移除"
assert_no_file "$(state)/old-repl" "替换后旧包已移除"
assert_file "$(state)/new-repl/files/core/name.txt" "替换包已安装"
assert_file "$(state)/old-user/files/core/name.txt" "依赖旧包的用户包保留"
assert_no_file "$HOMES/.apm/old-repl" "自动替换不保留旧包用户数据"
out="$(run_apm check)"
assert_contains "Provides 让旧依赖关系继续成立" "$out" "检查通过"
run_apm remove -y old-user new-repl >/dev/null

# 自动替换允许处理旧包的目录外文件
old_out_data="$(rel_data old-out)"
mkdir -p "$old_out_data/usr/bin"
printf 'outside\n' > "$old_out_data/usr/bin/old-out-marker"
make_deb "$REL_DIR/old-out_1.0_all.deb" old-out 1.0 "" "$old_out_data"
new_out_data="$(rel_data new-out)"
make_deb "$REL_DIR/new-out_2.0_all.deb" new-out 2.0 "" "$new_out_data" \
    "Conflicts: old-out
Replaces: old-out
Provides: old-out"
cp "$REL_DIR/old-out_1.0_all.deb" "$REL_DIR/new-out_2.0_all.deb" \
   "$REL_DIR"/*.deb.meta "$REPO/pool/"
rebuild_repo
run_apm update >/dev/null
run_apm install -y --force-outside-paths old-out >/dev/null
assert_file "$ROOT/usr/bin/old-out-marker" "替换前的目录外文件已写入"
out="$(run_apm install -y new-out)"
assert_file "$(state)/new-out/files/core/name.txt" "允许目录外文件的包完成自动替换"
assert_no_file "$ROOT/usr/bin/old-out-marker" "自动替换清理旧包目录外文件"
assert_no_file "$(state)/old-out" "自动替换清理旧包目录"
run_apm remove -y new-out >/dev/null

# 没有 Provides 满足旧包的反向依赖时，替换必须拒绝
run_apm install -y old-repl old-user >/dev/null
out="$(run_apm install -y new-bad 2>&1)" || true
assert_contains "无可满足的 Provides 时拒绝替换" "$out" "无法自动替换"
assert_file "$(state)/old-repl/files/core/name.txt" "拒绝替换后旧包保留"
assert_no_file "$(state)/new-bad" "拒绝替换后新包未安装"
assert_file "$(state)/old-user/files/core/name.txt" "拒绝替换后依赖旧包的用户包保留"
run_apm remove -y old-user old-repl >/dev/null

# 22. Recommends 预检查与失败隔离
rec_parent_data="$(rel_data rec-parent-conflict)"
make_deb "$REL_DIR/rec-parent-conflict_1.0_all.deb" rec-parent-conflict 1.0 "" "$rec_parent_data" \
    "Recommends: rel-conflict-b"
rec_parent_evil_data="$(rel_data rec-parent-evil)"
make_deb "$REL_DIR/rec-parent-evil_1.0_all.deb" rec-parent-evil 1.0 "" "$rec_parent_evil_data" \
    "Recommends: evil-path, rel-provider"
cp "$REL_DIR/rec-parent-conflict_1.0_all.deb" \
   "$REL_DIR/rec-parent-evil_1.0_all.deb" "$REL_DIR"/*.deb.meta "$REPO/pool/"
rebuild_repo
run_apm update >/dev/null

run_apm install -y rel-conflict-a >/dev/null
out="$(run_apm install -y rec-parent-conflict)"
assert_file "$(state)/rec-parent-conflict/files/core/name.txt" "推荐包冲突时主包仍安装"
assert_no_file "$(state)/rel-conflict-b" "无法安装的推荐包被跳过"
assert_not_contains "冲突推荐包不进入计划" "$out" "rel-conflict-b"
run_apm remove -y rec-parent-conflict rel-conflict-a >/dev/null

out="$(run_apm install -y rec-parent-evil 2>&1)"
assert_file "$(state)/rec-parent-evil/files/core/name.txt" "推荐包安装失败时主包仍安装"
assert_no_file "$(state)/evil-path" "安装失败的推荐包已回滚"
assert_file "$(state)/rel-provider/files/core/name.txt" "其它成功的推荐包保留"
assert_contains "推荐包失败不影响主包" "$out" "主安装不受影响"
run_apm remove -y rec-parent-evil rel-provider >/dev/null

# 23. 同时卸载 B、C 时，依赖于 B | C 的 D 也必须进入卸载闭包
alt_b_data="$(rel_data alt-b)"
make_deb "$REL_DIR/alt-b_1.0_all.deb" alt-b 1.0 "" "$alt_b_data"
alt_c_data="$(rel_data alt-c)"
make_deb "$REL_DIR/alt-c_1.0_all.deb" alt-c 1.0 "" "$alt_c_data"
alt_user_data="$(rel_data alt-user)"
make_deb "$REL_DIR/alt-user_1.0_all.deb" alt-user 1.0 "alt-b | alt-c" "$alt_user_data"
cp "$REL_DIR/alt-b_1.0_all.deb" "$REL_DIR/alt-c_1.0_all.deb" \
   "$REL_DIR/alt-user_1.0_all.deb" "$REL_DIR"/*.deb.meta "$REPO/pool/"
rebuild_repo
run_apm update >/dev/null
run_apm install -y alt-user alt-b alt-c >/dev/null
run_apm remove -y alt-b alt-c >/dev/null
assert_no_file "$(state)/alt-user" "同时卸载所有替代项时依赖方被一并卸载"
assert_no_file "$(state)/alt-b" "替代项 B 已卸载"
assert_no_file "$(state)/alt-c" "替代项 C 已卸载"

# 24. provider 解析失败时回退到下一个 Provides 提供者
bad_provider_data="$(rel_data bad-provider)"
make_deb "$REL_DIR/bad-provider_1.0_all.deb" bad-provider 1.0 "fb-missing" "$bad_provider_data" \
    "Provides: fb-virt"
good_provider_data="$(rel_data good-provider)"
make_deb "$REL_DIR/good-provider_1.0_all.deb" good-provider 1.0 "" "$good_provider_data" \
    "Provides: fb-virt"
fb_consumer_data="$(rel_data fb-consumer)"
make_deb "$REL_DIR/fb-consumer_1.0_all.deb" fb-consumer 1.0 "fb-virt" "$fb_consumer_data"
cp "$REL_DIR/bad-provider_1.0_all.deb" "$REL_DIR/good-provider_1.0_all.deb" \
   "$REL_DIR/fb-consumer_1.0_all.deb" "$REL_DIR"/*.deb.meta "$REPO/pool/"
rebuild_repo
run_apm update >/dev/null
out="$(run_apm install -y fb-consumer 2>&1)"
assert_file "$(state)/good-provider/files/core/name.txt" "provider 解析失败后回退到下一个提供者"
assert_no_file "$(state)/bad-provider" "失败的 provider 未被安装"
assert_file "$(state)/fb-consumer/files/core/name.txt" "回退成功后依赖方已安装"
run_apm remove -y fb-consumer good-provider >/dev/null

# 22. history.log 条数上限
HIST_ROOT="$WORK/history-cap"
rm -rf "$HIST_ROOT"
hist_lines="$(
    APM_ROOT="$HIST_ROOT" APM_STATE_DIR="$HIST_ROOT/var/lib/apm" \
    APM_CONF_DIR="$HIST_ROOT/var/lib/apm/apm-conf" APM_HISTORY_MAX_LINES=3 \
    bash -c '
        . "$1/src/usr/libexec/apm/apm-lib.sh"
        . "$1/src/usr/libexec/apm/apm-db.sh"
        for i in 1 2 3 4 5; do
            apm_history_add install "p$i" 1 2
        done
        wc -l < "$(apm_history_file)"
    ' _ "$REPO_ROOT"
)"
assert_eq "history.log 按 APM_HISTORY_MAX_LINES 截断" "3" "$(printf '%s' "$hist_lines" | tr -d ' ')"

# 23. 龙芯架构名归一化：loongarch64 与 loong64 都规范化成仓库使用的 loong64
arch_norm="$(
    APM_ROOT="$HIST_ROOT" APM_ARCH=loongarch64 \
    bash -c '. "$1/src/usr/libexec/apm/apm-lib.sh"; printf "%s" "$APM_ARCH"' _ "$REPO_ROOT"
)"
assert_eq "loongarch64 归一化为 loong64" "loong64" "$arch_norm"

# ===========================================================================
# 25. apm repack：从已安装状态重建 .deb（类似 dpkg-repack）
# ===========================================================================
repack_field() { # deb 字段
    bash -c '. "$1/src/usr/libexec/apm/apm-deb.sh"; apm_deb_control_field "$2" "$3"' \
        _ "$REPO_ROOT" "$1" "$2"
}
repack_entries() { # deb
    bash -c '. "$1/src/usr/libexec/apm/apm-deb.sh"; apm_deb_data_entries "$2"' \
        _ "$REPO_ROOT" "$1"
}
repack_extract() { # deb 目标目录
    bash -c '
        . "$1/src/usr/libexec/apm/apm-deb.sh"
        _apm_deb_member_stream "$2" data.tar | tar -xf - -C "$3" --no-same-owner
    ' _ "$REPO_ROOT" "$1" "$2"
}

# 本地包（不在仓库索引里）：control 的 Maintainer/Description/Section 只能来自
# 安装时保存的 control 快照，顺便验证 Provides/Conflicts 等关系字段。
repack_src="$(pkg_data repack-local)"
mkdir -p "$repack_src/var/lib/apm/repack-local/files/core/opt/repack"
printf 'repack-local\n' > "$repack_src/var/lib/apm/repack-local/info"
printf 'repack payload\n' > "$repack_src/var/lib/apm/repack-local/files/core/opt/repack/hello.txt"
ln -s hello.txt "$repack_src/var/lib/apm/repack-local/files/core/opt/repack/link.txt"
chmod 0750 "$repack_src/var/lib/apm/repack-local"
make_deb "$WORK/debs/repack-local_1.0_all.deb" repack-local 1.0 "" "$repack_src" \
    $'Section: utils\nProvides: repack-virtual\nConflicts: repack-conflict' all
run_apm install -y "$WORK/debs/repack-local_1.0_all.deb" >/dev/null
assert_file "$(state)/apm-conf/db/repack-local/control" "安装时保存原始 control 快照"

repack_dir="$WORK/repack-out"
mkdir -p "$repack_dir"
out="$(cd "$repack_dir" && run_apm repack repack-local)"
repack_deb="$repack_dir/repack-local_1.0_all.deb"
assert_file "$repack_deb" "repack 默认输出到当前目录 <包名>_<版本>_<架构>.deb"
assert_contains "repack 输出提示" "$out" "已重新打包 repack-local"

assert_eq "repack 保留包名" "repack-local" "$(repack_field "$repack_deb" Package)"
assert_eq "repack 保留版本" "1.0" "$(repack_field "$repack_deb" Version)"
assert_eq "repack 保留架构" "all" "$(repack_field "$repack_deb" Architecture)"
assert_eq "repack 保留 Maintainer" "APM Test <test@example.com>" "$(repack_field "$repack_deb" Maintainer)"
assert_eq "repack 保留 Description" "test package repack-local" "$(repack_field "$repack_deb" Description)"
assert_eq "repack 保留 Section" "utils" "$(repack_field "$repack_deb" Section)"
assert_eq "repack 保留 Provides" "repack-virtual" "$(repack_field "$repack_deb" Provides)"
assert_eq "repack 保留 Conflicts" "repack-conflict" "$(repack_field "$repack_deb" Conflicts)"
repack_isize="$(repack_field "$repack_deb" Installed-Size)"
case "$repack_isize" in
    '' | *[!0-9]*) fail "repack 的 Installed-Size 不是数字: $repack_isize" ;;
    *) pass ;;
esac

repack_list="$(repack_entries "$repack_deb")"
assert_contains "repack 数据包含包内文件" "$repack_list" "var/lib/apm/repack-local/files/core/opt/repack/hello.txt"
assert_contains "repack 数据包含软链接" "$repack_list" "var/lib/apm/repack-local/files/core/opt/repack/link.txt"
mkdir -p "$repack_dir/extract"
repack_extract "$repack_deb" "$repack_dir/extract"
assert_eq "repack 保留文件内容" "repack payload" \
    "$(cat "$repack_dir/extract/var/lib/apm/repack-local/files/core/opt/repack/hello.txt")"
assert_eq "repack 保留软链接目标" "hello.txt" \
    "$(readlink "$repack_dir/extract/var/lib/apm/repack-local/files/core/opt/repack/link.txt")"
assert_eq "repack 保留包目录权限" "750" \
    "$(stat -c %a "$repack_dir/extract/var/lib/apm/repack-local")"

# 重新打包出来的 deb 必须能再次安装
run_apm remove -y repack-local >/dev/null
run_apm install -y "$repack_deb" >/dev/null
assert_file "$(state)/repack-local/files/core/opt/repack/hello.txt" "repack 生成的 deb 可以通过 apm install 重新安装"
assert_eq "重新安装后的文件内容一致" "repack payload" \
    "$(cat "$(state)/repack-local/files/core/opt/repack/hello.txt")"

out="$(run_apm repack repack-local -o "$repack_dir/custom.deb")"
assert_file "$repack_dir/custom.deb" "repack -o 可以指定输出文件"

run_apm install -y fake-base >/dev/null 2>&1 || true
out="$(run_apm repack fake-base repack-local -o "$repack_dir/multi.deb" 2>&1 || true)"
assert_contains "repack 多个包不能使用 -o" "$out" "只能和单个软件包一起使用"
assert_no_file "$repack_dir/multi.deb" "repack 参数错误时不产生输出文件"
if run_apm repack no-such-repack-pkg >/dev/null 2>&1; then
    fail "repack 未安装的包应当失败"
else
    pass
fi

# base 包：解压后的 files/ace-env 必须重新压成 files/ace-env.tar.xz
base_deb="$repack_dir/fake-base.deb"
out="$(run_apm repack fake-base -o "$base_deb")"
assert_file "$base_deb" "repack 支持 base 包"
base_list="$(repack_entries "$base_deb")"
assert_contains "base repack 重新生成 ace-env.tar.xz" "$base_list" "var/lib/apm/fake-base/files/ace-env.tar.xz"
assert_not_contains "base repack 不再把解压后的 rootfs 直接放进 deb" "$base_list" "var/lib/apm/fake-base/files/ace-env/etc/os-release"
mkdir -p "$repack_dir/base-extract"
repack_extract "$base_deb" "$repack_dir/base-extract"
tar -xJf "$repack_dir/base-extract/var/lib/apm/fake-base/files/ace-env.tar.xz" \
    -C "$repack_dir/base-extract/var/lib/apm/fake-base/files"
assert_eq "base repack 的 rootfs 内容一致" "fake-rootfs" \
    "$(cat "$repack_dir/base-extract/var/lib/apm/fake-base/files/ace-env/etc/os-release")"

# 包目录之外的文件（addons 登记）也要跟着包一起重新打包
run_apm install -y fake-addon >/dev/null
addon_deb="$repack_dir/fake-addon.deb"
out="$(run_apm repack fake-addon -o "$addon_deb")"
addon_list="$(repack_entries "$addon_deb")"
assert_contains "repack 包含包内文件" "$addon_list" "var/lib/apm/fake-addon/files/core/usr/bin/addon-tool"
assert_contains "repack 包含包目录外的 addons 登记文件" "$addon_list" "var/lib/apm/fake-base/info_layer_addons.d/50-fake-addon"
run_apm remove -y fake-addon >/dev/null

printf '\n通过 %d 项，失败 %d 项\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]
