# openu3v — 外部触发使用指南

**参考相机：** InnoMaker U3V1456-60GM / U3V1456-60GC (IMX296)

本文适用于 openu3v 支持的任何符合 U3V 标准的相机。接线、
主控代码、SDK 触发配置在所有型号间完全一致；只有 §1 的
**传感器特定参数** 会随型号变化，具体数值查各自的
《User Manual 第 3 章》。

覆盖的触发源：Arduino、Raspberry Pi、NVIDIA Jetson、STM32 / ESP32
/ 通用单片机、TTL 函数发生器、24 V 工业 PLC 输出。

参考相机的电气与时序规格参见其
**《User Manual》第 3 章 Trigger & Strobe Timing**
以及 **第 4.4 章 Trigger IN Circuit Diagrams**。

---

## 1. 传感器特定参数

下列参数会随相机型号变化。以下为 **U3V1456-60GM/GC** 的数值。
后续换到家族里其他相机（如 IMX585、IMX9281），照对应 User Manual
第 3 章替换即可。

| 参数 | U3V1456-60GM/GC | 手册出处 |
|---|---|---|
| 全 ROI 分辨率 | 1456 × 1088 | 第 1.2 节 |
| 全 ROI 最大帧率（MONO8）| 60 fps | 第 1.2 节 |
| 全 ROI 单帧读出时间 | 约 16.7 ms | 由最大帧率导出 |

### 1.1 触发信号特性

依据相机 User Manual 第 3 章：

- **触发沿**：相机由信号输入的 **上升沿或下降沿** 触发；两种极性
  都支持，通过 `TriggerActivation` 匹配你实际的信号沿。
- **推荐脉宽**：**1 ms 及以上**。

### 1.2 触发周期约束

每次触发出一张图。触发周期 **T** 必须满足：

```
T ≥ 曝光时间 + 单帧读出时间
T ≥ 1 / 当前 ROI 最大帧率
```

- U3V1456-60GM/GC 全 ROI: T ≥ max(曝光 + 16.7 ms, 16.7 ms) — 上限约 60 fps。
- 缩小 ROI 高度可按比例提高上限。
- 快过上限的触发会被丢弃。

---

## 2. 信号电平与接线

`Trig+` / `Trig-` 为光耦隔离输入，接受 **3.3 V – 24 V** 电平。按源
分类：

| 触发源 | 电平 | 串接电阻 | 说明 |
|---|---|---|---|
| Arduino UNO / Nano / Mega | 5 V | 不需要 | GPIO 直驱 |
| TTL 函数发生器 | 5 V | 不需要 | 50 Ω 输出可 |
| Raspberry Pi 4 / 5 GPIO | 3.3 V | 不需要 | GPIO 直驱 |
| NVIDIA Jetson GPIO | 3.3 V | 不需要 | GPIO 直驱 |
| STM32 / ESP32 / 通用 MCU | 3.3 V | 不需要 | 任一推挽 GPIO |
| 工业 PLC 输出 | 12 V | ~340 Ω 外接 | 见 §3.2 |
| 工业 PLC 输出 | 24 V | ~940 Ω（用 1 kΩ）外接 | 见 §3.2 |

**相机侧针脚**（Hirose HR10A-7P-6S 线缆）：

| 信号 | 相机针脚 | 线颜色 |
|---|---|---|
| Trig+ | Pin 2 | 白/棕 |
| Trig- / GND_ISO | Pin 5 | 黄 |

### 2.1 直连（3.3 V 或 5 V 逻辑）

GPIO 直接接 Pin 2 (Trig+)，GND 接 Pin 5 (Trig-)，无需外部器件。

### 2.2 高压源（12 V / 24 V PLC）

`VCC > 5 V` 时按用户手册 4.4.1 公式外接串联电阻：

```
R_add = R_total - R_onboard
      = (VCC - Vf) / I - 200 Ω
```

其中 `Vf ≈ 1.25 V`，`I ≈ 20 mA`。取最接近的标准阻值向上圆整。

| VCC | R_add (典型) |
|---|---|
| 12 V | 340 Ω（用 330 / 360 Ω）|
| 24 V | 940 Ω（用 1 kΩ）|

---

## 3. 主控侧触发代码

