#!/bin/bash
# =============================================================================
# apm-deb.sh —— .deb 解析、解包与安装路径检查（不依赖 dpkg / ar）
#
# .deb 是 ar 归档：debian-binary + control.tar.* + data.tar.*。
# 这里用 dd 读取 ar 头、用 tar 解包。安装时先解到临时 staging 目录并做
# 路径类型检查，通过后才写入系统：
#   * 只允许写入本包目录 var/lib/apm/<包名>/
#   * addons 包写 <base>/info_layer_addons.d/ 的登记文件是合法的
#   * 其他路径默认拒绝（防止包越界覆盖宿主文件），需要 --force-outside-paths
# =============================================================================

# 列出 ar 成员，每行：名称 偏移 大小
apm_deb_members() {
    local deb="$1"
    local off=8 total hdr name size
    total="$(wc -c < "$deb" | tr -d ' ')"
    while [ "$off" -lt "$total" ]; do
        hdr="$(dd if="$deb" bs=1M skip="$off" count=60 iflag=skip_bytes,count_bytes 2>/dev/null)"
        # 命令替换会吞掉头部末尾的换行，所以允许 59 字节
        [ "${#hdr}" -ge 59 ] || return 1
        # ar 头部以 "`\n" 结尾
        case "$hdr" in
            *'`') ;;
            *) return 1 ;;
        esac
        name="$(printf '%s' "${hdr:0:16}" | tr -d ' ')"
        name="${name%/}"
        size="$(printf '%s' "${hdr:48:10}" | tr -d ' ')"
        case "$size" in
            '' | *[!0-9]*) return 1 ;;
        esac
        printf '%s %s %s\n' "$name" "$((off + 60))" "$size"
        off=$((off + 60 + size))
        if [ $((size % 2)) -eq 1 ]; then
            off=$((off + 1))
        fi
    done
}

apm_deb_member_lookup() { # deb 名称前缀 -> 第一个匹配的成员行
    apm_deb_members "$1" | awk -v p="$2" '
        index($1, p) == 1 && !found { line = $0; found = 1 }
        END { if (found) print line; exit(found ? 0 : 1) }'
}

# 把任意压缩格式的成员流解成 tar 流（stdin -> stdout）
_apm_deb_member_decode() { # 成员名
    case "$1" in
        *.xz) xz -dc ;;
        *.gz) gzip -dc ;;
        *.bz2) bzip2 -dc ;;
        *.zst) zstd -dcq ;;
        *) cat ;;
    esac
}

# 流式输出 deb 成员的（解压后的）tar：直接从 deb 里按 ar 偏移 dd 出成员再解压。
#
# 注意不要改成“先解压成临时 tar 文件再处理”：大包解压后有几 GB
# （例如 wps-office 的 data.tar 约 3 GB），而多数发行版的 /tmp 是 tmpfs，
# 落盘等于把整个包塞进内存，安装大软件时既慢又会把内存/swap 打爆（OOM）。
_apm_deb_member_stream() { # deb 成员名前缀
    local deb="$1" prefix="$2" line mname off size
    local -a st
    line="$(apm_deb_member_lookup "$deb" "$prefix")" || return 1
    mname="${line%% *}"
    off="$(printf '%s\n' "$line" | awk '{print $2}')"
    size="$(printf '%s\n' "$line" | awk '{print $3}')"
    [ -n "$mname" ] && [ -n "$off" ] && [ -n "$size" ] || return 1
    dd if="$deb" bs=1M iflag=skip_bytes,count_bytes skip="$off" count="$size" 2>/dev/null |
        _apm_deb_member_decode "$mname"
    st=("${PIPESTATUS[@]}")
    [ "${st[0]}" -eq 0 ] && [ "${st[1]}" -eq 0 ]
}

# 规范化 tar 路径：去掉 ./ 前缀和末尾 /，丢弃根目录
_apm_norm_entries() { # 从 stdin 读路径，输出规范化路径
    awk '{
        p = $0
        while (substr(p, 1, 2) == "./") p = substr(p, 3)
        sub(/\/$/, "", p)
        if (p == "." || p == "") next
        print p
    }'
}

# control 文件内容
apm_deb_control() {
    local deb="$1"
    local -a st
    _apm_deb_member_stream "$deb" control.tar 2>/dev/null | tar -xOf - ./control 2>/dev/null
    st=("${PIPESTATUS[@]}")
    [ "${st[0]}" -eq 0 ] && [ "${st[1]}" -eq 0 ] && return 0
    _apm_deb_member_stream "$deb" control.tar 2>/dev/null | tar -xOf - control 2>/dev/null
}

