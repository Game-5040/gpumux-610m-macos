#!/usr/bin/env bash
set -euo pipefail

SELF="$0"
ACTION="${1:-status}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
KEXT_ORIG="${ROOT}/tools/fanctl/official/kext/ECFanPMIO-orig.kext"
RMB_KEXT="${ROOT}/tools/amd-igpu/build/RembrandtGfx.kext"
PNLF_SRC="${ROOT}/tools/amd-igpu/SSDT-PNLF.aml"
LPS0_SRC="${ROOT}/sleep-research/phase1/SSDT-LPS0.aml"
SLEEPHALT_SRC="${ROOT}/sleep-research/phase1/SleepHalt.kext"
ROM_SRC="${ROOT}/tools/amd-igpu/roms/610m-13c0-73ff-aug.rom"
DAEMON_SCRIPT="/usr/local/libexec/igpu-dgpu-off.sh"
DAEMON_PLIST="/Library/LaunchDaemons/com.shang.igpu-dgpu-off.plist"
DAEMON_LABEL="com.shang.igpu-dgpu-off"
EFI_DRV_SRC="${ROOT}/tools/amd-igpu/gpumux-efi/GpuMuxSwitch.efi"
BACKUP_DIR="${ROOT}/tools/amd-igpu/backups/gpumux"
SNAP_DIR="${ROOT}/tools/amd-igpu/nvram-snaps"
EDID_DEST="/Library/Displays/Contents/Resources/Overrides/DisplayVendorID-9e5/DisplayProductID-cd1"
EDID_ORIG="${ROOT}/tools/amd-igpu/backups/DisplayProductID-cd1.orig"
EDID_120="${ROOT}/tools/amd-igpu/DisplayProductID-cd1-120hz"
EDID_240="${ROOT}/tools/amd-igpu/DisplayProductID-cd1-240hz"

KEY_PBS="A339D746-F678-49B3-9FC7-54CE0F9DF226:AMD_PBS_SETUP"
KEY_SETUP="EC87D643-EBA4-4BB5-A1E5-3F3E36B20DA9:Setup"

die() { echo "错误: $*" >&2; exit 1; }

need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "需要 root 权限，请运行:"
    echo "  sudo bash $SELF $*"
    exit 1
  fi
}

ESP_DEV=""
ESP_MNT=""
WE_MOUNTED=0

mount_esp() {
  ESP_DEV="$(diskutil list internal physical | awk '/EFI/ {print $NF; exit}')"
  [ -n "${ESP_DEV}" ] || die "找不到内置硬盘 EFI 分区"
  ESP_MNT="$(diskutil info "${ESP_DEV}" | awk -F': *' '/Mount Point:/ {print $2}')"
  if [ -z "${ESP_MNT}" ]; then
    if ! diskutil mount "${ESP_DEV}" >/dev/null 2>&1; then
      die "挂载 ${ESP_DEV} 失败（若提示脏卷，请先运行: sudo diskutil repairVolume ${ESP_DEV}）"
    fi
    WE_MOUNTED=1
    ESP_MNT="$(diskutil info "${ESP_DEV}" | awk -F': *' '/Mount Point:/ {print $2}')"
  fi
  [ -n "${ESP_MNT}" ] && [ -d "${ESP_MNT}/EFI/OC" ] || die "ESP 缺少 EFI/OC (${ESP_DEV} -> ${ESP_MNT})"
}

cleanup_esp() {
  if [ "${WE_MOUNTED}" -eq 1 ] && [ -n "${ESP_DEV}" ]; then
    diskutil unmount "${ESP_DEV}" >/dev/null 2>&1 || true
    WE_MOUNTED=0
  fi
}

decode_nvram_mode() {
  /usr/bin/python3 - "${KEY_PBS}" "${KEY_SETUP}" <<'PY'
import plistlib, subprocess, sys
kp, ks = sys.argv[1], sys.argv[2]
def rd(k):
    p = subprocess.run(["nvram", "-x", k], capture_output=True)
    if p.returncode != 0:
        return None
    d = plistlib.loads(p.stdout)
    v = d.get(k)
    return v if isinstance(v, (bytes, bytearray)) else None
bp = rd(kp)
bs = rd(ks)
if not bp or not bs or len(bp) != 256 or len(bs) != 242:
    print(f"未知 (AMD_PBS={len(bp) if bp else 'ERR'}, Setup={len(bs) if bs else 'ERR'})")
    raise SystemExit(0)
pv, sv = bp[0x002], bs[0x0dd]
if pv == 0x01 and sv == 0x00:
    name = "Hybrid (610M+5070)"
elif pv == 0x02 and sv == 0x01:
    name = "Discrete (RTX 5070 独显直连)"
else:
    name = "未知组合"
print(f"{name} [AMD_PBS+0x002=0x{pv:02x}, Setup+0x0dd=0x{sv:02x}]")
PY
}

cmd_status() {
  echo "=== Phase B GPU MUX 状态 (三模式免 BIOS 切换: discrete / hybrid / igpu) ==="
  echo "当前已引导 GPU:"
  system_profiler SPDisplaysDataType 2>/dev/null | grep -E 'Chipset Model:|VRAM|Resolution:|UI Looks like:' | head -n 10 || true
  echo "BIOS NVRAM 显卡模式: $(decode_nvram_mode)"
  local dgpu_vid nv_inst nmx_inst
  dgpu_vid="$(sysctl -n kern.s0halt_status 2>/dev/null | sed -n 's/.*live=\([0-9a-fA-F]\{4\}\).*/\1/p' || true)"
  nv_inst="$(ioreg -rn NVRM -w0 2>/dev/null | grep -c 'class NVRM,' || true)"
  nmx_inst="$(ioreg -rn NMXAudio -w0 2>/dev/null | grep -c 'class NMXAudio,' || true)"
  if [ "${dgpu_vid}" = "ffff" ]; then
    echo "独显物理状态: 已物理断电 0W (01:00.0 VID=0xffff, NVRM实例=${nv_inst}, NMXAudio=${nmx_inst})"
  elif [ -n "${dgpu_vid}" ]; then
    echo "独显物理状态: 通电在线 (01:00.0 VID=0x${dgpu_vid}, NVRM实例=${nv_inst}, NMXAudio=${nmx_inst})"
  else
    echo "独显物理状态: NVRM实例=${nv_inst}, NMXAudio=${nmx_inst}"
  fi
  echo "UEFI 驱动产物: $([ -f "${EFI_DRV_SRC}" ] && echo "就绪 ($(stat -f%z "${EFI_DRV_SRC}") B)" || echo "缺失")"
  echo "开机自动断独显守护: $([ -f "${DAEMON_PLIST}" ] && [ -x "${DAEMON_SCRIPT}" ] && echo "已安装 (${DAEMON_LABEL})" || echo "未安装（运行 sudo bash ${SELF} install-daemon 免重启开启）")"
  if [ -d "${SNAP_DIR}" ]; then
    local snaps
    snaps="$(ls -1 "${SNAP_DIR}"/*.json 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.json$//' | tr '\n' ' ' || true)"
    echo "已存 NVRAM 快照: ${snaps:-无}"
  fi
  echo "610M 状态: $(sysctl -n debug.rmb_vram_prof 2>/dev/null | sed -n '2p' || echo '未加载 (独显模式)')"
  echo "Zfan EC : $(sysctl -n kern.ecfan 2>/dev/null || echo '不可读')"
  echo "用法: sudo bash ${SELF} switch <igpu|hybrid|discrete> | fix-login-scale [rollback] | install-daemon | log | rollback"
}

