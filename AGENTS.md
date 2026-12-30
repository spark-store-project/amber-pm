# APM 代理与助手（AGENTS）

本文档描述 APM 的运行时结构、CLI 工具与排障方式。
**2.0.0 起 APM 的包管理为原生实现**：不再依赖 dpkg/apt，也不再携带 Ubuntu 管理环境
rootfs；软件包直接安装在宿主 `/var/lib/apm/<包名>/`，运行时仍是
"base 环境 rootfs + overlayfs + bwrap"。

## 1. 核心命令

### 1.1 apm run

**功能**：在指定软件包的容器环境中执行命令（可指定容器内路径）。

```bash
apm run <包名> [EXEC_PATH] [args...]
apm run <包名>                      # 等价于 apm launch <包名>
apm run amber-pm-trixie bash        # 直接进入 base 环境的 shell（临时可写层）
apm run <包名> bash -c 'ls / | head'
```

- 参数按 argv 原样传递（引号/空格/`$`/反引号/换行都不会被二次解释）。
- 同名包的多个实例共享同一个 overlay 挂载（引用计数，最后一个实例退出时卸载）。
- 直接运行 base 包（没有 `files/core` 的包）时使用一次性可写层，退出后丢弃。
- 调试参数传递：`APM_RUN_DEBUG=1 apm run ...` 会打印最终 bwrap argv。

### 1.2 apm launch

通过应用启动器启动软件包（读取包的 `entries/applications/*.desktop`）：

```bash
apm launch <包名> [arg...]
```

### 1.3 运行实例管理（apm ps / stop / kill）

在 systemd 用户实例可用时，`apm run` 把应用进程放进一个 transient scope
（`apm-<8位ID>.scope`），只包住应用进程，APM 自己的 overlay supervisor 留在
scope 外；实例元数据写到 `$XDG_RUNTIME_DIR/apm/instances/<ID>.meta`。

```bash
apm ps                                  # ID / 包名 / 状态 / PID / 进程数 / 启动时间 / 启动指令
apm stop <实例ID|包名|scope>            # systemctl --user stop（15 秒后 SIGKILL）
apm kill [-s 信号] <实例ID|包名|scope>  # 默认 SIGTERM；-9=SIGKILL
```

- 目标按元数据解析；包名会匹配该包的全部运行实例。实例 ID 也作为
  `APM_INSTANCE_ID` 注入应用环境。
- `apm cli ps` / `apm cli stop` / `apm cli kill` 提供同一生命周期的 JSON
  机器接口，`apm cli capabilities` 会列出；字段见 `docs/apm-cli-api.md`。
- 启动指令来自 `apm run` 收到的命令与参数，按 shell 引号转义保存和显示；
  升级前启动、元数据里没有该字段的实例显示 `-`。
- 这些命令操作当前用户的 systemd 用户实例，直接以启动应用的用户运行
  （不要用 `sudo`）。
- `systemd-run --user --scope` 在主进程退出后可能仍有后台子进程占用 scope；
  `apm run` 会等待 scope 为空再卸载 overlay。
- 没有可用的 systemd 用户实例时，**不提供** `ps`/`stop`/`kill`，不做 `/proc`
  降级；`apm run` 继续直接启动应用，但不记录实例。帮助中的这三条命令也会隐藏。
- `APM_LIFECYCLE=0` 可以显式关闭这套生命周期管理（也可写进
  `/etc/apm/apm.conf`）。测试脚本用这个开关避免创建真实 scope。

### 1.4 apm debug

只打印调试信息（主机信息 + APM 自身信息：仓库地址、索引、已安装包、base 环境、
overlay 挂载、下载参数、工具依赖等）。不再进入交互环境；需要 shell 用
`apm run <base 包> bash`。

```bash
apm debug
```

## 2. 原生包管理

### 2.1 常用命令

