#!/bin/sh
# ruijie_autologin.sh - 锐捷 ePortal 自动登录与在线守护脚本 (Padavan / OpenWrt)
# 配置文件: /etc/storage/ruijie_autologin.conf 或 /etc/ruijie_autologin.conf

PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
TZ=CST-8
export TZ

# ---------------- 默认配置（由配置文件覆盖）----------------
PORTAL=""
USERID=""
PASSWORD=""
SERVICE_RAW="internet"
WAN_IF="eth3"
QUARANTINE_PREFIX=""
FALLBACK_RSA_MOD=""
RSA_BIN="/etc/storage/bin/ruijie_rsa"
EVENT="/etc/storage/ruijie_events.log"
SELF="/etc/storage/bin/ruijie_autologin.sh"

for _cf in /etc/storage/ruijie_autologin.conf /etc/ruijie_autologin.conf; do
    if [ -f "$_cf" ]; then
        # shellcheck disable=SC1090
        . "$_cf"
        break
    fi
done

[ ! -x "$RSA_BIN" ] && [ -x /usr/bin/ruijie_rsa ] && RSA_BIN="/usr/bin/ruijie_rsa"
[ ! -x "$SELF" ] && [ -x /usr/bin/ruijie_autologin.sh ] && SELF="/usr/bin/ruijie_autologin.sh"
[ ! -d /etc/storage ] && EVENT="/etc/ruijie_events.log"

PAGEINFO_URL="http://${PORTAL}/eportal/InterFace.do?method=pageInfo"
LOGIN_URL="http://${PORTAL}/eportal/InterFace.do?method=login"
UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36"
CHECK_204="http://connect.rom.miui.com/generate_204"
CHECK_MSFT="http://www.msftconnecttest.com/connecttest.txt"
PROBE_IP_URL="http://183.2.172.185/"

CJ=/tmp/rj_portal.cookie
LOG=/tmp/rj_portal.log
LOCK=/var/run/rj_portal.lock
DPID=/var/run/rj_daemon.pid
GW_CACHE=/tmp/rj_gw
LOADC=/tmp/rj_locs
BODY=/tmp/rj_body
HDR=/tmp/rj_hdr
IDX=/tmp/rj_index
FAIL_SINCE=/tmp/rj_fail_since
WAN_CD_FILE=/tmp/rj_wan_restart_cd
LAST_SAVE=/tmp/rj_last_save
SAVE=0

log()   { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG"; }
event() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$EVENT"; SAVE=1; }

save_flash_if_needed() {
    [ "$SAVE" != "1" ] && return 0
    if command -v mtd_storage.sh >/dev/null 2>&1; then
        _now=$(date +%s 2>/dev/null)
        _ls=$(cat "$LAST_SAVE" 2>/dev/null)
        if [ -z "$_ls" ] || [ $((_now - _ls)) -ge 300 ]; then
            echo "$_now" > "$LAST_SAVE" 2>/dev/null
            mtd_storage.sh save >/dev/null 2>&1
        fi
    fi
}

get_wan_ip() {
    _ip=$(ifconfig "$WAN_IF" 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1)
    if [ -z "$_ip" ] && command -v ip >/dev/null 2>&1; then
        _ip=$(ip -4 addr show dev "$WAN_IF" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1)
    fi
    printf '%s' "$_ip"
}

is_unready_ip() {
    case "$1" in
        ""|169.254.*) return 0 ;;
    esac
    if [ -n "$QUARANTINE_PREFIX" ]; then
        case "$1" in
            "${QUARANTINE_PREFIX}"*) return 0 ;;
        esac
    fi
    return 1
}

ensure_portal_route() {
    [ -z "$PORTAL" ] && return 0
    _gw=$(route -n 2>/dev/null | awk '$1=="0.0.0.0" {print $2; exit}')
    [ -n "$_gw" ] && echo "$_gw" > "$GW_CACHE" 2>/dev/null
    [ -z "$_gw" ] && _gw=$(cat "$GW_CACHE" 2>/dev/null)
    [ -z "$_gw" ] && return 0
    _cur_pgw=$(route -n 2>/dev/null | awk -v p="$PORTAL" '$1==p {print $2; exit}')
    if [ -n "$_cur_pgw" ] && [ "$_cur_pgw" != "$_gw" ]; then
        route del -host "$PORTAL" 2>/dev/null
        _cur_pgw=""
    fi
    if [ -z "$_cur_pgw" ]; then
        route add -host "$PORTAL" gw "$_gw" dev "$WAN_IF" 2>/dev/null && \
            log "更新门户主机路由 ${PORTAL} -> ${_gw}"
    fi
}

