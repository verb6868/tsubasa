#!/usr/bin/env bash
# ==============================================================================
# Yamabiko / Tsubasa 自建节点一键部署脚本 (预编译 Releases 二进制版)
#
# 用法示例:
#   bash install.sh                                  # 默认一键安装 (纯 UDP + 端口跳跃)
#   bash install.sh --release-tag v1.3.0-rc25-quic.2 # 指定下载某个 Release 版本
#   bash install.sh --name 香港节点                   # 指定客户端显示备注名
#   bash install.sh --domain vpn.example.com         # 开启 UDP + TCP/TLS 双栈自动回落
#   bash install.sh --port 25300 --hop 25000-25999   # 自定义端口与跳跃段
#   bash install.sh --hop-size 2000                  # 自动扫描 2000 个空闲 UDP 端口
#   bash install.sh --obfs-prefix tls                # 改用 TLS 记录头形态
#   bash install.sh --no-hop                         # 关闭端口跳跃
#   bash install.sh --upgrade                        # 无损升级二进制 (保留密钥与配置)
#   bash install.sh --show-link                      # 重新打印 tsubasa:// 分享链接
#   bash install.sh --status                         # 查看运行状态、网卡与跳跃计数
#   bash install.sh --uninstall                      # 完整卸载节点服务与配置
# ==============================================================================

set -euo pipefail

# ---------- 默认参数 ----------
RELEASE_REPO="verb6868/tsubasa"
RELEASE_TAG=""          # 空 = latest，非空 = 指定 tag
CLIENT_DOWNLOAD_URL="https://github.com/wwx0wwx/tsubasa/releases/latest/download/YamabikoGo-rc2.5-p1-windows-amd64.zip"

BIN_PATH="/usr/local/bin/tsubasa-tun"
CONF_DIR="/etc/tsubasa"
ENV_FILE="${CONF_DIR}/tun.env"
HOP_NFT_FILE="${CONF_DIR}/porthop.nft"
TUN_SERVICE="/etc/systemd/system/tsubasa-tun.service"
HOP_SERVICE="/etc/systemd/system/tsubasa-porthop.service"
SYSCTL_FILE="/etc/sysctl.d/99-tsubasa.conf"
CERTBOT_HOOK="/etc/letsencrypt/renewal-hooks/deploy/restart-tsubasa.sh"

ACTION="install"
PORT="15300"
TCP_PORT=""
HOP_RANGE=""            # 空 = 安装时自动扫描本机空闲 UDP 端口段
HOP_SIZE="1000"         # 自动选段时的端口数量
OBFS_PREFIX="quic"      # quic|tls|none，仅影响服务端出向包外形
OBFS_PREFIX_SET="0"     # 标记用户是否显式传入 --obfs-prefix
ENABLE_HOP="1"
TUN_ADDR="10.9.0.1/24"
DOMAIN=""
CERT_PATH=""
KEY_PATH=""
CUSTOM_PSK=""
RESET_PSK="0"
NODE_NAME=""
WAN_IF=""
PREBUILT_BIN=""

DOWNLOAD_TMP_DIR=""

# ---------- 终端输出辅助 ----------
if [[ -t 1 ]]; then
    C_BLUE='\033[1;34m'
    C_GREEN='\033[1;32m'
    C_YELLOW='\033[1;33m'
    C_RED='\033[1;31m'
    C_CYAN='\033[1;36m'
    C_BOLD='\033[1m'
    C_RESET='\033[0m'
else
    C_BLUE='' C_GREEN='' C_YELLOW='' C_RED='' C_CYAN='' C_BOLD='' C_RESET=''
fi

info() { printf "${C_BLUE}[INFO]${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}[ OK ]${C_RESET} %s\n" "$*"; }
warn() { printf "${C_YELLOW}[WARN]${C_RESET} %s\n" "$*"; }
err()  { printf "${C_RED}[ERR ]${C_RESET} %s\n" "$*" >&2; }
die()  { err "$*"; exit 1; }

cleanup() {
    if [[ -n "${DOWNLOAD_TMP_DIR}" && -d "${DOWNLOAD_TMP_DIR}" ]]; then
        rm -rf "${DOWNLOAD_TMP_DIR}" 2>/dev/null || true
    fi
}
trap cleanup EXIT

