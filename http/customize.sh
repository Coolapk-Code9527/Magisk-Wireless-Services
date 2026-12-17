#!/system/bin/sh
# Wireless HTTP 安装脚本（被安装器 source，变量 MODPATH/ui_print/set_perm 由框架提供）

ui_print "- Wireless HTTP v2.0.0（极简只读下载服务）"
ui_print "- 警告: 明文 HTTP，无加密；默认开机自启、只绑局域网、只允许私网来源、"
ui_print "  开启 Basic Auth（首次启动生成随机密码）。切勿在公共/不可信网络开启。"
ui_print "- 默认: 端口 9527，根目录 /storage/emulated/0（整个内部存储，知道路径即可下载）"
ui_print "- 配置只改模块目录 config.sh；查看密码点模块「操作」按钮或执行 service.sh status"
ui_print "- 首页 index.html 将在服务启动时部署到根目录；若已有自有首页则不覆盖。"

# 升级迁移：保留旧 config 与状态文件
OLD_MODDIR="/data/adb/modules/wireless_http"
if [ -d "$OLD_MODDIR" ] && [ "$OLD_MODDIR" != "$MODPATH" ]; then
    if [ -f "$OLD_MODDIR/config.sh" ]; then
        cp "$OLD_MODDIR/config.sh" "$MODPATH/config.sh" && ui_print "- 已保留旧版 config.sh（含认证密码）"
    fi
    for _f in .disabled .index_deployed .httpd.meta .fw_state .bound_ip; do
        [ -f "$OLD_MODDIR/$_f" ] && cp "$OLD_MODDIR/$_f" "$MODPATH/$_f"
    done
    [ -f "$MODPATH/.disabled" ] && ui_print "- 检测到手动停止状态，升级后仍不自启，直到手动开启"
fi

# BusyBox httpd 检查：只警告不中止（安装期路径可能未就绪）
_bb_found=""
for _p in /data/adb/magisk/busybox /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /sbin/.magisk/busybox; do
    if [ -x "$_p" ] && "$_p" --list 2>/dev/null | grep -qx 'httpd'; then
        _bb_found=$_p
        break
    fi
done
if [ -n "$_bb_found" ]; then
    ui_print "- BusyBox httpd 可用: $_bb_found"
else
    ui_print "- [警告] 安装期未找到含 httpd 的 BusyBox，服务可能无法启动（开机后会再探测）"
fi

# 权限
if command -v set_perm_recursive >/dev/null 2>&1; then
    set_perm_recursive "$MODPATH" 0 0 0755 0644
fi
for _f in service.sh action.sh customize.sh uninstall.sh; do
    if command -v set_perm >/dev/null 2>&1; then
        set_perm "$MODPATH/$_f" 0 0 0755
    else
        chmod 0755 "$MODPATH/$_f" 2>/dev/null
    fi
done
if command -v set_perm >/dev/null 2>&1; then
    set_perm "$MODPATH/config.sh" 0 0 0600
else
    chmod 0600 "$MODPATH/config.sh" 2>/dev/null
fi

ui_print "- 安装完成，重启后生效（或点操作按钮立即启动）"