# 取 control 字段（自动拼接续行）
apm_deb_control_field() { # deb 字段
    apm_deb_control "$1" | awk -v f="$2" '
        index($0, f ": ") == 1 { val = substr($0, length(f) + 3); started = 1; next }
        started && /^[ \t]/ { line = $0; sub(/^[ \t]+/, "", line); val = val " " line; next }
        started { exit }
        END { print val }'
}

# 对本地 deb 参数列表按 apt 的候选选择方式处理：
#   * 相同真实路径（含相对/绝对路径、symlink）只保留一次；
#   * 同一个 Package 有多个版本：选择版本最高的一个（与 apt 一致）；
#   * 版本相同且内容相同：去重；版本相同但内容不同：警告并采用最后指定的；
#   * 不同路径但版本较低：跳过。
apm_dedupe_local_debs() {
    local p real pkg ver oldver oldpath cmp sha oldsha
    local -A seen_path=() chosen_path=() chosen_ver=() chosen_sha=()
    local -a order=()
    for p in "$@"; do
        real="$(realpath -- "$p" 2>/dev/null || printf '%s\n' "$p")"
        [ -n "${seen_path["$real"]:-}" ] && continue
        seen_path["$real"]=1
        pkg="$(apm_deb_control_field "$p" Package)"
        [ -n "$pkg" ] || {
            log.error "$(printf "$(apm_t "无法从本地 deb 读取包名: %s" "Cannot read package name from local deb: %s")" "$p")"
            return 1
        }
        ver="$(apm_deb_control_field "$p" Version)"
        [ -n "$ver" ] || {
            log.error "$(printf "$(apm_t "无法从本地 deb 读取版本: %s" "Cannot read version from local deb: %s")" "$p")"
            return 1
        }

        if [ -z "${chosen_path["$pkg"]:-}" ]; then
            chosen_path["$pkg"]="$p"
            chosen_ver["$pkg"]="$ver"
            chosen_sha["$pkg"]=""
            order+=("$pkg")
            continue
        fi

        oldpath="${chosen_path["$pkg"]}"
        oldver="${chosen_ver["$pkg"]}"
        cmp="$(apm_vercmp "$ver" "$oldver")"
        if [ "$cmp" = "1" ]; then
            log.info "$(printf "$(apm_t "同一包 %s 有多个本地 deb，选择较高版本 %s（跳过 %s）" "Multiple local debs provide %s; selecting the newer version %s (skipping %s)")" \
                "$pkg" "$ver" "$oldver")"
            chosen_path["$pkg"]="$p"
            chosen_ver["$pkg"]="$ver"
            chosen_sha["$pkg"]=""
        elif [ "$cmp" = "0" ]; then
            if [ -z "${chosen_sha["$pkg"]:-}" ]; then
                oldsha="$(sha256sum -- "$oldpath" 2>/dev/null | cut -d' ' -f1)"
                chosen_sha["$pkg"]="$oldsha"
            fi
            sha="$(sha256sum -- "$p" 2>/dev/null | cut -d' ' -f1)"
            if [ "$sha" = "${chosen_sha["$pkg"]}" ]; then
                continue
            fi
            log.warn "$(printf "$(apm_t "同一个包 %s 的版本 %s 有多个内容不同的本地 deb，采用最后指定的 %s" "Multiple local debs provide %s version %s with different contents; using the last one %s")" \
                "$pkg" "$ver" "$p")"
            chosen_path["$pkg"]="$p"
            chosen_ver["$pkg"]="$ver"
            chosen_sha["$pkg"]="$sha"
        else
            log.info "$(printf "$(apm_t "跳过较低版本的本地 deb: %s %s（已有 %s）" "Skipping older local deb: %s %s (already have %s)")" \
                "$pkg" "$ver" "$oldver")"
        fi
    done
    for pkg in "${order[@]}"; do
        printf '%s\n' "${chosen_path["$pkg"]}"
    done
}

# data.tar 内的所有路径（规范化）
apm_deb_data_entries() { # deb
    local -a st
    _apm_deb_member_stream "$1" data.tar 2>/dev/null | tar -tf - 2>/dev/null | _apm_norm_entries
    st=("${PIPESTATUS[@]}")
    [ "${st[0]}" -eq 0 ] && [ "${st[1]}" -eq 0 ]
}

