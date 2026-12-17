#!/system/bin/sh
# 卸载清理：停监听与已有会话、清防火墙规则。
case $0 in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
sh "$MODDIR/service.sh" cleanup >/dev/null 2>&1
exit 0
