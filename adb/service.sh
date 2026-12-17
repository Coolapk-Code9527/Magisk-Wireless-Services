#!/system/bin/sh
# shellcheck disable=SC3043
# Wireless ADB (legacy TCP) v2.0.0
# Android /system/bin/sh (mksh) 支持 local；其余按 POSIX sh 写。
# WIRELESS_LIB_ONLY=1 时 source 本文件只定义函数，供 action.sh 与本地测试使用。

if [ -z "${MODDIR:-}" ]; then
    case "$0" in
        */*) MODDIR=${0%/*} ;;
        *) MODDIR=. ;;
    esac
fi
SELF="$MODDIR/service.sh"
PROP_FILE="$MODDIR/module.prop"
CONFIG_FILE="$MODDIR/config.sh"
LOG_FILE="$MODDIR/log.txt"
DISABLED_FILE="$MODDIR/.disabled"
MANUAL_ON_FILE="$MODDIR/.manual_on"
PREV_PORT_FILE="$MODDIR/.prev_port"
FW_PORT_FILE="$MODDIR/.fw_port"
FW_OK_FILE="$MODDIR/.fw_ok"
FW6_OK_FILE="$MODDIR/.fw6_ok"
FW_EXTRA_FILE="$MODDIR/.fw_extra"
FW_MODE_FILE="$MODDIR/.fw_mode"
FW_OLD_PORT_FILE="$MODDIR/.fw_old_port"
MONITOR_PID_FILE="$MODDIR/.monitor.pid"
ADBD_PID_FILE="$MODDIR/.adbd.pid"
BOOT_ID_FILE="$MODDIR/.boot_id"
SESSION_FILE="$MODDIR/.session_boot"
LOCK_DIR="$MODDIR/.lock"
PRIVATE_CIDRS="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"
PRIVATE_CIDRS6="::1/128 fc00::/7 fe80::/10"
FW_COMMENT="wireless_adb"
MONITOR_INTERVAL=30
MAX_RESTART_RETRIES=5
FW_OK=1
FW6_OK=1

load_config() {
    AUTOSTART=1
    PORT=5555
    ALLOW_ALL_SOURCES=0
    EXTRA_ALLOW_CIDR=""
    ALLOW_INSECURE_ADB=0
    if [ -f "$CONFIG_FILE" ]; then
        # shellcheck disable=SC1090,SC1091
        . "$CONFIG_FILE"
    fi
    # 规范化：PORT 去前导零（避免 printf %04X 按八进制误判），
    # EXTRA_ALLOW_CIDR 去掉空格/制表符（容忍 "a, b" 写法）。
    case "${PORT:-}" in
        ''|*[!0-9]*) ;;
        *)
            while [ "${#PORT}" -gt 1 ]; do
                case "$PORT" in
                    0*) PORT=${PORT#0} ;;
                    *) break ;;
                esac
            done
            ;;
    esac
    EXTRA_ALLOW_CIDR=$(printf '%s' "${EXTRA_ALLOW_CIDR:-}" | tr -d ' \t')
}

is_one() {
    [ "${1:-}" = "1" ]
}

log_msg() {
    local _ts
    _ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
    [ -n "$_ts" ] || _ts="unknown-time"
    printf '[%s] %s\n' "$_ts" "$*" >>"$LOG_FILE" 2>/dev/null
}

truncate_log() {
    local _size _tmp
    [ -f "$LOG_FILE" ] || return 0
    _size=$(wc -c <"$LOG_FILE" 2>/dev/null | tr -d ' ')
    case "$_size" in
        ''|*[!0-9]*) return 0 ;;
    esac
    if [ "$_size" -gt 65536 ]; then
        _tmp="$LOG_FILE.tmp.$$"
        if tail -c 32768 "$LOG_FILE" >"$_tmp" 2>/dev/null; then
            mv "$_tmp" "$LOG_FILE" 2>/dev/null
            chmod 0600 "$LOG_FILE" 2>/dev/null
        else
            rm -f "$_tmp" 2>/dev/null
        fi
    fi
}

current_desc() {
    local _line
    [ -f "$PROP_FILE" ] || return 0
    while IFS= read -r _line || [ -n "$_line" ]; do
        case "$_line" in
            description=*)
                printf '%s\n' "${_line#description=}"
                return 0
                ;;
        esac
    done <"$PROP_FILE"
}

set_desc() {
    local _msg="$1" _tmp _line _done=0
    [ -f "$PROP_FILE" ] || return 1
    _tmp="$PROP_FILE.tmp.$$"
    : >"$_tmp" 2>/dev/null || return 1
    while IFS= read -r _line || [ -n "$_line" ]; do
        case "$_line" in
            description=*)
                if [ "$_done" -eq 0 ]; then
                    printf 'description=%s\n' "$_msg" >>"$_tmp"
                    _done=1
                fi
                ;;
            *)
                printf '%s\n' "$_line" >>"$_tmp"
                ;;
        esac
    done <"$PROP_FILE"
    if [ "$_done" -eq 0 ]; then
        printf 'description=%s\n' "$_msg" >>"$_tmp"
    fi
    chmod 0644 "$_tmp" 2>/dev/null
    mv "$_tmp" "$PROP_FILE" 2>/dev/null
}

set_desc_if_changed() {
    if [ "$(current_desc)" != "$1" ]; then
        set_desc "$1"
    fi
}

valid_port() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$1" -ge 1024 ] && [ "$1" -le 65535 ]
}

valid_ipv4() {
    local _ip="$1" _a _b _c _d _rest
    case "$_ip" in
        *.*.*.*) ;;
        *) return 1 ;;
    esac
    _a=${_ip%%.*}; _rest=${_ip#*.}
    _b=${_rest%%.*}; _rest=${_rest#*.}
    _c=${_rest%%.*}; _d=${_rest#*.}
    case "$_d" in
        *.*) return 1 ;;
    esac
    for _rest in "$_a" "$_b" "$_c" "$_d"; do
        case "$_rest" in
            ''|*[!0-9]*) return 1 ;;
        esac
        [ "$_rest" -le 255 ] || return 1
    done
    return 0
}

is_private_ip() {
    local _ip="$1" _a _b _rest
    valid_ipv4 "$_ip" || return 1
    _a=${_ip%%.*}; _rest=${_ip#*.}; _b=${_rest%%.*}
    if [ "$_a" -eq 10 ]; then
        return 0
    fi
    if [ "$_a" -eq 172 ] && [ "$_b" -ge 16 ] && [ "$_b" -le 31 ]; then
        return 0
    fi
    if [ "$_a" -eq 192 ] && [ "$_b" -eq 168 ]; then
        return 0
    fi
    return 1
}

valid_cidr() {
    local _cidr="$1" _ip _prefix
    case "$_cidr" in
        */*) ;;
        *) return 1 ;;
    esac
    _ip=${_cidr%%/*}
    _prefix=${_cidr#*/}
    valid_ipv4 "$_ip" || return 1
    case "$_prefix" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$_prefix" -le 32 ]
}

