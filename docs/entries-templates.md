# `entries/templates` 与 `entries/user-templates`：模板集成

## 目的

一些应用会安装“新建文档”模板：系统级模板放在 `/usr/share/templates`，用户级
模板放到每个用户的 `XDG_TEMPLATES_DIR`（例如 `~/.Templates`、`~/模板` 或
`~/Templates`）。WPS 的 `postinst` 就会把 `/opt/kingsoft/wps-office/templates/*`
复制到每个用户的模板目录，并写入 `/etc/skel`。

原生 APM 不执行 maintainer script，因此不能让 `postinst` 直接往主机或用户目录
写文件。应用改成在包内声明模板文件：

```text
/var/lib/apm/<包名>/entries/templates/        # 系统级模板
/var/lib/apm/<包名>/entries/user-templates/   # 用户级模板
```

安装/升级/卸载后的桌面集成都由 `amber-pm-desktop-fix` 处理，不需要 `postinst`。

## `entries/templates`：系统级模板

目标目录：

```text
/usr/share/templates
```

复制规则：

- 递归复制普通文件，保留相对路径和隐藏文件/目录（例如 WPS 的
  `.source/`，`*.desktop` 里的 `URL=.source/...` 依赖它）；
- 写入的是**普通文件，不是符号链接**。GXDE/Deepin 文件管理器扫描模板目录时使用
  `QDir::NoSymLinks`，符号链接模板不会显示在“新建文档”菜单中；
- 目标已存在且不是本包上次安装时写入的文件时，不覆盖，避免覆盖系统包或用户
  自己的文件；
- 包内删除某个模板文件或卸载包时，会清理本包之前写入的目标文件。

安装记录保存在：

```text
/var/lib/apm/apm-conf/templates/<包名>.list
```

记录的是本包创建过的绝对目标路径，升级时按新声明同步，卸载时删除残留。

转换器会把原 DEB 的 `/usr/share/*` 复制到 `entries/`，所以原包的
`/usr/share/templates/` 会自动成为 `entries/templates/`。

## `entries/user-templates`：用户级模板

目标目录按每个用户解析：

1. 优先使用该用户的 `xdg-user-dir TEMPLATES` 结果（读取
   `~/.config/user-dirs.dirs`，因此会尊重 `XDG_TEMPLATES_DIR` 自定义路径，
   例如 `$HOME/.Templates`）；
2. 没有可用 XDG 配置时，依次使用已存在的 `~/模板`、`~/Templates`、
   `~/.Templates`（历史目录）；
3. 仍不存在时，使用 `/etc/xdg/user-dirs.defaults` 的 `TEMPLATES=` 名称，
   缺省为 `Templates`。

同时会复制到 `/etc/skel/<模板目录名>`，供以后新建用户使用。`/etc/skel` 已有
`模板`、`Templates` 或 `.Templates` 时沿用已有名称。

复制规则：

- 只复制普通文件，保留相对路径和隐藏文件；
- 自动创建缺失的目标目录；
- 用户模板文件的所有者/组与用户家目录一致（以家目录为 `chown --reference`），
  不会留在 root 名下；
- 不覆盖未由 APM 管理的已有模板文件；
- 包卸载或升级移除声明后，清理该包写入的模板文件；
- 同样记录在 `/var/lib/apm/apm-conf/templates/<包名>.list`。

## 转换器用法

原 DEB 的 `/usr/share/templates` 会被自动复制为 `entries/templates`，无需额外
参数。

如果用户模板文件在原 DEB 的其他路径（例如 WPS 的
`/opt/kingsoft/wps-office/templates`），转换时用 `--user-templates` 声明，可重复：

```bash
amber-pm-convert --base amber-pm-trixie \\
    --user-templates /opt/kingsoft/wps-office/templates \\
    /path/to/wps-office.deb
```

规则：

- 路径相对于 DEB 根目录（可写前导 `/`）；
- 目录会把**目录内容**复制到 `entries/user-templates/`（WPS 的模板文件因此直接
  位于用户模板目录顶层，而不是多一层 `templates/`）；
- 文件会复制到 `entries/user-templates/<文件名>`；
- 也可以手工在已有 APM 包中放置 `entries/user-templates/`。

## 与 `postinst` 的区别

APM 不会执行 `postinst`/`prerm`。应用不需要、也不应该用维护者脚本修改主机或
用户目录；只声明 `entries/templates` 与 `entries/user-templates`，由 APM 统一
复制、记录和清理。这样安装/卸载事务保持可预测，也避免包获得任意外写主机文件的
权限。

## 示例：WPS

WPS 原包包含：

```text
/usr/share/templates/wps-office-*-template.desktop
/usr/share/templates/.source/*
/opt/kingsoft/wps-office/templates/*
```

转换后的 APM 包应包含：

```text
entries/templates/wps-office-*-template.desktop
entries/templates/.source/*
entries/user-templates/DOC 文档.doc
entries/user-templates/DOCX 文档.docx
entries/user-templates/PPT 演示文稿.ppt
entries/user-templates/PPTX 演示文稿.pptx
entries/user-templates/XLS 工作表.xls
entries/user-templates/XLSX 工作表.xlsx
```

其中前两项由 `/usr/share/templates` 自动转换得到，后六项通过
`--user-templates /opt/kingsoft/wps-office/templates` 声明。