icmp_online() {
    ping -c 1 -W 1 223.5.5.5 >/dev/null 2>&1 && return 0
    ping -c 1 -W 1 119.29.29.29 >/dev/null 2>&1 && return 0
    return 1
}

real_online() {
    _wip=$(get_wan_ip)
    is_unready_ip "$_wip" && return 1
    if icmp_online; then
        _c=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 1 -m 2 "$CHECK_204" 2>/dev/null)
        [ "$_c" = "204" ] && return 0
        _m=$(curl -s --connect-timeout 1 -m 2 "$CHECK_MSFT" 2>/dev/null)
        [ "$_m" = "Microsoft Connect Test" ] && return 0
        return 1
    fi
    _c=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 1 -m 2 "$CHECK_204" 2>/dev/null)
    [ "$_c" = "204" ] && return 0
    return 1
}

dhcp_fast_renew() {
    _force="$1"
    _uh=""
    for _pf in /var/run/udhcpc0.pid "/var/run/udhcpc-${WAN_IF}.pid"; do
        [ -f "$_pf" ] && _uh=$(cat "$_pf" 2>/dev/null) && break
    done
    if [ -n "$_uh" ] && kill -0 "$_uh" 2>/dev/null; then
        if [ "$_force" = "1" ]; then
            kill -USR2 "$_uh" 2>/dev/null
            if command -v usleep >/dev/null 2>&1; then
                usleep 200000
            else
                sleep 1
            fi
        fi
        kill -USR1 "$_uh" 2>/dev/null
    elif command -v udhcpc >/dev/null 2>&1 && [ -x /tmp/udhcpc.script ]; then
        udhcpc -i "$WAN_IF" -s /tmp/udhcpc.script -p /var/run/udhcpc0.pid -t 4 -T 2 -d >/dev/null 2>&1
    elif command -v ubus >/dev/null 2>&1; then
        ubus call network.interface.wan renew >/dev/null 2>&1
    fi

    _i=0
    while [ "$_i" -lt 8 ]; do
        _i=$((_i + 1))
        if command -v usleep >/dev/null 2>&1; then
            usleep 500000
        else
            sleep 1
        fi
        _nwip=$(get_wan_ip)
        if [ -n "$_nwip" ] && ! is_unready_ip "$_nwip"; then
            ensure_portal_route
            return 0
        fi
    done
    ensure_portal_route
    return 1
}

daemon_running() {
    if [ -f "$DPID" ]; then
        _dp=$(cat "$DPID" 2>/dev/null)
        if [ -n "$_dp" ] && kill -0 "$_dp" 2>/dev/null; then
            grep -qa "ruijie_autologin" "/proc/$_dp/cmdline" 2>/dev/null && return 0
        fi
    fi
    return 1
}

start_daemon_bg() {
    daemon_running && return 0
    [ -x "$SELF" ] && "$SELF" daemon </dev/null >/dev/null 2>&1 &
}

extract_qs() {
    for _src in "$@"; do
        [ -s "$_src" ] || continue
        _c=$(grep -o "index\.jsp?[^\"'<> ]*" "$_src" 2>/dev/null \
             | sed 's/^index\.jsp?//; s/&amp;/\&/g')
        [ -z "$_c" ] && continue
        _q=$(printf '%s\n' "$_c" | grep 'wlanuserip' | head -1)
        [ -z "$_q" ] && _q=$(printf '%s\n' "$_c" | head -1)
        if [ -n "$_q" ]; then printf '%s' "$_q"; return 0; fi
    done
    return 1
}

extract_qs_param() {
    printf '%s\n' "$1" | tr '&' '\n' | sed -n "s/^$2=//p" | head -1
}

MODE="$1"

if [ "$MODE" = "qstest" ]; then
    _f="$2"
    [ -z "$_f" ] || [ ! -f "$_f" ] && { echo "用法: $0 qstest <含重定向内容的文件>"; exit 2; }
    _r=$(extract_qs "$_f")
    [ -z "$_r" ] && { echo "(提取失败)"; exit 1; }
    echo "QS=$_r"
    echo "MAC=$(extract_qs_param "$_r" mac)"
    echo "ENC2=$("$RSA_BIN" --enc2 "$_r" | cut -c1-80)..."
    exit 0
