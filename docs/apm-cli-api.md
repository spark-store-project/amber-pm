# APM CLI / GUI 接口文档

本文件面向外置 APM GUI 管理器和脚本调用方。接口命令放在隐藏命名空间 `apm cli` 中，普通用户帮助不会列出这些命令；使用：

```bash
apm --help-cli
```

查看入口说明。本文描述配置格式、层级/挂载全景图和 `apm cli config` 子命令。

## 配置文件位置

每个用户、每个包一份：

```text
${XDG_CONFIG_HOME:-$HOME/.config}/apm/packages/<包名>/config.json
```

建议 GUI 用 `0600` 权限原子写入；也可以调用 `apm cli config apply` 让 APM 完成校验和原子写入。

用户配置是**运行时覆盖配置**，不会修改 `/var/lib/apm/<包名>/` 下的包元数据，也不会改变包的安装依赖关系。

## 命令

```text
apm cli config show <包名> [--json]
apm cli config validate <包名>
apm cli config apply <包名> <config.json|->
apm cli config reset <包名>
apm cli config path <包名>
apm cli help
```

### `apm cli config show`

输出该包当前**有效运行时配置**的 JSON。默认就是 JSON，`--json` 可省略。

主要字段：

```json
{
  "schema": 1,
  "package": "app",
  "config": {
    "path": "/home/user/.config/apm/packages/app/config.json",
    "present": true,
    "schema": 1
  },
  "upper": {
    "path": "/var/lib/apm/app/files/core",
    "present": true
  },
  "layers": [
    {
      "id": "base:amber-pm-bookworm",
      "kind": "base",
      "package": "amber-pm-bookworm",
      "path": "/var/lib/apm/amber-pm-bookworm/files/ace-env",
      "origin": "package",
      "priority": 0,
      "present": true
    }
  ],
  "mounts": [
    {
      "id": "default:root",
      "kind": "dev-bind",
      "source": "<overlay>",
      "target": "/",
      "mode": "rw",
      "origin": "runtime",
      "locked": true,
      "active": true,
      "removable": false
    }
  ],
  "environment": {
    "PATH": "...",
    "DISPLAY": "..."
  },
  "warnings": [
    {"message": "..."}
  ]
}
```

说明：

- `layers` 是运行时真正使用的筛选后层级列表；`priority` 越小优先级越高；
- `upper` 是应用自己的可写层（若存在）；
- `mounts` 是筛选后的完整顺序表；`active=false` 表示该默认挂载在当前环境下不可用或来源不存在；
- `locked=true` 的挂载/层在 GUI 中不能移除或移动；
- `environment` 只包含 APM 运行时计划设置的变量，不包含容器继承的所有环境变量；
- 缺失的包/层、非法挂载等会出现在 `warnings` 中，运行时遇到缺失层会跳过而不是阻止启动。

### `apm cli config validate`

校验已有配置文件和 schema，并输出 JSON：

```json
{"valid":true,"warnings":[...]}
```

语法/schema 错误返回非零状态；缺失包/层属于警告，不阻止 `validate` 成功。

### `apm cli config apply`

```bash
apm cli config apply app ./config.json
apm cli config apply app -
```

校验输入 JSON，然后原子写入配置文件，输出：

```json
{"valid":true,"applied":true,"path":"..."}
```

`-` 表示从标准输入读取。失败时不会覆盖旧配置。

### `apm cli config reset`

删除该包的用户配置并输出：

```json
{"valid":true,"reset":true,"path":"..."}
```

### `apm cli config path`

输出该包配置文件路径（纯文本），供 GUI 显示或自己进行原子写入。

## 配置 schema

顶层字段：

```json
{
  "schema": 1,
  "env": {
    "set": {"KEY": "value"},
    "unset": ["KEY"]
  },
  "mounts": {
    "add": [
      {
        "id": "user:work",
        "source": "/home/user/Work",
        "target": "/home/user/Work",
        "mode": "ro"
      }
    ],
    "remove": ["default:media"],
    "order": ["default:home", "user:work"]
  },
  "layers": {
    "base": {
      "mode": "replace",
      "packages": ["amber-pm-bookworm"]
    },
    "addons": {
      "add": ["some-addon"],
      "remove": ["some-addon"]
    },
    "extra": ["some-layer"],
    "remove": ["override:some-package"],
    "order": ["extra:some-layer", "base:amber-pm-bookworm"]
  }
}
```

