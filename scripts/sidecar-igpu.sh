#!/bin/bash
# AMD 610M iGPU Mode Sidecar Auto-Switch Guard (Zero-sudo, Zero-reboot)
# - In iGPU mode (-nvoff): enables existing SidecarFix-Xe (CPU x264 native420 or Apple VT SW H.264)
#   so Sidecar works without RTX 5070 NVENC.
# - In Discrete/Hybrid mode (no -nvoff): automatically switches back to caps.dylib + SidecarFix-NV
#   hardware HEVC so RTX 5070 stays zero-CPU hardware encoded.
# Usage:
#   bash tools/amd-igpu/sidecar-igpu.sh status
#   bash tools/amd-igpu/sidecar-igpu.sh enable [x264|vt] [native420|cpu420] [vbv_kbps]
#   bash tools/amd-igpu/sidecar-igpu.sh diag
#   bash tools/amd-igpu/sidecar-igpu.sh rollback
set -euo pipefail

export PATH="/usr/bin:/bin:/usr/sbin:/sbin"

DSH_DIR="${HOME}/Library/DSH"
GUARD="${DSH_DIR}/camera-caps-guard.sh"
CAPS_DYLIB="${DSH_DIR}/caps.dylib"
XE_DYLIB="/Library/GPUBundles/SidecarFixXe/libxevencvt.dylib"
X264_DYLIB="/Library/GPUBundles/SidecarFixXe/libx264_sidecar.dylib"
BACKUP_DIR="${DSH_DIR}/backup"
LATEST_LINK="${BACKUP_DIR}/sidecar-igpu-latest"
WAITSCHED_FLAG="/Users/Shared/rmb-qcshim-waitsched"

die() { echo "ERROR: $*" >&2; exit 1; }

is_igpu_mode() {
    /usr/sbin/sysctl -n kern.bootargs 2>/dev/null | /usr/bin/grep -q -- '-nvoff'
}

cmd_status() {
    echo "=== 核显 610M 随航 (SidecarFix-Xe / NV 自动切换) 状态 ==="
    if is_igpu_mode; then
        echo "GPU Mode    : iGPU (-nvoff, RTX 5070 已断电 -> 需 CPU 软编)"
    else
        echo "GPU Mode    : Discrete/Hybrid (RTX 5070 在线 -> 走 SidecarFix-NV 硬编)"
    fi
    local xe_ok="MISSING"
    if [[ -x "${XE_DYLIB}" && -x "${X264_DYLIB}" ]]; then
        xe_ok="READY (libxevencvt + libx264_sidecar)"
    fi
    echo "Xe Shims    : ${xe_ok}"
    local gmode="legacy (NV-only)"
    if [[ -f "${GUARD}" ]] && /usr/bin/grep -q -- 'AUTO-GPU-SIDECAR' "${GUARD}" 2>/dev/null; then
        gmode="AUTO-GPU (iGPU->Xe / dGPU->NV)"
    fi
    echo "Guard Mode  : ${gmode}"
    echo "DYLD_INSERT : $(/bin/launchctl getenv DYLD_INSERT_LIBRARIES 2>/dev/null || echo none)"
    echo "SIDECARFIX  : mode=$(/bin/launchctl getenv SIDECARFIX_MODE 2>/dev/null || echo -) enc=$(/bin/launchctl getenv SIDECARFIX_ENCODER 2>/dev/null || echo -) preset=$(/bin/launchctl getenv SIDECARFIX_PRESET 2>/dev/null || echo -) vbv=$(/bin/launchctl getenv SIDECARFIX_VBV 2>/dev/null || echo -)"
    echo "WaitSched   : $([[ -f "${WAITSCHED_FLAG}" ]] && echo "ON (${WAITSCHED_FLAG})" || echo "OFF")"
    local p
    for proc in avconferenced SidecarDisplayAgent; do
        p="$(/usr/bin/pgrep -x -- "${proc}" 2>/dev/null | /usr/bin/head -n 1 || true)"
        if [[ -n "${p}" ]]; then
            local has_caps="no" has_xe="no"
            /usr/sbin/lsof -p "${p}" 2>/dev/null | /usr/bin/grep -q -- "caps.dylib" && has_caps="yes" || true
            /usr/sbin/lsof -p "${p}" 2>/dev/null | /usr/bin/grep -q -- "libxevencvt.dylib" && has_xe="yes" || true
            echo "Process     : ${proc} (pid=${p}) caps=${has_caps} xe=${has_xe}"
        else
            echo "Process     : ${proc} (not running)"
        fi
    done
    if [[ -L "${LATEST_LINK}" ]]; then
        echo "Backup      : $(/usr/bin/readlink "${LATEST_LINK}")"
    else
        echo "Backup      : none"
    fi
}