fi

if [ -z "$USERID" ] || [ -z "$PASSWORD" ] || [ -z "$PORTAL" ]; then
    echo "错误: 请先在配置文件中填写 USERID, PASSWORD 与 PORTAL"
    exit 2
fi

# ---------------- 常驻秒级守护模式 ----------------
if [ "$MODE" = "daemon" ]; then
    daemon_running && exit 0
    echo $$ > "$DPID" 2>/dev/null
    trap 'rm -f "$DPID" 2>/dev/null' EXIT INT TERM
    log "后台守护进程已启动 (PID=$$)"

    _prev_car=$(cat "/sys/class/net/${WAN_IF}/carrier" 2>/dev/null)
    _tick=0

    while true; do
        _car=$(cat "/sys/class/net/${WAN_IF}/carrier" 2>/dev/null)
        if [ "$_car" = "0" ]; then
            _prev_car="0"
            sleep 2
            continue
        fi

        if [ "$_prev_car" = "0" ] && [ "$_car" = "1" ]; then
            _prev_car="1"
            log "检测到 WAN 口链路恢复，触发重连检测"
            sleep 1
            "$SELF" recover >/dev/null 2>&1
            _tick=0
            continue
        fi
        _prev_car="1"

        _wip=$(get_wan_ip)
        if is_unready_ip "$_wip"; then
            "$SELF" recover >/dev/null 2>&1
            sleep 3
            continue
        fi

        _tick=$((_tick + 1))
        if [ $((_tick % 4)) -eq 0 ]; then
            date '+%Y-%m-%d %H:%M:%S' > /tmp/rj_last_run 2>/dev/null
            if ! icmp_online; then
                sleep 1
                if ! icmp_online; then
                    "$SELF" recover >/dev/null 2>&1
                    sleep 3
                    continue
                fi
            fi
        fi

        if [ "$_tick" -ge 30 ]; then
            _tick=0
            if ! real_online; then
                "$SELF" recover >/dev/null 2>&1
                sleep 3
                continue
            fi
        fi

        sleep 2
    done
    exit 0
fi

if [ -z "$MODE" ]; then
    start_daemon_bg
fi

SERVICE_ENC2=$("$RSA_BIN" --enc2 "$SERVICE_RAW")

# ---------------- 防重叠运行锁 ----------------
if [ -d "$LOCK" ]; then
    _p=$(cat "$LOCK/pid" 2>/dev/null)
    _busy=0
    if [ -n "$_p" ] && kill -0 "$_p" 2>/dev/null; then
        grep -qa "ruijie_autologin" "/proc/$_p/cmdline" 2>/dev/null && _busy=1
    fi
    if [ "$_busy" = "1" ] && [ -z "$(find "$LOCK" -mmin +5 2>/dev/null)" ]; then
        exit 0
    fi
    rm -rf "$LOCK" 2>/dev/null
fi
mkdir -p "$LOCK" 2>/dev/null && echo $$ > "$LOCK/pid" 2>/dev/null
trap 'rm -rf "$LOCK" 2>/dev/null; save_flash_if_needed' EXIT

# ---------------- 日志滚动 & 心跳 ----------------
if [ -f "$LOG" ]; then
    _n=$(wc -l < "$LOG" 2>/dev/null)
    [ -n "$_n" ] && [ "$_n" -gt 400 ] && tail -n 150 "$LOG" > "$LOG.t" && mv "$LOG.t" "$LOG"
fi
if [ -f "$EVENT" ]; then
    _n=$(wc -l < "$EVENT" 2>/dev/null)
    [ -n "$_n" ] && [ "$_n" -gt 80 ] && tail -n 50 "$EVENT" > "$EVENT.t" && mv "$EVENT.t" "$EVENT"
fi
date '+%Y-%m-%d %H:%M:%S' > /tmp/rj_last_run 2>/dev/null

# ---------------- 物理网线检查 ----------------
_car=$(cat "/sys/class/net/${WAN_IF}/carrier" 2>/dev/null)
if [ "$_car" = "0" ]; then
    [ "$MODE" = "verbose" ] && log "WAN ($WAN_IF) 网线未连接 (carrier=0)，跳过"
    exit 0