cmd_log() {
  need_root "log"
  mount_esp
  trap cleanup_esp EXIT
  local lf="${ESP_MNT}/EFI/OC/gpumux.log"
  local rf="${ESP_MNT}/EFI/OC/gpumux.req"
  echo "=== GpuMuxSwitch.efi 运行日志 ==="
  if [ -f "${lf}" ]; then
    cat "${lf}"
  else
    echo "尚无 ${lf}"
  fi
  if [ -f "${rf}" ]; then
    echo "待执行请求 (${rf}): $(cat "${rf}")"
  else
    echo "待执行请求: 无"
  fi
}

cmd_snap() {
  local label="${2:-}"
  [ -n "${label}" ] || die "请指定快照名，例如: bash $SELF snap hybrid"
  case "${label}" in
    *[!A-Za-z0-9._-]*) die "快照名仅允许字母/数字/._-" ;;
  esac
  mkdir -p "${SNAP_DIR}"
  local out="${SNAP_DIR}/${label}.json"

  /usr/bin/python3 - "${out}" "${label}" <<'PY'
import hashlib, json, plistlib, subprocess, sys, time, uuid

out_path, label = sys.argv[1], sys.argv[2]

def read_nvram_bytes(key):
    p = subprocess.run(["nvram", "-x", key], capture_output=True)
    if p.returncode != 0:
        return None
    d = plistlib.loads(p.stdout)
    v = d.get(key)
    return bytes(v) if isinstance(v, (bytes, bytearray)) else None

std = read_nvram_bytes("4599D26F-1A11-49B8-B91F-858745CFF824:StdDefaults")
assert std is not None, "无法读取 StdDefaults"

entries = []
off = 0
while off + 10 <= len(std) and std[off:off+4] == b"NVAR":
    sz = int.from_bytes(std[off+4:off+6], "little")
    gidx = std[off+10]
    body = std[off+11:off+sz]
    nul = body.find(b"\x00")
    name = body[:nul].decode("ascii", "replace")
    entries.append((gidx, name))
    off += sz

tail = std[off:]
guids = []
for i in range(len(tail) // 16):
    chunk = tail[len(tail) - (i + 1) * 16 : len(tail) - i * 16]
    guids.append(str(uuid.UUID(bytes_le=chunk)).upper())

vars_dump = {}
for gidx, name in entries:
    if gidx >= len(guids):
        continue
    key = f"{guids[gidx]}:{name}"
    raw = read_nvram_bytes(key)
    if raw is not None:
        vars_dump[name] = {
            "guid": guids[gidx],
            "len": len(raw),
            "sha256": hashlib.sha256(raw).hexdigest()[:16],
            "hex": raw.hex(),
        }

gpus = subprocess.run(["system_profiler", "SPDisplaysDataType"], capture_output=True, text=True).stdout
gpu_lines = [ln.strip() for ln in gpus.splitlines() if "Chipset Model:" in ln]

doc = {
    "label": label,
    "timestamp": time.strftime("%Y-%m-%d %H:%M:%S"),
    "gpus": gpu_lines,
    "vars": vars_dump,
}
with open(out_path, "w", encoding="utf-8") as fp:
    json.dump(doc, fp, indent=2, sort_keys=True)

print(f"=== 已保存 UEFI NVRAM 快照: {label} ({len(vars_dump)} 个变量) ===")
print(f"文件: {out_path}")
print(f"当前 GPU: {', '.join(gpu_lines) if gpu_lines else '未知'}")
for k in ("Setup", "ROM_CMN", "AMD_PBS_SETUP", "AmdSetupRPL"):
    if k in vars_dump:
        v = vars_dump[k]
        print(f"  {k:14s} len={v['len']:4d} sha={v['sha256']}")
PY
}

cmd_diff() {
  local a="${2:-}"
  local b="${3:-}"
  [ -n "${a}" ] && [ -n "${b}" ] || die "用法: bash $SELF diff <快照A> <快照B>"
  local fa="${SNAP_DIR}/${a}.json"
  local fb="${SNAP_DIR}/${b}.json"
  [ -f "${fa}" ] || die "找不到快照: ${fa}"
  [ -f "${fb}" ] || die "找不到快照: ${fb}"

  /usr/bin/python3 - "${fa}" "${fb}" <<'PY'
import json, sys

da = json.load(open(sys.argv[1], "r", encoding="utf-8"))
db = json.load(open(sys.argv[2], "r", encoding="utf-8"))
print(f"=== UEFI NVRAM 差异: {da['label']} -> {db['label']} ===")
print(f"A ({da['timestamp']}): {', '.join(da.get('gpus', []))}")
print(f"B ({db['timestamp']}): {', '.join(db.get('gpus', []))}")

keys = sorted(set(da["vars"]) | set(db["vars"]))
total_changed = 0
for k in keys:
    va = da["vars"].get(k)
    vb = db["vars"].get(k)
    if not va or not vb:
        print(f"  {k}: 仅一侧存在 (A={bool(va)}, B={bool(vb)})")
        total_changed += 1
        continue
    if va["hex"] == vb["hex"]:
        continue
    ba = bytes.fromhex(va["hex"])
    bb = bytes.fromhex(vb["hex"])
    diffs = [(i, ba[i], bb[i]) for i in range(min(len(ba), len(bb))) if ba[i] != bb[i]]
    total_changed += len(diffs)
    print(f"  [{k}] ({va['guid']}) len={len(ba)}->{len(bb)} 差异字节={len(diffs)}:")
    for o, x, y in diffs[:20]:
        print(f"    +0x{o:03x}: 0x{x:02x} -> 0x{y:02x}")
    if len(diffs) > 20:
        print(f"    ... 其余 {len(diffs) - 20} 字节省略")

if total_changed == 0:
    print("  （所有变量字节一致）")
PY
}

