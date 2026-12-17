#!/system/bin/sh
# shellcheck disable=SC3043  # Android /system/bin/sh (mksh) 支持 local
# 无线 FTP 服务：BusyBox tcpsvd + ftpd，monitor 守护，默认只读+只绑局域网+私网来源。
# 配置只改同目录 config.sh；WIRELESS_LIB_ONLY=1 时 source 本文件只定义函数（供本地测试）。

if [ -n "$WIRELESS_MODDIR" ]; then
    MODDIR=$WIRELESS_MODDIR
else
    case $0 in
        */*) MODDIR=${0%/*} ;;
        *) MODDIR=. ;;
    esac
fi

# 默认配置（config.sh 覆盖）
AUTOSTART=1
PORT=2121
ROOT="/storage/emulated/0"
WRITE=0
MAX_CONN=5
BIND_MODE=lan
ALLOW_ALL_SOURCES=0
EXTRA_ALLOW_CIDR=""
ALLOW_DANGEROUS_ROOT=0
if [ -f "$MODDIR/config.sh" ]; then
    # shellcheck disable=SC1091  # 用户配置，运行时才存在
    . "$MODDIR/config.sh"
fi

PROP_FILE="$MODDIR/module.prop"
LOG_FILE="$MODDIR/log.txt"
DISABLED_FILE="$MODDIR/.disabled"
STATE_FILE="$MODDIR/.state"
FW_STATE_FILE="$MODDIR/.fw_state"
FW_OK_FILE="$MODDIR/.fw_ok"
MONITOR_PID_FILE="$MODDIR/monitor.pid"
LISTENER_PID_FILE="$MODDIR/listener.pid"
LISTENER_META_FILE="$MODDIR/.listener.meta"
LOCK_DIR="$MODDIR/.lock"
IPTABLES=${WIRELESS_IPTABLES:-iptables}
PROC_DIR=${WIRELESS_PROC_DIR:-/proc}
BOOT_ID_FILE=${WIRELESS_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}
PROC_NET_TCP=${WIRELESS_PROC_NET_TCP:-$PROC_DIR/net/tcp}
PRIVATE_CIDRS="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"
FW_COMMENT="wireless_ftp"

BB=""
ERR_MSG=""
FW_OK=1
FW_USE_COMMENT=1
BIND_IP=""
DISPLAY_IP=""
LOCK_HELD=0

# ---------- 纯函数：校验 ----------
valid_uint_range() {
    # $1=值 $2=最小 $3=最大
    case $1 in
        ''|*[!0-9]*) return 1 ;;
    esac
    _v=$1
    while [ "${#_v}" -gt 1 ]; do
        case $_v in
            0*) _v=${_v#0} ;;
            *) break ;;
        esac
    done
    [ "${#_v}" -le 6 ] || return 1
    [ "$_v" -ge "$2" ] && [ "$_v" -le "$3" ]
}

valid_port() {
    valid_uint_range "$1" 1024 65535
}

valid_ipv4() {
    local IFS=.
    # shellcheck disable=SC2086  # 按点分段是有意为之
    set -- $1
    [ $# -eq 4 ] || return 1
    for _o in "$@"; do
        valid_uint_range "$_o" 0 255 || return 1
    done
    return 0
}

is_private_ip() {
    valid_ipv4 "$1" || return 1
    case $1 in
        10.*|192.168.*) return 0 ;;
        172.*)
            _rest=${1#172.}
            _oct=${_rest%%.*}
            [ "$_oct" -ge 16 ] && [ "$_oct" -le 31 ]
            return $?
            ;;
        *) return 1 ;;
    esac
}

valid_cidr() {
    case $1 in
        */*) ;;
        *) return 1 ;;
    esac
    _ip=${1%/*}
    _prefix=${1##*/}
    valid_ipv4 "$_ip" && valid_uint_range "$_prefix" 0 32
}

dangerous_root() {
    _r=$1
    while [ "$_r" != "/" ] && [ "${_r%/}" != "$_r" ]; do
        _r=${_r%/}
    done
    case $_r in
        /|/data|/system|/vendor|/product) return 0 ;;
        *) return 1 ;;
    esac
}

iface_rank() {
    case $1 in
        wlan*|swlan*) echo 1 ;;
        eth*) echo 2 ;;
        ap*|softap*) echo 3 ;;
        rndis*|usb*) echo 4 ;;
        br*) echo 5 ;;
        *) echo 99 ;;
    esac
}