cmd_enable() {
    local enc="${1:-x264}"
    local csc_mode="${2:-native420}"
    local vbv="${3:-16000}"
    case "${enc}" in
        x264|vt) ;;
        *) die "仅支持编码器 x264 或 vt（收到：${enc}）" ;;
    esac
    case "${csc_mode}" in
        cpu420|native420) ;;
        *) die "仅支持模式 cpu420 或 native420（收到：${csc_mode}）" ;;
    esac
    [[ "${vbv}" =~ ^[0-9]+$ ]] && [[ "${vbv}" -ge 4000 && "${vbv}" -le 60000 ]] || die "VBV 需在 4000..60000 kbps（收到：${vbv}）"

    [[ -x "${CAPS_DYLIB}" ]] || die "缺少 ${CAPS_DYLIB}"
    [[ -x "${XE_DYLIB}" ]] || die "缺少 ${XE_DYLIB}"
    [[ -x "${X264_DYLIB}" ]] || die "缺少 ${X264_DYLIB}"
    /usr/bin/codesign --verify --strict "${XE_DYLIB}" >/dev/null
    /usr/bin/codesign --verify --strict "${X264_DYLIB}" >/dev/null

    /bin/mkdir -p "${BACKUP_DIR}"
    local ts bk
    ts="$(/bin/date +%Y%m%d-%H%M%S)"
    bk="${BACKUP_DIR}/camera-caps-guard.sh.bak-${ts}"
    if [[ -f "${GUARD}" ]]; then
        /bin/cp -p "${GUARD}" "${bk}"
        /bin/ln -sfn "${bk}" "${LATEST_LINK}"
    fi

    on_err() {
        echo "ERROR: 配置或校验失败，自动回滚..." >&2
        if [[ -f "${bk}" ]]; then
            /bin/cp -f "${bk}" "${GUARD}" 2>/dev/null || true
            /bin/bash "${GUARD}" >/dev/null 2>&1 || true
        fi
        exit 1
    }
    trap on_err ERR

    /bin/cat > "${GUARD}" <<GUARD_EOF
#!/bin/bash
# AUTO-GPU-SIDECAR (managed by tools/amd-igpu/sidecar-igpu.sh)
# - iGPU mode (-nvoff): injects SidecarFix-Xe (${enc} ${csc_mode}) into avconferenced & SidecarDisplayAgent
# - Discrete/Hybrid mode: injects caps.dylib only (lets RTX 5070 SidecarFix-NV hardware HEVC run)
set -u

DYLIB="\${HOME}/Library/DSH/caps.dylib"
XE="/Library/GPUBundles/SidecarFixXe/libxevencvt.dylib"
FIT="\${HOME}/Library/DSH/sidecar-fit"
LOG="\${HOME}/Library/DSH/camera-caps.log"
IGPU_ENC="${enc}"
IGPU_MODE="${csc_mode}"

