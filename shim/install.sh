#!/bin/bash
# AMD 610M Phase 2 Optimizer Installer (status | install | rollback | live-off)
# - Installs /Library/GPUBundles/AMD610MShim.bundle (zero-os.dmgs1 WindowServer 128-pass async bypass)
# - Enables rmbqcshim=1 + safe large-window 0xC0 GTT spill (rmbgttspill=6 rmbgttthresh=200 rmbgttc0min=8)
# - Keeps -rmbnoqcasync ON (never mutates QuartzCore/os.dmgs1 -> zero Safari SIGBUS)
# - Full timestamped backup, plutil/codesign/md5 readback verification, auto-rollback on error
set -euo pipefail

export PATH="/usr/bin:/bin:/usr/sbin:/sbin"

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "${HERE}/.." && pwd)"
SHIM_SRC="${HERE}/build/AMD610MShim.bundle"
SHIM_DST="/Library/GPUBundles/AMD610MShim.bundle"
RMB_KEXT="${RMB_KEXT:-${ROOT}/build/RembrandtGfx.kext}"
BACKUP_ROOT="/Users/Shared/amd610m-shim-backups"
LATEST_LINK="${BACKUP_ROOT}/latest"
LIVE_OFF_FLAG="/Users/Shared/rmb-qcshim.off"
ESP_DEV="disk0s1"
ESP_MNT="/Volumes/SYSTEM"
MOUNTED_BY_US=0

