if [ "$1" != "manual" ] && [ "$(cat /data/adb/adblive_boot_enabled 2>/dev/null)" = "0" ]; then
    log -t adblive_guard "boot auto-start disabled, exiting"
    exit 0
fi

app_gone() {
    if [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ]; then
        return 1
    fi
    for _ in 1 2 3; do
        if pm path com.adblive.app >/dev/null 2>&1; then
            return 1
        fi
        sleep 2
    done
    return 0
}

ALLOW_FILE=/data/adb/adblive_allow_sources
ALLOW_CHAIN=adblive_src
ALLOW_STATE=/data/local/tmp/adblive_allow.applied

remove_source_guard() {
    rm -f "$ALLOW_STATE"
    PORT=$(cat /data/adb/adblive_guard_port 2>/dev/null)
    [ -n "$PORT" ] || PORT=$(getprop service.adb.tcp.port 2>/dev/null)
    for BIN in iptables ip6tables; do
        command -v "$BIN" >/dev/null 2>&1 || continue
        for P in 5555 $PORT; do
            while $BIN -w -D INPUT -p tcp --dport "$P" -j "$ALLOW_CHAIN" 2>/dev/null; do :; done
        done
        $BIN -w -F "$ALLOW_CHAIN" 2>/dev/null
        $BIN -w -X "$ALLOW_CHAIN" 2>/dev/null
    done
}

apply_family() {
    BIN="$1"; PORT="$2"; shift 2
    command -v "$BIN" >/dev/null 2>&1 || { log -t adblive_guard "source guard: $BIN not found"; return 1; }
    $BIN -w -N "$ALLOW_CHAIN" 2>/dev/null
    if ! $BIN -w -S "$ALLOW_CHAIN" >/dev/null 2>&1; then
        log -t adblive_guard "source guard: cannot create chain ($BIN)"
        return 1
    fi
    $BIN -w -F "$ALLOW_CHAIN" 2>/dev/null
    $BIN -w -A "$ALLOW_CHAIN" -i lo -j ACCEPT 2>/dev/null
    $BIN -w -A "$ALLOW_CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null
    OK=0
    for SRC in "$@"; do
        if $BIN -w -A "$ALLOW_CHAIN" -s "$SRC" -j ACCEPT 2>/dev/null; then
            OK=$((OK + 1))
        else
            log -t adblive_guard "source guard: invalid source $SRC for $BIN, skipped"
        fi
    done
    if [ "$OK" = "0" ]; then
        $BIN -w -F "$ALLOW_CHAIN" 2>/dev/null
        $BIN -w -X "$ALLOW_CHAIN" 2>/dev/null
        return 1
    fi
    $BIN -w -A "$ALLOW_CHAIN" -j DROP 2>/dev/null
    while $BIN -w -D INPUT -p tcp --dport "$PORT" -j "$ALLOW_CHAIN" 2>/dev/null; do :; done
    if ! $BIN -w -I INPUT 1 -p tcp --dport "$PORT" -j "$ALLOW_CHAIN" 2>/dev/null; then
        log -t adblive_guard "source guard: failed to install INPUT jump ($BIN)"
        return 1
    fi
    return 0
}

