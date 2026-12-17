#!/system/bin/sh
# 操作按钮：运行/等待中则停止，否则启动；输出真实结果。
case $0 in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
SERVICE="$MODDIR/service.sh"

echo "============================="
_status=$(sh "$SERVICE" status 2>/dev/null)
_state=$(printf '%s\n' "$_status" | head -n 1)
case $_state in
    STATE=running|STATE=waiting)
        printf '%s\n' "$_status" | tail -n +2
        echo "动作: 执行停止..."
        echo "-----------------------------"
        sh "$SERVICE" stop
        _rc=$?
        ;;
    *)
        printf '%s\n' "$_status" | tail -n +2
        echo "动作: 执行启动..."
        echo "-----------------------------"
        sh "$SERVICE" start
        _rc=$?
        ;;
esac
echo "============================="
exit $_rc
