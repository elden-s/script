# relay-setup

一键部署跳板 VPS：nginx 443 SNI 分流、realm UDP 转发、Tailscale Peer Relay、自建 DERP（verify-clients）、BBR，并在部署后自动测试连通性。

## 用法

Debian 12/13 或 Ubuntu 22.04/24.04，以 root 运行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/elden-s/script/main/relay-setup.sh)
```

脚本会以向导方式逐项询问所需信息，不含任何预置的个人配置。

## 运行前准备

1. DERP 域名的 DNS A 记录指向本机公网 IP（如用 Cloudflare，需为 DNS only）。
2. 在控制服务器（Headscale / Tailscale）中生成一个 pre-auth key（可选，不填则手动批准）。
3. 在 VPS 商家防火墙放行：TCP 443、UDP 3478、Peer Relay 端口、UDP 转发端口。

## 运行后

- 测试报告：`/root/relay-setup-report.txt`
- 上次回答（不含密钥）：`/etc/relay-setup/answers.env`，重跑时作为默认值
