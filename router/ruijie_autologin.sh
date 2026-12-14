#!/bin/sh
# ruijie_autologin.sh - 锐捷 ePortal 自动登录与在线保活脚本 (Padavan / OpenWrt)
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
FALLBACK_RSA_MOD=""
RSA_BIN="/etc/storage/bin/ruijie_rsa"
EVENT="/etc/storage/ruijie_events.log"

for _cf in /etc/storage/ruijie_autologin.conf /etc/ruijie_autologin.conf; do
    if [ -f "$_cf" ]; then
        # shellcheck disable=SC1090
        . "$_cf"
        break
    fi
done

[ ! -x "$RSA_BIN" ] && [ -x /usr/bin/ruijie_rsa ] && RSA_BIN="/usr/bin/ruijie_rsa"
[ ! -d /etc/storage ] && EVENT="/etc/ruijie_events.log"

PAGEINFO_URL="http://${PORTAL}/eportal/InterFace.do?method=pageInfo"
LOGIN_URL="http://${PORTAL}/eportal/InterFace.do?method=login"
UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36"
CHECK_204="http://connect.rom.miui.com/generate_204"
CHECK_MSFT="http://www.msftconnecttest.com/connecttest.txt"

CJ=/tmp/rj_portal.cookie
LOG=/tmp/rj_portal.log
LOCK=/var/run/rj_portal.lock
GW_CACHE=/tmp/rj_gw
LOADC=/tmp/rj_locs
BODY=/tmp/rj_body
HDR=/tmp/rj_hdr
IDX=/tmp/rj_index
FAIL_FILE=/tmp/rj_mab_fails
WAN_CD_FILE=/tmp/rj_wan_restart_cd
SAVE=0