### 3.1 Arduino UNO / Nano / Mega（5 V）

单脉冲：
```cpp
const int TRIG_PIN  = 8;
const int PULSE_MS  = 1;    // 推荐 1 ms 及以上

void setup() {
    pinMode(TRIG_PIN, OUTPUT);
    digitalWrite(TRIG_PIN, LOW);
}

void triggerOnce() {
    digitalWrite(TRIG_PIN, HIGH);
    delay(PULSE_MS);
    digitalWrite(TRIG_PIN, LOW);
}

void loop() {
    triggerOnce();
    delay(100);             // 10 Hz
}
```

定频（无累计漂移）：
```cpp
const int  TRIG_PIN  = 8;
const int  PULSE_MS  = 1;    // 推荐 1 ms 及以上
const long PERIOD_MS = 20;   // 50 Hz

unsigned long next_ms = 0;

void setup() {
    pinMode(TRIG_PIN, OUTPUT);
    next_ms = millis();
}

void loop() {
    if ((long)(millis() - next_ms) >= 0) {
        digitalWrite(TRIG_PIN, HIGH);
        delay(PULSE_MS);
        digitalWrite(TRIG_PIN, LOW);
        next_ms += PERIOD_MS;
    }
}
```

### 3.2 Raspberry Pi 4 / 5 — shell (`gpioset`)

Pi 5 默认 `gpiochip0`；Pi 4 + Bookworm 用 `gpiochip4`。按机器改
`--chip`。

```bash
#!/usr/bin/env bash
# 1 Hz 触发，GPIO23，脉宽 ~2 ms（推荐 ≥ 1 ms）
CHIP=gpiochip0
LINE=23
while true; do
    gpioset $CHIP $LINE=1
    sleep 0.002
    gpioset $CHIP $LINE=0
    sleep 1.0
done
```

### 3.3 Raspberry Pi — Python (`lgpio`)

```python
import lgpio, time

CHIP  = 0            # /dev/gpiochip0
LINE  = 23
h = lgpio.gpiochip_open(CHIP)
lgpio.gpio_claim_output(h, LINE, 0)

try:
    while True:
        lgpio.gpio_write(h, LINE, 1)
        time.sleep(0.001)     # 1 ms 脉宽（推荐 ≥ 1 ms）
        lgpio.gpio_write(h, LINE, 0)
        time.sleep(0.02)      # 50 Hz
finally:
    lgpio.gpiochip_close(h)
```

### 3.4 NVIDIA Jetson（Orin Nano / Nano）

3.3 V GPIO 模型同 Pi，用 `libgpiod` / `lgpio` 驱动。

```python
import gpiod, time

with gpiod.request_lines(
    "/dev/gpiochip0",
    consumer="u3v-trigger",
    config={ 17: gpiod.LineSettings(direction=gpiod.line.Direction.OUTPUT) }
) as request:
    while True:
        request.set_value(17, gpiod.line.Value.ACTIVE)
        time.sleep(0.001)     # 1 ms 脉宽（推荐 ≥ 1 ms）
        request.set_value(17, gpiod.line.Value.INACTIVE)
        time.sleep(0.02)
```

GPIO 号按载板 pinout 表映射（如 Jetson Orin Nano 40-pin 排针的第
12 脚 = GPIO 194）。

### 3.5 STM32（HAL 通用）

```c
#define TRIG_PORT  GPIOA
#define TRIG_PIN   GPIO_PIN_5     /* PA5 推挽输出 */

void trigger_once(void) {
    HAL_GPIO_WritePin(TRIG_PORT, TRIG_PIN, GPIO_PIN_SET);
    HAL_Delay(1);                 /* 1 ms 脉宽（推荐 ≥ 1 ms）*/
    HAL_GPIO_WritePin(TRIG_PORT, TRIG_PIN, GPIO_PIN_RESET);
}
```

硬实时触发流建议用 TIM 通道的 PWM one-pulse 模式驱动。

### 3.6 TTL 函数发生器

设置成 **Pulse** 波形（不是正弦）：
- 幅度：3.3 V 或 5 V 均可
- 高电平宽度：≥ 1 ms（推荐）
- 频率：不要超过当前 ROI 下相机的最大帧率
- 输出阻抗：50 Ω 典型，无需外部终端

