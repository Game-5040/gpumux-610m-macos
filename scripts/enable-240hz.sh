#!/bin/bash
# AMD 610M 240Hz eDP DSC + A3.21 Deploy/Rollback Tool
# Usage:
#   bash tools/amd-igpu/enable-240hz.sh status
#   sudo bash tools/amd-igpu/enable-240hz.sh install       # Recommended: -rmbkeepdsc (FEC off, DSC on -> 240Hz + zero-flash wake) + A3.21 (ws_cap_mb=180)
#   sudo bash tools/amd-igpu/enable-240hz.sh install-fec   # Fallback: -rmbkeepfec (full FEC+DSC if panel requires FEC flag) + A3.21
#   sudo bash tools/amd-igpu/enable-240hz.sh rollback      # Restore ESP config.plist, RembrandtGfx.kext & 120Hz DisplayProductID-cd1
set -euo pipefail

export PATH="/usr/bin:/bin:/usr/sbin:/sbin"

HERE="$(cd "$(dirname "$0")" && pwd)"
RMB_KEXT="${RMB_KEXT:-${HERE}/build/RembrandtGfx.kext}"
EDID_240="${HERE}/DisplayProductID-cd1-240hz"
[ -f "${EDID_240}" ] || EDID_240="${HERE}/../display/DisplayProductID-cd1-240hz"
EDID_120="${HERE}/DisplayProductID-cd1-120hz"
[ -f "${EDID_120}" ] || EDID_120="${HERE}/../display/DisplayProductID-cd1-120hz"
EDID_DIR="/Library/Displays/Contents/Resources/Overrides/DisplayVendorID-9e5"
EDID_DST="${EDID_DIR}/DisplayProductID-cd1"
BACKUP_ROOT="/Users/Shared/rmb-240hz-backups"
LATEST_LINK="${BACKUP_ROOT}/latest"
ESP_DEV="disk0s1"
ESP_MNT="/Volumes/SYSTEM"
MOUNTED_BY_US=0

need_root() {
    local subcmd="$1"
    if [[ "$(/usr/bin/id -u)" -ne 0 ]]; then
        echo "需要 root 权限，请执行：" >&2
        echo "  sudo bash \"${HERE}/enable-240hz.sh\" ${subcmd}" >&2
        exit 1
    fi
}

mount_esp() {
    if [[ -f "${ESP_MNT}/EFI/OC/config.plist" ]]; then
        MOUNTED_BY_US=0
        return 0
    fi
    if ! /usr/sbin/diskutil mount "${ESP_DEV}" >/dev/null 2>&1; then
        echo "[esp] 检测到脏标记，先执行 diskutil repairVolume ${ESP_DEV}..."
        /usr/sbin/diskutil repairVolume "${ESP_DEV}" >/dev/null
        /usr/sbin/diskutil mount "${ESP_DEV}" >/dev/null
    fi
    [[ -f "${ESP_MNT}/EFI/OC/config.plist" ]] || { echo "ERROR: 未找到 ${ESP_MNT}/EFI/OC/config.plist" >&2; exit 1; }
    MOUNTED_BY_US=1
}

unmount_esp_if_needed() {
    if [[ "${MOUNTED_BY_US}" -eq 1 ]]; then
        /usr/sbin/diskutil unmount "${ESP_DEV}" >/dev/null 2>&1 || true
        MOUNTED_BY_US=0
    fi
}

