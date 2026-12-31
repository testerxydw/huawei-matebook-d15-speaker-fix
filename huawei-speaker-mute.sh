#!/bin/bash
# 华为 MateBook HWSP0001 功放最小化控制脚本
#
# 功能（3 项，均围绕耳机插孔事件联动）：
#   1) 插耳机 → 写功放 0x58/0x5B 寄存器 0x01 = 0x00 → 扬声器不出声
#   2) 拔耳机 → 写功放 0x58/0x5B 寄存器 0x01 = 0x69 → 扬声器出声
#   3) 插耳机 → 设 es8316 差分路由 Differential Mux='lin2-rin2'
#      （UCM 默认 lin1-rin1 会静音耳机麦；本机实测信号在 lin2-rin2）
#
# 关于"扬声器+耳机同时出声"：不会发生。插耳机时功放被静音(0x00)，
# 扬声器物理无输出；耳机声音由 codec HP 通道独立驱动，与功放无关。
#
# AMP_SETTLE_DELAY：jack 变化后延迟再写 I2C，避开内核 DAPM 操作
# HP 电源域的竞争窗口，防止 codec jack-detect 锁死。

AMP_SETTLE_DELAY=${AMP_SETTLE_DELAY:-1.5}

# 探测 I2C 总线号（功放挂载在 HWSP0001:00）
# /sys/bus/i2c/devices/i2c-HWSP0001:00 是目录，其下有 name 文件
# 设备节点形如 /sys/bus/i2c/devices/4-0058（总线号-地址）
detect_i2c_bus() {
    local f
    # 方法1：通过 HWSP0001:00 别名找同名目录
    if [ -d /sys/bus/i2c/devices/i2c-HWSP0001:00 ]; then
        for f in /sys/bus/i2c/devices/*-0058; do
            [ -d "$f" ] || continue
            local bus=${f##*/}      # 4-0058
            bus=${bus%%-*}           # 4
            [ -n "$bus" ] && { echo "$bus"; return 0; }
        done
    fi
    # 方法2：直接探测哪些总线能读到 0x58
    local b
    for b in 0 1 2 3 4 5 6 7 8 9 10 11; do
        i2cget -y -f "$b" 0x58 0x01 >/dev/null 2>&1 && { echo "$b"; return 0; }
    done
    echo 0
}
I2C_BUS=${I2C_BUS:-$(detect_i2c_bus)}

# DMI 识别：BoF-XX 由 BIOS 管 GPIO，用户态不要碰
NEEDS_GPIO=1
_product=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)
_board=$(cat /sys/class/dmi/id/board_name 2>/dev/null || true)
case "${_product:-$_board}" in
    BoF*) NEEDS_GPIO=0 ;;
esac