iface_rank() {
    case "$1" in
        wlan*) echo 1 ;;
        swlan*) echo 2 ;;
        eth*) echo 3 ;;
        ap*) echo 4 ;;
        softap*) echo 5 ;;
        rndis*) echo 6 ;;
        usb*) echo 7 ;;
        br*) echo 8 ;;
        *) echo 99 ;;
    esac
}

# 从 stdin 的 `ip route` 输出中挑优先级最高接口上的私网 src 地址。
parse_route_ip() {
    local _line _iface _src _rank _best_rank=99 _best_ip=""
    while IFS= read -r _line || [ -n "$_line" ]; do
        _iface=""
        _src=""
        # shellcheck disable=SC2086
        set -- $_line
        while [ "$#" -ge 2 ]; do
            case "$1" in
                dev) _iface="$2" ;;
                src) _src="$2" ;;
            esac
            shift
        done
        [ -n "$_iface" ] && [ -n "$_src" ] || continue
        is_private_ip "$_src" || continue
        _rank=$(iface_rank "$_iface")
        [ "$_rank" -lt 99 ] || continue
        if [ "$_rank" -lt "$_best_rank" ]; then
            _best_rank="$_rank"
            _best_ip="$_src"
        fi
    done
    [ -n "$_best_ip" ] && printf '%s\n' "$_best_ip"
    return 0
}

detect_lan_ip() {
    if command -v ip >/dev/null 2>&1; then
        ip route 2>/dev/null | parse_route_ip
    fi
}

port_hex() {
    printf '%04X' "$1"
}

port_listening_in_file() {
    local _file="$1" _hex _sl _local _remote _state _rest
    [ -r "$_file" ] || return 1
    _hex=$(port_hex "$PORT")
    while read -r _sl _local _remote _state _rest; do
        case "$_local" in
            *:"$_hex")
                if [ "$_state" = "0A" ]; then
                    return 0
                fi
                ;;
        esac
    done <"$_file"
    return 1
}

port_listening() {
    if port_listening_in_file "${WIRELESS_PROC_NET_TCP:-/proc/net/tcp}"; then
        return 0
    fi
    # 部分设备 adbd 只出现在 tcp6（双栈）表里，一并检查。
    port_listening_in_file "${WIRELESS_PROC_NET_TCP6:-/proc/net/tcp6}"
}

find_adbd_pid() {
    local _d _comm
    for _d in /proc/[0-9]*; do
        [ -r "$_d/comm" ] || continue
        IFS= read -r _comm <"$_d/comm" 2>/dev/null || continue
        if [ "$_comm" = "adbd" ]; then
            printf '%s\n' "${_d#/proc/}"
            return 0
        fi
    done
    return 1
}

is_running() {
    [ "$(getprop service.adb.tcp.port 2>/dev/null)" = "$PORT" ] || return 1
    port_listening || return 1
    find_adbd_pid >/dev/null 2>&1
}

adb_enabled_value() {
    settings get global adb_enabled 2>/dev/null
}

current_boot_id() {
    local _id=""
    if [ -r "${WIRELESS_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}" ]; then
        IFS= read -r _id <"${WIRELESS_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}" 2>/dev/null
    fi
    printf '%s\n' "$_id"
}

pid_cmdline() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ -r "/proc/$1/cmdline" ] || return 1
    { tr '\0' ' ' <"/proc/$1/cmdline"; } 2>/dev/null
}

pid_cmdline_contains() {
    local _cmd
    _cmd=$(pid_cmdline "$1") || return 1
    case "$_cmd" in
        *"$2"*) return 0 ;;
        *) return 1 ;;
    esac
}

# 精确身份：cmdline 参数中必须有本模块的 $SELF（防跨模块误认/误杀）。
pid_is_self() {
    local _cmd
    _cmd=$(pid_cmdline "$1") || return 1
    case " $_cmd " in
        *" $SELF "*) return 0 ;;
        *) return 1 ;;
    esac
}

pid_is_monitor() {
    local _cmd
    _cmd=$(pid_cmdline "$1") || return 1
    case " $_cmd " in
        *" $SELF monitor "*) return 0 ;;
        *) return 1 ;;
    esac
}

trim_trailing_space() {
    local _t="$1"
    while [ "${_t% }" != "$_t" ]; do
        _t=${_t% }
    done
    printf '%s' "$_t"
}

# 锁 owner 文件三行：boot_id / pid / cmdline。
# 跨重启残留锁 boot_id 不同直接回收；同 boot 内与存储 cmdline 精确比对
# （PID 被本模块 monitor 等长驻进程复用时 cmdline 不同，照样回收）；
# 空/不完整 owner 给宽限期，避免对方刚 mkdir 还没写完 owner 就被删锁竞态。
acquire_lock() {
    local _timeout="${1:-45}" _i=0 _empty_wait=0
    local _boot _pid _cmd _cur_boot _tmp _actual
    _cur_boot=$(current_boot_id)
    while [ "$_i" -lt "$_timeout" ]; do
        if mkdir "$LOCK_DIR" 2>/dev/null; then
            _tmp="$MODDIR/.lock.owner.tmp.$$"
            if printf '%s\n%s\n%s\n' "$_cur_boot" "$$" "$(pid_cmdline $$)" >"$_tmp" 2>/dev/null; then
                mv "$_tmp" "$LOCK_DIR/owner" 2>/dev/null
            fi
            rm -f "$_tmp" 2>/dev/null
            return 0
        fi
        _boot=""
        _pid=""
        _cmd=""
        if [ -r "$LOCK_DIR/owner" ]; then
            {
                IFS= read -r _boot
                IFS= read -r _pid
                IFS= read -r _cmd
            } <"$LOCK_DIR/owner" 2>/dev/null
        fi
        # 旧格式兼容：单行纯 pid。
        if [ -z "$_pid" ]; then
            case "$_boot" in
                ''|*[!0-9]*) ;;
                *)
                    _pid="$_boot"
                    _boot=""
                    ;;
            esac
        fi
        if [ -z "$_pid" ]; then
            # owner 尚未写完：宽限 3 秒再回收。
            _empty_wait=$((_empty_wait + 1))
            if [ "$_empty_wait" -le 3 ]; then
                sleep 1
                _i=$((_i + 1))
                continue
            fi
            rm -rf "$LOCK_DIR" 2>/dev/null
            _empty_wait=0
            _i=$((_i + 1))
            continue
        fi
        _empty_wait=0
        if [ -n "$_boot" ] && [ -n "$_cur_boot" ] && [ "$_boot" != "$_cur_boot" ]; then
            # 上次开机残留锁：直接回收，不看 pid 是否被复用。
            rm -rf "$LOCK_DIR" 2>/dev/null
            _i=$((_i + 1))
            continue
        fi
        if [ -n "$_cmd" ]; then
            # 新格式：与存储 cmdline 精确比对（去尾空格），
            # PID 被本模块 monitor 复用时参数不同，不误判持锁。
            _actual=$(trim_trailing_space "$(pid_cmdline "$_pid" 2>/dev/null)")
            if [ -n "$_actual" ] && [ "$_actual" = "$(trim_trailing_space "$_cmd")" ]; then
                sleep 1
                _i=$((_i + 1))
                continue
            fi
        elif [ -z "$_boot" ] && pid_is_self "$_pid"; then
            # 旧格式单行 pid（无 boot/cmdline）：认本模块路径。
            sleep 1
            _i=$((_i + 1))
            continue
        fi
        # owner 已死、pid 被复用、cmdline 不匹配或 owner 不完整：回收。
        rm -rf "$LOCK_DIR" 2>/dev/null
        _i=$((_i + 1))
    done
    log_msg "获取并发锁失败（.lock 被占用超过 ${_timeout} 秒）"
    return 1
}

