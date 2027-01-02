//
//  vramprof.cpp: AMD 610M VRAM residency profiler + Phase A2 runtime-tunable 6 GB GART spill engine.
//
//  Phase A1 (read-only telemetry):
//    Hooks AMDRadeonX6000_AMDAccelVidMemory::{allocPhysical,deallocPhysical} and
//    AMDRadeonX6000_AMDAccelResource::fallback, publishing live breakdown via `sysctl debug.rmb_vram_prof`.
//
//  Phase A2 (GART/SysMem spill, default OFF at boot for 0 boot risk):
//    Hooks AMDRadeonX6000_AMDAccelResource::allocMemory(IOAccelShared2*). Verified on macOS 26.7.3 (25G342):
//      - Runs under IOGraphicsAccelerator2 lock, strictly AFTER initialize() (so res+0x0e bit 0
//        `canFallbackToSysMem` is finalized: IOSurface::isDisplayable() & args->flags&0x80 already
//        cleared bit 0 on all pinned/scanout framebuffers).
//      - Calls Apple's own AMDRadeonX6000_AMDAccelResource::fallback(res) on fresh unmapped
//        `canFallback=1` resources (0x40 stdTex / 0xC0 IOSurf), relocating res->0x88 directly to
//        AMDRadeonX6000_AMDAccelSysMemory in the 6 GB GART pool BEFORE allocPhysical/eviction ever runs,
//        with zero os_log FAULT spam and keeping 512 MB VRAM reserved for pinned scanout buffers.
//
//  Controls (runtime writable via sysctl, or boot-arg `rmbgttspill=0..7`):
//    debug.rmb_gtt_spill:
//      0 = OFF (default at boot unless rmbgttspill=<N> is set)
//      1 = spill 0x40_fb1 (stdTex) when liveVRAM >= thresh_mb
//      2 = spill 0x40_fb1 + 0xC0_fb1 (stdTex + non-displayable IOSurf) when liveVRAM >= thresh_mb
//      3 = spill all 0x40_fb1 unconditionally + 0xC0_fb1 when liveVRAM >= thresh_mb
//      4 = spill all 0x40_fb1 + all 0xC0_fb1 unconditionally (pure WDDM-style GTT; 512 MB VRAM for scanout)
//      5 = spill all 0xC0_fb1 unconditionally (prevents lazy Stage Manager VRAM blowout) + 0x40_fb1 @ thresh_mb
//      6 = A3.16 safe large-window C0: spill 0xC0_fb1 >= c0_min_mb (excluding icon/Dock/capture procs)
//          unconditionally + 0x40_fb1 >= min_kb @ thresh_mb (keeps all <8MB icons in VRAM, zero icon mix-up)
//      7 = A3.16 conservative large-window C0: same filter as mode 6, only when liveVRAM >= thresh_mb
//    debug.rmb_gtt_thresh_mb: live VRAM watermark in MB (default 160, range 0..448)
//    debug.rmb_gtt_min_kb:    minimum 0x40 resource size in KB to spill (default 64)
//    debug.rmb_gtt_c0_min_mb: minimum 0xC0 resource size in MB for modes 6/7 (default 8, range 0..128)
//
//  Opt-out: `-rmbnovramprof`.
//  Optional zero-os.dmgs1 128-pass Metal shim: `rmbqcshim=1` (opt-out `-rmbnoqcshim`).
//

#include "rmb.hpp"
#include <IOKit/IOLib.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IOService.h>
#include <libkern/sysctl.h>
#include <sys/sysctl.h>
#include <sys/proc.h>
#include <string.h>

extern "C" boolean_t PE_parse_boot_argn(const char *arg_string, void *arg_ptr, int max_arg);

