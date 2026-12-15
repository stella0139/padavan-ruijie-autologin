#!/usr/bin/env python3
"""Padavan 路由器一键部署脚本（兼容不含 sftp-server 的 dropbear SSH）。

依赖安装:
    pip install paramiko

用法:
    1. 先复制 router/ruijie_autologin.conf.example 为 ruijie_autologin.conf 并填入账号密码与门户地址；
    2. 运行:
       python tools/deploy_padavan.py --host 192.168.123.1 --user admin --password YOUR_SSH_PWD
"""
import argparse
import os
import sys
import paramiko


def put_bytes(cli: paramiko.SSHClient, payload: bytes, remote_path: str) -> None:
    chan = cli.get_transport().open_session()
    chan.exec_command(f"mkdir -p \"$(dirname '{remote_path}')\" && cat > '{remote_path}'")
    for i in range(0, len(payload), 32768):
        chan.sendall(payload[i:i + 32768])
    chan.shutdown_write()
    rc = chan.recv_exit_status()
    err = chan.recv_stderr(65535).decode("utf-8", "replace").strip()
    chan.close()
    if rc != 0:
        raise RuntimeError(f"上传 {remote_path} 失败 (rc={rc}): {err}")
    print(f"[+] 已上传 {remote_path} ({len(payload)} 字节)")


def run_sh(cli: paramiko.SSHClient, script: str) -> str:
    stdin, stdout, stderr = cli.exec_command("sh -s", timeout=45)
    stdin.write(script.replace("\r\n", "\n"))
    stdin.channel.shutdown_write()
    out = stdout.read().decode("utf-8", "replace")
    err = stderr.read().decode("utf-8", "replace")
    if out.strip():
        print(out.rstrip())
    if err.strip():
        print("[stderr]", err.rstrip())
    return out


def main() -> None:
    ap = argparse.ArgumentParser(description="部署锐捷 ePortal 路由器自动登录脚本 (Padavan)")
    ap.add_argument("--host", default="192.168.123.1", help="路由器管理 IP (默认 192.168.123.1)")
    ap.add_argument("--port", type=int, default=22, help="SSH 端口 (默认 22)")
    ap.add_argument("--user", default="admin", help="SSH 用户名 (默认 admin)")
    ap.add_argument("--password", required=True, help="SSH 密码")
    ap.add_argument("--conf", default="ruijie_autologin.conf", help="本地配置文件路径 (默认 ruijie_autologin.conf)")
    ap.add_argument("--rsa-bin", default="bin/ruijie_rsa-mipsel", help="预编译 ruijie_rsa 路径 (默认 bin/ruijie_rsa-mipsel)")
    args = ap.parse_args()

    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    conf_path = args.conf if os.path.isabs(args.conf) else os.path.join(repo_root, args.conf)
    rsa_path = args.rsa_bin if os.path.isabs(args.rsa_bin) else os.path.join(repo_root, args.rsa_bin)
    sh_path = os.path.join(repo_root, "router", "ruijie_autologin.sh")

    if not os.path.isfile(conf_path):
        sys.exit(f"[!] 找不到配置文件 {conf_path}\n    请先复制 router/ruijie_autologin.conf.example 为 ruijie_autologin.conf 并填写配置。")

    cli = paramiko.SSHClient()
    cli.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    cli.connect(args.host, port=args.port, username=args.user, password=args.password,
                timeout=10, allow_agent=False, look_for_keys=False)
    try:
        print(f"[+] 已连接 {args.user}@{args.host}")
        run_sh(cli, "uname -a")
        put_bytes(cli, open(rsa_path, "rb").read(), "/etc/storage/bin/ruijie_rsa")
        put_bytes(cli, open(sh_path, "rb").read().replace(b"\r\n", b"\n"), "/etc/storage/bin/ruijie_autologin.sh")
        put_bytes(cli, open(conf_path, "rb").read().replace(b"\r\n", b"\n"), "/etc/storage/ruijie_autologin.conf")

        setup_cmd = r"""
chmod 755 /etc/storage/bin/ruijie_rsa /etc/storage/bin/ruijie_autologin.sh
chmod 600 /etc/storage/ruijie_autologin.conf

# 配置每 2 分钟巡检保活 crontab
CRON_F="/etc/storage/cron/crontabs/admin"
mkdir -p /etc/storage/cron/crontabs
touch "$CRON_F"
sed -i '/ruijie_autologin\.sh/d' "$CRON_F"
echo "*/2 * * * * /etc/storage/bin/ruijie_autologin.sh >/dev/null 2>&1" >> "$CRON_F"
killall crond 2>/dev/null
crond -c /etc/storage/cron/crontabs 2>/dev/null

# 配置 post_wan_script.sh
PW="/etc/storage/post_wan_script.sh"
if [ -f "$PW" ] && ! grep -q "ruijie_autologin.sh" "$PW"; then
    cat >> "$PW" << 'EOF'

### -------- WAN 上线自动检测触发 --------
if [ "$1" = "up" ]; then
    if [ -x /etc/storage/bin/ruijie_autologin.sh ]; then
        ( sleep 1; /etc/storage/bin/ruijie_autologin.sh recover ) </dev/null >/dev/null 2>&1 &
    fi
fi
### --------------------------------------
EOF
fi

# 配置 started_script.sh 开机启动后台守护进程
ST="/etc/storage/started_script.sh"
if [ -f "$ST" ] && ! grep -q "ruijie_autologin.sh daemon" "$ST"; then
    cat >> "$ST" << 'EOF'

# 启动锐捷 ePortal 后台快速检测守护进程
if [ -x /etc/storage/bin/ruijie_autologin.sh ]; then
    /etc/storage/bin/ruijie_autologin.sh daemon </dev/null >/dev/null 2>&1 &
fi
EOF
fi

# 立即启动守护进程并固化至闪存
/etc/storage/bin/ruijie_autologin.sh >/dev/null 2>&1 || true
mtd_storage.sh save
echo "[+] 部署完成并已固化至路由器闪存！"
"""
        run_sh(cli, setup_cmd)
    finally:
        cli.close()


if __name__ == "__main__":
    main()