release_lock() {
    local _boot="" _pid=""
    if [ -r "$LOCK_DIR/owner" ]; then
        {
            IFS= read -r _boot
            IFS= read -r _pid
        } <"$LOCK_DIR/owner" 2>/dev/null
    fi
    if [ -z "$_pid" ]; then
        case "$_boot" in
            ''|*[!0-9]*) ;;
            *) _pid="$_boot" ;;
        esac
    fi
    if [ "$_pid" = "$$" ]; then
        rm -rf "$LOCK_DIR" 2>/dev/null
    fi
}

# ---- 防火墙：IPv4 与 IPv6 均先 DROP 该端口，再在其上 ACCEPT 允许来源 ----
# 规则统一带 comment 标记，清理只删自有规则。
fw_delete_one() {
    # $1=iptables|ip6tables $2=port $3=cidr(可空) $4=target
    local _bin="$1" _port="$2" _cidr="$3" _target="$4" _i=0
    while [ "$_i" -lt 20 ]; do
        if [ -n "$_cidr" ]; then
            "$_bin" -D INPUT -p tcp --dport "$_port" -s "$_cidr" \
                -m comment --comment "$FW_COMMENT" -j "$_target" 2>/dev/null || break
        else
            "$_bin" -D INPUT -p tcp --dport "$_port" \
                -m comment --comment "$FW_COMMENT" -j "$_target" 2>/dev/null || break
        fi
        _i=$((_i + 1))
    done
}

# 只删 ACCEPT（保留 DROP 在位，fail-closed 重建用）。
fw_delete_accepts() {
    local _port="$1" _extra_csv="${2:-}" _cidr _rc=0
    valid_port "$_port" || return 1
    if command -v iptables >/dev/null 2>&1; then
        for _cidr in $PRIVATE_CIDRS; do
            fw_delete_one iptables "$_port" "$_cidr" ACCEPT
        done
        # 额外段：当前配置 + 上次实际应用时记录的（配置改掉后旧规则也要清净）。
        if [ -n "${EXTRA_ALLOW_CIDR:-}" ]; then
            _extra_csv="${_extra_csv:+$_extra_csv,}$EXTRA_ALLOW_CIDR"
        fi
        _extra_csv=$(printf '%s' "$_extra_csv" | tr -d ' \t')
        if [ -n "$_extra_csv" ]; then
            local _old_ifs="$IFS"
            IFS=','
            # shellcheck disable=SC2086
            set -- $_extra_csv
            IFS="$_old_ifs"
            for _cidr in "$@"; do
                [ -n "$_cidr" ] && valid_cidr "$_cidr" && fw_delete_one iptables "$_port" "$_cidr" ACCEPT
            done
        fi
        fw_delete_one iptables "$_port" "" ACCEPT
    else
        _rc=1
    fi
    if command -v ip6tables >/dev/null 2>&1; then
        for _cidr in $PRIVATE_CIDRS6; do
            fw_delete_one ip6tables "$_port" "$_cidr" ACCEPT
        done
        fw_delete_one ip6tables "$_port" "" ACCEPT
    else
        _rc=1
    fi
    return "$_rc"
}

fw_delete_drop() {
    local _port="$1" _rc=0
    valid_port "$_port" || return 1
    if command -v iptables >/dev/null 2>&1; then
        fw_delete_one iptables "$_port" "" DROP
    else
        _rc=1
    fi
    if command -v ip6tables >/dev/null 2>&1; then
        fw_delete_one ip6tables "$_port" "" DROP
    else
        _rc=1
    fi
    return "$_rc"
}

fw_delete_rules() {
    local _rc=0
    fw_delete_accepts "$1" "${2:-}" || _rc=1
    fw_delete_drop "$1" || _rc=1
    return "$_rc"
}

fw_cleanup() {
    local _recorded="" _recorded_extra="" _pending="" _rc=0
    [ -r "$FW_PORT_FILE" ] && IFS= read -r _recorded <"$FW_PORT_FILE" 2>/dev/null
    [ -r "$FW_EXTRA_FILE" ] && IFS= read -r _recorded_extra <"$FW_EXTRA_FILE" 2>/dev/null
    [ -r "$FW_OLD_PORT_FILE" ] && IFS= read -r _pending <"$FW_OLD_PORT_FILE" 2>/dev/null
    fw_delete_rules "$PORT" "$_recorded_extra" || _rc=1
    if [ -n "$_recorded" ] && [ "$_recorded" != "$PORT" ]; then
        fw_delete_rules "$_recorded" "$_recorded_extra" || _rc=1
    fi
    # 端口切换时保留的旧端口 DROP（见 fw_apply）一并清净。
    if [ -n "$_pending" ] && [ "$_pending" != "$PORT" ] && [ "$_pending" != "$_recorded" ]; then
        fw_delete_rules "$_pending" "$_recorded_extra" || _rc=1
    fi
    rm -f "$FW_PORT_FILE" "$FW_OK_FILE" "$FW6_OK_FILE" "$FW_EXTRA_FILE" "$FW_MODE_FILE" "$FW_OLD_PORT_FILE" 2>/dev/null
    return "$_rc"
}