namespace {

enum Bucket : uint8_t {
	B_40_FB1 = 0,   // stdTexture (0x40), canFallback=1
	B_40_FB0,       // stdTexture (0x40), canFallback=0
	B_82_FB1,       // IOSurfaceRef (0x82), canFallback=1
	B_82_FB0,       // IOSurfaceRef (0x82), canFallback=0
	B_C0_FB1,       // IOSurface (0xC0), canFallback=1
	B_C0_FB0,       // IOSurface (0xC0), canFallback=0
	B_80_FB1,       // Surface/FB (0x80), canFallback=1
	B_80_FB0,       // Surface/FB (0x80), canFallback=0
	B_OTH_FB1,      // other resType, canFallback=1
	B_OTH_FB0,      // other resType, canFallback=0
	B_NORES,        // fResource == nullptr (kernel / DisplayPipe FB)
	B_COUNT
};

const char *const BucketName[B_COUNT] {
	"0x40_fb1(stdTex)", "0x40_fb0(stdTex)",
	"0x82_fb1(IOSRef)", "0x82_fb0(IOSRef)",
	"0xC0_fb1(IOSurf)", "0xC0_fb0(IOSurf)",
	"0x80_fb1(SurfFB)", "0x80_fb0(SurfFB)",
	"oth_fb1 ",         "oth_fb0 ",
	"nores(kern/FB)  ",
};

struct BucketStat {
	uint64_t liveBytes;
	uint64_t peakBytes;
	uint64_t cumBytes;
	uint32_t liveCnt;
	uint32_t cumCnt;
};

constexpr size_t HashSize = 4096;
constexpr size_t HashMask = HashSize - 1;
constexpr uintptr_t Tombstone = 1;

struct TrackEntry {
	uintptr_t ptr;
	uint64_t size;
	uint8_t bucket;
	uint8_t szBin;
};

IOSimpleLock *gLock;
IOLock *gSysctlLock;
TrackEntry gTab[HashSize];
uint32_t gTabUsed, gTabOverflow, gMissDealloc;
BucketStat gStats[B_COUNT];
uint64_t gLiveTotal, gPeakTotal;
uint64_t gSzLiveBytes[3];
uint32_t gSzLiveCnt[3];
uint64_t gAllocFailCnt, gAllocFailBytes;
uint64_t gFallbackCalls, gFallbackOk, gFallbackBytes;
uint32_t gOtherTypes[8];
uint32_t gOtherTypeCnt;

// Phase A2/A3.2/A3.16 GTT spill controls & telemetry
int gGttSpillMode = 0;      // 0=off, 1..5=legacy, 6=large-C0(>=c0_min_mb,non-icon)+0x40@thresh, 7=both@thresh
int gGttThreshMb = 160;     // live VRAM watermark (MB)
int gGttMinKb = 64;         // minimum 0x40 resource size (KB) to spill
int gGttC0MinMb = 8;        // minimum 0xC0 resource size (MB) for safe modes 6/7 (keeps all icons in VRAM)
bool gQcShimWanted = false; // enabled by boot-arg `rmbqcshim=1` (opt-out `-rmbnoqcshim`)
bool gQcShimApplied = false;
uint32_t gQcShimWsHits = 0;
bool gVramProfReady = false;
uint64_t gAllocMemSeen40, gAllocMemSeenC0;
uint64_t gSpillOk40, gSpillBytes40, gSpillOkC0, gSpillBytesC0, gSpillFail;
uint64_t gSkipC0Flag, gSkipC0Map, gSkipC0Vid, gSkipC0Sz, gSkipC0Proc;

inline bool isIconOrCaptureProc() {
	char name[32] {};
	proc_selfname(name, sizeof(name));
	if (!name[0])
		return false;
	return !strncmp(name, "iconservices", 12) ||
	       !strcmp(name, "Dock") ||
	       !strncmp(name, "Spotlight", 9) ||
	       !strncmp(name, "screencapture", 13) ||
	       !strncmp(name, "CoreServicesUIAg", 16) ||
	       !strncmp(name, "QuickLook", 9) ||
	       !strncmp(name, "QLThumbnail", 11);
}

// Phase A3 Metal working-set budget reporting (`rmbworkingset=<MB>`, default 0 = stock 512 MB).
// Updates ONLY IOAccelConfig+0x20 (accel+0xca8) and totalTextureMemory() used by IOAccelDevice2::get_config;
// never touches AMDHWMemory's real 512 MB VRAM allocator or vtrim's IORegistry VRAM,totalMB.
int gWorkingSetMb = 0;      // 0 = stock (512 MB), 512..8192 = reported working set in MB
uint8_t *gAmdAccelObj;
uint64_t gOrigConfigVram;
mach_vm_address_t orgPopulateAccelConfig, orgTotalTextureMemory, orgSetDriverBundleNames;
mach_vm_address_t orgCopyPropertyCStr, orgCopyPropertySym;

int sysctlWorkingSet SYSCTL_HANDLER_ARGS {
	int val = __atomic_load_n(&gWorkingSetMb, __ATOMIC_RELAXED);
	int err = sysctl_handle_int(oidp, &val, 0, req);
	if (err || !req->newptr)
		return err;
	if (val < 0) val = 0;
	if (val > 0 && val < 512) val = 512;
	if (val > 8192) val = 8192;
	__atomic_store_n(&gWorkingSetMb, val, __ATOMIC_RELAXED);
	if (gAmdAccelObj && gOrigConfigVram) {
		uint64_t bytes = val > 0 ? static_cast<uint64_t>(val) * 1024ULL * 1024ULL : gOrigConfigVram;
		*reinterpret_cast<uint64_t *>(gAmdAccelObj + 0xca8) = bytes;
		LOG("workingset: live accel+0xca8 updated -> %llu MB", bytes / (1024ULL * 1024ULL));
	}
	return 0;
}

SYSCTL_INT(_debug, OID_AUTO, rmb_gtt_spill, CTLFLAG_RW | CTLFLAG_KERN, &gGttSpillMode, 0,
           "RembrandtGfx 6GB GART spill mode: 0=off, 1=0x40@thresh, 2..5=legacy, 6=large-C0+0x40@thresh, 7=large-C0@thresh");
SYSCTL_INT(_debug, OID_AUTO, rmb_gtt_thresh_mb, CTLFLAG_RW | CTLFLAG_KERN, &gGttThreshMb, 0,
           "RembrandtGfx GTT spill live VRAM threshold in MB (default 160)");
SYSCTL_INT(_debug, OID_AUTO, rmb_spill_min_kb, CTLFLAG_RW | CTLFLAG_KERN, &gGttMinKb, 0,
           "RembrandtGfx legacy fallback spill minimum 0x40 resource size in KB (default 64)");
SYSCTL_INT(_debug, OID_AUTO, rmb_gtt_c0_min_mb, CTLFLAG_RW | CTLFLAG_KERN, &gGttC0MinMb, 0,
           "RembrandtGfx GTT spill minimum 0xC0 resource size in MB for modes 6/7 (default 8)");
SYSCTL_PROC(_debug, OID_AUTO, rmb_workingset_mb, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_KERN,
            nullptr, 0, sysctlWorkingSet, "I", "RembrandtGfx Metal working-set budget in MB (0=stock 512, 512..8192)");

mach_vm_address_t orgAllocPhysical, orgDeallocPhysical, orgFallback, orgAccelResAllocMemory;

inline uint32_t hashPtr(uintptr_t p) {
	uint64_t x = static_cast<uint64_t>(p) >> 4;
	x ^= x >> 33;
	x *= 0xff51afd7ed558ccdULL;
	x ^= x >> 33;
	return static_cast<uint32_t>(x) & HashMask;
}

inline uint8_t sizeBin(uint64_t sz) {
	if (sz < 1024ULL * 1024ULL) return 0;
	if (sz < 8ULL * 1024ULL * 1024ULL) return 1;
	return 2;
}

inline uint64_t vidMemLen(void *vid) {
	auto vt = *reinterpret_cast<const uintptr_t *const *>(vid);
	if (!vt)
		return 0;
	auto fn = reinterpret_cast<uint64_t (*)(const void *)>(vt[0x120 / 8]);
	return fn ? fn(vid) : 0;
}

inline uint8_t classifyVid(void *vid, uint32_t &rawTag) {
	auto res = *reinterpret_cast<const uint8_t *const *>(reinterpret_cast<const uint8_t *>(vid) + 0x38);
	if (!res) {
		rawTag = 0xFFFF;
		return B_NORES;
	}
	uint8_t flagsE = res[0x0e];
	uint8_t type = res[0x14];
	bool fb = (flagsE & 0x1) != 0;
	rawTag = (fb ? 0x100u : 0u) | type;
	switch (type) {
	case 0x40: return fb ? B_40_FB1 : B_40_FB0;
	case 0x82: return fb ? B_82_FB1 : B_82_FB0;
	case 0xC0: return fb ? B_C0_FB1 : B_C0_FB0;
	case 0x80: return fb ? B_80_FB1 : B_80_FB0;
	default:   return fb ? B_OTH_FB1 : B_OTH_FB0;
	}
}

void noteOtherType(uint32_t tag) {
	for (uint32_t i = 0; i < gOtherTypeCnt; i++)
		if (gOtherTypes[i] == tag)
			return;
	if (gOtherTypeCnt < 8)
		gOtherTypes[gOtherTypeCnt++] = tag;
}

void trackAddLocked(uintptr_t ptr, uint64_t sz, uint8_t bucket, uint32_t rawTag) {
	if (bucket == B_OTH_FB1 || bucket == B_OTH_FB0)
		noteOtherType(rawTag);
	uint8_t sb = sizeBin(sz);
	auto &st = gStats[bucket];
	st.cumCnt++;
	st.cumBytes += sz;

	uint32_t h = hashPtr(ptr);
	int firstTomb = -1;
	for (size_t step = 0; step < HashSize; step++) {
		size_t idx = (h + step) & HashMask;
		uintptr_t cur = gTab[idx].ptr;
		if (cur == ptr) {
			auto &e = gTab[idx];
			auto &oldSt = gStats[e.bucket];
			oldSt.liveBytes = oldSt.liveBytes >= e.size ? oldSt.liveBytes - e.size : 0;
			if (oldSt.liveCnt) oldSt.liveCnt--;
			gLiveTotal = gLiveTotal >= e.size ? gLiveTotal - e.size : 0;
			gSzLiveBytes[e.szBin] = gSzLiveBytes[e.szBin] >= e.size ? gSzLiveBytes[e.szBin] - e.size : 0;
			if (gSzLiveCnt[e.szBin]) gSzLiveCnt[e.szBin]--;
			e.size = sz;
			e.bucket = bucket;
			e.szBin = sb;
			goto account_live;
		}
		if (cur == Tombstone && firstTomb < 0)
			firstTomb = static_cast<int>(idx);
		if (cur == 0) {
			size_t dst = firstTomb >= 0 ? static_cast<size_t>(firstTomb) : idx;
			gTab[dst] = {ptr, sz, bucket, sb};
			gTabUsed++;
			goto account_live;
		}
	}
	if (firstTomb >= 0) {
		gTab[firstTomb] = {ptr, sz, bucket, sb};
		gTabUsed++;
		goto account_live;
	}
	gTabOverflow++;
	return;

account_live:
	st.liveCnt++;
	st.liveBytes += sz;
	if (st.liveBytes > st.peakBytes)
		st.peakBytes = st.liveBytes;
	gLiveTotal += sz;
	if (gLiveTotal > gPeakTotal)
		gPeakTotal = gLiveTotal;
	gSzLiveCnt[sb]++;
	gSzLiveBytes[sb] += sz;
}

void trackDelLocked(uintptr_t ptr) {
	uint32_t h = hashPtr(ptr);
	for (size_t step = 0; step < HashSize; step++) {
		size_t idx = (h + step) & HashMask;
		uintptr_t cur = gTab[idx].ptr;
		if (cur == 0)
			break;
		if (cur == ptr) {
			auto &e = gTab[idx];
			auto &st = gStats[e.bucket];
			st.liveBytes = st.liveBytes >= e.size ? st.liveBytes - e.size : 0;
			if (st.liveCnt) st.liveCnt--;
			gLiveTotal = gLiveTotal >= e.size ? gLiveTotal - e.size : 0;
			gSzLiveBytes[e.szBin] = gSzLiveBytes[e.szBin] >= e.size ? gSzLiveBytes[e.szBin] - e.size : 0;
			if (gSzLiveCnt[e.szBin]) gSzLiveCnt[e.szBin]--;
			e.ptr = Tombstone;
			if (gTabUsed) gTabUsed--;
			return;
		}
	}
	gMissDealloc++;
}

bool wrapAllocPhysical(void *self) {
	bool ok = reinterpret_cast<bool (*)(void *)>(orgAllocPhysical)(self);
	uint64_t sz = vidMemLen(self);
	if (ok) {
		uint32_t rawTag = 0;
		uint8_t b = classifyVid(self, rawTag);
		IOSimpleLockLock(gLock);
		trackAddLocked(reinterpret_cast<uintptr_t>(self), sz, b, rawTag);
		IOSimpleLockUnlock(gLock);
	} else {
		__atomic_add_fetch(&gAllocFailCnt, 1, __ATOMIC_RELAXED);
		__atomic_add_fetch(&gAllocFailBytes, sz, __ATOMIC_RELAXED);
	}
	return ok;
}

void wrapDeallocPhysical(void *self) {
	IOSimpleLockLock(gLock);
	trackDelLocked(reinterpret_cast<uintptr_t>(self));
	IOSimpleLockUnlock(gLock);
	reinterpret_cast<void (*)(void *)>(orgDeallocPhysical)(self);
}

bool wrapFallback(void *res) {
	uint64_t sz = res ? *reinterpret_cast<const uint64_t *>(reinterpret_cast<const uint8_t *>(res) + 0xc8) : 0;
	__atomic_add_fetch(&gFallbackCalls, 1, __ATOMIC_RELAXED);
	bool ok = reinterpret_cast<bool (*)(void *)>(orgFallback)(res);
	if (ok) {
		__atomic_add_fetch(&gFallbackOk, 1, __ATOMIC_RELAXED);
		__atomic_add_fetch(&gFallbackBytes, sz, __ATOMIC_RELAXED);
	}
	return ok;
}

bool wrapAccelResAllocMemory(void *res, void *shared) {
	bool ok = reinterpret_cast<bool (*)(void *, void *)>(orgAccelResAllocMemory)(res, shared);
	if (!ok || !res || !gHwAllocationsEnabled || !orgFallback)
		return ok;

	auto r = reinterpret_cast<const uint8_t *>(res);
	uint8_t type = r[0x14];
	uint8_t flagsE = r[0x0e];
	uint8_t flagsF = r[0x0f];
	bool canFb = (flagsE & 0x1) != 0;
	if (canFb) {
		if (type == 0x40)
			__atomic_add_fetch(&gAllocMemSeen40, 1, __ATOMIC_RELAXED);
		else if (type == 0xC0)
			__atomic_add_fetch(&gAllocMemSeenC0, 1, __ATOMIC_RELAXED);
	}

	int mode = __atomic_load_n(&gGttSpillMode, __ATOMIC_RELAXED);
	if (mode <= 0 || !canFb)
		return ok;
	if (type != 0x40 && type != 0xC0)
		return ok;
	if (flagsF & 0x2) {
		if (type == 0xC0) __atomic_add_fetch(&gSkipC0Flag, 1, __ATOMIC_RELAXED);
		return ok;
	}

	// Must have freshly allocated unmapped IOAccelVidMemory in res+0x88 (flags+0xc & 0x4)
	auto map = *reinterpret_cast<const void *const *>(r + 0x40);
	auto vid = *reinterpret_cast<const uint8_t *const *>(r + 0x88);
	if (map != nullptr) {
		if (type == 0xC0) __atomic_add_fetch(&gSkipC0Map, 1, __ATOMIC_RELAXED);
		return ok;
	}
	if (!vid || !(vid[0x0c] & 0x4)) {
		if (type == 0xC0) __atomic_add_fetch(&gSkipC0Vid, 1, __ATOMIC_RELAXED);
		return ok;
	}

	uint64_t sz = *reinterpret_cast<const uint64_t *>(r + 0xc8);
	if (sz > 512ULL * 1024 * 1024) {
		if (type == 0xC0) __atomic_add_fetch(&gSkipC0Sz, 1, __ATOMIC_RELAXED);
		return ok;
	}
	if (type == 0x40) {
		int minKb = __atomic_load_n(&gGttMinKb, __ATOMIC_RELAXED);
		if (minKb < 0) minKb = 0;
		if (sz < static_cast<uint64_t>(minKb) * 1024ULL)
			return ok;
	} else {
		// type == 0xC0
		if (mode == 6 || mode == 7) {
			int c0MinMb = __atomic_load_n(&gGttC0MinMb, __ATOMIC_RELAXED);
			if (c0MinMb < 0) c0MinMb = 0;
			if (c0MinMb > 128) c0MinMb = 128;
			if (sz < static_cast<uint64_t>(c0MinMb) * 1024ULL * 1024ULL) {
				__atomic_add_fetch(&gSkipC0Sz, 1, __ATOMIC_RELAXED);
				return ok;
			}
			if (isIconOrCaptureProc()) {
				__atomic_add_fetch(&gSkipC0Proc, 1, __ATOMIC_RELAXED);
				return ok;
			}
		} else {
			int minKb = __atomic_load_n(&gGttMinKb, __ATOMIC_RELAXED);
			if (minKb < 0) minKb = 0;
			if (sz < static_cast<uint64_t>(minKb) * 1024ULL) {
				__atomic_add_fetch(&gSkipC0Sz, 1, __ATOMIC_RELAXED);
				return ok;
			}
		}
	}

	int threshMb = __atomic_load_n(&gGttThreshMb, __ATOMIC_RELAXED);
	if (threshMb < 0) threshMb = 0;
	if (threshMb > 448) threshMb = 448;
	uint64_t liveNow = __atomic_load_n(&gLiveTotal, __ATOMIC_RELAXED);
	bool overThresh = liveNow >= static_cast<uint64_t>(threshMb) * 1024ULL * 1024ULL;

	bool shouldSpill = false;
	if (type == 0x40) {
		shouldSpill = (mode == 3 || mode == 4) ||
		              ((mode == 1 || mode == 2 || mode == 5 || mode == 6 || mode == 7) && overThresh);
	} else if (type == 0xC0) {
		shouldSpill = (mode == 4 || mode == 5 || mode == 6) ||
		              ((mode == 2 || mode == 3 || mode == 7) && overThresh);
	}
	if (!shouldSpill)
		return ok;

	// Invoke Apple's own AMDRadeonX6000_AMDAccelResource::fallback(res) directly (zero os_log FAULT spam).
	bool fbOk = reinterpret_cast<bool (*)(void *)>(orgFallback)(res);
	if (fbOk) {
		if (type == 0x40) {
			__atomic_add_fetch(&gSpillOk40, 1, __ATOMIC_RELAXED);
			__atomic_add_fetch(&gSpillBytes40, sz, __ATOMIC_RELAXED);
		} else {
			__atomic_add_fetch(&gSpillOkC0, 1, __ATOMIC_RELAXED);
			__atomic_add_fetch(&gSpillBytesC0, sz, __ATOMIC_RELAXED);
		}
	} else {
		__atomic_add_fetch(&gSpillFail, 1, __ATOMIC_RELAXED);
	}
	return ok;
}

void wrapPopulateAccelConfig(void *accel, void *cfg) {
	reinterpret_cast<void (*)(void *, void *)>(orgPopulateAccelConfig)(accel, cfg);
	if (!accel || !cfg)
		return;
	auto a = reinterpret_cast<uint8_t *>(accel);
	auto c = reinterpret_cast<uint8_t *>(cfg);
	if (c == a + 0xc88) {
		__atomic_store_n(&gAmdAccelObj, a, __ATOMIC_RELEASE);
		gOrigConfigVram = *reinterpret_cast<uint64_t *>(c + 0x20);
	}
	int wsMb = __atomic_load_n(&gWorkingSetMb, __ATOMIC_RELAXED);
	if (wsMb >= 512 && wsMb <= 8192) {
		uint64_t bytes = static_cast<uint64_t>(wsMb) * 1024ULL * 1024ULL;
		*reinterpret_cast<uint64_t *>(c + 0x20) = bytes;
		LOG("workingset: populateAccelConfig cfg+0x20 %llu MB -> %d MB",
		    gOrigConfigVram / (1024ULL * 1024ULL), wsMb);
	}
}

void wrapSetDriverBundleNames(void *accel) {
	reinterpret_cast<void (*)(void *)>(orgSetDriverBundleNames)(accel);
	if (accel)
		__atomic_store_n(&gAmdAccelObj, reinterpret_cast<uint8_t *>(accel), __ATOMIC_RELEASE);
}

// A3.20: Serve AMD610MShim ONLY to WindowServer via IORegistryEntry::copyProperty, keeping the
// registry table stock (AMDRadeonX6000MTLDriver) so sandboxed processes like com.apple.WebKit.GPU
// and nsattributedstringagent never hit Seatbelt file-map-executable violations on /Library/GPUBundles.
inline OSObject *maybeShimProperty(const IORegistryEntry *self, const char *key) {
	if (__builtin_expect(!key || !gQcShimWanted, 1))
		return nullptr;
	uint8_t *amd = __atomic_load_n(&gAmdAccelObj, __ATOMIC_ACQUIRE);
	if (__builtin_expect(!amd || reinterpret_cast<const void *>(self) != amd, 1))
		return nullptr;
	if (__builtin_expect(key[0] != 'M', 1))
		return nullptr;
	bool isName = !strcmp(key, "MetalPluginName");
	bool isClass = !isName && !strcmp(key, "MetalPluginClassName");
	if (!isName && !isClass)
		return nullptr;
	char pname[20] {};
	proc_selfname(pname, sizeof(pname));
	if (strncmp(pname, "WindowServer", 12) != 0)
		return nullptr;
	OSString *s = OSString::withCString(
	    isName ? "../../../Library/GPUBundles/AMD610MShim" : "AMD610MShimDevice");
	if (s) {
		auto n = __atomic_add_fetch(&gQcShimWsHits, 1, __ATOMIC_RELAXED);
		if (n <= 4)
			LOG("qcshim: per-proc %s -> %s (WindowServer #%u)", key, s->getCStringNoCopy(), n);
	}
	return s;
}

OSObject *wrapCopyPropertyCStr(const IORegistryEntry *self, const char *key) {
	if (OSObject *ov = maybeShimProperty(self, key))
		return ov;
	return reinterpret_cast<OSObject *(*)(const IORegistryEntry *, const char *)>(orgCopyPropertyCStr)(self, key);
}

OSObject *wrapCopyPropertySym(const IORegistryEntry *self, const OSSymbol *key) {
	const char *k = key ? key->getCStringNoCopy() : nullptr;
	if (OSObject *ov = maybeShimProperty(self, k))
		return ov;
	return reinterpret_cast<OSObject *(*)(const IORegistryEntry *, const OSSymbol *)>(orgCopyPropertySym)(self, key);
}

uint64_t wrapTotalTextureMemory(void *accel) {
	uint64_t orig = reinterpret_cast<uint64_t (*)(void *)>(orgTotalTextureMemory)(accel);
	int wsMb = __atomic_load_n(&gWorkingSetMb, __ATOMIC_RELAXED);
	if (wsMb >= 512 && wsMb <= 8192) {
		uint64_t bytes = static_cast<uint64_t>(wsMb) * 1024ULL * 1024ULL;
		return bytes > orig ? bytes : orig;
	}
	return orig;
}

int sysctlVramProf SYSCTL_HANDLER_ARGS {
	BucketStat snap[B_COUNT];
	uint64_t liveTot, peakTot, szB[3];
	uint32_t szC[3], used, ovf, miss, othCnt, oth[8];

	IOSimpleLockLock(gLock);
	memcpy(snap, gStats, sizeof(snap));
	liveTot = gLiveTotal;
	peakTot = gPeakTotal;
	memcpy(szB, gSzLiveBytes, sizeof(szB));
	memcpy(szC, gSzLiveCnt, sizeof(szC));
	used = gTabUsed;
	ovf = gTabOverflow;
	miss = gMissDealloc;
	othCnt = gOtherTypeCnt;
	memcpy(oth, gOtherTypes, sizeof(oth));
	IOSimpleLockUnlock(gLock);

	VtrimSnap vt {};
	vramTrimSnap(vt);
	uint32_t alEv = 0, alSav = 0;
	vramProfGetAllocLow(alEv, alSav);

	static char out[2048];
	constexpr uint64_t MB = 1024 * 1024;
	if (gSysctlLock) IOLockLock(gSysctlLock);
	size_t k = 0;
	auto append = [&](int n) {
		if (n > 0) {
			size_t u = static_cast<size_t>(n);
			k = (k + u < sizeof(out)) ? (k + u) : (sizeof(out) - 1);
		}
	};
	append(snprintf(out + k, sizeof(out) - k,
	    "vtrim: active=%d en=%d res=%uMB tot=%lluMB free=%lluMB orph=%lluMB passes=%u(pres=%u) pruned=%u freed=%lluMB maxHold=%lluus\n",
	    vt.active ? 1 : 0, vt.enabled ? 1 : 0, vt.reserveMb, vt.totalB / MB, vt.freeB / MB, vt.orphanB / MB,
	    vt.passes, vt.pressure, vt.pruned, vt.freedB / MB, vt.maxHoldUs));
	append(snprintf(out + k, sizeof(out) - k,
	    "gttspill: mode=%d thresh=%dMB min=%dKB c0min=%dMB seen(40=%llu C0=%llu) spilled(40=%llu/%lluMB C0=%llu/%lluMB) fail=%llu\n",
	    __atomic_load_n(&gGttSpillMode, __ATOMIC_RELAXED),
	    __atomic_load_n(&gGttThreshMb, __ATOMIC_RELAXED),
	    __atomic_load_n(&gGttMinKb, __ATOMIC_RELAXED),
	    __atomic_load_n(&gGttC0MinMb, __ATOMIC_RELAXED),
	    __atomic_load_n(&gAllocMemSeen40, __ATOMIC_RELAXED),
	    __atomic_load_n(&gAllocMemSeenC0, __ATOMIC_RELAXED),
	    __atomic_load_n(&gSpillOk40, __ATOMIC_RELAXED),
	    __atomic_load_n(&gSpillBytes40, __ATOMIC_RELAXED) / MB,
	    __atomic_load_n(&gSpillOkC0, __ATOMIC_RELAXED),
	    __atomic_load_n(&gSpillBytesC0, __ATOMIC_RELAXED) / MB,
	    __atomic_load_n(&gSpillFail, __ATOMIC_RELAXED)));
	SmuClkSnap sc {};
	smuClkSnap(sc);
	append(snprintf(out + k, sizeof(out) - k,
	    "a3tune:   workingset=%dMB(orig=%lluMB) qcshim=%d(ws=%u) smuclk(ready=%d smn=%d min=%uMHz cur=%uMHz resp=%u arg=%#x slp=%u/%u) skipC0(flg=%llu map=%llu vid=%llu sz=%llu proc=%llu)\n",
	    __atomic_load_n(&gWorkingSetMb, __ATOMIC_RELAXED), gOrigConfigVram / MB,
	    gQcShimApplied ? 1 : 0, __atomic_load_n(&gQcShimWsHits, __ATOMIC_RELAXED),
	    sc.ready ? 1 : 0, sc.smn ? 1 : 0, sc.minMhz, sc.curMhz, sc.lastResp, sc.lastArg,
	    sc.sleepDrops, sc.wakeRestores,
	    __atomic_load_n(&gSkipC0Flag, __ATOMIC_RELAXED),
	    __atomic_load_n(&gSkipC0Map, __ATOMIC_RELAXED),
	    __atomic_load_n(&gSkipC0Vid, __ATOMIC_RELAXED),
	    __atomic_load_n(&gSkipC0Sz, __ATOMIC_RELAXED),
	    __atomic_load_n(&gSkipC0Proc, __ATOMIC_RELAXED)));
	DispClkSnap dc {};
	dispClkSnap(dc);
	append(snprintf(out + k, sizeof(out) - k,
	    "dispclk:  want=%uMHz cur=%uMHz grant=%u/%uMHz resp=%x/%x pix=%ukHz votes=%u dmubRel=%u wake=%u\n",
	    dc.wantMhz, dc.curMhz, dc.grantDispMhz, dc.grantDppMhz, dc.respDisp, dc.respDpp,
	    dc.lastPixKhz, dc.votes, dc.dmubRel, dc.wakeReapply));
	append(snprintf(out + k, sizeof(out) - k,
	    "vram: live=%llu.%uMB peak=%llu.%uMB tracked=%u(ovf=%u miss=%u) allocFail=%llu(%lluMB) alloclow=%u/%u fallback=%llu/%llu(%lluMB)\n",
	    liveTot / MB, static_cast<unsigned>((liveTot % MB) * 10 / MB),
	    peakTot / MB, static_cast<unsigned>((peakTot % MB) * 10 / MB),
	    used, ovf, miss,
	    __atomic_load_n(&gAllocFailCnt, __ATOMIC_RELAXED),
	    __atomic_load_n(&gAllocFailBytes, __ATOMIC_RELAXED) / MB,
	    alSav, alEv,
	    __atomic_load_n(&gFallbackOk, __ATOMIC_RELAXED),
	    __atomic_load_n(&gFallbackCalls, __ATOMIC_RELAXED),
	    __atomic_load_n(&gFallbackBytes, __ATOMIC_RELAXED) / MB));
	append(snprintf(out + k, sizeof(out) - k,
	    "sizes: <1MB=%u(%lluMB) 1-8MB=%u(%lluMB) >=8MB=%u(%lluMB)\n",
	    szC[0], szB[0] / MB, szC[1], szB[1] / MB, szC[2], szB[2] / MB));
	uint64_t fb1Live = snap[B_40_FB1].liveBytes + snap[B_82_FB1].liveBytes + snap[B_C0_FB1].liveBytes +
	                   snap[B_80_FB1].liveBytes + snap[B_OTH_FB1].liveBytes;
	uint64_t fb0Live = snap[B_40_FB0].liveBytes + snap[B_82_FB0].liveBytes + snap[B_C0_FB0].liveBytes +
	                   snap[B_80_FB0].liveBytes + snap[B_OTH_FB0].liveBytes + snap[B_NORES].liveBytes;
	append(snprintf(out + k, sizeof(out) - k,
	    "split: canFallback=1 live=%llu.%uMB  canFallback=0/nores live=%llu.%uMB\n",
	    fb1Live / MB, static_cast<unsigned>((fb1Live % MB) * 10 / MB),
	    fb0Live / MB, static_cast<unsigned>((fb0Live % MB) * 10 / MB)));
	for (int i = 0; i < B_COUNT && k + 96 < sizeof(out); i++) {
		if (!snap[i].cumCnt && !snap[i].liveCnt)
			continue;
		append(snprintf(out + k, sizeof(out) - k,
		    "  %-16s live=%4u (%3llu.%uMB) peak=%3lluMB cum=%6u (%5lluMB)\n",
		    BucketName[i], snap[i].liveCnt,
		    snap[i].liveBytes / MB, static_cast<unsigned>((snap[i].liveBytes % MB) * 10 / MB),
		    snap[i].peakBytes / MB, snap[i].cumCnt, snap[i].cumBytes / MB));
	}
	if (othCnt && k + 64 < sizeof(out)) {
		append(snprintf(out + k, sizeof(out) - k, "othTypes:"));
		for (uint32_t i = 0; i < othCnt && k + 16 < sizeof(out); i++)
			append(snprintf(out + k, sizeof(out) - k, " 0x%02x(fb%u)", oth[i] & 0xff, (oth[i] >> 8) & 1));
		append(snprintf(out + k, sizeof(out) - k, "\n"));
	}
	int err = sysctl_handle_string(oidp, out, sizeof(out), req);
	if (gSysctlLock) IOLockUnlock(gSysctlLock);
	return err;
}

SYSCTL_PROC(_debug, OID_AUTO, rmb_vram_prof, CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_KERN,
            nullptr, 0, sysctlVramProf, "A", "RembrandtGfx VRAM residency, vtrim & GTT spill profile");

}  // namespace