```bash
sudo apm update                 # 更新仓库索引（含星火服务配置）
sudo apm install <包>...        # 安装（也支持 ./xxx.deb）
sudo apm remove <包>...         # 卸载
sudo apm upgrade                # 升级所有可升级包
sudo apm autoremove             # 清理不再需要的依赖
sudo apm autoremove --bases     # 回收没有被任何已安装包使用的 base 环境
sudo apm gc                     # 回收已无引用的旧 base/addon generation 和超额缓存
apm check                       # 检查已安装包的依赖、冲突与推荐包状态
apm log [条数]                  # 查看安装/升级/卸载历史
apm list [--installed|--upgradable|--manual-installed|--all-versions]
apm search <关键词>
apm show / policy / depends / rdepends <包>
apm download <包>
apm repack <包>...               # 从已安装状态重建 .deb（类似 dpkg-repack）
sudo apm hold / unhold <包>
apm clean
```

### 2.2 存储布局

```text
/var/lib/apm/<包名>/                    软件包本体（files/core、entries、info 等）
/var/lib/apm/<包名>/files/ace-env-gen   base 当前 generation ID
/var/lib/apm/<包名>/files/ace-env-versions/<gen>/  保留的旧 base rootfs
/var/lib/apm/<包名>/files/core-gen      addon 当前 generation ID
/var/lib/apm/<包名>/files/core-versions/<gen>/     保留的旧 addon core
/var/lib/apm/<包名>/entries/bin/<命令>   主机命令；安装后链接到 /usr/local/bin
/var/lib/apm/<包名>/entries/templates/   系统模板；安装后复制到 /usr/share/templates
/var/lib/apm/<包名>/entries/user-templates/  用户模板；安装后复制到各用户 XDG 模板目录
/var/lib/apm/apm-conf/db/<包名>/status  安装状态（版本/依赖/Auto/Held/来源/SHA256）
/var/lib/apm/apm-conf/db/<包名>/files.list 安装的文件清单（绝对路径，一行一个）
/var/lib/apm/apm-conf/db/<包名>/control 安装时保存的原始 control（供 repack 使用）
/var/lib/apm/apm-conf/lists/            仓库索引、aptss 服务配置缓存
/var/lib/apm/apm-conf/cache/            下载的 deb 缓存
/var/lib/apm/apm-conf/base-leases/<包名>/<gen>.lock  运行中实例的 base/addon 租约
/var/lib/apm/apm-conf/history.log        包操作历史（时间、动作、包名、旧/新版本）
/var/lib/apm/apm/files/                 宿主侧的运行脚本（ace-run 等）
```

- `apm install` 先列出新装/升级/重装计划再询问 y/n（`-y` 跳过）；卸载同理。
- 安装是带回滚的事务（`$APM_STATE_DIR/.txn.*`）：解包、写文件、base 初始化、
  写数据库任何一步失败或 Ctrl+C，都会删除本次新建的文件、恢复被覆盖/被清理的
  旧文件（升级失败回到旧版本）并清掉 staging；不会留下数据库里没有记录、
  `apm remove` 又删不掉的残留。被 `kill -9`/断电打断的事务会在下次
  `install`/`upgrade`/`remove`/`clean` 时由 `apm_txn_recover` 自动回滚，
  没有事务引用的 `.stage.*` 也会被清理。
- 数据库里没有记录但包目录还在的残留，`sudo apm remove <包>` 会直接清理
  （正常卸载按 `files.list` + 包目录清理，并删除所有用户的 `~/.apm/<包名>`）。
- base/addon 升级固定版本：升级前把旧 `files/ace-env` 或 `files/core` 移进事务
  备份，新版本初始化后旧树落到 `files/*-versions/<generation>/`，等引用结束再删。
  运行中的 `fuse-overlayfs` 会继承当前 generation 租约文件的共享 `flock`，并在
  mount 存活期间持有；`apm gc` 用独占锁判断是否可回收。旧版 APM 启动的 daemon
  没有租约，靠 `/proc/*/fd` 仍指向 `files/ace-env`/`files/core` 兜底判断。
  `apm gc` 也在安装/升级/卸载、`apm clean` 和 `apm-gc.timer` 中运行；升级发现旧
  版本被占用时只输出 WARN，不阻塞升级。
