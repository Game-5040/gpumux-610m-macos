# gpumux-610m-macos

English | [简体中文](README.md)

**Zero-BIOS 3-mode GPU MUX switching (`igpu` 0 W dGPU power-cut / `hybrid` / `discrete` 240 Hz) + 512 MB UMA optimizations for AMD Fire Range / Raphael Radeon 610M + NVIDIA Blackwell (NullMoth) laptops on macOS 26 Tahoe.**

Verified hardware: **HP OMEN 16-ap1xxx (Board `8F06`, BIOS `F.03`) · AMD Ryzen 9 9955HX (Radeon 610M `1002:13C0`) + NVIDIA RTX 5070 Laptop 12 GB (NullMoth 3.4.1) · macOS 26.7.3 (`25G342`) · OpenCore 1.0.8 RELEASE**.

> **Design principles**: **Zero hidden BIOS modding (no `Smokeless_UMAF`)**, keeps OpenCore `DisableVariableWrite = True` intact, and leaves Windows 11 / Ubuntu dual/tri-boot untouched.

---

## Highlights & Real-Hardware Results

### 1. Zero-BIOS 3-Mode Switching (`GpuMuxSwitch.efi` + `gpumux.sh`)

| Mode | Command | BIOS MUX | macOS State | Win/Linux Impact |
| :--- | :--- | :--- | :--- | :--- |
| **`igpu` (0 W dGPU off)** | `sudo bash scripts/gpumux.sh switch igpu && sudo shutdown -r now` | Official Hybrid | **610M 240 Hz eDP DSC** (`-rmbkeepdsc`) + `-nvoff` + boot-time `D3hot → PG00._OFF` physical power-cut (**`01:00.0 VID=0xffff`, `EC gpu=0°C`, 0 W**) + zero-flash/backlight-off/400 MHz-sleep S0ix + **59 fps wireless Sidecar** | **None** (RTX 5070 remains available in Windows/Linux) |
| **`discrete` (240 Hz dGPU)** | `sudo bash scripts/gpumux.sh switch discrete && sudo shutdown -r now` | Official Discrete | Automatic single cold reset via `GpuMuxSwitch.efi`, boots straight into **RTX 5070 12 GB @ 240 Hz** (no F10, no USB) | Switches BIOS to Discrete |
| **`hybrid` (dual GPU)** | `sudo bash scripts/gpumux.sh switch hybrid && sudo shutdown -r now` | Official Hybrid | Automatic single cold reset via `GpuMuxSwitch.efi`, 610M 240 Hz primary + RTX 5070 online (`nmxaudio=0`) | Switches BIOS to Hybrid |

- **Freestanding UEFI 2.x Driver `GpuMuxSwitch.efi` (`16,384 B`, zero SMM, zero ACPI, zero SSE)**:
  - Loaded at OpenCore `UEFI -> Drivers[0]` (before `OpenRuntime.efi`, bypassing `DisableVariableWrite = True` cleanly in UEFI Boot Services).
  - Diffing all 12 AMI Setup NVRAM variables between official F10 Hybrid and Discrete revealed **exactly 2 changed bytes** (`Setup+0x0dd`: `0x00↔0x01`, `AMD_PBS_SETUP+0x002`: `0x01↔0x02`).
  - While `AMD_PBS_SETUP` is variable-locked at `EndOfDxe` (`EFI_WRITE_PROTECTED 0x0008`), **`Setup+0x0dd` returns `EFI_SUCCESS`**. Writing `Setup+0x0dd`, verifying all 242 bytes, and calling `ResetSystem(EfiResetCold)` causes HP BIOS F.03 PEI/DXE to **automatically sync `AMD_PBS_SETUP+0x002` and flip the hardware MUX during POST**.
  - Deletes `\EFI\OC\gpumux.req` **first** to make boot loops mathematically impossible, and logs full status codes to `\EFI\OC\gpumux.log`.