restore_efi_from() {
  local bdir="$1"
  local oc="${ESP_MNT}/EFI/OC"
  [ -f "${bdir}/config.plist" ] || die "备份不完整: ${bdir}"
  cp -f "${bdir}/config.plist" "${oc}/config.plist"
  rm -f "${oc}/gpumux.req"
  if [ -d "${bdir}/ECFanPMIO.kext" ]; then
    rm -rf "${oc}/Kexts/ECFanPMIO.kext"
    COPYFILE_DISABLE=1 cp -RX "${bdir}/ECFanPMIO.kext" "${oc}/Kexts/"
    find "${oc}/Kexts/ECFanPMIO.kext" -name '._*' -delete 2>/dev/null || true
  fi
  if [ -d "${bdir}/SleepHalt.kext" ]; then
    rm -rf "${oc}/Kexts/SleepHalt.kext"
    COPYFILE_DISABLE=1 cp -RX "${bdir}/SleepHalt.kext" "${oc}/Kexts/"
    find "${oc}/Kexts/SleepHalt.kext" -name '._*' -delete 2>/dev/null || true
  fi
  if [ -f "${bdir}/GpuMuxSwitch.efi" ]; then
    cp -f "${bdir}/GpuMuxSwitch.efi" "${oc}/Drivers/GpuMuxSwitch.efi"
  else
    rm -f "${oc}/Drivers/GpuMuxSwitch.efi"
  fi
  if [ -f "${bdir}/SSDT-LPS0.aml" ]; then
    cp -f "${bdir}/SSDT-LPS0.aml" "${oc}/ACPI/SSDT-LPS0.aml"
  fi
  if [ -f "${bdir}/SSDT-DGPU-OFF.aml" ]; then
    cp -f "${bdir}/SSDT-DGPU-OFF.aml" "${oc}/ACPI/SSDT-DGPU-OFF.aml"
  else
    rm -f "${oc}/ACPI/SSDT-DGPU-OFF.aml"
  fi
  if [ -f "${bdir}/DisplayProductID-cd1" ]; then
    cp -f "${bdir}/DisplayProductID-cd1" "${EDID_DEST}"
  fi
  plutil -lint "${oc}/config.plist" >/dev/null
}