# 从 stdin 的 `ip addr` 输出中挑优先级最高的局域网私网 IPv4，输出该 IP（无则空）
parse_lan_ip() {
    _best_rank=99
    _best_ip=""
    while IFS= read -r _line; do
        # shellcheck disable=SC2086  # 按空白分字段是有意为之
        set -- $_line
        [ $# -ge 2 ] || continue
        _iface=""
        _ip=""
        if [ "$1" = "inet" ]; then
            _ip=${2%/*}
            for _iface in "$@"; do :; done
        else
            _prev=""
            for _tok in "$@"; do
                if [ "$_prev" = "inet" ]; then
                    _ip=${_tok%/*}
                    break
                fi
                _prev=$_tok
            done
            _iface=$2
            _iface=${_iface%%@*}
            _iface=${_iface%:}
        fi
        [ -n "$_ip" ] || continue
        is_private_ip "$_ip" || continue
        _rank=$(iface_rank "$_iface")
        # 未知接口（rmnet/tun/ccmni 等移动数据/VPN）绝不绑定，哪怕是私网地址
        [ "$_rank" -ge 99 ] && continue
        if [ "$_rank" -lt "$_best_rank" ]; then
            _best_rank=$_rank
            _best_ip=$_ip
        fi
    done
    [ -n "$_best_ip" ] && echo "$_best_ip"
    return 0
}

detect_lan_ip() {
    command -v ip >/dev/null 2>&1 || return 0
    _ip=$(ip -o -4 addr show 2>/dev/null | parse_lan_ip)
    if [ -z "$_ip" ]; then
        _ip=$(ip -4 addr show 2>/dev/null | parse_lan_ip)
    fi
    [ -n "$_ip" ] && echo "$_ip"
    return 0
}

extra_cidr_list() {
    # 输出空格分隔的 EXTRA_ALLOW_CIDR（去空格）
    [ -n "$EXTRA_ALLOW_CIDR" ] || return 0
    printf '%s' "$EXTRA_ALLOW_CIDR" | tr ',' ' ' | tr -s ' '
    echo
}

validate_config() {
    ERR_MSG=""
    if ! valid_port "$PORT"; then
        ERR_MSG="端口无效: $PORT (需1024-65535)"
        return 1
    fi
    for _pair in "AUTOSTART:$AUTOSTART" "WRITE:$WRITE" \
        "ALLOW_ALL_SOURCES:$ALLOW_ALL_SOURCES" \
        "ALLOW_DANGEROUS_ROOT:$ALLOW_DANGEROUS_ROOT"; do
        case ${_pair##*:} in
            0|1) ;;
            *)
                ERR_MSG="${_pair%%:*} 只能是 0 或 1"
                return 1
                ;;
        esac
    done
    if ! valid_uint_range "$MAX_CONN" 1 100; then
        ERR_MSG="MAX_CONN 无效: $MAX_CONN (需1-100)"
        return 1
    fi
    case $BIND_MODE in
        lan|all) ;;
        *)
            ERR_MSG="BIND_MODE 只能是 lan 或 all"
            return 1
            ;;
    esac
    case $ROOT in
        /*) ;;
        *)
            ERR_MSG="ROOT 必须是绝对路径"
            return 1
            ;;
    esac
    if dangerous_root "$ROOT" && [ "$ALLOW_DANGEROUS_ROOT" != "1" ]; then
        ERR_MSG="ROOT 是危险目录: $ROOT (确需使用请设 ALLOW_DANGEROUS_ROOT=1)"
        return 1
    fi
    for _cidr in $(extra_cidr_list); do
        if ! valid_cidr "$_cidr"; then
            ERR_MSG="EXTRA_ALLOW_CIDR 无效: $_cidr"
            return 1
        fi
    done
    return 0
}

# ---------- 日志与描述 ----------
log_msg() {
    _ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
    printf '%s %s\n' "${_ts:-unknown-time}" "$*" >> "$LOG_FILE" 2>/dev/null
}

truncate_log() {
    [ -f "$LOG_FILE" ] || return 0
    _size=$(wc -c < "$LOG_FILE" 2>/dev/null)
    case $_size in
        ''|*[!0-9]*) return 0 ;;
    esac
    if [ "$_size" -gt 65536 ]; then
        # 原地截断（保留 inode）：ftpd 以追加方式持有 fd，mv 换文件会让其日志写进已删除 inode
        if tail -c 32768 "$LOG_FILE" > "$LOG_FILE.tmp.$$" 2>/dev/null; then
            cat "$LOG_FILE.tmp.$$" > "$LOG_FILE" 2>/dev/null
        fi
        rm -f "$LOG_FILE.tmp.$$"
    fi
}

update_desc() {
    [ -f "$PROP_FILE" ] || return 1
    _cur=$(grep '^description=' "$PROP_FILE" 2>/dev/null | head -n 1)
    _cur=${_cur#description=}
    [ "$_cur" = "$1" ] && return 0
    _tmp="$PROP_FILE.tmp.$$"
    _found=0
    : > "$_tmp" || return 1
    while IFS= read -r _line || [ -n "$_line" ]; do
        case $_line in
            description=*)
                printf 'description=%s\n' "$1"
                _found=1
                ;;
            *)
                printf '%s\n' "$_line"
                ;;
        esac
    done < "$PROP_FILE" > "$_tmp"
    if [ "$_found" = "0" ]; then
        printf 'description=%s\n' "$1" >> "$_tmp"
    fi
    chmod 0644 "$_tmp" 2>/dev/null
    mv "$_tmp" "$PROP_FILE" 2>/dev/null || { rm -f "$_tmp"; return 1; }
    chmod 0644 "$PROP_FILE" 2>/dev/null
    return 0
}

write_state() {
    printf '%s\n' "$1" > "$STATE_FILE.tmp.$$" 2>/dev/null &&
        mv "$STATE_FILE.tmp.$$" "$STATE_FILE" 2>/dev/null
    rm -f "$STATE_FILE.tmp.$$"
}

read_state() {
    [ -f "$STATE_FILE" ] && head -n 1 "$STATE_FILE" 2>/dev/null
    return 0
}

load_fw_ok() {
    FW_OK=1
    if [ -f "$FW_OK_FILE" ]; then
        _v=$(head -n 1 "$FW_OK_FILE" 2>/dev/null)
        [ "$_v" = "0" ] && FW_OK=0
    fi
}

fw_suffix() {
    load_fw_ok
    [ "$FW_OK" = "1" ] || printf ' [防火墙失败!]'
}

mode_text() {
    if [ "$WRITE" = "1" ]; then
        printf '可写'
    else
        printf '只读'
    fi
}

desc_running() {
    update_desc "[运行中] ftp://$DISPLAY_IP:$PORT $(mode_text)$(fw_suffix)"
}

# ---------- 锁 ----------
# owner 文件三行：boot_id / pid / cmdline。跨重启（boot_id 不同）直接回收；
# 同 boot 内 PID 被复用时靠 cmdline 精确比对判定，杜绝 stale 锁永不回收。
current_boot_id() {
    [ -r "$BOOT_ID_FILE" ] && head -n 1 "$BOOT_ID_FILE" 2>/dev/null
    return 0
}

trim_trailing_space() {
    _t=$1
    while [ "${_t% }" != "$_t" ]; do
        _t=${_t% }
    done
    printf '%s' "$_t"
}

# 输出锁 owner 的 pid（第二行；旧版单行格式输出第一行），无则空
lock_owner_pid() {
    [ -f "$LOCK_DIR/owner" ] || return 0
    _l1="" _l2=""
    { IFS= read -r _l1; IFS= read -r _l2; } < "$LOCK_DIR/owner" 2>/dev/null
    case $_l2 in
        ''|*[!0-9]*)
            case $_l1 in
                ''|*[!0-9]*) ;;
                *) echo "$_l1" ;;
            esac
            ;;
        *) echo "$_l2" ;;
    esac
    return 0
}

# 锁是否仍被合法持有者占用（是返回0，可回收返回1）
lock_owner_alive() {
    [ -f "$LOCK_DIR/owner" ] || return 1
    _oboot="" _opid="" _ocmd=""
    { IFS= read -r _oboot; IFS= read -r _opid; IFS= read -r _ocmd; } \
        < "$LOCK_DIR/owner" 2>/dev/null
    case $_opid in
        ''|*[!0-9]*)
            # 旧版单行格式（只有 pid）：cmdline 精确含本模块 service.sh 才算持有
            case $_oboot in
                ''|*[!0-9]*) return 1 ;;
            esac
            [ -d "$PROC_DIR/$_oboot" ] || return 1
            case $(cmdline_of "$_oboot") in
                *"$MODDIR/service.sh"*) return 0 ;;
                *) return 1 ;;
            esac
            ;;
    esac
    _boot=$(current_boot_id)
    if [ -n "$_boot" ] && [ "$_oboot" != "$_boot" ]; then
        return 1
    fi
    [ -d "$PROC_DIR/$_opid" ] || return 1
    _actual=$(trim_trailing_space "$(cmdline_of "$_opid")")
    _stored=$(trim_trailing_space "$_ocmd")
    [ -n "$_actual" ] && [ "$_actual" = "$_stored" ]
}

# 锁目录 inode，用于确认回收的仍是同一把锁（防删掉他人刚建的新锁）
lock_dir_id() {
    # shellcheck disable=SC2012  # 只取首字段 inode，路径含空格也不影响解析
    ls -di "$LOCK_DIR" 2>/dev/null | awk '{print $1}'
}

acquire_lock() {
    local _max _n _empty _tmp _id _snapshot
    # $1=最大尝试次数（每次约0.2秒）。空 owner 回收阈值 15 次（约3秒），
    # 调用方尝试次数须大于该阈值（monitor 用 20），否则空锁残留永远回收不了。
    _max=${1:-50}
    _n=0
    _empty=0
    while [ "$_n" -lt "$_max" ]; do
        if mkdir "$LOCK_DIR" 2>/dev/null; then
            # owner 原子落盘（tmp+mv）：contender 要么看不到 owner，
            # 要么看到完整三行，绝不会读到写一半的 owner 误判 stale 删锁。
            _tmp="$LOCK_DIR/.owner.tmp.$$"
            if {
                current_boot_id
                printf '%s\n' "$$"
                trim_trailing_space "$(cmdline_of "$$")"
                printf '\n'
            } > "$_tmp" 2>/dev/null; then
                mv "$_tmp" "$LOCK_DIR/owner" 2>/dev/null
            fi
            rm -f "$_tmp" 2>/dev/null
            LOCK_HELD=1
            return 0
        fi
        if [ ! -s "$LOCK_DIR/owner" ]; then
            # 刚创建还没写 owner，或残留空锁：宽限约3秒后回收；
            # 回收前确认 inode 未变，避免删掉他人刚建的新空锁。
            _empty=$((_empty + 1))
            if [ "$_empty" -ge 15 ]; then
                _id=$(lock_dir_id)
                if [ -n "$_id" ] && [ "$_id" = "$(lock_dir_id)" ] &&
                    [ ! -s "$LOCK_DIR/owner" ]; then
                    rm -rf "$LOCK_DIR"
                    _empty=0
                    continue
                fi
                _empty=0
            fi
        elif ! lock_owner_alive; then
            _empty=0
            _snapshot=$(cat "$LOCK_DIR/owner" 2>/dev/null)
            _id=$(lock_dir_id)
            # 复核 owner 内容与 inode 均未变化才回收，降低误删新锁竞态
            if [ "$_snapshot" = "$(cat "$LOCK_DIR/owner" 2>/dev/null)" ] &&
                [ -n "$_id" ] && [ "$_id" = "$(lock_dir_id)" ] &&
                ! lock_owner_alive; then
                rm -rf "$LOCK_DIR"
                continue
            fi
        else
            _empty=0
        fi
        sleep 0.2 2>/dev/null || sleep 1
        _n=$((_n + 1))
    done
    return 1
}

release_lock() {
    [ "$LOCK_HELD" = "1" ] || return 0
    if [ "$(lock_owner_pid)" = "$$" ]; then
        rm -rf "$LOCK_DIR"
    fi
    LOCK_HELD=0
}

# ---------- 进程识别 ----------
read_pid_file() {
    [ -f "$1" ] || return 0
    _pid=$(head -n 1 "$1" 2>/dev/null)
    case $_pid in
        ''|*[!0-9]*) return 0 ;;
        *) echo "$_pid" ;;
    esac
}

cmdline_of() {
    [ -r "$PROC_DIR/$1/cmdline" ] || return 0
    tr '\0' ' ' < "$PROC_DIR/$1/cmdline" 2>/dev/null
}

# 输出 listener pid（存活且 cmdline 精确含 tcpsvd 与端口），否则空并返回1
listener_alive() {
    _port=${1:-$PORT}
    _pid=$(read_pid_file "$LISTENER_PID_FILE")
    [ -n "$_pid" ] || return 1
    [ -d "$PROC_DIR/$_pid" ] || return 1
    _cmd=$(cmdline_of "$_pid")
    case " $_cmd " in
        *" tcpsvd "*" $_port "*)
            echo "$_pid"
            return 0
            ;;
        *) return 1 ;;
    esac
}

monitor_alive() {
    _pid=$(read_pid_file "$MONITOR_PID_FILE")
    [ -n "$_pid" ] || return 1
    [ -d "$PROC_DIR/$_pid" ] || return 1
    _cmd=$(cmdline_of "$_pid")
    case $_cmd in
        *"$MODDIR/service.sh"*" monitor"*)
            echo "$_pid"
            return 0
            ;;
        *) return 1 ;;
    esac
}

children_of() {
    for _d in "$PROC_DIR"/[0-9]*; do
        [ -r "$_d/status" ] || continue
        _ppid=$(awk '$1 == "PPid:" {print $2; exit}' "$_d/status" 2>/dev/null)
        if [ "$_ppid" = "$1" ]; then
            echo "${_d##*/}"
        fi
    done
}

# meta 每字段一行：bind_ip / port / write / max_conn / root（ROOT 含空格不截断）
META_IP="" META_PORT="" META_WRITE="" META_MAX="" META_ROOT=""
read_listener_meta() {
    META_IP="" META_PORT="" META_WRITE="" META_MAX="" META_ROOT=""
    [ -f "$LISTENER_META_FILE" ] || return 1
    {
        IFS= read -r META_IP
        IFS= read -r META_PORT
        IFS= read -r META_WRITE
        IFS= read -r META_MAX
        IFS= read -r META_ROOT
    } < "$LISTENER_META_FILE" 2>/dev/null
    case $META_PORT in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

write_listener_meta() {
    {
        printf '%s\n' "$BIND_IP"
        printf '%s\n' "$PORT"
        printf '%s\n' "$WRITE"
        printf '%s\n' "$MAX_CONN"
        printf '%s\n' "$ROOT"
    } > "$LISTENER_META_FILE"
}

# 扫描疑似本模块残留的 tcpsvd 监听（孤儿兜底），输出 pid 列表。
# 识别条件：cmdline 含 tcpsvd 且（是 PID 文件记录的进程，或端口与
# meta/当前配置一致且带 ftpd），避免误杀用户其他 FTP 服务。
orphan_listener_pids() {
    _pidfile_pid=$(read_pid_file "$LISTENER_PID_FILE")
    _meta_port=""
    if read_listener_meta; then
        _meta_port=$META_PORT
    fi
    for _d in "$PROC_DIR"/[0-9]*; do
        _pid=${_d##*/}
        [ "$_pid" = "$$" ] && continue
        _cmd=$(cmdline_of "$_pid")
        case " $_cmd " in
            *" tcpsvd "*) ;;
            *) continue ;;
        esac
        if [ -n "$_pidfile_pid" ] && [ "$_pid" = "$_pidfile_pid" ]; then
            echo "$_pid"
            continue
        fi
        case " $_cmd " in
            *ftpd*) ;;
            *) continue ;;
        esac
        if [ -n "$_meta_port" ]; then
            case " $_cmd " in
                *" $_meta_port "*) echo "$_pid"; continue ;;
            esac
        fi
        case " $_cmd " in
            *" $PORT "*) echo "$_pid" ;;
        esac
    done
}