- **True 0 W Runtime dGPU Power-Off (`SleepHalt` v2.12.1 + `com.shang.igpu-dgpu-off`)**:
  - Uses NullMoth's native `-nvoff` boot-arg across all 5 `/Library/Extensions` kexts (`NVRM`, `NVRMFB`, `NVRMAGDC`, `NVAccel`, `NMXAudio`), disables `GPUTemp`, and injects the 4 Dortania hide properties on `PEGP@0` strictly in `igpu` mode (preventing orphan `IONDRVFramebuffer` from blocking `IOGraphicsFamily` sleep notifications and eliminating the 60 s `GPUWrangler` boot stall; automatically stripped when switching to `discrete`/`hybrid`).
  - After desktop boot, `kern.s0halt_dgpu_off` (hard-gated on `-nvoff`; `v2.12.1` disables `gEnableIgpuD3` under `s0full=1` to prevent Sync Flood on active 610M and guards `GPOF` with `VID == 0x10DE`) transitions `01:00.1` and `01:00.0` cleanly into **PCIe D3hot** before invoking `\_SB.PEP.GPOF` (`PG00._OFF`).
  - Updated `SSDT-LPS0.dsl` guards `GPOF` with `GSTA() == Zero -> Return (Zero)` so `SleepHalt` never calls `GPON` upon S0ix wake.
- **Boot & Display Polish**:
  - `SetApfsTrimTimeout = 0`: reduced NVMe boot-time APFS TRIM stall from **`14.50 s` → `0.000000 s`**.
  - `fix-login-scale`: adds Apple's native `target-default-ppmm = 8.4` (`2880 / 345 mm`) to `DisplayProductID-cd1` and syncs `root` (`loginwindow`) `ByHost` WindowServer prefs, eliminating the `1280×800 → 1440×900` black flash on login.

### 2. Radeon 610M 512 MB UMA Patches (**A3.23**, on top of `Yangcheng811/raphael-610m-gfx` + upstream `v1.2.1` GTT v2.5)

1. **Fire Range `1002:13C0` PCI ID support** (`kern_start.cpp`): supports Ryzen 9000HX (e.g. Ryzen 9 9955HX) 610M alongside Raphael `1002:164e`.
2. **Pooled GTT Overflow v2.5 + WindowServer VRAM Fast-Path (`A3.19 → A3.22`)** (`probe.cpp`, merged upstream `v1.2.1` `7707f18c`): `rmbgttoverflow=3 rmbworkingset=2048` routes large allocations through a pooled GTT allocator with synchronous CPU `bzero` + `flushProcessorCacheForOut` + `pruneOrphanedMappings()` (`cpuZero=pruned=17,991, fail=0, allocFail=0`, cutting `gartUsedBytes` by ~75% from `2.08 GB` to `477 MB`), paired with `WS VRAM Fast-Path` (`cap=180 MB`, `kept=4,155`, `live=179.7 MB / peak=199.8 MB`) to keep WindowServer hot surfaces in fast VRAM.
3. **Zero-`os.dmgs1` Per-Process 128-Pass Async Bypass (`AMD610MShim` v1.2 + `rmbqcshim=1`, `A3.20`)** (`probe.cpp`, `shim/AMD610MShim.m`): replaces in-place `QuartzCore` patching (`-rmbnoqcasync` stays ON, eliminating Safari `os.dmgs1` `SIGBUS`). `copyProperty("MetalPluginName")` serves `/Library/GPUBundles/AMD610MShim` **only to `WindowServer`**, leaving all sandboxed processes (including `WebKit.GPU`) on native `AMDRadeonX6000MTLDriver` (**0 sandbox denials**). Supports `/Users/Shared/rmb-qcshim-waitsched` to downgrade `finish` to `waitUntilScheduled` for glitch-free `CGDisplayStream` / Sidecar capture.
4. **Native 240 Hz eDP DSC + Zero-Flash Wake + Post-Wake `1200 MHz` `dispclk` Preservation (`A3.21` / `A3.23`)** (`display.cpp`, `dmub.cpp`, `firmware.cpp`, `display/DisplayProductID-cd1-240hz`, `scripts/enable-240hz.sh`): `-rmbkeepdsc` clears only bit 10 (`0x0400` FEC) while keeping bit 12 (`0x1000` DSC) for `1440×900 (2880×1800) @ 240.00 Hz` (`CVDisplayLink 240.12 Hz`) with zero 550 ms S0ix wake flash. **`A3.23`** fixes the ~50 s post-wake screen corruption & `IOAccelDisplayPipe (fbindex=0) transaction stamp index 40 time out` hang on 240 Hz (`1175.04 MHz` pclk): previously `dmub.cpp` unconditionally voted `SetDispclk(600)/SetDppclk(600)` on every S0ix DMCUB release while `voteDispClk()`'s stale `static cur=1187` cache skipped restoring `1200 MHz`; A3.23 adds `IOLock` serialization to `vbiosSmcSend()`, votes `dispClkWantedMhz()` on wake DMCUB release + idempotent `dispClkReapply("HasPoweredOn")`, and exposes live `dispclk:` telemetry in `debug.rmb_vram_prof` (`grant=1200/1200MHz, dmubRel=2, wake=1, allocFail=0`; escape hatch `-rmbnodispclkwake`).
5. **SMU 13.0.5 GFXCLK Floor + 400 MHz Sleep Downclock (`A3.17`)** (`smu.cpp`, `rmbgfxclk=1800`): lifts active clock to `1800–2200 MHz` (4-layer composition `5.25 ms`, 13-tap blur `8.16 ms`) and drops floor to `400 MHz` during S0ix sleep (`smuclk slp=1/1`).
6. **Surgical PAT `PA6 = WB` Kernel Patch** (`gpumux.sh`): sets only `PA6 = WB` while keeping `PA2/3/7 = UC` (`28.2 GB/s` VRAM, `26.8 GB/s` GART, NullMoth `NVRM` safe).
7. **Reliable Consecutive S0ix Sleep/Wake + True Backlight Power-Off (`A3.12` / `A3.16`)** (`firmware.cpp`, `display.cpp`, `SleepHalt v2.12.1`): symmetric S0ix keep-alive, synchronous DMCUB reset, `PEGP@0` + `NHDA@1` hide keys in `igpu` mode (preventing AppleALC from hijacking onboard ALC245), and clean `BL_PWM_CNTL = 0` + `PANEL_BLON` clear (`0x30011 → 0x30010`) during display/S0ix sleep.
8. **59 fps Wireless Sidecar on 610M iGPU (`scripts/sidecar-igpu.sh`, Zero-Sudo)**: auto-switches Sidecar encoding by `-nvoff`: in `igpu` mode enables `SidecarFix-Xe` (`x264 + native420 + VBV=16000`) + `/Users/Shared/rmb-qcshim-waitsched` (**59 fps @ `2732×2048` HiDPI, `lock_avg=0.00 ms`, `Enc_time 12.9–15.4 ms`**); in `discrete`/`hybrid` restores RTX 5070 hardware `SidecarFix-NV`.