if /usr/sbin/sysctl -n kern.bootargs 2>/dev/null | /usr/bin/grep -q -- '-nvoff' && [[ -x "\${XE}" ]]; then
    /usr/bin/touch /Users/Shared/rmb-qcshim-waitsched 2>/dev/null || true
    /bin/launchctl setenv DYLD_INSERT_LIBRARIES "\${DYLIB}:\${XE}"
    /bin/launchctl setenv SIDECARFIX_MODE "\${IGPU_MODE}"
    /bin/launchctl setenv SIDECARFIX_ENCODER "\${IGPU_ENC}"
    if [[ "\${IGPU_ENC}" == "x264" ]]; then
        /bin/launchctl setenv SIDECARFIX_PRESET ultrafast
        /bin/launchctl setenv SIDECARFIX_CRF 15
        /bin/launchctl setenv SIDECARFIX_VBV ${vbv}
    else
        /bin/launchctl unsetenv SIDECARFIX_PRESET 2>/dev/null || true
        /bin/launchctl unsetenv SIDECARFIX_CRF 2>/dev/null || true
        /bin/launchctl unsetenv SIDECARFIX_VBV 2>/dev/null || true
    fi
    NEED_XE=1
else
    /bin/launchctl setenv DYLD_INSERT_LIBRARIES "\${DYLIB}"
    /bin/launchctl setenv SIDECARFIX_MODE 420
    /bin/launchctl unsetenv SIDECARFIX_ENCODER 2>/dev/null || true
    /bin/launchctl unsetenv SIDECARFIX_PRESET 2>/dev/null || true
    /bin/launchctl unsetenv SIDECARFIX_CRF 2>/dev/null || true
    /bin/launchctl unsetenv SIDECARFIX_VBV 2>/dev/null || true
    NEED_XE=0
fi

for name in ContinuityCaptureAgent avconferenced SidecarDisplayAgent; do
    pid=\$(/usr/bin/pgrep -x -- "\${name}" 2>/dev/null | /usr/bin/head -n 1 || true)
    [[ -n "\${pid}" ]] || continue
    libs=\$(/usr/sbin/lsof -p "\${pid}" 2>/dev/null || true)
    if ! printf '%s\n' "\${libs}" | /usr/bin/grep -q -- "caps.dylib"; then
        echo "\$(/bin/date '+%F %T') kill \${name} \${pid} (no caps)" >> "\${LOG}"
        /usr/bin/killall "\${name}" 2>/dev/null || true
        continue
    fi
    if [[ "\${name}" != "ContinuityCaptureAgent" ]]; then
        if [[ "\${NEED_XE}" -eq 1 ]] && ! printf '%s\n' "\${libs}" | /usr/bin/grep -q -- "libxevencvt.dylib"; then
            echo "\$(/bin/date '+%F %T') kill \${name} \${pid} (no xe in igpu)" >> "\${LOG}"
            /usr/bin/killall "\${name}" 2>/dev/null || true
        elif [[ "\${NEED_XE}" -eq 0 ]] && printf '%s\n' "\${libs}" | /usr/bin/grep -q -- "libxevencvt.dylib"; then
            echo "\$(/bin/date '+%F %T') kill \${name} \${pid} (stale xe in dgpu)" >> "\${LOG}"
            /usr/bin/killall "\${name}" 2>/dev/null || true
        fi
    fi
done

[[ -x "\${FIT}" ]] && "\${FIT}" --auto >/dev/null 2>&1 || true
exit 0
GUARD_EOF

    /bin/chmod 0755 "${GUARD}"
    /bin/bash -n "${GUARD}"

    # Apply immediately (zero reboot)
    /bin/bash "${GUARD}"
    /usr/bin/killall -9 avconferenced SidecarDisplayAgent 2>/dev/null || true

    # Readback verification
    local dyld_now
    dyld_now="$(/bin/launchctl getenv DYLD_INSERT_LIBRARIES 2>/dev/null || true)"
    if is_igpu_mode; then
        [[ "${dyld_now}" == *"libxevencvt.dylib"* ]] || die "DYLD_INSERT_LIBRARIES 未包含 libxevencvt.dylib"
    else
        [[ "${dyld_now}" == *"caps.dylib"* ]] || die "DYLD_INSERT_LIBRARIES 未包含 caps.dylib"
    fi

    trap - ERR
    echo "[enable] GPU 自适应随航守卫已即时生效（零重启，iGPU 编码器=${enc} 模式=${csc_mode}）！"
    echo "  Guard  : ${GUARD}"
    echo "  Backup : ${bk}"
    echo "直接重新连接 iPad 随航即可测试；如遇异常可一键回滚：bash $0 rollback"
}