port_listening() {
    _hex=$(printf '%04X' "$1" 2>/dev/null)
    [ -n "$_hex" ] || return 1
    [ -r "$PROC_NET_TCP" ] || return 1
    while read -r _sl _local _rem _st _rest; do
        if [ "$_st" = "0A" ] && [ "${_local##*:}" = "$_hex" ]; then
            return 0
        fi
    done < "$PROC_NET_TCP"
    return 1
}

find_busybox() {
    _candidates="/data/adb/magisk/busybox /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /system/xbin/busybox /system/bin/busybox"
    _magisk_path=$(magisk --path 2>/dev/null)
    [ -n "$_magisk_path" ] && _candidates="$_magisk_path/.magisk/busybox $_candidates"
    _sys_bb=$(command -v busybox 2>/dev/null)
    [ -n "$_sys_bb" ] && _candidates="$_candidates $_sys_bb"
    for _bb in $_candidates; do
        [ -x "$_bb" ] || continue
        _list=$("$_bb" --list 2>/dev/null) || continue
        if printf '%s\n' "$_list" | grep -qx 'tcpsvd' &&
            printf '%s\n' "$_list" | grep -qx 'ftpd'; then
            BB=$_bb
            return 0
        fi
    done
    BB=""
    return 1
}

# ---------- 防火墙 ----------
# 自有规则带 -m comment --comment wireless_ftp 归属标记，清理只删自有规则；
# comment 匹配不可用时降级为无标记规则并记日志（状态文件记录降级，清理据此）。
# 规则 token：DROP / ANY / CIDR。最终链序：ACCEPT 们在上，DROP 在下。
fw_desired_tokens() {
    echo "DROP"
    if [ "$ALLOW_ALL_SOURCES" = "1" ]; then
        echo "ANY"
    else
        for _c in $PRIVATE_CIDRS; do
            echo "$_c"
        done
        for _c in $(extra_cidr_list); do
            echo "$_c"
        done
    fi
}