apply_efi_profile() {
  local target="$1"
  local write_req="$2"
  local oc="${ESP_MNT}/EFI/OC"
  local cfg="${oc}/config.plist"

  # 1. 部署 GpuMuxSwitch.efi、防唤醒误通电版 SSDT-LPS0.aml 与 SleepHalt.kext v2.12.1
  [ -f "${EFI_DRV_SRC}" ] || die "缺少 ${EFI_DRV_SRC}（请先运行 bash tools/amd-igpu/gpumux-efi/build.sh）"
  [ -f "${LPS0_SRC}" ] || die "缺少 ${LPS0_SRC}"
  [ -f "${SLEEPHALT_SRC}/Contents/MacOS/SleepHalt" ] || die "缺少 ${SLEEPHALT_SRC}"
  cp -f "${EFI_DRV_SRC}" "${oc}/Drivers/GpuMuxSwitch.efi"
  cp -f "${LPS0_SRC}" "${oc}/ACPI/SSDT-LPS0.aml"
  rm -rf "${oc}/Kexts/SleepHalt.kext"
  COPYFILE_DISABLE=1 cp -RX "${SLEEPHALT_SRC}" "${oc}/Kexts/SleepHalt.kext"
  find "${oc}/Kexts/SleepHalt.kext" -name '._*' -delete 2>/dev/null || true

  # 2. 确保原版干净 ECFanPMIO-orig.kext 在位（绝不留废弃 WMI kext）
  [ -d "${KEXT_ORIG}" ] || die "缺少原版 ${KEXT_ORIG}"
  rm -rf "${oc}/Kexts/ECFanPMIO.kext"
  COPYFILE_DISABLE=1 cp -RX "${KEXT_ORIG}" "${oc}/Kexts/ECFanPMIO.kext"
  find "${oc}/Kexts/ECFanPMIO.kext" -name '._*' -delete 2>/dev/null || true

  # 3. Hybrid / iGPU 模式下确保最新 A3.17 RembrandtGfx.kext + SSDT-PNLF.aml 在位
  if [ "${target}" = "hybrid" ] || [ "${target}" = "igpu" ]; then
    [ -f "${RMB_KEXT}/Contents/MacOS/RembrandtGfx" ] || die "缺少 ${RMB_KEXT}"
    [ -f "${PNLF_SRC}" ] || die "缺少 ${PNLF_SRC}"
    [ -f "${ROM_SRC}" ] || die "缺少 ${ROM_SRC}"
    rm -rf "${oc}/Kexts/RembrandtGfx.kext"
    COPYFILE_DISABLE=1 cp -RX "${RMB_KEXT}" "${oc}/Kexts/RembrandtGfx.kext"
    find "${oc}/Kexts/RembrandtGfx.kext" -name '._*' -delete 2>/dev/null || true
    cp -p "${PNLF_SRC}" "${oc}/ACPI/SSDT-PNLF.aml"
  fi
  if [ "${target}" = "igpu" ]; then
    # 注：早启动 PEGP._INI 调 PG00._OFF 在 D0 态会触发 PCIe Sync Flood 重启，已停用 SSDT-DGPU-OFF.aml；
    # 物理断电改为进桌面后先 D3hot 再调 GPOF（零启动循环风险）
    rm -f "${oc}/ACPI/SSDT-DGPU-OFF.aml"
  fi

  # 4. 同步 config.plist（严格对齐三套基线 + UEFI->Drivers[0] 注册 GpuMuxSwitch.efi）
  /usr/bin/python3 - "${cfg}" "${target}" "${ROM_SRC}" <<'PY'
import plistlib, sys

cfg_path, target, rom_path = sys.argv[1], sys.argv[2], sys.argv[3]
pl = plistlib.load(open(cfg_path, "rb"))

IGPU_PATH = "PciRoot(0x0)/Pci(0x8,0x1)/Pci(0x0,0x0)"
DGPU_PATH = "PciRoot(0x0)/Pci(0x1,0x1)/Pci(0x0,0x0)"
DGPU_HIDE_KEYS = ("AAPL,iokit-ignore-ndrv", "class-code", "IOName", "name")
DGPU_AUDIO_PATH = "PciRoot(0x0)/Pci(0x1,0x1)/Pci(0x0,0x1)"
DGPU_AUDIO_HIDE_KEYS = ("class-code", "IOName", "name", "external-audio")
SURGICAL_TAG = "Surgical | _mtrr_update_action / _pat_init | Fix PAT PA6=WB (keep PA2/3/7 UC) | 15.0+"
USE_IGPU = target in ("hybrid", "igpu")

# (0) UEFI->Drivers: 将 GpuMuxSwitch.efi 放在第 0 位（OpenRuntime.efi 之前，纯原生 Boot Services）
drvs = [d for d in pl["UEFI"].get("Drivers", []) if d.get("Path") != "GpuMuxSwitch.efi"]
drvs.insert(0, {
    "Arguments": "",
    "Comment": "Phase B GPU MUX UEFI NVRAM Switcher",
    "Enabled": True,
    "HideVerbose": True,
    "LoadEarly": False,
    "Path": "GpuMuxSwitch.efi",
})
pl["UEFI"]["Drivers"] = drvs

# (a) Kernel->Add: RembrandtGfx <-> WhateverGreen 互斥；igpu 模式禁用 GPUTemp
kadd = pl["Kernel"]["Add"]
has_rmb = False
has_weg = False
for e in kadd:
    bp = e.get("BundlePath", "")
    if bp == "RembrandtGfx.kext":
        e["Enabled"] = USE_IGPU
        has_rmb = True
    elif bp == "WhateverGreen.kext":
        e["Enabled"] = (target == "discrete")
        has_weg = True
    elif bp == "GPUTemp.kext":
        e["Enabled"] = (target != "igpu")
    elif bp == "ECFanPMIO.kext":
        e["Enabled"] = True

if USE_IGPU and not has_rmb:
    lilu_idx = next((i for i, e in enumerate(kadd) if e.get("BundlePath") == "Lilu.kext"), -1)
    kadd.insert(lilu_idx + 1, {
        "Arch": "x86_64",
        "BundlePath": "RembrandtGfx.kext",
        "Comment": "AMD Radeon 610M (1002:13C0 Fire Range / Raphael port)",
        "Enabled": True,
        "ExecutablePath": "Contents/MacOS/RembrandtGfx",
        "MaxKernel": "",
        "MinKernel": "20.0.0",
        "PlistPath": "Contents/Info.plist",
    })
assert has_weg, "config.plist 缺少 WhateverGreen.kext 条目"

# (b) ACPI->Add: SSDT-PNLF.aml (hybrid/igpu)；SSDT-DGPU-OFF.aml 永久禁用（PEGP._INI 早断电触发 Sync Flood 重启）
acpi_add = pl["ACPI"]["Add"]
found_pnlf = False
for e in acpi_add:
    p = e.get("Path")
    if p == "SSDT-PNLF.aml":
        e["Enabled"] = USE_IGPU
        found_pnlf = True
    elif p == "SSDT-DGPU-OFF.aml":
        e["Enabled"] = False
if USE_IGPU and not found_pnlf:
    acpi_add.append({
        "Comment": "AMD 610M backlight (RembrandtGfx)",
        "Enabled": True,
        "Path": "SSDT-PNLF.aml",
    })

# (c) Kernel->Block: 仅保留原厂 IONDRVSupport（NullMoth 在 /Library/Extensions AuxKC，由 -nvoff / nmxaudio=0 原生控制）
NM_ALL = {
    "com.nullmoth.NMXAudio",
    "com.nullmoth.NVRM",
    "com.nullmoth.NVRMFB",
    "com.nullmoth.NVRMAGDC",
    "com.nullmoth.NVAccel",
}
pl["Kernel"]["Block"] = [e for e in pl["Kernel"].get("Block", []) if e.get("Identifier") not in NM_ALL]

# (d) DeviceProperties:
#   - IGPU_PATH: Hybrid/iGPU 注入 610M VBIOS+spoof，Discrete 清理干净
#   - DGPU_PATH (PEGP@0 = RTX 5070): 仅 iGPU 模式注入 Dortania 隐藏属性（阻断孤儿 IONDRVFramebuffer 与 60s 开机等待）；
#     Discrete/Hybrid 模式必须清除这 4 个隐藏键，否则 RTX 5070 被 class-code=ffffffff 屏蔽导致独显无法进系统！
dp_add = pl["DeviceProperties"]["Add"]
if USE_IGPU:
    rom = open(rom_path, "rb").read()
    assert len(rom) == 46592, f"VBIOS 长度异常: {len(rom)}"
    dp_add[IGPU_PATH] = {
        "AAPL,iokit-ignore-ndrv": bytes.fromhex("01000000"),
        "ATY,bin_image": rom,
        "CFG_NO_BOOT_PWDN": bytes.fromhex("0100000000000000"),
        "CFG_USE_AGDC": bytes.fromhex("0000000000000000"),
        "device-id": bytes.fromhex("ff730000"),
        "model": "AMD Radeon 610M",
    }
else:
    dp_add.pop(IGPU_PATH, None)

if target == "igpu":
    dgpu_dp = dp_add.setdefault(DGPU_PATH, {})
    dgpu_dp["AAPL,iokit-ignore-ndrv"] = bytes.fromhex("01000000")
    dgpu_dp["class-code"] = bytes.fromhex("ffffffff")
    dgpu_dp["IOName"] = "#display"
    dgpu_dp["name"] = b"#display\x00"
    # 同步隐藏同桥 01:00.1 (NHDA@1, NVIDIA HDMI Audio)：
    # PEGP@0 隐去 class-code 后，若 01:00.1 仍留 040300，Lilu DeviceInfo 会误把它当成主板内置声卡
    # (audioBuiltinAnalog) 并被 AppleALC 改名成 HDEF，直接抢走真正板载 ALC245 (GP17/AZAL@0,6) 导致外放消失！
    dgpu_aud_dp = dp_add.setdefault(DGPU_AUDIO_PATH, {})
    dgpu_aud_dp["class-code"] = bytes.fromhex("ffffffff")
    dgpu_aud_dp["IOName"] = "#audio"
    dgpu_aud_dp["name"] = b"#audio\x00"
    dgpu_aud_dp["external-audio"] = bytes.fromhex("01000000")
else:
    if DGPU_PATH in dp_add:
        for k in DGPU_HIDE_KEYS:
            dp_add[DGPU_PATH].pop(k, None)
        if not dp_add[DGPU_PATH]:
            dp_add.pop(DGPU_PATH, None)
    if DGPU_AUDIO_PATH in dp_add:
        for k in DGPU_AUDIO_HIDE_KEYS:
            dp_add[DGPU_AUDIO_PATH].pop(k, None)
        if not dp_add[DGPU_AUDIO_PATH]:
            dp_add.pop(DGPU_AUDIO_PATH, None)

# (e) Kernel->Patch: Hybrid/iGPU 用 PA6=WB（610M 必须），Discrete 用原厂 Algrey 15.0+
patches = [p for p in pl["Kernel"].get("Patch", []) if p.get("Comment") != SURGICAL_TAG]
for p in patches:
    c = p.get("Comment", "").lower()
    if "fix pat" not in c or not p.get("MinKernel", "").startswith("24"):
        continue
    if "algrey" in c:
        p["Enabled"] = (target == "discrete")
    elif "shaneee" in c:
        p["Enabled"] = False
if USE_IGPU:
    patches.append({
        "Arch": "x86_64",
        "Base": "",
        "Comment": SURGICAL_TAG,
        "Count": 0,
        "Enabled": True,
        "Find": bytes.fromhex("89c081e2ffff00ff81ca000001000f30"),
        "Identifier": "kernel",
        "Limit": 0,
        "Mask": b"",
        "MaxKernel": "25.99.99",
        "MinKernel": "24.0.0",
        "Replace": bytes.fromhex("89c081e2ffff00ff81ca000006000f30"),
        "ReplaceMask": b"",
        "Skip": 0,
    })
pl["Kernel"]["Patch"] = patches

# (f) NVRAM boot-args
nv = pl["NVRAM"]["Add"]["7C436110-AB2A-4BBB-A880-FE41995C9F82"]
args = nv.get("boot-args", "").split()
drop = {
    "nvrmacpibl=1", "-nvoff", "nmxaudio=0",
    "nvfb=1", "nvaccel=1", "nvfbheads=4", "-nvkmsnosmooth",
    "nvfbhidpi=1", "nvfbhdr=1", "nvfbdsr=1", "-nvrmkeepbar1",
    "-lilubetaall", "nvfbhotplugpoll=3",
    "-rmbnousb4sleep", "-rmbnohalt", "-rmbnomode2",
    "-rmbnosleep", "-rmbnodispsleep", "-rmbnolinkwatch",
    "-rmbnopresdiag", "-rmbnodmubpoll", "-rmbnodisklog",
    "-rmballowgfxoff", "-rmbnos3mode2", "-rmbnos3psp",
    "-rmbskipwakefinish", "-rmbhwpoweroff", "-rmbnoqcasync", "-rmbnoqcshim", "-rmbgttoverflow",
    "-rmbnovtrim", "-rmbwakeprobe", "-rmbs0ixtrace",
    "-rmbkeepdsc", "-rmbkeepfec", "-rmbno240",
}
args = [
    a for a in args
    if a not in drop and not a.startswith((
        "rmbgttoverflow=", "rmbgttspill=", "rmbgttthresh=", "rmbgttc0min=", "rmbqcshim=", "rmbworkingset=", "rmbgfxclk=", "rmbiosurfzc=",
        "iognotifyto=", "msgbuf=",
    ))
]
nv_common = [
    "nvfb=1", "nvaccel=1", "nvfbheads=4", "-nvkmsnosmooth",
    "nvfbhidpi=1", "nvfbhdr=1", "nvfbdsr=1", "-nvrmkeepbar1",
]
import os as _os
has_qcshim = _os.path.isfile("/Library/GPUBundles/AMD610MShim.bundle/Contents/MacOS/AMD610MShim")
rmb_common = [
    "-lilubetaall",
    "-rmbnousb4sleep", "-rmbnohalt", "-rmbnomode2",
    "-rmbnos3mode2", "-rmbnos3psp",
    "-rmbnolinkwatch", "-rmbnopresdiag",
    "-rmbnodisklog",
    "-rmbnoqcasync",  # 避免 cs_validate_page 原地改 QuartzCore 污染 os.dmgs1 16KB 块导致 Safari SIGBUS
    "-rmbkeepdsc",    # A3.21: 仅清 FEC(0x400) 保留 DSC(0x1000) -> 240Hz eDP DSC + A3.15 零黑闪唤醒共存
    "rmbgfxclk=1800",
    "rmbgttoverflow=3", "rmbgttspill=0", "rmbworkingset=2048",
] + (["rmbqcshim=1"] if has_qcshim else [])
if target == "hybrid":
    add = nv_common + ["nvfbhotplugpoll=3", "nmxaudio=0"] + rmb_common
elif target == "igpu":
    add = ["-nvoff", "iognotifyto=10"] + rmb_common
else:
    add = nv_common + ["nvrmacpibl=1"]
for a in add:
    if a not in args:
        args.append(a)
nv["boot-args"] = " ".join(args)
assert nv["boot-args"].strip(), "boot-args 为空"

# (g) Kernel->Quirks: SetApfsTrimTimeout=0（消除本机 NVMe 每次开机 14.5s APFS TRIM 阻塞）
pl["Kernel"]["Quirks"]["SetApfsTrimTimeout"] = 0

with open(cfg_path, "wb") as fp:
    plistlib.dump(pl, fp, sort_keys=True)
PY

  # 5. 写入或清除 \EFI\OC\gpumux.req（igpu/hybrid 均对应 BIOS Hybrid 'H'；若 BIOS 已在 Hybrid 则驱动自动跳过复位）
  if [ "${write_req}" -eq 1 ]; then
    if [ "${target}" = "discrete" ]; then
      printf 'D\n' > "${oc}/gpumux.req"
    else
      printf 'H\n' > "${oc}/gpumux.req"
    fi
  else
    rm -f "${oc}/gpumux.req"
  fi

  # 6. 屏幕 Override 同步（Discrete 240Hz 原版 <-> Hybrid/iGPU 240Hz eDP DSC EDID）
  if [ "${target}" = "discrete" ] && [ -f "${EDID_ORIG}" ]; then
    cp -f "${EDID_ORIG}" "${EDID_DEST}"
    chmod 644 "${EDID_DEST}"
  elif [ "${target}" = "hybrid" ] || [ "${target}" = "igpu" ]; then
    if [ -f "${EDID_240}" ]; then
      cp -f "${EDID_240}" "${EDID_DEST}"
      chmod 644 "${EDID_DEST}"
    elif [ -f "${EDID_120}" ]; then
      cp -f "${EDID_120}" "${EDID_DEST}"
      chmod 644 "${EDID_DEST}"
    fi
  fi

  # 7. 写后强校验
  plutil -lint "${cfg}" >/dev/null
  [ "$(md5 -q "${EFI_DRV_SRC}")" = "$(md5 -q "${oc}/Drivers/GpuMuxSwitch.efi")" ]
  [ "$(md5 -q "${LPS0_SRC}")" = "$(md5 -q "${oc}/ACPI/SSDT-LPS0.aml")" ]
  [ "$(md5 -q "${SLEEPHALT_SRC}/Contents/MacOS/SleepHalt")" = "$(md5 -q "${oc}/Kexts/SleepHalt.kext/Contents/MacOS/SleepHalt")" ]
  [ "$(md5 -q "${KEXT_ORIG}/Contents/MacOS/ECFanPMIO")" = "$(md5 -q "${oc}/Kexts/ECFanPMIO.kext/Contents/MacOS/ECFanPMIO")" ]
  if [ "${target}" = "hybrid" ] || [ "${target}" = "igpu" ]; then
    [ "$(md5 -q "${RMB_KEXT}/Contents/MacOS/RembrandtGfx")" = "$(md5 -q "${oc}/Kexts/RembrandtGfx.kext/Contents/MacOS/RembrandtGfx")" ]
    [ "$(md5 -q "${PNLF_SRC}")" = "$(md5 -q "${oc}/ACPI/SSDT-PNLF.aml")" ]
  fi
  if [ "${write_req}" -eq 1 ]; then
    local req_c
    req_c="$(tr -d '\r\n' < "${oc}/gpumux.req")"
    if [ "${target}" = "discrete" ]; then
      [ "${req_c}" = "D" ]
    else
      [ "${req_c}" = "H" ]
    fi
  fi
  /usr/bin/python3 - "${cfg}" "${target}" <<'PY'
import plistlib, sys
pl = plistlib.load(open(sys.argv[1], "rb"))
target = sys.argv[2]
drvs = pl["UEFI"]["Drivers"]
assert drvs and drvs[0].get("Path") == "GpuMuxSwitch.efi" and drvs[0].get("Enabled") is True
assert pl["Kernel"]["Quirks"].get("SetApfsTrimTimeout") == 0
rmb = [e for e in pl["Kernel"]["Add"] if e.get("BundlePath") == "RembrandtGfx.kext" and e.get("Enabled")]
weg = [e for e in pl["Kernel"]["Add"] if e.get("BundlePath") == "WhateverGreen.kext" and e.get("Enabled")]
gtp = [e for e in pl["Kernel"]["Add"] if e.get("BundlePath") == "GPUTemp.kext" and e.get("Enabled")]
pnlf = [e for e in pl["ACPI"]["Add"] if e.get("Path") == "SSDT-PNLF.aml" and e.get("Enabled")]
doff = [e for e in pl["ACPI"]["Add"] if e.get("Path") == "SSDT-DGPU-OFF.aml" and e.get("Enabled")]
blks = {e.get("Identifier") for e in pl["Kernel"].get("Block", []) if e.get("Enabled")}
dp = pl["DeviceProperties"]["Add"]
ba = pl["NVRAM"]["Add"]["7C436110-AB2A-4BBB-A880-FE41995C9F82"].get("boot-args", "").split()
dgpu_path = "PciRoot(0x0)/Pci(0x1,0x1)/Pci(0x0,0x0)"
dgpu_hide_keys = ("AAPL,iokit-ignore-ndrv", "class-code", "IOName", "name")
dgpu_dp = dp.get(dgpu_path, {})
dgpu_aud_path = "PciRoot(0x0)/Pci(0x1,0x1)/Pci(0x0,0x1)"
dgpu_aud_hide_keys = ("class-code", "IOName", "name", "external-audio")
dgpu_aud_dp = dp.get(dgpu_aud_path, {})
if target == "igpu":
    assert len(rmb) == 1 and len(weg) == 0 and len(gtp) == 0 and len(pnlf) == 1 and len(doff) == 0
    assert "-nvoff" in ba and "iognotifyto=10" in ba and "nvfb=1" not in ba and "nvaccel=1" not in ba and "nvrmacpibl=1" not in ba
    assert "-rmbnos3mode2" in ba and "-rmbnos3psp" in ba and "-rmbnodisklog" in ba and "-rmbnoqcasync" in ba and "-rmballowgfxoff" not in ba
    assert "PciRoot(0x0)/Pci(0x8,0x1)/Pci(0x0,0x0)" in dp
    assert dgpu_dp.get("AAPL,iokit-ignore-ndrv") == bytes.fromhex("01000000")
    assert dgpu_dp.get("class-code") == bytes.fromhex("ffffffff")
    assert dgpu_dp.get("IOName") == "#display" and dgpu_dp.get("name") == b"#display\x00"
    assert dgpu_aud_dp.get("class-code") == bytes.fromhex("ffffffff")
    assert dgpu_aud_dp.get("IOName") == "#audio" and dgpu_aud_dp.get("name") == b"#audio\x00"
    assert dgpu_aud_dp.get("external-audio") == bytes.fromhex("01000000")
    assert "rmbgttoverflow=3" in ba and "rmbgttspill=0" in ba and "-rmbkeepdsc" in ba
elif target == "hybrid":
    assert len(rmb) == 1 and len(weg) == 0 and len(gtp) == 1 and len(pnlf) == 1 and len(doff) == 0
    assert "-nvoff" not in ba and "nvfb=1" in ba and "nvaccel=1" in ba and "nmxaudio=0" in ba
    assert "-rmbnos3mode2" in ba and "-rmbnos3psp" in ba and "-rmbnodisklog" in ba and "-rmbnoqcasync" in ba and "-rmballowgfxoff" not in ba
    assert "PciRoot(0x0)/Pci(0x8,0x1)/Pci(0x0,0x0)" in dp
    assert not any(k in dgpu_dp for k in dgpu_hide_keys), "Hybrid 模式残留 PEGP@0 隐藏属性"
    assert not any(k in dgpu_aud_dp for k in dgpu_aud_hide_keys), "Hybrid 模式残留 NHDA@1 隐藏属性"
    assert "rmbgttoverflow=3" in ba and "rmbgttspill=0" in ba and "-rmbkeepdsc" in ba and "nvrmacpibl=1" not in ba
else:
    assert len(rmb) == 0 and len(weg) == 1 and len(gtp) == 1 and len(pnlf) == 0 and len(doff) == 0
    assert "-nvoff" not in ba and "nvfb=1" in ba and "nvaccel=1" in ba and "nmxaudio=0" not in ba
    assert "PciRoot(0x0)/Pci(0x8,0x1)/Pci(0x0,0x0)" not in dp
    assert not any(k in dgpu_dp for k in dgpu_hide_keys), "Discrete 模式残留 PEGP@0 隐藏属性"
    assert not any(k in dgpu_aud_dp for k in dgpu_aud_hide_keys), "Discrete 模式残留 NHDA@1 隐藏属性"
    assert not any(a.startswith(("-rmb", "rmb", "iognotifyto=")) for a in ba), "Discrete 模式残留 rmb/iog 参数"
    assert "nvrmacpibl=1" in ba and "-lilubetaall" not in ba
PY
}