fw_insert_one() {
    # $1=iptables|ip6tables $2=cidr(可空) $3=target；-C 查重复，失败记日志。
    local _bin="$1" _cidr="$2" _target="$3"
    if [ -n "$_cidr" ]; then
        if "$_bin" -C INPUT -p tcp --dport "$PORT" -s "$_cidr" \
            -m comment --comment "$FW_COMMENT" -j "$_target" 2>/dev/null; then
            return 0
        fi
        if "$_bin" -I INPUT 1 -p tcp --dport "$PORT" -s "$_cidr" \
            -m comment --comment "$FW_COMMENT" -j "$_target" 2>/dev/null; then
            return 0
        fi
    else
        if "$_bin" -C INPUT -p tcp --dport "$PORT" \
            -m comment --comment "$FW_COMMENT" -j "$_target" 2>/dev/null; then
            return 0
        fi
        if "$_bin" -I INPUT 1 -p tcp --dport "$PORT" \
            -m comment --comment "$FW_COMMENT" -j "$_target" 2>/dev/null; then
            return 0
        fi
    fi
    log_msg "$_bin 插入规则失败: port=$PORT src=${_cidr:-any} target=$_target"
    return 1
}

fw_check_one() {
    # $1=iptables|ip6tables $2=cidr(可空) $3=target
    if [ -n "$2" ]; then
        "$1" -C INPUT -p tcp --dport "$PORT" -s "$2" \
            -m comment --comment "$FW_COMMENT" -j "$3" 2>/dev/null
    else
        "$1" -C INPUT -p tcp --dport "$PORT" \
            -m comment --comment "$FW_COMMENT" -j "$3" 2>/dev/null
    fi
}

fw_apply() {
    local _cidr _rc=0 _rc6=0 _recorded="" _recorded_extra="" _pending=""
    FW_OK=1
    FW6_OK=1
    [ -r "$FW_PORT_FILE" ] && IFS= read -r _recorded <"$FW_PORT_FILE" 2>/dev/null
    [ -r "$FW_EXTRA_FILE" ] && IFS= read -r _recorded_extra <"$FW_EXTRA_FILE" 2>/dev/null
    [ -r "$FW_OLD_PORT_FILE" ] && IFS= read -r _pending <"$FW_OLD_PORT_FILE" 2>/dev/null
    # fail-closed：先确保当前端口 DROP 在位，再删旧 ACCEPT 重建，
    # 全程不存在“规则全删、监听裸奔”的窗口。ALLOW_ALL 时 DROP 位于
    # ACCEPT-any 之下不可达，切回限制模式删掉 ACCEPT-any 即直接生效。
    if ! command -v iptables >/dev/null 2>&1; then
        _rc=1
        log_msg "iptables 命令不存在，无法限制 IPv4 来源（端口可能对所有 IPv4 来源开放）"
    else
        fw_insert_one iptables "" DROP || _rc=1
    fi
    if ! command -v ip6tables >/dev/null 2>&1; then
        _rc6=1
        log_msg "ip6tables 命令不存在，IPv6 来源未受限（见描述标注）"
    else
        fw_insert_one ip6tables "" DROP || _rc6=1
    fi
    # 删旧 ACCEPT（当前/上次记录/待清理旧端口），各端口 DROP 保留在位。
    fw_delete_accepts "$PORT" "$_recorded_extra"
    if [ -n "$_recorded" ] && [ "$_recorded" != "$PORT" ]; then
        fw_delete_accepts "$_recorded" "$_recorded_extra"
    fi
    if [ -n "$_pending" ] && [ "$_pending" != "$PORT" ] && [ "$_pending" != "$_recorded" ]; then
        # 上上次切换保留 DROP 的旧端口，监听早已不在，可删 DROP。
        fw_delete_accepts "$_pending" "$_recorded_extra"
        fw_delete_drop "$_pending"
    fi
    if [ -n "$_recorded" ] && [ "$_recorded" != "$PORT" ]; then
        # 本次端口切换：旧监听在 adbd 重启前仍在旧端口，保留其 DROP
        # 封死旧端口，记入 pending 待 cleanup/下次 apply 时清理。
        printf '%s
' "$_recorded" >"$FW_OLD_PORT_FILE" 2>/dev/null
    else
        rm -f "$FW_OLD_PORT_FILE" 2>/dev/null
    fi
    printf '%s
' "$PORT" >"$FW_PORT_FILE" 2>/dev/null
    printf '%s
' "${EXTRA_ALLOW_CIDR:-}" >"$FW_EXTRA_FILE" 2>/dev/null
    printf '%s
' "${ALLOW_ALL_SOURCES:-0}" >"$FW_MODE_FILE" 2>/dev/null
    # 在 DROP 之上插入 ACCEPT（后插入的在链首，优先匹配）。
    if command -v iptables >/dev/null 2>&1; then
        if is_one "$ALLOW_ALL_SOURCES"; then
            fw_insert_one iptables "" ACCEPT || _rc=1
        else
            for _cidr in $PRIVATE_CIDRS; do
                fw_insert_one iptables "$_cidr" ACCEPT || _rc=1
            done
            if [ -n "${EXTRA_ALLOW_CIDR:-}" ]; then
                local _old_ifs="$IFS"
                IFS=','
                # shellcheck disable=SC2086
                set -- $EXTRA_ALLOW_CIDR
                IFS="$_old_ifs"
                for _cidr in "$@"; do
                    [ -n "$_cidr" ] || continue
                    if valid_cidr "$_cidr"; then
                        fw_insert_one iptables "$_cidr" ACCEPT || _rc=1
                    else
                        log_msg "EXTRA_ALLOW_CIDR 含无效 CIDR，已跳过: $_cidr"
                        _rc=1
                    fi
                done
            fi
        fi
    fi
    # IPv6：adbd 双栈监听，只管 IPv4 等于留后门；不可用时标注未受限。
    if command -v ip6tables >/dev/null 2>&1; then
        if is_one "$ALLOW_ALL_SOURCES"; then
            fw_insert_one ip6tables "" ACCEPT || _rc6=1
        else
            for _cidr in $PRIVATE_CIDRS6; do
                fw_insert_one ip6tables "$_cidr" ACCEPT || _rc6=1
            done
        fi
    fi
    if [ "$_rc" -ne 0 ]; then
        FW_OK=0
        printf '0
' >"$FW_OK_FILE" 2>/dev/null
    else
        printf '1
' >"$FW_OK_FILE" 2>/dev/null
    fi
    if [ "$_rc6" -ne 0 ]; then
        FW6_OK=0
        printf '0
' >"$FW6_OK_FILE" 2>/dev/null
    else
        printf '1
' >"$FW6_OK_FILE" 2>/dev/null
    fi
    if [ "$_rc" -ne 0 ] || [ "$_rc6" -ne 0 ]; then
        log_msg "防火墙规则未完全生效（IPv4 rc=$_rc IPv6 rc=$_rc6，见上），服务仍将启动但描述会标注"
    elif is_one "$ALLOW_ALL_SOURCES"; then
        log_msg "防火墙已放行任意来源（IPv4+IPv6） -> $PORT（ALLOW_ALL_SOURCES=1）"
    else
        log_msg "防火墙已限制来源为私网段${EXTRA_ALLOW_CIDR:+ + $EXTRA_ALLOW_CIDR}（IPv6 仅 ::1/ULA/链路本地） -> $PORT"
    fi
    [ "$_rc" -eq 0 ] && [ "$_rc6" -eq 0 ]
}

