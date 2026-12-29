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
| **`igpu` (0 W dGPU off)** | `sudo bash scripts/gpumux.sh switch igpu && sudo shutdown -r now` | Official Hybrid | 610M 120 Hz + `-nvoff` (`NVRM=0, NMXAudio=0`) + boot-time `D3hot → PG00._OFF` physical power-cut (**`01:00.0 VID=0xffff`, `EC gpu=0°C`, 0 W**) + stays off across S0ix sleep/wake | **None** (RTX 5070 remains available in Windows/Linux) |
| **`discrete` (240 Hz dGPU)** | `sudo bash scripts/gpumux.sh switch discrete && sudo shutdown -r now` | Official Discrete | Automatic single cold reset via `GpuMuxSwitch.efi`, boots straight into **RTX 5070 12 GB @ 240 Hz** (no F10, no USB) | Switches BIOS to Discrete |
| **`hybrid` (dual GPU)** | `sudo bash scripts/gpumux.sh switch hybrid && sudo shutdown -r now` | Official Hybrid | Automatic single cold reset via `GpuMuxSwitch.efi`, 610M 120 Hz primary + RTX 5070 online (`nmxaudio=0`) | Switches BIOS to Hybrid |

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

### 2. Radeon 610M 512 MB UMA Patches (on top of `Yangcheng811/raphael-610m-gfx@v1.0.0`)

1. **Fire Range `1002:13C0` PCI ID support** (`kern_start.cpp`): supports Ryzen 9000HX (e.g. Ryzen 9 9955HX) 610M alongside Raphael `1002:164e`.
2. **QuartzCore 128-Pass Sync Wall 1-Byte Fix** (`umdpatch.cpp`, **disabled by default in `gpumux.sh` via `-rmbnoqcasync` on macOS 26**): zeroes `0xe38(%r15) = 0x80 → 0x00` in `CA::OGL::new_metal_context` (Stage Manager `waitUntilCompleted: 2,002 → 0`, 4.7× faster). **Important macOS 26 caveat**: because `dyld_shared_cache_x86_64h` resides on the `UF_COMPRESSED` sealed volume `os.dmgs1` (16 KB SHA-256 chunks), modifying `QuartzCore + 0x258ce4` in-place via `cs_validate_page` poisons the same 16 KB chunk and triggers `apfs_announce_hash_mismatch` (`EBADMSG 94` / `SIGBUS`) when Safari faults in `CAML::Context::push` (`QuartzCore + 0x25a76e`). `gpumux.sh` passes `-rmbnoqcasync` by default for rock-solid Safari stability (see `docs/FINDINGS.md`).
3. **SMU 13.0.5 GFXCLK Floor `SetHardMinGfxClk (0x15)`** (`smu.cpp`, `rmbgfxclk=1800` + `debug.rmb_gfxclk_min_mhz`): `resp=1`, lifts clock to `1800–2200 MHz`; 4-layer `2880×1800` composition **`8.43 ms → 5.25 ms` (190.5 fps)**, 13-tap Liquid Glass blur **`17.56 ms → 8.16 ms` (122.5 fps)**.
4. **512 MB VRAM Pool Governance: `vtrim` + `0x40`-Only GART Spill** (`vtrim.cpp`, `vramprof.cpp`, `rmbgttspill=1 rmbgttthresh=200`): spills only `0x40` (`canFallback=1` render targets/buffers) to 6 GB GART once live VRAM exceeds 200 MB (`fail=0` across 16+ GB). **Explicitly excludes `0xC0` (`IOSurface`)**, which we empirically proved causes Spotlight/Dock icon duplication when forced through `fallback()`.
5. **Surgical PAT `PA6 = WB` Kernel Patch** (`gpumux.sh`): sets only `PA6 = WB` while keeping `PA2/3/7 = UC`, delivering `28.2 GB/s` VRAM and `26.8 GB/s` GART bandwidth without breaking NullMoth `NVRM` MMIO.
6. **Reliable Consecutive S0ix Sleep/Wake on 610M (`A3.12` + `SleepHalt v2.12.1`)** (`firmware.cpp`, `display.cpp`): symmetric S0ix keep-alive for `AmdTtlServices` / `AMDHardware::powerOff/powerUpHW` (eliminates 5 s KIQ stamp timeouts and TMR teardown), synchronous DMCUB reset handling in `wrapWrite(DmcubCntl/DmcubInbox1Wptr)` (fixes the 10 ms race where `checkDmubStall()` read `RDPCSTX0` from CPU and killed PHY A on the 2nd sleep), and `PEGP@0` hide keys in `igpu` mode. Consecutive S1/S2/S3+ sleep/wake passes 100% with zero DMCUB stalls and zero KIQ timeouts.
7. **Zero Post-Wake Black Flash (`A3.15`)** (`display.cpp`, opt-out `-rmbkeepfec`): hooks `AMDRadeonX6000_AmdAgdcServices::getCapabilitiesOfPort` and clears `0x1400` (`bit 10 FEC | bit 12 DSC`) **strictly on internal eDP ports (`flags & 0x20000`)**. Because DCN 3.1.4 under Navi23 DAL never starts FEC (`ERROR: FEC is NOT running`), `displaypolicyd` previously failed wake link validation (`FEC enabled but not running`) and offlined/re-onlined `FB[0]` (~550 ms black flash). With `0x1400` cleared, eDP trains uncompressed at `4×HBR2` (`14.10 Gbps < 17.28 Gbps` for `2560×1600 @ 120 Hz` 8 bpc) and hits `displaypolicyd`'s native `link is good` / `Device addr 1.0 is same` fast path with zero flash.
8. **True Backlight Power-Off During Display & S0ix Sleep (`A3.16`)** (`display.cpp`, `firmware.cpp`, opt-out `-rmbnobloff`): fixes the 3-step bug where `setBacklight(0)` clamped duty to 10% + forced `PANEL_BLON = 1` and `wrapPanelDoIntSet` flipped `dsyp 0 → 2` 36 ms into sleep. On `bklt=0` / `brgt=0` / `ABM=0` / `WillSleep`, zeroes `BL_PWM_CNTL` duty and clears only `PsCntl` bit 0 (`PANEL_BLON`: `0x30011 → 0x30010`, leaving bit 4 panel VDD and eDP link untouched), then restores immediately on `WillPowerOn` (staying dark during lid-closed Dark Wake).