- 写操作（install/remove/upgrade/update/autoremove/hold/unhold/clean/ssinstall/
  ssaudit/migrate）会对 `$APM_STATE_DIR/.lock` 加 `flock` 排他锁，同时运行的两个
  APM 会串行执行（后一个显示等待提示，默认一直等，可用 `APM_LOCK_TIMEOUT=<秒>`
  限制）。锁由内核持有，进程退出/被 `kill -9` 时自动释放，不会留下死锁；只读命令
  （list/search/show/run/launch 等）不拿锁。锁文件常驻，不要手动删除。
- 运维参数可以写在 `/etc/apm/apm.conf`（`KEY=VALUE`，一行一个；只接受
  `APM_REPO_MAX_AGE`/`APM_NO_AUTO_UPDATE`/`APM_CACHE_MAX_MB`/`APM_DISK_MARGIN_MB`/
  `APM_DISK_CHECK`/`APM_LOCK_TIMEOUT`/`APM_HISTORY_MAX_LINES`/`APM_LIFECYCLE`，不执行任何代码）。优先级：环境变量 > 配置文件 > 默认值；
  这个文件由 apm 包提供（conffile，升级不覆盖修改），全部选项默认注释，行为与以前一致。
  例如要系统级关闭索引自动刷新：写 `APM_NO_AUTO_UPDATE=1` 到 `/etc/apm/apm.conf`。
- `APM_NO_AUTO_UPDATE=1` 即离线模式：`install`/`upgrade`/`ssinstall`/`ssaudit`
  不再联网获取索引/服务配置，也不下载缺失的 deb——只用本地索引和下载缓存，
  缺索引或缺缓存时直接报错（内网自带 deb 场景用 `apm install <本地deb>` 或
  `apm ssaudit <本地deb>`）。离线且没有本地索引时 `ssinstall` 拒绝工作
  （它必须按仓库索引校验）；`amber-pm-upgrade-notifier` 也会跳过每日检查。
  显式 `sudo apm update` 不受影响。
- 仓库索引超过 `APM_REPO_MAX_AGE` 秒（默认 24h）或仓库地址变化时，`apm install`/`upgrade`/
  `download` 等会自动刷新一次；自动刷新失败会告警并沿用旧索引，离线环境可用
  `APM_NO_AUTO_UPDATE=1` 关闭。索引写入仍是临时文件 + 原子改名。
- 下载缓存超过 `APM_CACHE_MAX_MB`（默认 2048MB，0=不限制）时，install/upgrade/autoremove
  结束会从最旧的 `*.deb` 开始清理；超过 1 天的 `.aria2`/`.tmp` 也会清掉。`apm clean` 仍然全清。
- 安装前会按 staging 大小 + base 的 `ace-env.tar.xz` 解压后大小 + `APM_DISK_MARGIN_MB`
  （默认 64MB）检查目标文件系统剩余空间，不够会在写系统前报错；`APM_DISK_CHECK=0` 可关闭。
- 作为依赖自动安装的 base（`Auto=1`）在没人依赖时，普通 `apm autoremove` 就会回收；
  `apm autoremove --bases` 额外回收**手动安装**（`Auto=0`）且没有被任何已安装包引用的 base
  （同时检查 Depends/info/addons 注册和运行中的 overlay，建议先跑一次不带 `--bases`
  的版本看列表）。
- 包默认只能写自己的目录；addons 包写 `<base>/info_layer_addons.d/` 的登记文件是允许的。
- 越界路径默认拒绝安装，确认可信后用 `--force-outside-paths`。
- `apm repack <包>...` 从已安装状态重建 .deb（不依赖 dpkg/fakeroot），默认输出
  `<包名>_<版本>_<架构>.deb`，`-o/--output <文件>` 只支持单个包；base 包会把
  解压后的 `files/ace-env` 重新压成 `files/ace-env.tar.xz`。控制信息优先用
  安装时保存的 `db/<包>/control`，其次用缓存里的原始 deb 或仓库索引，最后
  从 status 字段补全（缺 Maintainer/Description 时用默认值）。安装事务失败时
  旧的 control 快照会和其他数据库文件一起恢复/删除。
