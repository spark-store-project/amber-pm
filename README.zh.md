<div align="center">
<img src="https://gitee.com/possibleving/amber-pm/raw/master/amber-pm-logo.png" alt="软件主图标" width="200" height="200"/>
</div>

# <p align="center">APM 琥珀软件包管理器</p>

[English](README.md) | **简体中文**

## 简介

APM 是一款基于 fuse-overlayfs、bubblewrap 与 AmberCE 兼容环境的软件包管理器，支持在 Debian、Fedora、Arch Linux、NixOS 等发行版上运行。

APM 目前提供 Debian 12/13 与 deepin 25 基础环境，支持将适配以上环境的应用转换为 APM 应用。

> **2.0.0 起包管理改为原生实现**：不再依赖 dpkg/apt，也不再携带 Ubuntu 管理环境 rootfs。
> 安装包本身是纯脚本的 `Architecture: all` 单包：不含按架构的 `host-spawn` 二进制，
> 也不再依赖 flatpak；容器到主机的命令通过主机 systemd 用户实例执行。
> 仓库仍然是标准 apt 仓库（签名索引 + deb 包），因此 Debian 系发行版上的 apt / aptss /
> 星火商店依旧可以直接管理 APM 软件包；APM 自己则用原生安装器完成安装与升级。
> 从 1.3.x 升级的用户请执行 `sudo apm migrate` 迁移已安装的软件包。

