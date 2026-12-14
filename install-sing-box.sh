#!/usr/bin/env bash
# install-sing-box.sh
# Debian / Ubuntu sing-box 服务端一键安装与配置脚本
#
# 默认只启用两个入站（不含 Shadowsocks）：
#   1) VLESS + REALITY + XTLS Vision (TCP，随机非常用端口)
#   2) Hysteria2 + Salamander 混淆 (UDP，随机非常用端口，自签证书指纹锁定)
#
# 客户端产物（默认 /root/sing-box-clients，权限 700）：
#   links.txt                  v2rayN / Clash Verge 可粘贴导入的节点链接
#   subscription-base64.txt    两条链接的 Base64 订阅内容
#   clash-verge.yaml           Clash Verge (Mihomo) 本地配置
#   sing-box-client.json       sing-box 官方客户端本地配置
#
# 二维码只支持 sing-box 官方客户端导入：qr 命令在终端以黑白块显示
# sing-box://import-remote-profile 远程配置二维码，不生成图片文件。
# 可选 Cloudflare Tunnel 备用节点（VLESS + WebSocket）：直连 IP 被封时切换，
# 客户端只看到 Cloudflare 域名，不暴露服务器 IP。
#
# 安全要点：
#   - 只使用 SagerNet 官方 APT 仓库，并校验仓库签名公钥指纹
#   - 所有凭据随机生成；配置文件与客户端文件严格限制权限
#   - Hysteria2 不使用无条件跳过证书校验，而是锁定证书 SHA-256 指纹
#   - sing-box 以专用系统用户运行，并启用 systemd 沙箱加固
#   - 默认拒绝代理访问私网地址，并拒绝出站 SMTP 端口（防滥用）
#   - 重复运行 install 会保留原有端口和凭据；rotate 才会全部轮换

set -Eeuo pipefail
umask 077

readonly SCRIPT_NAME="$(basename "$0")"
readonly CONFIG_DIR="/etc/sing-box"
readonly CONFIG_FILE="${CONFIG_DIR}/config.json"
readonly CERT_FILE="${CONFIG_DIR}/hysteria2-cert.pem"
readonly KEY_FILE="${CONFIG_DIR}/hysteria2-key.pem"
readonly STATE_DIR="/etc/sing-box-installer"
readonly STATE_FILE="${STATE_DIR}/state.json"
readonly BACKUP_DIR="${STATE_DIR}/backups"
readonly CLIENT_DIR="/root/sing-box-clients"
readonly SERVICE_NAME="sing-box"
readonly SERVICE_USER="sing-box"
readonly OVERRIDE_DIR="/etc/systemd/system/sing-box.service.d"
readonly OVERRIDE_FILE="${OVERRIDE_DIR}/10-hardening.conf"
readonly SYSCTL_FILE="/etc/sysctl.d/99-sing-box-proxy.conf"
# 必须是 .gpg：导出的二进制密钥环用 .asc 后缀时 Ubuntu 的 apt 会报 NO_PUBKEY。
readonly APT_KEY_FILE="/etc/apt/keyrings/sagernet.gpg"
readonly APT_SOURCE_FILE="/etc/apt/sources.list.d/sagernet.sources"
readonly APT_KEY_FINGERPRINT="2C317FBD5D886B4E89BAE8DA6D9152172A2B2F0C"
readonly CF_APT_KEY_FILE="/usr/share/keyrings/cloudflare-main.gpg"
readonly CF_APT_SOURCE_FILE="/etc/apt/sources.list.d/cloudflared.list"
readonly CF_APT_KEY_FINGERPRINT="CC94B39C77AE7342A68B89628A682D308D4E5E73"
readonly TUNNEL_TOKEN_FILE="${STATE_DIR}/cf-tunnel-token"
readonly TUNNEL_ENV_FILE="${STATE_DIR}/cloudflared.env"
readonly TUNNEL_UNIT_FILE="/etc/systemd/system/sing-box-cloudflared.service"
readonly TUNNEL_SERVICE_NAME="sing-box-cloudflared"
readonly PROFILE_GATEWAY_FILE="${STATE_DIR}/profile-gateway.py"
readonly PROFILE_COPY_FILE="${STATE_DIR}/sing-box-client.json"
readonly PROFILES_DIR="${STATE_DIR}/profiles"
readonly PROFILE_MAP_FILE="${STATE_DIR}/profile-map.json"
readonly PROFILE_UNIT_FILE="/etc/systemd/system/sing-box-profile.service"
readonly PROFILE_SERVICE_NAME="sing-box-profile"
readonly SB_LIB_DIR="/usr/local/lib/sing-box-installer"
readonly SB_SCRIPT_COPY="${SB_LIB_DIR}/install-sing-box.sh"
readonly SB_COMMAND="/usr/local/bin/sb"
readonly TUNNEL_DEFAULT_PORT=28080
readonly PORT_MIN=20000
readonly PORT_MAX=29999
readonly SCRIPT_VERSION="2026.12.11"

# 可由命令行覆盖的选项
OPT_HOST=""
OPT_NAME=""
OPT_SNI=""
OPT_REALITY_PORT=""
OPT_HY2_PORT=""
OPT_BANDWIDTH="0"
OPT_BANDWIDTH_SET=0
OPT_PROFILE_URL=""
OPT_TUNNEL_HOST=""
OPT_TUNNEL_PORT=""
OPT_TUNNEL_TOKEN_FILE=""
OPT_NO_TUNNEL=0
OPT_YES=0
OPT_SKIP_SNI_CHECK=0
OPT_NO_FIREWALL=0
OPT_NO_SYSCTL=0
OPT_ALLOW_SMTP=0
OPT_ALLOW_NEW_APT_KEY=0
OPT_PURGE_PACKAGE=0
OPT_WARP=0
OPT_WARP_ALL=0
OPT_NO_WARP=0
ROTATE=0

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
用法:
  sudo bash ${SCRIPT_NAME} [命令] [选项]

命令:
  (无命令)   只展示当前信息：节点链接、端口、用户、Tunnel、WARP 状态
  install    安装/更新并配置 sing-box（重复运行保留原凭据）
  show       显示节点链接和客户端文件位置
  qr [用户]  显示 sing-box 客户端导入二维码（终端黑白块，需启用 Tunnel）
  warp       WARP 出口（IPv4 网站走 WARP）: warp on / warp off / warp status
  user       多用户管理: user add <名称> / user list / user show <名称> /
             user qr <名称> / user del <名称> /
             user exit <名称> <auto|direct|warp>（按用户选出口）
  status     查看服务状态和监听端口
  update     只更新 sing-box 程序包并重启服务
  rotate     轮换全部端口、凭据和 Hysteria2 证书（旧链接立即失效）
  uninstall  卸载本脚本的配置；加 --purge-package 同时卸载 sing-box 程序包
  help       显示本帮助

install / rotate 选项:
  --host <域名或IP>          客户端连接地址；不填则自动探测公网 IPv4，
                              纯 IPv6 服务器自动改用公网 IPv6
  --name <名称>              节点名前缀，默认取主机名
  --sni <域名>               REALITY 伪装目标 / Hysteria2 SNI；不填则自动挑选并实测
  --reality-port <端口>      指定 VLESS 端口；默认随机 ${PORT_MIN}-${PORT_MAX}
  --hy2-port <端口>          指定 Hysteria2 端口；默认随机 ${PORT_MIN}-${PORT_MAX}
  --bandwidth <Mbps>         Hysteria2 Brutal 带宽目标；默认 0 = 使用 BBR（更稳、更公平）
  --tunnel-host <域名>       启用 Cloudflare Tunnel 备用节点（VLESS + WebSocket），
                              填你在 Cloudflare 隧道里绑定的公开主机名；
                              隧道服务地址需指向 http://localhost:28080
  --tunnel-port <端口>       Tunnel 本地转发端口，默认 28080（只监听 127.0.0.1）
  --tunnel-token-file <路径> 从文件读取 Cloudflare Tunnel token；
                              不填则依次用环境变量 CF_TUNNEL_TOKEN、已保存的
                              token，或在终端隐藏输入
  --no-tunnel                停用并移除 Tunnel 备用节点
  --warp                     启用 WARP 出口：原生缺失的地址族走 Cloudflare WARP
                              （纯 IPv6 服务器的 IPv4、纯 IPv4 服务器的 IPv6）
  --warp-all                 启用 WARP 出口且全部流量走 WARP
                              （服务器原生出口被目标站封锁时用）
  --no-warp                  停用 WARP 出口
  --singbox-profile-url <URL> 你已托管的 sing-box JSON 的 HTTPS 地址，
                              脚本会额外生成 sing-box:// 远程配置导入二维码
  --allow-smtp               允许经代理发送 SMTP（默认拒绝 25/465/587 出站）
  --skip-sni-check           跳过 REALITY 目标站点的 TLS 1.3 / h2 实测
  --no-firewall              不自动修改 ufw / firewalld
  --no-sysctl                不写入 BBR 与网络缓冲区优化
  --allow-new-apt-key        官方仓库签名公钥指纹变化时仍继续（请先自行核实）
  --yes                      不询问确认

示例:
  sudo bash ${SCRIPT_NAME} install
  sudo bash ${SCRIPT_NAME} install --host proxy.example.com --name Tokyo
  sudo bash ${SCRIPT_NAME} install --host 203.0.113.10 --bandwidth 100
  sudo bash ${SCRIPT_NAME} install --tunnel-host proxy.example.com
  sudo bash ${SCRIPT_NAME} qr
  sudo bash ${SCRIPT_NAME} rotate --yes

安装完成后：sb 只看信息；sb qr / sb warp on / sb user add alice 等带命令才是操作

注意:
  - 云服务器安全组/防火墙仍需放行脚本输出的 TCP 与 UDP 端口。
  - REALITY 使用非常用端口是按需求做的取舍；若只追求伪装效果，443 通常更像普通 HTTPS。
  - links.txt、clash-verge.yaml、sing-box-client.json 和二维码都含凭据，不要公开分享。
EOF
}

require_root() {
  if [[ ${EUID} -ne 0 ]]; then
    if command -v sudo >/dev/null 2>&1 && [[ -f "$0" ]]; then
      exec sudo bash "$0" "$@"
    fi
    die "请使用 root 运行，或在命令前加 sudo。"
  fi
}

check_os() {
  [[ -r /etc/os-release ]] || die "无法识别操作系统：缺少 /etc/os-release。"
  # shellcheck disable=SC1091
  . /etc/os-release
  case "${ID:-}" in
    debian|ubuntu) ;;
    *)
      if [[ " ${ID_LIKE:-} " != *" debian "* ]]; then
        die "本脚本只支持 Debian / Ubuntu，当前系统为 ${PRETTY_NAME:-未知}。"
      fi
      ;;
  esac
  command -v apt-get >/dev/null 2>&1 || die "未找到 apt-get。"
  command -v systemctl >/dev/null 2>&1 || die "未找到 systemctl，本脚本需要 systemd。"
  [[ -d /run/systemd/system ]] || warn "当前环境似乎不是由 systemd 管理，服务启动可能失败。"
}

confirm() {
  local prompt="$1"
  [[ ${OPT_YES} -eq 1 ]] && return 0
  if [[ ! -t 0 ]]; then
    die "需要确认但当前不是交互终端；确认无误后加 --yes 重试。"
  fi
  local answer=""
  read -r -p "${prompt} [y/N] " answer
  [[ "${answer}" =~ ^[Yy]([Ee][Ss])?$ ]]
}

acquire_lock() {
  if command -v flock >/dev/null 2>&1; then
    exec 9>/run/lock/sing-box-installer.lock
    flock -n 9 || die "另一个 sing-box 安装/配置进程正在运行。"
  fi
}

validate_port() {
  local port="$1" label="$2"
  [[ "${port}" =~ ^[0-9]+$ ]] || die "${label} 端口必须是数字：${port}"
  (( port >= 1 && port <= 65535 )) || die "${label} 端口超出范围：${port}"
}

validate_host() {
  local host="$1"
  [[ -n "${host}" ]] || die "host 不能为空。"
  [[ "${host}" != *"://"* && "${host}" != *"/"* && "${host}" != *" "* ]] \
    || die "host 只填域名或 IP，不要带协议、路径或端口：${host}"
  if [[ "${host}" == *":"* ]]; then
    # IPv6 地址（不带方括号）
    [[ "${host}" =~ ^[0-9A-Fa-f:]+$ ]] || die "IPv6 地址格式不正确：${host}"
  else
    [[ "${host}" =~ ^[A-Za-z0-9._-]+$ ]] || die "host 格式不正确：${host}"
  fi
}