# 探测 input event 耳机插孔设备
# 判定依据：sysfs capabilities/sw 的 bit2(SW_HEADPHONE_INSERT)=1。
# 找不到时输出空（调用方跳过监听）——绝不硬编码 event* 编号：input 设备
# 编号会随声卡加载/卸载漂移，硬编码会监听到错误设备或已删除设备（
# 已删除设备的 fd 会让 select 立即返回 + read 报 ENODEV，导致 100% CPU 忙循环）。
detect_input_jack_dev() {
    local d real sw
    for d in /dev/input/event*; do
        [ -r "$d" ] || continue
        # eventX 与 inputY 编号可能错位（实测 event10 ↔ input23），
        # 必须通过 symlink 解析真实 input 节点再读能力位。
        real=$(readlink -f "/sys/class/input/$(basename "$d")" 2>/dev/null) || continue
        sw=$(cat "${real%/event*}/capabilities/sw" 2>/dev/null)
        if [ -n "$sw" ] && [ $((0x$sw & 0x04)) -ne 0 ]; then
            echo "$d"; return 0
        fi
    done
    for d in /dev/input/by-path/*Headset*; do [ -r "$d" ] && { readlink -f "$d"; return 0; }; done
    echo ""
}
JACK_INPUT_DEV=$(detect_input_jack_dev)

# 核心：写功放 0x01 使能寄存器（mode 1=出声 0x69 / 0=静音 0x00）
# 两个地址 0x58 0x5B 都写，带读回验证
set_amp() {
    local mode=$1
    local expected="0x69"; [ "$mode" = "0" ] && expected="0x00"
    local addr attempts actual ok
    for addr in 0x58 0x5B; do
        ok=0
        for attempts in 1 2 3; do
            i2cset -y -f "$I2C_BUS" "$addr" 0x01 "$expected" 2>/dev/null || true
            actual=$(i2cget -y -f "$I2C_BUS" "$addr" 0x01 2>/dev/null)
            [ "$actual" = "$expected" ] && { ok=1; break; }
            sleep 0.15
        done
    done
    [ "$ok" = "1" ] && return 0
    echo "[$(date '+%F %T')] set_amp($mode): 写入失败 (期望 $expected, 0x58=$actual)" >&2
    return 1
}

# ---- 耳机麦克风差分路由修复（es8316） ----
# 根因：耳机麦信号实际在 lin2-rin2（Mux=1），UCM 默认配成 lin1-rin1（Mux=0）→ 静音。
# 在插耳机时强制设回正确路由，并作为 UCM 在开机/插拔时覆盖（alsa-store 被 UCM 重置）的
# 最后一道防线。控件名随编解码器而异：找不到控件时静默跳过，绝不影响功放静音核心功能。
# 注意：Differential Mux / Digital Mic Mux 是"非 simple"控件，只能用 amixer cget/cset
#       探测与设置，scontrols 里查不到，不能用 scontrols 做存在性判断。
HP_MIC_DIFF_MUX=${HP_MIC_DIFF_MUX:-lin2-rin2}

# 探测含目标字样的 ALSA 控件所在声卡号（默认 0）。用 cget 而非 scontrols。
detect_alsa_card() {
    local c
    for c in 0 1 2 3; do
        amixer -c "$c" cget name='Differential Mux' >/dev/null 2>&1 && { echo "$c"; return 0; }
    done
    echo 0
}
ALSA_CARD=${ALSA_CARD:-$(detect_alsa_card)}

# ---- 音频 profile / 默认 sink 切换 ----
# 本机 UCM 把扬声器和耳机做成两个 profile。DDE 的自动端口切换在此 UCM 上会把
# 已拔出的 Headphones 端口仍当成默认端口，并报 "Invalid card port name: [Out] Speaker"，
# 导致拔耳机后停在 Headphones profile、Speaker Switch 关闭。因此由本脚本在插拔时
# 直接设置 codec 开关与默认 sink（运行期不切 profile）。服务以 root 运行，pactl 需
# 转发到桌面用户的音频会话。
PULSE_CARD=alsa_card.pci-0000_00_1f.3-platform-sof-essx8336
HP_SINK=alsa_output.pci-0000_00_1f.3-platform-sof-essx8336.HiFi__Headphones__sink

desktop_pulse() {
    local p uid user
    for p in /run/user/*; do
        uid=${p##*/}
        [ "$uid" -gt 0 ] 2>/dev/null || continue
        [ -S "$p/pulse/native" ] || continue
        user=$(id -nu "$uid" 2>/dev/null) || continue
        runuser -u "$user" -- env XDG_RUNTIME_DIR="$p" \
            PULSE_SERVER="unix:$p/pulse/native" "$@"
        return $?
    done
    return 1
}

