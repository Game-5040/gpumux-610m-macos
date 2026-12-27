# 技术实证与避坑记录 / Empirical Findings & Disproven Routes

本文记录在 **HP OMEN 16-ap1xxx (8F06, BIOS F.03) · Ryzen 9 9955HX (Fire Range 610M `1002:13C0`, 512 MB UMA) + RTX 5070 Laptop 12 GB · macOS 26.7.3 (`25G342`)** 上实测验证的结论与永久证伪的路线，供后续开发者避坑。

---

## 1. 已证伪路线（切勿重踩）

| 路线 | 现象与实测证据 | 根因 |
| :--- | :--- | :--- |
| **强制对 `0xC0` (`IOSurface`) 调用 `AMDRadeonX6000_AMDAccelResource::fallback()`（`gttspill mode=2/5`）** | Spotlight 应用程序与 Dock 栏大量静态 App 图标串成同一个图标；受控 A/B `mode=5 thresh=448`（仅 `dC0=+2..+4, d40=+0`）5/5 必现，切回 `mode=1 thresh=200`（仅 `0x40` 溢出、`dC0=+0`）8/8 唯一 | 强行迁移 `0xC0` `IOSurface` 破坏 `IconRendering` 的共享纹理复用同步 |
| **强制 `0x80` (`resourceTypeForIOSurface`) 走线性 `IOAccelSysMemory`** | 开启后 7 秒内 `WindowServer` 触发 4 次 `VM Protection Fault`（`Memory Client ID = 0 (CB)`）致桌面锁死 | 绕过 `AMDGFX10Resource` DCC/tiling 布局导致 CB 引擎越界读未映射页 |
| **拉高 `rmbworkingset=4096`** | GART 膨胀至 546 MB，峰值卡顿恶化至 35.9 ms | 诱发 Metal/QuartzCore 激进保留离线表面 |
| **macOS 内调用 ACPI `\_SB.WMID.WMAA` 切 MUX** | 连零 SMI 的纯 AML `GDST(0x01)` 都在 `<1 ms` 内锁死整机（无 panic 屏） | `HWMC` 的 `WBUF = ZOBF` 触发 `Field(EXBU, AnyAcc, Lock)` 全局锁 `_GL` 在 `AppleACPIPlatform` 中死锁 |
| **macOS 用户态 `nvram -b` 写 BIOS Setup 变量** | 系统内回读一致，重启即回弹 | OpenCore `Booter -> Quirks -> DisableVariableWrite = True` 拦截所有运行期 `SetVariable` 落盘 |
| **早启动 `SSDT-DGPU-OFF.aml`（`PEGP._INI` 调 `PG00._OFF()`）** | 苹果进度条走一点即无 panic 硬件重启 | `PEGP._INI` 时 RTX 5070 仍处活跃 D0 态，强行 `DL23 + POFF` 触发 PCIe Surprise Link Down / Sync Flood |
| **OpenCore `Kernel -> Block` 拦 NullMoth kext** | `NVRM`/`NMXAudio` 仍照常加载附着 | NullMoth 位于 `/Library/Extensions`（AuxKC），`Kernel -> Block` 仅作用于系统 `BootKernelCollection`；必须使用 NullMoth 原生 `-nvoff` / `nmxaudio=0` |

---

## 2. 核心正向实锤数据

### 2.1 `QuartzCore 0xe38=0` 异步提交补丁（台前调度 4 s `sample WindowServer`）

| 指标 | 修复前（`0xe38 = 0x80`） | 修复后（`0xe38 = 0x00`） | 变化 |
| :--- | ---: | ---: | :--- |
| `-[_MTLCommandBuffer waitUntilCompleted]` 样本 | `2,002` | **`0`** | **`-100%`** |
| `CA::OGL::MetalContext::finish()` 样本 | `2,037` | **`0`** | **`-100%`** |
| `CARenderOGLRenderDisplayWithOptions` 样本 | `2,349` | **`504`** | **`4.7×` 提速** |
| `CGXUpdateDisplay` 占 `ws_main_thread` 比例 | `77.6%` (`2,601`) | **`32.4%` (`933`)** | **`2.8×` 提速** |
| `vramEvictionWaitTime` / `allocFail` / `recoveryCount` | `0 / 0 / 0` | **`0 / 0 / 0`** | 零回归 |

### 2.2 SMU 13.0.5 锁底频 + 外科手术 PAT `PA6=WB`

- `SetHardMinGfxClk (0x15, 1800)`：`resp=1`，实频 `1800–2200 MHz`：
  - 4 层 `2880×1800` 合成：`8.43 ms (118.6 fps)` → **`5.25 ms (190.5 fps)`**
  - 13-tap `2880×1800` 液态玻璃模糊：`17.56 ms (56.9 fps)` → **`8.16 ms (122.5 fps)`**
- `PA6=WB`（保留 `PA2/3/7=UC`）裸带宽：`VRAM→VRAM 28.2 GB/s`、`GART→GART 26.8 GB/s`、`GART→VRAM 29.1 GB/s`。

### 2.3 UEFI NVRAM 免 BIOS 切换 + 运行期 0 W 物理断电

- HP 8F06 BIOS F.03 NVRAM 全量 12 变量差量仅 2 字节：
  - `Setup`（`EC87D643-EBA4-4BB5-A1E5-3F3E36B20DA9`, 242 B）`+0x0dd`：`0x00` (Hybrid) ↔ `0x01` (Discrete) — **UEFI Boot Services 可写 (`EFI_SUCCESS`)**
  - `AMD_PBS_SETUP`（`A339D746-F678-49B3-9FC7-54CE0F9DF226`, 256 B）`+0x002`：`0x01` (Hybrid) ↔ `0x02` (Discrete) — `EndOfDxe` 后 `EFI_WRITE_PROTECTED (0x0008)`，但冷复位 POST 时由 BIOS PEI/DXE 按 `Setup+0x0dd` 自动同步。
- `igpu` 模式下运行期 `D3hot → PG00._OFF` 实测：`01:00.0 VID: 0x10de → 0xffff`、`NVRM=0`、`NMXAudio=0`、`EC gpu: 45°C → 0°C`、`cpu: 58°C → 53°C`。
- `SetApfsTrimTimeout = 0`：本机 NVMe 开机 `spaceman_scan_free_blocks` 从 **`14.501 s` → `0.000000 s`**。