---

## Building

### `GpuMuxSwitch.efi` (no EDK II required, only macOS `clang` + `python3`)

```bash
bash uefi/build.sh
```

> **WARNING**: `Setup+0x0dd` and `AMD_PBS_SETUP+0x002` are verified specifically on **HP OMEN 16-ap1xxx (8F06, BIOS F.03)**. **Do NOT flash/run on other laptops or BIOS versions without first capturing your own NVRAM diff** via `gpumux.sh snap` & `gpumux.sh diff`!

### `RembrandtGfx` A3.16 Patches

```bash
git clone https://github.com/Yangcheng811/raphael-610m-gfx.git
cd raphael-610m-gfx
git apply /path/to/gpumux-610m-macos/patches/raphael-610m-gfx/rembrandtgfx-a316-fire-range.patch
cp /path/to/gpumux-610m-macos/patches/raphael-610m-gfx/{vtrim.cpp,vramprof.cpp} src/RembrandtGfx/
LILU=/path/to/Lilu/Lilu MKSDK=/path/to/MacKernelSDK ./scripts/build-mac.sh
```

---

## Credits & License

- **No** Apple binaries/kexts, AMD firmware `.bin` blobs, VBIOS dumps, or SMBIOS serials are included.
- `patches/raphael-610m-gfx/` is licensed under **GPL-2.0** following [Yangcheng811/raphael-610m-gfx](https://github.com/Yangcheng811/raphael-610m-gfx) and [caoshiyuan0211-blip/winmax2-2022-6800u-hackintosh](https://github.com/caoshiyuan0211-blip/winmax2-2022-6800u-hackintosh) (`vtrim.cpp` adapted from `wzh4869/Radeon-680M-Hackintosh`).
- Original components (`uefi/`, `scripts/`, `docs/`) are available under GPL-2.0 / MIT.
- Related projects: [s0ix-sleep-macos](https://github.com/Game-5040/s0ix-sleep-macos) · [nvmtl-perfpack-macos](https://github.com/Game-5040/nvmtl-perfpack-macos) · [gputemp-macos](https://github.com/Game-5040/gputemp-macos) · [hackintosh-hp-8f06-macos26](https://github.com/Game-5040/hackintosh-hp-8f06-macos26)