apply_source_guard() {
    PORT="$1"
    if [ ! -f "$ALLOW_FILE" ]; then
        remove_source_guard
        return
    fi
    V4=""; V6=""
    for SRC in $(sed 's/#.*//' "$ALLOW_FILE" 2>/dev/null | tr -d '\r' | tr ' \t' '\n' | sed '/^$/d'); do
        case "$SRC" in
            *:*) V6="$V6 $SRC" ;;
            *)   V4="$V4 $SRC" ;;
        esac
    done
    if [ -z "$V4$V6" ]; then
        remove_source_guard
        return
    fi
    SIG="$PORT|v4:$V4|v6:$V6"
    if [ "$(cat "$ALLOW_STATE" 2>/dev/null)" = "$SIG" ]; then
        OK=1
        if [ -n "$V4" ]; then
            if ! command -v iptables >/dev/null 2>&1 || ! iptables -w -C INPUT -p tcp --dport "$PORT" -j "$ALLOW_CHAIN" 2>/dev/null; then OK=0; fi
        fi
        if [ -n "$V6" ]; then
            if ! command -v ip6tables >/dev/null 2>&1 || ! ip6tables -w -C INPUT -p tcp --dport "$PORT" -j "$ALLOW_CHAIN" 2>/dev/null; then OK=0; fi
        fi
        [ "$OK" = "1" ] && return
    fi
    R4=0; R6=0
    if [ -n "$V4" ]; then
        apply_family iptables "$PORT" $V4 && R4=1
    else
        if command -v iptables >/dev/null 2>&1; then
            while iptables -w -D INPUT -p tcp --dport "$PORT" -j "$ALLOW_CHAIN" 2>/dev/null; do :; done
            iptables -w -F "$ALLOW_CHAIN" 2>/dev/null
            iptables -w -X "$ALLOW_CHAIN" 2>/dev/null
        fi
    fi
    if [ -n "$V6" ]; then
        apply_family ip6tables "$PORT" $V6 && R6=1
    else
        if command -v ip6tables >/dev/null 2>&1; then
            while ip6tables -w -D INPUT -p tcp --dport "$PORT" -j "$ALLOW_CHAIN" 2>/dev/null; do :; done
            ip6tables -w -F "$ALLOW_CHAIN" 2>/dev/null
            ip6tables -w -X "$ALLOW_CHAIN" 2>/dev/null
        fi
    fi
    if [ "$R4" = "1" ] || [ "$R6" = "1" ]; then
        echo "$SIG" > "$ALLOW_STATE"
        log -t adblive_guard "source guard active on port $PORT (v4=$R4 v6=$R6)"
    else
        rm -f "$ALLOW_STATE"
        log -t adblive_guard "source guard: no rule applied (missing iptables or all entries invalid)"
    fi
}

release_fixed_port() {
    OUR_PORT=$(cat /data/adb/adblive_guard_port 2>/dev/null)
    [ -n "$OUR_PORT" ] || return
    CUR=$(getprop service.adb.tcp.port 2>/dev/null)
    [ "$CUR" = "$OUR_PORT" ] || return
    [ "$CUR" = "5555" ] || return
    setprop service.adb.tcp.port 0 2>/dev/null
    stop adbd 2>/dev/null
    start adbd 2>/dev/null
    log -t adblive_guard "released fixed port $OUR_PORT"
}

release_wifi_setting() {
    # 模块（system_server 里的盾）对"盾是否关闭"有 5s 缓存：刚删掉 armed 文件后，
    # 我们自己的 settings 写入仍可能被自己的盾拦掉。所以重试到真写进去为止。
    i=0
    while [ $i -lt 10 ]; do
        [ "$(settings get global adb_wifi_enabled 2>/dev/null)" = "0" ] && return
        settings put global adb_wifi_enabled 0 2>/dev/null
        sleep 2
        i=$((i+1))
    done
    log -t adblive_guard "restored adb_wifi_enabled=0"
}

cleanup_guard() {
    # 清掉旧版本可能留下的 inotifyd 监视进程（只删 PID 文件不杀进程会残留）
    W=$(cat /data/local/tmp/adblive_guard.watch 2>/dev/null)
    [ -n "$W" ] && kill -9 "$W" 2>/dev/null
    pkill -9 -f '[a]dblive_uninstalled' 2>/dev/null
    # 先拆盾：armed 时盾会拦掉非本应用的写入，下面恢复设置会被自己拦
    rm -f /data/system/adblive_shield_armed /data/local/tmp/adblive_shield_armed /data/adb/adblive_shield_armed
    release_fixed_port
    remove_source_guard
    release_wifi_setting
    rm -f /data/adb/service.d/99_adblive_guard.sh
    rm -f /data/system/adblive_shield_off /data/local/tmp/adblive_shield_off /data/adb/adblive_shield_off
    rm -f /data/local/tmp/adblive_b64.tmp
    rm -f /data/adb/adblive_boot_enabled
    rm -f /data/adb/adblive_guard_port /data/adb/adblive_guard_disabled
    rm -f /data/local/tmp/adblive_guard.pid
    rm -rf /data/local/tmp/adblive_guard.lock
    rm -f /data/adb/adblive_user_disabled_adb
    rm -f /data/local/tmp/adblive_uninstalled.sh /data/local/tmp/adblive_guard.watch
}

