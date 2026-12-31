# 音频问题持续分析（Living Document）

> 状态：**持续维护**。后续任何音频新问题、复发或新结论，均**追加更新到本文件**，
> 不另开临时文档；同时同步更新 §4「当前结论/状态」与 §6「风险与边界」。
>
> 建立日期：2026-12-31
> 适用机型：华为 MateBook D15（BoF-XX，Alder Lake-P + ES8336 + HWSP0001）
> 当前内核：`7.3.0-amd64-desktop-rolling`
> 相关代码：`huawei-speaker-mute.sh`、`install.sh`、`config/wireplumber/51-sof-essx8336-nosuspend.conf`
> 相关历史文档：
> - `doc/AUDIO_SILENCE_ANALYSIS.zh-CN.md`（长时间/休眠后双失声：SOF IPC wedge 分析）
> - `doc/JACK_RECOVERY_DESIGN.zh-CN.md`（jack 检测冻结与软恢复实验）
> - `doc/HEADSET_MIC_ROUTING.zh-CN.md`（耳机麦 Differential Mux）
> - `kernel/backup/README.md`（es8316/sof_es8336 模块版本、驱动补丁与回退记录）
> - `.codebuddy/memory/MEMORY.md` 及各日期 memory

---

## 1. 维护约定

1. 新故障按 §7 模板在文末追加日期条目，包含：现象、现场取证、根因/假设、改动、验证、结果。
2. 若根因结论变化，更新 §4；若出现新的长期限制，更新 §6。
3. 不再使用的历史方案保留记录并标注「已排除/禁止重试」，避免重复踩坑。
4. 明确区分：**已验证事实** / **当前推断** / **待验证假设**。
5. 每次修改脚本后必须做：`bash -n huawei-speaker-mute.sh`、部署到 `/usr/local/bin/`、重启服务、检查 journal 与 `status`。

---

## 2. 系统关键事实（持续校订）

### 2.1 音频硬件与软件栈
- codec：ES8336（驱动 `es8316`），I2C2 双地址 `0x10/0x11`；jack 中断源 ACPI `GpioInt(Edge, ActiveBoth)`（gpio-81）。
- 功放：HWSP0001，I2C 总线 4，地址 `0x58/0x5B`，软静音寄存器 `0x01`：`0x00` 仅静音扬声器，`0x69` 恢复；耳机路径独立于功放。
- 扬声器与耳机共用 ES8336 `pcm0`（device 0）；HDMI 为 device 5/6/7。
- `/etc/modprobe.d/sof-es8336.conf`：`options snd_soc_sof_es8336 quirk=0xA0`（DMIC + headphone GPIO，不含 JD_INVERTED）。
- PipeWire 1.6.4 / WirePlumber 0.5.14；无空闲挂起配置 `~/.config/wireplumber/wireplumber.conf.d/51-sof-essx8336-nosuspend.conf`（`session.suspend-timeout-seconds=0`）。
- 部署脚本：`/usr/local/bin/huawei-speaker-mute.sh`；systemd 服务：`huawei-speaker-mute.service`。

### 2.2 Jack 状态源
- **input `EV_SW` / ALSA `Headphone Jack`（numid=27）**：正常时实时，但 es8316 的 GPIO IRQ 可能完全不触发，导致 `EV_SW` 与 `numid=27` 停留在旧值。当前 boot 实测 IRQ 158 计数全 0，拔耳机后 input 仍为 `on`。
- **codec 寄存器 `0x4F`**：经 `/sys/kernel/debug/regmap/i2c-ESSX8336:00/registers` 只读读取（走 regmap 锁）：
  - 插入 = `0x20`（无麦）/ `0x22`（带麦）
  - 拔出 = `0x24`（bit2 `HP_NOT_INSERTED` = 1）
  - `0x00` = powered-down/reset，视为不可用
- **GPIO-81 电平**：恒 `lo`，不能作为插拔判断源（2026-07-27、2026-09-10 两次实测）。
- **限制**：历史记录表明 codec deep-shutdown 时 `0x4F` 也可能冻结；因此 `0x4F` 是旁路兜底，不是理论上绝对可靠的源。

### 2.3 UCM / 桌面路由
- UCM 把扬声器和耳机做成两个 card profile：
  - `HiFi (HDMI1, HDMI2, HDMI3, Headphones, Headset, Mic)`
  - `HiFi (HDMI1, HDMI2, HDMI3, Headset, Mic, Speaker)`
