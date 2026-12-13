#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# Codeg Server 工具链安装脚本
# 功能：在 /opt/codeg/tools/ 下安装开发工具链
# 用法：codeg-init-tools [选项]
#       codeg init [选项]                                   （菜单入口，参数透传）
# 选项：
#   --mirror <cn|official>   镜像源偏好，省略且无其它参数时交互询问
#   --tools <列表|all>       要安装的工具，逗号分隔：python,node,bun,rust,go,java,php,uv,browsers
#   --all                    等价于 --tools all
#   --upgrade                已安装的工具也重新安装到当前版本
#   --help                   显示帮助
# 示例：
#   codeg-init-tools --mirror cn --tools python,node
#   codeg-init-tools --all --mirror cn --upgrade
# ============================================================

# ===== 版本号（升级前请确认官方已发布该版本）=====
CODEG_PYTHON_VERSION=3.12.16
CODEG_NODE_VERSION=24.24.0
CODEG_PNPM_VERSION=12.29.0
CODEG_YARN_VERSION=1.22.22
CODEG_NVM_VERSION=v0.42.0
CODEG_GO_VERSION=1.27.5
CODEG_BUN_VERSION=1.4.5
CODEG_UV_VERSION=0.13.15
# Temurin 17 的 release 名，形如 17.0.21.1+2
CODEG_JAVA_VERSION=17.0.21.1+2
# PHP 走 apt 安装，版本由发行版仓库决定（Debian 13 为 8.4），安装后记录真实版本
CODEG_COMPOSER_VERSION=2.11.4
CODEG_PLAYWRIGHT_VERSION=1.66.0

# ===== 路径常量 =====
TOOLS_ROOT=/opt/codeg/tools
ENV_FILE=/opt/codeg/.env
PROFILE_D_FILE=/etc/profile.d/codeg-tools.sh
READY_FILE="$TOOLS_ROOT/.toolchains.ready"

# ===== 运行时变量 =====
# 空表示未通过命令行指定，进入交互询问
MIRROR=""
SELECTED_TOOLS=""
INSTALLED_TOOLS=""
# 1 表示已安装的工具也重装到当前版本
UPGRADE=0
# 可安装工具全集（顺序即安装顺序，browsers 依赖 python）
ALL_TOOLS="uv python node bun rust go java php"

# 统一临时目录：nvm 在下载失败后会引用未赋值的 TMPDIR，
# 配合 set -u 会直接中断脚本，这里先给一个默认值
export TMPDIR="${TMPDIR:-/tmp}"

# ===== 辅助函数 =====

# 打印信息日志
# 参数：$1 - 日志内容
# 返回：无
log_info() {
  echo -e "\033[32m[INFO]\033[0m $1"
}

# 打印警告日志（写 stderr，避免被 $(...) 命令替换误捕获）
# 参数：$1 - 警告内容
# 返回：无
log_warn() {
  echo -e "\033[33m[WARN]\033[0m $1" >&2
}

# 打印错误日志并退出
# 参数：$1 - 错误内容
# 返回：无
log_error() {
  echo -e "\033[31m[ERROR]\033[0m $1" >&2
  exit 1
}

# 检测当前是否以 root 运行，非 root 则退出
# 参数：无
# 返回：无
check_root() {
  if [ "$(id -u)" -ne 0 ]; then
    log_error "必须以 root 用户运行此脚本"
    exit 1
  fi
}

# 检测系统架构并输出工具链需要的架构标识
# 参数：无
# 返回：echo 输出 amd64 或 arm64
detect_arch() {
  case "$(uname -m)" in
    x86_64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    *)
      log_error "不支持的架构：$(uname -m)"
      exit 1
      ;;
  esac
}

# 统一下载函数：--noproxy '*' 避免系统 ALL_PROXY 与代理前缀叠加；
# 默认 HTTP/2，失败自动回退 --http1.1，兼容各类代理
# 参数：透传给 curl 的所有参数
# 返回：curl 的退出码
dl() {
  if curl --noproxy '*' "$@" 2>/dev/null; then
    return 0
  fi
  curl --noproxy '*' --http1.1 "$@" 2>/dev/null
}

# 打印用法
# 参数：无
# 返回：无
print_usage() {
  cat << 'EOF'
用法：codeg-init-tools [选项]

选项：
  --mirror <cn|official>   镜像源偏好；不带任何参数时交互询问
  --tools <列表>           逗号分隔，可选：
                           python,node,bun,rust,go,java,php,uv,browsers
                           写 all 表示除浏览器外的全部工具
  --all                    等价于 --tools all
  --upgrade                已安装的工具也重新安装到脚本内的版本
  -h, --help               显示本帮助

示例：
  codeg-init-tools --mirror cn --tools python,node
  codeg-init-tools --all --mirror cn --upgrade
EOF
}

# 规范化工具列表：逗号/空格分隔统一为空格，all 展开为全集
# 参数：$1 - 用户输入的工具列表
# 返回：echo 输出空格分隔的工具标识；未知项只告警并忽略
normalize_tools() {
  local raw="${1//,/ }"
  local out=""
  local t
  for t in $raw; do
    case "$t" in
      all) out="$out $ALL_TOOLS" ;;
      uv|python|node|bun|rust|go|java|php|browsers) out="$out $t" ;;
      *) log_warn "忽略未知工具：$t" ;;
    esac
  done
  # 去掉前导空格，避免后续按空格切分时出现空项
  echo "${out# }"
}

