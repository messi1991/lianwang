# sing-box 一键安装脚本（Debian / Ubuntu）

默认启用两个直连入站，**不含 Shadowsocks**；可选加一个 Cloudflare Tunnel 备用节点：

| 节点 | 协议 | 端口 |
|---|---|---|
| 主力 | VLESS + REALITY + XTLS Vision | 随机 `20000-29999`/TCP |
| 备用 | Hysteria2 + Salamander 混淆 | 随机 `20000-29999`/UDP |
| 隧道备用（可选） | VLESS + WebSocket，经 Cloudflare Tunnel | 无需开放端口，客户端连域名 443 |

## 使用

安装完成后脚本会装一个快捷命令 `sb`，之后直接用 `sb qr`、`sb show`、`sb status`、`sb rotate` 即可，不用再记脚本路径，也不用手动加 sudo。

在服务器上下载并执行：

```bash
curl -fsSL https://raw.githubusercontent.com/messi1991/lianwang/main/install-sing-box.sh -o install-sing-box.sh
sudo bash install-sing-box.sh install
```

常用变体：

```bash
# 指定连接域名和节点名
sudo bash install-sing-box.sh install --host proxy.example.com --name Tokyo

# 指定非常用端口
sudo bash install-sing-box.sh install --reality-port 23456 --hy2-port 24567

# Hysteria2 使用 Brutal 带宽目标（默认 0 = BBR，更稳、更公平）
sudo bash install-sing-box.sh install --bandwidth 100

# 加 Cloudflare Tunnel 备用节点（直连 IP 被封时切换，见下节）
sudo bash install-sing-box.sh install --tunnel-host proxy.example.com

# 安装完成后用快捷命令 sb（自动加 sudo）
sb qr        # sing-box 客户端导入二维码（终端黑白块）
sb show      # 查看节点链接
sb status    # 查看运行状态
sb update    # 更新 sing-box 程序包
sb rotate    # 轮换全部端口与凭据（旧链接立即失效）
sb uninstall # 卸载本脚本的配置
sb help      # 查看全部命令
```

重复运行 `install` 会保留原有端口和凭据，只更新程序与配置；只有 `rotate` 才会更换凭据。

## Cloudflare Tunnel 备用节点

直连时防火墙能看到你连接的服务器 IP；Tunnel 节点经 Cloudflare 转发，客户端只看到你的域名，服务器不开放任何端口，真实 IP 不暴露。代价是多绕一圈、速度稍慢，所以定位是备用：直连 IP 被封时手动切换。

启用步骤：

1. 打开 Cloudflare 后台 **Zero Trust → Networks → Tunnels**，创建一个隧道（类型选 Cloudflared），复制它给出的 token。
2. 在该隧道的 **Public Hostnames** 里添加一个子域名（例如 `proxy.example.com`），服务类型选 HTTP，地址填 `localhost:28080`。
3. 在服务器上运行：

```bash
sudo bash install-sing-box.sh install --tunnel-host proxy.example.com
```

脚本会提示粘贴 token（输入不回显），自动安装 `cloudflared`、生成 Tunnel 节点链接并验证连通性。token 只保存在服务器 `600` 权限的文件里。之后重复运行 `install` 会保留 Tunnel 节点；停用移除用 `sb install --no-tunnel`；运行 `sb qr` 显示 sing-box 客户端导入二维码。注意 Tunnel 藏的是入口：防火墙看不到服务器 IP；但流量最终从服务器出去，网站看到的出口 IP 仍是服务器 IP（你自己的家庭 IP 已被藏住），这是正常现象。

## 客户端导入

安装完成后，产物在服务器的 `/root/sing-box-clients/`（权限已收紧，含凭据，不要公开分享）：