need_root() {
    local subcmd="$1"
    if [[ "$(/usr/bin/id -u)" -ne 0 ]]; then
        echo "需要 root 权限，请执行：" >&2
        echo "  sudo bash \"${HERE}/install.sh\" ${subcmd}" >&2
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
    echo "=== AMD 610M 性能优化状态（AMD610MShim + A3.22 池化 GTT v2.5 + 240Hz DSC）==="
    if [[ -d "${SHIM_DST}" ]]; then
        local cs="FAIL"
        /usr/bin/codesign --verify --strict "${SHIM_DST}" >/dev/null 2>&1 && cs="PASS"
        echo "Shim Bundle : INSTALLED (${SHIM_DST}, codesign=${cs})"
    else
        echo "Shim Bundle : NOT INSTALLED"
    fi
    if [[ -f "${LIVE_OFF_FLAG}" ]]; then
        echo "Live Switch : DISABLED (${LIVE_OFF_FLAG} 存在)"
    else
        echo "Live Switch : ENABLED"
    fi
    local mp mc
    mp="$(/usr/sbin/ioreg -r -c AMDRadeonX6000_AMDNavi23GraphicsAccelerator -d 1 2>/dev/null | /usr/bin/awk -F'"' '/"MetalPluginName"/{print $4; exit}' || true)"
    mc="$(/usr/sbin/ioreg -r -c AMDRadeonX6000_AMDNavi23GraphicsAccelerator -d 1 2>/dev/null | /usr/bin/awk -F'"' '/"MetalPluginClassName"/{print $4; exit}' || true)"
    echo "IORegistry  : MetalPluginName=${mp:-N/A} Class=${mc:-N/A}"
    local ba
    ba="$(/usr/sbin/sysctl -n kern.bootargs 2>/dev/null || true)"
    local flags
    flags="$(/usr/bin/python3 -c 'import sys; a=sys.argv[1].split(); print(" ".join(x for x in a if x.startswith(("rmbqcshim=","-rmbnoqcasync","-rmbnoqcshim","-rmbkeepdsc","-rmbkeepfec","rmbgtt","rmbgfxclk=","rmbworkingset="))))' "${ba}" 2>/dev/null || true)"
    echo "Boot Args   : ${flags:-none}"
    local go
    go="$(/usr/sbin/sysctl -n debug.rmb_gttoverflow 2>/dev/null || true)"
    if [[ -n "${go}" ]]; then
        local gh gf gz gr gmb hits miss gzero zskip afails
        gh="$(/usr/sbin/sysctl -n debug.rmb_gtt_hooked 2>/dev/null || echo 0)"
        gf="$(/usr/sbin/sysctl -n debug.rmb_gtt_flip_hooked 2>/dev/null || echo 0)"
        gz="$(/usr/sbin/sysctl -n debug.rmb_gtt_zero_hooked 2>/dev/null || echo 0)"
        gr="$(/usr/sbin/sysctl -n debug.rmb_gtt_routed 2>/dev/null || echo 0)"
        gmb="$(/usr/sbin/sysctl -n debug.rmb_gtt_routed_mb 2>/dev/null || echo 0)"
        hits="$(/usr/sbin/sysctl -n debug.rmb_gtt_pool_hits 2>/dev/null || echo 0)"
        miss="$(/usr/sbin/sysctl -n debug.rmb_gtt_pool_misses 2>/dev/null || echo 0)"
        gzero="$(/usr/sbin/sysctl -n debug.rmb_gtt_gpu_zeroes 2>/dev/null || echo 0)"
        zskip="$(/usr/sbin/sysctl -n debug.rmb_gtt_zero_skip 2>/dev/null || echo 0)"
        afails="$(/usr/sbin/sysctl -n debug.rmb_alloclarge_fails 2>/dev/null || echo 0)"
        local wsv wscap wsk cz czf mp_pruned
        wsv="$(/usr/sbin/sysctl -n debug.rmb_gtt_ws_vram 2>/dev/null || echo N/A)"
        wscap="$(/usr/sbin/sysctl -n debug.rmb_gtt_ws_cap_mb 2>/dev/null || echo N/A)"
        wsk="$(/usr/sbin/sysctl -n debug.rmb_gtt_skip_ws_vram 2>/dev/null || echo 0)"
        cz="$(/usr/sbin/sysctl -n debug.rmb_gtt_cpu_zeroes 2>/dev/null || echo N/A)"
        czf="$(/usr/sbin/sysctl -n debug.rmb_gtt_cpu_zero_fails 2>/dev/null || echo 0)"
        mp_pruned="$(/usr/sbin/sysctl -n debug.rmb_gtt_maps_pruned 2>/dev/null || echo N/A)"
        echo "GTT v2.5    : mode=${go} hooks(alloc=${gh} flip=${gf} zero=${gz}) routed=${gr}/${gmb}MB pool(hit=${hits} miss=${miss}) cpuZero=${cz}(fail=${czf}) pruned=${mp_pruned} gpuZero=${gzero} allocLargeFail=${afails}"
        echo "WS VRAM Fast: en=${wsv} cap=${wscap}MB kept=${wsk}"
    fi
    local prof
    prof="$(/usr/sbin/sysctl -n debug.rmb_vram_prof 2>/dev/null || true)"
    if [[ -n "${prof}" ]]; then
        echo "${prof}" | /usr/bin/grep -E '^(gttspill|a3tune|dispclk|vram|sizes|  0xC0_fb1)' | /usr/bin/head -n 7
    else
        echo "VRAM Prof   : unavailable (非核显模式)"
    fi
    local ws_hits sb_deny
    ws_hits="$(/usr/bin/log show --last 15m --predicate 'process == "WindowServer" AND eventMessage CONTAINS "AMD610MShim:"' --style compact 2>/dev/null | /usr/bin/tail -n 3 || true)"
    sb_deny="$(/usr/bin/log show --last 15m --predicate 'eventMessage CONTAINS "AMD610MShim" AND eventMessage CONTAINS "deny"' --style compact 2>/dev/null | /usr/bin/grep -c "AMD610MShim" || true)"
    echo "Sandbox Deny: ${sb_deny:-0} (last 15m)"
    if [[ -n "${ws_hits}" ]]; then
        echo "Shim Log    :"
        echo "${ws_hits}"
    fi
    if [[ -L "${LATEST_LINK}" ]]; then
        echo "Backup      : $(/usr/bin/readlink "${LATEST_LINK}")"
    else
        echo "Backup      : none"
    fi
}

