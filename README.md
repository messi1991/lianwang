# sing-box 一键安装脚本（Debian / Ubuntu）

## 安装

在服务器上运行：

```bash
curl -fsSL https://raw.githubusercontent.com/messi1991/lianwang/main/install-sing-box.sh -o install-sing-box.sh
sudo bash install-sing-box.sh install
```

装好后会输出两个随机端口（TCP 和 UDP），在云服务器安全组里放行这两个端口。

常用变体：

```bash
# 指定连接域名和节点名
sudo bash install-sing-box.sh install --host proxy.example.com --name Tokyo

# 指定端口
sudo bash install-sing-box.sh install --reality-port 23456 --hy2-port 24567
```

重复运行 `install` 会保留原有端口和凭据。

## 加 Cloudflare Tunnel 备用节点

1. 打开 Cloudflare 后台 **Zero Trust → Networks → Tunnels**，创建一个隧道，复制它给出的 token。
2. 在该隧道的 **Public Hostnames** 里添加一个子域名（例如 `proxy.example.com`），服务类型选 HTTP，地址填 `localhost:28080`。
3. 在服务器上运行：

```bash
sudo bash install-sing-box.sh install --tunnel-host proxy.example.com
```

按提示粘贴 token（输入不回显）即可。停用 Tunnel：`sb install --no-tunnel`。

## 日常命令

安装完成后直接用快捷命令 `sb`（自动加 sudo）：

```bash
sb           # 只展示信息：节点链接、端口、用户、Tunnel、WARP 状态
sb qr        # 显示 sing-box 客户端导入二维码
sb show      # 查看节点链接
sb status    # 查看运行状态
sb update    # 更新 sing-box
sb rotate    # 轮换全部端口与凭据（旧链接立即失效）
sb uninstall # 卸载
sb help      # 查看全部命令和选项
```

## 多用户

每个用户有独立的链接和二维码，删除某个用户不影响其他人：

```bash
sb user add alice   # 新增用户 alice，并显示他的节点链接
sb user list        # 查看所有用户
sb user show alice  # 查看 alice 的链接
sb user qr alice    # 显示 alice 的 sing-box 导入二维码
sb user del alice   # 删除 alice，他的链接立即失效
sb user exit alice direct  # alice 出口：direct 直连 / warp 走 WARP / auto 跟随全局
```

## WARP 出口（纯 IPv6 服务器用）

服务器没有 IPv4 出口时，IPv4 网站打不开。开启 WARP 后，IPv4 网站走 Cloudflare WARP，IPv6 网站仍直连：

```bash
sb warp on      # 开启
sb warp off     # 关闭
sb warp status  # 查看状态
```

也可以安装时直接加 `--warp`。

## 客户端导入

- **sing-box 客户端**：在服务器上运行 `sb qr`，用客户端扫描终端里的黑白块二维码（需已启用 Tunnel 备用节点）。
- **v2rayN**：运行 `sb show` 复制节点链接，用“从剪贴板导入”。
- **Clash Verge**：把服务器上 `/root/sing-box-clients/clash-verge.yaml` 导入为本地配置。

节点链接和二维码含凭据，不要分享给别人。

## 注意

- `sb rotate` 后端口会变，记得在云安全组放行新端口、删除旧端口。
- 纯 IPv6 服务器需要客户端网络支持 IPv6；v2rayN 对 IPv6 字面量链接导入有问题，建议用域名做 `--host`。
- WARP 是共享出口 IP，个别网站可能弹验证码；注册方式为非官方的 wgcf 方式，凭据只存服务器本地。
- 默认用户不能删除；删用户后共享的混淆密码等不轮换，如需彻底失效请 `sb rotate`。
