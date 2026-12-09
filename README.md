# sing-box 一键安装脚本（Debian / Ubuntu）

只启用两个入站，**不含 Shadowsocks**：

| 节点 | 协议 | 端口 |
|---|---|---|
| 主力 | VLESS + REALITY + XTLS Vision | 随机 `20000-29999`/TCP |
| 备用 | Hysteria2 + Salamander 混淆 | 随机 `20000-29999`/UDP |

## 使用

把 `install-sing-box.sh` 上传到服务器后执行：

```bash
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

# 查看链接 / 二维码 / 状态
sudo bash install-sing-box.sh show
sudo bash install-sing-box.sh qr all
sudo bash install-sing-box.sh status

# 更新 sing-box 程序包
sudo bash install-sing-box.sh update

# 轮换全部端口与凭据（旧链接立即失效）
sudo bash install-sing-box.sh rotate

# 卸载本脚本的配置
sudo bash install-sing-box.sh uninstall
```

重复运行 `install` 会保留原有端口和凭据，只更新程序与配置；只有 `rotate` 才会更换凭据。

## 客户端导入

安装完成后，产物在服务器的 `/root/sing-box-clients/`（权限已收紧，含凭据，不要公开分享）：

- `links.txt`：两条节点链接。v2rayN 用“从剪贴板导入”；Clash Verge 新建 Local 本地配置后用“编辑节点”粘贴。
- `clash-verge.yaml`：Clash Verge（Mihomo）本地配置，**推荐优先用这个**，能完整保留 Hysteria2 证书指纹。
- `sing-box-client.json`：sing-box 官方客户端本地配置（TUN + 自动测速切换）。
- 二维码不生成图片文件：在服务器终端运行 `sudo bash install-sing-box.sh qr all`，直接扫描终端里的黑白块二维码（支持分享链接扫码的客户端）。
- `subscription-base64.txt`：两条链接的 Base64 订阅内容。

关于 sing-box 官方客户端扫码：官方客户端的远程配置二维码本质上是一个 HTTPS 配置地址（`sing-box://import-remote-profile?url=...`）。脚本默认不对外托管含凭据的配置（那会多开一个端口并暴露凭据入口）；如果你已经把 `sing-box-client.json` 放到自己的 HTTPS 地址上，安装时加 `--singbox-profile-url https://...`，脚本会额外生成官方格式的导入链接和二维码。

## 安全与稳定设计

- 只用 SagerNet 官方 APT 仓库安装稳定版，并校验仓库签名公钥指纹；指纹变化会停下来让你核实。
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
4. 凭据泄露或怀疑被扫时，运行 `rotate` 全部轮换，并重新导入客户端。
5. **纯 IPv6 服务器**：可以使用。入站监听 `::`，不填 `--host` 时会自动探测公网 IPv6，生成的链接会自动给 IPv6 地址加方括号。两个前提：客户端所在网络必须支持 IPv6；服务器没有 NAT64/WARP 等 IPv4 出口时，只能访问支持 IPv6 的目标网站，纯 IPv4 网站会打不开。