cmd_install() {
    need_root "install"

    [[ -d "${SHIM_SRC}" ]] || { echo "ERROR: 未找到 ${SHIM_SRC}，请先运行 bash \"${HERE}/build.sh\"" >&2; exit 1; }
    /usr/bin/codesign --verify --strict "${SHIM_SRC}" >/dev/null
    /usr/bin/plutil -lint "${SHIM_SRC}/Contents/Info.plist" >/dev/null
    [[ -d "${RMB_KEXT}" ]] || { echo "ERROR: 未找到 ${RMB_KEXT}" >&2; exit 1; }

    mount_esp
    local cfg="${ESP_MNT}/EFI/OC/config.plist"
    local esp_rmb="${ESP_MNT}/EFI/OC/Kexts/RembrandtGfx.kext"

    local ts bdir
    ts="$(/bin/date +%Y%m%d-%H%M%S)"
    bdir="${BACKUP_ROOT}/backup-${ts}"
    /bin/mkdir -p "${bdir}"
    /bin/cp -p "${cfg}" "${bdir}/config.plist"
    local orig_had_shim=0
    if [[ -d "${SHIM_DST}" ]]; then
        /usr/bin/ditto "${SHIM_DST}" "${bdir}/AMD610MShim.bundle"
        orig_had_shim=1
    fi
    printf '%s\n' "${orig_had_shim}" > "${bdir}/had_shim.txt"
    /bin/ln -sfn "${bdir}" "${LATEST_LINK}"

    on_err() {
        echo "ERROR: 安装校验失败，自动回滚..." >&2
        /bin/cp -f "${bdir}/config.plist" "${cfg}" 2>/dev/null || true
        if [[ "${orig_had_shim}" -eq 1 ]]; then
            /bin/rm -rf "${SHIM_DST}" 2>/dev/null || true
            /usr/bin/ditto "${bdir}/AMD610MShim.bundle" "${SHIM_DST}" 2>/dev/null || true
        else
            /bin/rm -rf "${SHIM_DST}" 2>/dev/null || true
        fi
        unmount_esp_if_needed
        exit 1
    }
    trap on_err ERR

    # 1. Install AMD610MShim.bundle -> /Library/GPUBundles/ (root:wheel 0755)
    /bin/mkdir -p "/Library/GPUBundles"
    /bin/rm -rf "${SHIM_DST}" "${LIVE_OFF_FLAG}"
    /usr/bin/ditto "${SHIM_SRC}" "${SHIM_DST}"
    /usr/sbin/chown -R root:wheel "${SHIM_DST}"
    /bin/chmod -R a+rX,go-w "${SHIM_DST}"
    /usr/bin/codesign --verify --strict "${SHIM_DST}" >/dev/null
    [[ "$(/sbin/md5 -q "${SHIM_SRC}/Contents/MacOS/AMD610MShim")" == "$(/sbin/md5 -q "${SHIM_DST}/Contents/MacOS/AMD610MShim")" ]]

    # 2. Ensure ESP RembrandtGfx.kext matches A3.17 build
    if [[ -d "${esp_rmb}" ]]; then
        if [[ "$(/sbin/md5 -q "${RMB_KEXT}/Contents/MacOS/RembrandtGfx")" != "$(/sbin/md5 -q "${esp_rmb}/Contents/MacOS/RembrandtGfx")" ]]; then
            /usr/bin/ditto "${esp_rmb}" "${bdir}/RembrandtGfx.kext"
            /bin/rm -rf "${esp_rmb}"
            /usr/bin/ditto "${RMB_KEXT}" "${esp_rmb}"
            [[ "$(/sbin/md5 -q "${RMB_KEXT}/Contents/MacOS/RembrandtGfx")" == "$(/sbin/md5 -q "${esp_rmb}/Contents/MacOS/RembrandtGfx")" ]]
            echo "[kext] 已同步 RembrandtGfx.kext -> ESP"
        else
            echo "[kext] ESP RembrandtGfx.kext 已为最新 A3.23（md5 一致，无需重写）"
        fi
    fi

    # 3. Update boot-args in config.plist (A3.20: per-proc Shim + GTT v2.4 + WS VRAM fast-path + workingSet 2048MB)
    /usr/bin/python3 - "${cfg}" <<'PY'
import plistlib, sys
p = sys.argv[1]
pl = plistlib.load(open(p, "rb"))
nv = pl["NVRAM"]["Add"]["7C436110-AB2A-4BBB-A880-FE41995C9F82"]
args = nv.get("boot-args", "").split()
drop_exact = {"-rmbnoqcshim", "-rmbnoqcasync", "-rmbgttoverflow", "-rmbnowsvram"}
drop_prefix = ("rmbqcshim=", "rmbgttoverflow=", "rmbgttspill=", "rmbgttthresh=", "rmbgttc0min=", "rmbworkingset=", "rmbgttwsvram=", "rmbgttwscap=")
args = [a for a in args if a not in drop_exact and not a.startswith(drop_prefix)]
args += ["-rmbnoqcasync", "rmbqcshim=1", "rmbgttoverflow=3", "rmbgttspill=0", "rmbworkingset=2048"]
nv["boot-args"] = " ".join(args)
assert nv["boot-args"].strip()
with open(p, "wb") as fp:
    plistlib.dump(pl, fp, sort_keys=True)
PY

    # 4. Readback verification
    /usr/bin/plutil -lint "${cfg}" >/dev/null
    /usr/bin/python3 - "${cfg}" <<'PY'
import plistlib, sys
pl = plistlib.load(open(sys.argv[1], "rb"))
ba = pl["NVRAM"]["Add"]["7C436110-AB2A-4BBB-A880-FE41995C9F82"].get("boot-args", "").split()
for want in ("-rmbnoqcasync", "rmbqcshim=1", "rmbgttoverflow=3", "rmbgttspill=0", "rmbworkingset=2048"):
    assert want in ba, f"missing {want}"
assert "-rmbnoqcshim" not in ba
PY

    trap - ERR
    unmount_esp_if_needed

    echo "[install] 部署与读回校验全部通过！"
    echo "  Shim    : ${SHIM_DST} (root:wheel, codesign PASS, md5 PASS)"
    echo "  Config  : -rmbnoqcasync rmbqcshim=1 rmbgttoverflow=3 rmbgttspill=0 rmbworkingset=2048"
    echo "  Backup  : ${bdir}"
    echo "下一步请重启生效：sudo shutdown -r now"
}

