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
| **核显 610M 注入 `CFG_LINK_FIXED_MAP=1`** | 冷启动永久黑屏（无画面）；日志实锤 `AGDP ModesetCallback #2` 返回 `1:1:0` → `notifyModeSet() Invalid return handle: 0` → `MemoryMapFramebuffer (0xe00002c2)` | 本机无 Apple 原厂 AMD GOP，注入后 `initializeFixedDisplayBinding()` 抢先静态绑定 `FB:0` 并导致 `detectDisplayOnLink`/`handleHotPlug` 跳过 AGDC `Event:Notify [8]`；内屏上线后本就已是 `isBuiltIn=YES`，严禁注入 |
| **屏蔽 `ChangeWakeProbe [80]`（A3.13）试图消醒后黑闪** | 清除了 `ChangeWakeProbe [80]` 事件，但醒后 ~550 ms 黑闪照旧 | 真正触发 `displaypolicyd` 醒后下线 `FB[0]` 的是 `No_Media_Mode exit` → `checkLink` 报 `FEC enabled but not running`（见下文 2.4 节） |
| **在核显激活态给 `06:00.0` 强写 `PMCSR=3 (D3hot)`** | `igpu` 模式刚进 `IOPlatformSleepAction` 即无 panic 硬件重启 | `AMDRadeonX6000` 正在驱动 `06:00.0` 时由外部强清 BME 并置 D3hot 触发 AMD SoC Sync Flood；`SleepHalt v2.12.1` 默认关闭 `gEnableIgpuD3` 后彻底消失 |
| **通过 `cs_validate_page` 原地修改 macOS 26 `dyld_shared_cache` 中的 `QuartzCore`（`qcSyncPat`）** | 核显下 Safari 频繁 `EXC_BAD_ACCESS / SIGBUS` 崩溃在 **`QuartzCore + 0x25a76e`**（`CAML::Context::push`，6/6 份 `.ips` 完全一致），内核报 `os.dmgs1 Data hash mismatch for 16384 bytes at offset 221167616` → `error 94 (EBADMSG)` | `dyld_shared_cache_x86_64h` 位于 `UF_COMPRESSED` 封存卷 `os.dmgs1`（16 KB SHA-256 校验块）；原地改第 1 页 `QuartzCore + 0x258ce4` 会污染共享页缓存，导致同一 16 KB 块内第 3 页 `+0x25a000` 缺页校验失败。现用 `-rmbnoqcasync` + 仅限 `WindowServer` 的 `AMD610MShim` 彻底替代 |
| **全局改写 `IOAccelerator` `MetalPluginName` 指向 `/Library/GPUBundles/AMD610MShim`** | 沙盒进程 `com.apple.WebKit.GPU`、`nsattributedstringagent` 触发 `Sandbox: deny(1) file-map-executable /Library/GPUBundles/AMD610MShim.bundle` | macOS 26 沙盒禁止 WebKit GPU 进程 mmap `/Library/GPUBundles/` 下的第三方包；在 `probe.cpp` 的 `copyProperty("MetalPluginName")` 中按 `proc_selfname` 仅对 `WindowServer` 返回 `AMD610MShim` 后 Sandbox Deny 降为 **0** |
| **`igpu` 仅隐藏 `01:00.0 (PEGP@0)` 而未隐藏同桥 `01:00.1 (NHDA@1)`** | 切核显重启后板载 ALC245 外放消失 | `PEGP@0` 隐去 `class-code` 后，Lilu `DeviceInfo` 误将 `01:00.1` (`040300`) 识别为 `audioBuiltinAnalog` 并由 AppleALC 改名为 `HDEF`，抢占真正板载 `GP17/AZAL@0,6`；同步隐藏 `01:00.1` 后恢复正常 |
| **`AMD610MShim` 对 `WindowServer` 的 `set_surface->finish` 直接空返回（跳过 `waitUntilScheduled`）** | 核显无线随航（`SidecarFix-Xe native420`）下半屏呈大面积绿色花屏并断连 | `CGDisplayStream` 在命令尚未提交至 GPU 队列时就读取同一 `IOSurface` 导致 Y/UV 平面撕裂；改用 `/Users/Shared/rmb-qcshim-waitsched` 降级为 `waitUntilScheduled` 后绿屏彻底消失且 59 fps 顺滑 |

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

### 2.4 核显 610M 连续 S0ix 睡眠毕业、醒后黑闪根治与睡眠关背光（A3.12 + A3.15 + A3.16）