所有字段都是可选的；缺失字段使用包默认行为。

### 环境变量

运行时环境优先级（低 → 高）：

1. APM 内置运行环境默认值（PATH、XDG、PulseAudio、PipeWire 等）；
2. 默认层和 addon 的 `info_env`（从低层到高层）；
3. 应用自身 `info_env`；
4. 用户配置 `env.set`；
5. 用户配置 `env.unset`（同一变量同时出现时，unset 生效）。

环境变量名必须匹配 `[A-Za-z_][A-Za-z0-9_]*`。配置中不做 shell 展开或命令替换；值按字面值传给容器。

以下内部变量保留，用户配置和包 `info_env` 都不能设置或取消，配置中出现时会给出 warning：

```text
HOME
APM_PKG_NAME
IS_ACE_ENV
chrootEnvPath
APM_*（所有 APM 内部变量）
```

### 挂载

`mounts.add` 的 `mode` 只能是 `ro` 或 `rw`。新增挂载限制：

- `source` 和 `target` 必须是绝对路径；
- 不允许包含 `..` 路径段；
- 不能覆盖 `/`、`/proc`、`/sys`、`/dev`、`/run`、`/host` 等受保护目标；
- `id` 必须唯一；不提供 id 时 APM 会生成 `user:<n>`；
- 源路径不存在时会给出 warning 并跳过该挂载；
- 新增挂载默认只读，写挂载需要显式 `mode: "rw"`。

默认挂载使用稳定 ID：

| ID | 说明 |
|---|---|
| `default:root` | overlay 根目录，锁定 |
| `default:dev` / `default:proc` / `default:sys` / `default:run` / `default:host` | 核心运行挂载，锁定 |
| `default:media` / `default:mnt` / `default:tmp` / `default:data` / `default:home` / `default:pulse` / `default:resolv_conf` / `default:deepinwine` | 可选默认挂载 |
| `default:icons` / `default:fonts` / `default:themes` | 主机主题资源，条件生效 |
| `sandbox:home` / `sandbox:*` | 沙箱 HOME 和 XDG 目录 |

`mounts.remove` 使用上述 ID；`mounts.order` 只调整未锁定项的优先级。未列出的非锁定默认项仍按默认顺序保留；锁定项固定在自己的默认位置。

### 层级：base / addons / extra

层的稳定 ID：

```text
base:<包名>
addon:<包名>
override:<包名>
extra:<包名>
```

`layers.base`：

- `mode: "replace"`：用指定 base 包替换应用默认的 base/addon 链；
- `mode: "replace"` 且所有指定 base 都不存在时，保留默认 base 并给出 warning；
- `mode: "add"`：在默认 base/addon 链后增加指定 base 链；
- base 包的 `info`、已注册 addons 会按 APM 包规则继续展开。

`layers.addons.add/remove` 是用户级 addon 增删；不要写入 `/var/lib/apm/<base>/info_layer_addons.d`，那是 base 包的全局注册。

`layers.extra` 是额外层，只添加该包自身的 `files/ace-env` 或 `files/core` 层以及其 `info_env`，不递归处理它的 `info`。

`layers.remove` 按稳定 ID 移除任意层；`layers.order` 是期望的最高优先级顺序，未列出的层按默认相对顺序保留。`upper` 不在 `layers` 中，始终是应用自己的可写层。

所有选中的包/层如果不存在，会产生 warning 并跳过；不会自动安装、不会修改包数据库。没有可用 lower 层时运行失败。

## GUI 编辑流程建议

1. 调用 `apm cli config show <pkg>` 获取有效全景图和稳定 ID；
2. GUI 让用户拖动 `layers.order` / `mounts.order`，增删 env/mount/layer；
3. GUI 把修改后的完整 JSON 原子写入 `config.json`，或调用 `apm cli config apply <pkg> <file>`；
4. 调用 `apm cli config validate <pkg>` 获取 warnings；
5. 修改运行时层/addon/base 后，提示用户完整退出应用并重新启动，新配置才会对下一次启动生效（overlay 共享挂载以包名为单位，当前不按配置指纹区分）。

`apm cli` 不提供 `kill` 子命令。

## 实现依赖

`config.json` 解析和 JSON 输出使用 `jq`；APM 包依赖已包含 `jq`。