cmd_rollback() {
    need_root "rollback"
    local bdir="${1:-}"
    if [[ -z "${bdir}" && -L "${LATEST_LINK}" ]]; then
        bdir="$(/usr/bin/readlink "${LATEST_LINK}")"
    fi

    mount_esp
    local cfg="${ESP_MNT}/EFI/OC/config.plist"

    if [[ -n "${bdir}" && -f "${bdir}/config.plist" ]]; then
        /bin/cp -f "${bdir}/config.plist" "${cfg}"
        /usr/bin/plutil -lint "${cfg}" >/dev/null
        [[ "$(/sbin/md5 -q "${bdir}/config.plist")" == "$(/sbin/md5 -q "${cfg}")" ]]
        if [[ -d "${bdir}/RembrandtGfx.kext" ]]; then
            /bin/rm -rf "${ESP_MNT}/EFI/OC/Kexts/RembrandtGfx.kext"
            /usr/bin/ditto "${bdir}/RembrandtGfx.kext" "${ESP_MNT}/EFI/OC/Kexts/RembrandtGfx.kext"
        fi
        if [[ -d "${bdir}/AMD610MShim.bundle" ]]; then
            /bin/rm -rf "${SHIM_DST}"
            /usr/bin/ditto "${bdir}/AMD610MShim.bundle" "${SHIM_DST}"
            /usr/sbin/chown -R root:wheel "${SHIM_DST}"
        else
            /bin/rm -rf "${SHIM_DST}"
        fi
        echo "[rollback] 已按备份 ${bdir} 完整回滚 config.plist 与 Shim"
    else
        /bin/rm -rf "${SHIM_DST}"
        /usr/bin/python3 - "${cfg}" <<'PY'
import plistlib, sys
p = sys.argv[1]
pl = plistlib.load(open(p, "rb"))
nv = pl["NVRAM"]["Add"]["7C436110-AB2A-4BBB-A880-FE41995C9F82"]
args = nv.get("boot-args", "").split()
args = [a for a in args if a not in ("-rmbnoqcshim", "-rmbgttoverflow") and not a.startswith(("rmbqcshim=", "rmbgttoverflow=", "rmbgttspill=", "rmbgttthresh=", "rmbgttc0min="))]
if "-rmbnoqcasync" not in args:
    args.append("-rmbnoqcasync")
args += ["rmbgttspill=1", "rmbgttthresh=200"]
nv["boot-args"] = " ".join(args)
with open(p, "wb") as fp:
    plistlib.dump(pl, fp, sort_keys=True)
PY
        /usr/bin/plutil -lint "${cfg}" >/dev/null
        echo "[rollback] 已移除 AMD610MShim 并恢复 rmbgttspill=1 rmbgttthresh=200"
    fi
    /bin/rm -f "${LIVE_OFF_FLAG}"
    unmount_esp_if_needed
    echo "请重启使回滚生效：sudo shutdown -r now"
}

