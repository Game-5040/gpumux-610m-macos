# gpumux-610m-macos

[English](README.en.md) | 简体中文

**面向 AMD Fire Range / Raphael Radeon 610M（512 MB UMA，免改隐藏 BIOS）+ NVIDIA Blackwell（NullMoth）双显卡笔记本黑苹果的完整方案：免进 BIOS 三模式一键切换（仅核显 0 W 物理断独显 / 混合双显 / 独显直连 240 Hz）+ 610M 512 MB 小显存深度调优补丁包。**

实测平台：**HP OMEN 16-ap1xxx（主板 `8F06`，BIOS `F.03`）· AMD Ryzen 9 9955HX（Radeon 610M `1002:13C0`）+ NVIDIA RTX 5070 Laptop 12 GB（NullMoth 3.4.1）· macOS 26.7.3（`25G342`）· OpenCore 1.0.8 RELEASE**。

> **设计原则**：**全程不改未文档化隐藏 BIOS（不用 `Smokeless_UMAF`）**、不关闭 OpenCore `DisableVariableWrite=True`、不影响 Windows 11 / Ubuntu 三系统共存。所有硬件数据与证伪路线均为真机实测结果。

---

## 核心特性与实机验收总览

### 1. 免进 BIOS 三模式一键切换（`GpuMuxSwitch.efi` + `gpumux.sh`）

| 模式 | 一键命令 | BIOS MUX | macOS 实测状态 | Win/Linux 影响 |
| :--- | :--- | :--- | :--- | :--- |
| **`igpu`（仅核显省电）** | `sudo bash scripts/gpumux.sh switch igpu && sudo shutdown -r now` | 官方 Hybrid | 610M 120 Hz + `-nvoff`（`NVRM=0, NMXAudio=0`）+ 开机自动 `D3hot → PG00._OFF` 物理断独显电（**`01:00.0 VID=0xffff`, `EC gpu=0°C`, 0 W**）+ S0ix 睡醒保持断电 | **零影响**（Win 玩游戏独显照常在线） |
| **`discrete`（独显直连）** | `sudo bash scripts/gpumux.sh switch discrete && sudo shutdown -r now` | 官方 Discrete | 免按 F10 自动冷复位切硬件 MUX，内置盘直进 **RTX 5070 12 GB @ 240 Hz**（`WhateverGreen` + 原厂 Algrey PAT + `nvrmacpibl=1`） | 同步为独显直连 |
| **`hybrid`（混合双显）** | `sudo bash scripts/gpumux.sh switch hybrid && sudo shutdown -r now` | 官方 Hybrid | 免按 F10 自动冷复位切硬件 MUX，610M 120 Hz 主显 + RTX 5070 在线（`nmxaudio=0`） | 同步为混合模式 |

- **纯标准 UEFI 2.x 驱动 `GpuMuxSwitch.efi`（`16,384 B`，零 SMM、零 ACPI、零 SSE 指令）**：
  - 置于 OpenCore `UEFI -> Drivers[0]`（早于 `OpenRuntime.efi`，无需关闭 `DisableVariableWrite=True`）；
  - 通过 NVRAM 双态快照差量定位到 HP 8F06 BIOS F.03 官方 F10 仅变动 2 字节（`Setup+0x0dd`: `0x00↔0x01`，`AMD_PBS_SETUP+0x002`: `0x01↔0x02`）；
  - 实测 `AMD_PBS_SETUP` 在 `EndOfDxe` 后被锁定（`EFI_WRITE_PROTECTED 0x0008`），但 **`Setup+0x0dd` 返回 `EFI_SUCCESS` 100% 可写**，写入校验并 `ResetSystem(EfiResetCold)` 冷复位后，HP BIOS PEI/DXE 在 POST 阶段**自动同步 `AMD_PBS_SETUP+0x002` 并切换硬件 MUX**；
  - 驱动执行前**先删除 `\EFI\OC\gpumux.req`**，数学上杜绝重启死循环，全程日志落盘 `\EFI\OC\gpumux.log`。
