#!/system/bin/sh
# Wireless HTTP 服务管理脚本（BusyBox httpd，只读下载）
# 用法: service.sh [boot|start|stop|restart|status|monitor|cleanup]
# WIRELESS_LIB_ONLY=1 时只定义函数，供本地测试 source 使用。
# Android /system/bin/sh（mksh）支持 local，故禁用 SC3043。
# shellcheck disable=SC3043

MODDIR=${WIRELESS_MODDIR:-${0%/*}}
case "$MODDIR" in
    ""|"$0") MODDIR=. ;;
esac
# 规范化为绝对路径，保证 monitor 身份校验时 $MODDIR/service.sh 字符串稳定一致
_moddir_abs=$(cd "$MODDIR" 2>/dev/null && pwd)
[ -n "$_moddir_abs" ] && MODDIR=$_moddir_abs
unset _moddir_abs
CONFIG_FILE="$MODDIR/config.sh"
PROP_FILE="$MODDIR/module.prop"
LOG_FILE="$MODDIR/log.txt"
PID_FILE="$MODDIR/.httpd.pid"
MONITOR_PID_FILE="$MODDIR/.monitor.pid"
META_FILE="$MODDIR/.httpd.meta"
FW_STATE_FILE="$MODDIR/.fw_state"
BOUND_IP_FILE="$MODDIR/.bound_ip"
DISABLED_FILE="$MODDIR/.disabled"
LOCK_DIR="$MODDIR/.lock"
HTTPD_CONF="$MODDIR/httpd.conf"
INDEX_MARKER="$MODDIR/.index_deployed"
FW_COMMENT="wireless_http"
# 以下两个仅供本地 mock 测试注入，正常运行走真实 /proc
PROC_ROOT=${WIRELESS_PROC_ROOT:-/proc}
OLD_INDEX_SHA256="65b6a73c01231853c00e7064d516a0eb17ab5978c5dd7e379b4d992857817aa0"
PRIVATE_CIDRS="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"

export PATH="/system/bin:/system/xbin:/vendor/bin:/product/bin:$PATH"

# 配置默认值（config.sh 覆盖）
PORT=9527
ROOT="/storage/emulated/0"
AUTOSTART=1
BIND_MODE=lan
ALLOW_ALL_SOURCES=0
EXTRA_ALLOW_CIDR=""
AUTH=1
AUTH_USER="admin"
AUTH_PASS=""
ALLOW_DANGEROUS_ROOT=0

BB=""
FW_OK=1
FW_LOG=1
FW_DEGRADED=0
INDEX_CONFLICT=0
CONFIG_ERROR=""
LOCK_HELD=0
META_IP=""
META_PORT=""
META_ROOT=""

load_config() {
    PORT=9527
    ROOT="/storage/emulated/0"
    AUTOSTART=1
    BIND_MODE=lan
    ALLOW_ALL_SOURCES=0
    EXTRA_ALLOW_CIDR=""
    AUTH=1
    AUTH_USER="admin"
    AUTH_PASS=""
    ALLOW_DANGEROUS_ROOT=0
    if [ -f "$CONFIG_FILE" ]; then
        # shellcheck disable=SC1090,SC1091
        . "$CONFIG_FILE"
    fi
}

# ---------- 纯函数（可本地测试） ----------

is_uint() {
    case "$1" in
        ""|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

valid_port() {
    is_uint "$1" || return 1
    [ "$1" -ge 1024 ] && [ "$1" -le 65535 ]
}

valid_ipv4() {
    local _ip="$1" _o1 _o2 _o3 _o4 _rest
    case "$_ip" in
        *[!0-9.]*|"") return 1 ;;
    esac
    _o1=${_ip%%.*}; _rest=${_ip#*.}
    [ "$_rest" != "$_ip" ] || return 1
    _o2=${_rest%%.*}; _rest=${_rest#*.}
    _o3=${_rest%%.*}; _o4=${_rest#*.}
    case "$_o4" in
        *.*) return 1 ;;
    esac
    for _o in "$_o1" "$_o2" "$_o3" "$_o4"; do
        is_uint "$_o" || return 1
        [ "$_o" -le 255 ] || return 1
        case "$_o" in
            0?*) return 1 ;;
        esac
    done
    return 0
}

is_private_ipv4() {
    valid_ipv4 "$1" || return 1
    local _o1 _o2 _rest
    _o1=${1%%.*}; _rest=${1#*.}; _o2=${_rest%%.*}
    case "$_o1" in
        10|192) [ "$_o1" = 10 ] && return 0; [ "$_o2" = 168 ] && return 0; return 1 ;;
        172) [ "$_o2" -ge 16 ] && [ "$_o2" -le 31 ] && return 0; return 1 ;;
        *) return 1 ;;
    esac
}

valid_cidr() {
    local _ip="${1%/*}" _prefix="${1##*/}"
    [ "$_ip" != "$1" ] || return 1
    valid_ipv4 "$_ip" || return 1
    is_uint "$_prefix" || return 1
    [ "$_prefix" -le 32 ]
}

is_bool() {
    [ "$1" = 0 ] || [ "$1" = 1 ]
}