# 解析命令行参数，设置 MIRROR / SELECTED_TOOLS / UPGRADE
# 参数：$@ - 命令行参数
# 返回：无。--help 时打印用法后退出
parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --mirror)
        shift
        [ $# -gt 0 ] || log_error "--mirror 需要 cn 或 official"
        MIRROR="$1"
        ;;
      --mirror=*) MIRROR="${1#*=}" ;;
      --tools)
        shift
        [ $# -gt 0 ] || log_error "--tools 需要工具列表"
        SELECTED_TOOLS="$(normalize_tools "$1")"
        [ -z "$SELECTED_TOOLS" ] && log_error "--tools 没有可识别的工具：$1"
        ;;
      --tools=*)
        SELECTED_TOOLS="$(normalize_tools "${1#*=}")"
        [ -z "$SELECTED_TOOLS" ] && log_error "--tools 没有可识别的工具：${1#*=}"
        ;;
      --all) SELECTED_TOOLS="$ALL_TOOLS" ;;
      --upgrade) UPGRADE=1 ;;
      -h|--help) print_usage; exit 0 ;;
      *) log_error "未知参数：$1（使用 --help 查看用法）" ;;
    esac
    shift
  done

  case "$MIRROR" in
    ""|cn|official) ;;
    *) log_error "--mirror 只接受 cn 或 official，收到：$MIRROR" ;;
  esac
}

# 判断某个工具能否跳过安装
# 参数：$1 - 用于判定已安装的路径
# 返回：0 可跳过；1 需要安装（--upgrade 时一律返回 1）
skip_installed() {
  [ "$UPGRADE" = "1" ] && return 1
  [ -e "$1" ]
}

# 询问全局镜像源偏好，设置 MIRROR 变量
# 参数：无
# 返回：无。副作用：设置 MIRROR 为 cn 或 official
ask_mirror_preference() {
  echo ""
  echo "请选择镜像源偏好："
  echo "  1) 国内镜像（推荐，下载速度快）"
  echo "  2) 官方源"
  read -r -p "请选择 [1-2]（默认 1）: " choice
  case "${choice:-1}" in
    2) MIRROR="official" ;;
    *) MIRROR="cn" ;;
  esac
  log_info "镜像源：$MIRROR"
}

# 询问要安装哪些工具，设置 SELECTED_TOOLS 变量
# 参数：无
# 返回：无。副作用：设置 SELECTED_TOOLS 为工具标识空格分隔列表
ask_tool_selection() {
  echo ""
  echo "请选择要安装的工具链（多选，空格分隔）："
  echo "  1) Python $CODEG_PYTHON_VERSION（uv 管理，无需编译）"
  echo "  2) nvm + Node.js $CODEG_NODE_VERSION（含 pnpm/yarn）"
  echo "  3) Rust stable + cargo-xwin"
  echo "  4) Bun $CODEG_BUN_VERSION"
  echo "  5) Go $CODEG_GO_VERSION"
  echo "  6) uv $CODEG_UV_VERSION"
  echo "  7) Java OpenJDK 17（apt 安装）"
  echo "  8) PHP（apt 安装，含 composer）"
  echo "  9) 浏览器自动化（playwright + camoufox）"
  echo "  a) 全部安装（不含浏览器）"
  echo "  b) 全部安装（含浏览器）"
  echo "  0) 取消"
  read -r -p "请选择: " choices

  local c
  case "$choices" in
    0) log_info "已取消"; exit 0 ;;
    a) SELECTED_TOOLS="$ALL_TOOLS" ;;
    b) SELECTED_TOOLS="$ALL_TOOLS browsers" ;;
    *)
      SELECTED_TOOLS=""
      for c in $choices; do
        case "$c" in
          1) SELECTED_TOOLS="$SELECTED_TOOLS python" ;;
          2) SELECTED_TOOLS="$SELECTED_TOOLS node" ;;
          3) SELECTED_TOOLS="$SELECTED_TOOLS rust" ;;
          4) SELECTED_TOOLS="$SELECTED_TOOLS bun" ;;
          5) SELECTED_TOOLS="$SELECTED_TOOLS go" ;;
          6) SELECTED_TOOLS="$SELECTED_TOOLS uv" ;;
          7) SELECTED_TOOLS="$SELECTED_TOOLS java" ;;
          8) SELECTED_TOOLS="$SELECTED_TOOLS php" ;;
          9) SELECTED_TOOLS="$SELECTED_TOOLS browsers" ;;
          *) log_warn "忽略无效选择：$c" ;;
        esac
      done
      ;;
  esac

  if [ -z "$SELECTED_TOOLS" ]; then
    log_warn "未选择任何工具，退出"
    exit 0
  fi
  log_info "已选择：$SELECTED_TOOLS"
}

# ===== 安装函数 =====

# GitHub 代理列表（按优先级排列，全部失败则报错）
GITHUB_PROXIES=(
  "https://ghdk.ansss.de/"
  "https://ghproxy.net/"
  "https://github.dpik.top/"
  "https://gh-proxy.com/"
  "https://cdn.gh-proxy.com/"
)

# 尝试从 GitHub 下载文件，先直连，再按优先级尝试各代理，全部失败则报错
# 参数：$1 - GitHub 完整 URL，$2 - 输出文件路径
# 返回：成功返回 0，所有代理都失败返回 1
github_download() {
  local url="$1"
  local output="$2"

  # 先尝试直连（--noproxy '*' 绕开系统 ALL_PROXY）
  if dl -fsSL --connect-timeout 10 --max-time 120 "$url" -o "$output" 2>/dev/null; then
    log_info "下载成功（直连）"
    return 0
  fi

  # 按优先级尝试各 GH 反向代理
  for proxy in "${GITHUB_PROXIES[@]}"; do
    local full_url="${proxy}${url}"
    if dl -fsSL --connect-timeout 10 --max-time 120 "$full_url" -o "$output" 2>/dev/null; then
      log_info "下载成功（via ${proxy}）"
      return 0
    fi
    log_warn "下载失败，尝试下一个源 ..."
  done
  return 1
}