- **真·仅核显 0 W 物理断电（`SleepHalt` v2.12.1 + `com.shang.igpu-dgpu-off`）**：
  - 配合 NullMoth 原生 `-nvoff`（`NVRM`/`NVRMFB`/`NVRMAGDC`/`NVAccel`/`NMXAudio` 全零附着）与禁用 `GPUTemp`，并在 `igpu` 模式下**隔离注入** `PEGP@0` 四项 Dortania 隐藏键（阻断孤儿 `IONDRVFramebuffer` 与开机 60 s `GPUWrangler` 等待；`discrete`/`hybrid` 切换时自动清除，防误屏蔽独显）；
  - 进桌面后由 [`SleepHalt`](https://github.com/Game-5040/s0ix-sleep-macos) v2.12.1 的 `kern.s0halt_dgpu_off`（内置 `-nvoff` 硬安全门，`s0full=1` 默认关 `gEnableIgpuD3` 且 `GPOF` 增加 `VID==0x10DE` 守卫）严格按 PCIe 规范先对 `01:00.1` / `01:00.0` 清 BME/MSE 切入 **D3hot** 等 20 ms，再调用原厂 `\_SB.PEP.GPOF`（`PG00._OFF()`）物理切断供电轨；
  - 同步更新 `SSDT-LPS0.dsl` 在 `GPOF` 加入 `GSTA() == Zero` 守卫，保证合盖 S0ix 深睡醒来后不误拉起独显。
- **开箱即用体验打磨**：
  - `Kernel -> Quirks -> SetApfsTrimTimeout = 0`：本机 NVMe 开机同步 TRIM 耗时从 **`14.50 秒` → `0.000000 秒`**；
  - `scripts/gpumux.sh fix-login-scale`：向 `DisplayProductID-cd1` 写入 Apple 官方 Retina 屏键 `target-default-ppmm = 8.4`（`2880 / 345 mm`）并同步 `root` `ByHost` 偏好，消除登录屏 `1280×800` → 输密码后闪黑跳 `1440×900` 的现象。

---

### 2. AMD Radeon 610M（512 MB UMA）深度调优补丁（基于 `Yangcheng811/raphael-610m-gfx@v1.0.0`）

针对 Fire Range (`1002:13C0`) / Raphael (`1002:164e`) 2-CU 核显在 512 MB 固定 UMA 下的五大瓶颈逐项击破：

| 优化项 | 所在文件 | 实机对比数据 |
| :--- | :--- | :--- |
| **Fire Range `1002:13C0` 支持** | `kern_start.cpp` | Ryzen 9 9955HX 核显原生识别并伪装 `0x73ff` |
| **`QuartzCore` 128-Pass 同步墙 1 字节修复**（**macOS 26 默认 `-rmbnoqcasync` 关闭**） | `umdpatch.cpp` | 台前调度 4 s 采样 `waitUntilCompleted: 2,002 → 0`（4.7× 提速）；**但 macOS 26 `os.dmgs1` 封存卷 16 KB APFS 校验会因原地改 `QuartzCore + 0x258ce4` 导致相邻页 `CAML::Context::push (+0x25a76e)` 触发 `EBADMSG (94)` / Safari `SIGBUS`**，故 `gpumux.sh` 默认附加 `-rmbnoqcasync` 保障零崩溃（详见 `docs/FINDINGS.md`） |
| **SMU 13.0.5 锁底频 `SetHardMinGfxClk (0x15)`**（`rmbgfxclk=1800`） | `smu.cpp` | `resp=1` 实频 `1800–2200 MHz`；4 层 `2880×1800` 合成 **`8.43 ms → 5.25 ms`（190.5 fps）**，13-tap 液态玻璃模糊 **`17.56 ms → 8.16 ms`（122.5 fps）** |
| **512 MB 显存池治理：`vtrim` + 仅 `0x40` GART 溢出**（`rmbgttspill=1 rmbgttthresh=200`） | `vtrim.cpp` + `vramprof.cpp` | 仅在活体 VRAM 超 200 MB 时对 `0x40`（`canFallback=1` 渲染目标/缓冲）走苹果原生 `fallback()` 分流至 6 GB GART，累计溢出 16+ GB `fail=0`；**严格排除 `0xC0` (`IOSurface`) 彻底根治图标重复串图 Bug** |
| **外科手术式 PAT `PA6=WB` 补丁**（保留 `PA2/3/7=UC`） | `gpumux.sh` (`Kernel->Patch`) | 裸带宽实测 VRAM `28.2 GB/s`、GART `26.8 GB/s`，同时不破坏 NullMoth `NVRM` BAR0/BAR1 MMIO |
| **610M 连续 S0ix 睡眠/唤醒全通（A3.12）** | `firmware.cpp` + `display.cpp` + `SleepHalt v2.12.1` | 跳过 S0ix 态破坏性 PSP/TTL/HW 销毁与 DMCUB 复位竞态（修复第 2 次睡眠 `RDPCSTX0` 裸读打死 PHY A），`PEGP@0` 隐藏消除孤儿 `IONDRVFramebuffer` 90 s 通知超时；实测连续 S1/S2/S3+ 零 KIQ 超时、零 DMCUB stall、秒醒亮屏 |
| **醒后 ~550 ms 黑闪根治（A3.15）** | `display.cpp` (`getCapabilitiesOfPort`) | 仅对内部 eDP（`flags & 0x20000`）清除未在 DCN 3.1.4 生效的 `0x1400`（`FEC \| DSC`，逃生口 `-rmbkeepfec`）；唤醒 `displaypolicyd` 命中 `Port non-scanned FB[ 0 ] link is good` → `Device addr 1.0 is same`，**彻底消除醒后下线重连黑闪**（内屏 `1440×900 HiDPI @ 120 Hz` 仅需 `14.10 Gbps < 17.28 Gbps`） |
| **睡眠/息屏背光彻底熄灭（A3.16）** | `display.cpp` + `firmware.cpp` | 修复 `setBacklight(0)` 强抬 10% + `PANEL_BLON=1` 与 `wrapPanelDoIntSet` 在 `dsyp==0` 强翻亮屏导致睡眠背光常亮的问题；息屏/入睡仅清 `BL_PWM_CNTL` 占空比与 `PsCntl` bit 0（`PANEL_BLON`: `0x30011 → 0x30010`，保留 bit 4 VDD 不伤 eDP 链路，逃生口 `-rmbnobloff`），唤醒 `WillPowerOn` 秒恢复原亮度 |

---

## 目录结构

```text
gpumux-610m-macos/
├── uefi/
│   ├── GpuMuxSwitch.c                 # 纯独立 UEFI 2.x Boot-Services 驱动源码
│   ├── coff2efi.py                    # 零外部依赖 x86_64 COFF -> PE32+ (Subsystem 11) 链接器
│   ├── build.sh                       # 编译并校验 GpuMuxSwitch.efi
│   └── prebuilt/
│       ├── GpuMuxSwitch.efi           # 预编译产物 (16,384 B)
│       └── SHA256SUMS.txt
├── scripts/
│   ├── gpumux.sh                      # 三模式切换 + 自动备份/校验/回滚 + 守护安装 + 登录缩放修复
│   ├── ab-a3.sh                       # 610M SMU 频率与 GART 溢出运行期 A/B 压测脚本
│   ├── fix-icons.sh                   # IconServices + Dock 图标缓存清理脚本
│   └── probe-stage.sh                 # QuartzCore 0xe38 内存核验 + WindowServer 采样诊断
├── patches/
│   ├── raphael-610m-gfx/              # 基于 Yangcheng811/raphael-610m-gfx@v1.0.0 (4d5c2c3) 的纯源码补丁
│   │   ├── rembrandtgfx-a316-fire-range.patch
│   │   ├── vtrim.cpp
│   │   └── vramprof.cpp
│   └── sleephalt/                     # 基于 Game-5040/s0ix-sleep-macos 的运行期断独显与核显睡眠补丁
│       ├── SleepHalt-v2.12.1-dgpu-off.patch
│       └── SSDT-LPS0.dsl
├── display/
│   └── DisplayProductID-cd1-120hz     # 120 Hz Retina Override（含 target-default-ppmm=8.4）
└── docs/
    └── FINDINGS.md                    # 完整实测数据与已证伪路线避坑清单
```

---

## 构建与使用

### 1. 编译 `GpuMuxSwitch.efi`（或直接使用 `uefi/prebuilt/GpuMuxSwitch.efi`）

仅需 macOS Command Line Tools（`clang` + `python3`，无需 EDK II / GNU-EFI）：

```bash
bash uefi/build.sh
```

> **重要**：`Setup+0x0dd` 与 `AMD_PBS_SETUP+0x002` 是 **HP OMEN 16-ap1xxx（8F06，BIOS F.03）** 的实测偏移。**其他机型 / BIOS 版本切勿直接套用**，请先用 `gpumux.sh snap hybrid` / `snap discrete` / `diff` 抓出本机精确字节偏移后再改源码重编！

### 2. 应用 `RembrandtGfx` A3.16 补丁并编译

```bash
git clone https://github.com/Yangcheng811/raphael-610m-gfx.git
cd raphael-610m-gfx
git apply /path/to/gpumux-610m-macos/patches/raphael-610m-gfx/rembrandtgfx-a316-fire-range.patch
cp /path/to/gpumux-610m-macos/patches/raphael-610m-gfx/{vtrim.cpp,vramprof.cpp} src/RembrandtGfx/
# 按上游 README 准备 Lilu、MacKernelSDK 与 fw/*.bin 后执行：
LILU=/path/to/Lilu/Lilu MKSDK=/path/to/MacKernelSDK ./scripts/build-mac.sh
```

### 3. 日常三模式切换

```bash
# 查看当前 GPU、BIOS NVRAM 字节、01:00.0 物理供电状态、610M 显存溢出统计
bash scripts/gpumux.sh status

# 切到仅核显（610M 120 Hz + 自动 0 W 物理断独显）
sudo bash scripts/gpumux.sh switch igpu && sudo shutdown -r now

# 切到独显直连（RTX 5070 240 Hz）
sudo bash scripts/gpumux.sh switch discrete && sudo shutdown -r now

# 切到混合双显（610M 120 Hz + RTX 5070 在线）
sudo bash scripts/gpumux.sh switch hybrid && sudo shutdown -r now

# 修复登录屏 1280->1440 缩放闪烁
sudo bash scripts/gpumux.sh fix-login-scale
```

---

## 致谢与许可

- 本仓库**不包含**任何 Apple 二进制/kext、AMD 固件 `.bin`、VBIOS ROM 或个人 SMBIOS 序列号。
- `patches/raphael-610m-gfx/` 遵循上游 [Yangcheng811/raphael-610m-gfx](https://github.com/Yangcheng811/raphael-610m-gfx) 及 [caoshiyuan0211-blip/winmax2-2022-6800u-hackintosh](https://github.com/caoshiyuan0211-blip/winmax2-2022-6800u-hackintosh) 的 **GPL-2.0** 协议（`vtrim.cpp` 移植致谢 `wzh4869/Radeon-680M-Hackintosh`）。
- 本项目原创部分（`uefi/`、`scripts/`、`docs/`）可按 GPL-2.0 或 MIT 使用。
- 关联项目：[s0ix-sleep-macos](https://github.com/Game-5040/s0ix-sleep-macos) · [nvmtl-perfpack-macos](https://github.com/Game-5040/nvmtl-perfpack-macos) · [gputemp-macos](https://github.com/Game-5040/gputemp-macos) · [hackintosh-hp-8f06-macos26](https://github.com/Game-5040/hackintosh-hp-8f06-macos26)
