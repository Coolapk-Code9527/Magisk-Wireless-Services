#!/system/bin/sh
# Wireless ADB v2.0.0 安装脚本（由模块管理器 source 执行）。

ui_print "*******************************"
ui_print " 无线 ADB（Legacy TCP）v2.0.0"
ui_print "*******************************"
ui_print "! 警告：这是明文 legacy TCP ADB，不是系统无线调试（无 TLS/配对）"
ui_print "! 默认开机自启、固定端口 5555，仅允许私网来源连接"
ui_print "! 仅在可信局域网使用；公共 Wi-Fi 下请手动关闭（操作按钮）"
ui_print "! 手动停止后重启也不会自启，直到再次手动开启"
ui_print "! 配置在模块目录 config.sh（端口/自启/来源/无认证开关）"

# 升级迁移：保留旧 config 与状态文件。
OLD_MODDIR="/data/adb/modules/wireless_adb"
if [ -d "$OLD_MODDIR" ] && [ "$OLD_MODDIR" != "$MODPATH" ]; then
    if [ -f "$OLD_MODDIR/config.sh" ]; then
        cp -f "$OLD_MODDIR/config.sh" "$MODPATH/config.sh"
        ui_print "- 已迁移旧 config.sh"
    fi
    # .prev_port 与 .session_boot 成对迁移：同 boot 升级后停止仍可恢复原值；
    # 跨重启后 session 的 boot_id 不匹配，stop/cleanup 不会把旧端口写回去。
    for _state in .disabled .prev_port .session_boot .fw_port .fw_extra .fw_mode .fw_old_port .fw_ok .fw6_ok; do
        if [ -f "$OLD_MODDIR/$_state" ]; then
            cp -f "$OLD_MODDIR/$_state" "$MODPATH/$_state"
            ui_print "- 已迁移状态文件 $_state"
        fi
    done
fi

# 认证状态提示（只警告，不 abort）。
_secure=$(getprop ro.adb.secure 2>/dev/null)
if [ -n "$_secure" ] && [ "$_secure" != "1" ]; then
    ui_print "! 本机 ro.adb.secure=$_secure，ADB 无 RSA 认证"
    ui_print "! 默认将拒绝开启；确知风险才改 config.sh 的 ALLOW_INSECURE_ADB=1"
fi

# 依赖命令检查（安装期路径可能未就绪，只警告）。
for _cmd in iptables ip6tables ip getprop setprop settings; do
    if ! command -v "$_cmd" >/dev/null 2>&1 && [ ! -x "/system/bin/$_cmd" ]; then
        ui_print "! 未找到命令 $_cmd，相关功能可能不可用（见 README 故障排查）"
    fi
done
if ! command -v busybox >/dev/null 2>&1; then
    ui_print "- 未检测到 busybox（本模块不依赖它，仅提示）"
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/customize.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/config.sh" 0 0 0600
set_perm "$MODPATH/module.prop" 0 0 0644

ui_print "- 安装完成，重启后按 config.sh 生效；也可点模块「操作」立即开关"