# monitor 周期校验：配置（端口/模式/额外段）与记录一致且期望规则都在，
# 才算完好；规则被 netd/其他应用刷掉或配置改了则返回非零触发重应用。
# 工具缺失等已知失败不反复重应用（避免每 30 秒刷日志），靠描述标注。
fw_rules_present() {
    local _recorded="" _recorded_extra="" _recorded_mode="" _cidr _fw_ok="" _fw6_ok=""
    [ -r "$FW_PORT_FILE" ] && IFS= read -r _recorded <"$FW_PORT_FILE" 2>/dev/null
    [ -r "$FW_EXTRA_FILE" ] && IFS= read -r _recorded_extra <"$FW_EXTRA_FILE" 2>/dev/null
    [ -r "$FW_MODE_FILE" ] && IFS= read -r _recorded_mode <"$FW_MODE_FILE" 2>/dev/null
    [ -r "$FW_OK_FILE" ] && IFS= read -r _fw_ok <"$FW_OK_FILE" 2>/dev/null
    [ -r "$FW6_OK_FILE" ] && IFS= read -r _fw6_ok <"$FW6_OK_FILE" 2>/dev/null
    [ "$_recorded" = "$PORT" ] || return 1
    [ "$_recorded_extra" = "${EXTRA_ALLOW_CIDR:-}" ] || return 1
    [ "$_recorded_mode" = "${ALLOW_ALL_SOURCES:-0}" ] || return 1
    if command -v iptables >/dev/null 2>&1; then
        if is_one "$ALLOW_ALL_SOURCES"; then
            fw_check_one iptables "" ACCEPT || return 1
        else
            fw_check_one iptables "" DROP || return 1
            for _cidr in $PRIVATE_CIDRS; do
                fw_check_one iptables "$_cidr" ACCEPT || return 1
            done
            if [ -n "${EXTRA_ALLOW_CIDR:-}" ]; then
                local _old_ifs="$IFS"
                IFS=','
                # shellcheck disable=SC2086
                set -- $EXTRA_ALLOW_CIDR
                IFS="$_old_ifs"
                for _cidr in "$@"; do
                    [ -n "$_cidr" ] || continue
                    if valid_cidr "$_cidr"; then
                        fw_check_one iptables "$_cidr" ACCEPT || return 1
                    fi
                done
            fi
        fi
    elif [ "$_fw_ok" != "0" ]; then
        return 1
    fi
    if command -v ip6tables >/dev/null 2>&1; then
        if is_one "$ALLOW_ALL_SOURCES"; then
            fw_check_one ip6tables "" ACCEPT || return 1
        else
            fw_check_one ip6tables "" DROP || return 1
            for _cidr in $PRIVATE_CIDRS6; do
                fw_check_one ip6tables "$_cidr" ACCEPT || return 1
            done
        fi
    elif [ "$_fw6_ok" != "0" ]; then
        return 1
    fi
    return 0
}

fw_suffix() {
    local _fw_ok="" _fw6_ok=""
    [ -r "$FW_OK_FILE" ] && IFS= read -r _fw_ok <"$FW_OK_FILE" 2>/dev/null
    [ -r "$FW6_OK_FILE" ] && IFS= read -r _fw6_ok <"$FW6_OK_FILE" 2>/dev/null
    if [ "$_fw_ok" = "0" ] || { [ -z "$_fw_ok" ] && [ "$FW_OK" -ne 1 ]; }; then
        printf ' [防火墙失败:来源未受限]'
    elif is_one "$ALLOW_ALL_SOURCES"; then
        printf ' [任意来源]'
    elif [ "$_fw6_ok" = "0" ] || { [ -z "$_fw6_ok" ] && [ "$FW6_OK" -ne 1 ]; }; then
        printf ' [IPv6未受限]'
    fi
}

running_desc() {
    local _ip _extra=""
    _ip=$(detect_lan_ip)
    if [ "$(adb_enabled_value)" = "0" ]; then
        _extra=" [USB调试总开关关闭]"
    fi
    if [ -n "$_ip" ]; then
        printf '[运行中] adb connect %s:%s%s%s' "$_ip" "$PORT" "$(fw_suffix)" "$_extra"
    else
        printf '[运行中] 端口:%s (等待局域网IP)%s%s' "$PORT" "$(fw_suffix)" "$_extra"
    fi
}

wait_adbd_gone() {
    local _i=0
    while [ "$_i" -lt 3 ]; do
        find_adbd_pid >/dev/null 2>&1 || return 0
        sleep 1
        _i=$((_i + 1))
    done
    find_adbd_pid >/dev/null 2>&1 && return 1
    return 0
}

term_adbd_exact() {
    local _d _comm _pid
    for _d in /proc/[0-9]*; do
        [ -r "$_d/comm" ] || continue
        IFS= read -r _comm <"$_d/comm" 2>/dev/null || continue
        if [ "$_comm" = "adbd" ]; then
            _pid="${_d#/proc/}"
            log_msg "adbd (pid=$_pid) 未随 stop 退出，发送 TERM"
            kill -TERM "$_pid" 2>/dev/null
        fi
    done
}

restart_adbd() {
    stop adbd 2>/dev/null
    if ! wait_adbd_gone; then
        term_adbd_exact
        wait_adbd_gone
    fi
    start adbd 2>/dev/null
    log_msg "adbd 已重启，init.svc.adbd=$(getprop init.svc.adbd 2>/dev/null)"
}