install_dgpu_daemon() {
  mkdir -p /usr/local/libexec
  cat > "${DAEMON_SCRIPT}" <<'SH'
#!/bin/bash
set -euo pipefail
LOG="/var/log/igpu-dgpu-off.log"
ARGS="$(/usr/sbin/sysctl -n kern.bootargs 2>/dev/null || true)"
if ! printf '%s\n' "${ARGS}" | /usr/bin/grep -qE -- '(^| )-nvoff( |$)'; then
  exit 0
fi
for _ in $(seq 1 15); do
  if /usr/sbin/sysctl kern.s0halt_dgpu_off >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
sleep 3
cur="$(/usr/sbin/sysctl -n kern.s0halt_dgpu_off 2>/dev/null || echo '')"
if [ "${cur}" = "0" ]; then
  if /usr/sbin/sysctl -w kern.s0halt_dgpu_off=1 >>"${LOG}" 2>&1; then
    printf '%s OK: dgpu powered off (VID=%s)\n' "$(date '+%F %T')" \
      "$(/usr/sbin/sysctl -n kern.s0halt_status 2>/dev/null | /usr/bin/sed -n 's/.*live=\([0-9a-fA-F]\{4\}\).*/\1/p')" >>"${LOG}"
  else
    printf '%s WARN: sysctl kern.s0halt_dgpu_off=1 failed\n' "$(date '+%F %T')" >>"${LOG}"
  fi
fi
SH
  chmod 755 "${DAEMON_SCRIPT}"
  chown root:wheel "${DAEMON_SCRIPT}"
  cat > "${DAEMON_PLIST}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${DAEMON_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${DAEMON_SCRIPT}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <false/>
</dict>
</plist>
PLIST
  chmod 644 "${DAEMON_PLIST}"
  chown root:wheel "${DAEMON_PLIST}"
  plutil -lint "${DAEMON_PLIST}" >/dev/null
  bash -n "${DAEMON_SCRIPT}"
  launchctl bootout "system/${DAEMON_LABEL}" >/dev/null 2>&1 || true
  launchctl bootstrap system "${DAEMON_PLIST}" >/dev/null 2>&1 || true
}