- `links.txt`：节点链接（启用 Tunnel 时为三条）。v2rayN 用“从剪贴板导入”；Clash Verge 新建 Local 本地配置后用“编辑节点”粘贴。
- `clash-verge.yaml`：Clash Verge（Mihomo）本地配置，**推荐优先用这个**，能完整保留 Hysteria2 证书指纹。
- `sing-box-client.json`：sing-box 官方客户端本地配置（TUN + 自动测速切换）。
- 二维码只支持 sing-box 官方客户端导入，不生成图片文件：在服务器终端运行 `sb qr`，用 sing-box 客户端扫描终端里的黑白块二维码，一次导入全部节点（需启用 Tunnel 备用节点，配置经隧道域名下的随机密钥路径提供）。二维码含配置下载密钥，不要截图分享。
- `subscription-base64.txt`：节点链接的 Base64 订阅内容。

关于 sing-box 官方客户端扫码：官方客户端只认远程配置导入链接（`sing-box://import-remote-profile?url=...`），不认单节点分享链接。启用 Tunnel 时，脚本在本机网关上以随机密钥路径提供客户端配置，扫码即可导入并自动更新；未启用 Tunnel 时，可用 `--singbox-profile-url` 指定你自己托管的配置 HTTPS 地址。

## 安全与稳定设计

- 只用 SagerNet 官方 APT 仓库安装 sing-box 稳定版，启用 Tunnel 时从 Cloudflare 官方仓库安装 `cloudflared`，两者都校验仓库签名公钥指纹；指纹变化会停下来让你核实。
- Tunnel 入站只监听 `127.0.0.1`，不对外开放端口；`cloudflared` 以专用系统用户加 systemd 沙箱运行，token 不出现在命令行和 unit 文件中。
- UUID、REALITY 密钥、Hysteria2 密码与混淆密码全部随机生成；状态文件、客户端文件权限为 `600`，目录为 `700`。
- Hysteria2 使用自签证书 + 指纹锁定（`pinSHA256` / Clash `fingerprint` / sing-box 内嵌证书），不做无条件跳过校验。链接里的 `insecure=1` 只表示不走公共 CA 信任链，身份校验由指纹完成。
- REALITY 目标站点会自动从候选列表中挑选并实测 TLS 1.3 + h2，测不过不用。
- sing-box 以专用系统用户运行，systemd 沙箱加固（`ProtectSystem=strict`、无特权端口能力等），崩溃自动重启。
- 默认拒绝经代理访问私网地址，并拒绝出站 SMTP（25/465/587）防滥用；需要发信加 `--allow-smtp`。
- 写入 BBR + 网络缓冲区优化（可用 `--no-sysctl` 跳过）；自动在启用的 ufw/firewalld 中放行两个端口（可用 `--no-firewall` 跳过）。
- 候选配置先经 `sing-box check` 校验、启动后验证端口监听，失败自动回滚到上一份配置。

## 注意事项

1. **云安全组**：脚本只能改本机防火墙，云厂商安全组仍需手动放行输出的 TCP 与 UDP 端口。
2. **非常用端口的取舍**：按需求默认随机高端口。REALITY 在 443 上最像普通 HTTPS；高端口更不显眼于常规扫描，但流量形态上不如 443 自然。需要时可用 `--reality-port 443`。
3. **Hysteria2 带宽**：默认 BBR。若线路丢包严重且你知道服务器实际带宽，可用 `--bandwidth <Mbps>` 开启 Brutal；填得比实际带宽大很多会造成拥塞和丢包。
4. 凭据泄露或怀疑被扫时，运行 `sb rotate` 全部轮换，并重新导入客户端；二维码的配置下载密钥也会一并更换。
5. **纯 IPv6 服务器**：可以使用。入站监听 `::`，不填 `--host` 时会自动探测公网 IPv6，生成的链接会自动给 IPv6 地址加方括号。两个前提：客户端所在网络必须支持 IPv6；服务器没有 NAT64/WARP 等 IPv4 出口时，只能访问支持 IPv6 的目标网站，纯 IPv4 网站会打不开。