### 3.7 PLC / 24 V 工业输出

PLC 输出（`+24 V` HIGH）经 **1 kΩ 串联电阻** 接 `Trig+`（见 §2.2）。
PLC 的 0 V 与 `Trig-` 共地。PLC 扫描周期通常 1–10 ms，满足
≥ 1 ms 推荐值。

---

## 4. SDK 端相机配置

所有 `TriggerXxx` 设置必须在 `u3v_camera_start()` / `cam.start()`
**之前** 完成。对所有触发源都一样。

### 4.1 C
```c
#include <u3v/u3v_sdk.h>

u3v_camera_open(&cam, 0);
u3v_camera_set_pixel_format(cam, PFNC_MONO8);
u3v_camera_set_exposure(cam, 5000);   /* 5 ms */

/* 来自 <u3v/u3v_types.h> 的命名常量 */
u3v_camera_set_trigger_selector  (cam, U3V_TRIGGER_SELECTOR_FRAME_START);
u3v_camera_set_trigger_source    (cam, U3V_TRIGGER_SOURCE_LINE1);       /* 硬件 */
u3v_camera_set_trigger_activation(cam, U3V_TRIGGER_ACTIVATION_RISING_EDGE);
u3v_camera_set_trigger_mode      (cam, U3V_TRIGGER_MODE_ON);

/* 需要时可回读，例如： */
uint32_t activation;
u3v_camera_get_trigger_activation(cam, &activation);

u3v_stream_config_t cfg = { .num_buffers = 4, .timeout_ms = 5000 };
u3v_stream_create(&stream, cam, &cfg);
u3v_camera_start(cam);

u3v_buffer_t buf;
uint32_t payload;
u3v_camera_get_payload_size(cam, &payload);
u3v_buffer_alloc(&buf, payload);

while (running) {
    if (u3v_stream_grab(stream, &buf) == U3V_OK) {
        /* buf.data / buf.width / buf.height */
    }
}
```

### 4.2 Python
```python
import u3v_cam

with u3v_cam.Camera() as cam:
    cam.exposure_us = 5000
    cam.gain        = 0

    cam.configure_trigger(
        on=True,
        source="line1",        # 硬件触发输入
        activation="rising",   # 或 "falling"
        selector="frame_start",
    )
    cam.start()
    try:
        while True:
            frame = cam.read_frame()   # 阻塞至下一次外部脉冲
    finally:
        cam.stop()
        cam.configure_trigger(on=False)   # 恢复连续模式
```

---

## 5. 软触发替代方案

无外部触发源时用软触发：

```python
cam.configure_trigger(on=True, source="software",
                      activation="rising", selector="frame_start")
cam.start()
for _ in range(10):
    cam.software_trigger()
    frame = cam.read_frame()
```

完整示例：`python/examples/trigger_mode.py`

---

## 6. 排查

| 现象 | 检查项 |
|---|---|
| 触发没帧 | `TriggerMode` 是否在 `start()` **之前** 打开；`TriggerActivation` 是否匹配实际信号沿；`Trig-` 是否与源共地 |
| Pi / Jetson：示波器有信号但无帧 | 确认 chip / line 编号（`gpiochip0` vs `gpiochip4`），某些载板用非默认 chip |
| 偶发掉帧 | 确认脉宽 ≥ 1 ms；降低触发率满足 T ≥ 曝光 + 读出 |
| `read_frame()` 超时 | 触发周期过短、曝光过长、或接线断开 |
| 关触发后连续模式不出图 | `configure_trigger(on=False)` 后再 `stop()` + `start()` |
| 长线触发抖动 | 双绞屏蔽线，长度 ≤ 3 m |
| 24 V PLC 光耦不动作 | 复核串联电阻阻值；PLC 0 V 是否接 `Trig-` |

---

## 7. 参见

- 相机 User Manual 第 3 章 — Trigger & Strobe 时序（§1 特定参数的权威出处）
- 相机 User Manual 第 4.4 章 — 触发输入电路图
- SDK `python/examples/trigger_mode.py` — 软触发示例
- SDK `examples/multi_frame_capture.c` — MultiFrame 模式示例
- `DLL_USAGE.md` — 库集成与部署