fi

ensure_portal_route

# ---------------- 1. 真实在线检测 ----------------
if [ "$MODE" != "force" ]; then
    if real_online; then
        if [ -f "$FAIL_SINCE" ]; then
            rm -f "$FAIL_SINCE"
            event "外网连通已恢复 (IP=$(get_wan_ip))"
        fi
        [ "$MODE" = "verbose" ] && log "在线（外网连通，IP=$(get_wan_ip)），保活通过"
        exit 0
    fi
    if [ "$MODE" != "recover" ]; then
        sleep 1
        if real_online; then
            rm -f "$FAIL_SINCE"
            [ "$MODE" = "verbose" ] && log "在线（复核通过），保活通过"
            exit 0
        fi
    fi
fi

_now=$(date +%s 2>/dev/null)
if [ ! -f "$FAIL_SINCE" ]; then
    echo "$_now" > "$FAIL_SINCE" 2>/dev/null
fi
_fs=$(cat "$FAIL_SINCE" 2>/dev/null)
[ -z "$_fs" ] && _fs="$_now"

# ---------------- 2. WAN 无 IP 或处于临时隔离网段时立即重获 DHCP ----------------
_wip=$(get_wan_ip)
if is_unready_ip "$_wip"; then
    log "WAN 当前无有效 IP (${_wip:-none})，释放并重发 DHCP 请求..."
    dhcp_fast_renew 1
    if real_online; then
        rm -f "$FAIL_SINCE"
        event "DHCP 重新绑定成功，外网已恢复 (IP=$(get_wan_ip))"
        exit 0
    fi
fi

# ---------------- 3. 纯 IP 优先抓取 BRAS 重定向 queryString ----------------
fetch_portal_qs() {
    rm -f "$CJ" "$LOADC" "$BODY" "$HDR" "$IDX"
    : > "$LOADC"
    for _probe in "$PROBE_IP_URL" "$CHECK_204" "$CHECK_MSFT"; do
        _u="$_probe"
        _hop=0
        while [ "$_hop" -lt 4 ]; do
            _hop=$((_hop + 1))
            rm -f "$HDR" "$BODY"
            curl -s -o "$BODY" -D "$HDR" --connect-timeout 2 -m 3 -A "$UA" -c "$CJ" -b "$CJ" "$_u" 2>/dev/null
            _loc=$(grep -i '^location:' "$HDR" 2>/dev/null | head -1 \
                   | sed 's/^[Ll]ocation:[[:space:]]*//' | tr -d '\r')
            if [ -n "$_loc" ]; then
                echo "$_loc" >> "$LOADC"
                case "$_loc" in
                    *index\.jsp*)
                        curl -s -o "$IDX" --connect-timeout 2 -m 4 -A "$UA" -c "$CJ" -b "$CJ" "$_loc" 2>/dev/null
                        break ;;
                    *) _u="$_loc" ;;
                esac
            else
                break
            fi
        done
        _got=$(extract_qs "$LOADC" "$BODY" "$IDX")
        if [ -n "$_got" ]; then
            if [ ! -s "$IDX" ]; then
                curl -s -o "$IDX" --connect-timeout 2 -m 4 -A "$UA" -c "$CJ" -b "$CJ" "http://${PORTAL}/eportal/index.jsp?${_got}" 2>/dev/null
            fi
            printf '%s' "$_got"
            return 0
        fi
    done
    return 1
}

qs=$(fetch_portal_qs)

if [ -z "$qs" ]; then
    _elapsed=$((_now - _fs))
    log "外网不通且未捕获门户重定向 (持续=${_elapsed}s, IP=$(get_wan_ip))，尝试 DHCP 续租..."

    if [ "$_elapsed" -ge 8 ] || is_unready_ip "$(get_wan_ip)"; then
        dhcp_fast_renew 1
    else
        dhcp_fast_renew 0
    fi

    if real_online; then
        rm -f "$FAIL_SINCE"
        event "DHCP 续租后外网已恢复 (IP=$(get_wan_ip))"
        exit 0
    fi

    _now2=$(date +%s 2>/dev/null)
    if [ $((_now2 - _fs)) -ge 45 ] && command -v restart_wan >/dev/null 2>&1; then
        _cd=$(cat "$WAN_CD_FILE" 2>/dev/null)
        if [ -z "$_cd" ] || [ "$_now2" -ge "$_cd" ]; then
            echo $((_now2 + 600)) > "$WAN_CD_FILE"
            rm -f "$FAIL_SINCE"
            event "持续断流无重定向满 45s，执行 restart_wan 重新触发接入"
            restart_wan >/dev/null 2>&1
        fi
    fi
    exit 1
