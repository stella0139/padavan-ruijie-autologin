# padavan-ruijie-autologin

用于在 Padavan / OpenWrt 路由器上自动完成锐捷 ePortal Web 认证并保持在线。

适用于有线网开启了 802.1X 客户端类型校验，但支持在自助服务端登记设备 MAC（无感知认证 / MAC 白名单）走 ePortal Web 认证的网络环境。

## 前置条件

- 路由器固件为 Padavan 或 OpenWrt（系统自带 `sh`、`curl`、`crond`）
- 网络自助服务平台支持添加无感认证设备（将路由器 WAN 口 MAC 登记到白名单后，无需运行 PC 客户端即可通过 Web 接口认证激活）

## 目录说明

- `router/ruijie_autologin.sh`：路由器端在线检测与自动登录脚本
- `router/ruijie_autologin.conf.example`：配置文件模板
- `router/post_wan_append.sh`：Padavan `post_wan_script.sh` 触发片段
- `src/ruijie_rsa.c`：纯 C 实现的锐捷 ePortal RSA 加密与双次 URL 编码工具（无外部依赖）
- `bin/ruijie_rsa-mipsel`：预编译的 `mipsel` 静态二进制文件
- `tools/deploy_padavan.py`：Padavan SSH 部署脚本（支持无 SFTP 的 Dropbear）

## 使用方法

### 1. 登记路由器 WAN 口 MAC

在网络自助服务平台将路由器自身的 WAN 口 MAC 地址添加至无感设备列表（Padavan 可通过 SSH 执行 `wan_eeprom_mac` 查看原厂 WAN MAC；若之前开启过 MAC 克隆，需先关闭克隆并恢复原厂 MAC）。

### 2. 修改配置文件

将 `router/ruijie_autologin.conf.example` 复制为 `ruijie_autologin.conf`，按实际情况填写：

```ini
USERID="your_account"
PASSWORD="your_password"
PORTAL="10.254.0.1"
SERVICE_RAW="internet"
WAN_IF="eth3"
QUARANTINE_PREFIX=""
```

- `PORTAL`：未认证时浏览器自动跳转的 ePortal 地址（IP 或域名）
- `SERVICE_RAW`：登录页下拉框对应的服务出口原值（可从浏览器 F12 抓包或页面源码查看，无多出口通常为 `internet` 或留空）
- `WAN_IF`：路由器 WAN 口网卡名称
- `QUARANTINE_PREFIX`（可选）：若上游交换机在无感认证就绪前会临时分配隔离网段 IP（且正式上网 IP 不在该网段），填入前缀后可在检测到隔离 IP 时立即释放并重发 DHCP 请求

### 3. 部署到路由器

**Padavan 自动部署**（默认上传 `bin/ruijie_rsa-mipsel`，其他架构请先自行编译并通过 `--rsa-bin` 指定）：

```bash
pip install paramiko
python tools/deploy_padavan.py --host 192.168.123.1 --user admin --password admin
```

脚本会将文件上传至 `/etc/storage/bin/` 与 `/etc/storage/ruijie_autologin.conf`，启动后台常驻检测进程（`daemon` 模式，并由 `started_script.sh` 与每 2 分钟一次的 `crond` 保活兜底），随后执行 `mtd_storage.sh save` 写入闪存。

**OpenWrt / 手动部署**：

1. 将对应架构的 `ruijie_rsa` 上传至 `/usr/bin/ruijie_rsa`，脚本上传至 `/usr/bin/ruijie_autologin.sh` 并赋予可执行权限（`chmod +x`）。
2. 将配置文件上传至 `/etc/ruijie_autologin.conf`（`chmod 600`）。
3. 添加 `crontab` 定时任务（首次触发时会自动拉起后台 `daemon` 秒级检测进程，也可写入 `/etc/rc.local` 开机启动 `/usr/bin/ruijie_autologin.sh daemon &`）：
   ```cron
   */2 * * * * /usr/bin/ruijie_autologin.sh >/dev/null 2>&1
   ```

### 4. 测试与日志查看

SSH 登录路由器后可手动运行一次测试：

```sh
# Padavan
/etc/storage/bin/ruijie_autologin.sh verbose
cat /tmp/rj_portal.log
```

重登与异常事件会记录在 `/etc/storage/ruijie_events.log`（OpenWrt 为 `/etc/ruijie_events.log`）。

## 编译 `ruijie_rsa`

仓库内仅预编译了 `mipsel` 架构静态二进制（`bin/ruijie_rsa-mipsel`）。如路由器为 ARM / x86 等其他架构，可使用 `gcc` 或 `zig cc` 编译 `src/ruijie_rsa.c`：

```bash
# 本机编译
gcc -Os -s src/ruijie_rsa.c -o ruijie_rsa

# 交叉编译静态二进制 (以 aarch64 为例)
zig cc -target aarch64-linux-musl -Os -static -s src/ruijie_rsa.c -o ruijie_rsa
```

## 技术说明

- **RSA 加密与双次编码**：锐捷 ePortal 前端（`security.js` / `login_bch.js`）在开启 `passwordEncrypt=true` 时，会将 `password + ">" + mac` 整串反转后按小端零填充方式分块做 RSA 加密，同时对 `queryString`、`service`、`userId` 执行两次 `encodeURIComponent`。`ruijie_rsa` 在 C 层复现了该逻辑，公钥在每次登录前通过 `InterFace.do?method=pageInfo` 动态获取。
- **连通性判断**：未认证状态下明文 HTTP 请求常被网关劫持并返回状态码 `200`（响应体为 JS 跳转脚本），不能仅凭 HTTP 200 判断在线；脚本通过 `generate_204` 返回 `204` 及外网 ICMP Ping 判断真实连通性。
- **重定向抓取**：已认证状态下访问门户重定向链末端通常会跳往 `http://123.123.123.123/`，直接使用 `curl -L` 会卡死超时，脚本采用逐跳解析 `Location` 与页面脚本提取 `queryString`。
- **快速断线恢复**：后台 `daemon` 模式在线时每 2 秒检查网卡 `carrier` 与 IP 状态、每 8 秒执行一次纯 IP ICMP 探测，掉线或网口闪断恢复后数秒内即可切入高频重连；针对上游交换机切换 VLAN 导致的旧租约失效，通过向 `udhcpc` 发送 `USR2 + USR1` 直接释放并重新广播 `DHCP DISCOVER`，避免单播续租等待超时。
- **网段冲突处理**：若 ePortal 服务器 IP 恰好落在路由器 LAN 网段内，建议修改路由器 LAN 网段；脚本也会在检测到默认网关变化时自动更新指向 WAN 口的门户主机路由。

## License

[MIT](LICENSE)