# 固定使用 Headphones profile：扬声器/耳机由 codec 的 Speaker/Headphone Switch
# 决定。运行期不做 profile 切换，避免 DDE/WirePlumber 反复回退默认 sink；这里只
# 确保默认输出始终是模拟声卡（PCM0）。
switch_profile() {
    local i id
    for i in 1 2 3 4 5 6 7 8 9 10; do
        desktop_pulse pactl set-default-sink "$HP_SINK" >/dev/null 2>&1 && break
        sleep 0.3
    done
    while read -r id; do
        [ -n "$id" ] && desktop_pulse pactl move-sink-input "$id" "$HP_SINK" >/dev/null 2>&1
    done < <(desktop_pulse pactl list short sink-inputs 2>/dev/null | awk '{print $1}')
    return 0
}

# 读取 UCM 生成的卡片 profile 名（按关键字匹配 Headphones / Speaker）。
get_card_profile() {
    desktop_pulse env LC_ALL=C pactl list cards 2>/dev/null \
        | sed -n 's/^\t\t\(HiFi[^:]*\): .*/\1/p' \
        | grep -F "$1" | head -n 1
}

get_active_profile() {
    desktop_pulse env LC_ALL=C pactl list cards 2>/dev/null \
        | sed -n 's/^\tActive Profile: //p' | head -n 1
}

# 开机且耳机已插入时，复现 DDE 的“切扬声器→切回耳机”动作。
# 实测仅直接 cset Headphone/Speaker Switch 时，冷启动后耳机无声，必须在桌面里
# 切一次输出（本质是切换 UCM card profile，触发 PCM/DAPM 重新配置）才有声。
# 仅在开机对齐阶段调用（此时尚无音频流），避免运行期插拔打断播放。
cycle_headphone_profile() {
    local hp_prof spk_prof cur i
    hp_prof=$(get_card_profile Headphones)
    [ -n "$hp_prof" ] || return 1
    spk_prof=$(get_card_profile Speaker)
    cur=$(get_active_profile)
    if [ -n "$spk_prof" ] && [ "$cur" != "$spk_prof" ]; then
        desktop_pulse pactl set-card-profile "$PULSE_CARD" "$spk_prof" >/dev/null 2>&1 || true
        sleep 0.7
    fi
    desktop_pulse pactl set-card-profile "$PULSE_CARD" "$hp_prof" >/dev/null 2>&1 || return 1
    for i in $(seq 1 20); do
        desktop_pulse pactl list short sinks 2>/dev/null | awk '{print $2}' | grep -qx "$HP_SINK" && break
        sleep 0.3
    done
    return 0
}

# 控件存在性探测 + 设置。控件名固定为 'Differential Mux' / 'Digital Mic Mux'
# （es8316 上即此名，其他编解码器若无此控件则 cget 失败、静默跳过）。
set_hp_mic_route() {
    # 控件不存在则跳过（非 es8316 或不支持）
    amixer -c "$ALSA_CARD" cget name='Differential Mux' >/dev/null 2>&1 || {
        echo "[$(date '+%F %T')] 未找到 Differential Mux 控件（声卡=$ALSA_CARD），跳过耳机麦路由修复" >&2
        return 0
    }
    amixer -c "$ALSA_CARD" cset name='Differential Mux' "$HP_MIC_DIFF_MUX" >/dev/null 2>&1 || true
    # Digital Mic Mux='dmic disable' 才不静音耳机麦（其余值会静音）；无此控件则忽略
    amixer -c "$ALSA_CARD" cget name='Digital Mic Mux' >/dev/null 2>&1 && \
        amixer -c "$ALSA_CARD" cset name='Digital Mic Mux' 'dmic disable' >/dev/null 2>&1 || true
    echo "[$(date '+%F %T')] 耳机麦路由：Differential Mux='$HP_MIC_DIFF_MUX' (声卡=$ALSA_CARD)" >&2
}