cmd_rollback() {
    local bk="${1:-}"
    if [[ -z "${bk}" && -L "${LATEST_LINK}" ]]; then
        bk="$(/usr/bin/readlink "${LATEST_LINK}")"
    fi
    [[ -n "${bk}" && -f "${bk}" ]] || die "找不到备份文件（${LATEST_LINK}）"

    /bin/cp -f "${bk}" "${GUARD}"
    /bin/chmod 0755 "${GUARD}"
    /bin/bash -n "${GUARD}"
    [[ "$(/sbin/md5 -q "${bk}")" == "$(/sbin/md5 -q "${GUARD}")" ]]

    /bin/rm -f "${WAITSCHED_FLAG}" 2>/dev/null || true
    /bin/bash "${GUARD}"
    /usr/bin/killall -9 avconferenced SidecarDisplayAgent 2>/dev/null || true
    echo "[rollback] 已按 ${bk} 完整还原 camera-caps-guard.sh 并重载环境（md5 PASS，零重启）"
}

cmd_diag() {
    echo "=== SidecarFix-Xe 实时管线诊断 (最近 60s) ==="
    echo "ENV         : mode=$(/bin/launchctl getenv SIDECARFIX_MODE 2>/dev/null || echo -) enc=$(/bin/launchctl getenv SIDECARFIX_ENCODER 2>/dev/null || echo -) vbv=$(/bin/launchctl getenv SIDECARFIX_VBV 2>/dev/null || echo -) dbg=$(/bin/launchctl getenv SIDECARFIX_DEBUG 2>/dev/null || echo 0)"
    /usr/bin/log show --last 60s --style compact --predicate 'eventMessage CONTAINS "SidecarFix-Xe:"' 2>/dev/null | /usr/bin/grep -v "log run" | /usr/bin/tail -n 10 || true
    echo "--- VCPEncStats ---"
    /usr/bin/log show --last 60s --style compact --predicate 'process == "avconferenced" AND eventMessage CONTAINS "VCPEncStatsMonitor"' 2>/dev/null | /usr/bin/grep -v "log run" | /usr/bin/tail -n 5 | /usr/bin/sed 's/.*Bit_rate/Bit_rate/' | /usr/bin/cut -c1-130 || true
    echo "--- AWDL / LLW ---"
    /usr/sbin/ioreg -rc WTLWireless -l -w0 2>/dev/null | /usr/bin/grep -E '"Mtk(AwdlBa|AwdlData|LlwStats)"' | /usr/bin/sed 's/^ *[| ]*//' | /usr/bin/head -n 4 || true
}

case "${1:-status}" in
    status)   cmd_status ;;
    enable)   cmd_enable "${2:-x264}" "${3:-native420}" "${4:-16000}" ;;
    diag)     cmd_diag ;;
    debug-on)
        /bin/launchctl setenv SIDECARFIX_DEBUG 1
        /usr/bin/killall -9 avconferenced SidecarDisplayAgent 2>/dev/null || true
        echo "[debug] 已开启 SIDECARFIX_DEBUG=1 并重载，请重连随航拖动窗口 5 秒后运行：bash $0 diag"
        ;;
    debug-off)
        /bin/launchctl unsetenv SIDECARFIX_DEBUG 2>/dev/null || true
        /usr/bin/killall -9 avconferenced SidecarDisplayAgent 2>/dev/null || true
        echo "[debug] 已关闭 SIDECARFIX_DEBUG"
        ;;
    rollback) cmd_rollback "${2:-}" ;;
    *)
        echo "用法: bash $0 {status|enable [x264|vt] [cpu420|native420] [vbv]|diag|debug-on|debug-off|rollback}" >&2
        exit 1
        ;;
esac
