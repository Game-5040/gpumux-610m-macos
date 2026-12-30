//
//  AMD610MShim.m: Zero-os.dmgs1-touch Metal plugin shim for AMD Radeon 610M (1002:13C0).
//
//  Loaded ONLY inside WindowServer (enforced per-process by RembrandtGfx A3.20 copyProperty hook),
//  so Safari / com.apple.WebKit.GPU / all other processes load stock AMDRadeonX6000MTLDriver directly.
//
//  Behavior (v1.2):
//    1. Loads Apple's pristine /System/Library/Extensions/AMDRadeonX6000MTLDriver.bundle
//       and transparently returns a real GFX10_MtlDevice instance (zero wrapper overhead).
//    2. Inside WindowServer (unless /Users/Shared/rmb-qcshim.off exists), swizzles
//       -[_MTLCommandBuffer waitUntilCompleted] to bypass QuartzCore's non-Apple-Silicon
//       128-pass synchronous finish() wall (CA::OGL::MetalContext::set_surface -> finish)
//       purely asynchronously (matching Apple Silicon's 0xe38==0x00 flush()).
//    3. Live hot-tunable QuartzCore compositor parameters (zero reboot, zero logout):
//       Reads /Users/Shared/rmb-ca-tune.cfg (checked on mtime change at most every 500 ms)
//       and applies CA_* DebugOption / DebugValue / DebugValueFloat via QuartzCore's exported
//       CASetDebug* APIs, automatically restoring original defaults when keys/file are removed.
//    4. On-demand zero-overhead Metal X-Ray tracer (active ONLY while /tmp/rmb-shim-trace exists):
//       Logs 0.5 s WindowServer GPU/kernel/wait/pass-histogram (size, format, compute) summaries
//       to /tmp/ws-metal-trace.log (auto-truncated on each trace start).
//

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <os/log.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <fcntl.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static void (*gOrigWaitUntilCompleted)(id, SEL) = NULL;
static void (*gOrigWaitUntilScheduled)(id, SEL) = NULL;
static void (*gOrigCommit)(id, SEL) = NULL;
static id (*gOrigRenderEncoder)(id, SEL, id) = NULL;
static id (*gOrigComputeEncoder)(id, SEL) = NULL;

static Class gIOAccelCmdBufClass = Nil;
static _Atomic uintptr_t gFinishRA = 0;
static _Atomic uintptr_t gSetSurfaceRA = 0;
static _Atomic unsigned long long gDowngradedCount = 0;

// Cached flag checks (refreshed at most every 500 ms)
static _Atomic uint64_t gFlagCheckNs = 0;
static _Atomic int gTraceActive = 0;
static _Atomic int gUseWaitSched = 0;

// QuartzCore live debug APIs (resolved lazily once QuartzCore is mapped in WindowServer)
typedef const char *(*FnGetName)(uint32_t);
typedef bool (*FnGetOpt)(uint32_t);
typedef void (*FnSetOpt)(uint32_t, bool);
typedef uint32_t (*FnGetVal)(uint32_t);
typedef void (*FnSetVal)(uint32_t, uint32_t);
typedef float (*FnGetFlt)(uint32_t);
typedef void (*FnSetFlt)(uint32_t, float);

static FnGetName gCAGetOptName = NULL;
static FnGetName gCAGetValName = NULL;
static FnGetOpt gCAGetOpt = NULL;
static FnSetOpt gCASetOpt = NULL;
static FnGetVal gCAGetVal = NULL;
static FnSetVal gCASetVal = NULL;
static FnGetFlt gCAGetFlt = NULL;
static FnSetFlt gCASetFlt = NULL;
static int gCAProbed = 0;

#define MAX_TRACKED_TUNES 32
typedef struct {
    int kind; // 1=opt, 2=uint, 3=float
    uint32_t idx;
    bool origOpt;
    uint32_t origVal;
    float origFlt;
} TrackedTune;