log()   { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG"; }
event() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$EVENT"; SAVE=1; }

save_flash_if_needed() {
    if [ "$SAVE" = "1" ] && command -v mtd_storage.sh >/dev/null 2>&1; then
        mtd_storage.sh save >/dev/null 2>&1
    fi
}

real_online() {
    _c=$(curl -s -o /dev/null -w '%{http_code}' -m 4 "$CHECK_204" 2>/dev/null)
    [ "$_c" = "204" ] && return 0
    ping -c 1 -W 2 223.5.5.5 >/dev/null 2>&1 && return 0
    ping -c 1 -W 2 119.29.29.29 >/dev/null 2>&1 && return 0
    _m=$(curl -s -m 4 "$CHECK_MSFT" 2>/dev/null)
    [ "$_m" = "Microsoft Connect Test" ] && return 0
    return 1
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

SERVICE_ENC2=$("$RSA_BIN" --enc2 "$SERVICE_RAW")

# ---------------- 防重叠运行锁 ----------------
if [ -d "$LOCK" ]; then
    _p=$(cat "$LOCK/pid" 2>/dev/null)
    _busy=0
    if [ -n "$_p" ] && kill -0 "$_p" 2>/dev/null; then
        grep -qa "ruijie_autologin" "/proc/$_p/cmdline" 2>/dev/null && _busy=1
    fi
    if [ "$_busy" = "1" ] && [ -z "$(find "$LOCK" -mmin +10 2>/dev/null)" ]; then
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
    log "WAN ($WAN_IF) 网线未连接 (carrier=0)，跳过"
    exit 0
fi

# ---------------- 门户主机路由兜底（应对门户 IP 与路由器 LAN 同网段情形）----------------
_gw=$(route -n 2>/dev/null | awk '$1=="0.0.0.0" {print $2; exit}')
[ -n "$_gw" ] && echo "$_gw" > "$GW_CACHE" 2>/dev/null
[ -z "$_gw" ] && _gw=$(cat "$GW_CACHE" 2>/dev/null)
if [ -n "$_gw" ] && ! route -n 2>/dev/null | grep -q "^${PORTAL} "; then
    route add -host "$PORTAL" gw "$_gw" dev "$WAN_IF" 2>/dev/null && log "确保门户主机路由 ${PORTAL} -> ${_gw}"
fi

# ---------------- 1. 真实在线检测（兼作无感 2 分钟防闲置保活）----------------
if [ "$MODE" != "force" ]; then
    if real_online; then
        rm -f "$FAIL_FILE"
        [ "$MODE" = "verbose" ] && log "在线（真实外网连通），保活通过"
        exit 0
    fi
    sleep 3
    if real_online; then
        rm -f "$FAIL_FILE"
        [ "$MODE" = "verbose" ] && log "在线（复核通过），保活通过"
        exit 0
    fi
fi

# ---------------- 2. WAN 无 IP 时先触发 DHCP 续租 ----------------
if ! ifconfig "$WAN_IF" 2>/dev/null | grep -q "inet addr"; then
    log "WAN ($WAN_IF) 当前无 IP，触发 DHCP 续租..."
    _uh=$(cat /var/run/udhcpc0.pid 2>/dev/null)
    if [ -n "$_uh" ] && kill -0 "$_uh" 2>/dev/null; then
        kill -USR1 "$_uh" 2>/dev/null
    elif command -v udhcpc >/dev/null 2>&1; then
        udhcpc -i "$WAN_IF" -s /tmp/udhcpc.script -p /var/run/udhcpc0.pid -t 4 -T 3 -b >/dev/null 2>&1
    fi
    _wi=0
    while [ "$_wi" -lt 10 ]; do
        _wi=$((_wi + 1))
        sleep 1
        ifconfig "$WAN_IF" 2>/dev/null | grep -q "inet addr" && break
    done
    if real_online; then
        rm -f "$FAIL_FILE"
        event "DHCP 续租后无感认证自动恢复在线"
        exit 0
    fi
fi

# ---------------- 3. 用外部 HTTP 探针抓取 BRAS 重定向 queryString ----------------
fetch_portal_qs() {
    rm -f "$CJ" "$LOADC" "$BODY" "$HDR" "$IDX"
    : > "$LOADC"
    for _probe in "$CHECK_204" "$CHECK_MSFT" "http://183.2.172.185/"; do
        _u="$_probe"
        _hop=0
        while [ "$_hop" -lt 4 ]; do
            _hop=$((_hop + 1))
            rm -f "$HDR" "$BODY"
            curl -s -o "$BODY" -D "$HDR" -m 6 -A "$UA" -c "$CJ" -b "$CJ" "$_u" 2>/dev/null
            _loc=$(grep -i '^location:' "$HDR" 2>/dev/null | head -1 \
                   | sed 's/^[Ll]ocation:[[:space:]]*//' | tr -d '\r')
            if [ -n "$_loc" ]; then
                echo "$_loc" >> "$LOADC"
                case "$_loc" in
                    *index\.jsp*)
                        curl -s -o "$IDX" -m 6 -A "$UA" -c "$CJ" -b "$CJ" "$_loc" 2>/dev/null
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
                curl -s -o "$IDX" -m 6 -A "$UA" -c "$CJ" -b "$CJ" "http://${PORTAL}/eportal/index.jsp?${_got}" 2>/dev/null
            fi
            printf '%s' "$_got"
            return 0
        fi
    done
    return 1
}

qs=$(fetch_portal_qs)

if [ -z "$qs" ]; then
    _fails=$(cat "$FAIL_FILE" 2>/dev/null)
    [ -z "$_fails" ] && _fails=0
    _fails=$((_fails + 1))
    echo "$_fails" > "$FAIL_FILE"
    log "外网不通且未捕获门户重定向 (连续计数=$_fails)，尝试 DHCP 续租唤醒..."

    _uh=$(cat /var/run/udhcpc0.pid 2>/dev/null)
    [ -n "$_uh" ] && kill -0 "$_uh" 2>/dev/null && kill -USR1 "$_uh" 2>/dev/null
    sleep 4
    if real_online; then
        rm -f "$FAIL_FILE"
        event "DHCP 续租唤醒无感成功，外网已恢复"
        exit 0
    fi

    if [ "$_fails" -ge 3 ] && command -v restart_wan >/dev/null 2>&1; then
        _now=$(date +%s 2>/dev/null)
        _cd=$(cat "$WAN_CD_FILE" 2>/dev/null)
        if [ -z "$_cd" ] || [ "$_now" -ge "$_cd" ]; then
            echo $((_now + 1800)) > "$WAN_CD_FILE"
            rm -f "$FAIL_FILE"
            event "连续 3 轮断流无重定向，执行 restart_wan 重新触发无感接入"
            restart_wan >/dev/null 2>&1
        fi
    fi
    exit 1
fi

log "捕获到 ePortal queryString (${#qs} 字节)"

# ---------------- 4. 按官方 login_bch.js 协议提交登录 ----------------
do_eportal_login() {
    _qs="$1"
    _mode="$2"
    _qs_enc2=$("$RSA_BIN" --enc2 "$_qs")
    _qs_enc1=$("$RSA_BIN" --enc1 "$_qs")
    _uid_enc2=$("$RSA_BIN" --enc2 "$USERID")
    _mac=$(extract_qs_param "$_qs" mac)
    [ -z "$_mac" ] && _mac="111111111"

    _pi=$(curl -s -m 6 -A "$UA" -c "$CJ" -b "$CJ" \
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

    curl -s -m 10 -A "$UA" -c "$CJ" -b "$CJ" \
         -H "Content-Type: application/x-www-form-urlencoded; charset=UTF-8" \
         -X POST "$LOGIN_URL" --data "$_body" 2>/dev/null
}

for _try_mode in rsa_enc2 rsa_enc1 plain_enc2; do
    [ -z "$qs" ] && qs=$(fetch_portal_qs)
    [ -z "$qs" ] && break
    resp=$(do_eportal_login "$qs" "$_try_mode")
    log "登录尝试 [$_try_mode] 响应: $(printf '%s' "$resp" | cut -c1-320)"
    if printf '%s' "$resp" | grep -q '"result":"success"'; then
        sleep 2
        if real_online; then
            rm -f "$FAIL_FILE"
            event "ePortal 自动登录/激活成功 [$_try_mode]"
            exit 0
        fi
    fi
    sleep 1
    if real_online; then
        rm -f "$FAIL_FILE"
        event "外网已恢复连通 [$_try_mode]"
        exit 0
    fi
    qs=""
done

event "ePortal 登录未成功，末次响应: $(printf '%s' "$resp" | cut -c1-260)"
exit 1