> APM 会自动从主机获取 NVIDIA 驱动文件，因此您无需担心 N 卡加速问题；
> 麒麟 9000C（Maleoon 910）主机上，APM 会自动把宿主机已安装的驱动链接进各
> base 环境（需要 gxde-hisi-9000c-gpu-compat）；glibc/libstdc++ ABI 不兼容的
> base 会跳过并告警。
> 若先安装 APM base、后安装 gpu-compat，可执行
> `sudo amber-pm-configure-maleoon910-host` 重新同步。
> 
> 您可在 [src](src/) 目录找到 APM 的源代码；
> 
> OverlayFS 原理解析：[https://www.cnblogs.com/arnoldlu/p/13055501.html](https://www.cnblogs.com/arnoldlu/p/13055501.html)。

## 体验

前往右侧的 [发行版](https://gitee.com/amber-ce/amber-pm/releases/) 即可下载体验

完成安装后，根据您的 CPU 架构选择对应的网页商店使用

[![输入图片说明](https://foruda.gitee.com/images/1762931968047152487/8318e890_4915358.png "apm-webstore-x86-zh-light.png")](https://erotica.spark-app.store/amd64-apm/)
[![输入图片说明](https://foruda.gitee.com/images/1762931903886978407/7ba50cd5_4915358.png "apm-webstore-arm-zh-light.png")](https://erotica.spark-app.store/arm64-apm/)

目前 apm 应用支持 Debian 10+ , Arch Linux , fedora 42/43, openSUSE(测试) ,deepin/UOS 20+ , Ubuntu 20+ , 银河麒麟v10sp1，openkylin

## 使用方法
```
APM - Amber Package Manager 2.2.0~alpha3

Usage:
  apm [COMMAND] [OPTIONS] [PACKAGES...]

常用命令:
  install <包>...        安装软件包（也支持本地 .deb 路径）
  remove <包>...         卸载软件包（会先卸载依赖它的包并询问确认）
  update                 更新仓库索引（含星火服务配置）
  upgrade                升级所有可升级的软件包
  list                   查看软件包
  search <关键词>        搜索软件包
  show <包>...           展示包信息
  run <包> [路径] [参数...]    在包环境中运行命令（可指定容器内路径）
  launch <包> [参数...]       通过应用启动器启动软件包
  ps                     列出正在运行的 APM 实例（需要 systemd 用户实例）
  stop <ID|包名>         优雅停止 APM 实例
  kill [-s 信号] <ID|包名>  向 APM 实例发送信号（默认 SIGTERM）

  -h, --help        显示此帮助
  --help-all        显示完整帮助（含更多高级命令）
  -v, --version     展示APM版本号
```

`apm --help-all` 可查看高级命令（reinstall、autoremove、hold、download、repack、clean、gc、migrate、debug、sandbox-run/bwrap-run、ssinstall/ssaudit、彩蛋等）。`ps`/`stop`/`kill` 需要 systemd 用户实例；没有时这些命令不会出现在帮助中，也不能使用。

### 原生包管理（2.0.0+）

- 软件包安装在 `/var/lib/apm/<包名>/`，运行方式不变（base 环境 + overlay + bwrap）。
- 仓库索引来自星火服务端的 apt 兼容索引（`InRelease` GPG 签名 + `Packages` SHA256 校验 +
  deb SHA256 校验），并使用和 aptss 相同的服务配置与多连接下载（aria2c + `MIRRORS` 多镜像并行；代码仍保留缺失 aria2c 时的 curl 兜底）。
- 服务端配置缓存在 `/var/lib/apm/apm-conf/lists/apt-fast.conf`；如需本地覆盖，
  可创建 `/etc/apm/apt-fast.conf`（按 key 覆盖，未写的 key 继续用服务端值，
  其中 `MIRRORS=(...)` 会整体覆盖服务端镜像列表）。
  示例：
  ```ini
  _SPLITCON=8
  _MAXNUM=5
  _MAXCONPERSRV=2
  MIRRORS=(
  'https://d.spark-app.store/,https://erotica.spark-app.store/'
  )
  ```
  本地文件不会被 `apm update` 覆盖；它优先于服务端下载的配置。
  目前实际生效的 apt-fast.conf 选项：
  - `_SPLITCON` / `_MINSPLITSZ` / `_PIECEALGO` / `_MAXCONPERSRV`：分别对应 aria2c 的
    `-s` / `--min-split-size` / `--stream-piece-selector` / `-x`；
  - `_MAX_RETRY`：aria2c 的 `--max-tries` 与 curl 的 `--retry`；
  - `_DOWNLOADER` 里的 `--timeout` / `--connect-timeout`：下载超时与重试判定；
  - `_MAXNUM`：同时下载的包数（默认 5；设为 1 则逐个下载）；
  - `MIRRORS=(...)`：同一文件的多镜像并行下载。
  其余选项（`DOWNLOADBEFORE`、`DLLIST`、`DLDIR`、`APTCACHE`、颜色等）不生效；
  非法数字会被忽略并告警。
  这些配置在 `apm install` / `upgrade` / `download` 时也会应用，不只是 `apm update`。

#### 配置文件（`/etc/apm/apm.conf`）

和 `apt-fast.conf` 类似，APM 的运维策略也可以写在 `/etc/apm/apm.conf`：

```ini
# 索引超过 24 小时自动刷新（秒；0=不按年龄刷新）
APM_REPO_MAX_AGE=86400
# 离线模式：不自动刷新索引、不下载缺失的 deb（显式 apm update 仍可联网）
APM_NO_AUTO_UPDATE=1
# 下载缓存上限（MB；0=不限制）
APM_CACHE_MAX_MB=2048
# 安装空间预检余量（MB）
APM_DISK_MARGIN_MB=64
# 0=关闭安装空间预检
APM_DISK_CHECK=1
# 写操作等待并发锁的秒数（0=一直等）
APM_LOCK_TIMEOUT=0
# 操作历史最多保留的条数（0=不限制）
APM_HISTORY_MAX_LINES=10000
# 0=禁用 systemd 用户 scope 的实例生命周期管理（ps/stop/kill 不可用）
APM_LIFECYCLE=auto
```

- `KEY=VALUE` 格式，一行一个，`#` 开头为注释；只接受上述白名单键，不执行代码。
- 优先级：环境变量 > `/etc/apm/apm.conf` > 内置默认值。
- `APM_CONFIG_FILE=/path/to/apm.conf` 可以换路径；没有这个文件时行为不变。
- 文件不会被 `apm update` 覆盖，修改后下一条命令生效。

- 支持 `--force-outside-paths`：软件包默认只允许写入自己的目录；如果要写入其它位置，
  需要显式确认（高风险）。
- `apm install` / `apm remove` 都会先显示将要安装/卸载的包（含依赖、版本），
  再询问 y/n；`-y` 跳过确认，适合脚本和 GUI 调用。
- 确认后先把整批 deb 全部下载并校验完，再按依赖顺序逐个安装；任何一个包
  下载失败都不会进入安装阶段（不会出现装了一半的中间状态）。安装每个包时
  会依次提示“校验包内容（路径检查）”“解包”“安装”，大包解包期间不再无输出。
- 上面这些运维参数可以写在 `/etc/apm/apm.conf`（`KEY=VALUE`，白名单、
  不执行代码；环境变量优先；该文件由 apm 包提供，升级不覆盖修改），例如
  `APM_NO_AUTO_UPDATE=1` 即离线模式：`install`/`upgrade`/`ssinstall`/`ssaudit`
  不再联网获取索引或下载缺失的 deb，只用本地索引和下载缓存；离线且没有本地索引时
  `ssinstall` 拒绝工作（它需要仓库索引校验），内网可改用 `apm ssaudit <本地deb>`。
  显式 `sudo apm update` 仍可联网。
- 仓库索引超过 24 小时（`APM_REPO_MAX_AGE` 可调，0 关闭）或仓库地址变化时，
  `install`/`upgrade` 会自动刷新一次索引；刷新失败沿用旧索引，离线环境可设
  `APM_NO_AUTO_UPDATE=1`。下载缓存默认上限 2GB（`APM_CACHE_MAX_MB`），
  安装/升级/autoremove 结束后自动从最旧的缓存开始清理；安装前还会检查磁盘空间
  （`APM_DISK_MARGIN_MB`，`APM_DISK_CHECK=0` 关闭）。
- 作为依赖自动安装的 base 在没人依赖时，普通 `apm autoremove` 就会回收；
  `apm autoremove --bases` 额外回收手动安装（Auto=0）且没有被任何已安装包引用的
  base（检查 Depends、应用 info、addons 注册和运行中的 overlay）。
- base 和 addon 升级采用固定版本保留，不因为旧版本仍被运行中的应用使用而阻塞更新：
  当前 rootfs/core 仍在原路径，旧版本保留在
  `/var/lib/apm/<包名>/files/ace-env-versions/<generation>/` 或
  `files/core-versions/<generation>/`。运行中的 `fuse-overlayfs` 通过已经打开的
  directory fd 继续读旧树，新启动的实例使用新版本。升级时检测到旧版本仍被使用时
  只输出 WARN。旧版本由 `apm gc` 回收：较新的运行时把 generation 的共享 `flock`
  继承给 `fuse-overlayfs`，`gc` 尝试独占锁；旧版 APM 启动的 daemon 通过 `/proc`
  中的 fd 兜底识别。`apm gc` 会在安装/升级/卸载、`apm clean` 以及
  `apm-gc.timer`（开机后及每 6 小时）中运行。
- 依赖关系支持 `Provides` 虚拟包、`Conflicts`/`Breaks` 冲突检查、`Pre-Depends`；
  `Recommends` 默认自动安装，可用 `--no-install-recommends` 关闭；`apm check`
  检查已安装包的依赖/冲突并报告缺失的推荐包。推荐包在硬依赖安装完成后单独处理，
  解析阶段会跳过与已安装包冲突的推荐包；某个推荐包安装失败只回滚它自己的事务，
  其它成功的推荐包和主安装都保留。
- 冲突包如果被候选包的 `Replaces` 声明，且反向依赖能被候选包的 `Provides`
  满足，会在安装候选包时自动移除；无法满足时拒绝安装。确认前会列出将被移除的
  旧包；替换卸载和普通 remove 一样删除用户数据并处理包目录外文件。
- 安装/升级/remove/autoremove 使用整批事务：整批中任一步失败都会回滚本批已经
  完成的安装/升级/卸载；
  `apm log` 可查看持久化的安装/升级/卸载历史（`apm-conf/history.log`）。
- provider 解析失败会回退到下一个可满足的 `Provides` 提供者；仓库 Provides
  使用懒加载反向索引，避免每个虚拟依赖都扫描整个 Packages 索引。
- 支持用户级运行时配置：`~/.config/apm/packages/<包名>/config.json` 可覆盖
  启动环境变量、挂载、base/addons/额外层；`apm cli config show` 输出供 GUI 使用的
  层级/挂载全景 JSON。隐藏接口见 `apm --help-cli` 和 `docs/apm-cli-api.md`。
- `apm ssinstall`/`apm ssaudit` 会先把 deb 复制到 `/var/lib/apm/.ssinstall.*`
  （root 0700/0600，磁盘而不是 tmpfs），校验和安装都只使用副本，避免校验后原文件
  被替换；副本结束即删，强杀残留由下次写操作清理。
- 写操作（安装/卸载/升级/`update`/`autoremove`/`hold` 等）有一把排他锁
  （`/var/lib/apm/.lock`，`flock`）：两个 APM 同时运行会串行执行，后一个显示等待
  提示；锁在进程退出（含 `kill -9`）时自动释放，不会留下死锁；`APM_LOCK_TIMEOUT=<秒>`
  可限制等待时间。只读命令（`list`/`search`/`show`/`run`/`launch` 等）不拿锁。
- 单个包的安装是带回滚的事务：解包、写入文件、base 初始化、写数据库任何一步失败，
  或用户 Ctrl+C，都会把已写入的文件删掉、把被覆盖/清理的旧文件恢复，并清掉临时
  目录；不会留下“数据库里没有记录、`apm remove` 又删不掉”的残留。升级失败会回到
  旧版本。被 `kill -9` / 断电打断的事务会在下次 `install`/`upgrade`/`remove`/`clean`
  时自动回滚。数据库里没有记录但目录还在的残留，也可以直接 `sudo apm remove <包>`。
- `install` / `remove` / `upgrade` / `hold` / `unhold` / `show` / `policy` /
  `depends` / `rdepends` / `download` 等命令的包名支持 `*`、`?`、`[]` 通配符，
  会按仓库索引和已安装数据库展开，例如 `sudo apm remove 'amber-*'`。
  建议给模式加引号，避免被 shell 按当前目录的文件提前展开。
- 下载时会显示任务序号、进度条、百分比、速度、已用服务器数和连接数；
  没有 TTY 或设置 `APM_NO_PROGRESS=1` 时退回普通日志。
- aria2 已是包依赖；下载器优先 aria2c，代码仍保留没有 aria2c 时的 curl 兜底。
  也可用 `APM_DOWNLOAD_ENGINE=curl` 强制 curl。
- `apm download` 支持 `--dry-run`（只显示将下载什么）和 `--print-uris`
  （输出 URL、目标路径和大小，不下载）。
- `apm remove` 会计算反向依赖闭包，按“依赖方先删”的顺序卸载。
- 卸载单个应用会清理 `/var/lib/apm/<包名>` 与所有用户的 `~/.apm/<包名>`；
  卸载 APM 本身会一并删除 `/var/lib/apm` 下的全部应用和 `~/.apm`。
- 输出语言跟随 `LANGUAGE`（GNU 优先级列表）以及 `LC_ALL/LC_MESSAGES/LANG`，
  支持 `zh_CN`（简体）/ `zh_TW`（繁体，含 zh_HK/zh_Hant）/ `en` / `de` / `fr` /
  `es` / `ru` / `ja` / `ko` / `pt` / `it`；也可用
  `APM_LANG=zh_CN|zh_TW|en|ja|...` 强制指定。
- zh_CN / zh_TW / en 覆盖全部核心消息（zh_TW 由简体消息经
  `i18n/zh_TW.sed` 转繁体）；其它语言目前覆盖卸载、安装、更新等核心消息，
  未翻译的条目回退英文。新增语言只需加 `i18n/<lang>.sh` 并在
  `apm_tk` 的 case 里登记。
- `apm debug` 只输出主机与 APM 的调试信息，不再进入交互环境。
- 旧版管理环境（`/var/lib/apm/apm/files/ace-env`）中的软件包可用 `sudo apm migrate` 迁移。
- 仓库与 .deb 格式未变：Debian 系宿主上的 `apt`/`aptss` 仍可直接安装 APM 包，
  `amber-pm-convert` / `amber-pm-addons-maker` 也仍然使用 base 环境里的 aptss 制作包。

### 完整命令列表
使用 `apm --help-all` 查看完整的命令列表，包括高级命令如 `sandbox-run`、`bwrap-run`、`hold`、`unhold`、`full-upgrade`、`download`、`repack`、`ssinstall`、`ssaudit`、`debug` 等。

### 重新打包已安装的包（类似 dpkg-repack）

`apm repack <包名>...` 从已安装状态重建 `.deb`，默认输出到当前目录的
`<包名>_<版本>_<架构>.deb`，可用 `-o <文件>`（仅单个包）指定输出。
它不依赖 `dpkg`/`fakeroot`：control 优先使用安装时保存的原始 control，
其次从下载缓存/仓库索引补全；base 包会把解压后的 `files/ace-env`
重新压缩成 `files/ace-env.tar.xz`。bash/zsh 补全也支持 `repack`
与 `apm cli` 的子命令、选项和包名。

### 运行命令与参数传递

`apm run <包名> <命令> [参数...]` 的每个参数都会**原样**传给容器内的命令：空格、引号、`$`、反引号、反斜杠、换行都按字面值处理，不会被 APM 重新展开。因此参数里有特殊字符时，按 shell 的常规规则引用即可：

```bash
apm run amber-pm-trixie /usr/bin/python3 -c 'print("a b")'
apm run <包名> /path/to/app "/home/user/我的 文件.txt"
```

需要管道、重定向、shell 内建命令等语法时，显式调用容器内的 bash：

```bash
apm run <包名> bash -c 'ls / | head -n 5'
```

`apm run <包名>` 不带命令时会转去调用 `apm launch`。命令的退出码会原样作为 `apm` 的退出码返回。

同一软件包的多个实例共享同一个容器根文件系统（例如重复点击应用图标、或上一个实例还没退出时再次启动）：第二个实例会直接复用已有挂载，不会重复挂载或互相卸载，容器内的写入对彼此可见；最后一个实例退出时才卸载。直接对 base 包（如 `apm run amber-pm-trixie /bin/bash`）执行命令时，写入只会落在临时可写层，退出后丢弃。

### 运行实例管理

在存在 systemd 用户实例的环境里，`apm run` 会把应用放进一个临时的 systemd
scope（只包含应用进程，APM 自己的 overlay supervisor 留在 scope 外），并记录
实例信息。这样可以查看和终止整个应用进程树：

```bash
apm ps
apm stop <实例ID|包名>
apm kill [-s 信号] <实例ID|包名>   # 默认 SIGTERM；-9 为 SIGKILL
```

- `apm ps` 显示实例 ID、包名、systemd 状态、首个 PID、进程数、启动时间、启动指令
  （启动指令按 shell 引号转义；升级前启动的实例没有该字段时显示 `-`）。
- `ps`/`stop`/`kill` 操作的是当前用户的 systemd 用户实例，请以启动应用的用户
  身份运行（不要加 `sudo`）。
- `apm stop` 使用 `systemctl --user stop` 优雅停止；15 秒内未退出会由 systemd
  发送 SIGKILL。`apm kill` 向该 scope 的所有进程发送指定信号。
- 目标可以是实例 ID、scope 名或包名；包名会匹配该包的所有运行实例。
- 机器接口：`apm cli ps` 输出实例 JSON，`apm cli stop`/`apm cli kill` 执行停止和
  发信号；字段与返回结构见 [docs/apm-cli-api.md](docs/apm-cli-api.md)。
- 应用主进程退出后如果 scope 里仍有后台子进程，`apm run` 不会卸载 overlay，
  直到 scope 为空或用 `stop`/`kill` 结束。
- 没有可用的 systemd 用户实例时，不提供 `ps`/`stop`/`kill`，`apm run` 保持
  原有的直接启动方式，不记录实例、不做 `/proc` 降级。可用
  `APM_LIFECYCLE=0`（或 `/etc/apm/apm.conf`）关闭生命周期管理。

容器内的 `apm` 是通过 `host-spawn` 调用主机 APM 的包装，会在 stderr 打印 `WARN`；
它操作的是主机环境，不是容器内的包管理器。

## NixOS 构建与本地测试

NixOS 本地构建、安装、module 使用以及 NUR/nixpkgs 打包复用说明见 [docs/NIXOS.md](docs/NIXOS.md)。

## APM Deb 包全自动转换器使用方法

```
用法: amber-pm-convert --base <basename> [--base <basename> ...] [--addons <addon-name> ...] <deb文件路径> [--pkgname <包名>] [--version <版本号>] [--host-bin <命令名>]

参数说明:
  --basename   必填参数，指定基础环境名称，可多次使用指定多个基础环境
  --addons     可选参数，指定额外挂载的 addons 包，可多次使用
  deb文件路径   必填参数，要转换的 Deb 文件路径
  --pkgname    可选参数，指定新包的包名（默认使用原 Deb 包名）
  --version    可选参数，指定新包的版本号（默认在原版本后追加'-apm'）
  --host-bin   可选参数，生成 entries/bin/<命令名>，安装后链接到 /usr/local/bin；
               多个用逗号分隔或重复指定；auto=从 desktop 的 Exec 推断
  --no-host-bin 不自动生成主机命令（自动转换默认会尝试从 desktop 推断）

示例:
  amber-pm-convert --base amber-pm-trixie /path/to/package.deb
  amber-pm-convert --base amber-pm-trixie --addons amber-pm-trixie-nvidia-addons /path/to/package.deb
  amber-pm-convert --base amber-pm-bookworm-spark-wine /path/to/package.deb --pkgname new-pkg --version 1.0.0
  amber-pm-convert --base amber-pm-bookworm --host-bin steam /path/to/steam.deb

最下层的 base 在最后，从上到下写 base

```

转换出的包默认沿用原 deb 的 `Description` 字段（包括多行描述）；只有手动模式
没有输入 deb 时才使用自动生成的兜底说明。

> **转换机磁盘空间不足时**：工作目录默认在 `$HOME/apm-craft-<pid>`。可以设置
> `APM_CONVERT_CRAFT_ROOT=/www`，让工作目录变成 `/www/apm-craft-<pid>`；脚本只会
> 清理这个自动生成的目录，不会动 `/www` 本身。不要直接把 `CRAFT_DIR` 指到 `/www`。

### 主机命令 `entries/bin`

需要让应用在主机上提供一个命令（例如 `steam`）时，不要在 `postinst` 里写
`/usr/local/bin`，而是在包内放 `entries/bin/<命令名>`：

```text
var/lib/apm/steam/entries/bin/steam
```

内容：

```bash
#!/bin/sh
exec apm launch steam "$@"
```

APM 安装/升级后会把 `/usr/local/bin/steam` 链接到这个文件；包本身仍然只写
自己的目录，不需要 `--force-outside-paths`。完整规范见
[docs/entries-bin.md](docs/entries-bin.md)。

自动转换默认会读取主 desktop 的 `Exec=`：包名与可执行文件 basename 相同
（如包 `steam`、命令 `steam`）时自动生成；`wps`/`qq` 这类包名与命令名不一致的
情况，用 `--host-bin wps` / `--host-bin qq` 明确指定。`--no-host-bin` 可完全关闭。

### 模板 `entries/templates` 与 `entries/user-templates`

不要在 `postinst` 里往用户模板目录写文件，而是在包内声明：

```text
var/lib/apm/<包名>/entries/templates/       # 复制到 /usr/share/templates
var/lib/apm/<包名>/entries/user-templates/  # 复制到每个用户的 XDG 模板目录
```

APM 会以普通文件复制（文件管理器会忽略符号链接模板），并用
`/var/lib/apm/apm-conf/templates/<包名>.list` 记录，升级/卸载时清理。转换器可用
`--user-templates <deb 内路径>` 从非 `/usr/share` 路径补充用户模板（例如 WPS 的
`/opt/kingsoft/wps-office/templates`）。完整规范见
[docs/entries-templates.md](docs/entries-templates.md)。

## APM Addons 包创建工具

```
用法: amber-pm-addons-maker --base <base-name> [--manual] [--pkgname <包名>] [--version <版本>] [deb文件路径]

参数说明:
  --base       必填参数，指定基础环境名称
  --manual     启用手动模式：融合挂载后打开交互 shell
  --pkgname    可选参数，指定包名（建议格式：<base>-<描述>-addons）
  --version    可选参数，指定版本号（默认 1.0.0-apm）
  deb文件路径  可选参数，要安装到 addons 环境中的 Deb 文件

示例:
  amber-pm-addons-maker --base amber-pm-bookworm --manual --pkgname amber-pm-bookworm-nvidia-addons
  amber-pm-addons-maker --base amber-pm-trixie /path/to/mesa.deb --pkgname amber-pm-trixie-mesa-addons
```

> 注意：APM 软件包为特殊的 Deb 软件包，因此若您在使用 Debian 或其他使用 dpkg 管理软件包的发行版，也可使用 apt 直接将 APM 软件包安装至系统中，同样可供使用。对于此种情况，请使用系统自带的 apt 进行软件包管理。

## APM 的原理和软件包的介绍

详见 [Packaging-demo](Packaging-demo)。

> 1.1.5+ 版本支持了覆盖 base 功能，相见 https://gitee.com/amber-ce/amber-pm/blob/master/Packaging-demo/README.md#info_layer_override-%E6%96%87%E4%BB%B6
>
> 1.3.0+ 版本支持了 addons 层功能，相见 https://gitee.com/amber-ce/amber-pm/blob/master/Packaging-demo/README.md#info_layer_addons--info_layer_addonsdaddons-%E5%B1%82

无特权（用户级）包管理的可行性调研见
[docs/unprivileged-pkg-research.md](docs/unprivileged-pkg-research.md)。

## 测试

回归测试不需要 root，也不需要真实的 bwrap/fuse-overlayfs/apt/dpkg：

```bash
# 参数传递（引号/空格）、退出码、overlay 挂载与并发
bash tests/run-quoting-test.sh

# 原生包管理（本地假仓库：安装/升级/卸载/addons/路径安全/迁移/ssinstall 等）
bash tests/native-pkg-test.sh

# base/addon 固定版本、延迟删除与 apm gc
bash tests/base-version-test.sh

# 运行实例生命周期（假 systemctl：ps/stop/kill、元数据与无 systemd 分支）
bash tests/lifecycle-test.sh

# 隐藏的 `apm cli config` 用户运行时接口
bash tests/cli-config-test.sh

# `apm cli` 查询接口（capabilities/list/show/search/entries）
bash tests/cli-query-test.sh

# shell 补全（需要 bash-completion；没有则自动跳过）
bash tests/completion-test.sh
```

## APM 构建 Tips

> 请 `cp -vr src pkg` 来创建一个准备配置的环境，随后 `./build.sh pkg` 即可进行进一步的打包操作

APM 使用了特殊的精简版 AmberCE 兼容环境，相关的 Tips 见 [Tips](tips.md)。
