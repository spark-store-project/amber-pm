<div align="center">
<img src="https://gitee.com/possibleving/amber-pm/raw/master/amber-pm-logo.png" alt="APM logo" width="200" height="200"/>
</div>

# <p align="center">APM — Amber Package Manager</p>

**English** | [简体中文](README.zh.md)

## Overview

APM is a package manager built on **fuse-overlayfs**, **bubblewrap**, and
**AmberCE-compatible environments**. It runs on Debian, Fedora, Arch Linux,
NixOS, and other distributions.

APM currently provides Debian 12/13 and deepin 25 base environments, and can
convert applications built for those environments into APM packages.

> **Since 2.0.0, package management is implemented natively.** APM no longer
> depends on dpkg/apt and no longer ships a management rootfs. The APM package
> itself is a pure-script, `Architecture: all` package: it contains no
> per-architecture `host-spawn` binaries and does not depend on flatpak.
> Container-to-host commands are forwarded through the host's systemd user
> instance. The repository remains a standard apt repository (signed index +
> deb payloads), so `apt`, `aptss`, and the Spark Store can still manage APM
> packages directly on Debian-based hosts. APM itself uses its native installer
> for installation and upgrades. Users upgrading from 1.3.x should run
> `sudo apm migrate`.

> APM automatically picks up the host's NVIDIA driver files, so NVIDIA
> acceleration works without manual setup.
> On Kirin 9000C (Maleoon 910) hosts, automatic driver syncing is disabled in
> 2.2.0~alpha5 (the current Maleoon stack is not compatible with desktop OpenGL
> apps such as Venera); the helper can still be run manually with
> `sudo amber-pm-configure-maleoon910-host`, and incompatible bases are still
> skipped with a warning.
>
> Source code lives in [src](src/).
>
> OverlayFS background (external article):
> [https://www.cnblogs.com/arnoldlu/p/13055501.html](https://www.cnblogs.com/arnoldlu/p/13055501.html).

## Try APM

Download a build from the
[Releases page](https://gitee.com/amber-ce/amber-pm/releases/).

After installation, use the web store matching your CPU architecture:

[![APM web store for x86_64](https://foruda.gitee.com/images/1762931968047152487/8318e890_4915358.png "apm-webstore-x86-zh-light.png")](https://erotica.spark-app.store/amd64-apm/)
[![APM web store for arm64](https://foruda.gitee.com/images/1762931903886978407/7ba50cd5_4915358.png "apm-webstore-arm-zh-light.png")](https://erotica.spark-app.store/arm64-apm/)

APM applications are currently supported on Debian 10+, Arch Linux,
Fedora 42/43, openSUSE (testing), deepin/UOS 20+, Ubuntu 20+, Kylin V10 SP1,
and openKylin.

## Usage

```text
APM - Amber Package Manager 2.2.0~alpha4

Usage:
  apm [COMMAND] [OPTIONS] [PACKAGES...]

Commands:
  install <pkg>[=<ver>]...  Install packages (also accepts local .deb paths)
  remove <pkg>...           Remove packages (removes dependents too, after confirmation)
  update                    Refresh repository index (including Spark service config)
  upgrade                   Upgrade all upgradable packages
  list                      List packages
  search <keyword>          Search packages
  show <pkg>...             Show package information
  run <package> [EXEC_PATH] [args...]  Run a command inside a package environment
  launch <package> [args...]           Launch a package via its app launcher
  ps                      List running APM instances (requires a systemd user instance)
  stop <ID|pkg>           Gracefully stop an APM instance
  kill [-s SIGNAL] <ID|pkg>  Send a signal to an APM instance (default SIGTERM)

  -h, --help        Show this help
  --help-all        Show full help (all other commands)
  -v, --version     Show APM version
```

Run `apm --help-all` for advanced commands (reinstall, autoremove, hold, download, repack, clean, gc, migrate, debug, sandbox-run/bwrap-run, ssinstall/ssaudit, Easter eggs). `ps`/`stop`/`kill` require a systemd user instance and are not listed or available without one.

### Native package management (2.0.0+)

- Packages are installed under `/var/lib/apm/<pkg>/`; the runtime is unchanged
  (base environment + overlay + bwrap).
- The repository index is an apt-compatible, signed index from the Spark
  service (`InRelease` GPG signature, `Packages` SHA256, and deb SHA256
  verification). Downloads use the same service configuration as aptss:
  aria2c with parallel `MIRRORS`, with a curl fallback if aria2c is missing.
- The service configuration is cached at
  `/var/lib/apm/apm-conf/lists/apt-fast.conf`. To override it locally, create
  `/etc/apm/apt-fast.conf` (per-key overrides; unspecified keys keep the
  service values; `MIRRORS=(...)` replaces the service mirror list):

  ```ini
  _SPLITCON=8
  _MAXNUM=5
  _MAXCONPERSRV=2
  MIRRORS=(
  'https://d.spark-app.store/,https://erotica.spark-app.store/'
  )
  ```

  The local file is never overwritten by `apm update` and takes precedence
  over the downloaded configuration.
  Options actually honored from apt-fast.conf:
  - `_SPLITCON` / `_MINSPLITSZ` / `_PIECEALGO` / `_MAXCONPERSRV`: mapped to
    aria2c `-s` / `--min-split-size` / `--stream-piece-selector` / `-x`;
  - `_MAX_RETRY`: aria2c `--max-tries` and curl `--retry`;
  - `--timeout` / `--connect-timeout` inside `_DOWNLOADER`: download timeouts
    and the retry/stall decision;
  - `_MAXNUM`: number of packages downloaded concurrently (default 5; set 1
    to download one at a time);
  - `MIRRORS=(...)`: parallel downloads of the same file from several mirrors.
  Everything else (`DOWNLOADBEFORE`, `DLLIST`, `DLDIR`, `APTCACHE`, colors, ...)
  is ignored. Invalid numbers are ignored with a warning. These settings
  apply to `apm install` / `upgrade` / `download` too, not only `apm update`.

#### Configuration file (`/etc/apm/apm.conf`)

Like `apt-fast.conf`, APM's operational policy can be set system-wide in
`/etc/apm/apm.conf`:

```ini
# refresh the index when it is older than 24h (seconds; 0 = no age-based refresh)
APM_REPO_MAX_AGE=86400
# offline mode: no automatic index refresh and no downloads of missing debs
APM_NO_AUTO_UPDATE=1
# download cache cap (MB; 0 = unlimited)
APM_CACHE_MAX_MB=2048
# extra free space required by the install pre-check (MB)
APM_DISK_MARGIN_MB=64
# 0 = disable the install space pre-check
APM_DISK_CHECK=1
# seconds to wait for the concurrency lock (0 = wait forever)
APM_LOCK_TIMEOUT=0
# maximum entries kept in the operation history (0 = unlimited)
APM_HISTORY_MAX_LINES=10000
# 0 = disable systemd-user-scope lifecycle management (ps/stop/kill unavailable)
APM_LIFECYCLE=auto
```

- `KEY=VALUE`, one per line, `#` starts a comment; only the keys above are
  accepted and no code is executed.
- Precedence: environment variable > `/etc/apm/apm.conf` > built-in default.
- `APM_CONFIG_FILE=/path/to/apm.conf` overrides the path; without the file the
  behaviour is unchanged.
- The file is never overwritten by `apm update`; changes apply to the next command.

- `--force-outside-paths` allows a package to write outside its own directory.
  This is refused by default and is high risk.
- `apm install` and `apm remove` show the packages (including dependencies and
  versions) that will be installed or removed, then ask for `y/n` confirmation.
  `-y` skips the prompt for scripts and GUI callers.
- After confirmation, the whole batch of debs is downloaded and verified first,
  then installed in dependency order; a failed download aborts before anything
  is installed (no half-installed state). Each package is reported as
  "verifying contents (path check)", "unpacking", and "installing".
- These tuning knobs can be set in `/etc/apm/apm.conf` (`KEY=VALUE`, whitelisted
  keys, no code execution; environment variables win; the file ships with the
  package and is kept as a conffile on upgrades), e.g. `APM_NO_AUTO_UPDATE=1`
  enables offline mode: `install`/`upgrade`/`ssinstall`/`ssaudit` stop fetching
  indexes or downloading missing debs and only use the local index and download
  cache. With no local index and offline mode, `ssinstall` refuses to run (it
  needs the repository index to verify); use `apm ssaudit <local.deb>` on an
  intranet. An explicit `sudo apm update` still goes online.
- The repository index is refreshed automatically when it is older than
  `APM_REPO_MAX_AGE` (default 24h; 0 disables) or when the repository URL
  changes; a failed refresh falls back to the existing index, and
  `APM_NO_AUTO_UPDATE=1` disables it for offline use. Downloaded debs are capped
  at `APM_CACHE_MAX_MB` (default 2048MB, 0 = unlimited) and the oldest entries
  are pruned after install/upgrade/autoremove. Installations pre-check free
  space (`APM_DISK_MARGIN_MB`, `APM_DISK_CHECK=0` to disable) before writing.
- Bases installed automatically as dependencies are reclaimed by plain
  `apm autoremove` once nothing needs them. `apm autoremove --bases` additionally
  reclaims manually installed (Auto=0) bases that no installed package
  references (checks Depends, app `info`, addon registrations and running
  overlays).
- Base and addon upgrades keep fixed generations instead of blocking when the
  old version is still in use: the current rootfs/core stays at its original
  path, while the old copy is retained under
  `/var/lib/apm/<pkg>/files/ace-env-versions/<generation>/` or
  `files/core-versions/<generation>/`. Running `fuse-overlayfs` processes keep
  reading the old tree through their already-open directory fd; new instances
  use the new version. Upgrading while an old version is in use only prints a
  WARN. Old generations are reclaimed by `apm gc`: newer runtimes pass a shared
  `flock` lease to `fuse-overlayfs`, which `gc` probes with an exclusive lock;
  daemons started by older APM versions are detected through their `/proc` fds.
  `apm gc` runs on install/upgrade/remove, on `apm clean`, and via
  `apm-gc.timer` (after boot and every 6 hours).
- Relationship metadata supports `Provides` virtual packages,
  `Conflicts`/`Breaks` checks and `Pre-Depends`; `Recommends` are installed by
  default (`--no-install-recommends` disables them). `apm check` verifies
  installed dependencies/conflicts and reports missing recommends. Recommended
  packages run in a separate phase; conflicts are pre-checked and a failed
  recommended package rolls back only itself; other recommends and the main
  installation remain.
- A conflicting installed package is automatically replaced when the new
  package declares it in `Replaces` and its `Provides` satisfies the old
  package's reverse dependencies; otherwise installation is refused. The
  replacement plan is shown before confirmation; replacement removal deletes
  user data and handles files outside the package directory like normal remove.
- Install/upgrade/remove/autoremove run as batch transactions: if any package in
  the batch fails, every completed install/upgrade/remove in that batch is
  rolled back. `apm log` shows persistent install/upgrade/remove history
  (`apm-conf/history.log`).
- Failed provider resolution falls back to the next satisfying `Provides`
  provider; repository Provides use a lazy reverse index instead of scanning
  the whole Packages file for every virtual dependency.
- User-level runtime configuration is available at
  `~/.config/apm/packages/<pkg>/config.json` for environment variables, mounts
  and base/addon/extra layers. `apm cli config show` returns a layer/mount
  panorama JSON for GUI managers; see `apm --help-cli` and
  `docs/apm-cli-api.md` for the hidden CLI interface.
- `apm ssinstall`/`apm ssaudit` copy the deb into `/var/lib/apm/.ssinstall.*`
  (root-only 0700/0600, on disk rather than tmpfs) and verify/install only that
  copy, so replacing the original after verification cannot change what gets
  installed; the copy is removed afterwards and stale copies are cleaned by the
  next write operation.
- Write operations (install/remove/upgrade/update/autoremove/hold/...) take an
  exclusive `flock` on `/var/lib/apm/.lock`, so two concurrent APM processes run
  one after another (the second shows a waiting message; it waits indefinitely by
  default and `APM_LOCK_TIMEOUT=<seconds>` bounds the wait). The kernel releases
  the lock when a process exits, including `kill -9`, so no stale lock can wedge
  APM. Read-only commands (`list`/`search`/`show`/`run`/`launch`) do not take it.
- Installing a single package is transactional: if unpacking, writing files,
  base-environment initialization, or writing the database fails — or the user
  presses Ctrl+C — everything already written is removed, old files that were
  overwritten or made obsolete are restored, and temporary directories are
  cleaned up. No "directory on disk with no database record" leftovers that
  `apm remove` refuses to delete; a failed upgrade returns to the old version.
  Transactions interrupted by `kill -9` / power loss are rolled back on the
  next `install`/`upgrade`/`remove`/`clean`, and a leftover package directory
  without a database record can be removed with `sudo apm remove <package>`.
- Package arguments of `install`, `remove`, `upgrade`, `hold`/`unhold`, `show`,
  `policy`, `depends`/`rdepends`, and `download` accept `*`, `?`, and `[]`
  globs. Patterns are expanded against the repository index and installed
  database, e.g. `sudo apm remove 'amber-*'`. Quote patterns so the shell does
  not expand them against files in the current directory.
- Downloads display a progress bar with task index, percentage, speed, server
  count, and connection count. Without a TTY, or with `APM_NO_PROGRESS=1`, APM
  falls back to plain log lines.
- aria2 is a package dependency. The downloader prefers aria2c and keeps a curl
  fallback for environments where aria2c is unavailable. Use
  `APM_DOWNLOAD_ENGINE=curl` to force curl.
- `apm download` supports `--dry-run` (show what would be downloaded) and
  `--print-uris` (print URL, destination, and size without downloading).
- `apm remove` resolves the reverse-dependency closure and removes dependents
  before the package they depend on.
- Removing an application cleans `/var/lib/apm/<pkg>` and every user's
  `~/.apm/<pkg>`. Removing APM itself cleans all applications under
  `/var/lib/apm` and `~/.apm`.
- Output language follows `LANGUAGE` (GNU priority list) and
  `LC_ALL`/`LC_MESSAGES`/`LANG`; supported languages are `zh_CN` (Simplified),
  `zh_TW` (Traditional, including zh_HK/zh_Hant), `en`, `de`, `fr`, `es`, `ru`,
  `ja`, `ko`, `pt`, and `it`. Force a language with
  `APM_LANG=zh_CN|zh_TW|en|ja|...`.
- zh_CN, zh_TW, and en cover all core messages. Other languages currently
  cover removal, installation, and update flows; untranslated entries fall
  back to English. Add a language by creating `i18n/<lang>.sh` and registering
  it in `apm_tk`.
- `apm debug` only prints host and APM diagnostics; it no longer opens an
  interactive environment.
- Packages in the legacy management environment
  (`/var/lib/apm/apm/files/ace-env`) can be migrated with
  `sudo apm migrate`.
- The repository and `.deb` formats are unchanged: `apt`/`aptss` on
  Debian-based hosts can still install APM packages, and
  `amber-pm-convert`/`amber-pm-addons-maker` still use aptss inside base
  environments to build packages.

### Full command list

Run `apm --help-all` for the complete command list, including advanced commands
such as `sandbox-run`, `bwrap-run`, `hold`, `unhold`, `full-upgrade`,
`download`, `repack`, `ssinstall`, `ssaudit`, and `debug`.

### Repacking installed packages (like dpkg-repack)

`apm repack <package>...` rebuilds `.deb` files from installed packages. By
default each package is written to `./<package>_<version>_<arch>.deb`; use
`-o <file>` (single package only) to choose the output. It does not need
`dpkg` or `fakeroot`: control metadata prefers the original control saved at
install time and otherwise falls back to the download cache/repository index.
Base packages re-compress the extracted `files/ace-env` back into
`files/ace-env.tar.xz`. bash/zsh completion also covers `repack` and the
`apm cli` subcommands, options, and package names.

### Running commands and passing arguments

`apm run <pkg> <command> [args...]` passes every argument **as-is** to the
command inside the container. Spaces, quotes, `$`, backticks, backslashes, and
newlines are treated literally and are not re-expanded by APM. Quote arguments
using normal shell rules when they contain special characters:

```bash
apm run amber-pm-trixie /usr/bin/python3 -c 'print("a b")'
apm run <pkg> /path/to/app "/home/user/my file.txt"
```

For pipes, redirections, shell builtins, and similar syntax, invoke bash inside
the container explicitly:

```bash
apm run <pkg> bash -c 'ls / | head -n 5'
```

`apm run <pkg>` without a command delegates to `apm launch`. The command's exit
status is returned as APM's exit status.

Multiple instances of the same package share one container root filesystem. A
second instance reuses the existing mount and its writes are visible to the
first; the mount is unmounted only when the last instance exits. Running a
command directly in a base package (for example
`apm run amber-pm-trixie /bin/bash`) uses a temporary writable layer that is
discarded on exit.

### Running instance management

When a systemd user instance is available, `apm run` places the application in a
transient systemd scope (only the application processes; APM's overlay supervisor
stays outside the scope) and records instance metadata:

```bash
apm ps
apm stop <INSTANCE_ID|PACKAGE>
apm kill [-s SIGNAL] <INSTANCE_ID|PACKAGE>   # default SIGTERM; -9 is SIGKILL
```

- `apm ps` shows the instance ID, package, systemd state, first PID, process
  count, start time and launch command (shell-quoted; `-` for instances started
  before this field existed).
- `ps`/`stop`/`kill` operate on the current user's systemd user instance; run
  them as the user who launched the application (do not use `sudo`).
- `apm stop` uses `systemctl --user stop`; systemd sends SIGKILL after 15 seconds
  if the application does not exit. `apm kill` sends the chosen signal to all
  processes in the scope.
- Targets may be an instance ID, a scope name, or a package name; a package name
  matches all running instances of that package.
- Machine-readable equivalents are `apm cli ps` (JSON instances),
  `apm cli stop`, and `apm cli kill`; see [docs/apm-cli-api.md](docs/apm-cli-api.md).
- If the application's main process exits while background children remain in
  the scope, `apm run` keeps the overlay mounted until the scope is empty or
  `stop`/`kill` ends it.
- Without a usable systemd user instance, `ps`/`stop`/`kill` are not provided
  and `apm run` keeps launching directly without instance tracking (no `/proc`
  fallback). Set `APM_LIFECYCLE=0` (or use `/etc/apm/apm.conf`) to disable
  lifecycle management.

Inside a container, `apm` is a wrapper that calls the host APM through
`host-spawn`, prints a `WARN` to stderr, and therefore operates on the host
environment.

## NixOS build and local testing

See [docs/NIXOS.md](docs/NIXOS.md) for local Nix builds, installation, the NixOS
module, and NUR/nixpkgs packaging notes.

## APM deb converter

```text
Usage: amber-pm-convert --base <basename> [--base <basename> ...] [--addons <addon-name> ...] <deb path> [--pkgname <name>] [--version <version>] [--host-bin <command>]

Options:
  --base       Required. Base environment name; may be repeated.
  --addons     Optional. Addon package to mount; may be repeated.
  deb path     Required. The .deb file to convert.
  --pkgname    Optional. New package name (defaults to the original deb name).
  --version    Optional. New version (defaults to the original version + '-apm').
  --host-bin   Optional. Generate entries/bin/<command>, linked to /usr/local/bin
               after install. Comma-separate or repeat; auto = infer from desktop.
  --no-host-bin  Do not generate host commands (automatic conversion infers by default).

Examples:
  amber-pm-convert --base amber-pm-trixie /path/to/package.deb
  amber-pm-convert --base amber-pm-trixie --addons amber-pm-trixie-nvidia-addons /path/to/package.deb
  amber-pm-convert --base amber-pm-bookworm-spark-wine /path/to/package.deb --pkgname new-pkg --version 1.0.0
  amber-pm-convert --base amber-pm-bookworm --host-bin steam /path/to/steam.deb

Write base environments from top to bottom; the lowest base goes last.
```

The converted package keeps the original deb's `Description` field (including
multi-line descriptions). Only manual mode without an input deb uses the
generated fallback description.

> **Low disk space on the conversion machine:** the work directory defaults to
> `$HOME/apm-craft-<pid>`. Set `APM_CONVERT_CRAFT_ROOT=/www` to use
> `/www/apm-craft-<pid>` instead; the script only removes that generated
> directory, never `/www` itself. Do not point `CRAFT_DIR` directly at `/www`.

### Host commands: `entries/bin`

When an application needs a host command (for example `steam`), do not write
`/usr/local/bin` from `postinst`. Ship the command inside the package:

```text
var/lib/apm/steam/entries/bin/steam
```

with:

```bash
#!/bin/sh
exec apm launch steam "$@"
```

APM links `/usr/local/bin/steam` to that file after install/upgrade. The package
still only writes its own directory and needs no `--force-outside-paths`. See
[docs/entries-bin.md](docs/entries-bin.md) for the full specification.

Automatic conversion infers the command from the main desktop's `Exec=` when the
executable basename equals the package name (for example package `steam`, command
`steam`). For packages such as `wps-office` (command `wps`) or `linuxqq` (command
`qq`), pass `--host-bin wps` / `--host-bin qq`. `--no-host-bin` disables inference.

### Templates: `entries/templates` and `entries/user-templates`

Do not write user template directories from `postinst`. Declare templates in the
package instead:

```text
var/lib/apm/<package>/entries/templates/       # copied to /usr/share/templates
var/lib/apm/<package>/entries/user-templates/  # copied to each user's XDG templates dir
```

APM copies these as regular files (file managers ignore symlinked templates),
tracks them in `/var/lib/apm/apm-conf/templates/<package>.list`, and removes them
on upgrade/uninstall. Converter option `--user-templates <deb-path>` can populate
`entries/user-templates` from a non-`/usr/share` path (for example WPS's
`/opt/kingsoft/wps-office/templates`). See
[docs/entries-templates.md](docs/entries-templates.md) for details.

## APM addons maker

```text
Usage: amber-pm-addons-maker --base <base-name> [--manual] [--pkgname <name>] [--version <version>] [deb path]

Options:
  --base       Required. Base environment name.
  --manual     Interactive shell after mounting the merged environment.
  --pkgname    Optional. Package name (recommended: <base>-<description>-addons).
  --version    Optional. Version (default: 1.0.0-apm).
  deb path     Optional. .deb to install into the addons environment.

Examples:
  amber-pm-addons-maker --base amber-pm-bookworm --manual --pkgname amber-pm-bookworm-nvidia-addons
  amber-pm-addons-maker --base amber-pm-trixie /path/to/mesa.deb --pkgname amber-pm-trixie-mesa-addons
```

> APM packages are special Debian packages. On Debian or other dpkg-based
> distributions, you can also install them directly with `apt`; in that case,
> use the system's package manager to manage them.

## How APM works and package layout

See [Packaging-demo](Packaging-demo).

> 1.1.5+ supports base overrides:
> https://gitee.com/amber-ce/amber-pm/blob/master/Packaging-demo/README.md#info_layer_override-%E6%96%87%E4%BB%B6
>
> 1.3.0+ supports addon layers:
> https://gitee.com/amber-ce/amber-pm/blob/master/Packaging-demo/README.md#info_layer_addons--info_layer_addonsdaddons-%E5%B1%82

Research on unprivileged (user-level) package management:
[docs/unprivileged-pkg-research.md](docs/unprivileged-pkg-research.md).

## Tests

The regression tests do not require root or a real
bwrap/fuse-overlayfs/apt/dpkg installation:

```bash
# Argument passing (quotes/spaces), exit codes, overlay mounts, concurrency
bash tests/run-quoting-test.sh

# Native package management (local fake repo: install/upgrade/remove/addons/
# path safety/migration/ssinstall, etc.)
bash tests/native-pkg-test.sh

# Fixed base/addon generations, deferred deletion, and apm gc
bash tests/base-version-test.sh

# Running-instance lifecycle (fake systemctl: ps/stop/kill, metadata, no-systemd)
bash tests/lifecycle-test.sh

# Hidden `apm cli config` user-runtime API
bash tests/cli-config-test.sh

# `apm cli` query API (capabilities/list/show/search/entries)
bash tests/cli-query-test.sh

# Shell completion (requires bash-completion; skipped if unavailable)
bash tests/completion-test.sh
```

## Build tips

> Run `cp -vr src pkg` to create a staging tree, then `./build.sh pkg` to build
> the package.

APM uses a special trimmed AmberCE-compatible environment. See
[Tips](tips.md) for related notes.