validate_sni() {
  local sni="$1"
  [[ "${sni}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] \
    || die "SNI 必须是完整域名：${sni}"
}

port_in_use() {
  local port="$1"
  python3 - "${port}" <<'PY'
import socket, sys
port = int(sys.argv[1])
for family, addr in ((socket.AF_INET, "0.0.0.0"), (socket.AF_INET6, "::")):
    for sock_type in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
        try:
            s = socket.socket(family, sock_type)
        except OSError:
            continue
        try:
            if family == socket.AF_INET6:
                s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            s.bind((addr, port))
        except OSError:
            sys.exit(0)   # 已占用
        finally:
            s.close()
sys.exit(1)               # 空闲
PY
}

random_free_port() {
  local exclude="${1:-}" port tries=0
  while (( tries < 200 )); do
    port="$(python3 -c 'import secrets; print(secrets.randbelow(10000) + 20000)')"
    if [[ "${port}" != "${exclude}" ]] && ! port_in_use "${port}"; then
      printf '%s\n' "${port}"
      return 0
    fi
    tries=$((tries + 1))
  done
  die "无法在 ${PORT_MIN}-${PORT_MAX} 范围内找到空闲端口。"
}

random_token() {
  # $1 = 随机字节数；输出 URL 安全的 Base64（无填充）
  python3 - "$1" <<'PY'
import base64, secrets, sys
print(base64.urlsafe_b64encode(secrets.token_bytes(int(sys.argv[1]))).decode().rstrip("="))
PY
}

# ---------------------------------------------------------------------------
# 内嵌 Python：状态文件、服务端配置、客户端产物与链接的生成
# ---------------------------------------------------------------------------
run_python() {
  python3 - "$@" <<'PYEOF'
import base64
import json
import re
import secrets
import uuid as uuid_module
import os
import sys
from urllib.parse import quote, urlencode

def load_state(path):
    with open(path, "r", encoding="utf-8") as f:
        return json.load(f)

def atomic_write(path, content, mode=0o600):
    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        f.write(content)
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, mode)
    os.replace(tmp, path)

def migrate_state(s):
    # 旧版本 state 缺字段时补全，避免空凭据或格式化崩溃。
    for user in s.get("users") or []:
        if not user.get("tunnel_uuid"):
            user["tunnel_uuid"] = str(uuid_module.uuid4())
        if not user.get("profile_secret"):
            user["profile_secret"] = secrets.token_hex(16)
    if not s.get("tunnel_uuid"):
        s["tunnel_uuid"] = str(uuid_module.uuid4())
    if not s.get("profile_secret"):
        s["profile_secret"] = secrets.token_hex(16)
    for key in ("clash_port", "clash_dns_port"):
        if not isinstance(s.get(key), int) or not s[key]:
            s[key] = 20000 + secrets.randbelow(10000)
    return s

def all_users(s):
    migrate_state(s)
    # 第一个是默认用户（顶层凭据，兼容旧版本）；其余在 s["users"]。
    users = [{
        "username": "default",
        "exit": s.get("default_exit", "auto"),
        "uuid": s["uuid"],
        "hy2_password": s["hy2_password"],
        "tunnel_uuid": s.get("tunnel_uuid", ""),
        "profile_secret": s.get("profile_secret", ""),
    }]
    users.extend(s.get("users") or [])
    return users

def find_user(s, username):
    for user in all_users(s):
        if user["username"] == username:
            return user
    return None

def user_state(s, user):
    # 把某个用户的凭据套进状态副本，复用单用户生成逻辑。
    view = dict(s)
    view["uuid"] = user["uuid"]
    view["hy2_password"] = user["hy2_password"]
    view["tunnel_uuid"] = user.get("tunnel_uuid", "")
    view["profile_secret"] = user.get("profile_secret", "")
    if user["username"] != "default":
        view["name"] = s["name"] + "-" + user["username"]
        view["profile_url"] = ""
    return view

def host_for_url(host):
    return "[%s]" % host if ":" in host and not host.startswith("[") else host

def build_links(s):
    host = host_for_url(s["host"])
    name = s["name"]
    vless_q = urlencode({
        "encryption": "none",
        "flow": "xtls-rprx-vision",
        "security": "reality",
        "sni": s["sni"],
        "fp": "chrome",
        "pbk": s["reality_public_key"],
        "sid": s["reality_short_id"],
        "type": "tcp",
        "headerType": "none",
    })
    vless = "vless://%s@%s:%d?%s#%s" % (
        s["uuid"], host, s["reality_port"], vless_q,
        quote(name + "-Reality", safe=""))
    hy2_params = {
        "sni": s["sni"],
        # 不带 insecure=1：身份校验由 pinSHA256 证书指纹锁定完成，
        # 带 insecure 会让 v2rayN 等客户端报 AllowInsecure 不安全配置警告。
        "pinSHA256": s["cert_sha256"],
        "obfs": "salamander",
        "obfs-password": s["hy2_obfs_password"],
    }
    if s.get("bandwidth_mbps"):
        hy2_params["up"] = str(s["bandwidth_mbps"])
        hy2_params["down"] = str(s["bandwidth_mbps"])
    hy2 = "hysteria2://%s@%s:%d/?%s#%s" % (
        quote(s["hy2_password"], safe=""), host, s["hy2_port"],
        urlencode(hy2_params), quote(name + "-Hysteria2", safe=""))
    tunnel = None
    if s.get("tunnel_host"):
        tunnel_q = urlencode({
            "encryption": "none",
            "security": "tls",
            "sni": s["tunnel_host"],
            "fp": "chrome",
            "type": "ws",
            "host": s["tunnel_host"],
            "path": s["tunnel_path"],
        })
        tunnel = "vless://%s@%s:443?%s#%s" % (
            s["tunnel_uuid"], s["tunnel_host"], tunnel_q,
            quote(name + "-Tunnel", safe=""))
    return vless, hy2, tunnel

def server_config(s, cert_path, key_path):
    hy2 = {
        "type": "hysteria2",
        "tag": "hysteria2-in",
        "listen": "::",
        "listen_port": s["hy2_port"],
        "obfs": {"type": "salamander", "password": s["hy2_obfs_password"]},
        "users": [{"name": u["username"], "password": u["hy2_password"]}
                  for u in all_users(s)],
        "tls": {
            "enabled": True,
            "server_name": s["sni"],
            "alpn": ["h3"],
            "certificate_path": cert_path,
            "key_path": key_path,
        },
        "masquerade": {
            "type": "proxy",
            "url": "https://" + s["sni"],
            "rewrite_host": True,
        },
    }
    if s.get("bandwidth_mbps"):
        hy2["up_mbps"] = s["bandwidth_mbps"]
        hy2["down_mbps"] = s["bandwidth_mbps"]
    else:
        # 不设置带宽并忽略客户端带宽 => 使用 BBR，行为更接近普通 QUIC。
        hy2["ignore_client_bandwidth"] = True

    rules = [{"ip_is_private": True, "action": "reject"}]
    if not s.get("allow_smtp"):
        rules.append({"port": [25, 465, 587], "action": "reject"})
    if s.get("warp_enabled"):
        # 先把域名解析成 IP 才能按地址族分流；原生缺失的地址族走 WARP，
        # 另一族保持原生直连。双栈原生时按旧行为让 IPv4 走 WARP。
        rules.append({"action": "resolve"})
        # 按用户出口：warp=全部走 WARP；direct=原生直连（缺失族仍走 WARP 补齐）；
        # auto=跟随服务器全局设置（下面的规则）。
        warp_users = [u["username"] for u in all_users(s)
                      if u.get("exit") == "warp"]
        direct_users = [u["username"] for u in all_users(s)
                        if u.get("exit") == "direct"]
        if warp_users:
            rules.append({"auth_user": warp_users, "action": "route",
                          "outbound": "warp-out"})
        if direct_users:
            if s.get("dns_strategy") == "ipv4_only":
                rules.append({"auth_user": direct_users,
                              "ip_cidr": ["::/0"], "action": "route",
                              "outbound": "warp-out"})
            elif s.get("dns_strategy") == "ipv6_only":
                rules.append({"auth_user": direct_users,
                              "ip_cidr": ["0.0.0.0/0"], "action": "route",
                              "outbound": "warp-out"})
            rules.append({"auth_user": direct_users, "action": "route",
                          "outbound": "direct"})
        if s.get("warp_all"):
            rules.append({"ip_cidr": ["0.0.0.0/0", "::/0"], "action": "route",
                          "outbound": "warp-out"})
        elif s.get("dns_strategy") == "ipv4_only":
            rules.append({"ip_cidr": ["::/0"], "action": "route",
                          "outbound": "warp-out"})
        else:
            rules.append({"ip_cidr": ["0.0.0.0/0"], "action": "route",
                          "outbound": "warp-out"})
    elif s.get("dns_strategy") == "ipv4_only":
        # 无对应地址族出口且无 WARP 时快速拒绝，让客户端回退另一族。
        rules.append({"ip_cidr": ["::/0"], "action": "reject"})
    elif s.get("dns_strategy") == "ipv6_only":
        rules.append({"ip_cidr": ["0.0.0.0/0"], "action": "reject"})

    inbounds = [
            {
                "type": "vless",
                "tag": "vless-reality-in",
                "listen": "::",
                "listen_port": s["reality_port"],
                "users": [{
                    "name": u["username"],
                    "uuid": u["uuid"],
                    "flow": "xtls-rprx-vision",
                } for u in all_users(s)],
                "tls": {
                    "enabled": True,
                    "server_name": s["sni"],
                    "reality": {
                        "enabled": True,
                        "handshake": {
                            "server": s["sni"],
                            "server_port": 443,
                        },
                        "private_key": s["reality_private_key"],
                        "short_id": [s["reality_short_id"]],
                        "max_time_difference": "1m",
                    },
                },
            },
            hy2,
        ]
    if s.get("tunnel_host"):
        # Tunnel 备用入站只监听本机，cloudflared 从本机转发进来，
        # 不对外开放端口，客户端只看到 Cloudflare 域名。
        inbounds.append({
            "type": "vless",
            "tag": "vless-tunnel-in",
            "listen": "127.0.0.1",
            # tunnel_port 由本机网关监听（同时提供 sing-box 配置下载），
            # WebSocket 流量转发到 tunnel_port+1 的这个入站。
            "listen_port": s["tunnel_port"] + 1,
            "users": [{"name": u["username"], "uuid": u["tunnel_uuid"]}
                      for u in all_users(s)],
            "transport": {
                "type": "ws",
                "path": s["tunnel_path"],
                "headers": {"Host": s["tunnel_host"]},
            },
        })
    config = {
        "log": {"level": "info", "timestamp": True},
        "inbounds": inbounds,
        "outbounds": [{"type": "direct", "tag": "direct"}],
        "route": {"rules": rules, "final": "direct"},
    }
    if s.get("warp_enabled"):
        reserved = [int(x) for x in str(s.get("warp_reserved", "")).split(",") if x != ""]
        config["endpoints"] = [{
            "type": "wireguard",
            "tag": "warp-out",
            "mtu": 1280,
            "address": [s["warp_address4"] + "/32", s["warp_address6"] + "/128"],
            "private_key": s["warp_private_key"],
            "peers": [{
                "address": s["warp_endpoint"],
                "port": 2408,
                "public_key": s["warp_peer_public_key"],
                "allowed_ips": ["0.0.0.0/0", "::/0"],
                "persistent_keepalive_interval": 25,
                "reserved": reserved,
            }],
        }]
    return config

def client_outbounds(s, cert_pem):
    vless = {
        "type": "vless",
        "tag": "vless-reality",
        "server": s["host"],
        "server_port": s["reality_port"],
        "uuid": s["uuid"],
        "flow": "xtls-rprx-vision",
        "tls": {
            "enabled": True,
            "server_name": s["sni"],
            "utls": {"enabled": True, "fingerprint": "chrome"},
            "reality": {
                "enabled": True,
                "public_key": s["reality_public_key"],
                "short_id": s["reality_short_id"],
            },
        },
    }
    hy2 = {
        "type": "hysteria2",
        "tag": "hysteria2",
        "server": s["host"],
        "server_port": s["hy2_port"],
        "obfs": {"type": "salamander", "password": s["hy2_obfs_password"]},
        "password": s["hy2_password"],
        "tls": {
            "enabled": True,
            "server_name": s["sni"],
            "alpn": ["h3"],
            # 内嵌服务端自签证书本身做精确校验，不使用 insecure。
            "certificate": cert_pem,
        },
    }
    if s.get("bandwidth_mbps"):
        hy2["up_mbps"] = s["bandwidth_mbps"]
        hy2["down_mbps"] = s["bandwidth_mbps"]
    tunnel = None
    if s.get("tunnel_host"):
        tunnel = {
            "type": "vless",
            "tag": "vless-tunnel",
            "server": s["tunnel_host"],
            "server_port": 443,
            "uuid": s["tunnel_uuid"],
            "tls": {
                "enabled": True,
                "server_name": s["tunnel_host"],
                "utls": {"enabled": True, "fingerprint": "chrome"},
            },
            "transport": {
                "type": "ws",
                "path": s["tunnel_path"],
                "headers": {"Host": s["tunnel_host"]},
            },
        }
    return vless, hy2, tunnel

def effective_dns_strategy(s):
    # WARP 能补齐原生缺失的地址族，客户端无需单栈限制。
    if s.get("warp_enabled"):
        return ""
    return s.get("dns_strategy") or ""

def singbox_client_config(s, cert_pem):
    vless, hy2, tunnel = client_outbounds(s, cert_pem)
    selector = ["auto", "vless-reality", "hysteria2"]
    extra = []
    if tunnel:
        selector.append("vless-tunnel")
        extra.append(tunnel)
    selector.append("direct")
    return {
        "log": {"level": "info", "timestamp": True},
        "dns": dict(
            {
                "servers": [
                    # detour 走代理：手机本地网络直连 8.8.8.8:853 常被封，
                    # 不写 detour 时 DNS 会绕过代理直连而失败。
                    {"type": "tls", "tag": "remote", "server": "8.8.8.8",
                     "detour": "proxy"},
                    {"type": "local", "tag": "local"},
                ],
                "final": "remote",
            },
            **({"strategy": effective_dns_strategy(s)}
               if effective_dns_strategy(s) else {}),
        ),
        "inbounds": [{
            "type": "tun",
            "tag": "tun-in",
            # 服务器无 IPv6 出口时 TUN 不分配 IPv6 地址，迫使应用走 IPv4；
            # 否则应用拿到 AAAA 后直连 IPv6 目标，DNS 策略也拦不住。
            "address": (["172.19.0.1/30"] if effective_dns_strategy(s) == "ipv4_only"
                        else ["172.19.0.1/30", "fdfe:dcba:9876::1/126"]),
            "auto_route": True,
            "strict_route": True,
        }],
        "outbounds": [
            {
                "type": "selector",
                "tag": "proxy",
                "outbounds": selector,
                "default": "auto",
            },
            {
                "type": "urltest",
                "tag": "auto",
                "outbounds": ["vless-reality", "hysteria2"],
                "url": "https://www.gstatic.com/generate_204",
                "interval": "3m",
                "tolerance": 50,
            },
            vless,
            hy2,
        ] + extra + [
            {"type": "direct", "tag": "direct"},
        ],
        "route": {
            "rules": [
                {"action": "sniff"},
                {"protocol": "dns", "action": "hijack-dns"},
                {"ip_is_private": True, "outbound": "direct"},
            ] + ([{"ip_cidr": ["::/0"], "action": "reject"}]
                 if effective_dns_strategy(s) == "ipv4_only" else []),
            "final": "proxy",
            "auto_detect_interface": True,
            "default_domain_resolver": "local",
        },
        "experimental": {"cache_file": {"enabled": True}},
    }

def yaml_quote(value):
    return json.dumps(str(value), ensure_ascii=False)

def clash_yaml(s):
    name = s["name"]
    vless_name = name + "-Reality"
    hy2_name = name + "-Hysteria2"
    lines = [
        "# Clash Verge (Mihomo) 本地配置，由 install-sing-box.sh 生成",
        "# 含节点凭据，请勿公开分享。",
        "mixed-port: %d" % s["clash_port"],
        "allow-lan: false",
        "bind-address: 127.0.0.1",
        "mode: rule",
        "log-level: info",
        "ipv6: true",
        "unified-delay: true",
        "tcp-concurrent: true",
        "dns:",
        "  enable: true",
        "  listen: 127.0.0.1:%d" % s["clash_dns_port"],
        "  ipv6: true",
        "  enhanced-mode: fake-ip",
        "  fake-ip-range: 198.18.0.1/16",
        "  fake-ip-filter:",
        "    - \"*.lan\"",
        "    - \"*.local\"",
        "  default-nameserver:",
        "    - 223.5.5.5",
        "    - 119.29.29.29",
        "  proxy-server-nameserver:",
        "    - https://dns.alidns.com/dns-query",
        "    - https://doh.pub/dns-query",
        "  nameserver:",
        "    - https://dns.google/dns-query",
        "    - https://cloudflare-dns.com/dns-query",
        "proxies:",
        "  - name: " + yaml_quote(vless_name),
        "    type: vless",
        "    server: " + yaml_quote(s["host"]),
        "    port: %d" % s["reality_port"],
        "    uuid: " + yaml_quote(s["uuid"]),
        "    network: tcp",
        "    udp: true",
        "    tls: true",
        "    flow: xtls-rprx-vision",
        "    servername: " + yaml_quote(s["sni"]),
        "    client-fingerprint: chrome",
        "    reality-opts:",
        "      public-key: " + yaml_quote(s["reality_public_key"]),
        "      short-id: " + yaml_quote(s["reality_short_id"]),
        "  - name: " + yaml_quote(hy2_name),
        "    type: hysteria2",
        "    server: " + yaml_quote(s["host"]),
        "    port: %d" % s["hy2_port"],
        "    password: " + yaml_quote(s["hy2_password"]),
        "    obfs: salamander",
        "    obfs-password: " + yaml_quote(s["hy2_obfs_password"]),
        "    sni: " + yaml_quote(s["sni"]),
        "    alpn:",
        "      - h3",
        # fingerprint 锁定自签证书，因此不需要 skip-cert-verify。
        "    skip-cert-verify: false",
        "    fingerprint: " + yaml_quote(s["cert_sha256"]),
    ]
    if s.get("bandwidth_mbps"):
        lines.append("    up: \"%d Mbps\"" % s["bandwidth_mbps"])
        lines.append("    down: \"%d Mbps\"" % s["bandwidth_mbps"])
    tunnel_name = name + "-Tunnel"
    if s.get("tunnel_host"):
        lines += [
            "  - name: " + yaml_quote(tunnel_name),
            "    type: vless",
            "    server: " + yaml_quote(s["tunnel_host"]),
            "    port: 443",
            "    uuid: " + yaml_quote(s["tunnel_uuid"]),
            "    network: ws",
            "    udp: true",
            "    tls: true",
            "    servername: " + yaml_quote(s["tunnel_host"]),
            "    client-fingerprint: chrome",
            "    ws-opts:",
            "      path: " + yaml_quote(s["tunnel_path"]),
            "      headers:",
            "        Host: " + yaml_quote(s["tunnel_host"]),
        ]
    lines += [
        "proxy-groups:",
        "  - name: Proxy",
        "    type: select",
        "    proxies:",
        "      - Auto",
        "      - " + yaml_quote(vless_name),
        "      - " + yaml_quote(hy2_name),
    ]
    if s.get("tunnel_host"):
        lines.append("      - " + yaml_quote(tunnel_name))
    lines += [
        "      - DIRECT",
        "  - name: Auto",
        "    type: url-test",
        "    url: https://www.gstatic.com/generate_204",
        "    interval: 180",
        "    tolerance: 50",
        "    proxies:",
        "      - " + yaml_quote(vless_name),
        "      - " + yaml_quote(hy2_name),
        "rules:",
        "  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
        "  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve",
        "  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
        "  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve",
        "  - IP-CIDR6,::1/128,DIRECT,no-resolve",
        "  - IP-CIDR6,fc00::/7,DIRECT,no-resolve",
        "  - IP-CIDR6,fe80::/10,DIRECT,no-resolve",
        "  - MATCH,Proxy",
        "",
    ]
    return "\n".join(lines)

def client_readme(s):
    tunnel_note = ""
    if s.get("tunnel_host"):
        tunnel_note = """
Cloudflare Tunnel 备用节点:
  links.txt 第三行是 Tunnel 节点（VLESS + WebSocket），客户端只看到
  Cloudflare 域名，不暴露服务器 IP。直连 IP 被封时手动切换到它。
"""
    return """客户端导入说明（这些文件含凭据，不要公开分享）
================================================

v2rayN:
  复制 links.txt 的全部行，在 v2rayN 中选择“从剪贴板导入”。
  也可以导入 subscription-base64.txt 的内容作为订阅内容。

Clash Verge:
  方法一（推荐）: 订阅/配置页面新建 Local 本地配置，选择 clash-verge.yaml。
  方法二: 新建 Local 本地配置后用“编辑节点”粘贴 links.txt 的全部行，
          保存后检查 Hysteria2 节点的 fingerprint 是否被完整保留；
          若被丢弃，请改用 clash-verge.yaml。

sing-box 官方客户端:
  在服务器终端运行 sb qr，用 sing-box 客户端
  扫描终端里的黑白块二维码即可导入全部节点（需启用 Tunnel 备用节点）。
  也可以导入 sing-box-client.json 作为本地配置。

{tn}
端口（请在云安全组放行）:
  VLESS REALITY : {rp}/TCP
  Hysteria2     : {hp}/UDP
  Tunnel 备用   : 无需放行任何端口（cloudflared 主动外连）
""".format(rp=s["reality_port"], hp=s["hy2_port"], tn=tunnel_note)

def cmd_render(args):
    # render <state> <server_config_out> <client_dir> <cert_path> <key_path> <cert_pem_file>
    state_path, server_out, client_dir, cert_path, key_path, cert_pem_file = args
    s = load_state(state_path)
    with open(cert_pem_file, "r", encoding="utf-8") as f:
        cert_pem = f.read().strip()
    atomic_write(server_out,
                 json.dumps(server_config(s, cert_path, key_path),
                            ensure_ascii=False, indent=2) + "\n", 0o640)
    for user in all_users(s):
        view = user_state(s, user)
        if user["username"] == "default":
            out_dir = client_dir
        else:
            out_dir = os.path.join(client_dir, "users", user["username"])
        os.makedirs(out_dir, exist_ok=True)
        links = [x for x in build_links(view) if x]
        atomic_write(os.path.join(out_dir, "links.txt"),
                     "\n".join(links) + "\n")
        atomic_write(os.path.join(out_dir, "subscription-base64.txt"),
                     base64.b64encode(("\n".join(links) + "\n").encode()).decode() + "\n")
        atomic_write(os.path.join(out_dir, "clash-verge.yaml"), clash_yaml(view))
        atomic_write(os.path.join(out_dir, "sing-box-client.json"),
                     json.dumps(singbox_client_config(view, cert_pem),
                                ensure_ascii=False, indent=2) + "\n")
        atomic_write(os.path.join(out_dir, "README.txt"), client_readme(view))
        import_link = build_import_link(view)
        if import_link:
            atomic_write(os.path.join(out_dir, "sing-box-import-link.txt"),
                         import_link + "\n")

def build_import_link(s):
    # sing-box 官方客户端只认远程配置导入链接。启用 Tunnel 时配置经
    # 隧道域名下的随机密钥路径提供；否则用用户自备的托管地址。
    if s.get("tunnel_host") and s.get("profile_secret"):
        url = "https://%s/%s" % (s["tunnel_host"], s["profile_secret"])
    elif s.get("profile_url"):
        url = s["profile_url"]
    else:
        return None
    return "sing-box://import-remote-profile?url=%s#%s" % (
        quote(url, safe=""), quote(s["name"], safe=""))

def cmd_links(args):
    s = load_state(args[0])
    username = args[1] if len(args) > 1 else "default"
    user = find_user(s, username)
    if user is None:
        sys.exit("用户不存在: " + username)
    view = user_state(s, user)
    for link in build_links(view):
        if link:
            print(link)
    import_link = build_import_link(view)
    if import_link:
        print(import_link)

def save_state(path, s):
    atomic_write(path, json.dumps(s, ensure_ascii=False, indent=2) + "\n", 0o600)

def new_credentials():
    return {
        "uuid": str(uuid_module.uuid4()),
        "hy2_password": secrets.token_urlsafe(24),
        "tunnel_uuid": str(uuid_module.uuid4()),
        "profile_secret": secrets.token_hex(16),
    }

def cmd_user_list(args):
    s = load_state(args[0])
    for user in all_users(s):
        print(user["username"])

def cmd_user_exit(args):
    # user-exit <state> <username> <auto|direct|warp>
    path, username, mode = args[0], args[1], args[2]
    if mode not in ("auto", "direct", "warp"):
        sys.exit("出口只能是 auto / direct / warp")
    s = load_state(path)
    if username == "default":
        s["default_exit"] = mode
    else:
        for user in s.get("users") or []:
            if user["username"] == username:
                user["exit"] = mode
                break
        else:
            sys.exit("用户不存在: " + username)
    save_state(path, s)

def cmd_user_add(args):
    path, username = args[0], args[1]
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,32}", username) or username == "default":
        sys.exit("用户名只能用字母、数字、下划线和连字符（1-32 位），且不能是 default")
    s = load_state(path)
    if find_user(s, username) is not None:
        sys.exit("用户已存在: " + username)
    entry = {"username": username}
    entry.update(new_credentials())
    s.setdefault("users", []).append(entry)
    save_state(path, s)

def cmd_user_del(args):
    path, username = args[0], args[1]
    if username == "default":
        sys.exit("默认用户不能删除；如需更换其凭据请用 sb rotate")
    s = load_state(path)
    users = s.get("users") or []
    if not any(u["username"] == username for u in users):
        sys.exit("用户不存在: " + username)
    s["users"] = [u for u in users if u["username"] != username]
    save_state(path, s)

def cmd_users_rotate(args):
    path = args[0]
    s = load_state(path)
    for user in s.get("users") or []:
        user.update(new_credentials())
    save_state(path, s)

def cmd_warp_register(args):
    # warp-register <state>：注册免费 WARP 设备并把凭据写入状态（仅存本机）。
    import datetime
    import subprocess
    import tempfile
    import urllib.request
    path = args[0]
    s = load_state(path)
    if s.get("warp_private_key"):
        s["warp_enabled"] = True
        save_state(path, s)
        return
    with tempfile.TemporaryDirectory() as tmp:
        key_file = os.path.join(tmp, "key.pem")
        subprocess.run(["openssl", "genpkey", "-algorithm", "X25519",
                        "-out", key_file], check=True, capture_output=True)
        priv_der = subprocess.run(["openssl", "pkey", "-in", key_file,
                                   "-outform", "DER"], check=True,
                                  capture_output=True).stdout
        pub_der = subprocess.run(["openssl", "pkey", "-in", key_file, "-pubout",
                                  "-outform", "DER"], check=True,
                                 capture_output=True).stdout
    private_key = base64.b64encode(priv_der[-32:]).decode()
    public_key = base64.b64encode(pub_der[-32:]).decode()
    body = {
        "key": public_key,
        "install_id": str(uuid_module.uuid4()),
        "fcm_token": "",
        "tos": datetime.datetime.now(datetime.timezone.utc).strftime(
            "%Y-%m-%dT%H:%M:%S.000Z"),
        "model": "Pixel 7",
        "serial_number": str(uuid_module.uuid4()),
        "locale": "en_US",
        "type": "Android",
    }
    req = urllib.request.Request(
        "https://api.cloudflareclient.com/v0a2158/reg",
        data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json",
                 "User-Agent": "okhttp/3.12.1",
                 "CF-Client-Version": "a-6.10-2158"},
        method="POST")
    with urllib.request.urlopen(req, timeout=30) as resp:
        data = json.load(resp)
    cfg = data.get("config") or {}
    addresses = (cfg.get("interface") or {}).get("addresses") or {}
    peers = cfg.get("peers") or []
    if not addresses.get("v4") or not addresses.get("v6") or not peers:
        sys.exit("WARP 注册响应不完整，请稍后重试")
    peer = peers[0]
    # 用域名端点，让 sing-box 按服务器实际网络解析 IPv4/IPv6。
    endpoint = (peer.get("endpoint") or {}).get("host", "engage.cloudflareclient.com:2408")
    endpoint = endpoint.rsplit(":", 1)[0]
    reserved = list(base64.b64decode(cfg.get("client_id", "")))
    if len(reserved) != 3:
        sys.exit("WARP 注册响应 client_id 异常，请稍后重试")
    s.update({
        "warp_enabled": True,
        "warp_private_key": private_key,
        "warp_address4": addresses["v4"],
        "warp_address6": addresses["v6"],
        "warp_peer_public_key": peer["public_key"],
        "warp_endpoint": endpoint,
        "warp_reserved": ",".join(str(x) for x in reserved),
    })
    save_state(path, s)