fi

log "捕获到 ePortal queryString (${#qs} 字节)"

# ---------------- 4. 按 login_bch.js 协议提交登录 ----------------
do_eportal_login() {
    _qs="$1"
    _mode="$2"
    _qs_enc2=$("$RSA_BIN" --enc2 "$_qs")
    _qs_enc1=$("$RSA_BIN" --enc1 "$_qs")
    _uid_enc2=$("$RSA_BIN" --enc2 "$USERID")
    _mac=$(extract_qs_param "$_qs" mac)
    [ -z "$_mac" ] && _mac="111111111"

    _pi=$(curl -s --connect-timeout 2 -m 4 -A "$UA" -c "$CJ" -b "$CJ" \
          -H "Content-Type: application/x-www-form-urlencoded; charset=UTF-8" \
          -X POST "$PAGEINFO_URL" --data "queryString=${_qs_enc2}" 2>/dev/null)
    _mod=$(printf '%s' "$_pi" | sed -n 's/.*"publicKeyModulus":"\([0-9a-fA-F]*\)".*/\1/p' | head -1)
    _exp=$(printf '%s' "$_pi" | sed -n 's/.*"publicKeyExponent":"\([0-9a-fA-F]*\)".*/\1/p' | head -1)
    [ -z "$_mod" ] && _mod="$FALLBACK_RSA_MOD"
    [ -z "$_exp" ] && _exp="10001"

    if [ "$_mode" = "rsa_enc2" ] && [ -n "$_mod" ]; then
        _pwd=$("$RSA_BIN" "$PASSWORD" "$_mac" "$_mod" "$_exp")
        _body="userId=${_uid_enc2}&password=${_pwd}&service=${SERVICE_ENC2}&queryString=${_qs_enc2}&operatorPwd=&operatorUserId=&validcode=&passwordEncrypt=true"
    elif [ "$_mode" = "rsa_enc1" ] && [ -n "$_mod" ]; then
        _pwd=$("$RSA_BIN" "$PASSWORD" "$_mac" "$_mod" "$_exp")
        _body="userId=${_uid_enc2}&password=${_pwd}&service=${SERVICE_ENC2}&queryString=${_qs_enc1}&operatorPwd=&operatorUserId=&validcode=&passwordEncrypt=true"
    else
        _pwd=$("$RSA_BIN" --enc2 "$PASSWORD")
        _body="userId=${_uid_enc2}&password=${_pwd}&service=${SERVICE_ENC2}&queryString=${_qs_enc2}&operatorPwd=&operatorUserId=&validcode=&passwordEncrypt=false"
    fi

    curl -s --connect-timeout 2 -m 6 -A "$UA" -c "$CJ" -b "$CJ" \
         -H "Content-Type: application/x-www-form-urlencoded; charset=UTF-8" \
         -X POST "$LOGIN_URL" --data "$_body" 2>/dev/null
}

for _try_mode in rsa_enc2 rsa_enc1 plain_enc2; do
    [ -z "$qs" ] && qs=$(fetch_portal_qs)
    [ -z "$qs" ] && break
    resp=$(do_eportal_login "$qs" "$_try_mode")
    log "登录尝试 [$_try_mode] 响应: $(printf '%s' "$resp" | cut -c1-320)"
    if printf '%s' "$resp" | grep -q '"result":"success"'; then
        sleep 1
        if real_online; then
            rm -f "$FAIL_SINCE"
            event "ePortal 自动登录成功 [$_try_mode] (IP=$(get_wan_ip))"
            exit 0
        fi
    fi
    sleep 1
    if real_online; then
        rm -f "$FAIL_SINCE"
        event "外网已恢复连通 [$_try_mode] (IP=$(get_wan_ip))"
        exit 0
    fi
    qs=""
done

event "ePortal 登录未成功，末次响应: $(printf '%s' "$resp" | cut -c1-260)"
exit 1