cmd_install_daemon() {
  need_root "install-daemon"
  install_dgpu_daemon
  echo "=== 开机自动断独显守护已安装并校验通过（免重启生效） ==="
  echo "1. 仅当 boot-args 含 -nvoff（igpu 模式）时在开机后自动执行 sysctl kern.s0halt_dgpu_off=1"
  echo "2. hybrid / discrete 模式下直接 0 操作秒退；日志: /var/log/igpu-dgpu-off.log"
  echo "3. 卸载命令: sudo bash ${SELF} uninstall-daemon"
}

cmd_uninstall_daemon() {
  need_root "uninstall-daemon"
  launchctl bootout "system/${DAEMON_LABEL}" >/dev/null 2>&1 || true
  rm -f "${DAEMON_PLIST}" "${DAEMON_SCRIPT}"
  echo "=== 已卸载开机自动断独显守护 (${DAEMON_LABEL}) ==="
}

cmd_fix_login_scale() {
  local sub="${2:-apply}"
  need_root "fix-login-scale ${sub}"
  local user_home="${SUDO_USER:+$(dscl . -read "/Users/${SUDO_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}')}"
  [ -n "${user_home}" ] || user_home="${HOME}"
  local user_byhost
  user_byhost="$(ls -1 "${user_home}/Library/Preferences/ByHost"/com.apple.windowserver.*.plist 2>/dev/null | head -n 1 || true)"
  [ -n "${user_byhost}" ] || die "找不到用户 WindowServer ByHost 配置 (${user_home}/Library/Preferences/ByHost/)"
  local bh_name
  bh_name="$(basename "${user_byhost}")"
  local root_byhost_dir="/var/root/Library/Preferences/ByHost"
  local root_byhost="${root_byhost_dir}/${bh_name}"

  if [ "${sub}" = "rollback" ]; then
    local latest
    latest="$(ls -1d "${BACKUP_DIR}"/*-login-scale 2>/dev/null | sort | tail -n 1 || true)"
    [ -n "${latest}" ] || die "找不到 fix-login-scale 备份"
    if [ -f "${latest}/DisplayProductID-cd1-120hz" ]; then
      cp -f "${latest}/DisplayProductID-cd1-120hz" "${EDID_120}"
      chmod 644 "${EDID_120}"
    fi
    if [ -f "${latest}/DisplayProductID-cd1" ]; then
      cp -f "${latest}/DisplayProductID-cd1" "${EDID_DEST}"
      chmod 644 "${EDID_DEST}"
    fi
    if [ -f "${latest}/${bh_name}" ]; then
      mkdir -p "${root_byhost_dir}"
      cp -f "${latest}/${bh_name}" "${root_byhost}"
      chown root:wheel "${root_byhost}"
      chmod 600 "${root_byhost}"
    else
      rm -f "${root_byhost}"
    fi
    echo "=== 已回滚登录屏缩放配置至 ${latest} ==="
    echo "重启后生效: sudo shutdown -r now"
    return 0
  fi

  local ts bdir
  ts="$(date +%Y%m%d-%H%M%S)"
  bdir="${BACKUP_DIR}/${ts}-login-scale"
  mkdir -p "${bdir}"
  [ -f "${EDID_120}" ] && cp -p "${EDID_120}" "${bdir}/DisplayProductID-cd1-120hz"
  [ -f "${EDID_DEST}" ] && cp -p "${EDID_DEST}" "${bdir}/DisplayProductID-cd1"
  if [ -f "${root_byhost}" ]; then
    cp -p "${root_byhost}" "${bdir}/${bh_name}"
    echo "发现原有 root WindowServer 配置: ${root_byhost}"
  else
    echo "原无 root WindowServer ByHost 配置（loginwindow 走面板默认 1280x800 HiDPI）"
  fi

  # 1. 为 DisplayProductID-cd1-120hz 与系统 Override 写入 Apple 官方 target-default-ppmm=8.4 (2880/345mm -> 1440x900 HiDPI)
  /usr/bin/python3 - "${EDID_120}" "${EDID_DEST}" <<'PY'
import plistlib, sys

for path in sys.argv[1:]:
    pl = plistlib.load(open(path, "rb"))
    pl["target-default-ppmm"] = 8.4
    with open(path, "wb") as fp:
        plistlib.dump(pl, fp, fmt=plistlib.FMT_XML, sort_keys=True)
PY
  chmod 644 "${EDID_120}" "${EDID_DEST}"
  plutil -lint "${EDID_120}" >/dev/null
  plutil -lint "${EDID_DEST}" >/dev/null

  # 2. 将当前用户 1440x900@120Hz 配置同步给 root (loginwindow) ByHost，并把单屏 1440x900 置顶
  mkdir -p "${root_byhost_dir}"
  /usr/bin/python3 - "${user_byhost}" "${root_byhost}" <<'PY'
import plistlib, sys

src, dst = sys.argv[1], sys.argv[2]
pl = plistlib.load(open(src, "rb"))
sets = pl.get("DisplaySets", [])
# 将单屏 1440x900@120Hz 排到第 0 位，保证 loginwindow 优先命中
idx = next((i for i, g in enumerate(sets) if len(g) == 1 and g[0].get("Width") == 1440 and g[0].get("Height") == 900 and g[0].get("Mode", {}).get("RefreshRate") == 120.0), None)
if idx is not None and idx > 0:
    sets.insert(0, sets.pop(idx))
pl["DisplaySets"] = sets
pl.pop("account", None)
with open(dst, "wb") as fp:
    plistlib.dump(pl, fp, fmt=plistlib.FMT_BINARY)
PY
  chown root:wheel "${root_byhost}"
  chmod 600 "${root_byhost}"
  plutil -lint "${root_byhost}" >/dev/null

  # 3. 写后校验
  /usr/bin/python3 - "${EDID_DEST}" "${root_byhost}" <<'PY'
import plistlib, sys
ed = plistlib.load(open(sys.argv[1], "rb"))
assert abs(float(ed.get("target-default-ppmm", 0)) - 8.4) < 1e-6
rb = plistlib.load(open(sys.argv[2], "rb"))
s0 = rb["DisplaySets"][0][0]
assert s0.get("Width") == 1440 and s0.get("Height") == 900
PY

  echo "=== 登录屏缩放同步完成并校验通过 ==="
  echo "1. 备份目录: ${bdir}"
  echo "2. 已向 DisplayProductID-cd1 写入 Apple 官方 target-default-ppmm=8.4（将 1440x900 HiDPI 设为系统默认）"
  echo "3. 已同步 root (loginwindow) ByHost 配置: ${root_byhost}（置顶 1440x900@120Hz）"
  echo "4. 下一步: 重启验证登录屏直接 1440x900 且输密码不再闪黑 -> sudo shutdown -r now"
  echo "5. 一键回滚: sudo bash ${SELF} fix-login-scale rollback"
}