def cmd_warp_set(args):
    path = args[0]
    s = load_state(path)
    s["warp_enabled"] = (args[1] == "on")
    if args[1] != "on":
        s["warp_all"] = False
    save_state(path, s)

def cmd_profile_map(args):
    # profile-map <state> <map_out>：密钥路径 -> 配置文件名
    s = load_state(args[0])
    mapping = {}
    for user in all_users(s):
        if user.get("profile_secret"):
            mapping[user["profile_secret"]] = user["username"] + ".json"
    atomic_write(args[1], json.dumps(mapping) + "\n", 0o640)

def cmd_get(args):
    s = load_state(args[0])
    value = s.get(args[1], "")
    if isinstance(value, bool):
        print("1" if value else "0")
    else:
        print(value)

def cmd_set(args):
    # set <state> <key> <value> [key value ...]；数字与布尔自动转换
    path = args[0]
    s = load_state(path) if os.path.exists(path) else {}
    it = iter(args[1:])
    for key in it:
        raw = next(it)
        if key in ("allow_smtp",):
            s[key] = (raw == "true")
        elif key in ("reality_port", "hy2_port", "bandwidth_mbps",
                     "clash_port", "clash_dns_port", "tunnel_port") and raw.isdigit():
            s[key] = int(raw)
        else:
            s[key] = raw
    atomic_write(path, json.dumps(s, ensure_ascii=False, indent=2) + "\n", 0o600)