static os_unfair_lock gTuneLock = OS_UNFAIR_LOCK_INIT;
static TrackedTune gTracked[MAX_TRACKED_TUNES];
static int gTrackedCount = 0;
static time_t gLastCfgMtime = -1;
static off_t gLastCfgSize = -1;

static inline uint64_t nowNs(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static void initCADebugAPIsLocked(void) {
    if (gCAProbed) return;
    gCAProbed = 1;
    gCAGetOptName = (FnGetName)dlsym(RTLD_DEFAULT, "CAGetDebugOptionEnvVariableName");
    gCAGetValName = (FnGetName)dlsym(RTLD_DEFAULT, "CAGetDebugValueEnvVariableName");
    gCAGetOpt = (FnGetOpt)dlsym(RTLD_DEFAULT, "CAGetDebugOption");
    gCASetOpt = (FnSetOpt)dlsym(RTLD_DEFAULT, "CASetDebugOption");
    gCAGetVal = (FnGetVal)dlsym(RTLD_DEFAULT, "CAGetDebugValue");
    gCASetVal = (FnSetVal)dlsym(RTLD_DEFAULT, "CASetDebugValue");
    gCAGetFlt = (FnGetFlt)dlsym(RTLD_DEFAULT, "CAGetDebugValueFloat");
    gCASetFlt = (FnSetFlt)dlsym(RTLD_DEFAULT, "CASetDebugValueFloat");
}

static int findCAIndex(FnGetName getter, const char *name, uint32_t limit) {
    if (!getter || !name) return -1;
    for (uint32_t i = 0; i < limit; i++) {
        const char *s = getter(i);
        if (!s) break;
        if (strcmp(s, name) == 0) return (int)i;
    }
    return -1;
}

static void restoreAllTunesLocked(void) {
    for (int i = 0; i < gTrackedCount; i++) {
        const TrackedTune *t = &gTracked[i];
        if (t->kind == 1 && gCASetOpt) gCASetOpt(t->idx, t->origOpt);
        else if (t->kind == 2 && gCASetVal) gCASetVal(t->idx, t->origVal);
        else if (t->kind == 3 && gCASetFlt) gCASetFlt(t->idx, t->origFlt);
    }
    gTrackedCount = 0;
}

static void reloadCATuneLocked(void) {
    struct stat st;
    const char *cfgPath = "/Users/Shared/rmb-ca-tune.cfg";
    if (stat(cfgPath, &st) != 0) {
        if (gLastCfgMtime != -2) {
            initCADebugAPIsLocked();
            if (gTrackedCount > 0) {
                restoreAllTunesLocked();
                os_log(OS_LOG_DEFAULT, "AMD610MShim: rmb-ca-tune.cfg removed, restored all QuartzCore defaults");
            }
            gLastCfgMtime = -2;
            gLastCfgSize = -1;
        }
        return;
    }
    if (st.st_mtime == gLastCfgMtime && st.st_size == gLastCfgSize) {
        return;
    }
    gLastCfgMtime = st.st_mtime;
    gLastCfgSize = st.st_size;

    initCADebugAPIsLocked();
    if (!gCAGetOptName || !gCAGetValName || !gCASetOpt || !gCASetVal || !gCASetFlt) {
        return;
    }
    restoreAllTunesLocked();

    FILE *fp = fopen(cfgPath, "r");
    if (!fp) return;

    char line[256];
    int applied = 0;
    while (fgets(line, sizeof(line), fp) && gTrackedCount < MAX_TRACKED_TUNES) {
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '\0' || *p == '\n' || *p == '#') continue;
        char kindStr[16] = {0}, key[96] = {0}, valStr[64] = {0};
        if (sscanf(p, "%15s %95s %63s", kindStr, key, valStr) != 3) continue;

        if (strcmp(kindStr, "opt") == 0) {
            int idx = findCAIndex(gCAGetOptName, key, 320);
            if (idx >= 0) {
                bool orig = gCAGetOpt ? gCAGetOpt((uint32_t)idx) : false;
                bool want = (atoi(valStr) != 0);
                gTracked[gTrackedCount++] = (TrackedTune){1, (uint32_t)idx, orig, 0, 0.0f};
                gCASetOpt((uint32_t)idx, want);
                applied++;
            }
        } else if (strcmp(kindStr, "uint") == 0) {
            int idx = findCAIndex(gCAGetValName, key, 140);
            if (idx >= 0) {
                uint32_t orig = gCAGetVal ? gCAGetVal((uint32_t)idx) : 0;
                uint32_t want = (uint32_t)strtoul(valStr, NULL, 0);
                gTracked[gTrackedCount++] = (TrackedTune){2, (uint32_t)idx, false, orig, 0.0f};
                gCASetVal((uint32_t)idx, want);
                applied++;
            }
        } else if (strcmp(kindStr, "float") == 0) {
            int idx = findCAIndex(gCAGetValName, key, 140);
            if (idx >= 0) {
                float orig = gCAGetFlt ? gCAGetFlt((uint32_t)idx) : 0.0f;
                float want = strtof(valStr, NULL);
                gTracked[gTrackedCount++] = (TrackedTune){3, (uint32_t)idx, false, 0, orig};
                gCASetFlt((uint32_t)idx, want);
                applied++;
            }
        }
    }
    fclose(fp);
    os_log(OS_LOG_DEFAULT, "AMD610MShim: applied %d QuartzCore live tune(s) from %s", applied, cfgPath);
}

