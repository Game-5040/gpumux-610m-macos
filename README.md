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
| **`igpu`（仅核显省电）** | `sudo bash scripts/gpumux.sh switch igpu && sudo shutdown -r now` | 官方 Hybrid | **610M 240 Hz eDP DSC**（`-rmbkeepdsc`）+ `-nvoff`（`NVRM=0, NMXAudio=0`）+ 开机自动 `D3hot → PG00._OFF` 物理断独显电（**`01:00.0 VID=0xffff`, `EC gpu=0°C`, 0 W**）+ 零黑闪关背光 400 MHz 降频连续 S0ix 睡眠 + **59 fps 无线随航** | **零影响**（Win 玩游戏独显照常在线） |
| **`discrete`（独显直连）** | `sudo bash scripts/gpumux.sh switch discrete && sudo shutdown -r now` | 官方 Discrete | 免按 F10 自动冷复位切硬件 MUX，内置盘直进 **RTX 5070 12 GB @ 240 Hz**（`WhateverGreen` + 原厂 Algrey PAT + `nvrmacpibl=1`） | 同步为独显直连 |
| **`hybrid`（混合双显）** | `sudo bash scripts/gpumux.sh switch hybrid && sudo shutdown -r now` | 官方 Hybrid | 免按 F10 自动冷复位切硬件 MUX，610M 240 Hz 主显 + RTX 5070 在线（`nmxaudio=0`） | 同步为混合模式 |

- **纯标准 UEFI 2.x 驱动 `GpuMuxSwitch.efi`（`16,384 B`，零 SMM、零 ACPI、零 SSE 指令）**：
  - 置于 OpenCore `UEFI -> Drivers[0]`（早于 `OpenRuntime.efi`，无需关闭 `DisableVariableWrite=True`）；
  - 通过 NVRAM 双态快照差量定位到 HP 8F06 BIOS F.03 官方 F10 仅变动 2 字节（`Setup+0x0dd`: `0x00↔0x01`，`AMD_PBS_SETUP+0x002`: `0x01↔0x02`）；
  - 实测 `AMD_PBS_SETUP` 在 `EndOfDxe` 后被锁定（`EFI_WRITE_PROTECTED 0x0008`），但 **`Setup+0x0dd` 返回 `EFI_SUCCESS` 100% 可写**，写入校验并 `ResetSystem(EfiResetCold)` 冷复位后，HP BIOS PEI/DXE 在 POST 阶段**自动同步 `AMD_PBS_SETUP+0x002` 并切换硬件 MUX**；
  - 驱动执行前**先删除 `\EFI\OC\gpumux.req`**，数学上杜绝重启死循环，全程日志落盘 `\EFI\OC\gpumux.log`。