if __name__ == "__main__":
    cmd, rest = sys.argv[1], sys.argv[2:]
    if cmd == "render":
        cmd_render(rest)
    elif cmd == "links":
        cmd_links(rest)
    elif cmd == "get":
        cmd_get(rest)
    elif cmd == "set":
        cmd_set(rest)
    elif cmd == "user-list":
        cmd_user_list(rest)
    elif cmd == "user-add":
        cmd_user_add(rest)
    elif cmd == "user-del":
        cmd_user_del(rest)
    elif cmd == "user-exit":
        cmd_user_exit(rest)
    elif cmd == "users-rotate":
        cmd_users_rotate(rest)
    elif cmd == "profile-map":
        cmd_profile_map(rest)
    elif cmd == "warp-register":
        cmd_warp_register(rest)
    elif cmd == "warp-set":
        cmd_warp_set(rest)
    else:
        sys.exit("unknown python helper command: " + cmd)
PYEOF
}

state_get() { run_python get "${STATE_FILE}" "$1"; }

# ---------------------------------------------------------------------------
# 软件包安装（SagerNet 官方 APT 仓库）
# ---------------------------------------------------------------------------
apt_install_prereqs() {
  export DEBIAN_FRONTEND=noninteractive
  log "更新软件包索引并安装基础依赖..."
  apt-get -o DPkg::Lock::Timeout=300 update -qq
  apt-get -o DPkg::Lock::Timeout=300 install -y -qq curl ca-certificates gnupg openssl qrencode python3 iproute2 >/dev/null
}

install_singbox_package() {
  export DEBIAN_FRONTEND=noninteractive
  install -d -m 0755 /etc/apt/keyrings
  local tmp_key
  tmp_key="$(mktemp)"
  log "下载并校验 SagerNet 官方仓库签名公钥..."
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 10 https://sing-box.app/gpg.key -o "${tmp_key}"
  local fingerprint
  fingerprint="$(gpg --batch --show-keys --with-colons "${tmp_key}" 2>/dev/null \
    | awk -F: '$1 == "fpr" { print $10; exit }')"
  if [[ "${fingerprint}" != "${APT_KEY_FINGERPRINT}" ]]; then
    if [[ ${OPT_ALLOW_NEW_APT_KEY} -eq 1 ]]; then
      warn "仓库公钥指纹为 ${fingerprint:-未知}，与脚本内置值不同；已按 --allow-new-apt-key 继续。"
    else
      die "仓库公钥指纹不匹配（得到 ${fingerprint:-未知}）。这可能是官方轮换了密钥，也可能是中间人攻击；请先通过官方渠道核实，再加 --allow-new-apt-key 重试。"
    fi
  fi
  # 只导出已验证指纹的那把钥匙，避免文件里混入其他钥匙被 apt 信任。
  local gpg_home
  gpg_home="$(mktemp -d)"
  chmod 700 "${gpg_home}"
  gpg --batch --homedir "${gpg_home}" --import "${tmp_key}" >/dev/null 2>&1 || true
  gpg --batch --homedir "${gpg_home}" --export "${fingerprint}" >"${tmp_key}.bin" 2>/dev/null || true
  rm -rf "${gpg_home}"
  if [[ -s "${tmp_key}.bin" ]]; then
    install -m 0644 "${tmp_key}.bin" "${APT_KEY_FILE}"
  else
    install -m 0644 "${tmp_key}" "${APT_KEY_FILE}"
  fi
  rm -f "${tmp_key}" "${tmp_key}.bin"
  cat >"${APT_SOURCE_FILE}" <<EOF
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: ${APT_KEY_FILE}
EOF
  # umask 077 会让源文件变成 600，apt 的 _apt 用户读不到会报 NO_PUBKEY。
  chmod 0644 "${APT_SOURCE_FILE}"
  # 旧版一键命令留下的 .list 文件会与 .sources 重复，移除以免 apt 警告。
  if [[ -f /etc/apt/sources.list.d/sagernet.list ]] \
     && grep -q 'deb\.sagernet\.org' /etc/apt/sources.list.d/sagernet.list; then
    rm -f /etc/apt/sources.list.d/sagernet.list
  fi
  log "安装/更新 sing-box（官方稳定版）..."
  apt-get -o DPkg::Lock::Timeout=300 update -qq
  apt-get -o DPkg::Lock::Timeout=300 install -y -qq sing-box >/dev/null
  command -v sing-box >/dev/null 2>&1 || die "sing-box 安装后仍未找到可执行文件。"
  log "sing-box 版本：$(sing-box version | head -n 1)"
}

install_cloudflared_package() {
  export DEBIAN_FRONTEND=noninteractive
  install -d -m 0755 /usr/share/keyrings
  local tmp_key
  tmp_key="$(mktemp)"
  log "下载并校验 Cloudflare 官方仓库签名公钥..."
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 10 \
    https://pkg.cloudflare.com/cloudflare-main.gpg -o "${tmp_key}"
  local fingerprint
  fingerprint="$(gpg --batch --show-keys --with-colons "${tmp_key}" 2>/dev/null \
    | awk -F: '$1 == "fpr" { print $10; exit }')"
  if [[ "${fingerprint}" != "${CF_APT_KEY_FINGERPRINT}" ]]; then
    if [[ ${OPT_ALLOW_NEW_APT_KEY} -eq 1 ]]; then
      warn "Cloudflare 仓库公钥指纹为 ${fingerprint:-未知}，与脚本内置值不同；已按 --allow-new-apt-key 继续。"
    else
      rm -f "${tmp_key}"
      die "Cloudflare 仓库公钥指纹不匹配（得到 ${fingerprint:-未知}）。请先通过官方渠道核实，再加 --allow-new-apt-key 重试。"
    fi
  fi
  install -m 0644 "${tmp_key}" "${CF_APT_KEY_FILE}"
  rm -f "${tmp_key}"
  printf 'deb [signed-by=%s] https://pkg.cloudflare.com/cloudflared any main\n' \
    "${CF_APT_KEY_FILE}" >"${CF_APT_SOURCE_FILE}"
  chmod 0644 "${CF_APT_SOURCE_FILE}"
  log "安装/更新 cloudflared（Cloudflare 官方仓库）..."
  apt-get -o DPkg::Lock::Timeout=300 update -qq
  apt-get -o DPkg::Lock::Timeout=300 install -y -qq cloudflared >/dev/null
  command -v cloudflared >/dev/null 2>&1 || die "cloudflared 安装后仍未找到可执行文件。"
  log "cloudflared 版本：$(cloudflared --version 2>/dev/null | head -n 1)"
}

# 写入 cloudflared 的 systemd 服务。token 只放在 600 权限的环境文件里，
# 不出现在命令行和 unit 文件中。
write_cloudflared_service() {
  local token="$1"
  install -d -o root -g "${SERVICE_USER}" -m 0750 "${STATE_DIR}"
  chown root:"${SERVICE_USER}" "${STATE_DIR}"
  chmod 750 "${STATE_DIR}"
  printf '%s\n' "${token}" >"${TUNNEL_TOKEN_FILE}"
  chmod 600 "${TUNNEL_TOKEN_FILE}"
  printf 'TUNNEL_TOKEN=%s\n' "${token}" >"${TUNNEL_ENV_FILE}"
  chmod 600 "${TUNNEL_ENV_FILE}"
  cat >"${TUNNEL_UNIT_FILE}" <<EOF
[Unit]
Description=Cloudflare Tunnel for sing-box backup node
After=network-online.target ${SERVICE_NAME}.service
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=${SERVICE_USER}
EnvironmentFile=${TUNNEL_ENV_FILE}
ExecStart=/usr/bin/cloudflared tunnel --no-autoupdate run
Restart=on-failure
RestartSec=5s
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
CapabilityBoundingSet=
AmbientCapabilities=
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
MemoryDenyWriteExecute=true
LockPersonality=true
RestrictRealtime=true
RestrictSUIDSGID=true

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "${TUNNEL_UNIT_FILE}"
  systemctl daemon-reload
  systemctl enable "${TUNNEL_SERVICE_NAME}" >/dev/null 2>&1 || true
  systemctl restart "${TUNNEL_SERVICE_NAME}"
}

remove_cloudflared_service() {
  systemctl disable --now "${TUNNEL_SERVICE_NAME}" >/dev/null 2>&1 || true
  rm -f "${TUNNEL_UNIT_FILE}" "${TUNNEL_ENV_FILE}" "${TUNNEL_TOKEN_FILE}"
  systemctl daemon-reload >/dev/null 2>&1 || true
}

