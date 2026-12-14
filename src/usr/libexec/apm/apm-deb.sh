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
# 软件包大小无关；代价是压缩成员要读两遍：一遍列成员名校验路径，一遍解到 staging。
apm_deb_stage_payload() { # deb 包名 staging目录 文件清单输出
    local deb="$1" pkg="$2" staging="$3" listfile="$4"
    local entries findings p type bad line
    local -a st
    : > "$listfile" || return 1

    # 成员名单跟着文件清单放在数据目录（磁盘）而不是 TMPDIR：
    # 文件多的大包名单也有几 MB，不该占用可能位于内存里的 /tmp。
    entries="${listfile}.entries"

    # 校验/解包大包要几秒到几十秒，先告诉用户当前在做什么
    log.info "$(printf "$(apm_tk install.verifying "校验 %s 的包内容（路径检查）..." "Verifying the contents of %s (path check)...")" "$pkg")"

    # 第一遍：列出 data.tar 成员名（流式解压，只存名字）
    _apm_deb_member_stream "$deb" data.tar 2>/dev/null | tar -tf - 2>/dev/null | _apm_norm_entries > "$entries"
    st=("${PIPESTATUS[@]}")
    if [ "${st[0]}" -ne 0 ] || [ "${st[1]}" -ne 0 ]; then
        rm -f -- "$entries"
        return 1
    fi

    # 先做成员名检查：绝对路径、.. 分量直接拒绝
    bad=0
    while IFS= read -r p; do
        case "$p" in
            /*) bad=1 ;;
            *) case "/$p/" in */../*) bad=1 ;; esac ;;
        esac
        [ "$bad" = "1" ] && { printf 'unsafe path: %s\n' "$p"; break; }
    done < "$entries"
    if [ "$bad" = "1" ]; then
        rm -f -- "$entries"
        return 1
    fi

    # 第二遍：流式解压到 staging（staging 不在系统路径上，校验通过才会写入系统）
    log.info "$(printf "$(apm_tk install.unpacking "解包 %s ..." "Unpacking %s ...")" "$pkg")"
    rm -rf -- "$staging"
    mkdir -p "$staging" || { rm -f -- "$entries"; return 1; }
    _apm_deb_member_stream "$deb" data.tar 2>/dev/null | tar -xf - -C "$staging" --no-same-owner 2>/dev/null
    st=("${PIPESTATUS[@]}")
    rm -f -- "$entries"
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