- **真·仅核显 0 W 物理断电（`SleepHalt` v2.12.1 + `com.shang.igpu-dgpu-off`）**：
  - 配合 NullMoth 原生 `-nvoff`（`NVRM`/`NVRMFB`/`NVRMAGDC`/`NVAccel`/`NMXAudio` 全零附着）与禁用 `GPUTemp`，并在 `igpu` 模式下**隔离注入** `PEGP@0` 四项 Dortania 隐藏键（阻断孤儿 `IONDRVFramebuffer` 与开机 60 s `GPUWrangler` 等待）及 **`01:00.1 (NHDA@1)` 隐藏键**（防止 Lilu/AppleALC 误将 NVIDIA HDMI Audio 改名为 `HDEF` 抢走板载 ALC245 外放；`discrete`/`hybrid` 切换时自动清除）；
  - 进桌面后由 [`SleepHalt`](https://github.com/Game-5040/s0ix-sleep-macos) v2.12.1 的 `kern.s0halt_dgpu_off`（内置 `-nvoff` 硬安全门，`s0full=1` 默认关 `gEnableIgpuD3` 且 `GPOF` 增加 `VID==0x10DE` 守卫）严格按 PCIe 规范先对 `01:00.1` / `01:00.0` 清 BME/MSE 切入 **D3hot** 等 20 ms，再调用原厂 `\_SB.PEP.GPOF`（`PG00._OFF()`）物理切断供电轨；
  - 同步更新 `SSDT-LPS0.dsl` 在 `GPOF` 加入 `GSTA() == Zero` 守卫，保证合盖 S0ix 深睡醒来后不误拉起独显。
- **开箱即用体验打磨**：
  - `Kernel -> Quirks -> SetApfsTrimTimeout = 0`：本机 NVMe 开机同步 TRIM 耗时从 **`14.50 秒` → `0.000000 秒`**；
  - `scripts/gpumux.sh fix-login-scale`：向 `DisplayProductID-cd1` 写入 Apple 官方 Retina 屏键 `target-default-ppmm = 8.4`（`2880 / 345 mm`）并同步 `root` `ByHost` 偏好，消除登录屏 `1280×800` → 输密码后闪黑跳 `1440×900` 的现象。

---

### 2. AMD Radeon 610M（512 MB UMA）深度调优补丁（**A3.23**，基于 `Yangcheng811/raphael-610m-gfx` + 合并上游 `v1.2.1` GTT v2.5）

针对 Fire Range (`1002:13C0`) / Raphael (`1002:164e`) 2-CU 核显在 512 MB 固定 UMA 下的核心瓶颈逐项击破：

| 优化项 | 所在文件 | 实机对比数据 |
| :--- | :--- | :--- |
| **Fire Range `1002:13C0` 支持** | `kern_start.cpp` | Ryzen 9 9955HX 核显原生识别并伪装 `0x73ff` |
| **池化 GTT 溢流 v2.5 + `WS VRAM Fast-Path`（A3.19 → A3.22）** | `probe.cpp`（合并上游 `v1.2.1` `7707f18c`） | `rmbgttoverflow=3 rmbworkingset=2048`：同步 CPU `bzero` + `flushProcessorCacheForOut` + `pruneOrphanedMappings`（`cpuZero=pruned=17,991, fail=0, allocFail=0`），`gartUsedBytes` 降 **~75%**（`2.08 GB → 477 MB`）；叠加 `WS VRAM Fast-Path cap=180 MB` 将 WindowServer 热表面留存在 VRAM（`live=179.7 MB / peak=199.8 MB, kept=4,155`） |
| **无损 128-Pass 异步提交：`AMD610MShim` v1.2 + `rmbqcshim=1`（A3.20）** | `probe.cpp` + `shim/AMD610MShim.m` | 取代直接改写 `os.dmgs1` 封存卷的 `qcSyncPat`（默认保留 `-rmbnoqcasync` 零 Safari `SIGBUS`）；在 `copyProperty("MetalPluginName")` 仅对 `WindowServer` 进程返回 `/Library/GPUBundles/AMD610MShim`，其余进程（含 `WebKit.GPU`）100% 走原生 `AMDRadeonX6000MTLDriver`（**Sandbox Deny = 0**）；通过 `/Users/Shared/rmb-qcshim-waitsched` 保持 `waitUntilScheduled` 兼容 `CGDisplayStream` / Sidecar |
| **核显 240 Hz eDP DSC + 醒后零黑闪 & 醒后 `1200 MHz` `dispclk` 保活（A3.21 / A3.23）** | `display.cpp` + `dmub.cpp` + `firmware.cpp` + `display/DisplayProductID-cd1-240hz` + `scripts/enable-240hz.sh` | 反汇编 `displaypolicyd` 证实 `shouldEnableDSC` 仅查 bit 12（`0x1000`）而 `shouldEnableFEC` 仅查 bit 10（`0x0400`）；`-rmbkeepdsc` 仅清 `0x0400` 保留 `0x1000`（`1440×900 @ 240.00 Hz`, `CVDisplayLink 240.12 Hz`, 零 550 ms 黑闪）；**A3.23** 根治 240 Hz（`1175.04 MHz`）S0ix 唤醒后 `dmub.cpp` 将 `DISPCLK/DPPCLK` 腰斩回 `600 MHz` 且 `voteDispClk` 静态缓存命中跳过恢复导致的 ~50 s 花屏与 `DisplayPipe0 (stamp 40)` 超时卡死：给 `vbiosSmcSend` 加 `IOLock`，唤醒释放 DMCUB 时直接按活跃流 `dispClkWantedMhz()` 投票（`1187 → 1200 MHz`）并在 `HasPoweredOn` 幂等兜底，新增 `debug.rmb_vram_prof` 零开销 `dispclk:` 实时遥测（`grant=1200/1200MHz, dmubRel=2, wake=1, allocFail=0`；逃生口 `-rmbnodispclkwake`） |
| **SMU 13.0.5 锁底频 + 睡眠 400 MHz 降频（A3.17）** | `smu.cpp` (`rmbgfxclk=1800`) | 唤醒态稳在 `1800–2200 MHz`（4 层合成 `5.25 ms`、13-tap 模糊 `8.16 ms`）；入睡自动降底频至 `400 MHz`（`smuclk slp=1/1`），醒后自动拉回 `1800 MHz` |
| **外科手术式 PAT `PA6=WB` 补丁**（保留 `PA2/3/7=UC`） | `gpumux.sh` (`Kernel->Patch`) | 裸带宽实测 VRAM `28.2 GB/s`、GART `26.8 GB/s`，同时不破坏 NullMoth `NVRM` BAR0/BAR1 MMIO |
| **610M 连续 S0ix 睡眠 + 真关背光（A3.12 / A3.16）** | `firmware.cpp` + `display.cpp` + `SleepHalt v2.12.1` | 跳过 S0ix 态破坏性 PSP/TTL/HW 销毁与 DMCUB 复位竞态，息屏/入睡清零 `BL_PWM_CNTL` 占空比并仅清 `PANEL_BLON`（`0x30011 → 0x30010`，保留 bit 4 VDD），连续 S1/S2/S3+ 秒醒零黑闪 |
| **核显 610M 无线随航 59 fps + 核/独显自动切换（Zero-Sudo）** | `scripts/sidecar-igpu.sh` | 针对 `igpu` 断独显后无 NVENC 的问题，按 `-nvoff` 自动切换编码守护：核显态启用 `SidecarFix-Xe`（`x264 + native420 + VBV=16000`）+ `/Users/Shared/rmb-qcshim-waitsched`（消除 `native420` 下半屏绿屏与 `cpu420` 34 ms 锁帧），实测 `2732×2048` HiDPI **59 fps / `lock_avg=0.00 ms` / `Enc_time 12.9–15.4 ms`**；切回独显自动还原 RTX 5070 `SidecarFix-NV` 硬编 |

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
│   ├── enable-240hz.sh                # 核显 240 Hz eDP DSC (-rmbkeepdsc) 一键启用与回滚
│   ├── sidecar-igpu.sh                # 核显 610M 无线随航 (SidecarFix-Xe) / 独显 (NV) 自动切换守护
│   ├── ab-a3.sh                       # 610M SMU 频率与 GART 溢出运行期 A/B 压测脚本
│   ├── fix-icons.sh                   # IconServices + Dock 图标缓存清理脚本
│   └── probe-stage.sh                 # QuartzCore 0xe38 内存核验 + WindowServer 采样诊断
├── shim/                              # AMD610MShim v1.2：仅对 WindowServer 生效的零 os.dmgs1 128-Pass 垫片
│   ├── AMD610MShim.m
│   ├── Info.plist
│   ├── build.sh
│   └── install.sh
├── patches/
│   ├── raphael-610m-gfx/              # 基于 Yangcheng811/raphael-610m-gfx@v1.0.0 (4d5c2c3) 的 A3.23 补丁（已合并上游 v1.2.1 GTT v2.5）
│   │   ├── rembrandtgfx-a323-fire-range.patch
│   │   ├── vtrim.cpp
│   │   └── vramprof.cpp
│   └── sleephalt/                     # 基于 Game-5040/s0ix-sleep-macos 的运行期断独显与核显睡眠补丁
│       ├── SleepHalt-v2.12.1-dgpu-off.patch
│       └── SSDT-LPS0.dsl
├── display/
│   ├── DisplayProductID-cd1-120hz     # 120 Hz Retina Override（含 target-default-ppmm=8.4）
│   └── DisplayProductID-cd1-240hz     # 240 Hz eDP DSC Override（60/120/165/240 Hz + ppmm=8.4）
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

### 2. 应用 `RembrandtGfx` A3.23 补丁并编译

```bash
git clone https://github.com/Yangcheng811/raphael-610m-gfx.git
cd raphael-610m-gfx
git checkout v1.0.0
git apply /path/to/gpumux-610m-macos/patches/raphael-610m-gfx/rembrandtgfx-a323-fire-range.patch
cp /path/to/gpumux-610m-macos/patches/raphael-610m-gfx/{vtrim.cpp,vramprof.cpp} src/RembrandtGfx/
# 按上游 README 准备 Lilu、MacKernelSDK 与 fw/*.bin 后执行：
LILU=/path/to/Lilu/Lilu MKSDK=/path/to/MacKernelSDK ./scripts/build-mac.sh
```

### 3. 日常三模式切换、240 Hz DSC、AMD610MShim 与核显随航

```bash
# 查看当前 GPU、BIOS NVRAM 字节、01:00.0 物理供电状态、610M 显存统计
bash scripts/gpumux.sh status

# 切到仅核显（610M 240 Hz eDP DSC + 自动 0 W 物理断独显）
sudo bash scripts/gpumux.sh switch igpu && sudo shutdown -r now

# 切到独显直连（RTX 5070 240 Hz）
sudo bash scripts/gpumux.sh switch discrete && sudo shutdown -r now

# 启用 240 Hz eDP DSC（-rmbkeepdsc + DisplayProductID-cd1-240hz）
sudo bash scripts/enable-240hz.sh install && sudo shutdown -r now

# 编译并安装仅作用于 WindowServer 的 AMD610MShim v1.2（零 os.dmgs1 修改）
bash shim/build.sh && sudo bash shim/install.sh install

# 核显 610M 无线随航（59 fps x264 + native420 + waitUntilScheduled，切回独显自动还原 NVENC）
bash scripts/sidecar-igpu.sh enable x264 native420 16000
```

---

## 致谢与许可

- 本仓库**不包含**任何 Apple 二进制/kext、AMD 固件 `.bin`、VBIOS ROM 或个人 SMBIOS 序列号。
- `patches/raphael-610m-gfx/` 遵循上游 [Yangcheng811/raphael-610m-gfx](https://github.com/Yangcheng811/raphael-610m-gfx) 及 [caoshiyuan0211-blip/winmax2-2022-6800u-hackintosh](https://github.com/caoshiyuan0211-blip/winmax2-2022-6800u-hackintosh) 的 **GPL-2.0** 协议（`vtrim.cpp` 移植致谢 `wzh4869/Radeon-680M-Hackintosh`）。
- 本项目原创部分（`uefi/`、`scripts/`、`docs/`）可按 GPL-2.0 或 MIT 使用。
- 关联项目：[omen-control-macos](https://github.com/Game-5040/omen-control-macos) · [s0ix-sleep-macos](https://github.com/Game-5040/s0ix-sleep-macos) · [nvmtl-perfpack-macos](https://github.com/Game-5040/nvmtl-perfpack-macos) · [gputemp-macos](https://github.com/Game-5040/gputemp-macos) · [hackintosh-hp-8f06-macos26](https://github.com/Game-5040/hackintosh-hp-8f06-macos26)