cmd_status() {
    echo "=== AMD 610M 240Hz eDP DSC 状态 (RembrandtGfx A3.21) ==="
    local ba flags
    ba="$(/usr/sbin/sysctl -n kern.bootargs 2>/dev/null || true)"
    flags="$(/usr/bin/python3 -c 'import sys; a=sys.argv[1].split(); print(" ".join(x for x in a if x in ("-rmbkeepdsc","-rmbkeepfec","-rmbno240","-rmbnohalt","-rmbnomode2","-rmbnoqcasync") or x.startswith(("rmbqcshim=","rmbgttoverflow=","rmbgfxclk=","rmbworkingset="))))' "${ba}" 2>/dev/null || true)"
    echo "Boot Args   : ${flags:-none}"

    local dst_md5 m120 m240 edid_tag="custom/missing"
    dst_md5="$(/sbin/md5 -q "${EDID_DST}" 2>/dev/null || echo none)"
    m120="$(/sbin/md5 -q "${EDID_120}" 2>/dev/null || echo x)"
    m240="$(/sbin/md5 -q "${EDID_240}" 2>/dev/null || echo y)"
    if [[ "${dst_md5}" == "${m240}" ]]; then
        edid_tag="240Hz (60/120/165/240Hz + ppmm 8.4)"
    elif [[ "${dst_md5}" == "${m120}" ]]; then
        edid_tag="120Hz (60/120Hz + ppmm 8.4)"
    fi
    echo "EDID Overr. : ${edid_tag} [md5=${dst_md5:0:8}]"

    /usr/bin/python3 - <<'PY' 2>/dev/null || true
import ctypes, ctypes.util
cg = ctypes.CDLL(ctypes.util.find_library("CoreGraphics"))
cf = ctypes.CDLL(ctypes.util.find_library("CoreFoundation"))
cg.CGMainDisplayID.restype = ctypes.c_uint32
cg.CGDisplayCopyDisplayMode.argtypes = [ctypes.c_uint32]
cg.CGDisplayCopyDisplayMode.restype = ctypes.c_void_p
cg.CGDisplayCopyAllDisplayModes.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
cg.CGDisplayCopyAllDisplayModes.restype = ctypes.c_void_p
cf.CFArrayGetCount.argtypes = [ctypes.c_void_p]
cf.CFArrayGetCount.restype = ctypes.c_long
cf.CFArrayGetValueAtIndex.argtypes = [ctypes.c_void_p, ctypes.c_long]
cf.CFArrayGetValueAtIndex.restype = ctypes.c_void_p
cg.CGDisplayModeGetWidth.argtypes = [ctypes.c_void_p]
cg.CGDisplayModeGetHeight.argtypes = [ctypes.c_void_p]
cg.CGDisplayModeGetPixelWidth.argtypes = [ctypes.c_void_p]
cg.CGDisplayModeGetPixelHeight.argtypes = [ctypes.c_void_p]
cg.CGDisplayModeGetRefreshRate.argtypes = [ctypes.c_void_p]
cg.CGDisplayModeGetRefreshRate.restype = ctypes.c_double
did = cg.CGMainDisplayID()
cur = cg.CGDisplayCopyDisplayMode(did)
if cur:
    print(f"Active Mode : {cg.CGDisplayModeGetWidth(cur)}x{cg.CGDisplayModeGetHeight(cur)} (px {cg.CGDisplayModeGetPixelWidth(cur)}x{cg.CGDisplayModeGetPixelHeight(cur)}) @ {cg.CGDisplayModeGetRefreshRate(cur):.2f}Hz")
arr = cg.CGDisplayCopyAllDisplayModes(did, None)
if arr:
    hzs = sorted({round(cg.CGDisplayModeGetRefreshRate(cf.CFArrayGetValueAtIndex(arr, i)), 2) for i in range(cf.CFArrayGetCount(arr))})
    print(f"Refresh Opts: {hzs} (total {cf.CFArrayGetCount(arr)} modes)")
PY

    local wscap afails wsv wsk
    wsv="$(/usr/sbin/sysctl -n debug.rmb_gtt_ws_vram 2>/dev/null || echo N/A)"
    wscap="$(/usr/sbin/sysctl -n debug.rmb_gtt_ws_cap_mb 2>/dev/null || echo N/A)"
    wsk="$(/usr/sbin/sysctl -n debug.rmb_gtt_skip_ws_vram 2>/dev/null || echo 0)"
    afails="$(/usr/sbin/sysctl -n debug.rmb_alloclarge_fails 2>/dev/null || echo 0)"
    echo "WS VRAM Cap : en=${wsv} cap=${wscap}MB kept=${wsk} allocLargeFail=${afails}"
    /usr/sbin/sysctl -n debug.rmb_vram_prof 2>/dev/null | /usr/bin/grep -E '^vram:' | /usr/bin/head -n 1 || true

    local dp_log="/var/log/displaypolicy/displaypolicyd.6:0:0.log"
    if [[ -r "${dp_log}" ]]; then
        echo "DisplayPol. :"
        /usr/bin/grep -E 'kAGDCPortCapability:|Sync LinkTrain Port: 1|kAGDCFBOverrideTimingRange|link is (good|bad)|FEC is NOT running' "${dp_log}" 2>/dev/null | /usr/bin/tail -n 6 | /usr/bin/sed 's/^/  /'
    fi
    if [[ -L "${LATEST_LINK}" ]]; then
        echo "Backup      : $(/usr/bin/readlink "${LATEST_LINK}")"
    else
        echo "Backup      : none"
    fi
}

