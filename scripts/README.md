# 服务器部署脚本使用说明

三个脚本用于在**没有 Docker 的 Linux 服务器**上以 systemd 方式部署和管理 Codeg Server。

- `local-server-linux-install.sh`：安装 / 更新 codeg-server 二进制和 web 资源，创建 systemd 服务
- `local-server-linux-ctl.sh`：安装为 `codeg` 命令，提供服务管理和更新入口
- `local-server-linux-init-tools.sh`：安装为 `codeg-init-tools`，把开发工具链装到 `/opt/codeg/tools/`

二进制和 web 资源来自上游 `spacering-net/codeg`（原 `xintaofei/codeg`）的 GitHub Release；
管理脚本自身从本仓库（`likesrt/codeg`）的 `main` 分支下载。两者不要混淆。

## 安装

```bash
curl -fsSL https://raw.githubusercontent.com/likesrt/codeg/main/scripts/local-server-linux-install.sh | bash
```

国内服务器下载不动时，先套一层反向代理：

```bash
curl -fsSL https://ghproxy.net/https://raw.githubusercontent.com/likesrt/codeg/main/scripts/local-server-linux-install.sh | bash
```

脚本会依次完成：安装系统依赖 → 拉取最新 release → 校验 sha256 → 解压安装 → 生成
`/opt/codeg/.env`（含随机 token）→ 写 systemd unit → 安装 `codeg` 与 `codeg-init-tools` → 启动服务。

安装完成后访问 `http://<服务器IP>:3080`，token 会在结尾打印，也可用 `codeg config` 查看。

### 安装参数

| 参数 | 作用 |
|---|---|
| `--force` | 跳过版本比对，强制重新安装 |
| `--version v0.54.0` | 安装指定 release，可用于回滚或指定版本 |
| `--help` | 显示帮助 |

## 目录布局

| 路径 | 内容 |
|---|---|
| `/usr/local/bin/codeg-server` | 服务主程序 |
| `/usr/local/bin/codeg-mcp` | 多智能体委托伴生进程，必须与主程序同目录 |
| `/usr/local/bin/codeg` | 管理菜单 |
| `/usr/local/bin/codeg-init-tools` | 工具链安装脚本 |
| `/opt/codeg/.env` | 服务环境变量，权限 600 |
| `/opt/codeg/.version` | 版本记录（安装脚本写入） |
| `/opt/codeg/data` | SQLite 数据库、会话、上传、日志 |
| `/opt/codeg/web` | 前端静态资源 |
| `/opt/codeg/tools` | 工具链安装目录 |

## 日常管理

不带参数运行 `codeg` 进入交互菜单；也可以直接用子命令：

```bash
codeg status          # 服务状态
codeg logs            # 实时日志，Ctrl-C 退出
codeg logs 200        # 只看最近 200 行
codeg config          # 查看 .env
codeg version         # 二进制版本 / 版本记录 / 服务状态
codeg restart         # 重启（改了 .env 后执行）
codeg enable          # 开机自启
codeg disable         # 关闭开机自启
```

菜单操作失败（例如配置文件缺失）只会打印错误，不会退出菜单。

## 更新

```bash
codeg update                        # 更新到上游最新版
codeg update --version v0.54.0      # 指定版本，可用于回滚
codeg update --force                # 强制重装当前最新版
codeg update-scripts                # 只更新 codeg / codeg-init-tools 两个管理脚本
```

`codeg update` 会：同步 systemd unit → 更新管理脚本 → 停服务 → 替换二进制和 web → 重启 → 记录实际版本。

需要注意：

- 覆盖安装前会把旧二进制备份为 `/usr/local/bin/codeg-server.prev`（`codeg-mcp.prev` 同理），
  新版本起不来时可以手工拷回并 `codeg restart`。
- **管理脚本以本仓库 `main` 为准**：`codeg update-scripts` 会覆盖 `/usr/local/bin/codeg*`。
  改了脚本必须先提交并推送，否则机器上按一次更新就回滚。
- unit 文件是幂等写入的，老机器升级时会自动补上 `MemoryMax` / `MemoryHigh` / `OOMPolicy` 限制。

## 工具链

```bash
codeg init                                             # 交互式选择镜像源和工具
codeg-init-tools --mirror cn --tools python,node       # 非交互安装指定工具
codeg-init-tools --all --mirror cn                     # 除浏览器外的全部工具
codeg-init-tools --tools browsers                      # 只装浏览器（会自动补装 Python）
codeg-init-tools --all --upgrade                       # 已安装的也重装到脚本内版本
```

可选工具标识：`python,node,bun,rust,go,java,php,uv,browsers`，`all` 表示除 `browsers` 外的全部。
指定了 `--tools` 但没写 `--mirror` 时默认用国内镜像，与交互模式的默认项一致；
需要官方源显式加 `--mirror official`。

需要人工干预或首次安装时，脚本会给出提示并退出，不会静默失败。

### 版本表

版本号写在 `local-server-linux-init-tools.sh` 顶部，改之前先确认官方已发布：

