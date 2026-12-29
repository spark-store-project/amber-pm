#!/bin/bash
# =============================================================================
# apm-repack.sh —— 从已安装状态重新打包 .deb（类似 dpkg-repack）
#
# 数据来自 /var/lib/apm/<包名>/ 和安装记录；不依赖 dpkg / fakeroot：
#   * data.tar.xz：包目录（保留权限/软链接）+ 文件清单里记录的包目录外文件；
#   * control.tar.xz：优先使用安装时保存的原始 control，其次是从下载缓存或
#     仓库索引取到的完整 control，最后才从数据库里的字段补全；
#   * base 包（有 files/ace-env 和 files/bin/ace-init）会把解压后的 rootfs
#     重新压成 files/ace-env.tar.xz，而不是把整个 rootfs 直接放进 deb。
# ar 归档头和成员拼接由本脚本自己生成，和 apm-deb.sh 的解析逻辑对应。
# =============================================================================

_APM_REPACK_TMPDIR=""
_apm_repack_cleanup() {
    if [ -n "${_APM_REPACK_TMPDIR:-}" ]; then
        rm -rf -- "$_APM_REPACK_TMPDIR" 2>/dev/null || true
        _APM_REPACK_TMPDIR=""
    fi
}

# 取模板里的字段，去掉由当前安装状态决定的字段（以及仓库索引里的下载信息）。
# 参数：模板文本 额外要丢弃的字段（空格分隔）
_apm_repack_filter_control() { # template extra-drop
    local template="$1" extra_drop="${2:-}"
    local drop="Package Version Architecture Installed-Size Depends Pre-Depends Provides Conflicts Breaks Replaces Recommends Suggests Status Auto Held Installed-At Source-SHA256 Filename Size SHA256 SHA512 MD5sum Description-md5"
    [ -n "$extra_drop" ] && drop="$drop $extra_drop"
    printf '%s\n' "$template" | awk -v drop="$drop" '
        BEGIN {
            n = split(drop, a, " ")
            for (i = 1; i <= n; i++) ignored[a[i]] = 1
            skip = 0
        }
        /^[ \t]*$/ { next }
        /^[ \t]/ {
            if (!skip) print
            next
        }
        {
            skip = 0
            if (match($0, /^[^:]+:/)) {
                key = substr($0, 1, RLENGTH - 1)
                sub(/[ \t]+$/, "", key)
                if (key in ignored) {
                    skip = 1
                    next
                }
            }
            print
        }'
}