cmd_install() {
    local mode="$1"  # keepdsc | keepfec
    local flag="-rmbkeepdsc"
    local label="FEC-off + DSC-on (240Hz + zero-flash wake)"
    if [[ "${mode}" == "keepfec" ]]; then
        flag="-rmbkeepfec"
        label="FEC+DSC full passthrough (upstream)"
    fi

    need_root "$([[ "${mode}" == "keepfec" ]] && echo install-fec || echo install)"

    [[ -f "${RMB_KEXT}/Contents/MacOS/RembrandtGfx" ]] || { echo "ERROR: 缺少 ${RMB_KEXT}" >&2; exit 1; }
    [[ -f "${EDID_240}" ]] || { echo "ERROR: 缺少 ${EDID_240}" >&2; exit 1; }
    /usr/bin/plutil -lint "${EDID_240}" >/dev/null
    /usr/bin/plutil -lint "${RMB_KEXT}/Contents/Info.plist" >/dev/null

    mount_esp
    local cfg="${ESP_MNT}/EFI/OC/config.plist"
    local esp_rmb="${ESP_MNT}/EFI/OC/Kexts/RembrandtGfx.kext"
    [[ -d "${esp_rmb}" ]] || { unmount_esp_if_needed; echo "ERROR: ESP 缺少 ${esp_rmb}（当前是否在独显模式？）" >&2; exit 1; }

    local ts bdir
    ts="$(/bin/date +%Y%m%d-%H%M%S)"
    bdir="${BACKUP_ROOT}/backup-${ts}"
    /bin/mkdir -p "${bdir}"
    /bin/cp -p "${cfg}" "${bdir}/config.plist"
    /usr/bin/ditto "${esp_rmb}" "${bdir}/RembrandtGfx.kext"
    local orig_had_edid=0
    if [[ -f "${EDID_DST}" ]]; then
        /bin/cp -p "${EDID_DST}" "${bdir}/DisplayProductID-cd1"
        orig_had_edid=1
    fi
    printf '%s\n' "${orig_had_edid}" > "${bdir}/had_edid.txt"
    /bin/ln -sfn "${bdir}" "${LATEST_LINK}"

    on_err() {
        echo "ERROR: 部署或读回校验失败，自动回滚..." >&2
        /bin/cp -f "${bdir}/config.plist" "${cfg}" 2>/dev/null || true
        /bin/rm -rf "${esp_rmb}" 2>/dev/null || true
        /usr/bin/ditto "${bdir}/RembrandtGfx.kext" "${esp_rmb}" 2>/dev/null || true
        if [[ "${orig_had_edid}" -eq 1 ]]; then
            /bin/cp -f "${bdir}/DisplayProductID-cd1" "${EDID_DST}" 2>/dev/null || true
        else
            /bin/rm -f "${EDID_DST}" 2>/dev/null || true
        fi
        unmount_esp_if_needed
        exit 1
    }
    trap on_err ERR

    # 1. Sync RembrandtGfx A3.21 -> ESP & verify MD5
    /bin/rm -rf "${esp_rmb}"
    COPYFILE_DISABLE=1 /usr/bin/ditto "${RMB_KEXT}" "${esp_rmb}"
    /usr/bin/find "${esp_rmb}" -name '._*' -delete 2>/dev/null || true
    [[ "$(/sbin/md5 -q "${RMB_KEXT}/Contents/MacOS/RembrandtGfx")" == "$(/sbin/md5 -q "${esp_rmb}/Contents/MacOS/RembrandtGfx")" ]]

    # 2. Install 240Hz DisplayProductID-cd1 override & verify plutil + MD5
    /bin/mkdir -p "${EDID_DIR}"
    /bin/cp -f "${EDID_240}" "${EDID_DST}"
    /usr/sbin/chown root:wheel "${EDID_DST}"
    /bin/chmod 0644 "${EDID_DST}"
    /usr/bin/plutil -lint "${EDID_DST}" >/dev/null
    [[ "$(/sbin/md5 -q "${EDID_240}")" == "$(/sbin/md5 -q "${EDID_DST}")" ]]

    # 3. Update ESP config.plist boot-args (keep -rmbnohalt -rmbnomode2 & all A3.20 flags!)
    /usr/bin/python3 - "${cfg}" "${flag}" <<'PY'
import plistlib, sys
p, want_flag = sys.argv[1], sys.argv[2]
pl = plistlib.load(open(p, "rb"))
nv = pl["NVRAM"]["Add"]["7C436110-AB2A-4BBB-A880-FE41995C9F82"]
args = nv.get("boot-args", "").split()
# Safety check: never strip -rmbnohalt or -rmbnomode2
for must in ("-rmbnohalt", "-rmbnomode2"):
    if must not in args:
        args.append(must)
drop = {"-rmbkeepdsc", "-rmbkeepfec", "-rmbno240"}
args = [a for a in args if a not in drop]
args.append(want_flag)
nv["boot-args"] = " ".join(args)
assert nv["boot-args"].strip()
with open(p, "wb") as fp:
    plistlib.dump(pl, fp, sort_keys=True)
PY

    # 4. Readback verification
    /usr/bin/plutil -lint "${cfg}" >/dev/null
    /usr/bin/python3 - "${cfg}" "${flag}" <<'PY'
import plistlib, sys
pl = plistlib.load(open(sys.argv[1], "rb"))
want_flag = sys.argv[2]
ba = pl["NVRAM"]["Add"]["7C436110-AB2A-4BBB-A880-FE41995C9F82"].get("boot-args", "").split()
for must in ("-rmbnohalt", "-rmbnomode2", "-rmbnoqcasync", want_flag):
    assert must in ba, f"missing {must}"
assert "-rmbno240" not in ba
PY

    trap - ERR
    unmount_esp_if_needed

    echo "[install] 240Hz eDP DSC + A3.21 部署与读回校验全部通过！"
    echo "  Mode    : ${label} (${flag})"
    echo "  Kext    : RembrandtGfx A3.21 (ws_cap_mb=180, md5=$(/sbin/md5 -q "${RMB_KEXT}/Contents/MacOS/RembrandtGfx"))"
    echo "  EDID    : ${EDID_DST} (60/120/165/240Hz + ppmm 8.4, md5=$(/sbin/md5 -q "${EDID_DST}"))"
    echo "  Backup  : ${bdir}"
    echo "下一步请重启验收：sudo shutdown -r now"
}