# ---- 命令行子命令（手动控制；无参数时进入常驻监听） ----
# 用途：jack 检测卡死等导致未能自动切换时的手动兜底。
#   speaker   → 切扬声器（Headphone Switch=off, Speaker Switch=on, 功放=0x69）
#   headphone → 切耳机（Headphone Switch=on, Speaker Switch=off, 功放=0x00）
#   mute      → 仅功放静音（扬声器不出声）
#   unmute    → 仅功放解静音（扬声器出声）
#   status    → 打印 jack / 开关 / 功放寄存器状态
codec_set_output() {
    local spk hp
    if [ "$1" = "speaker" ]; then spk=on; hp=off; else spk=off; hp=on; fi
    switch_profile "$1"
    amixer -c "$ALSA_CARD" cset name='Speaker Switch'   "$spk" >/dev/null 2>&1 || true
    amixer -c "$ALSA_CARD" cset name='Headphone Switch' "$hp"  >/dev/null 2>&1 || true
}

print_status() {
    local jid jack spk hp a58 a5b
    jid=$(amixer -c "$ALSA_CARD" controls 2>/dev/null | sed -n "s/^numid=\([0-9]*\),.*name='Headphone Jack'.*/\1/p" | head -1)
    jack=$( [ -n "$jid" ] && amixer -c "$ALSA_CARD" cget numid="$jid" 2>/dev/null | sed -n 's/.*values=//p' | tail -1 )
    spk=$(amixer -c "$ALSA_CARD" cget name='Speaker Switch'  2>/dev/null | sed -n 's/.*values=//p' | tail -1)
    hp=$(amixer -c "$ALSA_CARD" cget name='Headphone Switch' 2>/dev/null | sed -n 's/.*values=//p' | tail -1)
    a58=$(i2cget -y -f "$I2C_BUS" 0x58 0x01 2>/dev/null || echo 'n/a')
    a5b=$(i2cget -y -f "$I2C_BUS" 0x5B 0x01 2>/dev/null || echo 'n/a')
    printf 'Jack(Headphone)  : %s\n' "${jack:-?}"
    printf 'Speaker Switch   : %s\n' "${spk:-?}"
    printf 'Headphone Switch : %s\n' "${hp:-?}"
    printf 'Amp 0x58 reg0x01 : %s   (0x00=静音/扬声器不响, 0x69=出声)\n' "$a58"
    printf 'Amp 0x5B reg0x01 : %s\n' "$a5b"
    printf 'I2C_BUS=%s  ALSA_CARD=%s\n' "$I2C_BUS" "$ALSA_CARD"
}

case "${1:-}" in
    speaker)
        codec_set_output speaker; set_amp 1
        echo "已切换到扬声器（Headphone Switch=off, Speaker Switch=on, 功放=0x69）"; exit 0 ;;
    headphone)
        codec_set_output headphone; set_amp 0; set_hp_mic_route
        echo "已切换到耳机（Headphone Switch=on, Speaker Switch=off, 功放=0x00 扬声器静音）"; exit 0 ;;
    mute)
        set_amp 0; echo "功放已静音（扬声器不出声）"; exit 0 ;;
    unmute)
        set_amp 1; echo "功放已解除静音（扬声器出声）"; exit 0 ;;
    status)
        print_status; exit 0 ;;
    "")
        : ;;   # 无参数：进入常驻监听
    *)
        echo "用法: $0 [speaker|headphone|status|mute|unmute]" >&2; exit 2 ;;
esac

# ---- SOF wedge 看门狗：检测 IPC 超时，仅通知用户手动重启（不自动重启） ----
# 服务以 root 运行，notify-send 需发到登录用户的 DBUS 会话。
# 用 /run 哨兵保证每次启动只通知一次；用户重启后若再 wedge 会再通知。
WEDGE_NOTIFY=${WEDGE_NOTIFY:-1}
WEDGE_NOTIFY_FLAG=/run/sof-wedge-notified

notify_user() {
    local title="$1" body="$2" uid bus user
    for p in /run/user/*; do
        uid=${p##*/}
        [ "$uid" -gt 0 ] 2>/dev/null || continue
        bus="$p/bus"; user=$(id -nu "$uid" 2>/dev/null) || continue
        sudo -u "$user" DBUS_SESSION_BUS_ADDRESS="unix:path=$bus" \
            DISPLAY=:0 notify-send -u critical "$title" "$body" 2>/dev/null && break
    done
}