# 生成 control 文本。优先顺序：
#   1. 安装时保存的原始 control（$APM_DB_DIR/<包>/control）
#   2. 缓存里与已安装版本一致的原始 deb 的 control
#   3. 仓库索引里同版本的 stanza（包含 Maintainer/Description/Section 等）
#   4. 数据库 status 里的字段（缺失的 Maintainer/Description 用默认值补全）
_apm_repack_control() { # 包名 版本 架构 安装大小KB
    local pkg="$1" version="$2" arch="$3" size="$4"
    local dbctl template="" status_only=0
    local cached="" source="" sha="" stanza="" stanza_ver="" filtered=""
    local has_maintainer=0 has_description=0

    dbctl="$(apm_db_pkg_dir "$pkg")/control"
    if [ -s "$dbctl" ]; then
        template="$(cat -- "$dbctl" 2>/dev/null)"
    else
        # 旧版本安装的包没有 control 快照：试着从缓存里的原始 deb 取回完整 control。
        source="$(apm_db_source "$pkg" 2>/dev/null || true)"
        sha="$(apm_db_field "$pkg" Source-SHA256 2>/dev/null || true)"
        case "$source" in
            '' | */*) source="" ;;
        esac
        if [ -n "$source" ] && [ -s "$APM_CACHE_DIR/$source" ]; then
            cached="$APM_CACHE_DIR/$source"
            if [ -z "$sha" ] || [ "$(sha256sum -- "$cached" 2>/dev/null | cut -d' ' -f1)" = "$sha" ]; then
                if [ "$(apm_deb_control_field "$cached" Package 2>/dev/null)" = "$pkg" ] &&
                   [ "$(apm_deb_control_field "$cached" Version 2>/dev/null)" = "$version" ]; then
                    template="$(apm_deb_control "$cached" 2>/dev/null || true)"
                fi
            fi
        fi
        if [ -z "$template" ]; then
            stanza="$(apm_repo_stanza "$pkg" 2>/dev/null || true)"
            if [ -n "$stanza" ]; then
                stanza_ver="$(printf '%s\n' "$stanza" | awk '
                    index($0, "Version: ") == 1 { print substr($0, 10); exit }')"
                if [ "$stanza_ver" = "$version" ]; then
                    template="$stanza"
                fi
            fi
        fi
        if [ -z "$template" ]; then
            template="$(cat -- "$(apm_db_pkg_dir "$pkg")/status" 2>/dev/null)"
            status_only=1
        fi
    fi

    if [ "$status_only" = "1" ]; then
        # status 里的 Source 是 deb 文件名，不是 Debian control 的 Source 字段。
        filtered="$(_apm_repack_filter_control "$template" "Source")"
    else
        filtered="$(_apm_repack_filter_control "$template")"
    fi

    printf '%s\n' "$filtered" | grep -q '^Maintainer:' && has_maintainer=1
    printf '%s\n' "$filtered" | grep -q '^Description:' && has_description=1

    printf 'Package: %s\n' "$pkg"
    printf 'Version: %s\n' "$version"
    printf 'Architecture: %s\n' "$arch"
    printf 'Installed-Size: %s\n' "$size"
    local field val
    for field in Depends Pre-Depends Provides Conflicts Breaks Replaces Recommends Suggests; do
        val="$(apm_db_field "$pkg" "$field" 2>/dev/null || true)"
        [ -n "$val" ] && printf '%s: %s\n' "$field" "$val"
    done
    [ -n "$filtered" ] && printf '%s\n' "$filtered"
    [ "$has_maintainer" = "1" ] || printf 'Maintainer: APM Repack <apm@localhost>\n'
    [ "$has_description" = "1" ] || printf 'Description: Repacked APM package %s\n' "$pkg"
}

# 生成 data.tar.xz 的成员列表（NUL 分隔，路径相对 APM_ROOT）
_apm_repack_collect_members() { # 包名 列表文件 base(0/1)
    local pkg="$1" list="$2" base="$3"
    local filesf line rel
    : > "$list" || return 1

    printf '%s\0' "var/lib/apm/$pkg" >> "$list"
    if [ "$base" = "1" ]; then
        # 解压出来的 rootfs 会重新压成 files/ace-env.tar.xz，不能再把目录本身打进去
        ( cd "$APM_ROOT" && find "var/lib/apm/$pkg" -mindepth 1 \
            \( -path "var/lib/apm/$pkg/files/ace-env" \
               -o -path "var/lib/apm/$pkg/files/ace-env.tar.xz" \
               -o -path "var/lib/apm/$pkg/files/ace-env-gen" \
               -o -path "var/lib/apm/$pkg/files/ace-env-versions" \
               -o -path "var/lib/apm/$pkg/files/core-gen" \
               -o -path "var/lib/apm/$pkg/files/core-versions" \) -prune \
            -o -print0 ) >> "$list" || return 1
    else
        ( cd "$APM_ROOT" && find "var/lib/apm/$pkg" -mindepth 1 \
            \( -path "var/lib/apm/$pkg/files/core-gen" \
               -o -path "var/lib/apm/$pkg/files/core-versions" \) -prune \
            -o -print0 ) >> "$list" || return 1
    fi

    # 包目录之外的文件（addons 登记、--force-outside-paths 安装的路径）
    filesf="$(apm_db_pkg_dir "$pkg")/files.list"
    [ -f "$filesf" ] || return 0
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in
            "/var/lib/apm/$pkg" | "/var/lib/apm/$pkg/"*) continue ;;
        esac
        [ -e "${APM_ROOT}${line}" ] || [ -L "${APM_ROOT}${line}" ] || continue
        rel="${line#/}"
        printf '%s\0' "$rel" >> "$list" || return 1
    done < "$filesf"
    return 0
}

_apm_repack_ar() { # 输出文件 名称:文件...
    local out="$1"
    shift
    local spec name file size
    {
        printf '!<arch>\n'
        for spec in "$@"; do
            name="${spec%%:*}"
            file="${spec#*:}"
            size="$(wc -c < "$file" 2>/dev/null | tr -d ' ')" || return 1
            [ -n "$size" ] || return 1
            printf '%-16s%-12s%-6s%-6s%-8s%-10s`\n' "$name" 0 0 0 100644 "$size"
            cat -- "$file" || return 1
            if [ $((size % 2)) -eq 1 ]; then
                printf '\n'
            fi
        done
    } > "$out"
}

_apm_repack_build() { # 包名 输出文件 临时目录
    local pkg="$1" outfile="$2" tmpdir="$3"
    local pkgdir version arch base=0 size=1
    local list="$tmpdir/data.list" control
    local outside_bytes=0 bytes=0 s

    pkgdir="$(apm_pkg_root "$pkg")"
    version="$(apm_db_version "$pkg" 2>/dev/null || true)"
    arch="$(apm_db_arch "$pkg" 2>/dev/null || true)"
    [ -n "$version" ] || {
        log.error "$(printf "$(apm_t "%s: 安装记录缺少版本号，无法重新打包" "%s: the install record has no version; cannot repack")" "$pkg")"
        return 1
    }
    [ -n "$arch" ] || arch="$APM_ARCH"

    if [ -d "$pkgdir/files/ace-env" ] && [ -f "$pkgdir/files/bin/ace-init" ]; then
        base=1
    fi

    log.info "$(printf "$(apm_t "重新打包 %s %s ..." "Repacking %s %s ...")" "$pkg" "$version")"

    _apm_repack_collect_members "$pkg" "$list" "$base" || {
        log.error "$(apm_t "收集包内文件失败" "Failed to collect package files")"
        return 1
    }

    # Installed-Size 按当前安装内容估算（KB）；包目录外的文件逐个数。
    bytes="$(du -sk --apparent-size -- "$pkgdir" 2>/dev/null | cut -f1)"
    case "$bytes" in '' | *[!0-9]*) bytes=0 ;; esac
    if [ -f "$(apm_db_pkg_dir "$pkg")/files.list" ]; then
        while IFS= read -r s; do
            [ -n "$s" ] || continue
            case "$s" in
                "/var/lib/apm/$pkg" | "/var/lib/apm/$pkg/"*) continue ;;
            esac
            [ -f "${APM_ROOT}${s}" ] || continue
            outside_bytes=$((outside_bytes + $(stat -c %s -- "${APM_ROOT}${s}" 2>/dev/null || echo 0)))
        done < "$(apm_db_pkg_dir "$pkg")/files.list"
    fi
    size=$(( bytes + (outside_bytes + 1023) / 1024 ))
    [ "$size" -ge 1 ] || size=1

    control="$(_apm_repack_control "$pkg" "$version" "$arch" "$size")" || {
        log.error "$(apm_t "生成 control 失败" "Failed to generate control")"
        return 1
    }

    mkdir -p -- "$tmpdir/control" || return 1
    printf '%s\n' "$control" > "$tmpdir/control/control" || return 1
    chmod 0644 -- "$tmpdir/control/control" 2>/dev/null || true
    (
        set -o pipefail
        tar -C "$tmpdir/control" --owner=0 --group=0 --numeric-owner -cf - . | xz -c
    ) > "$tmpdir/control.tar.xz" || {
        log.error "$(apm_t "生成 control.tar.xz 失败" "Failed to create control.tar.xz")"
        return 1
    }

    if [ "$base" = "1" ]; then
        (
            set -o pipefail
            tar -C "$pkgdir/files" --owner=0 --group=0 --numeric-owner -cf - ace-env | xz -c
        ) > "$tmpdir/ace-env.tar.xz" || {
            log.error "$(apm_t "重新压缩 base 环境 rootfs 失败" "Failed to re-compress the base rootfs")"
            return 1
        }
    fi

    (
        set -o pipefail
        if [ "$base" = "1" ]; then
            tar -C "$APM_ROOT" --null --verbatim-files-from \
                --no-recursion \
                --owner=0 --group=0 --numeric-owner \
                -T "$list" -cf - \
                -C "$tmpdir" \
                --transform="s|^ace-env\\.tar\\.xz\$|var/lib/apm/$pkg/files/ace-env.tar.xz|" \
                ace-env.tar.xz
        else
            tar -C "$APM_ROOT" --null --verbatim-files-from \
                --no-recursion \
                --owner=0 --group=0 --numeric-owner \
                -T "$list" -cf -
        fi | xz -c
    ) > "$tmpdir/data.tar.xz" || {
        log.error "$(apm_t "生成 data.tar.xz 失败" "Failed to create data.tar.xz")"
        return 1
    }

    printf '2.0\n' > "$tmpdir/debian-binary" || return 1
    _apm_repack_ar "$tmpdir/output.deb" \
        "debian-binary:$tmpdir/debian-binary" \
        "control.tar.xz:$tmpdir/control.tar.xz" \
        "data.tar.xz:$tmpdir/data.tar.xz" || {
        log.error "$(apm_t "生成 deb 归档失败" "Failed to build the deb archive")"
        return 1
    }
    mv -f -- "$tmpdir/output.deb" "$outfile" || {
        log.error "$(printf "$(apm_t "无法写入输出文件: %s" "Cannot write output file: %s")" "$outfile")"
        return 1
    }
}

apm_repack_one() { # 包名 输出文件
    local pkg="$1" outfile="$2"
    local pkgdir outdir tmpdir rc
    pkgdir="$(apm_pkg_root "$pkg")"

    if ! apm_db_installed "$pkg"; then
        log.error "$(printf "$(apm_t "未安装: %s" "Not installed: %s")" "$pkg")"
        return 1
    fi
    [ -d "$pkgdir" ] || {
        log.error "$(printf "$(apm_t "%s: 包目录不存在，拒绝重新打包" "%s: package directory does not exist; refusing to repack")" "$pkg")"
        return 1
    }
    outdir="$(dirname -- "$outfile")"
    [ -d "$outdir" ] || {
        log.error "$(printf "$(apm_t "输出目录不存在: %s" "Output directory does not exist: %s")" "$outdir")"
        return 1
    }

    tmpdir="$(mktemp -d "$outdir/.apm-repack.XXXXXX" 2>/dev/null)" || {
        log.error "$(printf "$(apm_t "无法在输出目录创建临时目录: %s" "Cannot create a temporary directory in the output directory: %s")" "$outdir")"
        return 1
    }
    _APM_REPACK_TMPDIR="$tmpdir"

    _apm_repack_build "$pkg" "$outfile" "$tmpdir"
    rc=$?
    rm -rf -- "$tmpdir" 2>/dev/null || true
    _APM_REPACK_TMPDIR=""
    [ "$rc" -eq 0 ] || return "$rc"

    log.info "$(printf "$(apm_t "已重新打包 %s -> %s" "Repacked %s -> %s")" "$pkg" "$outfile")"
    return 0
}

apm_repack_usage() {
    if apm_is_zh; then
        apm_print_zh "用法: apm repack <包名>... [-o <输出文件>]
  把已安装的软件包重新打包为 .deb（类似 dpkg-repack），默认输出到当前目录的
  <包名>_<版本>_<架构>.deb。一次指定多个包时不能使用 -o。
  -o, --output <文件>  指定输出文件（仅支持单个包）"
        printf '\n'
    else
        cat <<'APM_REPACK_USAGE_EOF'
Usage: apm repack <package>... [-o <file>]
  Rebuild .deb files from installed packages (like dpkg-repack). By default
  each package is written to ./<package>_<version>_<arch>.deb. -o cannot be
  used when repacking several packages.
  -o, --output <file>  Write to <file> (single package only)
APM_REPACK_USAGE_EOF
    fi
}

apm_cmd_repack() {
    local output="" pkg outfile
    local -a packages=() expanded=()
    while [ $# -gt 0 ]; do
        case "$1" in
            -o | --output)
                [ $# -ge 2 ] || die "$(apm_t "-o/--output 需要指定输出文件" "-o/--output requires a file name")"
                output="$2"
                shift 2
                ;;
            --output=*)
                output="${1#*=}"
                shift
                ;;
            -h | --help)
                apm_repack_usage
                return 0
                ;;
            --)
                shift
                while [ $# -gt 0 ]; do packages+=("$1"); shift; done
                break
                ;;
            -*) die "$(apm_t "未知选项: $1" "Unknown option: $1")" ;;
            *) packages+=("$1"); shift ;;
        esac
    done
    [ ${#packages[@]} -gt 0 ] || {
        apm_repack_usage >&2
        return 1
    }

    local expanded_out
    expanded_out="$(apm_expand_pkg_patterns installed "${packages[@]}")" || return 1
    while IFS= read -r pkg; do
        [ -n "$pkg" ] && expanded+=("$pkg")
    done <<< "$expanded_out"
    [ ${#expanded[@]} -gt 0 ] || return 1

    if [ -n "$output" ] && [ ${#expanded[@]} -gt 1 ]; then
        log.error "$(apm_t "-o/--output 只能和单个软件包一起使用" "-o/--output can only be used with a single package")"
        return 1
    fi

    trap '_apm_repack_cleanup' EXIT
    trap '_apm_repack_cleanup; exit 130' INT
    trap '_apm_repack_cleanup; exit 143' TERM HUP

    for pkg in "${expanded[@]}"; do
        if [ -n "$output" ]; then
            outfile="$output"
        else
            local pkg_ver pkg_arch
            pkg_ver="$(apm_db_version "$pkg" 2>/dev/null || true)"
            pkg_arch="$(apm_db_arch "$pkg" 2>/dev/null || true)"
            [ -n "$pkg_arch" ] || pkg_arch="$APM_ARCH"
            outfile="$PWD/${pkg}_${pkg_ver}_${pkg_arch}.deb"
        fi
        apm_repack_one "$pkg" "$outfile" || return 1
    done
    return 0
}