- DDE (`dde-session-daemon` / `daemon/audio`) 切换输出端口时实际会切 card profile；日志可见 `HiFi__Speaker__sink` / `HiFi__Headphones__sink` 重建。
- 脚本运行期固定保持/使用模拟 PCM 共享路径，不随插拔切 profile，避免打断播放和 DDE 默认 sink 回退；仅在**开机且耳机已插入**时做一次 `Speaker → Headphones` profile 切换，复现已验证有效的桌面操作。

### 2.4 已经被实测排除/禁止重试的方案
- ❌ **强制无 DMIC 拓扑**（`snd_sof.tplg_filename=sof-adl-es8336-ssp0.tplg`）：会导致 UCM HiFi profile 失效、开机无音频设备，2026-09-10 实测失败，已回滚。
- ❌ **模块重载 / PCI remove+rescan**：`speakers-enable` / `headphone-enable` GPIO 被 ACPI/BIOS 持久独占，重载报 `EBUSY` 且声卡消失，只能整机重启恢复。
- ❌ **es8316 驱动补丁版模块**（JD 电源域保持 + 双边沿等）：2026-08-19/20 实测导致 i8042 PS/2 键盘失效。当前内核已升级到 `7.3.0`，旧 `6.18.x` 模块不兼容，已不再部署。
- ❌ **写入式/高频交互机制**：`health_check`（功放寄存器自愈）、`reinit_amp`、`unplug_volume_guard`、`notify_jack_dead`、IRQ 停滞检测、防死亡 debounce、GPIO 电平判断等，历史上会显著提高 jack 卡死概率，不得重新加回。
- ❌ **用 GPIO-81 电平做插拔检测**：电平恒定，无信息量。

---

## 3. 当前脚本机制（截至 2026-12-31）

1. **插拔监听**
   - Python 主监听 `EV_SW`（`SW_HEADPHONE_INSERT`），同时每 1s 只读轮询 codec `0x4F` 的 bit2；任一来源状态跳变即输出 `JACK_STATE`，双向去重。
   - 开机初始状态优先读 `0x4F`，失败回退 `EVIOCGSW`；不能依赖功放寄存器反推。
   - 无可用 jack 源时进入 shell 5s 轮询兜底并每 15s 重探测设备。
2. **插拔动作**（沿用 `AMP_SETTLE_DELAY=1.5s` 做 DAPM 时序隔离）
   - 插入：写功放 `0x58/0x5B` 寄存器 `0x01=0x00`（仅静音扬声器）；`codec_set_output headphone`（`Speaker Switch=off`, `Headphone Switch=on`，默认 sink 对齐 Headphones）；`set_hp_mic_route` 设置 `Differential Mux=lin2-rin2` + `Digital Mic Mux=dmic disable`。
   - 拔出：`codec_set_output speaker`（`Headphone Switch=off`, `Speaker Switch=on`，默认 sink 对齐）；写功放 `0x01=0x69`。
3. **开机对齐**
   - 先按真实 jack 状态对齐功放；后台等待 PipeWire 卡片 profile 可用 + 2s 给 DDE 恢复配置。
   - 若耳机已插入：执行一次 `Speaker → Headphones` card profile 切换（`cycle_headphone_profile`），再 `set_hp_mic_route` + `codec_set_output headphone`。
   - 若耳机未插入：直接 `codec_set_output speaker`。
4. **手动兜底子命令**
   - `sudo /usr/local/bin/huawei-speaker-mute.sh speaker|headphone|mute|unmute|status`
5. **看门狗**
   - 仅检测 dmesg 中 SOF IPC timeout / `-110`，用 `notify-send` 通知用户手动重启；**不自动重启**。

---

## 4. 当前结论与状态

### 4.1 已定位并修复的故障链