cmd_live_off() {
    need_root "live-off"
    /usr/sbin/sysctl -w debug.rmb_gttoverflow=0 >/dev/null 2>&1 || true
    /usr/sbin/sysctl -w debug.rmb_gtt_spill=1 >/dev/null 2>&1 || true
    /usr/bin/touch "${LIVE_OFF_FLAG}"
    echo "[live-off] 已免重启关闭 rmb_gttoverflow=0（回落 gttspill=1），并写入 ${LIVE_OFF_FLAG}（重启 WindowServer 后停用 Shim）"
}

cmd_update_shim() {
    need_root "update-shim"
    [[ -d "${SHIM_SRC}" ]] || { echo "ERROR: 未找到 ${SHIM_SRC}，请先运行 bash \"${HERE}/build.sh\"" >&2; exit 1; }
    /usr/bin/codesign --verify --strict "${SHIM_SRC}" >/dev/null
    /usr/bin/plutil -lint "${SHIM_SRC}/Contents/Info.plist" >/dev/null

    local ts bdir
    ts="$(/bin/date +%Y%m%d-%H%M%S)"
    bdir="${BACKUP_ROOT}/shim-only-${ts}"
    /bin/mkdir -p "${bdir}"
    if [[ -d "${SHIM_DST}" ]]; then
        /usr/bin/ditto "${SHIM_DST}" "${bdir}/AMD610MShim.bundle"
    fi

    on_shim_err() {
        echo "ERROR: Shim 更新校验失败，自动回滚..." >&2
        if [[ -d "${bdir}/AMD610MShim.bundle" ]]; then
            /bin/rm -rf "${SHIM_DST}" 2>/dev/null || true
            /usr/bin/ditto "${bdir}/AMD610MShim.bundle" "${SHIM_DST}" 2>/dev/null || true
            /usr/sbin/chown -R root:wheel "${SHIM_DST}" 2>/dev/null || true
        fi
        exit 1
    }
    trap on_shim_err ERR

    /bin/rm -rf "${SHIM_DST}" /tmp/ws-metal-trace.log /tmp/rmb-shim-trace
    /usr/bin/ditto "${SHIM_SRC}" "${SHIM_DST}"
    /usr/sbin/chown -R root:wheel "${SHIM_DST}"
    /bin/chmod -R a+rX,go-w "${SHIM_DST}"
    /usr/bin/codesign --verify --strict "${SHIM_DST}" >/dev/null
    [[ "$(/sbin/md5 -q "${SHIM_SRC}/Contents/MacOS/AMD610MShim")" == "$(/sbin/md5 -q "${SHIM_DST}/Contents/MacOS/AMD610MShim")" ]]
    trap - ERR
    echo "[update-shim] 已更新 ${SHIM_DST} (codesign PASS, md5 PASS，未碰 EFI/kext)"
    echo "  备份: ${bdir}"
    echo "  生效: 退出登录再重新登录（或重启）后 WindowServer 自动加载 v1.1"
}

cmd_trace() {
    local dur="${1:-5}"
    /bin/rm -f /tmp/rmb-shim-trace
    /bin/sleep 0.6
    echo "=== 1 秒后开启 WindowServer Metal X-Ray 采样 (${dur}s)，请连续点击台前调度！==="
    /bin/sleep 1
    /usr/bin/touch /tmp/rmb-shim-trace
    /bin/sleep "${dur}"
    /bin/rm -f /tmp/rmb-shim-trace
    /bin/sleep 0.6
    echo "=== WindowServer 逐 0.5s 真实 Metal 管线时序 (/tmp/ws-metal-trace.log) ==="
    if [[ -f /tmp/ws-metal-trace.log ]]; then
        /usr/bin/tail -n 14 /tmp/ws-metal-trace.log
    else
        echo "无输出（请确认已加载 AMD610MShim v1.2：sudo bash $0 update-shim 后注销重登/重启）"
    fi
}

