### -------- WAN 上线触发 ePortal 检测 --------
if [ "$1" = "up" ]; then
    if [ -x /etc/storage/bin/ruijie_autologin.sh ]; then
        ( sleep 1; /etc/storage/bin/ruijie_autologin.sh recover ) </dev/null >/dev/null 2>&1 &
    fi
fi
### -------------------------------------------