wedge_watchdog() {
    [ "$WEDGE_NOTIFY" = "1" ] || return 0
    [ -e "$WEDGE_NOTIFY_FLAG" ] && return 0
    if dmesg 2>/dev/null | grep -qE 'sof[-_].*(ipc.*timeout|ipc failed)|ASoC error \(-110\)'; then
        touch "$WEDGE_NOTIFY_FLAG"
        notify_user "音频固件卡死" \
            "检测到 SOF IPC 超时，音频已失效。请手动重启系统以恢复声音。"
    fi
}

wedge_watchdog_loop() {
    while true; do
        sleep 30
        wedge_watchdog
    done
}

# GPIO 供电（仅老机型）
[ "$NEEDS_GPIO" = "1" ] && [ -n "$GPIO_LINE" ] && {
    gpioset -c "$GPIOCHIP" "$GPIO_LINE"=1 2>/dev/null &
    sleep 0.5
}

# codec 寄存器 0x4F 的 bit2(HP_NOT_INSERTED) 是插孔状态旁路源：
# bit2=0(0x20/0x22)=插入，bit2=1(0x24)=拔出。经 regmap debugfs 读取（走 regmap
# 锁，安全）。当 es8316 的 GPIO IRQ 未触发导致 input EV_SW 不更新时，用它兜底。
read_codec_jack_state() {
    local v
    v=$(awk '$1=="4f:"{print $2; exit}' \
        /sys/kernel/debug/regmap/i2c-ESSX8336:00/registers 2>/dev/null)
    [ -n "$v" ] && [ "$v" != "00" ] || return 1
    if [ $((16#$v & 4)) -ne 0 ]; then echo off; else echo on; fi
}

# 初始状态：优先从 codec 0x4F 读真实插孔状态；读不到时回退到 input event
# 设备的 SW_HEADPHONE_INSERT（不能依赖功放寄存器反推：BIOS 可能给半初始化值）。
read_initial_jack_state() {
    local _c
    if _c=$(read_codec_jack_state); then
        echo "$_c"
        return 0
    fi
    python3 - "$JACK_INPUT_DEV" <<'PYEOF'
import sys, os, fcntl, struct
dev = sys.argv[1]
EVIOCGSW = 0x8018451b  # _IOR('E', 0x1b, 32 bytes)
try:
    f = os.open(dev, os.O_RDONLY)
    buf = bytearray(32)
    fcntl.ioctl(f, EVIOCGSW, buf)
    os.close(f)
    # SW_HEADPHONE_INSERT = bit 2
    if buf[0] & 0x04:
        print("on")
    else:
        print("off")
except Exception:
    print("off")
PYEOF
}

PREV=$(read_initial_jack_state)
if [ "$PREV" = "on" ]; then
    _init_target=0
else
    _init_target=1
fi

# 强制对齐功放状态：无论 BIOS 给的初始值是什么（可能是半初始化 0x38），
# 都重写一次为期望值，避免右声道未开等问题。
# 不加 sleep，开机时无 DAPM 竞争。
set_amp "$_init_target" >/dev/null 2>&1
# 开机即应用耳机麦路由（覆盖 UCM 在开机阶段对 alsa-store 的重置）
set_hp_mic_route
echo "[$(date '+%F %T')] 启动：I2C_BUS=$I2C_BUS  NEEDS_GPIO=$NEEDS_GPIO  INPUT=$JACK_INPUT_DEV  jack=$PREV  功放已对齐→$_init_target" >&2

# 开机时桌面会话/PipeWire 可能尚未就绪：后台重试对齐 profile（最多约 60 秒）。
# 若开机时耳机已插入，还需等卡片/桌面会话就绪后做一次 Speaker→Headphones 的
# profile 切换，复现桌面手动切换才能让耳机出声的已知有效路径。
(
    _ready=0
    for _i in $(seq 1 30); do
        if desktop_pulse pactl info >/dev/null 2>&1 \
           && [ -n "$(get_card_profile Headphones)" ]; then
            _ready=1; break
        fi
        sleep 2
    done
    [ "$_ready" = 1 ] || exit 0
    # 给 DDE（dde-session-daemon）留出恢复卡片配置的时间，避免与其竞争
    sleep 2
    _align_mode=headphone; [ "$(read_initial_jack_state)" = "on" ] || _align_mode=speaker
    if [ "$_align_mode" = "headphone" ]; then
        if cycle_headphone_profile; then
            echo "[$(date '+%F %T')] 开机耳机已插入：已切换 Speaker→Headphones profile 重新对齐输出" >&2
        else
            echo "[$(date '+%F %T')] 警告：开机 profile 切换失败，退回直接设置开关" >&2
        fi
        set_hp_mic_route
    fi
    codec_set_output "$_align_mode"
    echo "[$(date '+%F %T')] 开机输出对齐完成：$_align_mode" >&2
) &

# 启动 wedge 看门狗（后台轮询，仅通知不重启）
wedge_watchdog_loop & WEDGE_PID=$!

cleanup() {
    [ -n "$WEDGE_PID" ] && kill "$WEDGE_PID" 2>/dev/null
    [ "$NEEDS_GPIO" = "1" ] && pkill -9 -f "gpioset -c ${GPIOCHIP}.*${GPIO_LINE}" 2>/dev/null
    exit 0
}
trap cleanup TERM INT

# ---- 主循环：Python 监听 input event + 轮询 codec 0x4F，回调 shell 写功放 ----
# 用进程替换 < <() 避免 subshell 丢变量
# 两路状态源：EV_SW 事件为主；es8316 的 GPIO IRQ 偶发不触发时，EV_SW 会停留在
# 旧值（实测本 boot IRQ 计数为 0、拔耳机后 SW 仍为 on），因此并行轮询 codec
# 0x4F 的 bit2 作为兜底。无任何可用源（声卡未加载/失败）时跳过监听；
# 设备被移除时 Python 会退出，同样落到轮询兜底。
if { [ -z "$JACK_INPUT_DEV" ] || [ ! -e "$JACK_INPUT_DEV" ]; } && ! read_codec_jack_state >/dev/null; then
    echo "[$(date '+%F %T')] 未找到耳机 jack 设备且 codec 0x4F 不可读（声卡可能未就绪），跳过监听" >&2
else
while read -r _marker state _rest; do
    [ "$_marker" = "JACK_STATE" ] || continue
    [ "$state" = "$PREV" ] && continue
    sleep "$AMP_SETTLE_DELAY"
    if [ "$state" = "on" ]; then
        set_amp 0 && echo "[$(date '+%F %T')] 插耳机：扬声器静音 (功放=0x00)" >&2
        codec_set_output headphone
        # 插耳机时强制校正差分路由，防御 PipeWire/UCM 在插拔瞬间重置
        set_hp_mic_route
    else
        codec_set_output speaker
        set_amp 1 && echo "[$(date '+%F %T')] 拔耳机：扬声器出声 (功放=0x69)" >&2
    fi
    PREV="$state"
done < <(
python3 - "${JACK_INPUT_DEV:-}" <<'PYEOF'
import sys, os, struct, select, fcntl, time
dev = sys.argv[1] if len(sys.argv) > 1 else ""
fmt, ev, sw = "=qqHHi", 0x05, 0x02
sz = struct.calcsize(fmt)
EVIOCGSW = 0x8018451b
REG_PATH = "/sys/kernel/debug/regmap/i2c-ESSX8336:00/registers"

def codec_state():
    try:
        with open(REG_PATH, "r") as rf:
            for line in rf:
                if line.startswith("4f:"):
                    v = int(line.split(":", 1)[1].strip(), 16)
                    if v == 0:
                        return None  # powered-down/reset，视为不可用
                    return "off" if (v & 0x04) else "on"
    except Exception:
        pass
    return None

def input_state(fd):
    try:
        buf = bytearray(32)
        fcntl.ioctl(fd, EVIOCGSW, buf)
        return "on" if (buf[0] & 0x04) else "off"
    except Exception:
        return None

f = None
if dev and os.access(dev, os.R_OK):
    try:
        # 用 os.open + os.read（无缓冲）而非 open/f.read（带缓冲）。
        # 带缓冲的 open 会在 select 唤醒后一次性读入多个 input_event 到
        # Python 缓冲，但 select 只监控底层 fd，缓冲内剩余事件不被感知，
        # 导致拔耳机事件延迟到下次插入时才被处理（扬声器无法及时出声）。
        f = os.open(dev, os.O_RDONLY)
    except Exception:
        f = None

last_codec = codec_state()
last_emit = last_codec
if last_emit is None and f is not None:
    last_emit = input_state(f)
if f is None and last_codec is None:
    print("ERR no jack source (dev=%s)" % dev, file=sys.stderr)
    sys.exit(1)

while True:
    r = []
    if f is not None:
        try:
            # 1s 超时用于轮询 codec 0x4F；fd 失效（设备移除）时 select 立即
            # 返回/抛错，转由 codec 轮询继续或交给 shell 兜底。
            r, _, _ = select.select([f], [], [], 1.0)
        except InterruptedError:
            continue
        except Exception:
            f = None
            r = []
    else:
        time.sleep(1.0)
    if r:
        try:
            d = os.read(f, sz)
            if not d:
                f = None  # EOF / 设备移除，继续仅靠 codec 轮询
            elif len(d) >= sz:
                _, _, t, c, v = struct.unpack(fmt, d)
                if t == ev and c == sw:
                    s = "on" if v == 1 else "off"
                    if s != last_emit:
                        last_emit = s
                        sys.stdout.write("JACK_STATE %s\n" % s)
                        sys.stdout.flush()
        except OSError:
            f = None  # ENODEV/EIO（设备已删除）
    c = codec_state()
    if c is not None:
        if last_codec is not None and c != last_codec and c != last_emit:
            last_emit = c
            sys.stdout.write("JACK_STATE %s\n" % c)
            sys.stdout.flush()
        last_codec = c
PYEOF
)
fi

# 如果主通道退出（设备缺失或运行中被移除），最后兜底：5 秒轮询，
# 并每 60 秒重新探测 jack 设备（声卡恢复后自动重启监听）。
echo "[$(date '+%F %T')] 主监听结束，进入 5 秒轮询兜底" >&2
_n=0
while true; do
    sleep 5
    _n=$((_n + 1))
    # 每 15 秒重新探测 jack 设备（声卡 probe 可能晚于服务启动，
    # 恢复后尽快重新初始化监听）。
    if [ $((_n % 3)) -eq 0 ]; then
        _newdev=$(detect_input_jack_dev)
        if [ -n "$_newdev" ]; then
            echo "[$(date '+%F %T')] 检测到 jack 设备 $_newdev，重新初始化监听" >&2
            exec "$0"
        fi
    fi
    cur=$(i2cget -y -f "$I2C_BUS" 0x58 0x01 2>/dev/null)
    [ -z "$cur" ] && continue
    if [ "$cur" = "0x00" ] && [ "$PREV" != "on" ]; then
        sleep "$AMP_SETTLE_DELAY"; set_amp 0; PREV="on"
    elif [ "$cur" != "0x00" ] && [ "$PREV" != "off" ]; then
        sleep "$AMP_SETTLE_DELAY"; set_amp 1; PREV="off"
    fi
done
