### -------- 校园网门户主机路由与 WAN 上线触发 --------
if [ "$1" = "up" ]; then
    if [ -x /etc/storage/bin/ruijie_autologin.sh ]; then
        ( sleep 8; /etc/storage/bin/ruijie_autologin.sh ) >/dev/null 2>&1 &
    fi
fi
### ---------------------------------------------------