# 本机网关：监听 127.0.0.1:tunnel_port，cloudflared 转发到这里。
# - WebSocket 升级请求转发到 tunnel_port+1 的 sing-box Tunnel 入站
# - GET /<某用户的 profile_secret> 返回该用户的 sing-box 客户端配置
# - 其他请求一律 404
write_profile_gateway() {
  local tunnel_port="$1"
  install -d -o root -g "${SERVICE_USER}" -m 0750 "${STATE_DIR}"
  chown root:"${SERVICE_USER}" "${STATE_DIR}"
  chmod 750 "${STATE_DIR}"
  cat >"${PROFILE_GATEWAY_FILE}" <<'PYEOF'
#!/usr/bin/env python3
import json, os, socket, socketserver, sys, threading

LISTEN_PORT = int(sys.argv[1])
BACKEND_PORT = int(sys.argv[2])
MAP_FILE = sys.argv[3]
PROFILES_DIR = sys.argv[4]

def relay(a, b):
    try:
        while True:
            data = a.recv(65536)
            if not data:
                break
            b.sendall(data)
    except OSError:
        pass
    finally:
        for s in (a, b):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(30)
        buf = b""
        try:
            while b"\r\n\r\n" not in buf and len(buf) < 65536:
                chunk = self.request.recv(4096)
                if not chunk:
                    return
                buf += chunk
        except OSError:
            return
        head, _, rest = buf.partition(b"\r\n\r\n")
        lines = head.decode("iso-8859-1", "replace").split("\r\n")
        parts = lines[0].split(" ") if lines else []
        method = parts[0] if parts else ""
        path = parts[1] if len(parts) > 1 else ""
        headers = {}
        for line in lines[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                headers[k.strip().lower()] = v.strip().lower()
        if headers.get("upgrade") == "websocket":
            try:
                backend = socket.create_connection(("127.0.0.1", BACKEND_PORT), timeout=10)
            except OSError:
                self.request.sendall(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
                return
            backend.sendall(head + b"\r\n\r\n" + rest)
            self.request.settimeout(None)
            backend.settimeout(None)
            t = threading.Thread(target=relay, args=(self.request, backend), daemon=True)
            t.start()
            relay(backend, self.request)
            return
        if method == "GET" and path.startswith("/"):
            body = None
            try:
                with open(MAP_FILE, "r", encoding="utf-8") as f:
                    mapping = json.load(f)
                filename = mapping.get(path[1:])
                if filename and "/" not in filename:
                    with open(os.path.join(PROFILES_DIR, filename), "rb") as f:
                        body = f.read()
            except (OSError, ValueError):
                body = None
            if body is not None:
                resp = (b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                        b"Cache-Control: no-store\r\nContent-Length: " +
                        str(len(body)).encode() + b"\r\n\r\n" + body)
                self.request.sendall(resp)
                return
        self.request.sendall(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")

class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True

Server(("127.0.0.1", LISTEN_PORT), Handler).serve_forever()
PYEOF
  chown root:"${SERVICE_USER}" "${PROFILE_GATEWAY_FILE}"
  chmod 640 "${PROFILE_GATEWAY_FILE}"
  cat >"${PROFILE_UNIT_FILE}" <<EOF
[Unit]
Description=sing-box profile gateway for Cloudflare Tunnel
After=network.target ${SERVICE_NAME}.service
StartLimitIntervalSec=0

[Service]
Type=simple
User=${SERVICE_USER}
ExecStart=/usr/bin/python3 ${PROFILE_GATEWAY_FILE} ${tunnel_port} $((tunnel_port + 1)) ${PROFILE_MAP_FILE} ${PROFILES_DIR}
Restart=on-failure
RestartSec=5s
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
CapabilityBoundingSet=
AmbientCapabilities=
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
MemoryDenyWriteExecute=true
LockPersonality=true
RestrictRealtime=true
RestrictSUIDSGID=true

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "${PROFILE_UNIT_FILE}"
  systemctl daemon-reload
  systemctl enable "${PROFILE_SERVICE_NAME}" >/dev/null 2>&1 || true
  systemctl restart "${PROFILE_SERVICE_NAME}"
}

remove_profile_gateway() {
  systemctl disable --now "${PROFILE_SERVICE_NAME}" >/dev/null 2>&1 || true
  rm -f "${PROFILE_UNIT_FILE}" "${PROFILE_GATEWAY_FILE}" "${PROFILE_COPY_FILE}" "${PROFILE_MAP_FILE}"
  rm -rf "${PROFILES_DIR}"
  systemctl daemon-reload >/dev/null 2>&1 || true
}

# 把每个用户的客户端配置同步到网关可读目录，并生成密钥路径映射。
sync_profiles() {
  install -d -o root -g "${SERVICE_USER}" -m 0750 "${STATE_DIR}" "${PROFILES_DIR}"
  find "${PROFILES_DIR}" -mindepth 1 -delete 2>/dev/null || true
  chown root:"${SERVICE_USER}" "${STATE_DIR}" "${PROFILES_DIR}"
  chmod 750 "${STATE_DIR}" "${PROFILES_DIR}"
  local username src
  while IFS= read -r username; do
    if [[ "${username}" == "default" ]]; then
      src="${CLIENT_DIR}/sing-box-client.json"
    else
      src="${CLIENT_DIR}/users/${username}/sing-box-client.json"
    fi
    [[ -f "${src}" ]] && install -o root -g "${SERVICE_USER}" -m 0640 \
      "${src}" "${PROFILES_DIR}/${username}.json"
  done < <(run_python user-list "${STATE_FILE}")
  run_python profile-map "${STATE_FILE}" "${PROFILE_MAP_FILE}"
  chown root:"${SERVICE_USER}" "${PROFILE_MAP_FILE}" 2>/dev/null || true
  chmod 640 "${PROFILE_MAP_FILE}"
}

# 验证 Tunnel 备用节点：cloudflared 在运行，且经 Cloudflare 域名能完成
# WebSocket 升级（101）。失败只警告，不影响直连节点。
verify_tunnel() {
  local tunnel_host="$1" tunnel_path="$2" i code
  if ! systemctl is-active --quiet "${TUNNEL_SERVICE_NAME}"; then
    warn "cloudflared 未在运行，Tunnel 备用节点不可用。查看日志：journalctl -u ${TUNNEL_SERVICE_NAME} -n 50 --no-pager"
    return 1
  fi
  for i in 1 2 3 4 5 6 7 8 9 10; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
      -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
      -H 'Sec-WebSocket-Version: 13' \
      -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
      "https://${tunnel_host}${tunnel_path}" 2>/dev/null || true)"
    if [[ "${code}" == "101" ]]; then
      log "Tunnel 备用节点验证通过：https://${tunnel_host} 已连通到本机入站。"
      return 0
    fi
    sleep 3
  done
  warn "Tunnel 备用节点暂未验证通过（最后 HTTP 状态 ${code:-无响应}）。请确认 Cloudflare 隧道后台的公开主机名 ${tunnel_host} 指向 http://localhost:$(state_get tunnel_port)，且 token 正确；直连节点不受影响。"
  return 1
}

# ---------------------------------------------------------------------------
# 主机地址与 REALITY 目标站点
# ---------------------------------------------------------------------------
detect_public_ipv4() {
  local url ip
  for url in https://api.ipify.org https://icanhazip.com https://ifconfig.me/ip; do
    ip="$(curl -4 -fsSL --max-time 8 "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      printf '%s\n' "${ip}"
      return 0
    fi
  done
  return 1
}

detect_public_ipv6() {
  local url ip
  for url in https://api6.ipify.org https://icanhazip.com https://ifconfig.me/ip; do
    ip="$(curl -6 -fsSL --max-time 8 "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "${ip}" == *":"* && "${ip}" =~ ^[0-9A-Fa-f:]+$ ]]; then
      printf '%s\n' "${ip}"
      return 0
    fi
  done
  return 1
}

check_sni_target() {
  # REALITY 目标需支持 TLS 1.3 并协商 h2；实测通过才使用。
  local sni="$1" out
  out="$(echo | timeout 10 openssl s_client -connect "${sni}:443" \
        -servername "${sni}" -alpn h2 2>/dev/null || true)"
  grep -qiE 'Protocol[[:space:]]*:[[:space:]]*TLSv1\.3' <<<"${out}" \
    && grep -qiE 'ALPN protocol:[[:space:]]*h2' <<<"${out}"
}

pick_sni() {
  local candidates=(
    addons.mozilla.org
    www.microsoft.com
    www.apple.com
    dl.google.com
    www.amazon.com
    www.bing.com
  )
  local shuffled sni
  shuffled="$(printf '%s\n' "${candidates[@]}" | shuf)"
  while IFS= read -r sni; do
    printf '[+] 实测 REALITY 目标站点 %s ...\n' "${sni}" >&2
    if check_sni_target "${sni}"; then
      printf '%s\n' "${sni}"
      return 0
    fi
    warn "${sni} 未通过 TLS 1.3 / h2 实测，换下一个。"
  done <<<"${shuffled}"
  return 1
}

# ---------------------------------------------------------------------------
# Hysteria2 自签证书（ECDSA P-256，SAN = SNI，指纹锁定校验）
# ---------------------------------------------------------------------------
generate_cert() {
  local sni="$1" cert_out="$2" key_out="$3"
  openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -days 3650 -keyout "${key_out}" -out "${cert_out}" \
    -subj "/CN=${sni}" \
    -addext "subjectAltName=DNS:${sni}" \
    -addext "basicConstraints=critical,CA:FALSE" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=serverAuth" >/dev/null 2>&1 \
    || die "生成 Hysteria2 证书失败。"
  chmod 640 "${cert_out}" "${key_out}"
}

cert_fingerprint() {
  openssl x509 -in "$1" -noout -fingerprint -sha256 \
    | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f'
}

# ---------------------------------------------------------------------------
# 系统优化与防火墙
# ---------------------------------------------------------------------------
apply_sysctl() {
  [[ ${OPT_NO_SYSCTL} -eq 1 ]] && { warn "已按 --no-sysctl 跳过网络优化。"; return 0; }
  local bbr_line=""
  if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null \
     || modprobe tcp_bbr 2>/dev/null; then
    bbr_line="net.ipv4.tcp_congestion_control = bbr"
  else
    warn "当前内核不支持 BBR，跳过拥塞控制设置（不影响代理使用）。"
  fi
  cat >"${SYSCTL_FILE}" <<EOF
# 由 install-sing-box.sh 生成：代理服务器网络优化
net.core.default_qdisc = fq
${bbr_line}
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.rmem_default = 8388608
net.core.wmem_default = 8388608
net.ipv4.tcp_rmem = 4096 87380 67108864
net.ipv4.tcp_wmem = 4096 65536 67108864
net.core.somaxconn = 8192
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
fs.file-max = 1048576
EOF
  sysctl -p "${SYSCTL_FILE}" >/dev/null 2>&1 \
    || warn "部分 sysctl 参数应用失败（常见于容器/LXC 环境），已忽略。"
  log "已写入网络优化：${SYSCTL_FILE}"
}

firewall_allow() {
  local reality_port="$1" hy2_port="$2"
  [[ ${OPT_NO_FIREWALL} -eq 1 ]] && { warn "已按 --no-firewall 跳过本机防火墙配置。"; return 0; }
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; then
    ufw allow "${reality_port}/tcp" comment 'sing-box VLESS REALITY' >/dev/null
    ufw allow "${hy2_port}/udp" comment 'sing-box Hysteria2' >/dev/null
    log "已在 ufw 放行 ${reality_port}/TCP 与 ${hy2_port}/UDP。"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="${reality_port}/tcp" >/dev/null
    firewall-cmd --permanent --add-port="${hy2_port}/udp" >/dev/null
    firewall-cmd --reload >/dev/null
    log "已在 firewalld 放行 ${reality_port}/TCP 与 ${hy2_port}/UDP。"
  else
    warn "未检测到启用中的 ufw/firewalld，未修改本机防火墙；如有 nftables/iptables 规则或云安全组，请手动放行 ${reality_port}/TCP 与 ${hy2_port}/UDP。"
  fi
}

firewall_remove() {
  local reality_port="$1" hy2_port="$2"
  [[ -n "${reality_port}" || -n "${hy2_port}" ]] || return 0
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; then
    [[ -n "${reality_port}" ]] && ufw delete allow "${reality_port}/tcp" >/dev/null 2>&1 || true
    [[ -n "${hy2_port}" ]] && ufw delete allow "${hy2_port}/udp" >/dev/null 2>&1 || true
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    [[ -n "${reality_port}" ]] && firewall-cmd --permanent --remove-port="${reality_port}/tcp" >/dev/null 2>&1 || true
    [[ -n "${hy2_port}" ]] && firewall-cmd --permanent --remove-port="${hy2_port}/udp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi
}

# ---------------------------------------------------------------------------
# systemd 服务加固
# ---------------------------------------------------------------------------
ensure_service_user() {
  if ! id "${SERVICE_USER}" >/dev/null 2>&1; then
    useradd --system --home-dir /var/lib/sing-box \
      --shell /usr/sbin/nologin "${SERVICE_USER}" \
      || die "创建系统用户 ${SERVICE_USER} 失败。"
  fi
  install -d -o "${SERVICE_USER}" -g "${SERVICE_USER}" -m 0700 /var/lib/sing-box
  install -d -o root -g "${SERVICE_USER}" -m 0750 "${CONFIG_DIR}"
}

write_service_override() {
  local reality_port="$1" hy2_port="$2" bin capabilities=""
  # 优先 apt 包的 /usr/bin/sing-box：旧手动安装的 /usr/local/bin 版本会
  # 遮蔽新版，导致服务一直跑旧内核（甲骨文 1.14.7 遮蔽 1.14.9 实测）。
  if [[ -x /usr/bin/sing-box ]]; then
    bin="/usr/bin/sing-box"
  else
    bin="$(command -v sing-box)"
  fi
  # 非常用高端口不需要任何特权；只有用户指定了 <1024 端口时才授予绑定能力。
  if (( reality_port < 1024 || hy2_port < 1024 )); then
    capabilities="CAP_NET_BIND_SERVICE"
  fi
  install -d -m 0755 "${OVERRIDE_DIR}"
  cat >"${OVERRIDE_FILE}" <<EOF
# 由 install-sing-box.sh 生成：专用用户 + systemd 沙箱加固
[Unit]
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
User=${SERVICE_USER}
Group=${SERVICE_USER}
UMask=0077
WorkingDirectory=/var/lib/sing-box
ExecStart=
ExecStart=${bin} -D /var/lib/sing-box run -c ${CONFIG_FILE}
ExecStartPre=${bin} check -c ${CONFIG_FILE}
Restart=on-failure
RestartSec=5s
TimeoutStopSec=15s
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
ProtectClock=true
ProtectHostname=true
LockPersonality=true
MemoryDenyWriteExecute=true
RestrictRealtime=true
RestrictSUIDSGID=true
RemoveIPC=true
SystemCallArchitectures=native
CapabilityBoundingSet=${capabilities}
AmbientCapabilities=${capabilities}
ReadWritePaths=/var/lib/sing-box
EOF
  chmod 0644 "${OVERRIDE_FILE}"
  systemctl daemon-reload
}

verify_listening() {
  local reality_port="$1" hy2_port="$2" tries=0
  while (( tries < 20 )); do
    if systemctl is-active --quiet "${SERVICE_NAME}" \
       && ss -H -lnt "sport = :${reality_port}" | grep -q . \
       && ss -H -lnu "sport = :${hy2_port}" | grep -q .; then
      return 0
    fi
    sleep 0.5
    tries=$((tries + 1))
  done
  return 1
}