- 数据库/索引/缓存在 `apm-conf` 下，和软件包目录分开；早期 2.0.x 的旧布局
  （`db`/`lists`/`cache` 直接在 `/var/lib/apm` 下）会在安装/升级时自动迁移。
- 关系字段：支持 `Depends`、`Pre-Depends`（含版本约束和 `|` 替代）、`Provides`
  虚拟包；安装前会检查 `Conflicts`/`Breaks` 与已安装包（及本批前序包）的冲突；
  `Recommends` 默认自动安装，可用 `--no-install-recommends` 关闭；`Replaces`/
  `Suggests` 会被记录。冲突包如果被候选包的 `Replaces` 声明，且其反向依赖能被
  候选包 `Provides` 满足，会先放进批量事务备份并自动替换；否则拒绝安装。替换
  计划会在确认前展示（包含将被移除的包），自动替换和普通 remove 一样删除用户
  数据、处理包目录外文件。
  推荐包在硬依赖安装提交后的独立阶段处理：解析阶段会预检查与已安装包的冲突，
  无法安装的推荐包跳过；某个推荐包安装失败时只回滚它自己的事务，其它成功的
  推荐包和主安装都保留。
  `apm check` 检查已安装包的依赖/冲突并报告缺失的 Recommends。
- 架构名使用 Debian 约定；龙芯为 `loong64`（`loongarch64` 作为输入别名归一化），
  仓库目录为 `loong64-apm`。
- 安装、升级和 remove/autoremove 支持**整批事务**（`.batch.*`）：整批中任何包失败
  都会回滚本批已经完成的安装/升级/卸载；`apm log` 查看持久化历史。
- provider 解析失败会回退到下一个可满足的 `Provides` 提供者；仓库 Provides 使用
  懒加载反向索引，避免每个虚拟依赖都扫描整个 Packages 文件。
- 用户运行时配置位于 `${XDG_CONFIG_HOME:-$HOME/.config}/apm/packages/<包名>/config.json`，
  只覆盖运行时 env/挂载/base/addons/extra 层，不改写 `/var/lib/apm` 包元数据；
  `apm cli config show|validate|apply|reset|path` 是隐藏的 GUI/脚本接口，
  `apm cli capabilities|list|show|search|entries|ps|stop|kill` 与
  `apm --help-cli` 一起提供入口，完整 schema 与字段约定见 `docs/apm-cli-api.md`。
  缺失的 base/addon/层会在启动时 warning 并跳过；`apm run` 使用 APM 生成的
  runtime plan，`ace-run` 读取 plan；直接执行 `ace-run` 也通过 runtime 库生成
  默认 plan，不再在 `ace-run` 内维护默认 env/挂载列表。

### 2.3 仓库与 aptss 兼容

- 仓库仍是标准 apt 仓库（`InRelease` 签名 + `Packages` + deb SHA256）。
- `apm update` 像 aptss 一样获取服务配置：
  `https://d.spark-app.store/apm-<架构>.list`、`apt-fast.conf`，
  用其中的 `_SPLITCON/_MINSPLITSZ/_PIECEALGO/_MAX_RETRY` 等参数调用 aria2c，并按
  `MIRRORS` 列表对同一文件做多镜像并行下载（没有 aria2c 时退回 curl 单线程）。
- 服务端配置缓存在 `apm-conf/lists/apt-fast.conf`；本地可用
  `/etc/apm/apt-fast.conf` 按 key 覆盖（`MIRRORS` 会整体覆盖服务端镜像列表），
  优先级高于服务端值。
- Debian 系宿主上的 `apt`/`aptss`/星火商店仍可直接安装 APM 包；
  `amber-pm-convert`/`amber-pm-addons-maker` 仍使用 base 环境里的 aptss 制作包。
- 旧版（1.3.x）安装过的包用 `sudo apm migrate` 迁移。

### 2.4 配置文件（`/etc/apm/apm.conf`）

和 `apt-fast.conf` 类似，APM 自己也有一个可选的系统级配置文件
`/etc/apm/apm.conf`，用来设置运维策略：