void vramProfRoute(KernelPatcher &patcher, size_t index, mach_vm_address_t address, size_t size) {
	if (checkKernelArgument("-rmbnovramprof")) {
		LOG("vramprof: disabled (-rmbnovramprof)");
		return;
	}
	int argMode = 0;
	if (PE_parse_boot_argn("rmbgttspill", &argMode, sizeof(argMode))) {
		if (argMode >= 0 && argMode <= 7)
			gGttSpillMode = argMode;
	}
	int argThresh = 0;
	if (PE_parse_boot_argn("rmbgttthresh", &argThresh, sizeof(argThresh))) {
		if (argThresh >= 0 && argThresh <= 448)
			gGttThreshMb = argThresh;
	}
	int argC0Min = 0;
	if (PE_parse_boot_argn("rmbgttc0min", &argC0Min, sizeof(argC0Min))) {
		if (argC0Min >= 0 && argC0Min <= 128)
			gGttC0MinMb = argC0Min;
	}
	int argShim = 0;
	if (PE_parse_boot_argn("rmbqcshim", &argShim, sizeof(argShim)) && argShim != 0 &&
	    !checkKernelArgument("-rmbnoqcshim")) {
		gQcShimWanted = true;
	}
	int argWs = 0;
	if (PE_parse_boot_argn("rmbworkingset", &argWs, sizeof(argWs))) {
		if (argWs >= 512 && argWs <= 8192)
			gWorkingSetMb = argWs;
	}
	gLock = IOSimpleLockAlloc();
	gSysctlLock = IOLockAlloc();
	if (!gLock || !gSysctlLock) {
		LOG("vramprof: lock alloc failed");
		return;
	}
	KernelPatcher::RouteRequest reqs[] {
		{"__ZN32AMDRadeonX6000_AMDAccelVidMemory13allocPhysicalEv", wrapAllocPhysical, orgAllocPhysical},
		{"__ZN32AMDRadeonX6000_AMDAccelVidMemory15deallocPhysicalEv", wrapDeallocPhysical, orgDeallocPhysical},
		{"__ZN31AMDRadeonX6000_AMDAccelResource8fallbackEv", wrapFallback, orgFallback},
		{"__ZN37AMDRadeonX6000_AMDGraphicsAccelerator19populateAccelConfigEP13IOAccelConfig", wrapPopulateAccelConfig, orgPopulateAccelConfig},
		{"__ZN37AMDRadeonX6000_AMDGraphicsAccelerator18totalTextureMemoryEv", wrapTotalTextureMemory, orgTotalTextureMemory},
		{"__ZN42AMDRadeonX6000_AMDGFX10GraphicsAccelerator20setDriverBundleNamesEv", wrapSetDriverBundleNames, orgSetDriverBundleNames},
	};
	bool ok = true;
	for (auto &r : reqs) {
		if (!patcher.routeMultiple(index, &r, 1, address, size)) {
			LOG("vramprof: failed to route %s (err %d)", r.symbol, patcher.getError());
			ok = false;
		}
		patcher.clearError();
	}
	// AMDRadeonX6000_AMDAccelResource::allocMemory is an 18-byte tail-call wrapper with a RIP-relative
	// super-vtable load at +4 (`55 48 89 e5 48 8b 05 <disp32> 5d ff a0 30 01 00 00`). Do NOT build a
	// trampoline over it (moving the RIP-relative mov breaks %rip); resolve IOAccelResource2::allocMemory
	// from the super-vtable directly and replace the wrapper without a trampoline.
	auto allocMemSym = patcher.solveSymbol(
	    index, "__ZN31AMDRadeonX6000_AMDAccelResource11allocMemoryEP14IOAccelShared2", address, size);
	patcher.clearError();
	bool allocMemOk = false;
	if (allocMemSym) {
		auto p = reinterpret_cast<const uint8_t *>(allocMemSym);
		static const uint8_t pre[7] {0x55, 0x48, 0x89, 0xe5, 0x48, 0x8b, 0x05};
		static const uint8_t suf[7] {0x5d, 0xff, 0xa0, 0x30, 0x01, 0x00, 0x00};
		if (!memcmp(p, pre, sizeof(pre)) && !memcmp(p + 11, suf, sizeof(suf))) {
			int32_t disp = 0;
			memcpy(&disp, p + 7, sizeof(disp));
			auto superVtPtr = reinterpret_cast<const uintptr_t *const *>(allocMemSym + 11 + disp);
			auto superVt = superVtPtr ? *superVtPtr : nullptr;
			if (superVt && superVt[0x130 / 8]) {
				orgAccelResAllocMemory = superVt[0x130 / 8];
				KernelPatcher::RouteRequest amReq {
					"__ZN31AMDRadeonX6000_AMDAccelResource11allocMemoryEP14IOAccelShared2",
					wrapAccelResAllocMemory};
				allocMemOk = patcher.routeMultiple(index, &amReq, 1, address, size);
				patcher.clearError();
				LOG("vramprof: allocMemory routed (no-trampoline -> super %llx): %s",
				    orgAccelResAllocMemory, allocMemOk ? "OK" : "FAILED");
			} else {
				LOG("vramprof: allocMemory super vtable null");
			}
		} else {
			LOG("vramprof: allocMemory stub mismatch (%02x %02x %02x %02x %02x %02x %02x), gttspill disabled",
			    p[0], p[1], p[2], p[3], p[4], p[5], p[6]);
		}
	}
	if (!allocMemOk)
		ok = false;

	if (gQcShimWanted) {
		KernelPatcher::RouteRequest cpReqs[] {
			{"__ZNK15IORegistryEntry12copyPropertyEPKc", wrapCopyPropertyCStr, orgCopyPropertyCStr},
			{"__ZNK15IORegistryEntry12copyPropertyEPK8OSSymbol", wrapCopyPropertySym, orgCopyPropertySym},
		};
		bool cpOk = patcher.routeMultiple(KernelPatcher::KernelID, cpReqs, 2);
		patcher.clearError();
		gQcShimApplied = cpOk;
		LOG("qcshim: per-process copyProperty hook %s (WindowServer-only AMD610MShim)", cpOk ? "OK" : "FAILED");
	}
	__atomic_store_n(&gVramProfReady, true, __ATOMIC_RELEASE);

	sysctl_register_oid(&sysctl__debug_rmb_vram_prof);
	sysctl_register_oid(&sysctl__debug_rmb_gtt_spill);
	sysctl_register_oid(&sysctl__debug_rmb_gtt_thresh_mb);
	sysctl_register_oid(&sysctl__debug_rmb_spill_min_kb);
	sysctl_register_oid(&sysctl__debug_rmb_gtt_c0_min_mb);
	sysctl_register_oid(&sysctl__debug_rmb_workingset_mb);
	LOG("vramprof: %s (gttspill=%d thresh=%dMB min=%dKB c0min=%dMB qcshim=%d workingset=%dMB)", ok ? "installed" : "partial",
	    gGttSpillMode, gGttThreshMb, gGttMinKb, gGttC0MinMb, gQcShimApplied ? 1 : 0, gWorkingSetMb);
}

bool vramProfActive() {
	return __atomic_load_n(&gVramProfReady, __ATOMIC_ACQUIRE);
}

uint64_t vramProfLiveBytes() {
	return __atomic_load_n(&gLiveTotal, __ATOMIC_RELAXED);
}