# $1=动作(-C/-I/-D) $2=port $3=token；FW_USE_COMMENT=1 时带归属标记
fw_rule() {
    _act=$1 _port=$2 _tok=$3
    case $_tok in
        DROP) _src="" _target=DROP ;;
        ANY) _src="" _target=ACCEPT ;;
        *) _src=$_tok _target=ACCEPT ;;
    esac
    if [ "$FW_USE_COMMENT" = "1" ]; then
        if [ -n "$_src" ]; then
            "$IPTABLES" "$_act" INPUT -p tcp -s "$_src" --dport "$_port" \
                -m comment --comment "$FW_COMMENT" -j "$_target"
        else
            "$IPTABLES" "$_act" INPUT -p tcp --dport "$_port" \
                -m comment --comment "$FW_COMMENT" -j "$_target"
        fi
    else
        if [ -n "$_src" ]; then
            "$IPTABLES" "$_act" INPUT -p tcp -s "$_src" --dport "$_port" -j "$_target"
        else
            "$IPTABLES" "$_act" INPUT -p tcp --dport "$_port" -j "$_target"
        fi
    fi >/dev/null 2>&1
}

fw_check() { fw_rule -C "$1" "$2"; }
fw_insert() { fw_rule -I "$1" "$2"; }
fw_delete() { fw_rule -D "$1" "$2"; }

fw_delete_all_token() {
    _n=0
    while [ "$_n" -lt 20 ] && fw_check "$1" "$2"; do
        fw_delete "$1" "$2" || break
        _n=$((_n + 1))
    done
}