```ini
# 索引超过 24 小时自动刷新（秒；0=不按年龄刷新）
APM_REPO_MAX_AGE=86400

# 系统级离线模式：不自动刷新索引、不下载缺失的 deb
APM_NO_AUTO_UPDATE=1

# 下载缓存上限（MB；0=不限制）
APM_CACHE_MAX_MB=2048

# 安装空间预检额外要求的余量（MB）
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

- 格式是 `KEY=VALUE`，一行一个；`#` 开头为注释。
- 只接受上面这些白名单键，不执行任何代码。
- 优先级：环境变量 > `/etc/apm/apm.conf` > 内置默认值；修改后下一条命令生效。
- 可以用 `APM_CONFIG_FILE=/path/to/apm.conf` 换配置文件；路径按 `APM_ROOT` 定位
  （测试时是 `$APM_ROOT/etc/apm/apm.conf`）。
- 没有这个文件时行为和以前完全一致；它不会被 `apm update` 覆盖。

## 3. 构建与转换工具

### 3.1 amber-pm-convert

把普通 deb 转换成 APM 包。构建在 base 环境的融合挂载中进行（需要 base 环境里
的 aptss 解析依赖），**构建机需要宿主提供 `dpkg`/`fakeroot`**（用于生成 deb）。
新包的 `Description` 默认沿用原 deb 的 Description（含多行续行），只有手动模式
没有输入 deb 时才用自动生成的兜底说明。

```bash
amber-pm-convert --base amber-pm-trixie /path/to/package.deb
```

### 3.2 amber-pm-addons-maker

为 base 环境创建 addons 包（安装后自动登记到 `<base>/info_layer_addons.d/`）。

```bash
amber-pm-addons-maker --base amber-pm-bookworm --manual --pkgname amber-pm-bookworm-nvidia-addons
```

### 3.3 base 环境包

base 包（如 `amber-pm-trixie`）的 payload 为 `files/ace-env.tar.xz` + `files/bin/ace-init`：

- 安装：解 deb → 执行 `PACKAGE_NAME=<包名> files/bin/ace-init` 解压并初始化 rootfs →
  删除 `ace-env.tar.xz`。
- 升级：先覆盖 `ace-env.tar.xz`，再跑 `ace-init` 覆盖 rootfs，最后删除 tar.xz。

## 4. 沙箱与安全

```bash
apm sandbox-run <包名> <命令>   # 把 $HOME 沙箱化到 ~/.apm/<包名>
apm bwrap-run <包名> <命令>     # 使用 bwrap 运行
```

运行环境由 `fuse-overlayfs`（base 层 + 应用层）与 `bwrap` 组成；overlay 挂载点位于
`$XDG_RUNTIME_DIR/apm-run/<包名>`（没有 XDG_RUNTIME_DIR 时在 `/tmp`）。

容器到主机的命令（`xdg-open`、`sudo`、`pkexec` 等）由 base 里的
`amber-ce-tools/bin-override/host-spawn` 脚本转发到主机 `systemd-run --user`，
不再需要 flatpak，也没有按架构的 host-spawn 二进制。
容器内 `bin-override/apm` 通过 `host-spawn` 调用主机 APM，并在 stderr 打印 WARN；
它操作的是主机环境，不是容器内的包管理器。

## 5. 本地软件安装（星火商店兼容）

```bash
apm ssinstall <本地deb>    # 外部安装器合规提权入口：本地包，校验失败拒绝；依赖可在线补齐
apm ssaudit <本地deb>      # 本地安装本地包；校验失败也继续安装；依赖可在线补齐
```

- 两者都会先把 deb 复制到 `$APM_STATE_DIR/.ssinstall.*`（默认 `/var/lib/apm`，磁盘而不是
  tmpfs；目录 0700、文件 0600），之后只对副本做 SHA256/Size 校验并安装，避免校验后原文件
  被替换（TOCTOU）。副本在安装结束/失败时删除；被 kill -9 留下的副本由 `apm_txn_recover`
  在下次写操作时清理。

## 6. 环境变量

