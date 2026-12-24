#!/usr/bin/env bash
# ==============================================================================
# AmneziaWG (AWG) 双 VPS 极速透传一键部署脚本 v2.2 完美版
# 特性: 单层加密 + BBR(fq) + 16MB UDP 缓冲 + MTU 可调(默认1380) + 网卡校验 + 重跑自动备份
# 适用系统: Ubuntu 22.04/24.04/26.04, Debian 12/13 (需要 root 权限)
# 架构: 本地设备 --(AWG)--> A 机(纯内核 UDP 转发，0 加密负担)--> B 机(AWG 落地)--> 互联网
# ==============================================================================

set -euo pipefail

AWG_DIR="/etc/amnezia/amneziawg"
CLIENT_DIR="/root/awg-clients"
META_FILE="${AWG_DIR}/.relay-meta"
SYSCTL_FILE="/etc/sysctl.d/99-awg-relay.conf"
RELAY_HELPER="/usr/local/sbin/awg-udp-relay.sh"
RELAY_SERVICE="/etc/systemd/system/awg-udp-relay.service"
RELAY_CONF="/etc/awg-udp-relay.conf"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

log_info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        log_err "请使用 root 权限运行此脚本（例如: sudo bash $0）"
        exit 1
    fi
}

detect_os() {
    if [[ ! -f /etc/os-release ]]; then
        log_err "无法识别操作系统，仅支持 Ubuntu / Debian。"
        exit 1
    fi
    # shellcheck disable=SC1091
    source /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_CODENAME="${VERSION_CODENAME:-}"
    if [[ "${OS_ID}" != "ubuntu" && "${OS_ID}" != "debian" ]]; then
        log_err "当前系统 (${OS_ID}) 不受支持，请使用 Ubuntu 或 Debian。"
        exit 1
    fi
}

get_public_ip() {
    curl -4 -fsS --max-time 6 https://api.ipify.org 2>/dev/null || \
        curl -4 -fsS --max-time 6 https://ifconfig.me 2>/dev/null || true
}

get_default_iface() {
    ip -4 route show default | awk '/default/ {print $5; exit}'
}

