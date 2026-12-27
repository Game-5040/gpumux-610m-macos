#!/usr/bin/env bash
set -euo pipefail

BENCH="${BENCH:-/tmp/ab_bench}"

need_root() {
    if [ "${EUID}" -ne 0 ]; then
        echo "请使用 sudo 运行：sudo bash $0 $*" >&2
        exit 1
    fi
}

show_status() {
    echo "=== 当前 Phase A3 运行时参数 ==="
    sysctl debug.rmb_gtt_spill debug.rmb_gtt_thresh_mb debug.rmb_workingset_mb debug.rmb_gfxclk_min_mhz
    sysctl -n debug.rmb_vram_prof | head -n 4
}

do_rollback() {
    need_root rollback
    sysctl -w debug.rmb_gtt_spill=0 debug.rmb_gtt_thresh_mb=160 debug.rmb_workingset_mb=0 debug.rmb_gfxclk_min_mhz=0 >/dev/null
    echo "已恢复默认运行时参数（gttspill=0, thresh=160, workingset=0/512MB, gfxclk=0/stock）。"
    show_status
}

run_case() {
    local name="$1" spill="$2" thresh="$3" ws="$4" clk="$5"
    sysctl -w "debug.rmb_gtt_spill=${spill}" "debug.rmb_gtt_thresh_mb=${thresh}" \
              "debug.rmb_workingset_mb=${ws}" "debug.rmb_gfxclk_min_mhz=${clk}" >/dev/null
    local out smu vfree recov
    out="$("${BENCH}" 2>/dev/null | grep 'recMaxWS=' || true)"
    smu="$(sysctl -n debug.rmb_vram_prof | grep '^a3tune:' || true)"
    vfree="$(sysctl -n debug.rmb_vram_prof | sed -n 's/.*free=\([0-9]*MB\).*/\1/p' | head -n 1)"
    recov="$(ioreg -r -c AMDRadeonX6000_AMDNavi23GraphicsAccelerator -d 1 | sed -n 's/.*"recoveryCount"=\([0-9]*\).*/\1/p' | head -n 1)"
    echo "[${name}] vFree=${vfree} recov=${recov:-?} | ${out}"
    if [ "${clk}" != "0" ]; then
        echo "  ${smu}"
    fi
}

do_run() {
    need_root run
    [ -x "${BENCH}" ] || { echo "缺少测试程序 ${BENCH}" >&2; exit 1; }
    echo "=== Phase A3 零重启四组变量对照 (VRAM vs GTT / WorkingSet / SMU GFXCLK) ==="
    run_case "A:当前A3(GTT+4G+stock)" 2 160 4096 0
    run_case "B:纯VRAM(spill=0+512M+stock)" 0 160 0 0
    run_case "C:纯VRAM+SMU1800" 0 160 0 1800
    run_case "D:纯VRAM+SMU2200" 0 160 0 2200
    run_case "E:智能溢出340M+SMU2200" 1 340 0 2200

    # 检查 SMU 响应，若 resp!=1 则安全退回 clk=0
    local smu_line
    smu_line="$(sysctl -n debug.rmb_vram_prof | grep '^a3tune:' || true)"
    if echo "${smu_line}" | grep -q 'resp=1 '; then
        echo "=== 已保持 E 档（VRAM优先340MB阈值 + 512MB标准workingSet + SMU 2200MHz），可直接感受桌面流畅度 ==="
    else
        sysctl -w debug.rmb_gfxclk_min_mhz=0 >/dev/null
        echo "=== SMU SetHardMinGfxClk 未返回 resp=1 (${smu_line})，已自动回退 gfxclk=0，保持 gttspill=1 thresh=340 ws=0 ==="
    fi
}

do_stage() {
    need_root stage
    sysctl -w debug.rmb_gtt_spill=1 debug.rmb_gtt_thresh_mb=200 debug.rmb_workingset_mb=0 debug.rmb_gfxclk_min_mhz=1800 >/dev/null
    echo "=== 已切换到台前调度安全优化档（gttspill=1 仅0x40超200MB溢GART、0xC0永不溢防图标串图, workingset=512MB, gfxclk=1800MHz）==="
    if [ -x "${BENCH}" ]; then
        local out
        out="$("${BENCH}" 2>/dev/null | grep 'recMaxWS=' || true)"
        echo "  bench: ${out}"
    fi
    sysctl -n debug.rmb_vram_prof | head -n 6
}

case "${1:-run}" in
    run)      do_run ;;
    stage)    do_stage ;;
    status)   show_status ;;
    rollback) do_rollback ;;
    *)
        echo "用法: sudo bash $0 {run|stage|status|rollback}" >&2
        exit 1
        ;;
esac