// Locked accumulator for 0.5 s trace summaries
static os_unfair_lock gStatsLock = OS_UNFAIR_LOCK_INIT;
static uint64_t gWindowStartNs = 0;
static uint32_t gCbCommitted = 0;
static uint32_t gCbDone = 0;
static uint32_t gEncoders = 0;
static uint32_t gCompEncoders = 0;
static uint32_t gEncS = 0, gEncM = 0, gEncL = 0;
static uint32_t gEncFp16 = 0, gEncR8 = 0, gEncClr = 0;
static uint32_t gWucByp = 0;
static uint32_t gWucOth = 0;
static uint32_t gWusCnt = 0;
static double gKDurSum = 0, gKDurMax = 0;
static double gGWaitSum = 0, gGWaitMax = 0;
static double gGDurSum = 0, gGDurMax = 0;
static double gTotSum = 0, gTotMax = 0;
static double gWucOthMs = 0, gWusMs = 0;
static uintptr_t gLastWucRA = 0, gLastWusRA = 0;
static char gLastWucSym[64] = "-";
static char gLastWusSym[64] = "-";

static void resetTraceStatsLocked(uint64_t now) {
    gWindowStartNs = now;
    gCbCommitted = gCbDone = gEncoders = gCompEncoders = 0;
    gEncS = gEncM = gEncL = gEncFp16 = gEncR8 = gEncClr = 0;
    gWucByp = gWucOth = gWusCnt = 0;
    gKDurSum = gKDurMax = gGWaitSum = gGWaitMax = 0;
    gGDurSum = gGDurMax = gTotSum = gTotMax = 0;
    gWucOthMs = gWusMs = 0;
}

static inline int traceEnabledFast(void) {
    const uint64_t now = nowNs();
    uint64_t prev = atomic_load_explicit(&gFlagCheckNs, memory_order_relaxed);
    if (__builtin_expect(now - prev > 500000000ULL, 0)) {
        if (atomic_compare_exchange_strong_explicit(
                &gFlagCheckNs, &prev, now,
                memory_order_relaxed, memory_order_relaxed)) {
            int tr = (access("/tmp/rmb-shim-trace", F_OK) == 0) ? 1 : 0;
            int oldTr = atomic_exchange_explicit(&gTraceActive, tr, memory_order_relaxed);
            if (tr && !oldTr) {
                // Fresh trace session: truncate log and reset window cleanly
                int fd = open("/tmp/ws-metal-trace.log", O_WRONLY | O_CREAT | O_TRUNC, 0644);
                if (fd >= 0) close(fd);
                os_unfair_lock_lock(&gStatsLock);
                resetTraceStatsLocked(now);
                os_unfair_lock_unlock(&gStatsLock);
            }
            int ws = (access("/Users/Shared/rmb-qcshim-waitsched", F_OK) == 0) ? 1 : 0;
            atomic_store_explicit(&gUseWaitSched, ws, memory_order_relaxed);

            if (os_unfair_lock_trylock(&gTuneLock)) {
                reloadCATuneLocked();
                os_unfair_lock_unlock(&gTuneLock);
            }
        }
    }
    return atomic_load_explicit(&gTraceActive, memory_order_relaxed);
}