read_prev_port() {
    local _prev=""
    if [ -r "$PREV_PORT_FILE" ]; then
        IFS= read -r _prev <"$PREV_PORT_FILE" 2>/dev/null
    fi
    case "$_prev" in
        -1) printf '%s\n' "-1" ;;
        ''|*[!0-9]*) printf '%s\n' "-1" ;;
        *)
            while [ "${#_prev}" -gt 1 ]; do
                case "$_prev" in
                    0*) _prev=${_prev#0} ;;
                    *) break ;;
                esac
            done
            if [ "$_prev" -ge 1 ] && [ "$_prev" -le 65535 ]; then
                printf '%s\n' "$_prev"
            else
                printf '%s\n' "-1"
            fi
            ;;
    esac
}

# 内部启动：调用方须持有锁。不改 .disabled/.manual_on。
start_internal() {
    local _secure _adb_enabled _cur _i _pid _hint
    if ! valid_port "$PORT"; then
        log_msg "PORT 配置无效: $PORT（须为 1024-65535 整数）"
        set_desc "[启动失败] PORT 配置无效: $PORT"
        return 1
    fi
    _secure=$(getprop ro.adb.secure 2>/dev/null)
    if [ "$_secure" != "1" ] && ! is_one "$ALLOW_INSECURE_ADB"; then
        log_msg "拒绝开启: ro.adb.secure=${_secure:-空} 不为 1，ADB 无 RSA 认证；如确需开启请改 config.sh 的 ALLOW_INSECURE_ADB=1"
        set_desc "[已拒绝] ro.adb.secure=${_secure:-空} 无认证风险，未开启（见 README）"
        # 返回码 2 = 安全拒绝，monitor 不计重试、不覆盖拒绝描述。
        return 2
    fi
    _adb_enabled=$(adb_enabled_value)
    if [ "$_adb_enabled" = "0" ]; then
        log_msg "提示: USB 调试总开关关闭 (adb_enabled=0)，系统可能拒绝拉起 adbd 或拒绝授权"
    fi
    if is_running; then
        fw_apply
        # 已在运行也记会话标记与原值（无记录时原值即当前端口，属接管
        # 既有监听；显式 stop 时按关闭处理设 -1，见 stop_internal）。
        printf '%s\n' "$(current_boot_id)" >"$SESSION_FILE" 2>/dev/null
        [ -f "$PREV_PORT_FILE" ] || printf '%s\n' "$PORT" >"$PREV_PORT_FILE" 2>/dev/null
        _pid=$(find_adbd_pid)
        [ -n "$_pid" ] && printf '%s\n' "$_pid" >"$ADBD_PID_FILE" 2>/dev/null
        set_desc_if_changed "$(running_desc)"
        log_msg "无线 ADB 已在运行: port=$PORT ip=$(detect_lan_ip)"
        return 0
    fi
    # 记录开启前原值（已有状态文件时不覆盖，避免把本模块的端口记成原值）。
    if [ ! -f "$PREV_PORT_FILE" ]; then
        _cur=$(getprop service.adb.tcp.port 2>/dev/null)
        printf '%s\n' "$_cur" >"$PREV_PORT_FILE" 2>/dev/null
        log_msg "记录开启前 service.adb.tcp.port=${_cur:-空}"
    fi
    fw_apply
    setprop service.adb.tcp.port "$PORT" 2>/dev/null
    if [ "$(getprop service.adb.tcp.port 2>/dev/null)" != "$PORT" ]; then
        log_msg "setprop service.adb.tcp.port $PORT 失败（SELinux 或权限问题）"
    fi
    restart_adbd
    _i=0
    while [ "$_i" -lt 15 ]; do
        if is_running; then
            printf '%s\n' "$(current_boot_id)" >"$SESSION_FILE" 2>/dev/null
            _pid=$(find_adbd_pid)
            [ -n "$_pid" ] && printf '%s\n' "$_pid" >"$ADBD_PID_FILE" 2>/dev/null
            set_desc "$(running_desc)"
            log_msg "无线 ADB 启动成功: port=$PORT ip=$(detect_lan_ip) adbd_pid=${_pid:-未知} ro.adb.secure=${_secure:-空} adb_enabled=${_adb_enabled:-未知}"
            return 0
        fi
        sleep 1
        _i=$((_i + 1))
    done
    _hint=""
    if [ "$_adb_enabled" = "0" ]; then
        _hint=" USB调试总开关关闭"
    elif port_listening && ! find_adbd_pid >/dev/null 2>&1; then
        _hint=" 端口疑被其他进程占用"
    fi
    log_msg "无线 ADB 启动失败: port=$PORT 属性=$(getprop service.adb.tcp.port 2>/dev/null) init.svc.adbd=$(getprop init.svc.adbd 2>/dev/null) adb_enabled=${_adb_enabled:-未知}$_hint；回滚到原状态"
    set_desc "[启动失败] 端口 $PORT 未监听$_hint（见 log.txt）"
    # 回滚 fail-closed：先恢复属性并重启 adbd 关监听，再清防火墙。
    # 原值即本端口时设 -1，避免重启后监听在无防火墙下复活。
    _cur=$(read_prev_port)
    [ "$_cur" = "$PORT" ] && _cur=-1
    setprop service.adb.tcp.port "$_cur" 2>/dev/null
    restart_adbd
    fw_cleanup
    rm -f "$PREV_PORT_FILE" "$ADBD_PID_FILE" "$SESSION_FILE" 2>/dev/null
    return 1
}