iptables_available() {
    case $IPTABLES in
        */*) [ -x "$IPTABLES" ] ;;
        *) command -v "$IPTABLES" >/dev/null 2>&1 ;;
    esac
}

# 从状态文件读上次应用方式（是否带 comment 标记），无记录默认带标记
fw_load_comment_mode() {
    FW_USE_COMMENT=1
    if [ -f "$FW_STATE_FILE" ]; then
        _first=$(head -n 1 "$FW_STATE_FILE" 2>/dev/null)
        [ "$_first" = "#comment=0" ] && FW_USE_COMMENT=0
    fi
}

# 只删自有规则：带 comment 标记的必是自有，恒删；无标记的仅当状态文件
# 记录上次降级应用过时才删，避免误删用户同形态规则。
# $1=accepts 时只删 ACCEPT、保留 DROP（fw_apply 重建顺序时 fail-closed）；
# 缺省删全部（fw_clean 停服清理，此时监听已停净）。
fw_delete_own() {
    local _only_accepts _recorded_comment _mode _t _p _first
    iptables_available || return 0
    _only_accepts=0
    [ "${1:-}" = "accepts" ] && _only_accepts=1
    _recorded_comment=1
    if [ -f "$FW_STATE_FILE" ]; then
        _first=$(head -n 1 "$FW_STATE_FILE" 2>/dev/null)
        [ "$_first" = "#comment=0" ] && _recorded_comment=0
    fi
    for _mode in 1 0; do
        [ "$_mode" = "0" ] && [ "$_recorded_comment" != "0" ] && continue
        FW_USE_COMMENT=$_mode
        for _t in DROP ANY $PRIVATE_CIDRS $(extra_cidr_list); do
            [ "$_only_accepts" = "1" ] && [ "$_t" = "DROP" ] && continue
            fw_delete_all_token "$PORT" "$_t"
        done
        if [ -f "$FW_STATE_FILE" ]; then
            while read -r _p _t; do
                case $_p in
                    ''|*[!0-9]*) continue ;;
                esac
                [ "$_only_accepts" = "1" ] && [ "$_t" = "DROP" ] && continue
                [ -n "$_t" ] && fw_delete_all_token "$_p" "$_t"
            done < "$FW_STATE_FILE"
        fi
    done
    FW_USE_COMMENT=1
    return 0
}

# 删除旧端口（状态文件记录、非当前 PORT）的自有 DROP；
# fw_apply 在新端口 DROP+ACCEPT 就绪后才调用，旧端口 ACCEPT 已先删净。
fw_delete_stale_drops() {
    local _recorded_comment _mode _p _t _first
    [ -f "$FW_STATE_FILE" ] || return 0
    _recorded_comment=1
    _first=$(head -n 1 "$FW_STATE_FILE" 2>/dev/null)
    [ "$_first" = "#comment=0" ] && _recorded_comment=0
    for _mode in 1 0; do
        [ "$_mode" = "0" ] && [ "$_recorded_comment" != "0" ] && continue
        FW_USE_COMMENT=$_mode
        while read -r _p _t; do
            case $_p in
                ''|*[!0-9]*) continue ;;
            esac
            [ "$_p" != "$PORT" ] && [ "$_t" = "DROP" ] &&
                fw_delete_all_token "$_p" DROP
        done < "$FW_STATE_FILE"
    done
    FW_USE_COMMENT=1
    return 0
}

fw_clean() {
    if iptables_available; then
        fw_delete_own
    else
        log_msg "防火墙清理跳过: 未找到 iptables"
    fi
    rm -f "$FW_STATE_FILE" "$FW_OK_FILE"
    FW_OK=1
}

# 校验链序：自有 ACCEPT 全部在自有 DROP 之上，且 DROP 之上没有外部同端口规则
# （外部 DROP 在上会挡死服务，外部 ACCEPT 在上会绕过来源限制）。
# iptables -S 不可用时返回 2（无法校验，调用方降级为只查存在性并记日志）。
fw_order_ok() {
    _rules=$("$IPTABLES" -S INPUT 2>/dev/null) || return 2
    [ -n "$_rules" ] || return 2
    _pos=0 _drop_pos=0 _first_own=0 _foreign_before_drop=0 _accept_after_drop=0
    _old_ifs=$IFS
    IFS='
'
    # shellcheck disable=SC2086  # 按行拆分 iptables -S 输出是有意为之
    set -- $_rules
    IFS=$_old_ifs
    for _line in "$@"; do
        case $_line in
            "-A INPUT "*) ;;
            *) continue ;;
        esac
        case " $_line " in
            *" --dport $PORT "*) ;;
            *) continue ;;
        esac
        _pos=$((_pos + 1))
        _own=0
        case " $_line " in
            *" --comment $FW_COMMENT "*) _own=1 ;;
        esac
        if [ "$FW_USE_COMMENT" != "1" ]; then
            # 降级无标记模式无法区分归属，按目标粗判：DROP/私网 ACCEPT 视为自有
            case " $_line " in
                *" -j DROP "*) _own=1 ;;
                *" --dport $PORT -j ACCEPT "*) _own=1 ;;
                *" -s 10.0.0.0/8 "*" -j ACCEPT "*) _own=1 ;;
                *" -s 172.16.0.0/12 "*" -j ACCEPT "*) _own=1 ;;
                *" -s 192.168.0.0/16 "*" -j ACCEPT "*) _own=1 ;;
            esac
        fi
        if [ "$_own" = "1" ]; then
            [ "$_first_own" = "0" ] && _first_own=$_pos
            case " $_line " in
                *" -j DROP "*)
                    [ "$_drop_pos" = "0" ] && _drop_pos=$_pos
                    ;;
                *" -j ACCEPT "*)
                    if [ "$_drop_pos" != "0" ]; then
                        _accept_after_drop=1
                    fi
                    ;;
            esac
        elif [ "$_drop_pos" = "0" ]; then
            _foreign_before_drop=1
        fi
    done
    [ "$_drop_pos" != "0" ] || return 1
    [ "$_accept_after_drop" = "0" ] || return 1
    [ "$_foreign_before_drop" = "0" ] || return 1
    return 0
}

# 确保当前端口 DROP 在位（重建第一步，fail-closed：先关门再重排 ACCEPT）。
# $1=1 时强制在链首再插一条 DROP（链序被外部规则干扰时顶到其上；
# 重复 DROP 在 ACCEPT 之下无害，且只在重建时产生，不逐周期累积）。
# 带标记优先，失败降级无标记；成功时 FW_USE_COMMENT 为所用模式。
fw_ensure_drop() {
    FW_USE_COMMENT=1
    if [ "$1" = "1" ] || ! fw_check "$PORT" DROP; then
        fw_insert "$PORT" DROP && return 0
        fw_check "$PORT" DROP && return 0
    else
        return 0
    fi
    FW_USE_COMMENT=0
    if [ "$1" = "1" ] || ! fw_check "$PORT" DROP; then
        fw_insert "$PORT" DROP && return 0
        fw_check "$PORT" DROP && return 0
        return 1
    fi
    return 0
}

fw_insert_accepts() {
    local _rc _t
    # $1=ACCEPT tokens（换行分隔）；逐条插到链首（DROP 之上）并验证生效
    _rc=0
    for _t in $1; do
        if ! fw_insert "$PORT" "$_t"; then
            _rc=1
            log_msg "防火墙失败: 插入规则 $_t 端口 $PORT 失败 (comment=$FW_USE_COMMENT)"
        fi
    done
    for _t in $1; do
        if ! fw_check "$PORT" "$_t"; then
            _rc=1
            log_msg "防火墙失败: 规则 $_t 端口 $PORT 未生效"
        fi
    done
    return $_rc
}

fw_apply() {
    local _desired _accepts _stored _all_ok _t _p _order_rc _need_head_drop _mode
    if ! iptables_available; then
        FW_OK=0
        printf '0\n' > "$FW_OK_FILE" 2>/dev/null
        log_msg "防火墙失败: 未找到 iptables，端口 $PORT 无来源限制"
        return 1
    fi
    _desired=$(fw_desired_tokens)
    _accepts=$(printf '%s\n' "$_desired" | grep -v '^DROP$')
    fw_load_comment_mode
    # 已按期望完整应用且链序正确则不重建（避免守护周期里反复动规则）；
    # 链序被外部规则干扰时落入重建，把自有规则重新顶到链首。
    if [ -f "$FW_STATE_FILE" ]; then
        _stored=$(while read -r _p _t; do
            [ "$_p" = "$PORT" ] && echo "$_t"
        done < "$FW_STATE_FILE")
        if [ "$_stored" = "$_desired" ]; then
            _all_ok=1
            for _t in $_desired; do
                fw_check "$PORT" "$_t" || _all_ok=0
            done
            if [ "$_all_ok" = "1" ]; then
                fw_order_ok
                _order_rc=$?
                if [ "$_order_rc" = "0" ]; then
                    FW_OK=1
                    printf '1\n' > "$FW_OK_FILE" 2>/dev/null
                    return 0
                elif [ "$_order_rc" = "2" ]; then
                    log_msg "防火墙降级: iptables -S 不可用，无法校验链序，仅确认规则存在"
                    FW_OK=1
                    printf '1\n' > "$FW_OK_FILE" 2>/dev/null
                    return 0
                fi
                log_msg "防火墙链序被外部规则干扰，重建自有规则"
            fi
        fi
    fi
    # 重建（fail-closed）：DROP 全程在位，只删 ACCEPT 重排顺序，
    # 不存在先删净再插入的无来源限制窗口。链序异常/无法校验时
    # 先在链首补一条 DROP 顶到外部规则之上，再删旧 ACCEPT、插新 ACCEPT。
    fw_order_ok
    _order_rc=$?
    _need_head_drop=0
    [ "$_order_rc" = "0" ] || _need_head_drop=1
    if ! fw_ensure_drop "$_need_head_drop"; then
        FW_OK=0
        printf '0\n' > "$FW_OK_FILE" 2>/dev/null
        log_msg "防火墙失败: DROP 规则插入失败，端口 $PORT 无来源限制"
        return 1
    fi
    _mode=$FW_USE_COMMENT
    fw_delete_own accepts
    FW_USE_COMMENT=$_mode
    if fw_insert_accepts "$_accepts"; then
        FW_OK=1
    elif [ "$_mode" = "1" ]; then
        log_msg "防火墙降级: 带 comment 标记插入 ACCEPT 失败，改用无标记规则（清理时按状态记录删除）"
        fw_delete_own accepts
        FW_USE_COMMENT=0
        # 补无标记 DROP（带标记 DROP 已在位保护，此为状态记录一致性），
        # 再插无标记 ACCEPT 到链首（两条 DROP 之上）。
        fw_check "$PORT" DROP || fw_insert "$PORT" DROP
        _mode=0
        if fw_insert_accepts "$_accepts"; then
            FW_OK=1
        else
            FW_OK=0
        fi
    else
        FW_OK=0
    fi
    # 新端口规则就绪后才删旧端口 DROP（旧 ACCEPT 已在上面删净）
    fw_delete_stale_drops
    FW_USE_COMMENT=$_mode
    {
        printf '#comment=%s\n' "$_mode"
        for _t in $_desired; do
            printf '%s %s\n' "$PORT" "$_t"
        done
    } > "$FW_STATE_FILE.tmp.$$"
    mv "$FW_STATE_FILE.tmp.$$" "$FW_STATE_FILE" 2>/dev/null
    rm -f "$FW_STATE_FILE.tmp.$$"
    printf '%s\n' "$FW_OK" > "$FW_OK_FILE" 2>/dev/null
    if [ "$FW_OK" = "1" ]; then
        log_msg "防火墙已应用: 端口 $PORT 规则 $(printf '%s' "$_desired" | tr '\n' ' ') comment=$_mode"
    fi
    [ "$FW_OK" = "1" ]
}

# ---------- 启停内部实现（调用方持锁） ----------
stop_listener_internal() {
    # 候选监听：PID 文件/meta 精确命中的，加上孤儿扫描兜底（meta 缺失/损坏、
    # 端口已改时也不留无防火墙保护的残留监听）。返回 1 表示仍有残留。
    _candidates=$(orphan_listener_pids)
    _meta_port=""
    if read_listener_meta; then
        _meta_port=$META_PORT
    fi
    _exact=$(listener_alive "${_meta_port:-$PORT}")
    if [ -n "$_exact" ]; then
        case " $_candidates " in
            *" $_exact "*) ;;
            *) _candidates="$_candidates $_exact" ;;
        esac
    fi
    if [ -n "$_candidates" ]; then
        _children_all=""
        for _pid in $_candidates; do
            _children=$(children_of "$_pid")
            for _c in $_children; do
                case $(cmdline_of "$_c") in
                    *ftpd*) _children_all="$_children_all $_c" ;;
                esac
            done
            kill "$_pid" 2>/dev/null
        done
        for _c in $_children_all; do
            kill "$_c" 2>/dev/null
        done
        _n=0
        while [ "$_n" -lt 15 ]; do
            _alive=0
            for _pid in $_candidates $_children_all; do
                [ -d "$PROC_DIR/$_pid" ] && _alive=1
            done
            [ "$_alive" = "0" ] && break
            sleep 0.2 2>/dev/null || sleep 1
            _n=$((_n + 1))
        done
        for _pid in $_candidates; do
            if [ -d "$PROC_DIR/$_pid" ]; then
                case " $(cmdline_of "$_pid") " in
                    *" tcpsvd "*) kill -9 "$_pid" 2>/dev/null ;;
                esac
            fi
        done
        for _c in $_children_all; do
            if [ -d "$PROC_DIR/$_c" ]; then
                case $(cmdline_of "$_c") in
                    *ftpd*) kill -9 "$_c" 2>/dev/null ;;
                esac
            fi
        done
        log_msg "监听已停止: pid=$(printf '%s' "$_candidates" | tr '\n' ' ') 会话子进程=$(printf '%s' "$_children_all" | tr '\n' ' ')"
    fi
    # 报告停止前确认无残留（趁 PID/meta 还在，孤儿扫描能认旧端口监听）；
    # 有残留时保留 PID/meta，下一轮重试仍能认出旧端口监听继续清理。
    _residual=$(orphan_listener_pids)
    if [ -n "$_residual" ]; then
        log_msg "警告: 仍有残留 tcpsvd 监听 pid=$(printf '%s' "$_residual" | tr '\n' ' ')"
        return 1
    fi
    rm -f "$LISTENER_PID_FILE" "$LISTENER_META_FILE"
    return 0
}

kill_monitor_internal() {
    _pid=$(monitor_alive)
    if [ -n "$_pid" ]; then
        kill "$_pid" 2>/dev/null
        _n=0
        while [ "$_n" -lt 15 ] && [ -d "$PROC_DIR/$_pid" ]; do
            sleep 0.2 2>/dev/null || sleep 1
            _n=$((_n + 1))
        done
        if [ -n "$(monitor_alive)" ]; then
            kill -9 "$_pid" 2>/dev/null
            log_msg "monitor 未响应 TERM，已 KILL: pid=$_pid"
        fi
    fi
    rm -f "$MONITOR_PID_FILE"
    return 0
}

spawn_monitor() {
    # $1=1 时跳过等待 boot_completed（手动启动）
    if [ -n "$(monitor_alive)" ]; then
        # 唤醒守护立即复查一轮
        kill -USR1 "$(monitor_alive)" 2>/dev/null
        return 0
    fi
    rm -f "$MONITOR_PID_FILE"
    truncate_log
    if [ "$1" = "1" ]; then
        WIRELESS_SKIP_BOOT_WAIT=1 sh "$MODDIR/service.sh" monitor >> "$LOG_FILE" 2>&1 &
    else
        sh "$MODDIR/service.sh" monitor >> "$LOG_FILE" 2>&1 &
    fi
    printf '%s\n' "$!" > "$MONITOR_PID_FILE"
    log_msg "monitor 已启动: pid=$!"
    return 0
}

# reconcile 停监听并清理防火墙：停净才 fw_clean 并写目标状态/描述，
# 返回 $3（1=monitor 退出，0=继续守护）；仍有残留监听时保留防火墙
# 规则保护、写异常状态/描述并返回 0，monitor 下一轮继续重试停净，
# 绝不出现监听残留但来源限制已被清掉的裸奔状态。
# $1=停净后状态 $2=停净后描述 $3=停净后返回值
stop_and_clean() {
    if stop_listener_internal; then
        fw_clean
        write_state "$1"
        update_desc "$2"
        return "$3"
    fi
    write_state "error residual-listener"
    update_desc "[异常] 残留监听未能停止，防火墙规则已保留，等待重试 (见 log.txt)"
    log_msg "异常: 残留监听未能停止，保留防火墙规则，等待下一轮重试"
    return 0
}

# monitor 一轮复查。返回 1 表示 monitor 应退出（手动停止/配置错误且监听已停净）
reconcile() {
    if [ -f "$DISABLED_FILE" ]; then
        stop_and_clean "stopped" "[已停止] 点击操作按钮开启 (手动停止，重启不自启)" 1
        return $?
    fi
    if ! validate_config; then
        log_msg "配置错误: $ERR_MSG"
        stop_and_clean "error config" "[配置错误] $ERR_MSG" 1
        return $?
    fi
    if ! find_busybox; then
        write_state "waiting-busybox"
        update_desc "[错误] 未找到含 tcpsvd+ftpd 的 BusyBox，等待重试"
        log_msg "未找到含 tcpsvd+ftpd 的 BusyBox"
        return 0
    fi

    DISPLAY_IP=$(detect_lan_ip)
    if [ "$BIND_MODE" = "lan" ]; then
        BIND_IP=$DISPLAY_IP
        if [ -z "$BIND_IP" ]; then
            stop_and_clean "waiting-network" "[等待网络] 无局域网IP，FTP未监听 (端口$PORT $(mode_text))" 0
            return $?
        fi
    else
        BIND_IP="0.0.0.0"
        [ -n "$DISPLAY_IP" ] || DISPLAY_IP="0.0.0.0"
    fi

    if [ ! -d "$ROOT" ] || [ ! -r "$ROOT" ]; then
        log_msg "ROOT 不可读: $ROOT"
        stop_and_clean "waiting-storage" "[等待存储] ROOT 不可读: $ROOT" 0
        return $?
    fi

    # 已有监听且参数一致：只刷新防火墙与描述
    _pid=$(listener_alive "$PORT")
    if [ -n "$_pid" ] && read_listener_meta; then
        if [ "$META_IP" = "$BIND_IP" ] && [ "$META_PORT" = "$PORT" ] &&
            [ "$META_WRITE" = "$WRITE" ] && [ "$META_MAX" = "$MAX_CONN" ] &&
            [ "$META_ROOT" = "$ROOT" ]; then
            fw_apply
            write_state "running $DISPLAY_IP"
            desc_running
            return 0
        fi
        log_msg "监听参数变化 (IP/端口/配置)，重绑"
    fi

    if ! stop_listener_internal; then
        write_state "error residual-listener"
        update_desc "[异常] 残留监听未能停止，防火墙规则已保留，等待重试 (见 log.txt)"
        log_msg "异常: 旧监听残留，未启动新监听，保留防火墙规则等待重试"
        return 0
    fi
    if port_listening "$PORT"; then
        write_state "error port-occupied"
        update_desc "[启动失败] 端口 $PORT 被其他进程占用，等待重试"
        log_msg "端口 $PORT 被其他进程占用"
        return 0
    fi

    fw_apply
    if [ "$WRITE" = "1" ]; then
        "$BB" tcpsvd -vE -c "$MAX_CONN" -C 3 "$BIND_IP" "$PORT" \
            "$BB" ftpd -A -t 300 -T 3600 -v -w "$ROOT" >> "$LOG_FILE" 2>&1 &
    else
        "$BB" tcpsvd -vE -c "$MAX_CONN" -C 3 "$BIND_IP" "$PORT" \
            "$BB" ftpd -A -t 300 -T 3600 -v "$ROOT" >> "$LOG_FILE" 2>&1 &
    fi
    _pid=$!
    printf '%s\n' "$_pid" > "$LISTENER_PID_FILE"
    write_listener_meta
    sleep 1
    if [ -n "$(listener_alive "$PORT")" ] && port_listening "$PORT"; then
        write_state "running $DISPLAY_IP"
        desc_running
        log_msg "FTP 已启动: ftp://$DISPLAY_IP:$PORT bind=$BIND_IP $(mode_text) root=$ROOT bb=$BB pid=$_pid"
        return 0
    fi
    log_msg "FTP 启动失败: 监听进程退出或端口未监听 pid=$_pid"
    stop_and_clean "error listener-exit" "[启动失败] 监听进程退出，见 log.txt，等待重试" 0
    return $?
}

monitor_main() {
    printf '%s\n' "$$" > "$MONITOR_PID_FILE"
    trap 'rm -f "$MONITOR_PID_FILE"; exit 0' TERM INT
    trap ':' USR1
    truncate_log
    log_msg "monitor 启动: pid=$$"
    if [ "$WIRELESS_SKIP_BOOT_WAIT" != "1" ] && command -v getprop >/dev/null 2>&1; then
        _n=0
        while [ "$_n" -lt 60 ]; do
            [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] && break
            sleep 2
            _n=$((_n + 1))
        done
        if [ "$_n" -ge 60 ]; then
            log_msg "等待 boot_completed 超时(约120秒)，继续启动"
        fi
    fi
    while :; do
        # ftpd verbose 日志持续追加，每周期截断防无上限增长
        truncate_log
        # 尝试次数须大于空 owner 回收阈值（15），空锁残留时本轮即可回收
        if acquire_lock 20; then
            reconcile
            _rc=$?
            release_lock
            [ "$_rc" != "0" ] && break
        fi
        sleep 30 &
        wait $! 2>/dev/null
    done
    _owner=$(read_pid_file "$MONITOR_PID_FILE")
    [ "$_owner" = "$$" ] && rm -f "$MONITOR_PID_FILE"
    log_msg "monitor 退出: pid=$$"
    return 0
}

print_running_info() {
    DISPLAY_IP=$(detect_lan_ip)
    [ -n "$DISPLAY_IP" ] || DISPLAY_IP="0.0.0.0"
    load_fw_ok
    echo "状态: 运行中"
    echo "地址: ftp://$DISPLAY_IP:$PORT"
    echo "登录: anonymous（匿名，密码留空）"
    echo "模式: $(mode_text)  根目录: $ROOT"
    if [ "$FW_OK" = "1" ]; then
        if [ "$ALLOW_ALL_SOURCES" = "1" ]; then
            echo "防火墙: 已放行所有来源（ALLOW_ALL_SOURCES=1）"
        else
            echo "防火墙: 仅私网来源"
        fi
    else
        echo "防火墙: 应用失败，见 log.txt（当前无来源限制！）"
    fi
}

# ---------- 命令 ----------
boot_cmd() {
    if [ -f "$DISABLED_FILE" ]; then
        write_state "stopped"
        update_desc "[已停止] 点击操作按钮开启 (手动停止，重启不自启)"
        log_msg "开机跳过: 手动停止状态 (.disabled)"
        return 0
    fi
    if ! validate_config; then
        write_state "error config"
        update_desc "[配置错误] $ERR_MSG"
        log_msg "开机跳过: 配置错误 $ERR_MSG"
        return 0
    fi
    if [ "$AUTOSTART" != "1" ]; then
        write_state "stopped"
        update_desc "[未启用] AUTOSTART=0，点击操作按钮开启"
        log_msg "开机跳过: AUTOSTART=0"
        return 0
    fi
    if acquire_lock 50; then
        spawn_monitor 0
        release_lock
    else
        log_msg "开机启动失败: 拿不到锁"
    fi
    return 0
}

start_cmd() {
    if ! validate_config; then
        write_state "error config"
        update_desc "[配置错误] $ERR_MSG"
        echo "启动失败: 配置错误 - $ERR_MSG"
        return 1
    fi
    rm -f "$DISABLED_FILE"
    # 清掉上次残留的 waiting-*/error 状态，避免本次启动误报旧状态
    write_state "starting"
    if acquire_lock 50; then
        spawn_monitor 1
        release_lock
    else
        echo "启动失败: 拿不到锁（可能有启停操作进行中）"
        return 1
    fi
    _n=0
    while [ "$_n" -lt 10 ]; do
        if [ -n "$(listener_alive "$PORT")" ]; then
            print_running_info
            return 0
        fi
        _state=$(read_state)
        case $_state in
            waiting-network)
                echo "状态: 已启用，等待局域网 IP（暂未监听，连上 Wi-Fi/热点后自动启动）"
                echo "端口: $PORT  模式: $(mode_text)  根目录: $ROOT"
                return 0
                ;;
            waiting-storage)
                echo "状态: 已启用，等待 ROOT 可读: $ROOT"
                return 0
                ;;
            waiting-busybox)
                echo "状态: 已启用，等待含 tcpsvd+ftpd 的 BusyBox（见 log.txt）"
                return 0
                ;;
            error*)
                if [ -z "$(monitor_alive)" ]; then
                    echo "启动失败: $_state（见 log.txt 与模块描述）"
                    return 1
                fi
                ;;
        esac
        sleep 1
        _n=$((_n + 1))
    done
    if [ -n "$(monitor_alive)" ]; then
        echo "状态: 守护已启动，正在等待网络/状态刷新（见模块描述与 log.txt）"
        return 0
    fi
    echo "启动失败: monitor 未能启动（见 log.txt）"
    return 1
}

