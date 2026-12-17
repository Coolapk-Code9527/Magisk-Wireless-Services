#!/system/bin/sh
# Wireless ADB 操作按钮：运行中则停止，否则启动；输出真实结果。
case "$0" in
    */*) MODDIR=${0%/*} ;;
    *) MODDIR=. ;;
esac
SERVICE="$MODDIR/service.sh"

# shellcheck disable=SC2034
WIRELESS_LIB_ONLY=1
# shellcheck disable=SC1090,SC1091
. "$SERVICE"
load_config

if ! valid_port "$PORT"; then
    echo "- PORT 配置无效: $PORT（须为 1024-65535 整数），请检查 config.sh"
    exit 1
fi

if is_running; then
    echo "- 正在关闭无线 ADB（端口 $PORT）..."
    if WIRELESS_LIB_ONLY=0 sh "$SERVICE" stop; then
        if is_running; then
            echo "- 关闭失败：端口 $PORT 仍在监听，请看模块目录 log.txt"
            exit 1
        fi
        echo "- 无线 ADB 已关闭，adbd 已按 USB 模式重启"
        echo "- 手动停止状态已保存，重启后不会自动开启；再点一次操作可重新开启"
        exit 0
    fi
    echo "- 关闭失败，请看模块目录 log.txt"
    exit 1
fi

echo "- 正在开启无线 ADB（端口 $PORT）..."
if [ "$(getprop ro.adb.secure 2>/dev/null)" != "1" ] && ! is_one "$ALLOW_INSECURE_ADB"; then
    echo "- 本机 ro.adb.secure 不为 1，ADB 无 RSA 认证，默认拒绝开启"
    echo "- 如确知风险仍要开启，请改 config.sh 的 ALLOW_INSECURE_ADB=1"
fi
if [ "$(adb_enabled_value)" = "0" ]; then
    echo "- 提示：USB 调试总开关关闭（adb_enabled=0），系统可能拒绝拉起 adbd 或拒绝授权"
fi
if WIRELESS_LIB_ONLY=0 sh "$SERVICE" start; then
    if is_running; then
        IP=$(detect_lan_ip)
        if [ -n "$IP" ]; then
            echo "- 无线 ADB 已开启，电脑执行：adb connect $IP:$PORT"
        else
            echo "- 无线 ADB 已开启（端口 $PORT），暂未探测到局域网 IP，连上 Wi-Fi 后看模块描述"
        fi
        if is_one "$ALLOW_ALL_SOURCES"; then
            echo "- 警告：ALLOW_ALL_SOURCES=1，任意来源可尝试连接"
        else
            echo "- 来源已限制为私网段（另见 config.sh 的 EXTRA_ALLOW_CIDR）"
        fi
        exit 0
    fi
    echo "- 启动未确认成功：端口 $PORT 未监听，请看模块目录 log.txt"
    exit 1
fi
echo "- 开启失败，请看模块目录 log.txt 与模块描述中的原因"
exit 1
