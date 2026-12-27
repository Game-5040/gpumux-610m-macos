#!/usr/bin/env bash
set -euo pipefail

SELF="$0"
ACTION="${1:-status}"

need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "需要 root 权限采样 WindowServer，请运行:"
    echo "  sudo bash $SELF run"
    exit 1
  fi
}

status() {
  local pid mode prof
  pid="$(pgrep -x WindowServer 2>/dev/null | head -n1 || true)"
  prof="$(sysctl -n debug.rmb_vram_prof 2>/dev/null | head -n 4 || true)"
  mode="$(system_profiler SPDisplaysDataType 2>/dev/null | grep -E 'Resolution:|UI Looks like:' | tr '\n' ' ' || true)"
  echo "=== 610M Stage Manager 探针状态 ==="
  echo "WindowServer PID: ${pid:-unknown}"
  echo "Display: ${mode:-unknown}"
  python3 - <<'PY' 2>/dev/null || true
import ctypes
ctypes.CDLL("/System/Library/Frameworks/QuartzCore.framework/QuartzCore")
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
libc._dyld_image_count.restype = ctypes.c_uint32
libc._dyld_get_image_name.argtypes = [ctypes.c_uint32]
libc._dyld_get_image_name.restype = ctypes.c_char_p
libc._dyld_get_image_vmaddr_slide.argtypes = [ctypes.c_uint32]
libc._dyld_get_image_vmaddr_slide.restype = ctypes.c_int64
for i in range(libc._dyld_image_count()):
    n = libc._dyld_get_image_name(i)
    if n and n.endswith(b"/QuartzCore"):
        slide = libc._dyld_get_image_vmaddr_slide(i)
        b = ctypes.string_at(0x7ff80d2edcc9 + slide, 31)
        if b[:27] == bytes([0x41,0x83,0xbf,0x78,0x0f,0x00,0x00,0x03,0x7f,0x15,0x41,0xf6,0x87,0x35,0x0e,0x00,0x00,0x04,0x75,0x0b,0x41,0xc7,0x87,0x38,0x0e,0x00,0x00]):
            val = b[27]
            st = "ASYNC PATCHED (0x00 -> 64-pass flush)" if val == 0 else f"SYNC WALL (0x{val:02x} -> 128-pass finish)"
            print(f"QuartzCore 0xe38: {st}")
        break
PY
  if [ -n "${prof}" ]; then
    echo "${prof}"
  else
    echo "debug.rmb_vram_prof: 不可读"
  fi
  if [ -f /tmp/ws-610m-stage.txt ]; then
    echo "上次样本: /tmp/ws-610m-stage.txt ($(wc -l < /tmp/ws-610m-stage.txt | tr -d ' ') 行)"
  else
    echo "上次样本: 无"
  fi
}

