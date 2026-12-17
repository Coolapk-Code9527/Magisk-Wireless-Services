#!/system/bin/sh
# 卸载清理：停监听与 monitor、清防火墙规则、删除本模块部署的 index.html。
MODDIR=${0%/*}
case "$MODDIR" in
    ""|"$0") MODDIR=. ;;
esac
sh "$MODDIR/service.sh" cleanup
exit 0