cmd_apply() {
  local write_req="$1"
  local target="${2:-}"
  case "${target}" in
    igpu|hybrid|discrete) ;;
    *) die "目标模式必须是 igpu、hybrid 或 discrete，例如: sudo bash ${SELF} ${ACTION} igpu" ;;
  esac
  need_root "${ACTION} ${target}"

  local ts bdir
  ts="$(date +%Y%m%d-%H%M%S)"
  bdir="${BACKUP_DIR}/${ts}-${ACTION}-${target}"
  mkdir -p "${bdir}"

  mount_esp
  trap cleanup_esp EXIT

  local oc="${ESP_MNT}/EFI/OC"
  cp -p "${oc}/config.plist" "${bdir}/config.plist"
  if [ -d "${oc}/Kexts/ECFanPMIO.kext" ]; then
    COPYFILE_DISABLE=1 cp -RX "${oc}/Kexts/ECFanPMIO.kext" "${bdir}/ECFanPMIO.kext"
  fi
  if [ -d "${oc}/Kexts/SleepHalt.kext" ]; then
    COPYFILE_DISABLE=1 cp -RX "${oc}/Kexts/SleepHalt.kext" "${bdir}/SleepHalt.kext"
  fi
  if [ -f "${oc}/Drivers/GpuMuxSwitch.efi" ]; then
    cp -p "${oc}/Drivers/GpuMuxSwitch.efi" "${bdir}/GpuMuxSwitch.efi"
  fi
  if [ -f "${oc}/ACPI/SSDT-LPS0.aml" ]; then
    cp -p "${oc}/ACPI/SSDT-LPS0.aml" "${bdir}/SSDT-LPS0.aml"
  fi
  if [ -f "${oc}/ACPI/SSDT-DGPU-OFF.aml" ]; then
    cp -p "${oc}/ACPI/SSDT-DGPU-OFF.aml" "${bdir}/SSDT-DGPU-OFF.aml"
  fi
  if [ -f "${EDID_DEST}" ]; then
    cp -p "${EDID_DEST}" "${bdir}/DisplayProductID-cd1"
  fi

  local failed=0
  apply_efi_profile "${target}" "${write_req}" || failed=1

  if [ "${failed}" -ne 0 ]; then
    echo "校验失败，自动回滚到 ${bdir}..." >&2
    restore_efi_from "${bdir}"
    die "已自动回滚，ESP 未受破坏"
  fi

  if [ "${target}" = "igpu" ]; then
    install_dgpu_daemon
  fi

  echo "=== ${ACTION} ${target} 完成并校验通过 ==="
  echo "1. 备份目录: ${bdir}"
  echo "2. OpenCore UEFI 驱动 GpuMuxSwitch.efi + 防唤醒通电 SSDT-LPS0.aml 已部署并 MD5 校验通过"
  if [ "${target}" = "igpu" ]; then
    echo "3. 内置 EFI 已同步为 iGPU-only (仅核显 610M A3.14 120Hz + S0ix 完整修复 + PEGP@0 隐藏 + -nvoff + SleepHalt v2.12.1)"
  elif [ "${target}" = "hybrid" ]; then
    echo "3. 内置 EFI 已同步为 Hybrid (610M A3.14 120Hz + RTX 5070 在线 + S0ix 完整修复 + PA6=WB + gttspill=1/200)"
  else
    echo "3. 内置 EFI 已同步为 Discrete (RTX 5070 240Hz + 已清 PEGP@0 隐藏属性 + WhateverGreen + nvrmacpibl=1 + Algrey PAT)"
  fi
  if [ "${write_req}" -eq 1 ]; then
    echo "4. 已写入请求文件 \\EFI\\OC\\gpumux.req -> ${target}（BIOS 已在目标模式时将自动跳过冷复位）"
    echo "5. 下一步: 重启即可 -> sudo shutdown -r now（不要按 F10）"
  else
    echo "4. 仅同步内置 EFI（未写 gpumux.req，不改 BIOS 模式）"
    echo "5. 下一步: 重启即可 -> sudo shutdown -r now"
  fi
  echo "6. 查看 UEFI 切换日志: sudo bash ${SELF} log | 一键回滚: sudo bash ${SELF} rollback"
}