| 变量 | 作用 |
|---|---|
| `APM_DEBUG=1` | 输出调试日志 |
| `APM_LANG` | 输出语言：`auto`（按 `LANGUAGE` → `LC_ALL/LC_MESSAGES/LANG`）、`zh_CN`、`zh_TW`、`en`、`de`、`fr`、`es`、`ru`、`ja`、`ko`、`pt`、`it` |
| `APM_RUN_DEBUG=1` | 打印容器最终 bwrap argv |
| `APM_ROOT=<目录>` | 把数据目录重定向到测试目录（不要求 root，用于测试） |
| `APM_STATE_DIR` | 覆盖包数据目录（默认 `$APM_ROOT/var/lib/apm`） |
| `APM_REPO_URL` | 直接指定仓库地址，跳过 aptss 服务配置探测 |
| `APM_SPARK_URL` | 星火服务地址（默认 `https://d.spark-app.store`） |
| `APM_KEYRING` | 仓库公钥路径 |
| `APM_INSECURE=1` | 跳过仓库签名校验（不建议） |
| `APM_NO_TRIGGERS=1` | 安装/卸载后不执行桌面集成等动作 |
| `APM_LOCK_TIMEOUT` | 写操作等待并发锁的秒数（默认 0，表示一直等） |
| `APM_REPO_MAX_AGE` | 索引最长多久自动刷新（秒，默认 86400；0=不自动刷新） |
| `APM_NO_AUTO_UPDATE` | `1`=离线模式：不自动刷新索引、不下载缺失的 deb（显式 `apm update` 仍可联网） |
| `APM_CACHE_MAX_MB` | 下载缓存上限（MB，默认 2048；0=不限制） |
| `APM_DISK_MARGIN_MB` | 安装空间预检额外要求的余量（MB，默认 64） |
| `APM_DISK_CHECK` | `0`=关闭安装空间预检 |
| `APM_CONFIG_FILE` | 运维参数配置文件（默认 `/etc/apm/apm.conf`） |
| `APM_HISTORY_MAX_LINES` | 操作历史最多保留的条数（默认 10000；0=不限制） |
| `APM_LIFECYCLE` | `0`=禁用 systemd 用户 scope 的 `ps`/`stop`/`kill` 实例管理（默认 `auto`） |
| `APM_DOWNLOAD_ENGINE=curl` | 强制使用 curl 下载 |
| `APM_NO_PROGRESS=1` | 关闭下载进度条（非 TTY 会自动关闭） |
| `IS_ACE_ENV` / `IS_APM_ENV` | 容器内标识（由 ace-run 设置） |

## 7. 工作原理

1. **安装**：`apm update` 获取签名索引并缓存；`apm install` 解析依赖（`apm` 视为虚拟包），
   下载 deb 并校验 SHA256，解包到 staging 做路径白名单检查，然后在安装事务里写入
   `/var/lib/apm/<包名>/`、执行 base 包的 `ace-init`、最后写数据库（`status` 是
   “安装完成”的标记）；事务成功才删备份，失败/中断按事务清单回滚。
2. **运行**：`apm run` 读取包的 `info` 依赖链，合并用户运行时配置并生成 runtime
   plan；overlayfs 组合 base 层与应用层后，`ace-run` 读取 plan（环境变量、挂载
   顺序）再通过 bwrap 进入环境执行命令。
3. **集成**：安装/卸载后执行触发动作（`amber-pm-dstore-patch`、`amber-pm-desktop-fix`、
   NVIDIA 配置、麒麟 9000C / Maleoon 910 配置），对应旧版 apm 仓库包的 dpkg trigger。icon/desktop/mime/schema
   缓存刷新与全盘失效链接清理交给 `amber-pm-cache-refresh --defer` 在后台合并执行，
   不阻塞安装/卸载事务，也不继承 APM 并发锁。
   桌面文件非 Kylin 统一链接到 `/usr/local/share/applications`，Kylin 用
   `/usr/share/applications`；两个脚本使用同一个目标目录，避免同一个应用出现
   两个 desktop ID。`amber-pm-desktop-fix` 会迁移旧版 KDE 的
   `/usr/local/share/applications/apm` 链接和旧版 `dstore-patch` 的
   `/usr/share/applications` 链接，只删除指向 APM 包目录的符号链接。