# 去掉首尾空格/制表符（EXTRA_ALLOW_CIDR 容忍逗号后空格）
trim_ws() {
    printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

# 从 ip -4 addr 输出（stdin）中挑局域网私网 IPv4：
# 只认 wlan/swlan/eth/ap/softap/rndis/usb/br 接口，避开移动数据与 VPN 隧道。
parse_lan_ip() {
    awk '
        /^[0-9]+:/ {
            iface = $2
            sub(/:$/, "", iface)
            sub(/@.*/, "", iface)
            ok = (iface ~ /^(wlan|swlan|eth|ap|softap|rndis|usb|br)/)
            next
        }
        ok && /inet / {
            ip = $2
            sub(/\/.*/, "", ip)
            split(ip, o, ".")
            if (o[1] == 10 || (o[1] == 172 && o[2] >= 16 && o[2] <= 31) || (o[1] == 192 && o[2] == 168)) {
                print ip
                exit
            }
        }
    '
}

detect_lan_ip() {
    ip -4 addr show 2>/dev/null | parse_lan_ip
}

escape_sed_repl() {
    printf '%s' "$1" | sed 's/[\\&|]/\\&/g'
}

gen_password() {
    # 12 位字母数字随机密码
    tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c 12
    printf '\n'
}

# 生成 httpd.conf 内容到 stdout（AUTH=1 时一行 /:user:pass）
httpd_conf_content() {
    if [ "$AUTH" = 1 ]; then
        printf '/:%s:%s\n' "$AUTH_USER" "$AUTH_PASS"
    fi
}

validate_config() {
    CONFIG_ERROR=""
    valid_port "$PORT" || { CONFIG_ERROR="PORT 无效（须为 1024-65535 整数）: $PORT"; return 1; }
    case "$ROOT" in
        /*) ;;
        *) CONFIG_ERROR="ROOT 必须是绝对路径: $ROOT"; return 1 ;;
    esac
    if [ "$ALLOW_DANGEROUS_ROOT" != 1 ]; then
        case "$ROOT" in
            /|/data|/data/|/system|/system/|/vendor|/vendor/|/product|/product/)
                CONFIG_ERROR="ROOT 为危险目录已被拒绝: $ROOT（如确需使用请设 ALLOW_DANGEROUS_ROOT=1）"
                return 1
                ;;
        esac
    fi
    is_bool "$AUTOSTART" || { CONFIG_ERROR="AUTOSTART 须为 0 或 1"; return 1; }
    is_bool "$ALLOW_ALL_SOURCES" || { CONFIG_ERROR="ALLOW_ALL_SOURCES 须为 0 或 1"; return 1; }
    is_bool "$AUTH" || { CONFIG_ERROR="AUTH 须为 0 或 1"; return 1; }
    is_bool "$ALLOW_DANGEROUS_ROOT" || { CONFIG_ERROR="ALLOW_DANGEROUS_ROOT 须为 0 或 1"; return 1; }
    case "$BIND_MODE" in
        lan|all) ;;
        *) CONFIG_ERROR="BIND_MODE 须为 lan 或 all"; return 1 ;;
    esac
    if [ -n "$EXTRA_ALLOW_CIDR" ]; then
        local _rest="$EXTRA_ALLOW_CIDR" _cidr
        while [ -n "$_rest" ]; do
            case "$_rest" in
                *,*) _cidr=${_rest%%,*}; _rest=${_rest#*,} ;;
                *) _cidr=$_rest; _rest="" ;;
            esac
            _cidr=$(trim_ws "$_cidr")
            [ -n "$_cidr" ] || continue
            valid_cidr "$_cidr" || { CONFIG_ERROR="EXTRA_ALLOW_CIDR 含无效 IPv4 CIDR: $_cidr"; return 1; }
        done
    fi
    if [ "$AUTH" = 1 ]; then
        case "$AUTH_USER" in
            ""|*:*|*" "*)
                CONFIG_ERROR="AUTH_USER 不能为空且不能含冒号或空格"
                return 1
                ;;
        esac
        case "$AUTH_PASS" in
            *:*|*'"'*|*'$'*|*'`'*|*\\*)
                CONFIG_ERROR="AUTH_PASS 不能含冒号、引号、美元符、反引号或反斜杠"
                return 1
                ;;
        esac
    fi
    return 0
}

# ---------- 日志与描述 ----------

log_msg() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$1" >> "$LOG_FILE" 2>/dev/null
}

rotate_log() {
    [ -f "$LOG_FILE" ] || return 0
    local _size
    _size=$(wc -c < "$LOG_FILE" 2>/dev/null | tr -d ' ')
    if is_uint "$_size" && [ "$_size" -gt 65536 ]; then
        tail -c 32768 "$LOG_FILE" > "$LOG_FILE.tmp" 2>/dev/null && mv "$LOG_FILE.tmp" "$LOG_FILE"
    fi
}

set_desc() {
    [ -f "$PROP_FILE" ] || return 1
    local _cur
    _cur=$(sed -n 's/^description=//p' "$PROP_FILE" 2>/dev/null | head -n 1)
    [ "$_cur" = "$1" ] && return 0
    local _esc _tmp="$PROP_FILE.tmp.$$"
    _esc=$(escape_sed_repl "$1")
    if grep -q '^description=' "$PROP_FILE" 2>/dev/null; then
        sed "s|^description=.*|description=$_esc|" "$PROP_FILE" > "$_tmp" || { rm -f "$_tmp"; return 1; }
    else
        if ! cat "$PROP_FILE" > "$_tmp" || ! printf 'description=%s\n' "$1" >> "$_tmp"; then
            rm -f "$_tmp"; return 1
        fi
    fi
    chmod 0644 "$_tmp" 2>/dev/null
    mv "$_tmp" "$PROP_FILE"
}

# ---------- BusyBox ----------

busybox_has_httpd() {
    [ -x "$1" ] || return 1
    "$1" --list 2>/dev/null | grep -qx 'httpd'
}

find_busybox() {
    [ -n "$BB" ] && return 0
    local _p _magisk_path
    _magisk_path=$(magisk --path 2>/dev/null)
    for _p in \
        "${_magisk_path:+$_magisk_path/.magisk/busybox}" \
        /data/adb/magisk/busybox \
        /data/adb/ksu/bin/busybox \
        /data/adb/ap/bin/busybox \
        /sbin/.magisk/busybox \
        "$(command -v busybox 2>/dev/null)" \
        /system/bin/busybox /system/xbin/busybox
    do
        [ -n "$_p" ] || continue
        if busybox_has_httpd "$_p"; then
            BB=$_p
            return 0
        fi
    done
    return 1
}

file_sha256() {
    local _out
    if command -v sha256sum >/dev/null 2>&1; then
        _out=$(sha256sum "$1" 2>/dev/null)
    elif [ -n "$BB" ]; then
        _out=$("$BB" sha256sum "$1" 2>/dev/null)
    else
        return 1
    fi
    [ -n "$_out" ] || return 1
    printf '%s' "${_out%% *}"
}

# ---------- 并发锁 ----------
# owner 记录 boot_id+PID+精确 cmdline：跨重启（boot_id 不同）直接回收，
# 同 boot 内 PID 被复用时靠 cmdline 不匹配回收，避免 stale 锁永久堵死启停。

boot_id() {
    if [ -n "${WIRELESS_BOOT_ID:-}" ]; then
        printf '%s' "$WIRELESS_BOOT_ID"
    else
        cat "$PROC_ROOT/sys/kernel/random/boot_id" 2>/dev/null
    fi
}

# 进程 cmdline 拼成空格分隔单行
proc_cmdline() {
    tr '\0' ' ' < "$PROC_ROOT/$1/cmdline" 2>/dev/null | sed 's/ *$//'
}

write_lock_owner() {
    local _tmp="$LOCK_DIR/.owner.tmp.$$"
    {
        printf 'pid=%s\n' "$$"
        printf 'boot_id=%s\n' "$(boot_id)"
        printf 'cmdline=%s\n' "$(proc_cmdline "$$")"
    } > "$_tmp" 2>/dev/null && mv "$_tmp" "$LOCK_DIR/owner"
}

# 读取 owner 到全局 LOCK_OWNER_PID/BOOT/CMDLINE（兼容旧版单行 PID 格式）
read_lock_owner() {
    LOCK_OWNER_PID=""
    LOCK_OWNER_BOOT=""
    LOCK_OWNER_CMDLINE=""
    [ -f "$LOCK_DIR/owner" ] || return 1
    local _line
    while IFS= read -r _line || [ -n "$_line" ]; do
        case "$_line" in
            pid=*) LOCK_OWNER_PID=${_line#pid=} ;;
            boot_id=*) LOCK_OWNER_BOOT=${_line#boot_id=} ;;
            cmdline=*) LOCK_OWNER_CMDLINE=${_line#cmdline=} ;;
            *) is_uint "$_line" && LOCK_OWNER_PID=$_line ;;
        esac
    done < "$LOCK_DIR/owner"
    return 0
}

# owner 是否仍是活着的锁持有者（0=是，1=stale 可回收）
lock_owner_alive() {
    read_lock_owner || return 1
    is_uint "$LOCK_OWNER_PID" || return 1
    local _boot
    _boot=$(boot_id)
    if [ -n "$LOCK_OWNER_BOOT" ] && [ -n "$_boot" ] && [ "$LOCK_OWNER_BOOT" != "$_boot" ]; then
        return 1
    fi
    kill -0 "$LOCK_OWNER_PID" 2>/dev/null || return 1
    local _cur_cmd
    _cur_cmd=$(proc_cmdline "$LOCK_OWNER_PID")
    if [ -n "$LOCK_OWNER_CMDLINE" ]; then
        [ "$_cur_cmd" = "$LOCK_OWNER_CMDLINE" ] || return 1
    else
        # 旧版 owner 无 boot/cmdline：进程 cmdline 必须含本模块 service.sh 才认
        case " $_cur_cmd " in
            *" $MODDIR/service.sh "*) ;;
            *) return 1 ;;
        esac
    fi
    return 0
}

acquire_lock() {
    [ "$LOCK_HELD" = 1 ] && return 0
    local _i=0 _snapshot
    while [ "$_i" -lt 50 ]; do
        if mkdir "$LOCK_DIR" 2>/dev/null; then
            write_lock_owner
            LOCK_HELD=1
            return 0
        fi
        if lock_owner_alive; then
            sleep 1
            _i=$((_i + 1))
            continue
        fi
        # stale：空 owner 先给宽限期（对方可能刚 mkdir 未写 owner）
        if [ -z "$LOCK_OWNER_PID" ] && [ "$_i" -lt 5 ]; then
            sleep 1; _i=$((_i + 1)); continue
        fi
        # 回收前复核 owner 未变化，降低误删他人新锁的竞态窗口
        _snapshot=$(cat "$LOCK_DIR/owner" 2>/dev/null)
        sleep 1
        if [ "$(cat "$LOCK_DIR/owner" 2>/dev/null)" = "$_snapshot" ] && ! lock_owner_alive; then
            log_msg "回收 stale 锁（owner pid=${LOCK_OWNER_PID:-未知} boot=${LOCK_OWNER_BOOT:-旧格式}）"
            rm -rf "$LOCK_DIR" 2>/dev/null
        fi
        _i=$((_i + 1))
    done
    log_msg "获取锁超时（owner pid=${LOCK_OWNER_PID:-未知}）"
    return 1
}

release_lock() {
    [ "$LOCK_HELD" = 1 ] || return 0
    LOCK_HELD=0
    if read_lock_owner && [ "$LOCK_OWNER_PID" = "$$" ]; then
        rm -rf "$LOCK_DIR" 2>/dev/null
    fi
    return 0
}

# ---------- 进程校验（PID 文件 + cmdline 精确匹配，防误杀/PID 复用） ----------

read_pid() {
    local _pid
    _pid=$(cat "$1" 2>/dev/null)
    is_uint "$_pid" || return 1
    printf '%s' "$_pid"
}

# 监听 meta：记录实际绑定 IP/端口/ROOT，停服与改配置对账都以它为准，
# 不依赖当前 config（改过 PORT 也能停掉旧监听，不留孤儿）。
write_meta() {
    local _tmp="$META_FILE.tmp.$$"
    {
        printf 'ip=%s\n' "$1"
        printf 'port=%s\n' "$2"
        printf 'root=%s\n' "$3"
    } > "$_tmp" 2>/dev/null && mv "$_tmp" "$META_FILE"
    printf '%s\n' "$1" > "$BOUND_IP_FILE"
}

read_meta() {
    META_IP=""
    META_PORT=""
    META_ROOT=""
    if [ -f "$META_FILE" ]; then
        local _line
        while IFS= read -r _line || [ -n "$_line" ]; do
            case "$_line" in
                ip=*) META_IP=${_line#ip=} ;;
                port=*) META_PORT=${_line#port=} ;;
                root=*) META_ROOT=${_line#root=} ;;
            esac
        done < "$META_FILE"
    elif [ -f "$BOUND_IP_FILE" ]; then
        # 旧版只有 .bound_ip，端口按当前配置推断
        META_IP=$(cat "$BOUND_IP_FILE" 2>/dev/null)
        META_PORT=$PORT
        META_ROOT=$ROOT
    fi
    valid_port "$META_PORT" || META_PORT=""
    return 0
}

# $1=pid $2=listener|monitor $3=期望端口(可选) $4=期望ROOT(可选)
# monitor 必须精确匹配本模块 $MODDIR/service.sh，防跨模块误认/误杀。
pid_is_ours() {
    local _pid="$1" _kind="$2" _want_port="${3:-$PORT}" _want_root="${4:-}"
    local _arg _has_prog=0 _has_port=0 _has_root=1 _prev=""
    is_uint "$_pid" || return 1
    [ -r "$PROC_ROOT/$_pid/cmdline" ] || return 1
    kill -0 "$_pid" 2>/dev/null || return 1
    [ -n "$_want_root" ] && _has_root=0
    while IFS= read -r _arg; do
        case "$_kind" in
            listener)
                [ "$_arg" = "httpd" ] && _has_prog=1
                if [ "$_prev" = "-p" ]; then
                    case "$_arg" in
                        "$_want_port"|*":$_want_port") _has_port=1 ;;
                    esac
                fi
                if [ "$_prev" = "-h" ] && [ "$_arg" = "$_want_root" ]; then
                    _has_root=1
                fi
                ;;
            monitor)
                [ "$_arg" = "$MODDIR/service.sh" ] && _has_prog=1
                [ "$_arg" = "monitor" ] && _has_port=1
                ;;
        esac
        _prev=$_arg
    done <<EOF
$(tr '\0' '\n' < "$PROC_ROOT/$_pid/cmdline" 2>/dev/null)
EOF
    [ "$_has_prog" = 1 ] && [ "$_has_port" = 1 ] && [ "$_has_root" = 1 ]
}

listener_pid() {
    local _pid
    _pid=$(read_pid "$PID_FILE") || return 1
    read_meta
    pid_is_ours "$_pid" listener "${META_PORT:-$PORT}" "$META_ROOT" || return 1
    printf '%s' "$_pid"
}

monitor_pid() {
    local _pid
    _pid=$(read_pid "$MONITOR_PID_FILE") || return 1
    pid_is_ours "$_pid" monitor || return 1
    printf '%s' "$_pid"
}

is_running() {
    listener_pid >/dev/null 2>&1
}

is_monitor_running() {
    monitor_pid >/dev/null 2>&1
}

# TERM 后等待，仍存活且身份未变才 KILL；$3/$4 为期望端口/ROOT（listener 用 meta 值）
kill_verified() {
    local _pid="$1" _kind="$2" _want_port="${3:-}" _want_root="${4:-}" _i=0
    pid_is_ours "$_pid" "$_kind" "$_want_port" "$_want_root" || return 0
    kill "$_pid" 2>/dev/null
    while [ "$_i" -lt 3 ]; do
        pid_is_ours "$_pid" "$_kind" "$_want_port" "$_want_root" || return 0
        sleep 1
        _i=$((_i + 1))
    done
    if pid_is_ours "$_pid" "$_kind" "$_want_port" "$_want_root"; then
        kill -9 "$_pid" 2>/dev/null
    fi
    return 0
}

# ---------- 防火墙 ----------
# 规则带 -m comment --comment wireless_http 归属标记，只删自有规则；
# -m comment 不可用时降级为无标记规则并在日志/描述标注（FW_DEGRADED）。
# .fw_state 记录上次应用的端口/模式/额外网段/是否带标记，改配置后旧规则也能清净。

all_allow_cidrs() {
    # $1=额外网段串（默认取当前配置），输出空格分隔且去空格
    local _extra="${1-$EXTRA_ALLOW_CIDR}" _rest _cidr
    printf '%s' "$PRIVATE_CIDRS"
    _rest=$_extra
    while [ -n "$_rest" ]; do
        case "$_rest" in
            *,*) _cidr=${_rest%%,*}; _rest=${_rest#*,} ;;
            *) _cidr=$_rest; _rest="" ;;
        esac
        _cidr=$(trim_ws "$_cidr")
        [ -n "$_cidr" ] && printf ' %s' "$_cidr"
    done
    printf '\n'
}

# $1=op(-C/-I/-D) $2=端口 $3=来源CIDR(空=任意) $4=目标 $5=1带标记/0无标记
fw_rule() {
    if [ "$5" = 1 ]; then
        if [ -n "$3" ]; then
            iptables "$1" INPUT -p tcp -s "$3" --dport "$2" -m comment --comment "$FW_COMMENT" -j "$4" 2>/dev/null
        else
            iptables "$1" INPUT -p tcp --dport "$2" -m comment --comment "$FW_COMMENT" -j "$4" 2>/dev/null
        fi
    else
        if [ -n "$3" ]; then
            iptables "$1" INPUT -p tcp -s "$3" --dport "$2" -j "$4" 2>/dev/null
        else
            iptables "$1" INPUT -p tcp --dport "$2" -j "$4" 2>/dev/null
        fi
    fi
}

# 探测 -m comment 是否可用（规则不存在不等于不支持，看报错文案）
fw_comment_supported() {
    local _out
    _out=$(iptables -C INPUT -p tcp --dport "$1" -m comment --comment "$FW_COMMENT" -j DROP 2>&1)
    case "$_out" in
        *"Couldn't load match"*|*"No chain/target/match"*|*"unknown option"*|*"No such file"*)
            return 1 ;;
        *) return 0 ;;
    esac
}

read_fw_state() {
    FW_STATE_PORT=""
    FW_STATE_EXTRA=""
    FW_STATE_COMMENT=""
    [ -f "$FW_STATE_FILE" ] || return 1
    local _line
    while IFS= read -r _line || [ -n "$_line" ]; do
        case "$_line" in
            port=*) FW_STATE_PORT=${_line#port=} ;;
            extra=*) FW_STATE_EXTRA=${_line#extra=} ;;
            comment=*) FW_STATE_COMMENT=${_line#comment=} ;;
        esac
    done < "$FW_STATE_FILE"
    return 0
}

write_fw_state() {
    local _tmp="$FW_STATE_FILE.tmp.$$"
    {
        printf 'port=%s\n' "$PORT"
        printf 'extra=%s\n' "$EXTRA_ALLOW_CIDR"
        printf 'comment=%s\n' "$1"
    } > "$_tmp" 2>/dev/null && mv "$_tmp" "$FW_STATE_FILE"
}

# 删除某端口上指定标记模式的全部自有规则（$1=端口 $2=标记模式 $3=额外网段串）
fw_delete_rules() {
    local _port="$1" _marked="$2" _cidr
    for _cidr in $(all_allow_cidrs "$3"); do
        while fw_rule -D "$_port" "$_cidr" ACCEPT "$_marked"; do :; done
    done
    while fw_rule -D "$_port" "" ACCEPT "$_marked"; do :; done
    while fw_rule -D "$_port" "" DROP "$_marked"; do :; done
}

fw_add() {
    FW_OK=1
    FW_DEGRADED=0
    if ! command -v iptables >/dev/null 2>&1; then
        FW_OK=0
        log_msg "防火墙失败: 未找到 iptables"
        return 1
    fi
    local _marked=1
    fw_comment_supported "$PORT" || _marked=0
    # 先清掉旧模式/旧网段的自有规则（同端口），再按当前配置重建，保证顺序：
    # 私网 ACCEPT 插到链首，位于 DROP 之上；重建期间 DROP 始终在位（fail-closed）。
    read_fw_state
    # 只删自有 ACCEPT 重建顺序；DROP 全程保留在位，避免重建窗口暴露
    local _cidr
    for _cidr in $(all_allow_cidrs "$EXTRA_ALLOW_CIDR,$FW_STATE_EXTRA"); do
        while fw_rule -D "$PORT" "$_cidr" ACCEPT "$_marked"; do :; done
    done
    while fw_rule -D "$PORT" "" ACCEPT "$_marked"; do :; done
    if [ "$_marked" = 1 ] && [ ! -f "$FW_STATE_FILE" ]; then
        # 旧版无标记规则迁移清理：仅当从未写过 fw_state 时按旧形态删一次
        fw_delete_rules "$PORT" 0 "$EXTRA_ALLOW_CIDR"
    fi
    if [ "$_marked" = 0 ]; then
        FW_DEGRADED=1
        log_msg "防火墙降级: iptables 不支持 -m comment，规则无归属标记，清理时按形态匹配"
    fi
    if [ "$ALLOW_ALL_SOURCES" = 1 ]; then
        while fw_rule -D "$PORT" "" DROP "$_marked"; do :; done
        fw_rule -I "$PORT" "" ACCEPT "$_marked" || {
            FW_OK=0; log_msg "防火墙失败: 插入 ACCEPT 任意来源规则失败"
        }
    else
        if ! fw_rule -C "$PORT" "" DROP "$_marked"; then
            fw_rule -I "$PORT" "" DROP "$_marked" || {
                FW_OK=0; log_msg "防火墙失败: 插入 DROP 规则失败"
            }
        fi
        for _cidr in $(all_allow_cidrs); do
            fw_rule -I "$PORT" "$_cidr" ACCEPT "$_marked" || {
                FW_OK=0; log_msg "防火墙失败: 插入 ACCEPT $_cidr 规则失败"
            }
        done
    fi
    write_fw_state "$_marked"
    if [ "$FW_OK" = 1 ] && [ "$FW_LOG" = 1 ]; then
        log_msg "防火墙规则已就绪（端口 $PORT，ALLOW_ALL_SOURCES=$ALLOW_ALL_SOURCES，标记=$_marked）"
    fi
    [ "$FW_OK" = 1 ]
}

# 清理自有规则：覆盖当前端口、fw_state 旧端口、meta 监听端口（去重靠重复删除无害）
fw_remove() {
    command -v iptables >/dev/null 2>&1 || return 0
    read_fw_state
    read_meta
    local _ports="$PORT" _p
    [ -n "$FW_STATE_PORT" ] && _ports="$_ports $FW_STATE_PORT"
    [ -n "$META_PORT" ] && _ports="$_ports $META_PORT"
    for _p in $_ports; do
        valid_port "$_p" || continue
        fw_delete_rules "$_p" 1 "$EXTRA_ALLOW_CIDR,$FW_STATE_EXTRA"
        if [ ! -f "$FW_STATE_FILE" ] || [ "$FW_STATE_COMMENT" = 0 ]; then
            # 旧版无标记规则或降级模式：按形态清理
            fw_delete_rules "$_p" 0 "$EXTRA_ALLOW_CIDR,$FW_STATE_EXTRA"
        fi
    done
    rm -f "$FW_STATE_FILE"
    log_msg "防火墙规则已清理（端口 $_ports）"
    return 0
}

# ---------- 认证与 httpd.conf ----------

# 把 AUTH_PASS 写回 config.sh（保留其他配置），权限 0600
persist_password() {
    local _tmp="$CONFIG_FILE.tmp.$$" _esc
    _esc=$(escape_sed_repl "$AUTH_PASS")
    if [ -f "$CONFIG_FILE" ] && grep -q '^AUTH_PASS=' "$CONFIG_FILE"; then
        sed "s|^AUTH_PASS=.*|AUTH_PASS=\"$_esc\"|" "$CONFIG_FILE" > "$_tmp" || { rm -f "$_tmp"; return 1; }
    elif [ -f "$CONFIG_FILE" ]; then
        if ! cat "$CONFIG_FILE" > "$_tmp"; then
            rm -f "$_tmp"; return 1
        fi
        # config 无末尾换行时先补换行，避免拼坏最后一行
        if [ -s "$_tmp" ] && [ -n "$(tail -c 1 "$_tmp" 2>/dev/null)" ]; then
            printf '\n' >> "$_tmp"
        fi
        if ! printf 'AUTH_PASS="%s"\n' "$AUTH_PASS" >> "$_tmp"; then
            rm -f "$_tmp"; return 1
        fi
    else
        printf 'AUTH_PASS="%s"\n' "$AUTH_PASS" > "$_tmp" || return 1
    fi
    chmod 0600 "$_tmp" 2>/dev/null
    mv "$_tmp" "$CONFIG_FILE" && chmod 0600 "$CONFIG_FILE" 2>/dev/null
}

ensure_auth() {
    [ "$AUTH" = 1 ] || return 0
    if [ -z "$AUTH_PASS" ]; then
        AUTH_PASS=$(gen_password)
        if [ -z "$AUTH_PASS" ] || [ "${#AUTH_PASS}" -ne 12 ]; then
            log_msg "随机密码生成失败"
            return 1
        fi
        persist_password || { log_msg "随机密码写回 config.sh 失败"; return 1; }
        log_msg "已生成随机认证密码并写入 config.sh（查看方式: 操作按钮或 service.sh status）"
    fi
    chmod 0600 "$CONFIG_FILE" 2>/dev/null
    return 0
}

write_httpd_conf() {
    local _tmp="$HTTPD_CONF.tmp.$$"
    httpd_conf_content > "$_tmp" || { rm -f "$_tmp"; return 1; }
    chmod 0600 "$_tmp" 2>/dev/null
    mv "$_tmp" "$HTTPD_CONF" && chmod 0600 "$HTTPD_CONF" 2>/dev/null
}

# ---------- index.html 部署 ----------

# marker 记录部署路径+部署文件哈希；仅当目标文件仍与记录哈希（或 v1 旧版哈希）
# 完全一致时才允许更新，用户改过/改 ROOT 指向自有首页绝不覆盖。
write_index_marker() {
    local _tmp="$INDEX_MARKER.tmp.$$"
    {
        printf 'path=%s\n' "$1"
        printf 'sha256=%s\n' "$2"
    } > "$_tmp" 2>/dev/null && mv "$_tmp" "$INDEX_MARKER"
}

read_index_marker() {
    INDEX_MARKER_PATH=""
    INDEX_MARKER_SHA=""
    [ -f "$INDEX_MARKER" ] || return 1
    local _line
    while IFS= read -r _line || [ -n "$_line" ]; do
        case "$_line" in
            path=*) INDEX_MARKER_PATH=${_line#path=} ;;
            sha256=*) INDEX_MARKER_SHA=${_line#sha256=} ;;
            *) [ -n "$_line" ] && INDEX_MARKER_SHA=$_line ;;  # 旧版单行哈希格式
        esac
    done < "$INDEX_MARKER"
    return 0
}

# 返回 0=首页可用或冲突（直链仍可用）；设置 INDEX_CONFLICT
ensure_index() {
    INDEX_CONFLICT=0
    local _src="$MODDIR/index.html" _dst="$ROOT/index.html" _src_sha _dst_sha
    if [ ! -f "$_src" ]; then
        log_msg "模块内 index.html 缺失，跳过首页部署（直链下载不受影响）"
        return 0
    fi
    if [ ! -d "$ROOT" ]; then
        log_msg "ROOT 目录不存在，跳过首页部署: $ROOT"
        return 0
    fi
    _src_sha=$(file_sha256 "$_src")
    if [ ! -f "$_dst" ]; then
        if cp "$_src" "$_dst" 2>/dev/null; then
            chmod 0644 "$_dst" 2>/dev/null
            write_index_marker "$_dst" "$_src_sha"
            log_msg "已部署首页 index.html 到 $ROOT"
        else
            log_msg "部署 index.html 失败（直链下载不受影响）"
        fi
        return 0
    fi
    _dst_sha=$(file_sha256 "$_dst")
    if [ -n "$_dst_sha" ] && [ "$_dst_sha" = "$_src_sha" ]; then
        write_index_marker "$_dst" "$_src_sha"
        return 0
    fi
    read_index_marker
    if [ -n "$_dst_sha" ] && { [ "$_dst_sha" = "$OLD_INDEX_SHA256" ] || \
        { [ "$INDEX_MARKER_PATH" = "$_dst" ] && [ "$INDEX_MARKER_SHA" = "$_dst_sha" ]; }; }; then
        # 本模块部署且未被用户改动过的旧版（含 v1 旧首页）可更新
        if cp "$_src" "$_dst" 2>/dev/null; then
            chmod 0644 "$_dst" 2>/dev/null
            write_index_marker "$_dst" "$_src_sha"
            log_msg "已更新首页 index.html 到新版"
        else
            log_msg "更新 index.html 失败（直链下载不受影响）"
        fi
        return 0
    fi
    INDEX_CONFLICT=1
    log_msg "首页冲突: $ROOT/index.html 不是本模块部署的文件（或已被修改），未覆盖；直链下载仍可用，如需使用模块首页请先移走该文件"
    return 0
}

remove_deployed_index() {
    local _src="$MODDIR/index.html" _dst="$ROOT/index.html" _src_sha _dst_sha _target
    _src_sha=$(file_sha256 "$_src")
    read_index_marker
    # 当前 ROOT 与 marker 记录路径都检查（改过 ROOT 时旧部署也要清）
    for _target in "$_dst" "$INDEX_MARKER_PATH"; do
        [ -n "$_target" ] && [ -f "$_target" ] || continue
        _dst_sha=$(file_sha256 "$_target")
        if [ -n "$_dst_sha" ] && { [ "$_dst_sha" = "$_src_sha" ] || \
            [ "$_dst_sha" = "$OLD_INDEX_SHA256" ] || \
            { [ "$INDEX_MARKER_PATH" = "$_target" ] && [ "$INDEX_MARKER_SHA" = "$_dst_sha" ]; }; }; then
            rm -f "$_target" && log_msg "已删除本模块部署的 index.html: $_target"
        fi
    done
    rm -f "$INDEX_MARKER"
}

# ---------- 启停核心（调用方持有锁） ----------

desc_running() {
    local _ip="$1" _msg
    if [ -n "$_ip" ]; then
        _msg="[运行中] http://$_ip:$PORT"
    else
        _msg="[运行中] 端口 $PORT（全部接口）"
    fi
    [ "$AUTH" = 1 ] && _msg="$_msg（需认证）" || _msg="$_msg（免认证）"
    [ "$INDEX_CONFLICT" = 1 ] && _msg="$_msg 首页冲突，直链可用"
    [ "$FW_OK" = 1 ] || _msg="$_msg 防火墙失败，见日志"
    [ "$FW_DEGRADED" = 1 ] && _msg="$_msg 防火墙无归属标记，见日志"
    set_desc "$_msg"
}

# 按 meta 记录的端口/ROOT 停监听（与当前 config 无关）；
# meta 缺失/损坏时按 PID 文件进程的实际 -p 参数兜底，防孤儿监听。
stop_listener_locked() {
    local _pid _actual_port
    read_meta
    if _pid=$(listener_pid); then
        kill_verified "$_pid" listener "${META_PORT:-$PORT}" "$META_ROOT"
    elif _pid=$(read_pid "$PID_FILE"); then
        _actual_port=$(proc_cmdline "$_pid" | sed -n 's/.*httpd.* -p [^ ]*:\([0-9][0-9]*\).*/\1/p')
        if [ -n "$_actual_port" ] && pid_is_ours "$_pid" listener "$_actual_port"; then
            log_msg "meta 与进程不一致，按实际端口 $_actual_port 兜底停止 httpd pid=$_pid"
            kill_verified "$_pid" listener "$_actual_port"
        fi
    fi
    rm -f "$PID_FILE" "$BOUND_IP_FILE" "$META_FILE"
}

# 返回: 0=运行中 2=等待网络 1=失败
start_listener_locked() {
    load_config
    if ! validate_config; then
        log_msg "配置错误: $CONFIG_ERROR"
        set_desc "[配置错误] $CONFIG_ERROR"
        echo "- 配置错误: $CONFIG_ERROR"
        return 1
    fi
    if ! find_busybox; then
        log_msg "未找到含 httpd applet 的 BusyBox"
        set_desc "[启动失败] 未找到含 httpd 的 BusyBox"
        echo "- 启动失败: 未找到含 httpd applet 的 BusyBox"
        return 1
    fi
    ensure_auth || { set_desc "[启动失败] 认证密码生成失败，见日志"; return 1; }
    write_httpd_conf || { log_msg "写入 httpd.conf 失败"; set_desc "[启动失败] httpd.conf 写入失败"; return 1; }
    ensure_index

    local _lan_ip _bind_ip
    _lan_ip=$(detect_lan_ip)
    if [ "$BIND_MODE" = lan ]; then
        if [ -z "$_lan_ip" ]; then
            stop_listener_locked
            fw_remove
            log_msg "无局域网 IP，暂不监听，等待网络（monitor 将周期重试）"
            set_desc "[等待网络] 无局域网 IP，HTTP 未监听"
            echo "- 等待网络: 未探测到局域网 IP，暂未监听（网络恢复后自动启动）"
            return 2
        fi
        _bind_ip=$_lan_ip
    else
        _bind_ip="0.0.0.0"
    fi

    # 与 meta 对账：绑定 IP/端口/ROOT 任一与当前配置不一致，先停旧再启新（防孤儿）
    read_meta
    if is_running; then
        if [ "$META_IP" = "$_bind_ip" ] && [ "$META_PORT" = "$PORT" ] && [ "$META_ROOT" = "$ROOT" ]; then
            FW_LOG=0 fw_add
            FW_LOG=1
            desc_running "$_lan_ip"
            return 0
        fi
        log_msg "监听参数变化（$META_IP:$META_PORT $META_ROOT -> $_bind_ip:$PORT $ROOT），重启 httpd"
        stop_listener_locked
        fw_remove
    elif [ -f "$PID_FILE" ]; then
        # PID 文件残留但校验不过：兜底清理可能的孤儿后继续
        stop_listener_locked
        fw_remove
    fi

    fw_add
    "$BB" httpd -f -v -p "$_bind_ip:$PORT" -h "$ROOT" -c "$HTTPD_CONF" -r WirelessHTTP >> "$LOG_FILE" 2>&1 &
    local _pid=$!
    printf '%s\n' "$_pid" > "$PID_FILE"
    write_meta "$_bind_ip" "$PORT" "$ROOT"

    local _i=0
    while [ "$_i" -lt 3 ]; do
        sleep 1
        if pid_is_ours "$_pid" listener "$PORT" "$ROOT"; then
            log_msg "httpd 已启动 pid=$_pid bind=$_bind_ip:$PORT root=$ROOT auth=$AUTH"
            desc_running "$_lan_ip"
            return 0
        fi
        _i=$((_i + 1))
    done
    log_msg "httpd 启动失败（进程已退出，常见原因: 端口被占用或 ROOT 不可读），详见上方日志"
    rm -f "$PID_FILE" "$BOUND_IP_FILE" "$META_FILE"
    fw_remove
    set_desc "[启动失败] httpd 未能启动，见 log.txt"
    echo "- 启动失败: httpd 未能启动（端口可能被占用），见 log.txt"
    return 1
}

print_info() {
    load_config
    read_meta
    local _lan_ip _port="${META_PORT:-$PORT}"
    _lan_ip=$(detect_lan_ip)
    if is_running; then
        if [ -n "$_lan_ip" ]; then
            echo "- 访问地址: http://$_lan_ip:$_port"
        else
            echo "- 监听端口: $_port（全部接口，未探测到局域网 IP）"
        fi
        print_credentials
        echo "- 文档根目录: ${META_ROOT:-$ROOT}（纯只读下载，无目录浏览，需知道准确路径）"
    fi
}

# 输出认证信息（action 启动/停止分支与 status 共用；密码不写入模块描述）
print_credentials() {
    if [ "$AUTH" = 1 ]; then
        echo "- 认证账号: $AUTH_USER"
        if [ -n "$AUTH_PASS" ]; then
            echo "- 认证密码: $AUTH_PASS"
        else
            echo "- 认证密码: 尚未生成（首次启动时自动生成）"
        fi
    else
        echo "- 认证: 已关闭（免认证，同网段任何人可下载）"
    fi
}

ensure_monitor() {
    is_monitor_running && return 0
    rm -f "$MONITOR_PID_FILE"
    sh "$MODDIR/service.sh" monitor >> "$LOG_FILE" 2>&1 &
    local _i=0
    while [ "$_i" -lt 3 ]; do
        sleep 1
        is_monitor_running && return 0
        _i=$((_i + 1))
    done
    log_msg "monitor 启动未确认"
    return 1
}

stop_monitor_locked() {
    local _pid
    _pid=$(monitor_pid) && kill_verified "$_pid" monitor
    rm -f "$MONITOR_PID_FILE"
}

# ---------- 命令 ----------

cmd_start() {
    rotate_log
    acquire_lock || { echo "- 获取锁失败，稍后再试"; return 1; }
    rm -f "$DISABLED_FILE"
    local _rc=0
    start_listener_locked || _rc=$?
    release_lock
    if [ "$_rc" = 0 ] || [ "$_rc" = 2 ]; then
        ensure_monitor
    fi
    [ "$_rc" = 0 ] && print_info
    return "$_rc"
}

cmd_stop() {
    # 先 load_config 再停监听：自定义端口时校验/清理才能对上实际监听
    load_config
    acquire_lock || { echo "- 获取锁失败，稍后再试"; return 1; }
    : > "$DISABLED_FILE"
    stop_monitor_locked
    stop_listener_locked
    fw_remove
    release_lock
    log_msg "服务已手动停止（重启后不自启，直到手动开启）"
    set_desc "[已停止] 点击操作按钮重新开启 HTTP 服务"
    echo "- 服务已停止（重启后不自启，直到手动开启）"
    return 0
}

cmd_restart() {
    rotate_log
    load_config
    acquire_lock || { echo "- 获取锁失败，稍后再试"; return 1; }
    rm -f "$DISABLED_FILE"
    stop_listener_locked
    fw_remove
    local _rc=0
    start_listener_locked || _rc=$?
    release_lock
    if [ "$_rc" = 0 ] || [ "$_rc" = 2 ]; then
        ensure_monitor
    fi
    [ "$_rc" = 0 ] && print_info
    return "$_rc"
}

cmd_status() {
    load_config
    local _cfg_ok=1
    validate_config || _cfg_ok=0
    read_meta
    if is_running; then
        echo "- 状态: 运行中（pid $(listener_pid)，绑定 $META_IP:${META_PORT:-$PORT}）"
        print_info
    elif [ -f "$DISABLED_FILE" ]; then
        echo "- 状态: 已手动停止（重启后不自启）"
        print_credentials
    elif is_monitor_running; then
        echo "- 状态: 未监听，monitor 等待/重试中（可能无局域网 IP）"
        print_credentials
    else
        echo "- 状态: 未运行"
        print_credentials
    fi
    if [ "$_cfg_ok" = 0 ]; then
        echo "- 配置错误: $CONFIG_ERROR"
        return 1
    fi
    return 0
}

cmd_boot() {
    rotate_log
    load_config
    if [ -f "$DISABLED_FILE" ]; then
        log_msg "开机自启跳过: 处于手动停止状态"
        set_desc "[已停止] 点击操作按钮重新开启 HTTP 服务"
        return 0
    fi
    if [ "$AUTOSTART" != 1 ]; then
        log_msg "开机自启跳过: AUTOSTART=0"
        set_desc "[未自启] AUTOSTART=0，点击操作按钮手动开启"
        return 0
    fi
    local _i=0
    while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$_i" -lt 120 ]; do
        sleep 3
        _i=$((_i + 3))
    done
    # 等待窗口内用户可能已手动停止/改 AUTOSTART，拿锁前必须复查
    load_config
    if [ -f "$DISABLED_FILE" ]; then
        log_msg "开机自启取消: 等待期间被手动停止"
        set_desc "[已停止] 点击操作按钮重新开启 HTTP 服务"
        return 0
    fi
    if [ "$AUTOSTART" != 1 ]; then
        log_msg "开机自启取消: 等待期间 AUTOSTART 改为 0"
        set_desc "[未自启] AUTOSTART=0，点击操作按钮手动开启"
        return 0
    fi
    log_msg "开机启动 HTTP 服务"
    acquire_lock || return 1
    if [ -f "$DISABLED_FILE" ]; then
        release_lock
        log_msg "开机自启取消: 拿锁期间被手动停止"
        set_desc "[已停止] 点击操作按钮重新开启 HTTP 服务"
        return 0
    fi
    local _rc=0
    start_listener_locked || _rc=$?
    release_lock
    # 即使首启失败也起 monitor 周期重试（如端口暂时被占用、网络未就绪）
    ensure_monitor
    return 0
}

cmd_monitor() {
    printf '%s\n' "$$" > "$MONITOR_PID_FILE"
    # shellcheck disable=SC2064
    trap "rm -f \"$MONITOR_PID_FILE\"" EXIT
    log_msg "monitor 已启动 pid=$$"
    while true; do
        sleep 30
        [ -f "$DISABLED_FILE" ] && break
        acquire_lock || continue
        if [ -f "$DISABLED_FILE" ]; then
            release_lock
            break
        fi
        local _was_running=0
        is_running && _was_running=1
        local _rc=0
        start_listener_locked || _rc=$?
        if [ "$_was_running" = 0 ] && [ "$_rc" = 0 ]; then
            log_msg "monitor 已恢复 httpd 监听"
        fi
        release_lock
        [ "$_rc" = 1 ] && log_msg "monitor 本轮恢复失败，30 秒后重试"
    done
    log_msg "monitor 退出"
    return 0
}

cmd_cleanup() {
    load_config
    acquire_lock || return 1
    : > "$DISABLED_FILE"
    stop_monitor_locked
    stop_listener_locked
    fw_remove
    remove_deployed_index
    rm -f "$HTTPD_CONF" "$PID_FILE" "$BOUND_IP_FILE" "$META_FILE" "$MONITOR_PID_FILE"
    release_lock
    log_msg "cleanup 完成（卸载清理）"
    return 0
}

main() {
    case "${1:-boot}" in
        boot) cmd_boot ;;
        start) cmd_start ;;
        stop) cmd_stop ;;
        restart) cmd_restart ;;
        status) cmd_status ;;
        monitor) cmd_monitor ;;
        cleanup) cmd_cleanup ;;
        *)
            echo "用法: $0 [boot|start|stop|restart|status|monitor|cleanup]" >&2
            return 2
            ;;
    esac
}

if [ "${WIRELESS_LIB_ONLY:-0}" != 1 ]; then
    main "$@"
    exit $?
fi