static void resolveShortSym(uintptr_t ra, uintptr_t *cacheRA, char out[64]) {
    if (!ra || ra == *cacheRA) return;
    *cacheRA = ra;
    Dl_info di;
    if (dladdr((void *)ra, &di) && di.dli_sname) {
        const char *s = di.dli_sname;
        if (strncmp(s, "_ZN2CA3OGL", 10) == 0) s += 10;
        else if (strncmp(s, "_ZN", 3) == 0) s += 3;
        snprintf(out, 64, "%.60s", s);
    } else {
        snprintf(out, 64, "0x%lx", (unsigned long)ra);
    }
}

static void maybeFlushTraceLocked(uint64_t now) {
    if (gWindowStartNs == 0) {
        gWindowStartNs = now;
        return;
    }
    const uint64_t elapsedNs = now - gWindowStartNs;
    if (elapsedNs < 500000000ULL) return;

    const double dtSec = (double)elapsedNs / 1e9;
    const double nDone = gCbDone ? (double)gCbDone : 1.0;
    const double nCom = gCbCommitted ? (double)gCbCommitted : 1.0;
    char line[480];
    int len = snprintf(
        line, sizeof(line),
        "dt=%.2fs cb=%u(%.0f/s) enc=%u(%.1f/cb S:%u M:%u L:%u fp16:%u r8:%u clr:%u) cmp=%u | "
        "k=%.2f/%.2f gw=%.2f/%.2f g=%.2f/%.2f tot=%.2f/%.2f ms | "
        "wuc(byp=%u oth=%u/%.1fms:%s) wus=%u/%.1fms:%s\n",
        dtSec, gCbCommitted, (double)gCbCommitted / dtSec,
        gEncoders, (double)gEncoders / nCom,
        gEncS, gEncM, gEncL, gEncFp16, gEncR8, gEncClr, gCompEncoders,
        gKDurSum / nDone, gKDurMax,
        gGWaitSum / nDone, gGWaitMax,
        gGDurSum / nDone, gGDurMax,
        gTotSum / nDone, gTotMax,
        gWucByp, gWucOth, gWucOthMs, gLastWucSym,
        gWusCnt, gWusMs, gLastWusSym);

    resetTraceStatsLocked(now);

    if (len > 0) {
        int fd = open("/tmp/ws-metal-trace.log", O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd >= 0) {
            (void)write(fd, line, (size_t)len);
            close(fd);
        }
    }
}