cmd_rollback() {
  need_root "rollback"
  local target="${2:-}"
  local bdir=""
  if [ "${target}" = "--baseline" ] && [ -d "${BACKUP_DIR}/baseline" ]; then
    bdir="${BACKUP_DIR}/baseline"
  else
    local latest
    latest="$(ls -1d "${BACKUP_DIR}"/20* 2>/dev/null | sort | tail -n 1 || true)"
    [ -n "${latest}" ] && bdir="${latest}" || bdir="${BACKUP_DIR}/baseline"
  fi
  [ -d "${bdir}" ] || die "找不到可回滚备份（${BACKUP_DIR}）"

  mount_esp
  trap cleanup_esp EXIT
  restore_efi_from "${bdir}"
  echo "=== 已回滚 EFI/OC 与显示配置至 ${bdir} ==="
  echo "重启后生效: sudo shutdown -r now"
}

case "${ACTION}" in
  status)   cmd_status ;;
  log)      cmd_log ;;
  snap)     cmd_snap "$@" ;;
  diff)     cmd_diff "$@" ;;
  switch)   cmd_apply 1 "${2:-}" ;;
  sync-efi) cmd_apply 0 "${2:-}" ;;
  install-daemon)   cmd_install_daemon ;;
  uninstall-daemon) cmd_uninstall_daemon ;;
  fix-login-scale)  cmd_fix_login_scale "$@" ;;
  rollback) cmd_rollback "$@" ;;
  probe|install-b1)
    die "ACPI WMAA 路线已实测证伪并永久停用；请使用: sudo bash ${SELF} switch <igpu|hybrid|discrete>" ;;
  *)
    echo "用法: bash ${SELF} status | sudo bash ${SELF} switch <igpu|hybrid|discrete> | fix-login-scale [rollback] | install-daemon | log | rollback [--baseline]"
    exit 1 ;;
esac