# 内部停止：调用方须持有锁（cleanup 锁超时兜底除外）。不改 .disabled/.manual_on。
# 防反向开启：只有当前属性就是本模块端口、或本 boot 会话标记存在且
# 属性为空/-1（本模块开过、属性已被系统清掉）时，才恢复原值并重启 adbd。
# 崩溃/断电后 .prev_port 残留、重启后属性已重置时卸载/stop，
# 绝不能把旧端口写回去开启一个无防火墙的监听；此时只清防火墙与状态。
stop_internal() {
    local _prev _cur _target _session="" _own=0
    _prev=$(read_prev_port)
    _cur=$(getprop service.adb.tcp.port 2>/dev/null)
    [ -r "$SESSION_FILE" ] && IFS= read -r _session <"$SESSION_FILE" 2>/dev/null
    if [ "$_cur" = "$PORT" ]; then
        _own=1
    elif [ -n "$_session" ] && [ "$_session" = "$(current_boot_id)" ]; then
        case "$_cur" in
            ''|-1) _own=1 ;;
        esac
    fi
    if [ "$_own" -ne 1 ]; then
        fw_cleanup
        rm -f "$PREV_PORT_FILE" "$ADBD_PID_FILE" "$SESSION_FILE" 2>/dev/null
        set_desc "[已关闭] 未检测到本模块监听（属性=${_cur:-空}），未改动 adbd；点击操作可开启"
        log_msg "停止清理：当前 service.adb.tcp.port=${_cur:-空} 非本模块端口 $PORT 且无本 boot 会话标记，不恢复 .prev_port=$_prev、不重启 adbd，仅清防火墙与状态"
        return 0
    fi
    # 接管场景（开启前监听已在本端口、.prev_port 记录即 PORT）：
    # 显式 stop 必须真关闭设 -1，绝不能恢复 PORT 留下无防火墙监听。
    _target="$_prev"
    [ "$_target" = "$PORT" ] && _target=-1
    # fail-closed 顺序：先改属性并重启 adbd 关掉监听，再清防火墙。
    setprop service.adb.tcp.port "$_target" 2>/dev/null
    restart_adbd
    fw_cleanup
    rm -f "$PREV_PORT_FILE" "$ADBD_PID_FILE" "$SESSION_FILE" 2>/dev/null
    if [ "$_prev" != "-1" ] && [ "$_prev" != "$PORT" ]; then
        set_desc "[已关闭] 已恢复原端口 $_prev；点击操作可重新开启"
        log_msg "无线 ADB 已关闭，service.adb.tcp.port 恢复为 $_prev，adbd 已重启"
    elif [ "$_prev" = "$PORT" ]; then
        set_desc "[已关闭] 接管的既有监听已关闭；点击操作可重新开启"
        log_msg "无线 ADB 已关闭：开启前监听即在本端口 $PORT（接管状态），显式停止设 service.adb.tcp.port=-1 并重启 adbd"
    else
        set_desc "[已关闭] 点击操作按钮可重新开启；adbd 已按 USB 模式重启"
        log_msg "无线 ADB 已关闭，service.adb.tcp.port=-1，adbd 已按 USB 模式重启"
    fi
    return 0
}

monitor_running() {
    local _pid=""
    [ -r "$MONITOR_PID_FILE" ] && IFS= read -r _pid <"$MONITOR_PID_FILE" 2>/dev/null
    [ -n "$_pid" ] && [ "$_pid" != "$$" ] || return 1
    pid_is_monitor "$_pid"
}

ensure_monitor() {
    # $1=boot（开机拉起，做自启判定）或 manual（手动拉起，只守护不做开机判定）
    if monitor_running; then
        return 0
    fi
    rm -f "$MONITOR_PID_FILE" 2>/dev/null
    WIRELESS_MONITOR_MODE="${1:-boot}" sh "$SELF" monitor >>"$LOG_FILE" 2>&1 &
    printf '%s\n' "$!" >"$MONITOR_PID_FILE" 2>/dev/null
    log_msg "monitor 已启动 pid=$!"
}

kill_monitor() {
    local _pid="" _i=0
    [ -r "$MONITOR_PID_FILE" ] && IFS= read -r _pid <"$MONITOR_PID_FILE" 2>/dev/null
    if [ -n "$_pid" ] && pid_is_monitor "$_pid"; then
        kill -TERM "$_pid" 2>/dev/null
        while [ "$_i" -lt 5 ] && pid_is_monitor "$_pid"; do
            sleep 1
            _i=$((_i + 1))
        done
        log_msg "monitor 已停止 pid=$_pid"
    fi
    rm -f "$MONITOR_PID_FILE" 2>/dev/null
}

desired_on() {
    [ ! -f "$DISABLED_FILE" ] || return 1
    is_one "$AUTOSTART" && return 0
    [ -f "$MANUAL_ON_FILE" ]
}

wait_boot_completed() {
    local _i=0
    while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$_i" -lt 120 ]; do
        sleep 1
        _i=$((_i + 1))
    done
    if [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ]; then
        log_msg "等待 sys.boot_completed 超时（120 秒），继续按当前状态处理"
    fi
}

cmd_start() {
    local _rc
    truncate_log
    acquire_lock "${WIRELESS_LOCK_TIMEOUT:-45}" || return 1
    rm -f "$DISABLED_FILE" 2>/dev/null
    : >"$MANUAL_ON_FILE" 2>/dev/null
    start_internal
    _rc=$?
    ensure_monitor manual
    release_lock
    return "$_rc"
}

cmd_stop() {
    local _rc
    truncate_log
    # 先写禁用状态再拿锁：即使拿锁超时，monitor 也不会把服务重新拉起。
    : >"$DISABLED_FILE" 2>/dev/null
    rm -f "$MANUAL_ON_FILE" 2>/dev/null
    if ! acquire_lock "${WIRELESS_LOCK_TIMEOUT:-45}"; then
        log_msg "stop 拿锁超时：禁用状态已写入，但监听可能仍在运行，请稍后重试停止"
        set_desc "[关闭未完成] 拿锁超时，禁用状态已保存，请重试点击操作关闭"
        return 1
    fi
    stop_internal
    _rc=$?
    release_lock
    return "$_rc"
}

cmd_restart() {
    local _rc
    truncate_log
    acquire_lock "${WIRELESS_LOCK_TIMEOUT:-45}" || return 1
    rm -f "$DISABLED_FILE" 2>/dev/null
    : >"$MANUAL_ON_FILE" 2>/dev/null
    stop_internal
    start_internal
    _rc=$?
    ensure_monitor manual
    release_lock
    return "$_rc"
}

cmd_cleanup() {
    local _rc=0
    truncate_log
    : >"$DISABLED_FILE" 2>/dev/null
    rm -f "$MANUAL_ON_FILE" 2>/dev/null
    if acquire_lock "${WIRELESS_LOCK_TIMEOUT:-45}"; then
        stop_internal || _rc=1
        kill_monitor
        release_lock
    else
        # 锁超时也不能谎报清理完成：杀 monitor 后仍强制执行停止清理，
        # 属性恢复仍受 stop_internal 的防反向开启判定约束。
        log_msg "cleanup 拿锁超时，杀 monitor 后强制执行 stop_internal"
        kill_monitor
        stop_internal || _rc=1
    fi
    rm -f "$MONITOR_PID_FILE" "$ADBD_PID_FILE" 2>/dev/null
    if [ "$_rc" -eq 0 ]; then
        log_msg "cleanup 完成：监听已停、防火墙已清、monitor 已停"
    else
        log_msg "cleanup 未完全成功（rc=$_rc），见上"
    fi
    return "$_rc"
}

