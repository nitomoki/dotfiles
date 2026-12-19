#!/bin/bash
# 電源接続中は、蓋を閉じてから GRACE 秒だけスリープせずに動き続け、その後スリープさせる。
# nix/darwin.nix の launchd.daemons で root のデーモンとして常駐させる（pmset disablesleep に root が要る）。
#
# 蓋を閉じた瞬間のスリープは、閉じたことを検知してからでは止められない。
# そのため「電源接続中で蓋が開いている間」は常に disablesleep 1 にしておき、
# 閉じてから GRACE 秒たったら disablesleep 0 に戻して sleepnow する。
#
# disablesleep 1 は通常のアイドルスリープも止めてしまう。そこで蓋が開いている間も、
# macOS が本来アイドルスリープする条件（無操作が sleep 設定値以上で、スリープを
# 妨げる assertion が無い）を満たしたら disablesleep 0 に戻し、判断を macOS に返す。
#
# Mac 標準の /bin/bash 3.2 で動くように書いている。

set -u

GRACE=${LIDAWAKE_GRACE:-300}
INTERVAL=${LIDAWAKE_INTERVAL:-5}

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

now() { date +%s; }

on_ac() { pmset -g ps | head -1 | awk '/AC Power/ {f=1} END {exit !f}'; }

lid_closed() {
    ioreg -r -k AppleClamshellState -d 4 |
        awk '/"AppleClamshellState"/ {s=$NF} END {exit s != "Yes"}'
}

idle_seconds() {
    ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print int($NF/1000000000); exit}'
}

ac_sleep_minutes() {
    pmset -g custom | awk '/^AC Power/ {ac=1; next} /Power:$/ {ac=0} ac && $1=="sleep" {print $2; exit}'
}

# PreventUserIdleSystemSleep には「ディスプレイが点いている間は眠らない」という
# powerd 自身の assertion も含まれるので、ディスプレイ側の assertion も見る必要はない。
has_idle_sleep_assertion() {
    pmset -g assertions |
        awk '$1=="PreventUserIdleSystemSleep" && $2>0 {f=1} END {exit !f}'
}

current_disablesleep() {
    pmset -g | awk '$1=="SleepDisabled" {v=$2} END {print v+0}'
}

set_disablesleep() { pmset -a disablesleep "$1"; }

sleep_now() { pmset sleepnow >/dev/null; }

# 蓋が開いていて電源接続中でも、macOS が本来ならアイドルスリープする状況か
idle_sleep_due() {
    local m idle
    m=$(ac_sleep_minutes)
    [ -n "$m" ] && [ "$m" -gt 0 ] || return 1
    idle=$(idle_seconds)
    [ "${idle:-0}" -ge $((m * 60)) ] || return 1
    ! has_idle_sleep_assertion
}

held=""          # 今の disablesleep の値（0/1）
closed_since=""  # 蓋が閉じたのを最初に見た時刻。猶予が無い閉じ方なら過去にずらして入れる

apply() {
    [ "$held" = "$1" ] && return
    set_disablesleep "$1"
    held=$1
    log "disablesleep $1 ($2)"
}

tick() {
    local t
    t=$(now)
    if lid_closed; then
        if [ -z "$closed_since" ]; then
            if [ "$held" = 1 ]; then
                closed_since=$t
                log "lid closed: staying awake for ${GRACE}s"
            else
                # disablesleep 0 のまま閉じた（バッテリー駆動・アイドル解放中・起動直後）
                # なら macOS がすでにスリープ済み。Power Nap などの暗転起床で 5 分起き続けないように、猶予を与えない。
                closed_since=$((t - GRACE))
            fi
        fi
        if ! on_ac; then
            if [ "$held" = 1 ]; then
                apply 0 "unplugged while lid closed"
                sleep_now
            fi
        elif [ $((t - closed_since)) -ge "$GRACE" ]; then
            if [ "$held" = 1 ]; then
                apply 0 "grace period over"
                sleep_now
            fi
        fi
    else
        [ -n "$closed_since" ] && log "lid opened"
        closed_since=""
        if ! on_ac; then
            apply 0 "on battery"
        elif idle_sleep_due; then
            apply 0 "idle sleep due"
        else
            apply 1 "on AC, lid open"
        fi
    fi
}

main() {
    held=$(current_disablesleep)
    log "start (GRACE=${GRACE}s, INTERVAL=${INTERVAL}s, disablesleep=$held)"
    trap 'set_disablesleep 0; log "stop: disablesleep 0"; exit 0' TERM INT
    while :; do
        tick
        sleep "$INTERVAL" &
        wait $!
    done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main
fi
