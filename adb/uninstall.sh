#!/system/bin/sh
# Wireless ADB 卸载清理：停监听、清防火墙、停 monitor。
# 恢复原端口只在 service.sh cleanup 的防反向开启判定通过时进行。
case "$0" in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac

if [ -f "$MODDIR/service.sh" ]; then
    WIRELESS_LIB_ONLY=0 sh "$MODDIR/service.sh" cleanup
else
    # service.sh 缺失的兜底：仅当当前属性正是配置端口（缺省 5555）时
    # 才关闭并重启 adbd，避免误关他人开启的无线 ADB 或反向开启。
    _port=5555
    if [ -f "$MODDIR/config.sh" ]; then
        _cfg=$(sed -n 's/^PORT=//p' "$MODDIR/config.sh" 2>/dev/null | head -n 1 | tr -d ' \t\r"')
        case "$_cfg" in
            ''|*[!0-9]*) ;;
            *) _port=$_cfg ;;
        esac
    fi
    while [ "${#_port}" -gt 1 ]; do
        case "$_port" in
            0*) _port=${_port#0} ;;
            *) break ;;
        esac
    done
    if [ "$(getprop service.adb.tcp.port 2>/dev/null)" = "$_port" ]; then
        setprop service.adb.tcp.port -1 2>/dev/null
        stop adbd 2>/dev/null
        start adbd 2>/dev/null
    fi
fi
exit 0