validate_port() {
    local p="$1"
    [[ "${p}" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

validate_ipv4() {
    local ip="$1"
    if [[ ! "${ip}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        return 1
    fi
    local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" o4="${BASH_REMATCH[4]}"
    (( o1 <= 255 && o2 <= 255 && o3 <= 255 && o4 <= 255 ))
}

normalize_subnet_prefix() {
    local input="$1"
    input="${input%%/*}"
    if [[ "${input}" =~ ^([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})\.[0-9]{1,3}$ ]]; then
        input="${BASH_REMATCH[1]}"
    fi
    if [[ ! "${input}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        return 1
    fi
    local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}"
    if (( o1 > 255 || o2 > 255 || o3 > 255 )); then
        return 1
    fi
    echo "${input}"
}

configure_sysctl_tuning() {
    cat << 'EOF' > "${SYSCTL_FILE}"
net.ipv4.ip_forward = 1
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.core.netdev_max_backlog = 16384
net.ipv4.udp_rmem_min = 8192
net.ipv4.udp_wmem_min = 8192
EOF
    rm -f /etc/sysctl.d/99-bbr-udp.conf
    sysctl --system >/dev/null
    log_ok "已开启 IP 转发、BBR(fq) 与 16MB UDP 缓冲区 (${SYSCTL_FILE})"
}

open_firewall_port() {
    local port="$1"
    if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
        ufw allow "${port}/udp" >/dev/null
        log_ok "已在 UFW 放行 ${port}/udp"
    fi
}

install_awg_packages() {
    if command -v awg >/dev/null 2>&1 && command -v awg-quick >/dev/null 2>&1 && modinfo amneziawg >/dev/null 2>&1; then
        modprobe amneziawg 2>/dev/null || true
        log_ok "已检测到 AmneziaWG 工具和内核模块，跳过安装。"
        return
    fi

    log_info "正在安装依赖包和 AmneziaWG 内核模块..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y curl gnupg ca-certificates iptables iproute2 qrencode dkms build-essential "linux-headers-$(uname -r)" || \
        apt-get install -y curl gnupg ca-certificates iptables iproute2 qrencode dkms build-essential

    if [[ "${OS_ID}" == "ubuntu" ]]; then
        apt-get install -y software-properties-common
        add-apt-repository -y ppa:amnezia/ppa
    else
        local ppa_suite="noble"
        if [[ "${OS_CODENAME}" == "bookworm" || "${OS_CODENAME}" == "bullseye" ]]; then
            ppa_suite="focal"
        fi
        install -d -m 0755 /etc/apt/keyrings
        curl -fsSL "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x75c9dd72c799870e310542e24166f2c257290828" \
            | gpg --dearmor --yes -o /etc/apt/keyrings/amnezia-ppa.gpg
        cat << EOF > /etc/apt/sources.list.d/amnezia-ppa.list
deb [signed-by=/etc/apt/keyrings/amnezia-ppa.gpg] https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu ${ppa_suite} main
deb-src [signed-by=/etc/apt/keyrings/amnezia-ppa.gpg] https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu ${ppa_suite} main
EOF
    fi

    apt-get update -y
    apt-get install -y amneziawg-dkms amneziawg-tools

    if ! modprobe amneziawg 2>/dev/null; then
        log_err "amneziawg 内核模块加载失败！"
        log_warn "常见原因：1) 刚更新了内核尚未重启（请 reboot 后重试）；2) VPS 为 OpenVZ/LXC 容器不支持自定义内核模块。"
        exit 1
    fi

    echo "amneziawg" > /etc/modules-load.d/amneziawg.conf
    log_ok "AmneziaWG 安装并加载成功。"
}

generate_obfs_params() {
    AWG_JC="$(shuf -i 3-5 -n 1)"
    AWG_JMIN="$(shuf -i 40-60 -n 1)"
    AWG_JMAX="$(shuf -i $((AWG_JMIN + 20))-100 -n 1)"
    AWG_S1="$(shuf -i 15-80 -n 1)"
    AWG_S2="$(shuf -i 15-80 -n 1)"
    while (( AWG_S1 + 56 == AWG_S2 )); do
        AWG_S2="$(shuf -i 15-80 -n 1)"
    done
    local hs
    mapfile -t hs < <(shuf -i 100000000-2147483647 -n 4)
    AWG_H1="${hs[0]}"
    AWG_H2="${hs[1]}"
    AWG_H3="${hs[2]}"
    AWG_H4="${hs[3]}"
}

# ==============================================================================
# 1. 部署 A 机（极速 UDP 透传中转 - 无需 AWG 内核，0 加密开销，重启自动生效）
# ==============================================================================
setup_relay_entry() {
    export DEBIAN_FRONTEND=noninteractive
    if ! command -v iptables >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
        apt-get update -y
        apt-get install -y iptables iproute2 curl
    fi

    # 若此机曾部署过旧版 AWG，先确认再清理
    if [[ -f "${AWG_DIR}/awg0.conf" || -f "${AWG_DIR}/awg1.conf" ]]; then
        read -rp "检测到本机已有 AWG 配置，继续将清理 awg0/awg1 配置。确认？[y/N]: " _ans
        [[ "${_ans,,}" == "y" ]] || { log_info "已取消。"; return; }
    fi
    systemctl disable --now awg-quick@awg0 awg-quick@awg1 2>/dev/null || true

    # 先按旧配置清理旧转发规则，再写新配置，避免旧端口规则残留
    if [[ -x "${RELAY_HELPER}" && -f "${RELAY_CONF}" ]]; then
        "${RELAY_HELPER}" stop 2>/dev/null || true
    fi
    systemctl stop awg-udp-relay 2>/dev/null || true
    rm -f "${AWG_DIR}/awg0.conf" "${AWG_DIR}/awg1.conf" 2>/dev/null || true
    rm -rf /etc/systemd/system/awg-quick@awg0.service.d 2>/dev/null || true

    configure_sysctl_tuning

    local default_a_ip a_ip a_port b_ip b_port
    default_a_ip="$(get_public_ip)"

    read -rp "A 机公网 IPv4（仅用于提示）[${default_a_ip}]: " a_ip
    a_ip="${a_ip:-${default_a_ip}}"
    if ! validate_ipv4 "${a_ip}"; then
        log_err "A 机 IPv4 格式无效：${a_ip}"
        exit 1
    fi

    read -rp "A 机对外监听 UDP 端口（手机连这个端口，推荐 51822 或 443）[51822]: " a_port
    a_port="${a_port:-51822}"
    if ! validate_port "${a_port}"; then
        log_err "端口号无效：${a_port}"
        exit 1
    fi

    read -rp "B 机（落地机）公网 IPv4: " b_ip
    if ! validate_ipv4 "${b_ip}"; then
        log_err "B 机 IPv4 格式无效：${b_ip}"
        exit 1
    fi

    read -rp "B 机 AWG 监听 UDP 端口 [51820]: " b_port
    b_port="${b_port:-51820}"
    if ! validate_port "${b_port}"; then
        log_err "端口号无效：${b_port}"
        exit 1
    fi

    cat << EOF > "${RELAY_CONF}"
A_PUBLIC_IP=${a_ip}
A_LISTEN_PORT=${a_port}
B_PUBLIC_IP=${b_ip}
B_TARGET_PORT=${b_port}
EOF
    chmod 600 "${RELAY_CONF}"

    cat << 'EOF' > "${RELAY_HELPER}"
#!/usr/bin/env bash
set -euo pipefail

CONF="/etc/awg-udp-relay.conf"
if [[ ! -f "${CONF}" ]]; then
    echo "Config not found: ${CONF}" >&2
    exit 1
fi
# shellcheck disable=SC1090
source "${CONF}"

clear_rules() {
    while iptables -t nat -D PREROUTING -p udp --dport "${A_LISTEN_PORT}" -j DNAT --to-destination "${B_PUBLIC_IP}:${B_TARGET_PORT}" 2>/dev/null; do :; done
    while iptables -t nat -D POSTROUTING -p udp -d "${B_PUBLIC_IP}" --dport "${B_TARGET_PORT}" -m conntrack --ctorigdstport "${A_LISTEN_PORT}" -j MASQUERADE 2>/dev/null; do :; done
    while iptables -t nat -D POSTROUTING -p udp -d "${B_PUBLIC_IP}" --dport "${B_TARGET_PORT}" -j MASQUERADE 2>/dev/null; do :; done
    while iptables -D FORWARD -p udp -d "${B_PUBLIC_IP}" --dport "${B_TARGET_PORT}" -j ACCEPT 2>/dev/null; do :; done
    while iptables -D FORWARD -p udp -s "${B_PUBLIC_IP}" --sport "${B_TARGET_PORT}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null; do :; done
    while iptables -D FORWARD -p udp -s "${B_PUBLIC_IP}" --sport "${B_TARGET_PORT}" -j ACCEPT 2>/dev/null; do :; done
}

case "${1:-start}" in
    start)
        clear_rules
        iptables -t nat -A PREROUTING -p udp --dport "${A_LISTEN_PORT}" -j DNAT --to-destination "${B_PUBLIC_IP}:${B_TARGET_PORT}"
        iptables -t nat -A POSTROUTING -p udp -d "${B_PUBLIC_IP}" --dport "${B_TARGET_PORT}" -m conntrack --ctorigdstport "${A_LISTEN_PORT}" -j MASQUERADE
        iptables -I FORWARD 1 -p udp -d "${B_PUBLIC_IP}" --dport "${B_TARGET_PORT}" -j ACCEPT
        iptables -I FORWARD 1 -p udp -s "${B_PUBLIC_IP}" --sport "${B_TARGET_PORT}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        ;;
    stop)
        clear_rules
        ;;
    *)
        echo "Usage: $0 {start|stop}" >&2
        exit 1
        ;;
esac
EOF
    chmod 755 "${RELAY_HELPER}"

    cat << EOF > "${RELAY_SERVICE}"
[Unit]
Description=AmneziaWG High-Speed UDP Transparent Relay (A -> B)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${RELAY_HELPER} start
ExecStop=${RELAY_HELPER} stop

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    open_firewall_port "${a_port}"
    systemctl enable --now awg-udp-relay

    echo ""
    log_ok "A 机（极速 UDP 透传中转）部署完成并已设置开机自启！"
    echo -e "${YELLOW}================== 请确认以下信息 ==================${NC}"
    echo -e "  转发规则: ${GREEN}${a_ip}:${a_port}/UDP  ===>  ${b_ip}:${b_port}/UDP${NC}"
    echo -e "  A 机安全组: 请放行 ${a_port}/UDP（来源 0.0.0.0/0）"
    echo -e "  B 机安全组: 建议仅放行 ${b_port}/UDP 给 ${a_ip}/32（彻底防偷流量）"
    echo -e "${YELLOW}====================================================${NC}"
}

# ==============================================================================
# 2. 部署 B 机（AWG 落地出口 + 自动生成指向 A 机的客户端配置与二维码）
# ==============================================================================
setup_exit_node() {
    install_awg_packages
    configure_sysctl_tuning
    mkdir -p "${AWG_DIR}" "${CLIENT_DIR}"

    local default_b_ip default_iface iface b_port ep_ip ep_port raw_subnet subnet_prefix mtu
    default_b_ip="$(get_public_ip)"
    default_iface="$(get_default_iface)"

    read -rp "B 机公网网卡名 [${default_iface}]: " iface
    iface="${iface:-${default_iface}}"
    if [[ -z "${iface}" ]] || ! ip link show dev "${iface}" >/dev/null 2>&1; then
        log_err "公网网卡不存在：${iface}（请直接回车使用默认值 ${default_iface}）"
        exit 1
    fi

    read -rp "B 机 AWG 监听 UDP 端口 [51820]: " b_port
    b_port="${b_port:-51820}"
    if ! validate_port "${b_port}"; then
        log_err "端口号无效：${b_port}"
        exit 1
    fi

    read -rp "中转机（A 机）公网 IPv4（留空则客户端直连 B 机 ${default_b_ip}）: " ep_ip
    ep_ip="${ep_ip:-${default_b_ip}}"
    if ! validate_ipv4 "${ep_ip}"; then
        log_err "IPv4 格式无效：${ep_ip}"
        exit 1
    fi

    local default_ep_port="51822"
    if [[ "${ep_ip}" == "${default_b_ip}" ]]; then
        default_ep_port="${b_port}"
    fi
    read -rp "客户端连接的端口（填 A 机监听端口）[${default_ep_port}]: " ep_port
    ep_port="${ep_port:-${default_ep_port}}"
    if ! validate_port "${ep_port}"; then
        log_err "端口号无效：${ep_port}"
        exit 1
    fi

    read -rp "AWG 内网网段前缀 [10.20.0]: " raw_subnet
    raw_subnet="${raw_subnet:-10.20.0}"
    if ! subnet_prefix="$(normalize_subnet_prefix "${raw_subnet}")"; then
        log_err "网段格式无效：${raw_subnet}（示例: 10.20.0）"
        exit 1
    fi

    read -rp "隧道 MTU（默认 1380；若个别网页打不开可改为 1280）[1380]: " mtu
    mtu="${mtu:-1380}"
    if [[ ! "${mtu}" =~ ^[0-9]+$ ]] || (( mtu < 576 || mtu > 1500 )); then
        log_err "MTU 无效：${mtu}（范围 576-1500）"
        exit 1
    fi

    # 重跑部署会更换全部密钥：先确认并自动备份旧配置
    if [[ -f "${AWG_DIR}/awg0.conf" ]]; then
        read -rp "检测到已有 B 机配置，继续将更换全部密钥、旧客户端失效。确认？[y/N]: " _ans
        [[ "${_ans,,}" == "y" ]] || { log_info "已取消。"; return; }
        local _bak="/root/awg-backup-$(date +%Y%m%d%H%M%S)"
        mkdir -p "${_bak}"
        cp -a "${AWG_DIR}/awg0.conf" "${META_FILE}" "${_bak}/" 2>/dev/null || true
        cp -a "${CLIENT_DIR}" "${_bak}/clients" 2>/dev/null || true
        log_ok "旧配置已备份到 ${_bak}"
    fi

    systemctl stop awg-quick@awg0 2>/dev/null || true

    generate_obfs_params

    local b_priv b_pub c1_priv c1_pub
    b_priv="$(awg genkey)"
    b_pub="$(printf '%s' "${b_priv}" | awg pubkey)"
    c1_priv="$(awg genkey)"
    c1_pub="$(printf '%s' "${c1_priv}" | awg pubkey)"

    # 注意：\$_net 已正确转义，确保写入配置文件时保留字面量 $_net 供 awg-quick 执行
    cat << EOF > "${AWG_DIR}/awg0.conf"
[Interface]
PrivateKey = ${b_priv}
Address = ${subnet_prefix}.1/24
ListenPort = ${b_port}
MTU = ${mtu}
Jc = ${AWG_JC}
Jmin = ${AWG_JMIN}
Jmax = ${AWG_JMAX}
S1 = ${AWG_S1}
S2 = ${AWG_S2}
H1 = ${AWG_H1}
H2 = ${AWG_H2}
H3 = ${AWG_H3}
H4 = ${AWG_H4}
PostUp = iptables -I FORWARD 1 -i %i -o ${iface} -s ${subnet_prefix}.0/24 -j ACCEPT; iptables -I FORWARD 1 -i ${iface} -o %i -d ${subnet_prefix}.0/24 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; for _net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 127.0.0.0/8; do iptables -I FORWARD 1 -i %i -d \$_net -j DROP; done; iptables -I FORWARD 1 -i %i -d ${subnet_prefix}.1/32 -j ACCEPT; iptables -t nat -A POSTROUTING -s ${subnet_prefix}.0/24 -o ${iface} -j MASQUERADE; iptables -t mangle -I FORWARD 1 -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu; iptables -t mangle -I FORWARD 1 -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
PostDown = iptables -D FORWARD -i %i -o ${iface} -s ${subnet_prefix}.0/24 -j ACCEPT 2>/dev/null || true; iptables -D FORWARD -i ${iface} -o %i -d ${subnet_prefix}.0/24 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true; for _net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 127.0.0.0/8; do iptables -D FORWARD -i %i -d \$_net -j DROP 2>/dev/null || true; done; iptables -D FORWARD -i %i -d ${subnet_prefix}.1/32 -j ACCEPT 2>/dev/null || true; iptables -t nat -D POSTROUTING -s ${subnet_prefix}.0/24 -o ${iface} -j MASQUERADE 2>/dev/null || true; iptables -t mangle -D FORWARD -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true; iptables -t mangle -D FORWARD -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true

[Peer]
# client1
PublicKey = ${c1_pub}
AllowedIPs = ${subnet_prefix}.2/32
EOF
    chmod 600 "${AWG_DIR}/awg0.conf"

    cat << EOF > "${META_FILE}"
CLIENT_ENDPOINT_IP=${ep_ip}
CLIENT_ENDPOINT_PORT=${ep_port}
B_LISTEN_PORT=${b_port}
B_SUBNET=${subnet_prefix}
B_MTU=${mtu}
B_PUB_KEY=${b_pub}
AWG_JC=${AWG_JC}
AWG_JMIN=${AWG_JMIN}
AWG_JMAX=${AWG_JMAX}
AWG_S1=${AWG_S1}
AWG_S2=${AWG_S2}
AWG_H1=${AWG_H1}
AWG_H2=${AWG_H2}
AWG_H3=${AWG_H3}
AWG_H4=${AWG_H4}
EOF
    chmod 600 "${META_FILE}"

    local client_file="${CLIENT_DIR}/client1.conf"
    cat << EOF > "${client_file}"
[Interface]
PrivateKey = ${c1_priv}
Address = ${subnet_prefix}.2/32
DNS = 1.1.1.1, 8.8.8.8
MTU = ${mtu}
Jc = ${AWG_JC}
Jmin = ${AWG_JMIN}
Jmax = ${AWG_JMAX}
S1 = ${AWG_S1}
S2 = ${AWG_S2}
H1 = ${AWG_H1}
H2 = ${AWG_H2}
H3 = ${AWG_H3}
H4 = ${AWG_H4}

[Peer]
PublicKey = ${b_pub}
Endpoint = ${ep_ip}:${ep_port}
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF
    chmod 600 "${client_file}"

    rm -f /root/awg-relay-for-A.conf

    open_firewall_port "${b_port}"
    systemctl enable --now awg-quick@awg0

    echo ""
    log_ok "B 机（AWG 落地出口）部署完成！已生成全新密钥。"
    log_info "客户端配置文件: ${client_file}（目标地址: ${ep_ip}:${ep_port}）"
    if [[ "${ep_ip}" != "${default_b_ip}" ]]; then
        log_warn "安全建议：请在 B 机云厂商安全组中，把 ${b_port}/UDP 的来源 IP 限制为 ${ep_ip}/32，彻底防偷流量！"
    fi
    echo ""
    if command -v qrencode >/dev/null 2>&1; then
        log_info "手机端 AmneziaWG 直接扫码导入："
        qrencode -t ansiutf8 < "${client_file}"
    fi
}

# ==============================================================================
# 3. 在 B 机新增客户端（热加载不断网 + 自动生成二维码）
# ==============================================================================
add_client() {
    if [[ ! -f "${META_FILE}" || ! -f "${AWG_DIR}/awg0.conf" ]]; then
        log_err "未找到 B 机 AWG 配置，请在已部署 B 机的服务器上运行此选项。"
        exit 1
    fi
    # shellcheck disable=SC1090
    source "${META_FILE}"

    local name
    read -rp "请输入新客户端名称（仅字母数字，如 iphone）: " name
    name="$(printf '%s' "${name}" | tr -cd '[:alnum:]_-')"
    if [[ -z "${name}" ]]; then
        log_err "客户端名称不能为空。"
        exit 1
    fi
    if [[ -f "${CLIENT_DIR}/${name}.conf" ]]; then
        log_err "客户端 ${name} 已存在。"
        exit 1
    fi

    local last_octet=2
    while grep -q "AllowedIPs = ${B_SUBNET}\.${last_octet}/32" "${AWG_DIR}/awg0.conf"; do
        last_octet=$((last_octet + 1))
        if (( last_octet > 254 )); then
            log_err "当前子网 IP 已用尽。"
            exit 1
        fi
    done

    local c_priv c_pub
    c_priv="$(awg genkey)"
    c_pub="$(printf '%s' "${c_priv}" | awg pubkey)"

    cat << EOF >> "${AWG_DIR}/awg0.conf"

[Peer]
# ${name}
PublicKey = ${c_pub}
AllowedIPs = ${B_SUBNET}.${last_octet}/32
EOF

    awg syncconf awg0 <(awg-quick strip awg0)

    local client_file="${CLIENT_DIR}/${name}.conf"
    cat << EOF > "${client_file}"
[Interface]
PrivateKey = ${c_priv}
Address = ${B_SUBNET}.${last_octet}/32
DNS = 1.1.1.1, 8.8.8.8
MTU = ${B_MTU:-1380}
Jc = ${AWG_JC}
Jmin = ${AWG_JMIN}
Jmax = ${AWG_JMAX}
S1 = ${AWG_S1}
S2 = ${AWG_S2}
H1 = ${AWG_H1}
H2 = ${AWG_H2}
H3 = ${AWG_H3}
H4 = ${AWG_H4}

[Peer]
PublicKey = ${B_PUB_KEY}
Endpoint = ${CLIENT_ENDPOINT_IP}:${CLIENT_ENDPOINT_PORT}
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF
    chmod 600 "${client_file}"

    log_ok "新客户端 ${name} (${B_SUBNET}.${last_octet}) 已创建：${client_file}"
    if command -v qrencode >/dev/null 2>&1; then
        qrencode -t ansiutf8 < "${client_file}"
    fi
}

# ==============================================================================
# 4. 在 B 机更换中转 A 机 IP/端口（一键批量更新已有客户端配置）
# ==============================================================================
update_endpoint() {
    if [[ ! -f "${META_FILE}" ]]; then
        log_err "未找到 B 机元数据文件，请在 B 机上运行。"
        exit 1
    fi
    # shellcheck disable=SC1090
    source "${META_FILE}"

    log_info "当前客户端连接地址: ${CLIENT_ENDPOINT_IP}:${CLIENT_ENDPOINT_PORT}"
    local new_ip new_port
    read -rp "新的 A 机公网 IPv4 [${CLIENT_ENDPOINT_IP}]: " new_ip
    new_ip="${new_ip:-${CLIENT_ENDPOINT_IP}}"
    if ! validate_ipv4 "${new_ip}"; then
        log_err "IPv4 格式无效：${new_ip}"
        exit 1
    fi

    read -rp "新的 A 机监听端口 [${CLIENT_ENDPOINT_PORT}]: " new_port
    new_port="${new_port:-${CLIENT_ENDPOINT_PORT}}"
    if ! validate_port "${new_port}"; then
        log_err "端口号无效：${new_port}"
        exit 1
    fi

    sed -i "s/^CLIENT_ENDPOINT_IP=.*/CLIENT_ENDPOINT_IP=${new_ip}/" "${META_FILE}"
    sed -i "s/^CLIENT_ENDPOINT_PORT=.*/CLIENT_ENDPOINT_PORT=${new_port}/" "${META_FILE}"

    local f
    for f in "${CLIENT_DIR}"/*.conf; do
        [[ -f "${f}" ]] || continue
        sed -i "s/^Endpoint = .*/Endpoint = ${new_ip}:${new_port}/" "${f}"
    done

    log_ok "已将所有客户端配置的 Endpoint 更新为 ${new_ip}:${new_port}（目录: ${CLIENT_DIR}）。"
}

# ==============================================================================
# 5. 查看运行状态
# ==============================================================================
show_status() {
    if [[ -f "${RELAY_CONF}" ]]; then
        echo -e "${CYAN}=== A 机极速 UDP 透传状态 ===${NC}"
        cat "${RELAY_CONF}"
        systemctl is-active awg-udp-relay || true
        echo -e "\n${CYAN}=== NAT 转发流量统计 (PREROUTING) ===${NC}"
        iptables -t nat -L PREROUTING -n -v | grep -E "pkts|DNAT" || true
    fi

    if command -v awg >/dev/null 2>&1 && [[ -f "${AWG_DIR}/awg0.conf" ]]; then
        echo -e "\n${CYAN}=== B 机 AWG 接口状态 ===${NC}"
        awg show || true
    fi

    echo -e "\n${CYAN}=== 内核加速参数 ===${NC}"
    sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc net.core.rmem_max net.core.wmem_max 2>/dev/null || true
}

# ==============================================================================
# 6. 卸载并清理本机配置
# ==============================================================================
uninstall_all() {
    read -rp "确认停止并清理本机的所有 AWG / UDP 透传配置吗？[y/N]: " ans
    if [[ "${ans,,}" != "y" ]]; then
        log_info "已取消。"
        return
    fi
    systemctl disable --now awg-udp-relay 2>/dev/null || true
    systemctl disable --now awg-quick@awg0 awg-quick@awg1 2>/dev/null || true
    rm -f "${RELAY_SERVICE}" "${RELAY_HELPER}" "${RELAY_CONF}"
    rm -f "${AWG_DIR}/awg0.conf" "${AWG_DIR}/awg1.conf" "${META_FILE}" "${SYSCTL_FILE}"
    rm -rf /etc/systemd/system/awg-quick@awg0.service.d
    systemctl daemon-reload
    log_ok "已停止服务并清理配置（客户端文件仍保留在 ${CLIENT_DIR}）。"
}

main_menu() {
    require_root
    detect_os

    echo -e "${CYAN}========================================================${NC}"
    echo -e "${CYAN}   AmneziaWG (AWG) 双 VPS 极速透传一键部署脚本 v2.2${NC}"
    echo -e "${CYAN}========================================================${NC}"
    echo "  1) 部署 A 机（极速 UDP 透传中转 - 0 加密负担，秒装）"
    echo "  2) 部署 B 机（AWG 落地出口 + 自动生成客户端二维码）"
    echo "  3) 在 B 机新增客户端设备（热加载不断网）"
    echo "  4) 在 B 机更换中转 A 机 IP/端口（批量更新客户端）"
    echo "  5) 查看当前转发/隧道状态与 BBR 参数"
    echo "  6) 卸载并清理本机配置"
    echo "  0) 退出"
    echo ""
    read -rp "请选择操作 [0-6]: " choice
    case "${choice}" in
        1) setup_relay_entry ;;
        2) setup_exit_node ;;
        3) add_client ;;
        4) update_endpoint ;;
        5) show_status ;;
        6) uninstall_all ;;
        0) exit 0 ;;
        *) log_err "无效选项。" ; exit 1 ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main_menu "$@"
fi