cmd_rollback() {
    need_root "rollback"
    local bdir="${1:-}"
    if [[ -z "${bdir}" && -L "${LATEST_LINK}" ]]; then
        bdir="$(/usr/bin/readlink "${LATEST_LINK}")"
    fi
    [[ -n "${bdir}" && -f "${bdir}/config.plist" ]] || { echo "ERROR: 找不到可用备份目录（${LATEST_LINK}）" >&2; exit 1; }

    mount_esp
    local cfg="${ESP_MNT}/EFI/OC/config.plist"
    local esp_rmb="${ESP_MNT}/EFI/OC/Kexts/RembrandtGfx.kext"

    /bin/cp -f "${bdir}/config.plist" "${cfg}"
    /usr/bin/plutil -lint "${cfg}" >/dev/null
    [[ "$(/sbin/md5 -q "${bdir}/config.plist")" == "$(/sbin/md5 -q "${cfg}")" ]]

    if [[ -d "${bdir}/RembrandtGfx.kext" ]]; then
        /bin/rm -rf "${esp_rmb}"
        COPYFILE_DISABLE=1 /usr/bin/ditto "${bdir}/RembrandtGfx.kext" "${esp_rmb}"
        /usr/bin/find "${esp_rmb}" -name '._*' -delete 2>/dev/null || true
        [[ "$(/sbin/md5 -q "${bdir}/RembrandtGfx.kext/Contents/MacOS/RembrandtGfx")" == "$(/sbin/md5 -q "${esp_rmb}/Contents/MacOS/RembrandtGfx")" ]]
    fi

    if [[ -f "${bdir}/DisplayProductID-cd1" ]]; then
        /bin/cp -f "${bdir}/DisplayProductID-cd1" "${EDID_DST}"
        /usr/sbin/chown root:wheel "${EDID_DST}"
        /bin/chmod 0644 "${EDID_DST}"
        /usr/bin/plutil -lint "${EDID_DST}" >/dev/null
        [[ "$(/sbin/md5 -q "${bdir}/DisplayProductID-cd1")" == "$(/sbin/md5 -q "${EDID_DST}")" ]]
    elif [[ -f "${EDID_120}" ]]; then
        /bin/cp -f "${EDID_120}" "${EDID_DST}"
        /usr/sbin/chown root:wheel "${EDID_DST}"
        /bin/chmod 0644 "${EDID_DST}"
    fi

    unmount_esp_if_needed
    echo "[rollback] 已按 ${bdir} 完整回滚 config.plist、RembrandtGfx.kext 与 DisplayProductID-cd1（md5 & plutil PASS）"
    echo "请重启恢复：sudo shutdown -r now"
}

case "${1:-status}" in
    status)      cmd_status ;;
    install)     cmd_install keepdsc ;;
    install-fec) cmd_install keepfec ;;
    rollback)    cmd_rollback "${2:-}" ;;
    *)
        echo "用法: bash $0 {status|install|install-fec|rollback}" >&2
        exit 1
        ;;
esac