| 日期 | 问题 | 根因/机制 | 修复 | 提交 |
|------|------|-----------|------|------|
| 2026-12-31 | 耳机插着重启后无声，必须在 DDE 切扬声器再切回耳机才有声 | 冷启动后仅直接设置 codec 开关不足以让 PCM/DAPM 出声；DDE 切端口本质是切 UCM card profile 触发重配 | 开机且耳机已插入时执行一次 `Speaker → Headphones` profile 切换，再对齐开关/sink | `43dd69a` |
| 2026-12-31 | 拔掉耳机后扬声器无声 | 本 boot es8316 IRQ 158 计数全 0，`EV_SW`/ALSA jack 卡在 `on`；脚本未收到拔出事件，功放仍为 `0x00`；codec `0x4F=0x24` 已反映拔出 | 启动优先读 `0x4F`；运行期监听并行每 1s 轮询 `0x4F` 作为 jack 旁路源 | `614d64e` |

### 4.2 当前实测状态（2026-12-31 17:45 最新）
- 服务 `huawei-speaker-mute.service` active；17:42–17:45 连续多次拔插均正常联动（日志每次都有 `插耳机→0x00` / `拔耳机→0x69` 及耳机麦路由设置）。
- 当前耳机已插入（带麦，codec `0x4F=0x22`）；`Speaker Switch=off`、`Headphone Switch=on`、功放 `0x58/0x5B 0x01=0x00`。
- 当前 active profile 为 `HiFi (..., Headphones)`，默认 sink 为 `HiFi__Headphones__sink`。
- 插拔活动后 IRQ 158 计数从 0 变为 `12`，说明该 IRQ 并非永久坏死，可处于“开机后一直不触发→后续插拔/操作后恢复”的状态；codec `0x4F` 轮询仍保留为兜底。

### 4.3 长期有效性判断（2026-12-31）
- **当前环境**：两项修复对当前机器、当前内核 `7.3.0`、当前 UCM/PipeWire/DDE 组合有效，长期可用性较高。
- **但属于用户态对症修复，非内核根治**；不能保证跨内核/UCM 升级、codec deep-shutdown 或 SOF 固件异常场景下永久有效。
- **未解决的独立问题**：SOF 固件 IPC 超时（历史约 17h 后偶发，休眠后风险更高）仍可能造成扬声器+耳机同时无声，仅通知不自动恢复；固件 ABI 与拓扑问题未根治。

---

## 5. 故障现场取证清单

发生新问题时按顺序收集（尽量在改动任何状态前保存）：

```bash
date
uname -r
systemctl status huawei-speaker-mute --no-pager
sudo journalctl -u huawei-speaker-mute -b --no-pager | tail -80

# jack 两路状态源
amixer -c 0 cget numid=27
amixer -c 0 cget numid=28
sudo cat /sys/kernel/debug/regmap/i2c-ESSX8336:00/registers | sed -n '/^4[de]:/p;/^4f:/p'
sudo cat /proc/interrupts | grep -E 'es8316|i8042'
sudo python3 - <<'PY'
import os, fcntl
f = os.open('/dev/input/event10', os.O_RDONLY)  # 实际设备以 detect_input_jack_dev 为准
buf = bytearray(32)
fcntl.ioctl(f, 0x8018451b, buf)
print('EV_SW bytes:', buf[:4].hex(), 'headphone=', bool(buf[0] & 0x04))
os.close(f)
PY

# 功放与 codec 开关
sudo /usr/local/bin/huawei-speaker-mute.sh status
sudo i2cget -y -f 4 0x58 0x01
sudo i2cget -y -f 4 0x5B 0x01
amixer -c 0 cget name='Speaker Switch'
amixer -c 0 cget name='Headphone Switch'
amixer -c 0 cget name='Differential Mux'
amixer -c 0 cget name='Digital Mic Mux'

# PipeWire / UCM / 默认路由
pactl info
LC_ALL=C pactl list cards | sed -n '/Profiles:/,/Active Profile:/p'
pactl get-default-sink
pactl list short sinks
pactl list short sink-inputs
wpctl status

# 内核/SOF 日志
sudo dmesg -T | grep -iE 'sof|ipc|timeout|-110|es8316|asoc|jack|PM: suspend|PM: resume' | tail -80
sudo journalctl -b -t daemon/audio --no-pager | tail -80
```

判别要点：
- `0x4F` 随插拔变化而 `EV_SW`/numid27 不变 → IRQ/input 路径失效，`0x4F` 兜底应生效。
- `0x4F` 也冻结/为 `0x00` → codec 可能 deep-shutdown/掉电，用户态备用源失效，需手动命令或重启。
- 双声道全哑 + dmesg 出现 `sof...ipc timeout` / `ASoC error (-110)` → SOF wedge，不是本脚本插拔逻辑问题。
- HDMI 有声仅 ES8336 pcm0 哑 → codec/PCM/DAPM 路径；HDMI 也哑 → DSP 全局。