## 8. 故障排除

```bash
apm debug                            # 主机 + APM 信息
apm --help-all                       # 全部命令说明
APM_DEBUG=1 sudo apm install <包>    # 安装过程调试
APM_RUN_DEBUG=1 apm run <包> <命令>   # 查看容器参数
apm policy <包>                      # 已安装/候选版本
```

常见问题：

- **签名校验失败**：检查 `/etc/apt/trusted.gpg.d/apm.gpg` 或
  `/usr/share/apm/apm-archive-keyring.gpg`，以及系统时间。
- **安装提示越界路径**：包写入了自身目录之外；确认来源可信后使用
  `--force-outside-paths`。
- **卸载依赖方**：`apm remove` 会显示依赖闭包并询问 y/n；`-y` 跳过确认，`--force` 强制卸载。
- **NVIDIA**：`amber-pm-configure-nvidia-host`（或安装后的触发动作）会把主机驱动
  文件同步到各 base 环境。
- **Kirin 9000C / Maleoon 910**：`amber-pm-configure-maleoon910` 会把宿主机
  已安装的驱动（来自 gxde-hisi-9000c-gpu-compat）链接进各 base 环境；
  glibc/libstdc++ ABI 不兼容的 base 会跳过并告警。

## 9. 扩展与定制

- 新增 base 环境：按 `Packaging-demo` 的布局构建包（`files/ace-env.tar.xz` +
  `files/bin/ace-init` + `files/amber-ce-tools`），发布到 APM 仓库。
- 应用包：使用 `amber-pm-convert` 生成，desktop 的 `Exec`/`TryExec` 需要加
  `apm run <包名>` 前缀；`Icon` 使用宿主绝对路径
  `/var/lib/apm/<包名>/files/core/...`。
- 主机命令：包内放 `entries/bin/<命令名>`（可执行文件，推荐
  `exec apm launch <包名> "$@"`），安装后由 `amber-pm-desktop-fix` 链接到
  `/usr/local/bin/<命令名>`；不要用 `postinst` 写主机路径。转换时手动模式会询问，
  自动模式默认从主 desktop 的 `Exec=` 推断（basename 必须等于包名）；包名与命令
  不同（如 `wps-office` → `wps`）时用 `--host-bin <命令名>`，`--no-host-bin` 关闭。
  完整规范见 `docs/entries-bin.md`。
- 模板：包内放 `entries/templates/`（系统模板，复制到 `/usr/share/templates`）和
  `entries/user-templates/`（复制到各用户的 XDG 模板目录及 `/etc/skel`）；不要用
  `postinst` 往用户模板目录写文件。转换原 DEB 的 `/usr/share/templates` 会自动
  进入 `entries/templates`，其他路径的用户模板用 `--user-templates <路径>` 声明。
  完整规范见 `docs/entries-templates.md`。
- 原生包管理实现位于 `src/usr/libexec/apm/`：
  `apm-lib.sh`（基础）、`apm-repo.sh`（仓库/aptss 兼容）、`apm-deb.sh`（deb 解析与
  路径安全）、`apm-db.sh`（数据库）、`apm-runtime.sh`（用户运行时配置/runtime plan）、
  `apm-cli.sh`（隐藏的 `apm cli` 接口）、`apm-install.sh`（安装/卸载/升级）、
  `apm-ss.sh`（ssinstall/ssaudit）、`apm-migrate.sh`（旧版迁移）、
  `apm-repack.sh`（`apm repack`，从已安装状态重建 deb）。
- 回归测试：`tests/run-quoting-test.sh`（运行/参数/overlay）、
  `tests/native-pkg-test.sh`（原生包管理，本地假仓库，无需 root）、
  `tests/base-version-test.sh`（base/addon 固定版本与 gc）、
  `tests/lifecycle-test.sh`（ps/stop/kill 的 scope 元数据与失败分支、cli 接口）、
  `tests/cli-query-test.sh`（`apm cli` 查询接口）、
  `tests/cli-config-test.sh`（`apm cli config` 用户配置接口）与
  `tests/completion-test.sh`（bash 补全，需要 bash-completion）。