static void shimCommit(id self, SEL _cmd) {
    if (__builtin_expect(!traceEnabledFast(), 1)) {
        gOrigCommit(self, _cmd);
        return;
    }
    if (gIOAccelCmdBufClass && [self isKindOfClass:gIOAccelCmdBufClass]) {
        os_unfair_lock_lock(&gStatsLock);
        gCbCommitted++;
        maybeFlushTraceLocked(nowNs());
        os_unfair_lock_unlock(&gStatsLock);

        [(id<MTLCommandBuffer>)self addCompletedHandler:^(id<MTLCommandBuffer> cb) {
            const double ks = cb.kernelStartTime;
            const double ke = cb.kernelEndTime;
            const double gs = cb.GPUStartTime;
            const double ge = cb.GPUEndTime;
            const double kDur = (ke > ks) ? (ke - ks) * 1000.0 : 0.0;
            const double gWait = (gs > ke && ke > 0) ? (gs - ke) * 1000.0 : 0.0;
            const double gDur = (ge > gs) ? (ge - gs) * 1000.0 : 0.0;
            const double tot = (ge > ks && ks > 0) ? (ge - ks) * 1000.0 : gDur;
            os_unfair_lock_lock(&gStatsLock);
            gCbDone++;
            gKDurSum += kDur;   if (kDur > gKDurMax) gKDurMax = kDur;
            gGWaitSum += gWait; if (gWait > gGWaitMax) gGWaitMax = gWait;
            gGDurSum += gDur;   if (gDur > gGDurMax) gGDurMax = gDur;
            gTotSum += tot;     if (tot > gTotMax) gTotMax = tot;
            maybeFlushTraceLocked(nowNs());
            os_unfair_lock_unlock(&gStatsLock);
        }];
    }
    gOrigCommit(self, _cmd);
}

static id shimRenderEncoder(id self, SEL _cmd, id descObj) {
    if (__builtin_expect(traceEnabledFast(), 0)) {
        MTLRenderPassDescriptor *desc = (MTLRenderPassDescriptor *)descObj;
        MTLRenderPassColorAttachmentDescriptor *att0 = desc.colorAttachments[0];
        id<MTLTexture> tex = att0 ? att0.texture : nil;
        NSUInteger maxDim = tex ? (tex.width > tex.height ? tex.width : tex.height) : 0;
        MTLPixelFormat fmt = tex ? tex.pixelFormat : MTLPixelFormatInvalid;
        BOOL isClr = (att0 && att0.loadAction == MTLLoadActionClear);
        BOOL isFp16 = (fmt == MTLPixelFormatRGBA16Float || fmt == MTLPixelFormatRG16Float || fmt == MTLPixelFormatR16Float);
        BOOL isR8 = (fmt == MTLPixelFormatR8Unorm || fmt == MTLPixelFormatA8Unorm || fmt == MTLPixelFormatRG8Unorm);

        os_unfair_lock_lock(&gStatsLock);
        gEncoders++;
        if (maxDim <= 512) gEncS++;
        else if (maxDim <= 1440) gEncM++;
        else gEncL++;
        if (isFp16) gEncFp16++;
        if (isR8) gEncR8++;
        if (isClr) gEncClr++;
        os_unfair_lock_unlock(&gStatsLock);
    }
    return gOrigRenderEncoder(self, _cmd, descObj);
}

static id shimComputeEncoder(id self, SEL _cmd) {
    if (__builtin_expect(traceEnabledFast(), 0)) {
        os_unfair_lock_lock(&gStatsLock);
        gCompEncoders++;
        os_unfair_lock_unlock(&gStatsLock);
    }
    return gOrigComputeEncoder(self, _cmd);
}

static void shimWaitUntilScheduled(id self, SEL _cmd) {
    if (__builtin_expect(!traceEnabledFast(), 1)) {
        gOrigWaitUntilScheduled(self, _cmd);
        return;
    }
    void *bt[3];
    int n = backtrace(bt, 3);
    uintptr_t ra = (n >= 2) ? (uintptr_t)bt[1] : 0;
    const uint64_t t0 = nowNs();
    gOrigWaitUntilScheduled(self, _cmd);
    const double ms = (double)(nowNs() - t0) / 1e6;
    os_unfair_lock_lock(&gStatsLock);
    gWusCnt++;
    gWusMs += ms;
    resolveShortSym(ra, &gLastWusRA, gLastWusSym);
    maybeFlushTraceLocked(nowNs());
    os_unfair_lock_unlock(&gStatsLock);
}