stop_cmd() {
    if ! acquire_lock 50; then
        echo "停止失败: 拿不到锁（可能有启停操作进行中）"
        return 1
    fi
    : > "$DISABLED_FILE"
    kill_monitor_internal
    if ! stop_listener_internal; then
        # 仍有残留监听：保留防火墙规则保护，不谎报已停止
        write_state "error residual-listener"
        update_desc "[停止异常] 仍有残留监听，防火墙规则已保留，见 log.txt"
        release_lock
        echo "停止异常: 仍有残留 tcpsvd 监听（见 log.txt），防火墙规则已保留保护"
        return 1
    fi
    fw_clean
    write_state "stopped"
    update_desc "[已停止] 点击操作按钮开启 (手动停止，重启不自启)"
    release_lock
    log_msg "已手动停止（.disabled 已写入，重启不自启）"
    echo "状态: 已停止（已断开监听与现有 FTP 会话，防火墙规则已清理）"
    echo "提示: 重启后不会自启，再次点「操作」开启后恢复"
    return 0
}

restart_cmd() {
    if ! acquire_lock 50; then
        echo "重启失败: 拿不到锁（可能有启停操作进行中），未执行启动"
        return 1
    fi
    kill_monitor_internal
    if ! stop_listener_internal; then
        release_lock
        echo "重启失败: 旧监听未能停净（见 log.txt），未执行启动"
        return 1
    fi
    fw_clean
    release_lock
    start_cmd
}

