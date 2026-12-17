#!/system/bin/sh
# 操作按钮：运行中（含等待网络的 monitor）则停止，否则启动。
# 无论启动还是停止分支都输出认证账号密码（与 README 一致，密码不写入模块描述）。
MODDIR=${0%/*}
case "$MODDIR" in
    ""|"$0") MODDIR=. ;;
esac

# 只在本 shell 内 source 用，绝不能 export：否则子进程 service.sh 也只定义函数不执行
# shellcheck disable=SC2034 # 由下面 source 的 service.sh 读取
WIRELESS_LIB_ONLY=1
# shellcheck disable=SC2034 # 由下面 source 的 service.sh 读取
WIRELESS_MODDIR="$MODDIR"
# shellcheck disable=SC1091
. "$MODDIR/service.sh"
load_config

if is_running || { is_monitor_running && [ ! -f "$DISABLED_FILE" ]; }; then
    echo "- 正在停止 HTTP 服务..."
    WIRELESS_LIB_ONLY=0 WIRELESS_MODDIR="$MODDIR" sh "$MODDIR/service.sh" stop
    _rc=$?
    load_config
    print_credentials
    exit "$_rc"
else
    echo "- 正在启动 HTTP 服务（端口 $PORT）..."
    WIRELESS_LIB_ONLY=0 WIRELESS_MODDIR="$MODDIR" sh "$MODDIR/service.sh" start
    _rc=$?
    if [ "$_rc" = 2 ]; then
        echo "- 已进入等待网络状态，局域网恢复后自动监听；再次点击可取消。"
        load_config
        print_credentials
    elif [ "$_rc" != 0 ]; then
        echo "- 启动未成功，请查看模块目录 log.txt"
    fi
    exit "$_rc"
fi