static void shimWaitUntilCompleted(id self, SEL _cmd) {
    if (gIOAccelCmdBufClass && [self isKindOfClass:gIOAccelCmdBufClass]) {
        void *bt[4];
        const int n = backtrace(bt, 4);
        if (n >= 3) {
            const uintptr_t r1 = (uintptr_t)bt[1];
            const uintptr_t r2 = (uintptr_t)bt[2];
            int hit = (r1 != 0 &&
                       r1 == atomic_load_explicit(&gFinishRA, memory_order_relaxed) &&
                       r2 == atomic_load_explicit(&gSetSurfaceRA, memory_order_relaxed));
            if (!hit) {
                Dl_info i1, i2;
                if (dladdr(bt[1], &i1) && i1.dli_sname && strstr(i1.dli_sname, "MetalContext6finish") &&
                    dladdr(bt[2], &i2) && i2.dli_sname && strstr(i2.dli_sname, "MetalContext11set_surface")) {
                    atomic_store_explicit(&gFinishRA, r1, memory_order_relaxed);
                    atomic_store_explicit(&gSetSurfaceRA, r2, memory_order_relaxed);
                    hit = 1;
                }
            }
            if (hit) {
                const unsigned long long k =
                    atomic_fetch_add_explicit(&gDowngradedCount, 1, memory_order_relaxed) + 1;
                const int doWaitSched = atomic_load_explicit(&gUseWaitSched, memory_order_relaxed);
                if (k == 1 || (k & 0xFFFULL) == 0) {
                    os_log(OS_LOG_DEFAULT,
                           "AMD610MShim: ws-async bypassed set_surface->finish (%s, #%llu)",
                           doWaitSched ? "waitUntilScheduled" : "pure-async", k);
                }
                if (__builtin_expect(traceEnabledFast(), 0)) {
                    os_unfair_lock_lock(&gStatsLock);
                    gWucByp++;
                    os_unfair_lock_unlock(&gStatsLock);
                }
                if (doWaitSched && gOrigWaitUntilScheduled) {
                    gOrigWaitUntilScheduled(self, @selector(waitUntilScheduled));
                }
                return;
            }
        }
    }
    if (gOrigWaitUntilCompleted) {
        if (__builtin_expect(traceEnabledFast(), 0)) {
            void *bt[3];
            int n = backtrace(bt, 3);
            uintptr_t ra = (n >= 2) ? (uintptr_t)bt[1] : 0;
            const uint64_t t0 = nowNs();
            gOrigWaitUntilCompleted(self, _cmd);
            const double ms = (double)(nowNs() - t0) / 1e6;
            os_unfair_lock_lock(&gStatsLock);
            gWucOth++;
            gWucOthMs += ms;
            resolveShortSym(ra, &gLastWucRA, gLastWucSym);
            maybeFlushTraceLocked(nowNs());
            os_unfair_lock_unlock(&gStatsLock);
            return;
        }
        gOrigWaitUntilCompleted(self, _cmd);
    }
}