status_cmd() {
    _state=$(read_state)
    if [ -n "$(listener_alive "$PORT")" ]; then
        echo "STATE=running"
        print_running_info
        return 0
    fi
    if [ -n "$(monitor_alive)" ]; then
        echo "STATE=waiting"
        echo "状态: 已启用守护，当前未监听（${_state:-状态刷新中}）"
        echo "端口: $PORT  模式: $(mode_text)  根目录: $ROOT"
        return 0
    fi
    echo "STATE=stopped"
    if [ -f "$DISABLED_FILE" ]; then
        echo "状态: 已停止（手动停止，重启不自启）"
    elif [ "$AUTOSTART" != "1" ]; then
        echo "状态: 未运行（AUTOSTART=0）"
    else
        echo "状态: 未运行"
    fi
    echo "端口: $PORT  模式: $(mode_text)  根目录: $ROOT"
    return 1
}

cleanup_cmd() {
    _locked=0
    if acquire_lock 50; then
        _locked=1
    else
        log_msg "cleanup 未拿到锁，仍强制清理监听与防火墙"
    fi
    kill_monitor_internal
    if stop_listener_internal; then
        fw_clean
        _rc=0
    else
        log_msg "cleanup 后仍有残留监听，保留防火墙规则"
        _rc=1
    fi
    [ "$_locked" = "1" ] && release_lock
    rm -f "$STATE_FILE" "$MONITOR_PID_FILE" "$LISTENER_PID_FILE" \
        "$LISTENER_META_FILE"
    if [ "$_rc" = "0" ]; then
        rm -f "$FW_STATE_FILE" "$FW_OK_FILE"
        log_msg "cleanup 完成（卸载清理）"
        echo "已清理: 监听与会话已断开，防火墙规则已删除"
    else
        echo "清理异常: 仍有残留监听，防火墙规则已保留（见 log.txt）"
    fi
    return $_rc
}

if [ "$WIRELESS_LIB_ONLY" != "1" ]; then
    case ${1:-boot} in
        boot) boot_cmd ;;
        start) start_cmd ;;
        stop) stop_cmd ;;
        restart) restart_cmd ;;
        status) status_cmd ;;
        monitor) monitor_main ;;
        cleanup) cleanup_cmd ;;
        *)
            echo "用法: service.sh [boot|start|stop|restart|status|monitor|cleanup]" >&2
            exit 2
            ;;
    esac
    exit $?
fi