run_probe() {
  need_root
  local pid
  pid="$(pgrep -x WindowServer 2>/dev/null | head -n1 || true)"
  if [ -z "${pid}" ]; then
    echo "错误: 未找到 WindowServer 进程"
    exit 1
  fi

  echo "=== 2 秒后开始 4 秒只读采样（PID=${pid}），请立即连续点击台前调度切换窗口！==="
  sleep 2
  echo ">>> 正在采样 (4s)..."

  python3 - "${pid}" <<'PY'
import re, subprocess, sys, time

pid = sys.argv[1]
out_path = "/tmp/ws-610m-stage.txt"

def read_amd_stats():
    out = subprocess.check_output(
        ["ioreg", "-r", "-c", "AMDRadeonX6000_AMDNavi24Accelerator", "-d", "1", "-l", "-w0"],
        text=True, errors="ignore"
    )
    m = re.search(r'"PerformanceStatistics"\s*=\s*\{([^}]+)\}', out)
    if not m:
        out2 = subprocess.check_output(
            ["ioreg", "-r", "-c", "IOAccelerator", "-l", "-w0"],
            text=True, errors="ignore"
        )
        for blk in out2.split("+-o "):
            if "AMDRadeonX6000" in blk and "PerformanceStatistics" in blk:
                m = re.search(r'"PerformanceStatistics"\s*=\s*\{([^}]+)\}', blk)
                break
    d = {}
    if m:
        for k, v in re.findall(r'"([^"]+)"=(-?\d+)', m.group(1)):
            d[k] = int(v)
    return d

def read_prof():
    try:
        return subprocess.check_output(["sysctl", "-n", "debug.rmb_vram_prof"], text=True, errors="ignore")
    except Exception:
        return ""

a = read_amd_stats()
p0 = read_prof()
t0 = time.monotonic()

proc = subprocess.Popen(
    ["sample", pid, "4", "1", "-file", out_path],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
)
time.sleep(2.0)
mid = read_amd_stats()
ws_cpu = ""
wm_cpu = ""
for l in subprocess.check_output(["ps", "-Ao", "pid,pcpu,comm"], text=True, errors="ignore").splitlines():
    s = l.strip()
    if s.endswith("WindowServer"):
        ws_cpu = s
    elif s.endswith("WindowManager"):
        wm_cpu = s
_, err = proc.communicate(timeout=20)
b = read_amd_stats()
p1 = read_prof()
dt = max(time.monotonic() - t0, 0.1)

def dkey(k):
    return b.get(k, 0) - a.get(k, 0)

def mb(x):
    return x / (1024.0 * 1024.0)

util_a, util_m, util_b = a.get("Device Utilization %", -1), mid.get("Device Utilization %", -1), b.get("Device Utilization %", -1)
hw_wait = dkey("hardwareWaitTime") / 1e6
ev_wait = dkey("vramEvictionWaitTime") / 1e6
submits = dkey("hardwareSubmitCount")
flips = dkey("swapComplete2DFlipCount") or dkey("swapCompleteWindowCount")
agp_mb = mb(dkey("agpTextureCreationBytes"))
vfree_m, vfree_b = mb(mid.get("vramFreeBytes", 0)), mb(b.get("vramFreeBytes", 0))
recov = b.get("recoveryCount", 0)

print(f"=== 610M 台前调度 4s 采样完成 ({dt:.1f}s) ===")
print(f"CPU: {ws_cpu} | {wm_cpu}")
print(f"GPU Util: {util_a}% -> {util_m}% -> {util_b}% | vramFree={vfree_m:.0f}/{vfree_b:.0f}MB | recov={recov}")
print(f"Delta: hwWait={hw_wait:.1f}ms | evictWait={ev_wait:.1f}ms | submits={submits} ({submits/dt:.0f}/s) | flips={flips} | agpTex={agp_mb:.1f}MB")
for line in p1.splitlines():
    if line.startswith(("gttspill:", "a3tune:", "vram:")):
        print(" ", line[:115])

if proc.returncode != 0:
    print(f"sample 失败: {err.strip()}")
    sys.exit(0)

txt = open(out_path, errors="ignore").read()

# Split threads cleanly to isolate ws_main_thread
threads = re.split(r"(?=^    \d+ Thread_)", txt, flags=re.M)
main_txt = next((t for t in threads if "ws_main_thread" in t[:200]), threads[1] if len(threads) > 1 else txt)
main_lines = main_txt.splitlines()

def sum_sym(pat):
    total = 0
    in_indent = None
    for l in main_lines:
        m = re.match(r"^(\s+[+!:| ]*)(\d+)\s+(.*)$", l)
        if not m:
            continue
        ind = len(m.group(1))
        if in_indent is not None and ind <= in_indent:
            in_indent = None
        if in_indent is None and re.search(pat, m.group(3)):
            total += int(m.group(2))
            in_indent = ind
    return total

tot_m = re.match(r"^\s+(\d+)\s+Thread_", main_txt)
main_tot = int(tot_m.group(1)) if tot_m else 0
idle_n = sum_sym(r"mach_msg2_trap")
wuc_n = sum_sym(r"waitUntilCompleted")
fin_n = sum_sym(r"MetalContext::finish")
setsurf_n = sum_sym(r"MetalContext::set_surface")
flush_n = sum_sym(r"MetalContext::flush")
amd_n = sum_sym(r"amdMtl_|AMDRadeonX6000")
ioac_n = sum_sym(r"IOAccel|IOConnectCallMethod")
cgx_n = sum_sym(r"CGXUpdateDisplay")
commit_n = sum_sym(r"submitCommandBuffers")

print(f"=== ws_main_thread (tot={main_tot}, idle={idle_n}, active={max(main_tot-idle_n,0)}) ===")
print(f"  set_surface={setsurf_n} | finish={fin_n} | waitUntilCompleted={wuc_n} | flush={flush_n}")
print(f"  CGXUpdateDisplay={cgx_n} | amdMtl/AMD={amd_n} | IOAccel={ioac_n} | commit={commit_n}")

m_top = re.search(r"Sort by top of stack.*?\n(.*?)\n\n", txt, re.S)
print("=== 非空闲栈顶 Top 8 ===")
if m_top:
    skip = ("mach_msg2_trap", "__psynch_cvwait", "kevent", "__workq_kernreturn", "start_wqthread", "semaphore_wait_trap", "poll")
    shown = 0
    for line in m_top.group(1).splitlines():
        if not line.strip() or any(s in line for s in skip):
            continue
        print(" ", line.strip()[:115])
        shown += 1
        if shown >= 8:
            break

m_all = re.search(r"Total number in stack.*?\n(.*?)\n\n", txt, re.S)
print("=== QuartzCore / Metal / AMD 热点 Top 10 ===")
if m_all:
    keys = ("waitUntilCompleted", "MetalContext::", "amdMtl", "AMDRadeonX6000", "IOAccel", "CGXUpdate", "Render", "CoreAnimation", "IOSurface")
    shown = 0
    for line in m_all.group(1).splitlines():
        if any(k in line for k in keys):
            print(" ", line.strip()[:115])
            shown += 1
            if shown >= 10:
                break
print(f"完整样本: {out_path}")
PY
}

case "$ACTION" in
  status) status ;;
  run)    run_probe ;;
  *) echo "用法: bash $SELF status | sudo bash $SELF run"; exit 1 ;;
esac