static void installWindowServerAsyncHookIfNeeded(void) {
    const char *prog = getprogname();
    if (!prog || strcmp(prog, "WindowServer") != 0) {
        return;
    }
    if (access("/Users/Shared/rmb-qcshim.off", F_OK) == 0) {
        os_log(OS_LOG_DEFAULT, "AMD610MShim: disabled in WindowServer by /Users/Shared/rmb-qcshim.off");
        return;
    }
    Class baseCmdBuf = objc_getClass("_MTLCommandBuffer");
    gIOAccelCmdBufClass = objc_getClass("MTLIOAccelCommandBuffer");
    if (!baseCmdBuf || !gIOAccelCmdBufClass) {
        os_log(OS_LOG_DEFAULT, "AMD610MShim: missing _MTLCommandBuffer or MTLIOAccelCommandBuffer");
        return;
    }

    Method mWuc = class_getInstanceMethod(baseCmdBuf, @selector(waitUntilCompleted));
    if (mWuc && method_getImplementation(mWuc) != (IMP)shimWaitUntilCompleted) {
        gOrigWaitUntilCompleted = (void (*)(id, SEL))method_getImplementation(mWuc);
        method_setImplementation(mWuc, (IMP)shimWaitUntilCompleted);
    }
    Method mWus = class_getInstanceMethod(baseCmdBuf, @selector(waitUntilScheduled));
    if (mWus && method_getImplementation(mWus) != (IMP)shimWaitUntilScheduled) {
        gOrigWaitUntilScheduled = (void (*)(id, SEL))method_getImplementation(mWus);
        method_setImplementation(mWus, (IMP)shimWaitUntilScheduled);
    }
    Class gfx10CmdBuf = objc_getClass("GFX10_MtlCmdBuffer");
    Method mCom = class_getInstanceMethod(gfx10CmdBuf ?: baseCmdBuf, @selector(commit));
    if (mCom && method_getImplementation(mCom) != (IMP)shimCommit) {
        gOrigCommit = (void (*)(id, SEL))method_getImplementation(mCom);
        method_setImplementation(mCom, (IMP)shimCommit);
    }
    Method mEnc = class_getInstanceMethod(gfx10CmdBuf ?: baseCmdBuf, @selector(renderCommandEncoderWithDescriptor:));
    if (mEnc && method_getImplementation(mEnc) != (IMP)shimRenderEncoder) {
        gOrigRenderEncoder = (id (*)(id, SEL, id))method_getImplementation(mEnc);
        method_setImplementation(mEnc, (IMP)shimRenderEncoder);
    }
    Method mCmp = class_getInstanceMethod(gfx10CmdBuf ?: baseCmdBuf, @selector(computeCommandEncoder));
    if (mCmp && method_getImplementation(mCmp) != (IMP)shimComputeEncoder) {
        gOrigComputeEncoder = (id (*)(id, SEL))method_getImplementation(mCmp);
        method_setImplementation(mCmp, (IMP)shimComputeEncoder);
    }
    os_log(OS_LOG_DEFAULT,
           "AMD610MShim: v1.2 WindowServer pure-async + live CA tuner + pass-histogram tracer active");
}

static Class loadRealAMDDeviceClass(void) {
    static Class sRealClass = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSBundle *realBundle =
            [NSBundle bundleWithPath:@"/System/Library/Extensions/AMDRadeonX6000MTLDriver.bundle"];
        if (realBundle && [realBundle load]) {
            sRealClass = [realBundle principalClass];
        }
        if (!sRealClass) {
            dlopen("/System/Library/Extensions/AMDRadeonX6000MTLDriver.bundle/Contents/MacOS/AMDRadeonX6000MTLDriver",
                   RTLD_NOW | RTLD_GLOBAL);
            sRealClass = objc_getClass("GFX10_MtlDevice");
        }
        if (sRealClass) {
            installWindowServerAsyncHookIfNeeded();
        } else {
            os_log(OS_LOG_DEFAULT, "AMD610MShim: ERROR failed to load real GFX10_MtlDevice");
        }
    });
    return sRealClass;
}

@interface MTLIOAccelDevice : NSObject
- (instancetype)initWithAcceleratorPort:(unsigned int)port;
@end

@interface AMD610MShimDevice : MTLIOAccelDevice
@end

@implementation AMD610MShimDevice

+ (void)initialize {
    if (self == [AMD610MShimDevice class]) {
        (void)loadRealAMDDeviceClass();
    }
}

+ (instancetype)allocWithZone:(struct _NSZone *)zone {
    Class realCls = loadRealAMDDeviceClass();
    if (realCls) {
        return [realCls allocWithZone:zone];
    }
    return [super allocWithZone:zone];
}

- (instancetype)initWithAcceleratorPort:(unsigned int)port {
    Class realCls = loadRealAMDDeviceClass();
    if (!realCls) {
        return nil;
    }
    id realDev = ((id (*)(id, SEL, unsigned int))objc_msgSend)(
        [realCls alloc], @selector(initWithAcceleratorPort:), port);
    return realDev;
}

@end