cmd_tune() {
    local mode="${1:-show}"
    local cfg="/Users/Shared/rmb-ca-tune.cfg"
    case "${mode}" in
        show)
            echo "=== QuartzCore 热调配置 (${cfg}) ==="
            if [[ -f "${cfg}" ]]; then
                /bin/cat "${cfg}"
            else
                echo "(未启用，全部使用 macOS 原生默认值)"
            fi
            ;;
        off|reset)
            /bin/rm -f "${cfg}"
            echo "[tune] 已清除 ${cfg}，0.5 秒内自动恢复 macOS 原生默认值（零重启）"
            ;;
        balanced)
            cat <<'EOF' > "${cfg}"
# AMD 610M Stage Manager balanced preset (live-reloaded by AMD610MShim v1.2 every 0.5s)
float CA_BACKDROP_SCALE 0.25
uint  CA_FLATTEN_REUSE_POOL_SIZE 32
uint  CA_SDF_DUPLICATE_MINIMUM_CACHE_COUNT 1
opt   CA_DISABLE_LUMA_COMPUTE 1
opt   CA_DISABLE_COLOR_MANAGE_FLATTENED 1
EOF
            /bin/chmod 0644 "${cfg}"
            echo "[tune] 已应用 balanced 档（Backdrop 0.25× + Flatten 池 32 + 关 Luma Compute & 扁平色彩管理），0.5 秒生效！"
            ;;
        turbo)
            cat <<'EOF' > "${cfg}"
# AMD 610M Stage Manager turbo preset (live-reloaded by AMD610MShim v1.2 every 0.5s)
float CA_BACKDROP_SCALE 0.125
uint  CA_BACKDROP_THROTTLE_CONSTANT 4
uint  CA_FLATTEN_REUSE_POOL_SIZE 48
uint  CA_SDF_DUPLICATE_MINIMUM_CACHE_COUNT 1
opt   CA_DISABLE_LUMA_COMPUTE 1
opt   CA_DISABLE_SEPARATED_SHADOWS 1
opt   CA_DISABLE_COLOR_MANAGE_FLATTENED 1
EOF
            /bin/chmod 0644 "${cfg}"
            echo "[tune] 已应用 turbo 档（Backdrop 0.125× + 节流 4 + Flatten 池 48 + 关分离阴影/Luma Compute），0.5 秒生效！"
            ;;
        noflat)
            cat <<'EOF' > "${cfg}"
# AMD 610M Stage Manager noflat test (isolates Window Flattening giant L-passes)
float CA_BACKDROP_SCALE 0.125
uint  CA_BACKDROP_THROTTLE_CONSTANT 4
uint  CA_SDF_DUPLICATE_MINIMUM_CACHE_COUNT 1
opt   CA_DISABLE_WINDOW_FLATTENING 1
opt   CA_DISABLE_LUMA_COMPUTE 1
opt   CA_DISABLE_FILTERED_LUMA 1
opt   CA_DISABLE_SEPARATED_SHADOWS 1
opt   CA_DISABLE_COLOR_MANAGE_FLATTENED 1
EOF
            /bin/chmod 0644 "${cfg}"
            echo "[tune] 已应用 noflat 档（关窗口扁平化 + Backdrop 0.125× + 关阴影/Luma），0.5 秒生效！"
            ;;
        *)
            echo "用法: bash $0 tune {show|balanced|turbo|noflat|off}" >&2
            exit 1
            ;;
    esac
}

case "${1:-status}" in
    status)      cmd_status ;;
    install)     cmd_install ;;
    update-shim) cmd_update_shim ;;
    trace)       cmd_trace "${2:-5}" ;;
    tune)        cmd_tune "${2:-show}" ;;
    rollback)    cmd_rollback "${2:-}" ;;
    live-off)    cmd_live_off ;;
    *)
        echo "用法: bash $0 {status|install|update-shim|trace [sec]|tune {show|balanced|turbo|off}|rollback [backup_dir]|live-off}" >&2
        exit 1
        ;;
esac