1. **连续 S0ix 睡眠/唤醒全通（A3.12 + `SleepHalt v2.12.1` + `PEGP@0` 隐藏）**：
   - **孤儿 `IONDRVFramebuffer` 根因**：`igpu` 模式 `-nvoff` 禁用 NullMoth 后，若未给 `PEGP@0` 注入 `AAPL,iokit-ignore-ndrv` / `class-code=<ffffffff>` / `IOName="#display"` / `name="#display\0"`，兜底 `IONDRVFramebuffer` 挂上独显导致 `IOFramebuffer::systemWork()` 对全系统跳过 `kIOFBNotifyWillSleep`（90 s 超时 + 唤醒后 `WindowServer` 抢发帧撞死锁）并拖慢开机 60 s；仅在 `igpu` 模式隔离注入后，`IOGraphicsFamily` 睡前 ACK 降至 `299 ms`。
   - **S0ix 对称保活**：`-rmbnos3psp -rmbnos3mode2` 叠加 `AmdTtlServices` 与 `AMDHardware::powerOff/powerUpHW` 对称保活，避免 S0ix（APU 未掉电）下销毁 PSP TMR / KIQ COS 引发 `DMUB SCRATCH0 = 0` 或 5 s KIQ 超时。
   - **第 2 次睡眠黑屏根因（DMCUB 复位竞态）**：第 2 次入睡 `DAL::powerDown()` 复位 DMCUB 写 `WPTR=0` 时，10 ms 轮询线程尚未置 `CNTL2|=1`，致 `checkDmubStall()` 误触发并从 CPU 裸读 `RDPCSTX0` 72 次打死 PHY A；在 `wrapWrite(DmcubCntl/DmcubInbox1Wptr)` 同步调用 `dmubResetForLoad()` 并禁止非 `-rmbphypoll` 下的 `RDPCSTX0` CPU 读后，连续 S1/S2/S3+ 睡眠 100% 亮屏恢复。
2. **醒后 ~550 ms 黑闪根治（A3.15）**：
   - `/var/log/displaypolicy/displaypolicyd.6:0:0.log` 实锤：开机时 `AMDRadeonX6000_AmdAgdcServices::getCapabilitiesOfPort` 上报 `kAGDCPortCapability = 0x103141f`（含 `0x1400 = FEC | DSC`），但 DCN 3.1.4 在 Navi23 DAL 下从未跑起 FEC（开机即报 `ERROR: FEC is NOT running, based on running indicator`）；每次 S0ix 唤醒 `checkLink` 读出 `bitRate 20:20`、`laneCount 4:4`、`status 77/77` 全健康，却仅因 `FEC enabled but not running` 判 `link is bad` 并强行 `FB[0] - OFF` → `DP link down` → ~550 ms 重连。
   - **修复**：挂钩 `getCapabilitiesOfPort`，仅对内部 eDP（`flags & 0x20000`）原子清除 `0x1400`（逃生口 `-rmbkeepfec`）。实机验收：`kAGDCPortCapability: 103001f`、`Sync LinkTrain: SST, 4 lanes @ HBR2 FEC disabled`、`maxBandwidth 17190 Mbps`（`2560×1600 @ 120 Hz 8 bpc` 仅需 `14.10 Gbps`），连续两次唤醒均直接命中 `Port non-scanned FB[ 0 ] link is good` → `Device addr 1.0 is same`，**零下线、零黑闪**。
3. **睡眠/息屏背光彻底关闭（A3.16）**：
   - 现场实锤三连击：① `bklt set 0` 被 `setBacklight(0)` 强制抬回 10% 并置 `PsCntl |= 1`（`PANEL_BLON = 1`）；② 36 ms 后 `corebrightnessd` 在 `dsyp == 0` 态写 `linear-brightness` 时被 `wrapPanelDoIntSet` 强翻 `dsyp 0 → 2`，反手把 `BL_PWM_CNTL` 拉回用户亮度；③ `PMDisplaySleep` 早于 `WillSleep` 2 s 致 `eDP POWER_OFF` 被拦，睡眠全程背光常亮。
   - **修复**：新增 `setBacklightOff` / `backlightSetPower`（逃生口 `-rmbnobloff`），息屏（`bklt/brgt/ABM = 0`）与 `WillSleep` 时清零 `BL_PWM_CNTL` 占空比并仅清除 `PsCntl` bit 0（`PANEL_BLON`: `0x30011 → 0x30010`，保留 bit 4 VDD 不影响 eDP 链路与零黑闪唤醒），在 `gBlOff || gInSleepDown` 时禁止 `wrapPanelDoIntSet` 强翻 `dsyp`，并于 `WillPowerOn` 秒恢复原亮度（静默 Dark Wake 不亮屏）。实机连续两次睡眠/唤醒验收全通。