---

## 6. 风险与后续方向

1. **硬编码依赖**：`PULSE_CARD`、`HP_SINK`、debugfs regmap 路径均绑定当前声卡/PipeWire/UCM 命名；跨升级可能变化。profile 名已动态匹配，但 sink/card 名尚未动态探测。
2. **codec deep-shutdown 冻结 `0x4F`**：stock es8316 历史缺陷，当前内核 `7.3.0` 是否完全修复未验证；若复发，备用源失效。
3. **1Hz regmap 只读轮询**：风险低于历史写入式机制，但仍是对 codec 的周期性访问；若未来再次观察到 jack 卡死率升高，需评估降低频率或仅在 input 静默时启用轮询。
4. **SOF IPC wedge**：独立固件/拓扑问题，当前仅通知；更新 `linux-firmware`/内核或拓扑方案需单独立项验证，禁止再直接启用无 DMIC 拓扑。
5. **驱动补丁**：旧 es8316 补丁导致键盘失效且不兼容新内核；除非重新定位 i8042 冲突根因，否则不部署自定义模块。
6. **默认 sink/profile 漂移**：运行期脚本不切 profile；若 DDE 切到 Speaker profile，`HP_SINK` 可能不存在，但共享 PCM 下 codec 开关仍可切换物理输出；如后续出现默认 sink 丢失，再评估按 active profile 动态选 sink。

---

## 7. 持续更新日志（新问题追加在末尾）

### 2026-12-31 — 开机耳机已插入无声（已修复，待长期观察）
- 现象：耳机插着重启，开机后耳机无声；DDE 切扬声器再切回耳机后正常。
- 现场：DDE 日志显示默认 sink 重建 `HiFi__Speaker__sink` → `HiFi__Headphones__sink`；本质是 UCM profile 切换。
- 修复：`43dd69a` 开机后台执行一次 `Speaker → Headphones` profile 切换。
- 验证：重启服务实测日志“已切换 Speaker→Headphones profile 重新对齐输出”，active profile=Headphones，默认 sink=Headphones。
- 状态：用户确认耳机正常。

### 2026-12-31 — 拔耳机后扬声器无声（已修复，待长期观察）
- 现象：耳机验证正常后拔掉耳机，扬声器无声。
- 现场：`/proc/interrupts` IRQ 158(es8316) 计数全 0；input `EV_SW`/ALSA `numid=27=on` 冻结；codec `0x4F=0x24` 正确显示未插入；脚本无拔出日志，功放 `0x58/0x5B=0x00`。
- 修复：`614d64e` 增加 codec `0x4F` 读取与 1Hz 轮询兜底，启动初始状态优先 codec。
- 验证：安装并重启服务后日志 `jack=off`、功放对齐 `1`；`status` 显示功放 `0x69`、`Speaker Switch=on`、`Headphone Switch=off`，默认 sink 为 Speaker。
- 状态：已恢复扬声器出声；待后续插拔与长时间运行验证。

### 2026-12-31 — 多次拔插验证（基本正常，继续观察）
- 验证：17:42–17:45 用户连续拔插多轮；服务日志每次均记录插入（功放 `0x00`、耳机麦路由 `lin2-rin2`）与拔出（功放 `0x69`）；`status` 与当前 `0x4F`/开关/profile/default sink 一致。
- IRQ 计数：本 boot 初期为 0，多次拔插后 IRQ 158 计数变为 `12`，说明 IRQ 路径可自行恢复；codec `0x4F` 轮询兜底仍需保留。
- 结论：当前开机对齐 + codec `0x4F` 兜底组合在多次插拔中基本正常。
- 后续观察：继续观察长时间运行、S3 休眠唤醒、SOF IPC timeout、codec deep-shutdown 冻结 `0x4F` 等场景；若复发按 §5 取证并追加到本节末尾。

### 模板（以后按此追加）
```
### YYYY-MM-DD — 问题简述（状态：已修复/缓解/观察中/未解决）
- 现象：
- 现场取证：
- 根因/推断：
- 改动：
- 验证：
- 后续观察/待办：
```