guard_alive() {
    p="$1"
    [ -n "$p" ] || return 1
    kill -0 "$p" 2>/dev/null || return 1
    grep -q '99_adblive_guard\.sh' "/proc/$p/cmdline" 2>/dev/null || return 1
    grep -q '^State:[[:space:]]*Z' "/proc/$p/status" 2>/dev/null && return 1
    return 0
}

if [ "$1" != "apply-once" ]; then
    LOCKDIR=/data/local/tmp/adblive_guard.lock
    if ! mkdir $LOCKDIR 2>/dev/null; then
        if [ -f $LOCKDIR/pid ] && guard_alive "$(cat $LOCKDIR/pid 2>/dev/null)"; then
            log -t adblive_guard "another instance running, exiting"
            exit 0
        fi
        rm -rf $LOCKDIR 2>/dev/null
        mkdir $LOCKDIR 2>/dev/null || exit 0
    fi
    echo $$ > $LOCKDIR/pid
    trap 'rm -rf $LOCKDIR' EXIT

    if [ -f /data/local/tmp/adblive_guard.pid ]; then
        OLD=$(cat /data/local/tmp/adblive_guard.pid 2>/dev/null)
        if guard_alive "$OLD"; then
            exit 0
        fi
    fi

    echo $$ > /data/local/tmp/adblive_guard.pid
    echo $$ > /sys/fs/cgroup/system/cgroup.procs 2>/dev/null
    echo $$ > /sys/fs/cgroup/cgroup.procs 2>/dev/null
    echo -1000 > /proc/$$/oom_score_adj 2>/dev/null
    renice -n -20 -p $$ >/dev/null 2>&1
fi

# 卸载检测：靠 restore() 里的 app_gone() 轮询（最长 10s）。
# 曾经用 inotifyd 做"事件驱动卸载自毁"，但实测两条都不成立，已移除：
#   1) 从 App 命名空间起的 inotifyd 收不到自己数据目录被删的事件（数据目录是 bind mount）；
#   2) 它是个 root 常驻进程，cleanup_guard() 只删 PID 文件不杀进程，反倒会留下僵尸 inotifyd。
# 旧版本留下的 inotifyd 在这里顺手清掉。

restore() {
    if [ -f /data/adb/adblive_guard_disabled ]; then
        log -t adblive_guard "disabled, exiting"
        exit 0
    fi
    if [ -f /data/data/com.adblive.app/files/guard_stop ]; then
        log -t adblive_guard "stop signal found, self-cleanup"
        cleanup_guard
        exit 0
    fi
    if app_gone; then
        log -t adblive_guard "app uninstalled, cleaning up"
        rm -f "$ALLOW_FILE"
        cleanup_guard
        exit 0
    fi
    if [ -f /data/adb/adblive_user_disabled_adb ]; then
        remove_source_guard
        return
    fi
    PORT=$(getprop service.adb.tcp.port 2>/dev/null)
    [ -f /data/adb/adblive_guard_port ] && PORT=$(cat /data/adb/adblive_guard_port 2>/dev/null)
    [ -z "$PORT" ] && PORT=5555
    apply_source_guard "$PORT"
    if [ "$(settings get global adb_wifi_enabled 2>/dev/null)" != "1" ]; then
        settings put global adb_wifi_enabled 1 2>/dev/null
        log -t adblive_guard "re-enabled adb_wifi_enabled"
    fi
    NEED_RESTART=0
    if ! pidof adbd >/dev/null 2>&1; then
        NEED_RESTART=1
    elif [ "$(getprop service.adb.tcp.port 2>/dev/null)" != "$PORT" ]; then
        setprop service.adb.tcp.port $PORT
        NEED_RESTART=1
    fi
    if [ "$NEED_RESTART" = "1" ]; then
        stop adbd 2>/dev/null
        start adbd 2>/dev/null
        log -t adblive_guard "restarted adbd on port $PORT"
        sleep 3
    fi
}

if [ "$1" = "apply-once" ]; then
    restore
    exit 0
fi

while true; do
    restore
    sleep 10
done