### 2.5 240 Hz eDP DSC、池化 GTT v2.5、`AMD610MShim` v1.2 与 59 fps 核显随航（A3.17 → A3.22）

1. **240 Hz eDP DSC + 零黑闪 S0ix 唤醒兼得（A3.21，`[已验证]`）**：
   - 反汇编 `/usr/libexec/displaypolicyd` 证实：`shouldEnableDSC`（`0x10001215a`）仅判断 `kAGDCPortCapability` bit 12（`0x1000`），而 `shouldEnableFEC`（`0x100011f98`）仅判断 bit 10（`0x0400`）。
   - 新增 `-rmbkeepdsc`（`display.cpp` `wrapGetPortCap` 仅清 `0x0400` 保留 `0x1000` → `0x103101f`），配合上游 3 处 `edp-dsc` 二进制补丁与 `voteDispClk` 1200 MHz，叠加 `DisplayProductID-cd1-240hz`（60/120/165/240 Hz + `ppmm=8.4`）。
   - 实机验证：`1440×900 (px 2880×1800) @ 240.00 Hz`，`CVDisplayLink` 实测 **`240.12 Hz`（`avg 4.165 ms`, `>6 ms = 0`）**，`displaypolicyd` 显示 `kAGDCPortCapability: 103101f`、`FEC disabled`、`dscMaxBpp 30 maxBandwidth 64460 Mbps`；S0ix 唤醒命中 `link is good` → `Device addr 1.0 is same`，**240 Hz 与零黑闪兼得**。
2. **池化 GTT v2.5 + `WS VRAM Fast-Path cap=180 MB`（A3.19 / A3.20 / A3.22，`[已验证]`）**：
   - 合并上游 `Yangcheng811/raphael-610m-gfx` `v1.2.1`（`7707f18c`）：在 macOS 26.7.3 (`25G342`) `SystemKernelExtensions.kc` 核实 `IOAccelMemory::pruneOrphanedMappings`（`numMaps=+0x5a, maps=+0x50`）与 `IOAccelSysMemory::flushProcessorCacheForOut`（`md=+0xd0`），启用同步 CPU `bzero` + 刷缓存 + 清理孤立映射（`rmbgttcpuzero=1 rmbgttgpuzero=0 rmbgttprunemaps=2`），消除 `SDMA0_PAGE` 队头阻塞。
   - 叠加本机 `WS VRAM Fast-Path`（`cap=180 MB`）保留 WindowServer 合成热表面在 VRAM。实机运行统计：`routed=21,265/19,876 MB`, `pool(hit=17,986 miss=3,279)`, `cpuZero=17,991(fail=0)`, `pruned=17,991`, `gpuZero=0`, `WS VRAM kept=4,155`, `vram live=179.7 MB / peak=199.8 MB`, `allocFail=0`, `gartUsedBytes` 降约 **75%**（`2.08 GB → 477 MB`）。
3. **仅作用于 `WindowServer` 的 `AMD610MShim` v1.2（A3.20，`[已验证]`）**：
   - `probe.cpp` 在 `copyProperty("MetalPluginName")` 仅对 `proc_selfname == "WindowServer"` 返回 `AMD610MShim`，不改写 `os.dmgs1` 也不触发 WebKit 沙盒拒绝（`Sandbox Deny: 0`）。
   - 发现 2-CU 610M 在 macOS 26 台前调度中核心瓶颈已从同步墙转移为每帧 60–100 个大画布 `MTLRenderCommandEncoder` 导致单帧 GPU 渲染 `25–50 ms`（`2-CU` 像素填充物理上限）。
4. **核显 610M 无线随航 59 fps（`sidecar-igpu.sh`，`[已验证]`）**：
   - `cpu420` 模式在 `2732×2048` BGRA 表面 `IOSurfaceLock` 平均阻塞 `34–44 ms`（`st0=2..3 fps`）；切 `native420` 避开锁帧后，配合 `/Users/Shared/rmb-qcshim-waitsched` 消除异步下半屏绿屏，配 `x264 + VBV=16000` 实测 `st0=59 fps`, `lock_avg=0.00 ms`, `csc_avg=0.00 ms`, `Enc_time=12.9–15.4 ms`, `gap_avg=17.0 ms`；守护脚本按 `-nvoff` 自动切换 `SidecarFix-Xe` / `SidecarFix-NV`。