usage() {
    cat <<'EOF'
Yamabiko / Tsubasa 自建节点一键部署脚本 (预编译 Releases 二进制版)

用法:
  bash install.sh [选项]

安装 / 配置选项:
  --port <端口>            主监听 UDP 端口 (默认: 15300)
  --tcp-port <端口>        TCP/TLS 回落监听端口 (默认与 --port 相同)
  --hop <起始-结束>        手动指定 UDP 端口跳跃范围 (默认: 自动扫描空闲端口段)
  --hop-size <数量>        自动扫描跳跃段时的端口数量 (默认: 1000)
  --obfs-prefix <模式>     服务端出向 obfs 前缀: quic|tls|none (默认: quic)
  --no-hop                 禁用 UDP 端口跳跃
  --domain <域名>          通过 Certbot 自动签发证书并开启 TCP/TLS 回落
  --cert <路径>            复用已有 TLS 证书链 (需配合 --key)
  --key <路径>             复用已有 TLS 私钥 (需配合 --cert)
  --psk <密钥>             指定连接密钥 (默认自动生成 32 位强密钥；重装默认沿用旧密钥)
  --reset-psk              重装时强制重新生成连接密钥
  --name <备注名>          分享链接 #后的节点名称 (默认自动检测地区/主机名)
  --tun-addr <CIDR>        服务端 TUN 网段 (默认: 10.9.0.1/24)
  --wan-if <网卡名>        手动指定公网出口网卡 (默认自动识别默认路由网卡)
  --release-tag <tag>      指定 Release 版本 tag (默认: latest)
  --binary <路径>          直接使用本地已有二进制文件 (跳过下载)

运维动作:
  --upgrade                无损升级服务端二进制并平滑重启 (保留原配置与密钥)
  --show-link              打印当前节点的 tsubasa:// 导入链接
  --status                 查看服务状态、虚拟网卡、端口跳跃计数与近期日志
  --uninstall              完整卸载 tsubasa-tun、端口跳跃服务与配置文件
  -h, --help               显示本帮助信息
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --port)        [[ $# -ge 2 ]] || die "--port 需要参数"; PORT="$2"; shift 2 ;;
            --tcp-port)    [[ $# -ge 2 ]] || die "--tcp-port 需要参数"; TCP_PORT="$2"; shift 2 ;;
            --hop)         [[ $# -ge 2 ]] || die "--hop 需要参数"; HOP_RANGE="$2"; ENABLE_HOP="1"; shift 2 ;;
            --hop-size)    [[ $# -ge 2 ]] || die "--hop-size 需要参数"; HOP_SIZE="$2"; shift 2 ;;
            --obfs-prefix) [[ $# -ge 2 ]] || die "--obfs-prefix 需要参数"; OBFS_PREFIX="$2"; OBFS_PREFIX_SET="1"; shift 2 ;;
            --no-hop)      ENABLE_HOP="0"; shift ;;
            --domain)      [[ $# -ge 2 ]] || die "--domain 需要参数"; DOMAIN="$2"; shift 2 ;;
            --cert)        [[ $# -ge 2 ]] || die "--cert 需要参数"; CERT_PATH="$2"; shift 2 ;;
            --key)         [[ $# -ge 2 ]] || die "--key 需要参数"; KEY_PATH="$2"; shift 2 ;;
            --psk)         [[ $# -ge 2 ]] || die "--psk 需要参数"; CUSTOM_PSK="$2"; shift 2 ;;
            --reset-psk)   RESET_PSK="1"; shift ;;
            --name)        [[ $# -ge 2 ]] || die "--name 需要参数"; NODE_NAME="$2"; shift 2 ;;
            --tun-addr)    [[ $# -ge 2 ]] || die "--tun-addr 需要参数"; TUN_ADDR="$2"; shift 2 ;;
            --wan-if)      [[ $# -ge 2 ]] || die "--wan-if 需要参数"; WAN_IF="$2"; shift 2 ;;
            --release-tag) [[ $# -ge 2 ]] || die "--release-tag 需要参数"; RELEASE_TAG="$2"; shift 2 ;;
            --binary)      [[ $# -ge 2 ]] || die "--binary 需要参数"; PREBUILT_BIN="$2"; shift 2 ;;
            --upgrade)     ACTION="upgrade"; shift ;;
            --show-link)   ACTION="show-link"; shift ;;
            --status)      ACTION="status"; shift ;;
            --uninstall)   ACTION="uninstall"; shift ;;
            -h|--help)     usage; exit 0 ;;
            *)             die "未知参数: $1 (使用 --help 查看帮助)" ;;
        esac
    done
}

# ---------- 基础检查与工具函数 ----------
require_root() {
    [[ "${EUID}" -eq 0 ]] || die "请使用 root 权限运行本脚本 (例如: sudo bash $0)"
}

require_linux_systemd() {
    [[ "$(uname -s)" == "Linux" ]] || die "本脚本仅支持 Linux 服务器"
    command -v systemctl >/dev/null 2>&1 || die "未检测到 systemd，当前系统暂不支持自动托管服务"
    [[ -c /dev/net/tun ]] || die "未检测到 /dev/net/tun 设备，请在 VPS 面板中开启 TUN/TAP 支持"
}

validate_port() {
    local p="$1"
    [[ "${p}" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

validate_inputs() {
    validate_port "${PORT}" || die "无效监听端口: ${PORT}"
    if [[ -n "${TCP_PORT}" ]]; then
        validate_port "${TCP_PORT}" || die "无效 TCP 端口: ${TCP_PORT}"
    else
        TCP_PORT="${PORT}"
    fi
    if [[ "${ENABLE_HOP}" == "1" ]]; then
        if [[ -n "${HOP_RANGE}" ]]; then
            [[ "${HOP_RANGE}" =~ ^([0-9]+)-([0-9]+)$ ]] || die "无效端口跳跃区间: ${HOP_RANGE} (格式示例: 15000-15999)"
            local lo="${BASH_REMATCH[1]}" hi="${BASH_REMATCH[2]}"
            (( lo >= 1 && hi <= 65535 && lo < hi )) || die "无效端口跳跃范围: ${HOP_RANGE}"
        fi
        [[ "${HOP_SIZE}" =~ ^[0-9]+$ ]] && (( HOP_SIZE >= 1 && HOP_SIZE <= 60000 )) \
            || die "无效 --hop-size: ${HOP_SIZE} (范围 1-60000)"
    fi
    case "${OBFS_PREFIX}" in
        none|tls|quic) ;;
        *) die "无效 --obfs-prefix: ${OBFS_PREFIX} (可选 none|tls|quic)" ;;
    esac
    if [[ -n "${CERT_PATH}" || -n "${KEY_PATH}" ]]; then
        [[ -n "${CERT_PATH}" && -n "${KEY_PATH}" ]] || die "--cert 与 --key 必须同时提供"
        [[ -f "${CERT_PATH}" ]] || die "证书文件不存在: ${CERT_PATH}"
        [[ -f "${KEY_PATH}" ]] || die "私钥文件不存在: ${KEY_PATH}"
    fi
    if [[ -n "${PREBUILT_BIN}" ]]; then
        [[ -f "${PREBUILT_BIN}" ]] || die "预编译二进制不存在: ${PREBUILT_BIN}"
    fi
}

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)   echo "amd64" ;;
        aarch64|arm64)  echo "arm64" ;;
        *)              die "暂不支持的 CPU 架构: $(uname -m)" ;;
    esac
}

detect_wan_if() {
    if [[ -n "${WAN_IF}" ]]; then
        ip link show dev "${WAN_IF}" >/dev/null 2>&1 || die "指定网卡不存在: ${WAN_IF}"
        return
    fi
    WAN_IF="$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
    if [[ -z "${WAN_IF}" ]]; then
        WAN_IF="$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
    fi
    [[ -n "${WAN_IF}" ]] || die "无法自动识别公网出口网卡，请通过 --wan-if 手动指定"
}

detect_public_ip() {
    local ip="" url
    for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://ip.sb" "https://ipv4.icanhazip.com"; do
        ip="$(curl -4 -fsS --connect-timeout 3 --max-time 4 "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
        if [[ "${ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "${ip}"
            return
        fi
    done
    if [[ -n "${WAN_IF}" ]]; then
        ip="$(ip -4 -o addr show dev "${WAN_IF}" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)"
    fi
    echo "${ip:-<YOUR_VPS_IP>}"
}

detect_default_node_name() {
    local cc=""
    cc="$(curl -4 -fsS --connect-timeout 2 --max-time 3 "https://ipinfo.io/country" 2>/dev/null | tr -dc 'A-Za-z' || true)"
    if [[ -n "${cc}" && "${#cc}" -eq 2 ]]; then
        echo "${cc}-Yamabiko"
        return
    fi
    local host
    host="$(hostname -s 2>/dev/null | tr -dc 'A-Za-z0-9._-' || true)"
    echo "${host:-Yamabiko-Node}"
}

sanitize_name() {
    printf '%s' "$1" | tr '[:space:]' '-' | tr -d '#?&/'
}

read_env_var() {
    local key="$1"
    [[ -f "${ENV_FILE}" ]] || return 0
    grep -E "^${key}=" "${ENV_FILE}" 2>/dev/null | head -n1 | cut -d= -f2- || true
}

get_ram_mb() {
    awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 1024
}

# ---------- 1. 检查并按需安装基础依赖 ----------
install_deps() {
    local need_certbot="${1:-0}"
    local missing_pkgs=()

    command -v curl    >/dev/null 2>&1 || missing_pkgs+=(curl)
    command -v nft     >/dev/null 2>&1 || missing_pkgs+=(nftables)
    if ! command -v ip >/dev/null 2>&1 || ! command -v ss >/dev/null 2>&1; then
        missing_pkgs+=(iproute2)
    fi
    command -v python3 >/dev/null 2>&1 || missing_pkgs+=(python3)
    command -v openssl >/dev/null 2>&1 || missing_pkgs+=(openssl)
    if [[ ! -f /etc/ssl/certs/ca-certificates.crt && ! -f /etc/pki/tls/certs/ca-bundle.crt ]]; then
        missing_pkgs+=(ca-certificates)
    fi
    if [[ "${need_certbot}" == "1" ]] && ! command -v certbot >/dev/null 2>&1; then
        missing_pkgs+=(certbot)
    fi

    if [[ "${#missing_pkgs[@]}" -eq 0 ]]; then
        ok "基础依赖均已就绪，跳过安装"
    else
        info "检测到缺失依赖: ${missing_pkgs[*]}，开始安装..."
        if command -v apt-get >/dev/null 2>&1; then
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -qq
            apt-get install -y -qq --no-install-recommends "${missing_pkgs[@]}" >/dev/null
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y -q "${missing_pkgs[@]}" >/dev/null
        elif command -v yum >/dev/null 2>&1; then
            yum install -y -q "${missing_pkgs[@]}" >/dev/null
        else
            die "未识别包管理器 (非 apt/dnf/yum)，请手动安装: ${missing_pkgs[*]}"
        fi
        ok "缺失依赖安装完成"
    fi

    local req_cmds=(curl nft ip ss python3 openssl)
    [[ "${need_certbot}" == "1" ]] && req_cmds+=(certbot)
    local cmd
    for cmd in "${req_cmds[@]}"; do
        command -v "${cmd}" >/dev/null 2>&1 || die "缺少必需命令: ${cmd}"
    done
}

# ---------- 2. 从 GitHub Releases 下载或原子安装预编译二进制 ----------
atomic_install_bin() {
    local src_file="$1"
    local tmp_target="${BIN_PATH}.new.$$"

    if [[ -f "${BIN_PATH}" ]]; then
        cp -a "${BIN_PATH}" "${BIN_PATH}.bak"
    fi
    install -m 0755 "${src_file}" "${tmp_target}"
    mv -f "${tmp_target}" "${BIN_PATH}"
}

install_binary_from_release() {
    if [[ -n "${PREBUILT_BIN}" ]]; then
        info "使用本地预编译二进制: ${PREBUILT_BIN}"
        atomic_install_bin "${PREBUILT_BIN}"
        ok "已安装二进制: $("${BIN_PATH}" -version 2>&1 || echo "${BIN_PATH}")"
        return
    fi

    local arch asset_name base_url bin_url sha_url
    arch="$(detect_arch)"
    asset_name="tsubasa-tun-linux-${arch}"

    if [[ -n "${RELEASE_TAG}" ]]; then
        base_url="https://github.com/${RELEASE_REPO}/releases/download/${RELEASE_TAG}"
        info "准备从 ${RELEASE_REPO} (${RELEASE_TAG}) 下载 ${asset_name}..."
    else
        base_url="https://github.com/${RELEASE_REPO}/releases/latest/download"
        info "准备从 ${RELEASE_REPO} (latest) 下载 ${asset_name}..."
    fi

    bin_url="${base_url}/${asset_name}"
    sha_url="${bin_url}.sha256"

    DOWNLOAD_TMP_DIR="$(mktemp -d /tmp/tsubasa-dl.XXXXXX)"
    local dl_bin="${DOWNLOAD_TMP_DIR}/${asset_name}"
    local dl_sha="${DOWNLOAD_TMP_DIR}/${asset_name}.sha256"

    curl -fSL --connect-timeout 10 --retry 3 --retry-delay 2 "${bin_url}" -o "${dl_bin}" \
        || die "下载二进制失败: ${bin_url}"

    if curl -fsSL --connect-timeout 5 --retry 2 --max-time 10 "${sha_url}" -o "${dl_sha}" 2>/dev/null && [[ -s "${dl_sha}" ]]; then
        local expected_hash actual_hash
        expected_hash="$(awk '{print $1}' "${dl_sha}" | tr -d '[:space:]')"
        if command -v sha256sum >/dev/null 2>&1; then
            actual_hash="$(sha256sum "${dl_bin}" | awk '{print $1}')"
        else
            actual_hash="$(openssl dgst -sha256 "${dl_bin}" | awk '{print $NF}')"
        fi
        if [[ -n "${expected_hash}" && "${actual_hash,,}" != "${expected_hash,,}" ]]; then
            die "SHA256 校验失败! 期望: ${expected_hash}, 实际: ${actual_hash}"
        fi
        ok "SHA256 校验通过"
    else
        warn "未找到 .sha256 校验文件，跳过哈希校验"
    fi

    atomic_install_bin "${dl_bin}"
    ok "二进制安装完成: $("${BIN_PATH}" -version 2>&1 || echo "${BIN_PATH}")"
}

# ---------- 3. 内核网络调优 (不降级现有高参数) ----------
configure_sysctl() {
    info "优化内核网络参数 (IP 转发 / BBR / UDP 缓冲)..."
    local cur_rmem cur_wmem cur_rdef cur_wdef target_max=16777216 target_def=1048576
    cur_rmem="$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)"
    cur_wmem="$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)"
    cur_rdef="$(sysctl -n net.core.rmem_default 2>/dev/null || echo 0)"
    cur_wdef="$(sysctl -n net.core.wmem_default 2>/dev/null || echo 0)"

    {
        echo "# Managed by install.sh"
        echo "net.ipv4.ip_forward = 1"

        modprobe tcp_bbr 2>/dev/null || true
        if sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
            echo "net.core.default_qdisc = fq"
            echo "net.ipv4.tcp_congestion_control = bbr"
        fi

        (( cur_rmem < target_max )) && echo "net.core.rmem_max = ${target_max}"
        (( cur_wmem < target_max )) && echo "net.core.wmem_max = ${target_max}"
        (( cur_rdef < target_def )) && echo "net.core.rmem_default = ${target_def}"
        (( cur_wdef < target_def )) && echo "net.core.wmem_default = ${target_def}"
    } > "${SYSCTL_FILE}"

    sysctl -p "${SYSCTL_FILE}" >/dev/null 2>&1 || warn "部分 sysctl 参数受宿主机内核限制未生效，已跳过"
    ok "内核参数就绪 (ip_forward=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo '?'), cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '?'), rmem_max=$(sysctl -n net.core.rmem_max 2>/dev/null || echo '?'))"
}

# ---------- 4. 可选申请 Let's Encrypt 证书 ----------
setup_tls_cert() {
    if [[ -n "${CERT_PATH}" && -n "${KEY_PATH}" ]]; then
        ok "复用已有 TLS 证书: ${CERT_PATH}"
        return
    fi
    [[ -n "${DOMAIN}" ]] || return 0

    local le_cert="/etc/letsencrypt/live/${DOMAIN}/fullchain.pem"
    local le_key="/etc/letsencrypt/live/${DOMAIN}/privkey.pem"

    if [[ -f "${le_cert}" && -f "${le_key}" ]]; then
        ok "检测到域名 ${DOMAIN} 已有 Let's Encrypt 证书，直接复用"
    else
        info "通过 Certbot 为 ${DOMAIN} 申请 TLS 证书 (需要 TCP 80 端口空闲且 DNS A 记录已生效)..."
        if ss -H -tlnp 2>/dev/null | awk '{print $4}' | grep -qE '(:|\.)80$'; then
            warn "检测到 TCP 80 端口当前已被占用，若 Certbot standalone 签发失败，请改用 --cert/--key 复用现有证书"
        fi
        certbot certonly --standalone -d "${DOMAIN}" \
            --non-interactive --agree-tos --register-unsafely-without-email
        ok "证书签发成功: ${le_cert}"
    fi

    CERT_PATH="${le_cert}"
    KEY_PATH="${le_key}"

    mkdir -p "$(dirname "${CERTBOT_HOOK}")"
    cat > "${CERTBOT_HOOK}" <<'EOF'
#!/usr/bin/env bash
systemctl restart tsubasa-tun.service 2>/dev/null || true
EOF
    chmod 0755 "${CERTBOT_HOOK}"
}

# ---------- 5. 检查端口冲突 ----------
check_port_conflicts() {
    if ss -H -ulnp 2>/dev/null | grep -E "(:|\])${PORT}[[:space:]]" | grep -vq "tsubasa-tun"; then
        warn "UDP :${PORT} 似乎已被其他进程监听，请确认是否存在冲突 (可用 --port 修改)"
    fi
    if [[ -n "${CERT_PATH}" ]]; then
        if ss -H -tlnp 2>/dev/null | grep -E "(:|\])${TCP_PORT}[[:space:]]" | grep -vq "tsubasa-tun"; then
            warn "TCP :${TCP_PORT} 似乎已被其他进程监听，请确认是否存在冲突 (可用 --tcp-port 修改)"
        fi
    fi
}

# ---------- 5.5 自动挑选空闲 UDP 跳跃端口段 ----------
choose_hop_range() {
    [[ "${ENABLE_HOP}" == "1" ]] || return 0
    [[ -n "${HOP_RANGE}" ]] && return 0

    local picked rc=0
    picked="$(python3 - "${PORT}" "${TCP_PORT}" "${HOP_SIZE}" <<'PY'
import re, secrets, subprocess, sys

port, tcp_port, size = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
occupied = {p for p in (port, tcp_port) if 0 < p < 65536}

for flag in ("-uln", "-tln"):
    try:
        out = subprocess.run(["ss", "-H", flag], capture_output=True, text=True, timeout=5).stdout
    except Exception:
        continue
    for line in out.splitlines():
        for tok in line.split():
            m = re.search(r":(\d+)$", tok)
            if m:
                occupied.add(int(m.group(1)))
                break

eph_lo, eph_hi = 32768, 60999
try:
    with open("/proc/sys/net/ipv4/ip_local_port_range") as f:
        eph_lo, eph_hi = map(int, f.read().split()[:2])
except Exception:
    pass

def find_runs(exclude_eph):
    unavailable = [False] * 65536
    for p in range(0, 1024):
        unavailable[p] = True
    if exclude_eph:
        for p in range(max(1024, eph_lo), min(65535, eph_hi) + 1):
            unavailable[p] = True
    for p in occupied:
        if 0 <= p < 65536:
            unavailable[p] = True
    runs, i = [], 1024
    while i <= 65535:
        if unavailable[i]:
            i += 1
            continue
        j = i
        while j + 1 <= 65535 and not unavailable[j + 1]:
            j += 1
        if j - i + 1 >= size:
            runs.append((i, j))
        i = j + 1
    return runs

runs = find_runs(True)
overlap_eph = False
if not runs:
    runs = find_runs(False)
    overlap_eph = True
if not runs:
    sys.exit(1)

preferred = [r for r in runs if r[0] >= 10000 and r[1] <= 32767]
lo, hi = secrets.choice(preferred or runs)
start = lo + secrets.randbelow(hi - lo + 1 - size + 1)
print(f"{start}-{start + size - 1}")
sys.exit(2 if overlap_eph else 0)
PY
)" || rc=$?
    [[ ${rc} -ne 1 ]] || die "未找到连续 ${HOP_SIZE} 个空闲 UDP 端口；请用 --hop <起-止> 或 --hop-size 手动指定"
    [[ ${rc} -ne 2 ]] || warn "本机临时端口段覆盖了大部分端口空间，跳跃段已允许与其重叠；介意可用 --hop 手动指定"

    HOP_RANGE="${picked}"
    info "自动选定空闲 UDP 端口跳跃段: ${HOP_RANGE} (${HOP_SIZE} 个端口)"
}

# ---------- 6. 写入配置与 systemd 服务 ----------
configure_services() {
    mkdir -p "${CONF_DIR}"

    local psk=""
    if [[ -n "${CUSTOM_PSK}" ]]; then
        psk="${CUSTOM_PSK}"
    elif [[ "${RESET_PSK}" != "1" && -f "${ENV_FILE}" ]]; then
        psk="$(read_env_var TSUBASA_PASSWORD)"
        [[ -n "${psk}" ]] && info "保留已有连接密钥 (如需更换请传 --reset-psk 或 --psk)"
    fi
    if [[ -z "${psk}" ]]; then
        psk="$(python3 -c 'import secrets, string; a = string.ascii_letters + string.digits; print("".join(secrets.choice(a) for _ in range(32)))')"
    fi

    local final_name="${NODE_NAME}"
    [[ -z "${final_name}" && -f "${ENV_FILE}" ]] && final_name="$(read_env_var YAMABIKO_NODE_NAME)"
    [[ -z "${final_name}" ]] && final_name="$(detect_default_node_name)"
    final_name="$(sanitize_name "${final_name}")"

    local flags="-mode server -listen :${PORT} -tun-addr ${TUN_ADDR} -gateway -multi -streams -fec -obfs -obfs-prefix ${OBFS_PREFIX}"
    local sni_val=""
    if [[ -n "${CERT_PATH}" && -n "${KEY_PATH}" ]]; then
        flags="-mode server -listen :${PORT} -tcp-listen :${TCP_PORT} -tcp-cert ${CERT_PATH} -tcp-key ${KEY_PATH} -tun-addr ${TUN_ADDR} -gateway -multi -streams -fec -obfs -obfs-prefix ${OBFS_PREFIX}"
        sni_val="${DOMAIN}"
        if [[ -z "${sni_val}" ]]; then
            sni_val="$(openssl x509 -in "${CERT_PATH}" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,/]*\).*/\1/p' | tr -d '[:space:]' || true)"
        fi
    fi

    local ram_mb gomem=""
    ram_mb="$(get_ram_mb)"
    if (( ram_mb <= 768 )); then
        gomem="200MiB"
    elif (( ram_mb <= 1536 )); then
        gomem="512MiB"
    fi

    local hop_meta="off"
    [[ "${ENABLE_HOP}" == "1" ]] && hop_meta="${HOP_RANGE}"

    {
        echo "TSUBASA_PASSWORD=${psk}"
        [[ -n "${gomem}" ]] && echo "GOMEMLIMIT=${gomem}"
        echo "TSUBASA_FLAGS=${flags}"
        echo "YAMABIKO_PORT=${PORT}"
        echo "YAMABIKO_TCP_PORT=${TCP_PORT}"
        echo "YAMABIKO_HOP=${hop_meta}"
        echo "YAMABIKO_OBFS=${OBFS_PREFIX}"
        echo "YAMABIKO_SNI=${sni_val}"
        echo "YAMABIKO_NODE_NAME=${final_name}"
    } > "${ENV_FILE}"
    chmod 0600 "${ENV_FILE}"

    cat > "${TUN_SERVICE}" <<'EOF'
[Unit]
Description=Tsubasa TUN VPN Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/etc/tsubasa/tun.env
ExecStart=/bin/sh -c 'exec /usr/local/bin/tsubasa-tun $TSUBASA_FLAGS'
Restart=on-failure
RestartSec=5s
LimitNOFILE=65536
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_DAC_READ_SEARCH
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_DAC_READ_SEARCH

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable tsubasa-tun.service >/dev/null
    systemctl restart tsubasa-tun.service

    if [[ "${ENABLE_HOP}" == "1" ]]; then
        cat > "${HOP_NFT_FILE}" <<EOF
table ip tsubasa_hop {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        iifname "${WAN_IF}" udp dport ${HOP_RANGE} counter redirect to :${PORT}
    }
}
EOF
        nft -c -f "${HOP_NFT_FILE}" || die "nft 端口跳跃规则校验失败，请检查 ${HOP_NFT_FILE}"

        cat > "${HOP_SERVICE}" <<EOF
[Unit]
Description=Tsubasa UDP Port Hopping (${HOP_RANGE} -> ${PORT})
After=network-online.target tsubasa-tun.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'nft delete table ip tsubasa_hop 2>/dev/null || true; nft -f /etc/tsubasa/porthop.nft'
ExecStop=/bin/sh -c 'nft delete table ip tsubasa_hop 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable tsubasa-porthop.service >/dev/null
        systemctl restart tsubasa-porthop.service
    else
        if systemctl list-unit-files tsubasa-porthop.service >/dev/null 2>&1; then
            systemctl disable --now tsubasa-porthop.service 2>/dev/null || true
        fi
        rm -f "${HOP_SERVICE}" "${HOP_NFT_FILE}"
        nft delete table ip tsubasa_hop 2>/dev/null || true
        systemctl daemon-reload
    fi
}

# ---------- 7. 自动放行本机已启用的防火墙 ----------
configure_firewall() {
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        info "检测到 UFW 防火墙已启用，放行节点端口..."
        [[ "${ENABLE_HOP}" == "1" ]] && ufw allow "${HOP_RANGE/-/:}/udp" comment "Yamabiko Tsubasa Hop" >/dev/null 2>&1 || true
        ufw allow "${PORT}/udp" comment "Yamabiko Tsubasa UDP" >/dev/null 2>&1 || true
        [[ -n "${CERT_PATH}" ]] && ufw allow "${TCP_PORT}/tcp" comment "Yamabiko Tsubasa TLS" >/dev/null 2>&1 || true
        ok "UFW 规则已放行"
    elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        info "检测到 firewalld 已启用，放行节点端口..."
        [[ "${ENABLE_HOP}" == "1" ]] && firewall-cmd --permanent --add-port="${HOP_RANGE}/udp" >/dev/null 2>&1 || true
        firewall-cmd --permanent --add-port="${PORT}/udp" >/dev/null 2>&1 || true
        [[ -n "${CERT_PATH}" ]] && firewall-cmd --permanent --add-port="${TCP_PORT}/tcp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
        ok "firewalld 规则已放行"
    fi
}

# ---------- 8. 验收检查 ----------
verify_deployment() {
    local allow_return="${1:-0}"
    info "等待 tsubasa-tun 启动并验证虚拟网卡..."
    local i
    for i in $(seq 1 15); do
        if systemctl is-active --quiet tsubasa-tun.service && ip link show dev tsub0 >/dev/null 2>&1; then
            break
        fi
        sleep 0.5
    done

    if ! systemctl is-active --quiet tsubasa-tun.service; then
        err "tsubasa-tun 启动失败，最近日志如下:"
        journalctl -u tsubasa-tun.service -n 30 --no-pager >&2 || true
        [[ "${allow_return}" == "1" ]] && return 1 || exit 1
    fi
    if ! ip link show dev tsub0 >/dev/null 2>&1; then
        err "未检测到 tsub0 虚拟网卡，最近日志如下:"
        journalctl -u tsubasa-tun.service -n 30 --no-pager >&2 || true
        [[ "${allow_return}" == "1" ]] && return 1 || exit 1
    fi
    if [[ "${ENABLE_HOP}" == "1" ]] && ! systemctl is-active --quiet tsubasa-porthop.service; then
        err "tsubasa-porthop 服务未正常运行:"
        journalctl -u tsubasa-porthop.service -n 20 --no-pager >&2 || true
        [[ "${allow_return}" == "1" ]] && return 1 || exit 1
    fi
    ok "服务验收通过: tsubasa-tun=active, tsub0=$(ip -4 -o addr show dev tsub0 | awk '{print $4; exit}')"
}

# ---------- 9. 输出 tsubasa:// 分享链接 ----------
print_share_link() {
    [[ -f "${ENV_FILE}" ]] || die "未找到配置文件 ${ENV_FILE}，请先执行安装"

    local psk port tcp_port hop obfs sni name pub_ip query link flags=""
    psk="$(read_env_var TSUBASA_PASSWORD)"
    port="$(read_env_var YAMABIKO_PORT)"
    tcp_port="$(read_env_var YAMABIKO_TCP_PORT)"
    hop="$(read_env_var YAMABIKO_HOP)"
    obfs="$(read_env_var YAMABIKO_OBFS)"
    obfs="${obfs:-quic}"
    sni="$(read_env_var YAMABIKO_SNI)"
    name="${NODE_NAME:-$(read_env_var YAMABIKO_NODE_NAME)}"
    flags="$(read_env_var TSUBASA_FLAGS)"

    if [[ -z "${port}" ]]; then
        port="$(printf '%s' "${flags}" | sed -nE 's/.*-listen[[:space:]]+[^[:space:]]*:([0-9]+).*/\1/p')"
        port="${port:-15300}"
    fi
    if [[ -z "${tcp_port}" ]]; then
        tcp_port="$(printf '%s' "${flags}" | sed -nE 's/.*-tcp-listen[[:space:]]+[^[:space:]]*:([0-9]+).*/\1/p')"
        tcp_port="${tcp_port:-${port}}"
    fi
    if [[ -z "${sni}" ]]; then
        sni="$(printf '%s' "${flags}" | sed -nE 's#.*/etc/letsencrypt/live/([^/[:space:]]+)/fullchain\.pem.*#\1#p')"
    fi
    if [[ -z "${hop}" ]]; then
        if [[ -f "${HOP_NFT_FILE}" ]]; then
            hop="$(awk '/udp dport/ {for(i=1;i<=NF;i++) if($i=="dport"){print $(i+1); exit}}' "${HOP_NFT_FILE}" || true)"
        fi
        hop="${hop:-off}"
    fi
    [[ -z "${name}" ]] && name="$(detect_default_node_name)"
    name="$(sanitize_name "${name}")"

    detect_wan_if 2>/dev/null || true
    pub_ip="$(detect_public_ip)"

    query="obfs=${obfs}&hop=${hop}"
    [[ -n "${sni}" ]] && query="${query}&sni=${sni}&transport=auto"
    link="tsubasa://${psk}@${pub_ip}:${port}?${query}#${name}"

    printf '\n'
    printf "${C_GREEN}======================================================================${C_RESET}\n"
    printf "${C_BOLD}  Yamabiko / Tsubasa 节点部署完成！${C_RESET}\n"
    printf "${C_GREEN}======================================================================${C_RESET}\n"
    printf "  服务端版本 : %s\n" "$("${BIN_PATH}" -version 2>&1 || echo "unknown")"
    printf "  公网地址   : %s:%s (网卡: %s)\n" "${pub_ip}" "${port}" "${WAN_IF:-auto}"
    printf "  端口跳跃   : %s\n" "${hop}"
    printf "  obfs 前缀  : %s (仅服务端出向形态)\n" "${obfs}"
    if [[ -n "${sni}" ]]; then
        printf "  TCP/TLS    : 已开启 (SNI: %s)\n" "${sni}"
    else
        printf "  TCP/TLS    : 未开启 (纯 UDP 模式，后续可用 --domain 开启)\n"
    fi
    printf "  连接密钥   : %s\n" "${psk}"
    printf "  客户端下载 : %s\n" "${CLIENT_DOWNLOAD_URL}"
    printf '\n'
    printf "${C_CYAN}  一键导入链接 (iOS / macOS / Android / Windows 通用):${C_RESET}\n"
    printf "  %s\n" "${link}"
    printf '\n'
    printf "${C_YELLOW}  提示:${C_RESET} 请确认云厂商安全组已放行 UDP %s" "$([[ "${hop}" != "off" ]] && echo "${hop}" || echo "${port}")"
    [[ -n "${sni}" ]] && printf " 与 TCP %s" "${tcp_port}"
    printf "。\n"
    printf "  常用管理: --status (查状态) | --show-link (查链接) | --upgrade (无损升级) | --uninstall (卸载)\n"
    printf "${C_GREEN}======================================================================${C_RESET}\n\n"
}

# ---------- 10. 运维动作: upgrade / status / uninstall ----------
do_upgrade() {
    require_root
    require_linux_systemd
    [[ -f "${ENV_FILE}" ]] || die "未检测到已安装的配置 ${ENV_FILE}，请直接执行安装命令"

    install_deps 0
    install_binary_from_release

    local cur_flags cur_obfs target_obfs
    cur_flags="$(read_env_var TSUBASA_FLAGS)"
    cur_obfs="$(read_env_var YAMABIKO_OBFS)"
    if [[ "${OBFS_PREFIX_SET}" == "1" ]]; then
        target_obfs="${OBFS_PREFIX}"
    else
        target_obfs="${cur_obfs:-quic}"
    fi

    if [[ -n "${cur_flags}" ]] && { ! printf '%s' "${cur_flags}" | grep -qE '(^|[[:space:]])-streams([[:space:]]|$)' || [[ "${cur_obfs}" != "${target_obfs}" ]]; }; then
        info "更新启动参数 (补齐 -streams，obfs 前缀 -> ${target_obfs})..."
        python3 - "${ENV_FILE}" "${target_obfs}" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
prefix = sys.argv[2]
lines = p.read_text().splitlines()
out = []
saw_flags = False
for line in lines:
    if line.startswith("TSUBASA_FLAGS="):
        saw_flags = True
        parts = line.rstrip().split()
        if "-streams" not in parts:
            parts.append("-streams")
        if "-obfs-prefix" in parts:
            i = parts.index("-obfs-prefix")
            if i + 1 < len(parts):
                parts[i + 1] = prefix
            else:
                parts.append(prefix)
        else:
            parts += ["-obfs-prefix", prefix]
        line = " ".join(parts)
    out.append(line)
if saw_flags:
    out = [f"YAMABIKO_OBFS={prefix}" if l.startswith("YAMABIKO_OBFS=") else l for l in out]
    if not any(l.startswith("YAMABIKO_OBFS=") for l in out):
        out.append(f"YAMABIKO_OBFS={prefix}")
p.write_text("\n".join(out) + "\n")
PY
        chmod 0600 "${ENV_FILE}"
    fi

    systemctl restart tsubasa-tun.service
    [[ -f "${HOP_SERVICE}" ]] && ENABLE_HOP="1" || ENABLE_HOP="0"

    if ! verify_deployment 1; then
        if [[ -f "${BIN_PATH}.bak" ]]; then
            warn "新版启动验收失败，正在自动回滚至上一版本..."
            mv -f "${BIN_PATH}.bak" "${BIN_PATH}"
            systemctl restart tsubasa-tun.service || true
            die "已回滚至旧版二进制，请检查新版兼容性或日志"
        fi
        exit 1
    fi
    print_share_link
}

do_status() {
    printf "${C_BOLD}=== Yamabiko / Tsubasa 节点状态 ===${C_RESET}\n"
    if [[ -x "${BIN_PATH}" ]]; then
        printf "版本      : %s\n" "$("${BIN_PATH}" -version 2>&1)"
    else
        printf "版本      : 未安装\n"
    fi
    printf "tun 服务  : %s\n" "$(systemctl is-active tsubasa-tun.service 2>/dev/null || echo 'inactive')"
    printf "跳跃服务  : %s\n" "$(systemctl is-active tsubasa-porthop.service 2>/dev/null || echo '未启用')"
    printf "虚拟网卡  : %s\n" "$(ip -4 -o addr show dev tsub0 2>/dev/null | awk '{print $4; exit}' || echo '未启动')"
    printf "可用内存  : %s MiB / %s MiB\n" "$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo '?')" "$(get_ram_mb)"

    if nft list table ip tsubasa_hop >/dev/null 2>&1; then
        printf "\n${C_BOLD}--- 端口跳跃计数 (nft tsubasa_hop) ---${C_RESET}\n"
        nft list table ip tsubasa_hop
    fi

    printf "\n${C_BOLD}--- 最近 15 条服务日志 ---${C_RESET}\n"
    journalctl -u tsubasa-tun.service -n 15 --no-pager 2>/dev/null || true
}

do_uninstall() {
    require_root
    info "开始卸载 Yamabiko / Tsubasa 节点..."
    systemctl disable --now tsubasa-porthop.service 2>/dev/null || true
    systemctl disable --now tsubasa-tun.service 2>/dev/null || true
    rm -f "${HOP_SERVICE}" "${TUN_SERVICE}" "${SYSCTL_FILE}" "${CERTBOT_HOOK}"
    systemctl daemon-reload 2>/dev/null || true

    nft delete table ip tsubasa_hop 2>/dev/null || true
    local tbl
    for tbl in $(nft list tables ip 2>/dev/null | awk '$2=="ip" && $3 ~ /^tsubasa_gw/ {print $3}'); do
        nft delete table ip "${tbl}" 2>/dev/null || true
    done

    rm -rf "${CONF_DIR}"
    rm -f "${BIN_PATH}" "${BIN_PATH}.bak"
    ok "卸载完成 (未触碰 nginx / xray / TLS 证书)"
}

# ---------- 主流程 ----------
main() {
    parse_args "$@"

    case "${ACTION}" in
        status)
            do_status
            exit 0
            ;;
        show-link)
            print_share_link
            exit 0
            ;;
        uninstall)
            do_uninstall
            exit 0
            ;;
        upgrade)
            do_upgrade
            exit 0
            ;;
        install)
            require_root
            require_linux_systemd
            validate_inputs

            local need_certbot="0"
            [[ -n "${DOMAIN}" && -z "${CERT_PATH}" ]] && need_certbot="1"
            install_deps "${need_certbot}"

            detect_wan_if
            check_port_conflicts
            choose_hop_range

            install_binary_from_release
            configure_sysctl
            setup_tls_cert
            configure_services
            configure_firewall
            verify_deployment
            print_share_link
            ;;
    esac
}

main "$@"