# 安装 uv（Python 包管理器）到 $TOOLS_ROOT/uv
# 参数：无
# 返回：无。副作用：安装 uv/uvx 并追加到 INSTALLED_TOOLS
install_uv() {
  if skip_installed "$TOOLS_ROOT/uv/bin/uv" && [ -x "$TOOLS_ROOT/uv/bin/uv" ]; then
    log_info "uv 已安装，跳过"
    INSTALLED_TOOLS="$INSTALLED_TOOLS uv"
    return
  fi
  log_info "安装 uv $CODEG_UV_VERSION ..."
  local uv_root="$TOOLS_ROOT/uv"
  # --upgrade：先清掉旧解压目录，避免新旧文件混在一起
  [ "$UPGRADE" = "1" ] && rm -rf "$uv_root/bin" "$uv_root"/uv-*-unknown-linux-gnu
  mkdir -p "$uv_root/bin" "$uv_root/cache"

  local arch uv_arch
  arch=$(detect_arch)
  uv_arch="x86_64"
  [ "$arch" = "arm64" ] && uv_arch="aarch64"

  local github_url="https://github.com/astral-sh/uv/releases/download/$CODEG_UV_VERSION/uv-$uv_arch-unknown-linux-gnu.tar.gz"
  local tmp_file
  tmp_file=$(mktemp)

  # 尝试多个代理下载
  if ! github_download "$github_url" "$tmp_file"; then
    rm -f "$tmp_file"
    log_warn "uv 下载失败，所有代理均不可用"
    return 1
  fi

  tar xzf "$tmp_file" -C "$uv_root"
  cp "$uv_root"/uv-$uv_arch-unknown-linux-gnu/* "$uv_root/bin/" 2>/dev/null || true
  rm -f "$tmp_file"

  "$uv_root/bin/uv" --version >/dev/null
  INSTALLED_TOOLS="$INSTALLED_TOOLS uv"
  log_info "uv 安装完成"
}

# 刷新 Python 的脚本软链接（playwright、camoufox 等）
refresh_python_symlinks() {
  local python_root="$TOOLS_ROOT/python"
  # uv 安装的 Python 在 cpython-*/bin/python3.* 下，无 install/ 子目录
  local python_path
  python_path=$(ls "$python_root"/cpython-*/bin/python3.* 2>/dev/null | head -1)
  if [ -z "$python_path" ]; then
    log_warn "未找到 Python 安装目录，跳过脚本链接"
    return 0
  fi

  local bin_dir
  bin_dir=$(dirname "$python_path")

  mkdir -p "$python_root/bin"
  ln -sf "$python_path" "$python_root/bin/python"
  ln -sf "$python_path" "$python_root/bin/python3"
  ln -sf "$bin_dir/pip" "$python_root/bin/pip" 2>/dev/null || true
  ln -sf "$bin_dir/pip3" "$python_root/bin/pip3" 2>/dev/null || true

  # 链接所有 pip 安装的脚本（playwright、camoufox 等）
  local count=0
  for s in "$bin_dir"/*; do
    if [ -f "$s" ] && [ -x "$s" ]; then
      ln -sf "$s" "$python_root/bin/$(basename "$s")" 2>/dev/null || true
      count=$((count + 1))
    fi
  done
  log_info "已链接 $count 个 Python 脚本到 $python_root/bin"
}

# 用 uv 安装预编译 Python（无需编译）
# 参数：无
# 返回：无
install_pyenv_python() {
  if skip_installed "$TOOLS_ROOT/python/bin/python" && [ -x "$TOOLS_ROOT/python/bin/python" ]; then
    log_info "Python 已安装，跳过"
    refresh_python_symlinks
    INSTALLED_TOOLS="$INSTALLED_TOOLS python"
    return
  fi
  log_info "安装 Python $CODEG_PYTHON_VERSION（uv 预编译）..."

  # 确保 uv 可用，不可用时自动安装
  local uv_bin="$TOOLS_ROOT/uv/bin/uv"
  if [ ! -x "$uv_bin" ]; then
    log_info "uv 未安装，先安装 uv ..."
    install_uv
    uv_bin="$TOOLS_ROOT/uv/bin/uv"
  fi

  local python_root="$TOOLS_ROOT/python"
  # --upgrade：删除旧解释器目录，避免多个 cpython-* 并存时软链接指向旧版本
  [ "$UPGRADE" = "1" ] && rm -rf "$python_root"/cpython-* "$python_root/bin"
  mkdir -p "$python_root"

  # 用 uv 下载并安装预编译 Python
  UV_PYTHON_INSTALL_DIR="$python_root" "$uv_bin" python install "$CODEG_PYTHON_VERSION"

  # 查找安装后的 Python 路径（uv 的目录结构含架构信息）
  local python_path
  python_path=$(UV_PYTHON_INSTALL_DIR="$python_root" "$uv_bin" python find "$CODEG_PYTHON_VERSION" 2>/dev/null || true)
  if [ -z "$python_path" ] || [ ! -x "$python_path" ]; then
    # uv python find 失败时，直接按目录结构查找
    python_path=$(ls "$python_root"/cpython-"$CODEG_PYTHON_VERSION"-linux-*gnu/bin/python3.* 2>/dev/null | head -1)
    [ -z "$python_path" ] && { log_warn "未找到 Python 安装目录"; return 1; }
  fi

  refresh_python_symlinks

  # 安装基础包（国内镜像加速 pip）
  if [ "$MIRROR" = "cn" ]; then
    "$python_root/bin/pip" config set global.index-url https://mirrors.aliyun.com/pypi/simple/ 2>/dev/null || true
  fi
  "$python_root/bin/pip" install --upgrade pip setuptools wheel 2>/dev/null || true

  INSTALLED_TOOLS="$INSTALLED_TOOLS python"
  log_info "Python 安装完成"
}

# 安装 nvm 和指定版本 Node.js，附带 pnpm 和 yarn
# 参数：无
# 返回：无。副作用：安装 nvm 到 $TOOLS_ROOT/nvm
install_nvm_node() {
  if skip_installed "$TOOLS_ROOT/nvm/current/bin/node" \
    && [ -x "$TOOLS_ROOT/nvm/current/bin/node" ] && [ -s "$TOOLS_ROOT/nvm/nvm.sh" ]; then
    log_info "nvm + Node.js 已安装，跳过"
    # 仍需 source nvm，后续步骤可能依赖 nvm 环境
    export NVM_DIR="$TOOLS_ROOT/nvm"
    # nvm.sh 未适配 set -u，source 期间临时关闭 nounset
    set +u
    . "$TOOLS_ROOT/nvm/nvm.sh"
    set -u
    INSTALLED_TOOLS="$INSTALLED_TOOLS node"
    return
  fi
  log_info "安装 nvm + Node.js $CODEG_NODE_VERSION ..."
  local nvm_dir="$TOOLS_ROOT/nvm"

  # /root/.nvm 属于其它安装方式，不动它；本脚本始终显式使用 $nvm_dir
  if [ -d /root/.nvm ] && [ ! -L /root/.nvm ]; then
    log_warn "检测到 /root/.nvm（非本脚本管理），保持原样；本次安装使用 $nvm_dir"
  fi

  # 必须先 export NVM_DIR，install.sh 才能识别
  export NVM_DIR="$nvm_dir"
  mkdir -p "$nvm_dir"

  # 国内让 nvm 从 npmmirror 下载 Node
  [ "$MIRROR" = "cn" ] && export NVM_NODEJS_ORG_MIRROR="https://npmmirror.com/mirrors/node"

  # 安装 nvm 本身
  if [ ! -s "$nvm_dir/nvm.sh" ]; then
    local nvm_github_url="https://raw.githubusercontent.com/nvm-sh/nvm/$CODEG_NVM_VERSION/install.sh"
    local tmp_nvm
    tmp_nvm=$(mktemp)

    if [ "$MIRROR" = "cn" ]; then
      # 国内用 github_download 多代理下载 install.sh
      github_download "$nvm_github_url" "$tmp_nvm" || {
        rm -f "$tmp_nvm"
        log_warn "nvm 下载失败，所有代理均不可用"; return 1
      }
    else
      # 官方源直接下载
      dl -fsSL "$nvm_github_url" -o "$tmp_nvm"
    fi

    PROFILE=/dev/null bash "$tmp_nvm"
    rm -f "$tmp_nvm"
  fi

  # nvm.sh 里有未加默认值的变量引用（例如下载失败后的 TMPDIR），
  # 在 set -u 下会中断脚本，因此 source 和 nvm 调用期间关闭 nounset。
  # 不预先删除目标版本目录：下载失败时旧版本仍可继续使用。
  set +u
  . "$nvm_dir/nvm.sh"
  if ! nvm install "$CODEG_NODE_VERSION"; then
    set -u
    log_warn "Node.js $CODEG_NODE_VERSION 下载或安装失败"
    if [ "$MIRROR" = "cn" ]; then
      log_warn "已使用国内镜像仍失败，可换官方源重试：codeg init --tools node --mirror official"
    else
      log_warn "国内网络请改用镜像重试：codeg init --tools node --mirror cn --upgrade"
    fi
    return 1
  fi
  nvm alias default "$CODEG_NODE_VERSION"
  nvm use --silent default

  # 创建 current 软链接指向当前 Node 版本目录
  ln -sfn "$NVM_DIR/versions/node/$(nvm current)" "$nvm_dir/current"
  set -u

  # npm 包管理器
  if [ "$MIRROR" = "cn" ]; then
    npm config set registry https://registry.npmmirror.com
  fi
  npm install -g "pnpm@$CODEG_PNPM_VERSION" "yarn@$CODEG_YARN_VERSION"
  corepack enable || true

  INSTALLED_TOOLS="$INSTALLED_TOOLS node"
  log_info "nvm + Node.js 安装完成"
}

# 安装 Bun JS 运行时到 $TOOLS_ROOT/bun
# 参数：无
# 返回：无。副作用：安装 Bun 并追加到 INSTALLED_TOOLS
# 说明：统一走 GitHub Release 二进制下载（带代理回退），不再依赖 npm 或 NVM_DIR，
#       因此单独安装 Bun 时不需要先装 Node
install_bun() {
  if skip_installed "$TOOLS_ROOT/bun/bin/bun" && [ -x "$TOOLS_ROOT/bun/bin/bun" ]; then
    log_info "Bun 已安装，跳过"
    INSTALLED_TOOLS="$INSTALLED_TOOLS bun"
    return
  fi
  log_info "安装 Bun $CODEG_BUN_VERSION ..."
  local bun_root="$TOOLS_ROOT/bun"
  local bun_arch
  case "$(uname -m)" in
    x86_64) bun_arch="x64" ;;
    aarch64|arm64) bun_arch="aarch64" ;;
    *) log_error "不支持的 Bun 架构：$(uname -m)" ;;
  esac

  local github_url="https://github.com/oven-sh/bun/releases/download/bun-v$CODEG_BUN_VERSION/bun-linux-$bun_arch.zip"
  local tmp_dir
  tmp_dir=$(mktemp -d)
  if ! github_download "$github_url" "$tmp_dir/bun.zip"; then
    rm -rf "$tmp_dir"
    log_warn "Bun 下载失败，所有代理均不可用"
    return 1
  fi

  mkdir -p "$bun_root/bin"
  unzip -o "$tmp_dir/bun.zip" -d "$tmp_dir/extract" >/dev/null
  cp "$tmp_dir/extract/bun-linux-$bun_arch/bun" "$bun_root/bin/"
  chmod +x "$bun_root/bin/bun"
  rm -rf "$tmp_dir"

  "$bun_root/bin/bun" --version >/dev/null
  INSTALLED_TOOLS="$INSTALLED_TOOLS bun"
  log_info "Bun 安装完成"
}

# 安装 Rust stable 和 cargo-xwin
# 参数：无
# 返回：无。副作用：安装 rustup/cargo 到 $TOOLS_ROOT/cargo 和 $TOOLS_ROOT/rustup
install_rust() {
  if skip_installed "$TOOLS_ROOT/cargo/bin/rustc" && [ -x "$TOOLS_ROOT/cargo/bin/rustc" ]; then
    log_info "Rust 已安装，跳过"
    INSTALLED_TOOLS="$INSTALLED_TOOLS rust"
    return
  fi
  log_info "安装 Rust stable + cargo-xwin ..."
  local cargo_home="$TOOLS_ROOT/cargo"
  local rustup_home="$TOOLS_ROOT/rustup"

  export CARGO_HOME="$cargo_home"
  export RUSTUP_HOME="$rustup_home"

  if [ "$MIRROR" = "cn" ]; then
    # 国内镜像通过 rsproxy 加速
    export RUSTUP_DIST_SERVER="https://rsproxy.cn"
    export RUSTUP_UPDATE_ROOT="https://rsproxy.cn/rustup"
  fi

  # --upgrade 且 rustup 已存在时只升级工具链，避免重复跑 rustup-init
  if [ "$UPGRADE" = "1" ] && [ -x "$cargo_home/bin/rustup" ]; then
    . "$cargo_home/env"
    rustup update stable
  elif [ "$MIRROR" = "cn" ]; then
    dl --proto '=https' --tlsv1.2 -sSf https://rsproxy.cn/rustup-init.sh | sh -s -- -y --profile default
  else
    dl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile default
  fi

  . "$cargo_home/env"
  rustup default stable

  # 安装 Windows 交叉编译工具
  rustup target add x86_64-pc-windows-msvc
  if ! command -v cargo-xwin >/dev/null 2>&1; then
    cargo install --locked cargo-xwin
  fi

  INSTALLED_TOOLS="$INSTALLED_TOOLS rust"
  log_info "Rust 安装完成"
}

# 安装 Go 到 $TOOLS_ROOT/go
# 参数：无
# 返回：无。副作用：下载并解压 Go tarball，设置 GOROOT/GOPATH
install_go() {
  if skip_installed "$TOOLS_ROOT/go/bin/go" && [ -x "$TOOLS_ROOT/go/bin/go" ]; then
    log_info "Go 已安装，跳过"
    INSTALLED_TOOLS="$INSTALLED_TOOLS go"
    return
  fi
  log_info "安装 Go $CODEG_GO_VERSION ..."
  local go_root="$TOOLS_ROOT/go"
  local go_arch
  go_arch=$(detect_arch)

  local base_url="https://go.dev/dl"
  [ "$MIRROR" = "cn" ] && base_url="https://golang.google.cn/dl"

  local archive="go$CODEG_GO_VERSION.linux-$go_arch.tar.gz"
  local tmp_dir
  tmp_dir=$(mktemp -d)
  dl -fsSL "$base_url/$archive" -o "$tmp_dir/$archive"

  rm -rf "$go_root"
  mkdir -p "$TOOLS_ROOT" "$TOOLS_ROOT/gopath/bin"
  tar -C "$TOOLS_ROOT" -xzf "$tmp_dir/$archive"
  rm -rf "$tmp_dir"

  "$go_root/bin/go" version >/dev/null

  # 国内镜像设置 GOPROXY
  if [ "$MIRROR" = "cn" ]; then
    "$go_root/bin/go" env -w GOPROXY=https://goproxy.cn,direct
  fi

  INSTALLED_TOOLS="$INSTALLED_TOOLS go"
  log_info "Go 安装完成"
}

# 安装 Java OpenJDK 17 到 $TOOLS_ROOT/java
# 参数：无
# 返回：成功返回 0，失败返回 1
install_java() {
  if skip_installed "$TOOLS_ROOT/java/bin/java" && [ -x "$TOOLS_ROOT/java/bin/java" ]; then
    log_info "Java 已安装，跳过"
    INSTALLED_TOOLS="$INSTALLED_TOOLS java"
    return 0
  fi
  log_info "安装 Java OpenJDK 17 ..."

  # 方式 1：尝试直接 apt 安装 temurin-17-jdk
  if apt-cache show temurin-17-jdk >/dev/null 2>&1; then
    apt-get install -y --no-install-recommends temurin-17-jdk && { setup_java_links; return 0; }
  fi

  # 方式 2：添加 Adoptium 仓库
  local gpg_key="/usr/share/keyrings/adoptium.gpg"
  if [ ! -f "$gpg_key" ]; then
    if dl -fsSL "https://packages.adoptium.net/artifactory/api/gpg/key/public" 2>/dev/null \
      | gpg --dearmor --yes -o "$gpg_key" 2>/dev/null; then
      # GPG 密钥下载成功，添加仓库
      printf 'Types: deb\nURIs: https://packages.adoptium.net/artifactory/deb\nSuites: %s\nComponents: main\nArchitectures: %s\nSigned-By: %s\n' \
        "$(. /etc/os-release && echo "$VERSION_CODENAME")" \
        "$(dpkg --print-architecture)" \
        "$gpg_key" \
        > /etc/apt/sources.list.d/adoptium.sources
      apt-get update -qq
      apt-get install -y --no-install-recommends temurin-17-jdk && { setup_java_links; return 0; }
    fi
  fi

  # 方式 3：从 GitHub 下载 .tar.gz（多代理）
  log_info "从 GitHub 下载 JDK 17 ..."
  local java_arch
  case "$(uname -m)" in
    x86_64) java_arch="x64" ;;
    aarch64|arm64) java_arch="aarch64" ;;
    *) log_warn "不支持的架构"; return 1 ;;
  esac
  local jdk_file="OpenJDK17U-jdk_${java_arch}_linux_hotspot_${CODEG_JAVA_VERSION//+/_}.tar.gz"
  # release tag 里的 + 需要编码成 %2B，否则会被当成路径分隔
  local jdk_url="https://github.com/adoptium/temurin17-binaries/releases/download/jdk-${CODEG_JAVA_VERSION//+/%2B}/$jdk_file"
  local tmp_dir
  tmp_dir=$(mktemp -d)
  if github_download "$jdk_url" "$tmp_dir/$jdk_file"; then
    rm -rf "$TOOLS_ROOT/java"
    mkdir -p "$TOOLS_ROOT/java"
    tar -C "$TOOLS_ROOT/java" --strip-components=1 -xzf "$tmp_dir/$jdk_file"
    rm -rf "$tmp_dir"
    setup_java_links
    return 0
  fi
  rm -rf "$tmp_dir"

  # 方式 4：兜底 default-jdk（可能是 JDK 21）
  log_warn "JDK 17 下载失败，回退到系统默认 JDK"
  apt-get install -y --no-install-recommends default-jdk && { setup_java_links; return 0; }
  log_warn "Java 安装失败"
  return 1
}

# 设置 Java 软链接到统一路径
# 参数：无
# 返回：无
setup_java_links() {
  local java_home
  java_home=$(dirname "$(dirname "$(readlink -f "$(which java 2>/dev/null)")")" 2>/dev/null || true)
  if [ -z "$java_home" ] || [ ! -d "$java_home" ]; then
    java_home=$(ls -d /usr/lib/jvm/java-*-openjdk-* /usr/lib/jvm/temurin-17-* /usr/lib/jvm/default-java 2>/dev/null | head -1 || true)
    [ -z "$java_home" ] && { log_warn "未找到 Java 安装路径"; return 1; }
  fi
  mkdir -p "$TOOLS_ROOT/java/bin"
  ln -sf "$java_home/bin/java" "$TOOLS_ROOT/java/bin/java"
  ln -sf "$java_home/bin/javac" "$TOOLS_ROOT/java/bin/javac"

  "$TOOLS_ROOT/java/bin/java" -version 2>&1 | head -1
  INSTALLED_TOOLS="$INSTALLED_TOOLS java"
  log_info "Java 安装完成"
}

# 用 apt 安装 PHP 和常用扩展
# 参数：无
# 返回：成功返回 0，失败返回 1
install_php() {
  if skip_installed "$TOOLS_ROOT/php/bin/php" && [ -x "$TOOLS_ROOT/php/bin/php" ]; then
    log_info "PHP 已安装，跳过"
    INSTALLED_TOOLS="$INSTALLED_TOOLS php"
    return
  fi
  log_info "安装 PHP（apt）..."

  # 走发行版仓库，版本由系统决定（Debian 13 为 PHP 8.4），不做版本锁定
  apt-get install -y --no-install-recommends \
    php-cli php-curl php-mbstring php-xml php-zip php-sqlite3 php-mysql \
    php-gd php-intl php-soap php-bcmath php-opcache php-sockets \
    2>/dev/null || {
    log_warn "PHP apt 安装失败"
    return 1
  }

  # 链接到统一路径
  mkdir -p "$TOOLS_ROOT/php/bin"
  ln -sf "$(which php)" "$TOOLS_ROOT/php/bin/php"

  # 安装 composer
  local composer_url="https://getcomposer.org/download/$CODEG_COMPOSER_VERSION/composer.phar"
  dl -fsSL "$composer_url" -o "$TOOLS_ROOT/php/bin/composer" 2>/dev/null || true
  chmod +x "$TOOLS_ROOT/php/bin/composer" 2>/dev/null || true
  INSTALLED_TOOLS="$INSTALLED_TOOLS php"
  log_info "PHP 安装完成"
}

# 安装浏览器自动化工具（playwright chromium + camoufox）
# 依赖：需要先安装 Python
# 参数：无
# 返回：无。副作用：通过 pip 装 playwright/camoufox，通过 playwright CLI 装 chromium
install_browsers() {
  if skip_installed "$TOOLS_ROOT/python/bin/python" \
    && "$TOOLS_ROOT/python/bin/python" -c "import playwright; import camoufox" 2>/dev/null; then
    log_info "浏览器自动化已安装，跳过"
    INSTALLED_TOOLS="$INSTALLED_TOOLS browsers"
    return
  fi
  log_info "安装浏览器自动化工具 ..."

  local python_bin="$TOOLS_ROOT/python/bin/python"
  # 单独安装 browsers 时自动补装 Python，避免非交互模式直接失败
  if [ ! -x "$python_bin" ]; then
    log_info "Python 未安装，先安装 Python ..."
    install_pyenv_python || { log_warn "Python 安装失败，无法继续安装浏览器"; return 1; }
  fi

  local browsers_dir="$TOOLS_ROOT/browsers"
  mkdir -p "$browsers_dir"

  # 设置统一浏览器缓存路径，Python 和 Node.js 的 Playwright 共享
  export PLAYWRIGHT_BROWSERS_PATH="$browsers_dir"

  # --upgrade 时允许 pip 升级到脚本内锁定的版本
  local pip_upgrade=""
  [ "$UPGRADE" = "1" ] && pip_upgrade="--upgrade"

  # uv 管理的 Python 需要 --break-system-packages 才能写入 site-packages
  "$python_bin" -m pip install --break-system-packages $pip_upgrade \
    "playwright==$CODEG_PLAYWRIGHT_VERSION" camoufox
  "$python_bin" -m playwright install chromium
  "$python_bin" -m camoufox fetch --browser-dir "$browsers_dir"

  INSTALLED_TOOLS="$INSTALLED_TOOLS browsers"
  log_info "浏览器自动化工具安装完成"
}

# ===== 环境变量更新函数 =====

# 检查某个工具是否已安装
# 参数：$1 - 工具标识
# 返回：已安装返回 0，未安装返回 1
has_tool() {
  echo "$INSTALLED_TOOLS" | grep -qw "$1"
}

# 按磁盘实际安装情况探测工具列表
# 参数：无
# 返回：echo 输出空格分隔的工具标识
# 说明：只装单个工具时，如果按本次运行的选择重建 PATH，
#       会把其它已装工具的路径从 .env 里抹掉，因此以磁盘为准
detect_installed_tools() {
  local out=""
  [ -x "$TOOLS_ROOT/uv/bin/uv" ] && out="$out uv"
  [ -x "$TOOLS_ROOT/python/bin/python" ] && out="$out python"
  [ -x "$TOOLS_ROOT/nvm/current/bin/node" ] && out="$out node"
  [ -x "$TOOLS_ROOT/bun/bin/bun" ] && out="$out bun"
  [ -x "$TOOLS_ROOT/cargo/bin/rustc" ] && out="$out rust"
  [ -x "$TOOLS_ROOT/go/bin/go" ] && out="$out go"
  [ -x "$TOOLS_ROOT/java/bin/java" ] && out="$out java"
  [ -x "$TOOLS_ROOT/php/bin/php" ] && out="$out php"
  [ -d "$TOOLS_ROOT/browsers" ] && out="$out browsers"
  echo "${out# }"
}

# 获取已安装工具对应的 bin 目录列表，用于构建 PATH
# 参数：无
# 返回：echo 输出 PATH 增量部分（不含系统 PATH）
build_tool_path() {
  local paths=""
  has_tool uv && paths="$paths$TOOLS_ROOT/uv/bin:"
  has_tool python && paths="$paths$TOOLS_ROOT/python/bin:"
  has_tool node && paths="$paths$TOOLS_ROOT/nvm/current/bin:"
  has_tool bun && paths="$paths$TOOLS_ROOT/bun/bin:"
  has_tool rust && paths="$paths$TOOLS_ROOT/cargo/bin:"
  has_tool go && paths="$paths$TOOLS_ROOT/go/bin:$TOOLS_ROOT/gopath/bin:"
  has_tool java && paths="$paths$TOOLS_ROOT/java/bin:"
  has_tool php && paths="$paths$TOOLS_ROOT/php/bin:"
  echo "$paths"
}

# 重建 /opt/codeg/.env 中的工具链环境变量段
# 参数：无
# 返回：无。副作用：更新 ENV_FILE 的 PATH 和工具环境变量
rebuild_env_paths() {
  log_info "更新 $ENV_FILE ..."

  local tool_path
  tool_path=$(build_tool_path)
  local full_path="${tool_path}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

  # 构建工具链环境变量段
  local tool_env=""
  tool_env="${tool_env}PATH=${full_path}"$'\n'
  has_tool uv && tool_env="${tool_env}UV_INSTALL_DIR=$TOOLS_ROOT/uv/bin"$'\n'"UV_CACHE_DIR=$TOOLS_ROOT/uv/cache"$'\n'
  has_tool python && tool_env="${tool_env}PYTHON_ROOT=$TOOLS_ROOT/python"$'\n'
  has_tool node && tool_env="${tool_env}NVM_DIR=$TOOLS_ROOT/nvm"$'\n'"NVM_SYMLINK_CURRENT=true"$'\n'
  has_tool bun && tool_env="${tool_env}BUN_INSTALL=$TOOLS_ROOT/bun"$'\n'
  has_tool rust && tool_env="${tool_env}CARGO_HOME=$TOOLS_ROOT/cargo"$'\n'"RUSTUP_HOME=$TOOLS_ROOT/rustup"$'\n'
  has_tool go && tool_env="${tool_env}GOROOT=$TOOLS_ROOT/go"$'\n'"GOPATH=$TOOLS_ROOT/gopath"$'\n'
  has_tool java && tool_env="${tool_env}JAVA_HOME=$TOOLS_ROOT/java"$'\n'
  has_tool php && tool_env="${tool_env}PHP_HOME=$TOOLS_ROOT/php"$'\n'
  has_tool browsers && tool_env="${tool_env}PLAYWRIGHT_BROWSERS_PATH=$TOOLS_ROOT/browsers"$'\n'

  # 如果 .env 不存在，创建空文件
  touch "$ENV_FILE"

  # 删除旧的工具链段（标记之间），追加新内容
  local before_marker
  if grep -q "# ===== 工具链环境变量" "$ENV_FILE"; then
    before_marker=$(sed '/# ===== 工具链环境变量/,$d' "$ENV_FILE" || true)
  else
    before_marker=$(cat "$ENV_FILE")
    [ -n "$before_marker" ] && before_marker="${before_marker}"$'\n'
  fi

  # 重建 .env：原有变量 + 工具链段
  printf '%s\n' "$before_marker" > "$ENV_FILE"
  echo "# ===== 工具链环境变量（由 codeg-init-tools 自动管理，请勿手动编辑）=====" >> "$ENV_FILE"
  printf '%s' "$tool_env" >> "$ENV_FILE"
  echo "# ===== 工具链环境变量结束 =====" >> "$ENV_FILE"
}

# 写 /etc/profile.d/codeg-tools.sh，让登录 shell 也能使用工具链
# 参数：无
# 返回：无。副作用：创建或覆盖 PROFILE_D_FILE
update_profile_d() {
  log_info "更新 $PROFILE_D_FILE ..."

  local tool_path
  tool_path=$(build_tool_path)
  local full_path="${tool_path}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

  # 写入 PATH 和各工具环境变量
  {
    echo "# 由 codeg-init-tools 自动生成，请勿手动编辑"
    echo "export PATH=\"$full_path\""
    has_tool uv && echo "export UV_INSTALL_DIR=\"$TOOLS_ROOT/uv/bin\"" && echo "export UV_CACHE_DIR=\"$TOOLS_ROOT/uv/cache\""
    has_tool python && echo "export PYTHON_ROOT=\"$TOOLS_ROOT/python\""
    has_tool node && echo "export NVM_DIR=\"$TOOLS_ROOT/nvm\"" && echo "export NVM_SYMLINK_CURRENT=true"
    has_tool bun && echo "export BUN_INSTALL=\"$TOOLS_ROOT/bun\""
    has_tool rust && echo "export CARGO_HOME=\"$TOOLS_ROOT/cargo\"" && echo "export RUSTUP_HOME=\"$TOOLS_ROOT/rustup\""
    has_tool go && echo "export GOROOT=\"$TOOLS_ROOT/go\"" && echo "export GOPATH=\"$TOOLS_ROOT/gopath\""
    has_tool java && echo "export JAVA_HOME=\"$TOOLS_ROOT/java\""
    has_tool php && echo "export PHP_HOME=\"$TOOLS_ROOT/php\""
    has_tool browsers && echo "export PLAYWRIGHT_BROWSERS_PATH=\"$TOOLS_ROOT/browsers\""
  } > "$PROFILE_D_FILE"

  chmod +x "$PROFILE_D_FILE"
}

# 写工具链就绪标记文件，记录已安装工具和版本
# 参数：无
# 返回：无。副作用：创建 READY_FILE
# 说明：锁版本的工具有固定常量；PHP/Java 走 apt，记录实际安装到的版本
write_ready_file() {
  local php_ver java_ver
  php_ver=$("$TOOLS_ROOT/php/bin/php" -r 'echo PHP_VERSION;' 2>/dev/null || true)
  java_ver=$("$TOOLS_ROOT/java/bin/java" -version 2>&1 | sed -n 's/.*version "\([^"]*\)".*/\1/p' | head -1 || true)

  {
    echo "installed=$INSTALLED_TOOLS"
    echo "python=$CODEG_PYTHON_VERSION"
    echo "node=$CODEG_NODE_VERSION"
    echo "pnpm=$CODEG_PNPM_VERSION"
    echo "yarn=$CODEG_YARN_VERSION"
    echo "nvm=$CODEG_NVM_VERSION"
    echo "go=$CODEG_GO_VERSION"
    echo "bun=$CODEG_BUN_VERSION"
    echo "uv=$CODEG_UV_VERSION"
    echo "java=${java_ver:-未知}"
    echo "php=${php_ver:-未安装}"
    echo "composer=$CODEG_COMPOSER_VERSION"
    echo "playwright=$CODEG_PLAYWRIGHT_VERSION"
    echo "mirror=$MIRROR"
    echo "updated_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$READY_FILE"

  log_info "工具链就绪标记写入 $READY_FILE"
}

# ===== 主函数 =====

# 脚本主入口：解析参数 -> 询问用户（未指定时）-> 安装工具 -> 更新环境变量
# 参数：$@ - 命令行参数（--mirror / --tools / --all / --upgrade / --help）
# 返回：无
main() {
  check_root
  parse_args "$@"

  # 未指定的维度才进入交互；指定了工具列表即按非交互执行
  if [ -z "$MIRROR" ]; then
    if [ -n "$SELECTED_TOOLS" ]; then
      # 与交互模式默认项一致：非交互场景默认走国内镜像，
      # 需要官方源时显式指定 --mirror official
      MIRROR="cn"
    else
      ask_mirror_preference
    fi
  fi
  if [ -z "$SELECTED_TOOLS" ]; then
    ask_tool_selection
  fi
  log_info "镜像源：$MIRROR"
  log_info "已选择：$SELECTED_TOOLS"

  mkdir -p "$TOOLS_ROOT"

  # 按选择安装工具（失败跳过，不影响后续工具）
  for tool in $SELECTED_TOOLS; do
    case "$tool" in
      uv) install_uv || log_warn "uv 安装失败，跳过" ;;
      python) install_pyenv_python || log_warn "Python 安装失败，跳过" ;;
      node) install_nvm_node || log_warn "nvm 安装失败，跳过" ;;
      bun) install_bun || log_warn "Bun 安装失败，跳过" ;;
      rust) install_rust || log_warn "Rust 安装失败，跳过" ;;
      go) install_go || log_warn "Go 安装失败，跳过" ;;
      java) install_java || log_warn "Java 安装失败，跳过" ;;
      php) install_php || log_warn "PHP 安装失败，跳过" ;;
      browsers) install_browsers || log_warn "浏览器安装失败，跳过" ;;
    esac
  done

  # 刷新 Python 脚本链接（浏览器安装后可能新增 playwright/camoufox）
  if [ -x "$TOOLS_ROOT/python/bin/python" ] || ls "$TOOLS_ROOT"/python/cpython-*/bin/python3.* >/dev/null 2>&1; then
    refresh_python_symlinks
  fi

  # 以磁盘实际安装情况重建工具列表：只装单个工具时，
  # 不能把其它已装工具的 PATH 从 .env 里去掉
  INSTALLED_TOOLS="$(detect_installed_tools)"

  # 更新环境变量配置
  rebuild_env_paths
  update_profile_d
  write_ready_file

  echo ""
  log_info "工具链安装完成！"
  echo "  已安装：$INSTALLED_TOOLS"
  echo ""
  echo "  ──────────────────────────────────────"
  echo "  立即让当前 shell 使用工具链："
  echo "    source /etc/profile.d/codeg-tools.sh"
  echo ""
  echo "  让 codeg-server 继承新 PATH："
  echo "    codeg restart"
  echo ""
  echo "  验证安装："
  echo "    python --version"
  echo "    node --version"
  echo "    npm --version"
  echo "    go version"
  echo "    cargo --version"
  echo "    java -version"
  echo "    php -v"
  echo "  ──────────────────────────────────────"
}

main "$@"
