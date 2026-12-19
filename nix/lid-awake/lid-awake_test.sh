#!/bin/bash
# lid-awake.sh の判定ロジックのテスト。pmset / ioreg を呼ぶ関数をすべて差し替えるので、
# 実機の電源設定には触れない。Mac 以外でも動く。
set -u
source "$(cd "$(dirname "$0")" && pwd)/lid-awake.sh"
GRACE=300
T=0; AC=1; LID=open; IDLE=0; SLEEPMIN=1; ASSERT=1; ACTIONS=""
now() { echo $T; }
on_ac() { [ $AC = 1 ]; }
lid_closed() { [ $LID = closed ]; }
idle_seconds() { echo $IDLE; }
ac_sleep_minutes() { echo $SLEEPMIN; }
has_idle_sleep_assertion() { [ $ASSERT = 1 ]; }
set_disablesleep() { ACTIONS="$ACTIONS ds$1"; }
sleep_now() { ACTIONS="$ACTIONS sleepnow"; }
log() { :; }
fail=0
check() { # name expected
    if [ "$ACTIONS" = "$2" ]; then echo "ok   $1"; else echo "FAIL $1: got '$ACTIONS' want '$2'"; fail=1; fi
    ACTIONS=""
}
reset() { held=0; closed_since=""; T=0; AC=1; LID=open; IDLE=0; ASSERT=1; ACTIONS=""; }

reset; tick; check "電源接続・蓋が開いていると disablesleep 1" " ds1"
tick; check "状態が変わらなければ pmset を呼ばない" ""
LID=closed; T=10; tick; T=300; tick; check "閉じて 290 秒ではスリープしない" ""
T=310; tick; check "閉じて 300 秒でスリープする" " ds0 sleepnow"
T=400; tick; check "スリープ後に蓋が閉じたまま起きても再スリープを重ねない" ""
LID=open; T=500; tick; check "蓋を開けると再び disablesleep 1" " ds1"
LID=closed; T=600; tick; LID=open; T=700; tick; LID=closed; T=800; tick; T=1050; tick
check "開け閉めすると猶予は閉じ直した時点から数え直す" ""
T=1100; tick; check "閉じ直してから 300 秒でスリープ" " ds0 sleepnow"

reset; tick; ACTIONS=""; LID=closed; T=10; tick; AC=0; T=60; tick
check "猶予中に電源を抜くと即スリープ" " ds0 sleepnow"
reset; tick; ACTIONS=""; AC=0; T=5; tick; check "バッテリー駆動では disablesleep 0" " ds0"
LID=closed; T=10; tick; check "バッテリーで閉じたら macOS に任せる（何もしない）" ""
AC=1; T=20; tick; check "閉じたまま電源を挿して起きても猶予を与えない" ""

reset; held=1; ASSERT=0; IDLE=59; tick; check "無操作がスリープ設定未満なら保持" ""
IDLE=60; tick; check "アイドルスリープ条件を満たすと解放" " ds0"
IDLE=0; tick; check "操作が戻ると再び保持" " ds1"
ASSERT=1; IDLE=999; tick; check "スリープを妨げる assertion があれば解放しない" ""
SLEEPMIN=0; ASSERT=0; tick; check "sleep 0（しない設定）なら解放しない" ""
exit $fail