---

## Building

### `GpuMuxSwitch.efi` (no EDK II required, only macOS `clang` + `python3`)

```bash
bash uefi/build.sh
```

> **WARNING**: `Setup+0x0dd` and `AMD_PBS_SETUP+0x002` are verified specifically on **HP OMEN 16-ap1xxx (8F06, BIOS F.03)**. **Do NOT flash/run on other laptops or BIOS versions without first capturing your own NVRAM diff** via `gpumux.sh snap` & `gpumux.sh diff`!

### `RembrandtGfx` A3.23 Patches

```bash
git clone https://github.com/Yangcheng811/raphael-610m-gfx.git
cd raphael-610m-gfx
git checkout v1.0.0
git apply /path/to/gpumux-610m-macos/patches/raphael-610m-gfx/rembrandtgfx-a323-fire-range.patch
cp /path/to/gpumux-610m-macos/patches/raphael-610m-gfx/{vtrim.cpp,vramprof.cpp} src/RembrandtGfx/
LILU=/path/to/Lilu/Lilu MKSDK=/path/to/MacKernelSDK ./scripts/build-mac.sh
```

---

## Credits & License

- **No** Apple binaries/kexts, AMD firmware `.bin` blobs, VBIOS dumps, or SMBIOS serials are included.
- `patches/raphael-610m-gfx/` is licensed under **GPL-2.0** following [Yangcheng811/raphael-610m-gfx](https://github.com/Yangcheng811/raphael-610m-gfx) and [caoshiyuan0211-blip/winmax2-2022-6800u-hackintosh](https://github.com/caoshiyuan0211-blip/winmax2-2022-6800u-hackintosh) (`vtrim.cpp` adapted from `wzh4869/Radeon-680M-Hackintosh`).
- Original components (`uefi/`, `scripts/`, `docs/`) are available under GPL-2.0 / MIT.
- Related projects: [omen-control-macos](https://github.com/Game-5040/omen-control-macos) · [s0ix-sleep-macos](https://github.com/Game-5040/s0ix-sleep-macos) · [nvmtl-perfpack-macos](https://github.com/Game-5040/nvmtl-perfpack-macos) · [gputemp-macos](https://github.com/Game-5040/gputemp-macos) · [hackintosh-hp-8f06-macos26](https://github.com/Game-5040/hackintosh-hp-8f06-macos26)