# 判断路径（类型 d=目录 l=符号链接 -=其他）是否允许写入
_apm_path_allowed() { # 类型 路径 包名
    local type="$1" p="$2" pkg="$3"
    case "$p" in
        var | var/lib | var/lib/apm)
            [ "$type" = "d" ] && return 0
            return 1
            ;;
        "var/lib/apm/$pkg" | "var/lib/apm/$pkg"/*)
            return 0
            ;;
        var/lib/apm/*/info_layer_addons.d/*)
            return 0
            ;;
        var/lib/apm/*/info_layer_addons.d | var/lib/apm/*)
            # 只允许目录，避免用文件/软链接替换掉别的包目录
            [ "$type" = "d" ] && return 0
            return 1
            ;;
    esac
    return 1
}

# 解包到 staging 并校验路径。越界路径输出到 stdout，文件清单写入 $4。
# 返回 1 表示 deb 结构损坏/含有非法路径（此时不会写入系统）。
#
# data.tar 全程按流处理（解压 -> tar，不落临时 tar 文件），所以内存占用与
# 软件包大小无关。解包只做一次；路径检查在解包后的 staging 上做，之后才允许
# 事务把文件写入宿主。staging 是 root 专属的临时目录；tar 不带 -P/绝对路径
# 选项（GNU tar 会剥离开头 /、拒绝 ..，也不会穿过符号链接），因此恶意成员
# 名最多只能写进 staging，随后会被白名单检查拒绝。
apm_deb_stage_payload() { # deb 包名 staging目录 文件清单输出
    local deb="$1" pkg="$2" staging="$3" listfile="$4"
    local findings p type
    local -a st
    : > "$listfile" || return 1

    # 解包大包要几秒到几十秒，先告诉用户当前在做什么
    log.info "$(printf "$(apm_tk install.verifying "校验 %s 的包内容（路径检查）..." "Verifying the contents of %s (path check)...")" "$pkg")"
    log.info "$(printf "$(apm_tk install.unpacking "解包 %s ..." "Unpacking %s ...")" "$pkg")"

    # 只解包一次到私有 staging；文件的最终去向仍由后面的白名单和安装事务决定
    rm -rf -- "$staging"
    mkdir -p "$staging" || return 1
    chmod 0700 "$staging" 2>/dev/null || {
        rm -rf -- "$staging"
        return 1
    }
    _apm_deb_member_stream "$deb" data.tar 2>/dev/null | tar -xf - -C "$staging" --no-same-owner 2>/dev/null
    st=("${PIPESTATUS[@]}")
    if [ "${st[0]}" -ne 0 ] || [ "${st[1]}" -ne 0 ]; then
        return 1
    fi

    # 从实际解包结果取类型，做路径白名单检查并生成文件清单
    # 注意：不要用 < <(find ...)。Bash 从管道/进程替换逐字节 read，大包
    # （几万到几十万个文件）会退化成几十万次 read 系统调用；先落盘再读，
    # 同样的数据从 30 秒降到 1 秒以内。
    findings="${listfile}.findings"
    if ! (cd "$staging" && find . -mindepth 1 -printf '%y\t%P\n' 2>/dev/null) > "$findings"; then
        rm -f -- "$findings"
        return 1
    fi
    while IFS=$'\t' read -r type p; do
        [ -n "$p" ] || continue
        case "$type" in
            d) type="d" ;;
            l) type="l" ;;
            *) type="-" ;;
        esac
        if ! _apm_path_allowed "$type" "$p" "$pkg"; then
            printf '%s\n' "$p"
        fi
        # 不论是否越界都记录，--force-outside-paths 安装后才能正确卸载
        [ "$type" = "d" ] || printf '/%s\n' "$p" >> "$listfile"
    done < "$findings"
    rm -f -- "$findings"
    return 0
}

# 是否为 base 环境包（payload 里带 files/ace-env.tar.xz 和 files/bin/ace-init）
apm_deb_is_base() { # deb 包名
    apm_deb_data_entries "$1" | awk -v pkg="$2" '
        BEGIN { init = 0; tarball = 0 }
        $0 == "var/lib/apm/" pkg "/files/bin/ace-init" { init = 1 }
        $0 == "var/lib/apm/" pkg "/files/ace-env.tar.xz" { tarball = 1 }
        END { exit (init && tarball) ? 0 : 1 }'
}