backup_existing() {
  install -d -m 0700 "${BACKUP_DIR}"
  local stamp
  stamp="$(date +%Y%m%d-%H%M%S)"
  if [[ -f "${CONFIG_FILE}" ]]; then cp -a "${CONFIG_FILE}" "${BACKUP_DIR}/config-${stamp}.json"; fi
  if [[ -f "${STATE_FILE}" ]]; then cp -a "${STATE_FILE}" "${BACKUP_DIR}/state-${stamp}.json"; fi
  if [[ -f "${CERT_FILE}" ]]; then cp -a "${CERT_FILE}" "${BACKUP_DIR}/cert-${stamp}.pem"; fi
  if [[ -f "${KEY_FILE}" ]]; then cp -a "${KEY_FILE}" "${BACKUP_DIR}/key-${stamp}.pem"; fi
  chmod 600 "${BACKUP_DIR}"/* 2>/dev/null || true
  # 只保留最近 40 个备份文件，避免含凭据的历史副本无限累积。
  { ls -t "${BACKUP_DIR}"/* 2>/dev/null || true; } | tail -n +41 | while IFS= read -r old; do
    rm -f "${old}"
  done
  return 0
}

print_summary() {
  local links
  links="$(run_python links "${STATE_FILE}")"
  echo
  echo "=================================================================="
  echo " sing-box（$(systemctl is-active "${SERVICE_NAME}" 2>/dev/null || echo unknown)）：VLESS REALITY $(state_get reality_port)/TCP + Hysteria2 $(state_get hy2_port)/UDP"
  echo " 请确认云安全组/本机防火墙已放行以上两个端口。"
  echo "=================================================================="
  echo
  echo "节点链接（v2rayN 从剪贴板导入；Clash Verge 本地配置编辑节点粘贴）:"
  grep -v '^sing-box://' <<<"${links}" || true
  if grep -q '^sing-box://' <<<"${links}"; then
    echo
    echo "sing-box 远程配置导入链接:"
    grep '^sing-box://' <<<"${links}"
  fi
  if [[ -n "$(state_get tunnel_host)" ]]; then
    echo
    echo "Tunnel 备用节点：$(state_get tunnel_host)（cloudflared: $(systemctl is-active "${TUNNEL_SERVICE_NAME}" 2>/dev/null || echo unknown)）"
  fi
  echo
  echo "服务状态：sing-box $(systemctl is-active "${SERVICE_NAME}" 2>/dev/null || echo unknown)"
  echo "用户：$(run_python user-list "${STATE_FILE}" | paste -sd ', ' -)"
  if [[ "$(state_get warp_enabled)" == "1" ]]; then
    echo "WARP 出口：已启用（IPv4 网站走 WARP，IPv6 直连）"
  else
    echo "WARP 出口：未启用（开启: sb warp on）"
  fi
  echo
  echo "客户端文件目录：${CLIENT_DIR}（含凭据，权限已收紧）"
  echo "  links.txt / subscription-base64.txt / clash-verge.yaml / sing-box-client.json"
  echo
  echo "常用操作：sb qr（导入二维码）/ sb warp on|off / sb user add <名称> / sb rotate（轮换凭据）"
  echo "脚本版本：${SCRIPT_VERSION}（链接含凭据，不要截图分享）"
}

# 软件包自带的空配置（无入站）可以直接覆盖，不必打扰用户确认。
config_is_trivial() {
  python3 - "${CONFIG_FILE}" <<'PY'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    sys.exit(1)
sys.exit(0 if isinstance(data, dict) and not data.get("inbounds") else 1)
PY
}

# ---------------------------------------------------------------------------
# install / rotate 主流程
# ---------------------------------------------------------------------------
do_install() {
  check_os
  acquire_lock
  local have_state=0
  [[ -f "${STATE_FILE}" ]] && have_state=1
  if [[ ${have_state} -eq 0 && -f "${CONFIG_FILE}" && -s "${CONFIG_FILE}" ]] \
     && ! config_is_trivial; then
    warn "检测到已有的 ${CONFIG_FILE}，且不是本脚本生成的配置。"
    confirm "继续将备份并覆盖它，是否继续？" || die "已取消，未修改现有配置。"
  fi
  if [[ ${ROTATE} -eq 1 ]]; then
    [[ ${have_state} -eq 1 ]] || die "尚未安装，无法轮换；请先运行 install。"
    confirm "轮换将更换全部端口与凭据，旧链接/二维码立即失效，是否继续？" \
      || die "已取消轮换。"
  fi
  apt_install_prereqs
  install_singbox_package
  ensure_service_user
  install -d -o root -g "${SERVICE_USER}" -m 0750 "${STATE_DIR}"
  chown root:"${SERVICE_USER}" "${STATE_DIR}"
  chmod 750 "${STATE_DIR}"
  install -d -o root -g root -m 0700 "${BACKUP_DIR}"

  # ---- 确定 host / name / sni ----
  local host="${OPT_HOST}" name="${OPT_NAME}" sni="${OPT_SNI}"
  if [[ -z "${host}" && ${have_state} -eq 1 ]]; then host="$(state_get host)"; fi
  if [[ -z "${host}" ]]; then
    host="$(detect_public_ipv4 || true)"
    if [[ -n "${host}" ]]; then
      log "探测到公网 IPv4：${host}（如服务器在 NAT 后或有域名，请用 --host 覆盖）"
    else
      # 纯 IPv6 服务器没有公网 IPv4，改探测 IPv6。
      host="$(detect_public_ipv6 || true)"
      [[ -n "${host}" ]] || die "自动探测公网 IP 失败，请用 --host 指定域名或 IP。"
      log "未探测到公网 IPv4，改用公网 IPv6：${host}（客户端网络需支持 IPv6）"
    fi
  fi
  # 允许 --host 带方括号的 IPv6 写法，统一去掉方括号存储。
  host="${host#[}"
  host="${host%]}"
  validate_host "${host}"

  if [[ -z "${name}" && ${have_state} -eq 1 ]]; then name="$(state_get name)"; fi
  if [[ -z "${name}" ]]; then
    name="$(hostname -s 2>/dev/null | tr -cd 'A-Za-z0-9._-' || true)"
    [[ -n "${name}" ]] || name="sing-box"
  fi
  [[ "${name}" =~ ^[A-Za-z0-9._-]{1,32}$ ]] \
    || die "节点名只能用字母、数字、点、下划线和连字符（1-32 位）：${name}"

  local old_sni=""
  [[ ${have_state} -eq 1 ]] && old_sni="$(state_get sni)"
  if [[ -z "${sni}" ]]; then
    if [[ ${have_state} -eq 1 && ${ROTATE} -eq 0 ]]; then
      sni="${old_sni}"
    elif [[ ${ROTATE} -eq 1 && -n "${old_sni}" ]]; then
      sni="${old_sni}"
    else
      sni="$(pick_sni)" || die "候选 REALITY 目标站点均未通过实测；请检查服务器出站网络，或用 --sni 指定并加 --skip-sni-check。"
      log "已选择 REALITY 目标 / Hysteria2 SNI：${sni}"
    fi
  fi
  validate_sni "${sni}"
  if [[ ${OPT_SKIP_SNI_CHECK} -eq 0 && "${sni}" != "${old_sni}" ]]; then
    check_sni_target "${sni}" \
      || die "SNI ${sni} 未通过 TLS 1.3 / h2 实测，不适合做 REALITY 目标；换一个域名，或确认无误后加 --skip-sni-check。"
  fi

  # ---- 确定端口 ----
  local reality_port="${OPT_REALITY_PORT}" hy2_port="${OPT_HY2_PORT}"
  local old_reality_port="" old_hy2_port=""
  if [[ ${have_state} -eq 1 ]]; then
    old_reality_port="$(state_get reality_port)"
    old_hy2_port="$(state_get hy2_port)"
  fi
  if [[ ${ROTATE} -eq 1 ]]; then
    reality_port="$(random_free_port)"
    hy2_port="$(random_free_port "${reality_port}")"
  else
    if [[ -z "${reality_port}" && -n "${old_reality_port}" ]]; then
      reality_port="${old_reality_port}"
    elif [[ -z "${reality_port}" ]]; then
      reality_port="$(random_free_port)"
    fi
    if [[ -z "${hy2_port}" && -n "${old_hy2_port}" ]]; then
      hy2_port="${old_hy2_port}"
    elif [[ -z "${hy2_port}" ]]; then
      hy2_port="$(random_free_port "${reality_port}")"
    fi
  fi
  validate_port "${reality_port}" "VLESS"
  validate_port "${hy2_port}" "Hysteria2"
  [[ "${reality_port}" != "${hy2_port}" ]] || die "两个端口不能相同。"
  # 新指定/新生成的端口需确认空闲；沿用旧端口时服务本身可能正占用它。
  if [[ "${reality_port}" != "${old_reality_port}" ]] && port_in_use "${reality_port}"; then
    die "端口 ${reality_port} 已被占用，请换一个。"
  fi
  if [[ "${hy2_port}" != "${old_hy2_port}" ]] && port_in_use "${hy2_port}"; then
    die "端口 ${hy2_port} 已被占用，请换一个。"
  fi
  if (( reality_port < 1024 || hy2_port < 1024 )); then
    warn "你指定了特权端口（<1024）；脚本会为服务授予 CAP_NET_BIND_SERVICE。"
  fi

  # ---- 确定凭据 ----
  local uuid="" priv="" pub="" short_id="" hy2_pass="" obfs_pass=""
  local clash_port="" clash_dns_port=""
  if [[ ${have_state} -eq 1 && ${ROTATE} -eq 0 ]]; then
    uuid="$(state_get uuid)"
    priv="$(state_get reality_private_key)"
    pub="$(state_get reality_public_key)"
    short_id="$(state_get reality_short_id)"
    hy2_pass="$(state_get hy2_password)"
    obfs_pass="$(state_get hy2_obfs_password)"
    clash_port="$(state_get clash_port)"
    clash_dns_port="$(state_get clash_dns_port)"
  fi
  if [[ -z "${uuid}" ]]; then
    uuid="$(sing-box generate uuid)"
    local keypair
    keypair="$(sing-box generate reality-keypair)"
    priv="$(awk -F': ' '/PrivateKey/ {print $2}' <<<"${keypair}")"
    pub="$(awk -F': ' '/PublicKey/ {print $2}' <<<"${keypair}")"
    [[ -n "${priv}" && -n "${pub}" ]] || die "生成 REALITY 密钥对失败。"
    short_id="$(openssl rand -hex 8)"
    hy2_pass="$(random_token 32)"
    obfs_pass="$(random_token 24)"
    clash_port="$(random_free_port)"
    clash_dns_port="$(random_free_port "${clash_port}")"
  fi

  local bandwidth="${OPT_BANDWIDTH}"
  if [[ ${have_state} -eq 1 && ${OPT_BANDWIDTH_SET} -eq 0 ]]; then
    bandwidth="$(state_get bandwidth_mbps)"
    [[ -n "${bandwidth}" ]] || bandwidth=0
  fi
  [[ "${bandwidth}" =~ ^[0-9]+$ ]] || die "--bandwidth 必须是整数 Mbps。"

  local allow_smtp="false"
  if [[ ${OPT_ALLOW_SMTP} -eq 1 ]]; then
    allow_smtp="true"
  elif [[ ${have_state} -eq 1 ]]; then
    [[ "$(state_get allow_smtp)" == "1" ]] && allow_smtp="true"
  fi

  local profile_url="${OPT_PROFILE_URL}"
  if [[ -z "${profile_url}" && ${have_state} -eq 1 ]]; then
    profile_url="$(state_get profile_url)"
  fi
  if [[ -n "${profile_url}" && "${profile_url}" != https://* ]]; then
    die "--singbox-profile-url 必须是 https:// 地址（远程配置含凭据，禁止明文 HTTP）。"
  fi

  # ---- Cloudflare Tunnel 备用节点 ----
  local tunnel_host="${OPT_TUNNEL_HOST}" tunnel_port="${OPT_TUNNEL_PORT}"
  local tunnel_uuid="" tunnel_path="" tunnel_token=""
  if [[ ${OPT_NO_TUNNEL} -eq 1 ]]; then
    tunnel_host=""
  elif [[ -z "${tunnel_host}" && ${have_state} -eq 1 ]]; then
    tunnel_host="$(state_get tunnel_host)"
  fi
  if [[ -n "${tunnel_host}" ]]; then
    validate_sni "${tunnel_host}"
    if [[ -z "${tunnel_port}" && ${have_state} -eq 1 ]]; then
      tunnel_port="$(state_get tunnel_port)"
    fi
    [[ -n "${tunnel_port}" ]] || tunnel_port="${TUNNEL_DEFAULT_PORT}"
    validate_port "${tunnel_port}" "Tunnel 本地"
    [[ "${tunnel_port}" != "${reality_port}" && "${tunnel_port}" != "${hy2_port}" ]] \
      || die "Tunnel 本地端口不能与直连端口相同。"
    if [[ ${have_state} -eq 1 && ${ROTATE} -eq 0 ]]; then
      tunnel_uuid="$(state_get tunnel_uuid)"
      tunnel_path="$(state_get tunnel_path)"
    fi
    [[ -n "${tunnel_uuid}" ]] || tunnel_uuid="$(sing-box generate uuid)"
    [[ -n "${tunnel_path}" ]] || tunnel_path="/ws-$(openssl rand -hex 8)"
    (( tunnel_port <= 65534 )) || die "Tunnel 本地端口不能超过 65534（后端入站使用下一个端口）。"
    [[ $((tunnel_port + 1)) != "${reality_port}" && $((tunnel_port + 1)) != "${hy2_port}" ]] \
      || die "Tunnel 后端端口 $((tunnel_port + 1)) 与直连端口冲突，请换 --tunnel-port。"
    local profile_secret=""
    if [[ ${have_state} -eq 1 && ${ROTATE} -eq 0 ]]; then
      profile_secret="$(state_get profile_secret)"
    fi
    [[ -n "${profile_secret}" ]] || profile_secret="$(openssl rand -hex 16)"
    # token 来源：--tunnel-token-file > 环境变量 > 已保存 > 终端隐藏输入
    if [[ -n "${OPT_TUNNEL_TOKEN_FILE}" ]]; then
      [[ -r "${OPT_TUNNEL_TOKEN_FILE}" ]] \
        || die "无法读取 --tunnel-token-file 指定的文件：${OPT_TUNNEL_TOKEN_FILE}"
      tunnel_token="$(tr -d '[:space:]' <"${OPT_TUNNEL_TOKEN_FILE}")"
    elif [[ -n "${CF_TUNNEL_TOKEN:-}" ]]; then
      tunnel_token="$(printf '%s' "${CF_TUNNEL_TOKEN}" | tr -d '[:space:]')"
    elif [[ ${have_state} -eq 1 && -n "$(state_get tunnel_host)" \
         && "$(state_get tunnel_host)" != "${tunnel_host}" && -t 0 ]]; then
      printf 'Tunnel 域名已变更，请输入新隧道的 token（输入不回显）: ' >&2
      read -r -s tunnel_token
      printf '\n' >&2
      tunnel_token="$(printf '%s' "${tunnel_token}" | tr -d '[:space:]')"
    elif [[ -r "${TUNNEL_TOKEN_FILE}" ]]; then
      tunnel_token="$(tr -d '[:space:]' <"${TUNNEL_TOKEN_FILE}")"
    elif [[ -t 0 ]]; then
      printf '请输入 Cloudflare Tunnel token（输入不回显）: ' >&2
      read -r -s tunnel_token
      printf '\n' >&2
    fi
    [[ ${#tunnel_token} -ge 20 && "${tunnel_token}" =~ ^[A-Za-z0-9._=-]+$ ]] \
      || die "未取得有效的 Cloudflare Tunnel token。请在 Cloudflare 后台 Zero Trust → Networks → Tunnels 创建隧道后，用 --tunnel-token-file、环境变量 CF_TUNNEL_TOKEN 或交互输入提供 token。"
    install_cloudflared_package
  else
    tunnel_port="${TUNNEL_DEFAULT_PORT}"
    local profile_secret=""
  fi

  # ---- 准备候选文件（先校验，成功后才替换线上配置） ----
  backup_existing
  local work
  work="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '${work}'" EXIT

  local need_new_cert=0
  if [[ ${ROTATE} -eq 1 || ! -f "${CERT_FILE}" || ! -f "${KEY_FILE}" || "${sni}" != "${old_sni}" ]]; then
    need_new_cert=1
    generate_cert "${sni}" "${work}/cert.pem" "${work}/key.pem"
  else
    cp -a "${CERT_FILE}" "${work}/cert.pem"
    cp -a "${KEY_FILE}" "${work}/key.pem"
  fi
  local cert_sha
  cert_sha="$(cert_fingerprint "${work}/cert.pem")"

  # 按服务器出站能力决定客户端 DNS 策略：无 IPv6 出口时只解析 IPv4，
  # 否则手机拿到 AAAA 后会把 IPv6 目标发给服务器，服务器无路可走。
  # dns_strategy 记录原生缺失的地址族；启用 WARP 时缺失族改走 WARP，
  # 客户端恢复双栈（见 effective_dns_strategy）。
  local dns_strategy=""
  if ! ip -6 route get 2606:4700:4700::1111 >/dev/null 2>&1; then
    dns_strategy="ipv4_only"
  elif ! ip -4 route get 1.1.1.1 >/dev/null 2>&1; then
    dns_strategy="ipv6_only"
  fi

  # 先带入旧状态（保留多用户列表），再覆盖顶层字段。
  if [[ ${have_state} -eq 1 ]]; then
    cp -a "${STATE_FILE}" "${work}/state.json"
  fi
  run_python set "${work}/state.json" \
    host "${host}" name "${name}" sni "${sni}" \
    reality_port "${reality_port}" hy2_port "${hy2_port}" \
    uuid "${uuid}" reality_private_key "${priv}" reality_public_key "${pub}" \
    reality_short_id "${short_id}" hy2_password "${hy2_pass}" \
    hy2_obfs_password "${obfs_pass}" cert_sha256 "${cert_sha}" \
    bandwidth_mbps "${bandwidth}" allow_smtp "${allow_smtp}" \
    clash_port "${clash_port}" clash_dns_port "${clash_dns_port}" \
    profile_url "${profile_url}" dns_strategy "${dns_strategy}" \
    tunnel_host "${tunnel_host}" tunnel_port "${tunnel_port}" \
    tunnel_uuid "${tunnel_uuid}" tunnel_path "${tunnel_path}" \
    profile_secret "${profile_secret}"
  if [[ ${ROTATE} -eq 1 ]]; then
    run_python users-rotate "${work}/state.json"
    # rotate 同时轮换 WARP 凭据：清掉旧私钥后重新注册。
    if [[ "$(run_python get "${work}/state.json" warp_enabled)" == "1" || ${OPT_WARP} -eq 1 ]]; then
      run_python set "${work}/state.json" warp_private_key ""
      OPT_WARP=1
    fi
  fi
  if [[ ${OPT_WARP} -eq 1 ]]; then
    log "注册/启用 WARP 出口（IPv4 网站走 WARP）..."
    run_python warp-register "${work}/state.json" \
      || die "WARP 注册失败，请稍后重试；现有配置未修改。"
    if [[ ${OPT_WARP_ALL} -eq 1 ]]; then
      run_python set "${work}/state.json" warp_all 1
    fi
  elif [[ ${OPT_NO_WARP} -eq 1 ]]; then
    run_python warp-set "${work}/state.json" off
  fi

  install -d -m 0700 "${work}/clients"
  run_python render "${work}/state.json" "${work}/config.json" "${work}/clients" \
    "${CERT_FILE}" "${KEY_FILE}" "${work}/cert.pem"

  log "校验候选配置..."
  # 校验时把证书路径指向候选证书，避免新旧证书不一致导致误判。
  run_python render "${work}/state.json" "${work}/config-check.json" "${work}/clients" \
    "${work}/cert.pem" "${work}/key.pem" "${work}/cert.pem"
  sing-box check -c "${work}/config-check.json" \
    || die "sing-box 配置校验失败，未替换现有配置。"
  sing-box check -c "${work}/clients/sing-box-client.json" >/dev/null 2>&1 \
    || warn "sing-box 客户端配置未通过本机版本校验（服务端配置不受影响）；请确认客户端为较新版本。"

  # ---- 落盘并重启 ----
  install -o root -g "${SERVICE_USER}" -m 0640 "${work}/config.json" "${CONFIG_FILE}"
  if [[ ${need_new_cert} -eq 1 ]]; then
    install -o root -g "${SERVICE_USER}" -m 0640 "${work}/cert.pem" "${CERT_FILE}"
    install -o root -g "${SERVICE_USER}" -m 0640 "${work}/key.pem" "${KEY_FILE}"
  else
    chown "root:${SERVICE_USER}" "${CERT_FILE}" "${KEY_FILE}"
    chmod 640 "${CERT_FILE}" "${KEY_FILE}"
  fi
  install -o root -g root -m 0600 "${work}/state.json" "${STATE_FILE}"


  # 时间同步对 REALITY/TLS 校验很重要。
  if command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-ntp true >/dev/null 2>&1 || true
    if [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)" != "yes" ]]; then
      warn "系统时间尚未同步（NTP），REALITY/TLS 可能握手失败；请检查时间同步服务。"
    fi
  fi

  apply_sysctl
  write_service_override "${reality_port}" "${hy2_port}"
  systemctl enable "${SERVICE_NAME}" >/dev/null 2>&1 || true
  log "重启 sing-box 服务..."
  if ! systemctl restart "${SERVICE_NAME}" \
     || ! verify_listening "${reality_port}" "${hy2_port}"; then
    warn "服务启动或端口监听验证失败，正在回滚到上一份配置..."
    local latest_config latest_state latest_cert latest_key
    latest_config="$(ls -t "${BACKUP_DIR}"/config-*.json 2>/dev/null | head -n 1 || true)"
    latest_state="$(ls -t "${BACKUP_DIR}"/state-*.json 2>/dev/null | head -n 1 || true)"
    latest_cert="$(ls -t "${BACKUP_DIR}"/cert-*.pem 2>/dev/null | head -n 1 || true)"
    latest_key="$(ls -t "${BACKUP_DIR}"/key-*.pem 2>/dev/null | head -n 1 || true)"
    if [[ -n "${latest_config}" ]]; then
      install -o root -g "${SERVICE_USER}" -m 0640 "${latest_config}" "${CONFIG_FILE}"
      [[ -n "${latest_cert}" ]] && install -o root -g "${SERVICE_USER}" -m 0640 "${latest_cert}" "${CERT_FILE}"
      [[ -n "${latest_key}" ]] && install -o root -g "${SERVICE_USER}" -m 0640 "${latest_key}" "${KEY_FILE}"
      [[ -n "${latest_state}" ]] && install -o root -g root -m 0600 "${latest_state}" "${STATE_FILE}"
      systemctl restart "${SERVICE_NAME}" || true
      die "新配置启动失败，已回滚。查看日志：journalctl -u ${SERVICE_NAME} -n 100 --no-pager"
    fi
    die "服务启动失败且无可回滚的旧配置。查看日志：journalctl -u ${SERVICE_NAME} -n 100 --no-pager"
  fi

  # 服务验证成功后才同步客户端文件，并清掉已不存在用户/旧链接的残留。
  install -d -m 0700 "${CLIENT_DIR}"
  find "${CLIENT_DIR}" -mindepth 1 -delete 2>/dev/null || true
  cp -a "${work}/clients/." "${CLIENT_DIR}/"
  chmod 700 "${CLIENT_DIR}"
  chmod 600 "${CLIENT_DIR}"/* 2>/dev/null || true

  firewall_allow "${reality_port}" "${hy2_port}"
  if [[ -n "${old_reality_port}" && "${old_reality_port}" != "${reality_port}" ]]; then
    firewall_remove "${old_reality_port}" ""
  fi
  if [[ -n "${old_hy2_port}" && "${old_hy2_port}" != "${hy2_port}" ]]; then
    firewall_remove "" "${old_hy2_port}"
  fi

  if [[ -n "${tunnel_host}" ]]; then
    sync_profiles
    write_profile_gateway "${tunnel_port}" \
      || warn "本机配置网关启动失败，sing-box 扫码导入可能不可用；查看日志：journalctl -u ${PROFILE_SERVICE_NAME} -n 50 --no-pager"
    log "启动 cloudflared（Tunnel 备用节点 ${tunnel_host} -> 127.0.0.1:${tunnel_port}）..."
    if write_cloudflared_service "${tunnel_token}"; then
      verify_tunnel "${tunnel_host}" "${tunnel_path}" || true
    else
      warn "cloudflared 启动失败，Tunnel 备用节点不可用；直连节点不受影响。查看日志：journalctl -u ${TUNNEL_SERVICE_NAME} -n 50 --no-pager"
    fi
  elif [[ ${OPT_NO_TUNNEL} -eq 1 ]]; then
    remove_cloudflared_service
    remove_profile_gateway
    log "已停用并移除 Tunnel 备用节点。"
  fi

  rm -rf "${work}"
  trap - EXIT
  install_sb_command || warn "快捷命令 sb 安装失败，仍可用完整脚本命令。"
  print_summary
}

# 安装快捷命令 sb：之后用 sb qr / sb show / sb status 等即可，
# 不用再记脚本路径；非 root 时自动加 sudo。
install_sb_command() {
  install -d -m 0755 "${SB_LIB_DIR}"
  if [[ "$(readlink -f "$0" 2>/dev/null)" != "${SB_SCRIPT_COPY}" && -r "$0" ]]; then
    install -m 0755 "$0" "${SB_SCRIPT_COPY}"
  fi
  cat >"${SB_COMMAND}" <<EOF
#!/bin/bash
if [[ \$EUID -ne 0 ]]; then
  exec sudo "${SB_SCRIPT_COPY}" "\$@"
fi
exec bash "${SB_SCRIPT_COPY}" "\$@"
EOF
  chmod 755 "${SB_COMMAND}"
}

# ---------------------------------------------------------------------------
# 其他命令
# ---------------------------------------------------------------------------
require_installed() {
  [[ -f "${STATE_FILE}" ]] || die "尚未通过本脚本安装，请先运行：sudo bash ${SCRIPT_NAME} install"
  command -v python3 >/dev/null 2>&1 || die "缺少 python3。"
}

do_show() {
  require_installed
  # sb show <用户名> 展示该用户链接；用户名不存在直接报错，
  # 不能静默展示 default（甲骨文实测误导过用户）。
  if [[ -n "${1:-}" ]]; then
    run_python links "${STATE_FILE}" "$1"
  else
    print_summary
  fi
}

# 无命令时只展示信息，不做任何操作。
do_info() {
  if [[ ! -f "${STATE_FILE}" ]]; then
    echo "尚未安装。安装命令:"
    echo "  sudo bash ${SCRIPT_NAME} install"
    echo "查看全部命令: sb help"
    return 0
  fi
  print_summary
}

do_qr() {
  require_installed
  command -v qrencode >/dev/null 2>&1 || die "缺少 qrencode，请重新运行 install 或 apt install qrencode。"
  # 二维码只支持 sing-box 官方客户端：远程配置导入链接，一次导入全部节点。
  local username="${1:-default}" import_link
  import_link="$(run_python links "${STATE_FILE}" "${username}" | grep -m1 '^sing-box://' || true)"
  [[ -n "${import_link}" ]] \
    || die "sing-box 扫码导入需要启用 Tunnel 备用节点（配置经隧道域名提供），或用 --singbox-profile-url 指定你已托管的配置地址。启用示例：sudo bash ${SCRIPT_NAME} install --tunnel-host sb1.example.com"
  echo "用 sing-box 客户端扫描下面的二维码，导入用户 ${username} 的全部节点："
  qrencode -t ANSIUTF8 -m 2 "${import_link}"
  echo "注意：二维码含配置下载密钥，不要截图分享给别人。"
}

# 用户增删后重新生成配置并重启服务；失败回滚状态与配置。
apply_user_change() {
  local work
  work="$(mktemp -d)"
  mkdir -p "${work}/clients"
  run_python render "${STATE_FILE}" "${work}/config.json" "${work}/clients" \
    "${CERT_FILE}" "${KEY_FILE}" "${CERT_FILE}" \
    && sing-box check -c "${work}/config.json" \
    && install -o root -g "${SERVICE_USER}" -m 0640 "${work}/config.json" "${CONFIG_FILE}" \
    && systemctl restart "${SERVICE_NAME}" \
    && verify_listening "$(state_get reality_port)" "$(state_get hy2_port)"
  local rc=$?
  if [[ ${rc} -eq 0 ]]; then
    install -d -m 0700 "${CLIENT_DIR}"
    find "${CLIENT_DIR}" -mindepth 1 -delete 2>/dev/null || true
    cp -a "${work}/clients/." "${CLIENT_DIR}/"
    chmod 700 "${CLIENT_DIR}"
    chmod 600 "${CLIENT_DIR}"/* 2>/dev/null || true
  fi
  rm -rf "${work}"
  if [[ ${rc} -eq 0 && -n "$(state_get tunnel_host)" ]]; then
    sync_profiles
    systemctl restart "${PROFILE_SERVICE_NAME}" >/dev/null 2>&1 || true
  fi
  return ${rc}
}

do_user() {
  require_installed
  check_os
  local action="${1:-list}" username="${2:-}"
  case "${action}" in
    list)
      echo "用户列表:"
      run_python user-list "${STATE_FILE}" | sed 's/^/  /'
      ;;
    add|del)
      [[ -n "${username}" ]] || die "用法: sb user ${action} <名称>"
      acquire_lock
      local backup_state backup_config
      backup_state="$(mktemp)"; backup_config="$(mktemp)"
      cp -a "${STATE_FILE}" "${backup_state}"
      cp -a "${CONFIG_FILE}" "${backup_config}"
      if ! run_python "user-${action}" "${STATE_FILE}" "${username}"; then
        rm -f "${backup_state}" "${backup_config}"
        exit 1
      fi
      if apply_user_change; then
        rm -f "${backup_state}" "${backup_config}"
        if [[ "${action}" == "add" ]]; then
          log "用户 ${username} 已添加。他的节点链接:"
          run_python links "${STATE_FILE}" "${username}" | grep -v '^sing-box://' || true
          if [[ -n "$(state_get tunnel_host)" ]]; then
          echo "他的 sing-box 导入二维码: sb user qr ${username}"
        fi
        else
          log "用户 ${username} 已删除，他的链接和二维码立即失效。"
        fi
      else
        warn "应用用户变更失败，正在回滚..."
        install -o root -g root -m 0600 "${backup_state}" "${STATE_FILE}"
        install -o root -g "${SERVICE_USER}" -m 0640 "${backup_config}" "${CONFIG_FILE}"
        rm -f "${backup_state}" "${backup_config}"
        systemctl restart "${SERVICE_NAME}" >/dev/null 2>&1 || true
        die "用户变更未生效，已回滚。查看日志: journalctl -u ${SERVICE_NAME} -n 50 --no-pager"
      fi
      ;;
    show)
      [[ -n "${username}" ]] || die "用法: sb user show <名称>"
      run_python links "${STATE_FILE}" "${username}"
      ;;
    qr)
      [[ -n "${username}" ]] || die "用法: sb user qr <名称>"
      do_qr "${username}"
      ;;
    exit)
      local mode="${3:-}"
      [[ -n "${username}" && -n "${mode}" ]] \
        || die "用法: sb user exit <名称> <auto|direct|warp>"
      acquire_lock
      local backup_state backup_config
      backup_state="$(mktemp)"; backup_config="$(mktemp)"
      cp -a "${STATE_FILE}" "${backup_state}"
      cp -a "${CONFIG_FILE}" "${backup_config}"
      if ! run_python user-exit "${STATE_FILE}" "${username}" "${mode}"; then
        rm -f "${backup_state}" "${backup_config}"
        exit 1
      fi
      if apply_user_change; then
        rm -f "${backup_state}" "${backup_config}"
        log "用户 ${username} 出口已设为 ${mode}（链接不变）。"
      else
        warn "应用出口变更失败，正在回滚..."
        install -o root -g root -m 0600 "${backup_state}" "${STATE_FILE}"
        install -o root -g "${SERVICE_USER}" -m 0640 "${backup_config}" "${CONFIG_FILE}"
        rm -f "${backup_state}" "${backup_config}"
        systemctl restart "${SERVICE_NAME}" >/dev/null 2>&1 || true
        die "出口变更未生效，已回滚。"
      fi
      ;;
    *)
      die "用法: sb user add|list|show|qr|del|exit [名称]"
      ;;
  esac
}

do_warp() {
  require_installed
  check_os
  local action="${1:-status}"
  case "${action}" in
    status)
      if [[ "$(state_get warp_enabled)" == "1" ]]; then
        echo "WARP 出口: 已启用（IPv4 网站走 WARP，IPv6 直连）"
      else
        echo "WARP 出口: 未启用（开启: sb warp on）"
      fi
      ;;
    on|off)
      acquire_lock
      local backup_state backup_config
      backup_state="$(mktemp)"; backup_config="$(mktemp)"
      cp -a "${STATE_FILE}" "${backup_state}"
      cp -a "${CONFIG_FILE}" "${backup_config}"
      if [[ "${action}" == "on" ]]; then
        log "注册/启用 WARP 出口..."
        if ! run_python warp-register "${STATE_FILE}"; then
          rm -f "${backup_state}" "${backup_config}"
          die "WARP 注册失败，请稍后重试；现有配置未修改。"
        fi
      else
        run_python warp-set "${STATE_FILE}" off
      fi
      if apply_user_change; then
        rm -f "${backup_state}" "${backup_config}"
        if [[ "${action}" == "on" ]]; then
          log "WARP 出口已启用：IPv4 网站走 WARP，IPv6 网站仍直连。"
        else
          log "WARP 出口已停用。"
        fi
      else
        warn "应用 WARP 变更失败，正在回滚..."
        install -o root -g root -m 0600 "${backup_state}" "${STATE_FILE}"
        install -o root -g "${SERVICE_USER}" -m 0640 "${backup_config}" "${CONFIG_FILE}"
        rm -f "${backup_state}" "${backup_config}"
        systemctl restart "${SERVICE_NAME}" >/dev/null 2>&1 || true
        die "WARP 变更未生效，已回滚。查看日志: journalctl -u ${SERVICE_NAME} -n 50 --no-pager"
      fi
      ;;
    *)
      die "用法: sb warp on|off|status"
      ;;
  esac
}

do_status() {
  require_installed
  systemctl --no-pager --full status "${SERVICE_NAME}" || true
  echo
  echo "监听端口:"
  ss -lntup 2>/dev/null | grep -E ":($(state_get reality_port)|$(state_get hy2_port))\b" || true
  echo
  echo "VLESS REALITY: $(state_get reality_port)/TCP"
  echo "Hysteria2    : $(state_get hy2_port)/UDP"
  if [[ -n "$(state_get tunnel_host)" ]]; then
    echo "Tunnel 备用  : $(state_get tunnel_host) -> 127.0.0.1:$(state_get tunnel_port)（cloudflared: $(systemctl is-active "${TUNNEL_SERVICE_NAME}" 2>/dev/null || echo unknown)）"
  fi
  if [[ "$(state_get warp_enabled)" == "1" ]]; then
    echo "WARP 出口    : 已启用（IPv4 网站走 WARP）"
  fi
  echo "客户端文件   : ${CLIENT_DIR}"
}

do_update() {
  check_os
  acquire_lock
  install_sb_command || warn "快捷命令 sb 同步失败。"
  apt_install_prereqs
  install_singbox_package
  if [[ -f "${STATE_FILE}" && -n "$(state_get tunnel_host)" ]]; then
    install_cloudflared_package
    systemctl restart "${TUNNEL_SERVICE_NAME}" || true
  fi
  if [[ -f "${STATE_FILE}" ]]; then
    systemctl restart "${SERVICE_NAME}"
    verify_listening "$(state_get reality_port)" "$(state_get hy2_port)" \
      || die "更新后服务或端口验证失败，请查看：journalctl -u ${SERVICE_NAME} -n 100 --no-pager"
    log "更新完成，服务已恢复监听。"
  else
    log "sing-box 程序包已更新（尚未生成节点配置）。"
  fi
}

do_uninstall() {
  check_os
  acquire_lock
  confirm "将停止服务并删除本脚本生成的配置、凭据和客户端文件，是否继续？" \
    || die "已取消卸载。"
  local reality_port="" hy2_port=""
  if [[ -f "${STATE_FILE}" ]] && command -v python3 >/dev/null 2>&1; then
    reality_port="$(state_get reality_port || true)"
    hy2_port="$(state_get hy2_port || true)"
  fi
  systemctl disable --now "${SERVICE_NAME}" >/dev/null 2>&1 || true
  remove_cloudflared_service
  remove_profile_gateway
  firewall_remove "${reality_port}" "${hy2_port}"
  rm -f "${CONFIG_FILE}" "${CERT_FILE}" "${KEY_FILE}" "${OVERRIDE_FILE}" "${SYSCTL_FILE}"
  rm -rf "${STATE_DIR}" "${CLIENT_DIR}" "${SB_LIB_DIR}"
  rm -f "${SB_COMMAND}"
  rmdir "${OVERRIDE_DIR}" 2>/dev/null || true
  systemctl daemon-reload || true
  if [[ ${OPT_PURGE_PACKAGE} -eq 1 ]]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get -o DPkg::Lock::Timeout=300 purge -y -qq sing-box cloudflared >/dev/null || true
    rm -f "${APT_SOURCE_FILE}" "${APT_KEY_FILE}" "${CF_APT_SOURCE_FILE}" "${CF_APT_KEY_FILE}"
    log "已卸载 sing-box、cloudflared 程序包及官方仓库配置。"
  fi
  log "卸载完成。系统用户 ${SERVICE_USER} 与 /var/lib/sing-box 未删除，如需清理请手动处理。"
}

# ---------------------------------------------------------------------------
# 参数解析与入口
# ---------------------------------------------------------------------------
main() {
  local -a original_args=("$@")
  local command="info"
  if [[ $# -gt 0 && "$1" == -* ]]; then
    command="install"
  elif [[ $# -gt 0 ]]; then
    command="$1"
    shift
  fi

  local -a positionals=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --host) OPT_HOST="${2:?--host 需要参数}"; shift 2 ;;
      --name) OPT_NAME="${2:?--name 需要参数}"; shift 2 ;;
      --sni) OPT_SNI="${2:?--sni 需要参数}"; shift 2 ;;
      --reality-port) OPT_REALITY_PORT="${2:?--reality-port 需要参数}"; shift 2 ;;
      --hy2-port) OPT_HY2_PORT="${2:?--hy2-port 需要参数}"; shift 2 ;;
      --bandwidth) OPT_BANDWIDTH="${2:?--bandwidth 需要参数}"; OPT_BANDWIDTH_SET=1; shift 2 ;;
      --singbox-profile-url) OPT_PROFILE_URL="${2:?--singbox-profile-url 需要参数}"; shift 2 ;;
      --tunnel-host) OPT_TUNNEL_HOST="${2:?--tunnel-host 需要参数}"; shift 2 ;;
      --tunnel-port) OPT_TUNNEL_PORT="${2:?--tunnel-port 需要参数}"; shift 2 ;;
      --tunnel-token-file) OPT_TUNNEL_TOKEN_FILE="${2:?--tunnel-token-file 需要参数}"; shift 2 ;;
      --no-tunnel) OPT_NO_TUNNEL=1; shift ;;
      --warp) OPT_WARP=1; shift ;;
      --warp-all) OPT_WARP=1; OPT_WARP_ALL=1; shift ;;
      --no-warp) OPT_NO_WARP=1; shift ;;
      --allow-smtp) OPT_ALLOW_SMTP=1; shift ;;
      --skip-sni-check) OPT_SKIP_SNI_CHECK=1; shift ;;
      --no-firewall) OPT_NO_FIREWALL=1; shift ;;
      --no-sysctl) OPT_NO_SYSCTL=1; shift ;;
      --allow-new-apt-key) OPT_ALLOW_NEW_APT_KEY=1; shift ;;
      --purge-package) OPT_PURGE_PACKAGE=1; shift ;;
      --yes|-y) OPT_YES=1; shift ;;
      --help|-h) usage; exit 0 ;;
      -*)
        die "未知参数：$1（运行 ${SCRIPT_NAME} help 查看用法）" ;;
      *)
        positionals+=("$1"); shift ;;
    esac
  done

  if [[ ${OPT_WARP} -eq 1 && ${OPT_NO_WARP} -eq 1 ]]; then
    die "--warp 与 --no-warp 不能同时使用。"
  fi
  if [[ -n "${OPT_TUNNEL_HOST}" && ${OPT_NO_TUNNEL} -eq 1 ]]; then
    die "--tunnel-host 与 --no-tunnel 不能同时使用。"
  fi
  case "${command}" in
    help) usage ;;
    info) require_root "${original_args[@]}"; do_info ;;
    install) require_root "${original_args[@]}"; do_install ;;
    rotate) ROTATE=1; require_root "${original_args[@]}"; do_install ;;
    show) require_root "${original_args[@]}"; do_show "${positionals[0]:-}" ;;
    qr) require_root "${original_args[@]}"; do_qr "${positionals[0]:-default}" ;;
    user) require_root "${original_args[@]}"; do_user "${positionals[@]}" ;;
    warp) require_root "${original_args[@]}"; do_warp "${positionals[@]}" ;;
    status) require_root "${original_args[@]}"; do_status ;;
    update) require_root "${original_args[@]}"; do_update ;;
    uninstall) require_root "${original_args[@]}"; do_uninstall ;;
    *) die "未知命令：${command}（运行 ${SCRIPT_NAME} help 查看用法）" ;;
  esac
}

main "$@"