cmd_status() {
    local _ip _pid
    _ip=$(detect_lan_ip)
    _pid=$(find_adbd_pid 2>/dev/null)
    echo "port=$PORT"
    echo "prop_service_adb_tcp_port=$(getprop service.adb.tcp.port 2>/dev/null)"
    echo "ro_adb_secure=$(getprop ro.adb.secure 2>/dev/null)"
    echo "adb_enabled=$(adb_enabled_value)"
    echo "autostart=$AUTOSTART disabled=$([ -f "$DISABLED_FILE" ] && echo 1 || echo 0)"
    echo "allow_all_sources=$ALLOW_ALL_SOURCES extra_allow_cidr=${EXTRA_ALLOW_CIDR:-}"
    echo "lan_ip=${_ip:-}"
    echo "adbd_pid=${_pid:-}"
    if port_listening; then
        echo "listening=1"
    else
        echo "listening=0"
    fi
    if is_running; then
        echo "state=running"
        [ -n "$_ip" ] && echo "connect=adb connect $_ip:$PORT"
        return 0
    fi
    echo "state=stopped"
    return 1
}

cmd_boot() {
    truncate_log
    acquire_lock 10 || return 1
    ensure_monitor boot
    release_lock
    return 0
}

cmd_monitor() {
    local _boot_id="" _stored="" _initial=0 _retries=0 _exhausted_noted=0 _refused=0 _rc=0
    if monitor_running; then
        return 0
    fi
    printf '%s\n' "$$" >"$MONITOR_PID_FILE" 2>/dev/null
    truncate_log
    wait_boot_completed
    _boot_id=$(current_boot_id)
    [ -r "$BOOT_ID_FILE" ] && IFS= read -r _stored <"$BOOT_ID_FILE" 2>/dev/null
    if [ "${WIRELESS_MONITOR_MODE:-boot}" = "manual" ]; then
        # 手动拉起：只守护当前会话，不做开机自启判定、不清手动状态。
        [ -n "$_boot_id" ] && printf '%s\n' "$_boot_id" >"$BOOT_ID_FILE" 2>/dev/null
    elif [ -n "$_boot_id" ] && [ "$_boot_id" != "$_stored" ]; then
        _initial=1
        rm -f "$MANUAL_ON_FILE" 2>/dev/null
        printf '%s\n' "$_boot_id" >"$BOOT_ID_FILE" 2>/dev/null
    elif [ -z "$_boot_id" ]; then
        _initial=1
    fi
    if [ "$_initial" -eq 1 ]; then
        load_config
        if is_running; then
            set_desc_if_changed "$(running_desc)"
        elif desired_on; then
            if acquire_lock 10; then
                if desired_on && ! is_running; then
                    start_internal
                    _rc=$?
                    if [ "$_rc" -eq 2 ]; then
                        _refused=1
                    elif [ "$_rc" -ne 0 ]; then
                        _retries=$((_retries + 1))
                    fi
                fi
                release_lock
            fi
        elif [ -f "$DISABLED_FILE" ]; then
            set_desc_if_changed "[已关闭] 手动停止状态，点击操作按钮可重新开启"
            log_msg "开机自启跳过：存在手动停止状态 .disabled"
        else
            set_desc_if_changed "[未启用] AUTOSTART=0，点击操作按钮可手动开启"
            log_msg "开机自启跳过：AUTOSTART=0"
        fi
    fi
    while :; do
        sleep "$MONITOR_INTERVAL"
        load_config
        if is_running; then
            _retries=0
            _exhausted_noted=0
            _refused=0
            # 运行中周期校验防火墙：规则被刷掉或配置变更时重应用，
            # 不让描述继续宣称来源受限而实际已裸奔。
            if desired_on && ! fw_rules_present; then
                log_msg "检测到防火墙规则缺失或配置变更，重新应用"
                if acquire_lock 10; then
                    if desired_on && is_running && ! fw_rules_present; then
                        fw_apply
                    fi
                    release_lock
                fi
            fi
            set_desc_if_changed "$(running_desc)"
            continue
        fi
        if ! desired_on; then
            if [ -f "$DISABLED_FILE" ]; then
                set_desc_if_changed "[已关闭] 手动停止状态，点击操作按钮可重新开启"
            else
                set_desc_if_changed "[未启用] AUTOSTART=0，点击操作按钮可手动开启"
            fi
            continue
        fi
        if [ "$_refused" -eq 1 ]; then
            # 安全拒绝不是失败重试：保持拒绝描述，直到认证条件或配置改变。
            if [ "$(getprop ro.adb.secure 2>/dev/null)" = "1" ] || is_one "$ALLOW_INSECURE_ADB"; then
                _refused=0
                _retries=0
                log_msg "ADB 认证条件已改变，解除拒绝状态并重试开启"
            else
                continue
            fi
        fi
        if [ "$_retries" -ge "$MAX_RESTART_RETRIES" ]; then
            if [ "$_exhausted_noted" -eq 0 ]; then
                _exhausted_noted=1
                log_msg "监听消失且已重试 $MAX_RESTART_RETRIES 次仍失败，停止自动重试（手动点操作可再试）"
                set_desc_if_changed "[启动失败] 自动重试已达上限，见 log.txt"
            fi
            continue
        fi
        log_msg "检测到无线 ADB 未运行，尝试重启（第 $((_retries + 1))/$MAX_RESTART_RETRIES 次）"
        if acquire_lock 10; then
            if desired_on && ! is_running; then
                start_internal
                _rc=$?
                if [ "$_rc" -eq 0 ]; then
                    _retries=0
                elif [ "$_rc" -eq 2 ]; then
                    _refused=1
                else
                    _retries=$((_retries + 1))
                fi
            fi
            release_lock
        else
            _retries=$((_retries + 1))
        fi
    done
}

if [ "${WIRELESS_LIB_ONLY:-0}" != "1" ]; then
    load_config
    case "${1:-boot}" in
        boot) cmd_boot ;;
        start) cmd_start ;;
        stop) cmd_stop ;;
        restart) cmd_restart ;;
        status) cmd_status ;;
        monitor) cmd_monitor ;;
        cleanup) cmd_cleanup ;;
        *)
            echo "usage: $0 [boot|start|stop|restart|status|monitor|cleanup]" >&2
            exit 2
            ;;
    esac
    exit $?
fi