| 工具 | 变量 | 当前值 | 来源 |
|---|---|---|---|
| Python | `CODEG_PYTHON_VERSION` | 3.12.16 | python-build-standalone（经 uv 安装） |
| Node.js | `CODEG_NODE_VERSION` | 24.24.0 | nvm |
| pnpm | `CODEG_PNPM_VERSION` | 12.29.0 | npm |
| yarn | `CODEG_YARN_VERSION` | 1.22.22 | npm |
| nvm | `CODEG_NVM_VERSION` | v0.42.0 | GitHub |
| Go | `CODEG_GO_VERSION` | 1.27.5 | go.dev |
| Bun | `CODEG_BUN_VERSION` | 1.4.5 | GitHub Release |
| uv | `CODEG_UV_VERSION` | 0.13.15 | GitHub Release |
| Temurin JDK | `CODEG_JAVA_VERSION` | 17.0.21.1+2 | Adoptium |
| Composer | `CODEG_COMPOSER_VERSION` | 2.11.4 | getcomposer.org |
| Playwright | `CODEG_PLAYWRIGHT_VERSION` | 1.66.0 | PyPI |
| PHP | 无 | 由 apt 决定 | 发行版仓库（Debian 13 为 8.4） |

Java 和 PHP 不锁版本：Java 优先用 apt 的 `temurin-17-jdk`，失败再回退 GitHub 下载；
PHP 直接 `apt-get install php-cli` 及常用扩展。实际安装版本会写进
`/opt/codeg/tools/.toolchains.ready`。

`nvm` 自身只在首次安装时按 `CODEG_NVM_VERSION` 下载，升级脚本里的常量不会自动
替换已安装的 `nvm.sh`；需要换 nvm 版本时手工重装 `nvm`。

`pnpm` 用 `corepack enable` 生成 shim，项目里写了 `packageManager` 字段时以项目
声明为准（例如本仓库固定 pnpm 11.9.0），只有在没有声明的目录才会用到全局安装的版本。

### 更新工具链版本

1. 改 `local-server-linux-init-tools.sh` 顶部的版本常量。
2. 提交并推送本仓库。
3. 在服务器上执行 `codeg update-scripts` 拉取新脚本。
4. 只升级受影响的工具，避免重装整套：

```bash
codeg init --tools node --upgrade
codeg init --tools go,rust --upgrade
```

`--upgrade` 会重装到脚本内版本；Python 会先清掉旧解释器目录，缓存和全局包不受影响，
但该解释器里的 pip 包需要补一句 `codeg init --tools browsers` 重装 Playwright。

PHP / Java 走系统包管理，用 apt 升级：

```bash
apt-get update && apt-get install --only-upgrade php-cli php-curl php-mbstring
```

Node 下载失败时脚本会提示换源重试：非交互模式默认用国内镜像（`npmmirror`），
要换成官方源加 `--mirror official`；反过来在国内直连官方源超时就加 `--mirror cn`。
下载失败不会删除已安装的旧版本，`node -v` 仍然是升级前的版本。

### 环境变量

工具链安装后会重写 `/opt/codeg/.env` 中的「工具链环境变量」段（`PATH`、`NVM_DIR`、
`CARGO_HOME` 等）和 `/etc/profile.d/codeg-tools.sh`。段的起止有固定标记，段外内容（token、端口等）不会被改动。

改完需要 `codeg restart` 让服务继承新的 PATH；当前 shell 执行
`source /etc/profile.d/codeg-tools.sh` 生效。

## 国内网络与代理

脚本内置一组 GitHub 反向代理并按序回退。也可以显式指定：

```bash
CODEG_PROXY_MODE=direct                   # 直连
CODEG_PROXY_MODE=gh                       # 用内置代理列表自动选一个可用
CODEG_PROXY=https://ghproxy.net/          # 指定反向代理前缀
CODEG_FORWARD_PROXY=socks5h://127.0.0.1:1080   # HTTP/SOCKS 转发代理
```

不带这些变量时，交互式执行会弹出菜单让你选；`curl | bash` 这类非交互场景默认直连。
`codeg update` 会把当前选择透传给安装脚本，不会重复询问。

工具链脚本另外支持镜像源：`--mirror cn` 使用 npmmirror、rsproxy、goproxy.cn、阿里云 PyPI 等加速。

## 排障

```bash
codeg status                       # 服务状态
journalctl -u codeg-server -n 100  # 最近日志
cat /opt/codeg/data/logs/codeg-server.$(date +%F).log
cat /opt/codeg/tools/.toolchains.ready   # 工具链实际版本
```

常见情况：

- **版本对不上**：`codeg version` 同时显示二进制实际版本和 `.version` 记录；二进制是手工替换的
  就会不一致，执行 `codeg update --force` 重新对齐。
- **服务起不来**：`codeg-server.prev` 是上一版二进制，拷回 `codeg-server` 后 `codeg restart`。
- **端口被占**：`ss -lntp | grep 3080`，改 `/opt/codeg/.env` 的 `CODEG_PORT` 后 `codeg restart`。
- **工具链装了但命令找不到**：确认 `.env` 里 `PATH` 段完整，然后 `codeg restart`；
  `codeg-init-tools` 的某一步失败不会中断其它工具，结尾会列出实际装上的部分。

## 与 Docker 部署的区别

`docker-compose.local.yml` + `Dockerfile.local` 是另一套部署方式：容器内自带 noVNC 桌面，
工具链装到容器用户的 `/home/codeg`，入口是 `codeg init tool`。两套方案互不影响，
但工具链版本表是两份实现，升级时需要同时改 `docker/codeg.local.sh`，否则会出现版本分叉。
