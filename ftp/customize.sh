# shellcheck shell=sh
# 无线 FTP 服务安装脚本：风险提示、迁移旧配置、权限设置。
# 安装框架提供 MODPATH / ui_print / set_perm 等；BusyBox 缺失只警告不 abort。

ui_print "========================================"
ui_print " 无线 FTP 服务 v2.0.0"
ui_print "========================================"
ui_print "⚠️ 安全警告：FTP 是明文协议且匿名免登录，"
ui_print "   同一局域网内的人可嗅探传输内容。"
ui_print "   只在可信网络使用，用完请点「操作」关闭。"
ui_print "关键默认（改配置只改 config.sh）："
ui_print "  - 开机自启 AUTOSTART=1，端口 2121"
ui_print "  - 只读 WRITE=0（不能上传/删除）"
ui_print "  - 只绑定局域网 IP，只允许私网来源连接"
ui_print "  - 根目录 /storage/emulated/0（内部存储）"
ui_print "手动停止后重启不自启，直到再次手动开启。"

# 升级迁移：保留旧模块的 config.sh 与手动停止状态
OLD_DIR="/data/adb/modules/wireless_ftp"
if [ -f "$OLD_DIR/config.sh" ] && [ "$OLD_DIR" != "$MODPATH" ]; then
    cp -f "$OLD_DIR/config.sh" "$MODPATH/config.sh" &&
        ui_print "- 已保留旧版 config.sh 配置"
fi
if [ -f "$OLD_DIR/.disabled" ] && [ "$OLD_DIR" != "$MODPATH" ]; then
    cp -f "$OLD_DIR/.disabled" "$MODPATH/.disabled" &&
        ui_print "- 已保留手动停止状态（重启不自启）"
fi

# BusyBox applet 检查（只警告：安装期路径可能未就绪，运行时会重试）
_bb_found=""
for _bb in /data/adb/magisk/busybox /data/adb/ksu/bin/busybox \
    /data/adb/ap/bin/busybox /system/xbin/busybox /system/bin/busybox; do
    [ -x "$_bb" ] || continue
    _list=$("$_bb" --list 2>/dev/null)
    if printf '%s\n' "$_list" | grep -qx 'tcpsvd' &&
        printf '%s\n' "$_list" | grep -qx 'ftpd'; then
        _bb_found=$_bb
        break
    fi
done
if [ -n "$_bb_found" ]; then
    ui_print "- BusyBox 检查通过: $_bb_found"
else
    ui_print "⚠️ 未检测到含 tcpsvd+ftpd 的 BusyBox，服务可能无法启动"
    ui_print "   （安装期路径可能未就绪，运行时会再次扫描）"
fi

if command -v set_perm_recursive >/dev/null 2>&1; then
    set_perm_recursive "$MODPATH" 0 0 0755 0644
    set_perm "$MODPATH/service.sh" 0 0 0755
    set_perm "$MODPATH/action.sh" 0 0 0755
    set_perm "$MODPATH/uninstall.sh" 0 0 0755
    set_perm "$MODPATH/customize.sh" 0 0 0755
    set_perm "$MODPATH/config.sh" 0 0 0600
else
    chmod 0755 "$MODPATH/service.sh" "$MODPATH/action.sh" \
        "$MODPATH/uninstall.sh" "$MODPATH/customize.sh" 2>/dev/null
    chmod 0600 "$MODPATH/config.sh" 2>/dev/null
fi

ui_print "- 安装完成，重启后生效；模块描述会显示 ftp:// 地址"
ui_print "========================================"
