// GpuMuxSwitch.efi: Freestanding OpenCore UEFI Boot-Services Driver (PE32+, subsystem 11).
// Switches HP OMEN 16-ap1xxx (8F06, BIOS F.03) Graphics Switch between Hybrid and Discrete
// in UEFI Boot Services BEFORE ExitBootServices (bypassing OpenCore DisableVariableWrite=True
// and avoiding macOS ACPI WMAA deadlocks).
//
// Protocol:
//   - Normal boot (no \EFI\OC\gpumux.req): returns EFI_SUCCESS immediately (<1 ms).
//   - Switch boot (\EFI\OC\gpumux.req starts with 'H' or 'D'):
//       1. Deletes \EFI\OC\gpumux.req FIRST (mathematically prevents any boot loop).
//       2. Reads AMD_PBS_SETUP (256 B) and Setup (242 B) with original Attributes.
//       3. Patches ONLY verified official F10 bytes:
//            Setup+0x0dd        : 0x00 (Hybrid) <-> 0x01 (Discrete)  [primary, writable in BS]
//            AMD_PBS_SETUP+0x002: 0x01 (Hybrid) <-> 0x02 (Discrete)  [best-effort; locked at EndOfDxe on F.03]
//       4. Writes Setup via gRT->SetVariable preserving exact Attributes & reads back full 242 B to verify.
//          Tries AMD_PBS_SETUP best-effort (EFI_WRITE_PROTECTED 0x0008 is non-fatal so POST can sync it).
//       5. Logs exact status codes to \EFI\OC\gpumux.log and flushes volume.
//       6. If Setup verified & changed, calls gRT->ResetSystem(EfiResetCold, ...) so POST
//          re-initializes the hardware MUX cleanly and boots straight into the matching EFI.

typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned int u32;
typedef unsigned long long u64;
typedef u64 uintn;
typedef u64 status_t;
typedef void *handle_t;
typedef u16 char16;

#define EFIAPI __attribute__((ms_abi))
#define EFI_SUCCESS 0ULL
#define EFI_ERR(s) (((s) >> 63) != 0ULL)

#define EFI_FILE_MODE_READ   0x0000000000000001ULL
#define EFI_FILE_MODE_WRITE  0x0000000000000002ULL
#define EFI_FILE_MODE_CREATE 0x8000000000000000ULL
#define BY_PROTOCOL          2U
#define EFI_RESET_COLD       0U

typedef struct { u32 a; u16 b, c; u8 d[8]; } guid_t;

static const guid_t LoadedImageGuid = {
    0x5B1B31A1u, 0x9562u, 0x11D2u, {0x8Eu, 0x3Fu, 0x00u, 0xA0u, 0xC9u, 0x69u, 0x72u, 0x3Bu}
};
static const guid_t SimpleFsGuid = {
    0x964E5B22u, 0x6459u, 0x11D2u, {0x8Eu, 0x39u, 0x00u, 0xA0u, 0xC9u, 0x69u, 0x72u, 0x3Bu}
};
static const guid_t AmdPbsGuid = {
    0xA339D746u, 0xF678u, 0x49B3u, {0x9Fu, 0xC7u, 0x54u, 0xCEu, 0x0Fu, 0x9Du, 0xF2u, 0x26u}
};
static const guid_t SetupGuid = {
    0xEC87D643u, 0xEBA4u, 0x4BB5u, {0xA1u, 0xE5u, 0x3Fu, 0x3Eu, 0x36u, 0xB2u, 0x0Du, 0xA9u}
};

typedef struct { u64 sig; u32 rev, size, crc, rsvd; } table_hdr;

typedef struct {
    table_hdr Hdr;
    void *RaiseTPL, *RestoreTPL;
    void *AllocatePages, *FreePages, *GetMemoryMap;
    void *AllocatePool;
    status_t (EFIAPI *FreePool)(void *buf);
    void *CreateEvent, *SetTimer, *WaitForEvent, *SignalEvent, *CloseEvent, *CheckEvent;
    void *InstallProtocolInterface, *ReinstallProtocolInterface, *UninstallProtocolInterface;
    status_t (EFIAPI *HandleProtocol)(handle_t h, const guid_t *g, void **iface);
    void *Reserved;
    void *RegisterProtocolNotify;
    void *LocateHandle, *LocateDevicePath, *InstallConfigurationTable;
    void *LoadImage, *StartImage, *Exit, *UnloadImage, *ExitBootServices;
    void *GetNextMonotonicCount;
    status_t (EFIAPI *Stall)(uintn us);
    void *SetWatchdogTimer;
    void *ConnectController, *DisconnectController;
    void *OpenProtocol, *CloseProtocol, *OpenProtocolInformation;
    void *ProtocolsPerHandle;
    status_t (EFIAPI *LocateHandleBuffer)(u32 type, const guid_t *g, void *key, uintn *n, handle_t **buf);
} boot_services;

typedef struct {
    table_hdr Hdr;
    void *GetTime, *SetTime, *GetWakeupTime, *SetWakeupTime, *SetVirtualAddressMap, *ConvertPointer;
    status_t (EFIAPI *GetVariable)(const char16 *name, const guid_t *g, u32 *attr, uintn *size, void *data);
    void *GetNextVariableName;
    status_t (EFIAPI *SetVariable)(const char16 *name, const guid_t *g, u32 attr, uintn size, void *data);
    void *GetNextHighMonotonicCount;
    void (EFIAPI *ResetSystem)(u32 resetType, status_t resetStatus, uintn dataSize, void *resetData);
} runtime_services;

typedef struct {
    table_hdr Hdr;
    char16 *FirmwareVendor;
    u32 FirmwareRevision;
    handle_t ConsoleInHandle;
    void *ConIn;
    handle_t ConsoleOutHandle;
    void *ConOut;
    handle_t StandardErrorHandle;
    void *StdErr;
    runtime_services *RuntimeServices;
    boot_services *BootServices;
} system_table;

typedef struct {
    u32 Revision;
    handle_t ParentHandle;
    system_table *SystemTable;
    handle_t DeviceHandle;
} loaded_image_protocol;

typedef struct file_protocol file_protocol;
struct file_protocol {
    u64 Revision;
    status_t (EFIAPI *Open)(file_protocol *self, file_protocol **out, const char16 *name, u64 mode, u64 attr);
    status_t (EFIAPI *Close)(file_protocol *self);
    status_t (EFIAPI *Delete)(file_protocol *self);
    status_t (EFIAPI *Read)(file_protocol *self, uintn *size, void *buf);
    status_t (EFIAPI *Write)(file_protocol *self, uintn *size, void *buf);
    void *GetPosition;
    void *SetPosition;
    void *GetInfo;
    void *SetInfo;
    status_t (EFIAPI *Flush)(file_protocol *self);
};

typedef struct {
    u64 Revision;
    status_t (EFIAPI *OpenVolume)(void *self, file_protocol **root);
} simple_fs_protocol;

// Freestanding helpers (prevent any implicit libc call)
void *memcpy(void *d, const void *s, uintn n) {
    u8 *dd = (u8 *)d;
    const u8 *ss = (const u8 *)s;
    while (n--) *dd++ = *ss++;
    return d;
}

void *memset(void *d, int c, uintn n) {
    u8 *dd = (u8 *)d;
    while (n--) *dd++ = (u8)c;
    return d;
}

static char *append_str(char *p, char *end, const char *s) {
    while (*s && p < end) *p++ = *s++;
    return p;
}

static char *append_hex(char *p, char *end, u64 v, int digits) {
    static const char hx[] = "0123456789abcdef";
    for (int i = digits - 1; i >= 0 && p < end; i--) {
        *p++ = hx[(v >> (i * 4)) & 0xFu];
    }
    return p;
}

static void write_log(file_protocol *root, const char *msg, uintn len) {
    static const char16 logPath[] = u"\\EFI\\OC\\gpumux.log";
    file_protocol *f = (file_protocol *)0;
    if (!EFI_ERR(root->Open(root, &f, logPath, EFI_FILE_MODE_READ | EFI_FILE_MODE_WRITE, 0)) && f) {
        f->Delete(f);
        f = (file_protocol *)0;
    }
    if (!EFI_ERR(root->Open(root, &f, logPath, EFI_FILE_MODE_READ | EFI_FILE_MODE_WRITE | EFI_FILE_MODE_CREATE, 0)) && f) {
        uintn sz = len;
        f->Write(f, &sz, (void *)msg);
        f->Flush(f);
        f->Close(f);
    }
}

static int try_consume_req(boot_services *bs, handle_t devHandle, file_protocol **rootOut, u8 *reqByte) {
    static const char16 reqPath[] = u"\\EFI\\OC\\gpumux.req";
    simple_fs_protocol *fs = (simple_fs_protocol *)0;
    if (EFI_ERR(bs->HandleProtocol(devHandle, &SimpleFsGuid, (void **)&fs)) || !fs) {
        return 0;
    }
    file_protocol *root = (file_protocol *)0;
    if (EFI_ERR(fs->OpenVolume(fs, &root)) || !root) {
        return 0;
    }
    file_protocol *f = (file_protocol *)0;
    if (EFI_ERR(root->Open(root, &f, reqPath, EFI_FILE_MODE_READ | EFI_FILE_MODE_WRITE, 0)) || !f) {
        root->Close(root);
        return 0;
    }
    u8 buf[16];
    memset(buf, 0, sizeof(buf));
    uintn sz = sizeof(buf);
    status_t rdSt = f->Read(f, &sz, buf);
    // Delete request file FIRST so a boot loop is impossible
    f->Delete(f);
    if (EFI_ERR(rdSt) || sz == 0) {
        root->Close(root);
        return 0;
    }
    *reqByte = buf[0];
    *rootOut = root;
    return 1;
}

static int bytes_equal(const u8 *a, const u8 *b, uintn n) {
    for (uintn i = 0; i < n; i++) {
        if (a[i] != b[i]) return 0;
    }
    return 1;
}

status_t EFIAPI efi_main(handle_t imageHandle, system_table *st) {
    if (!st || !st->BootServices || !st->RuntimeServices) {
        return EFI_SUCCESS;
    }
    boot_services *bs = st->BootServices;
    runtime_services *rs = st->RuntimeServices;

    file_protocol *root = (file_protocol *)0;
    u8 reqChar = 0;

    // 1. Try loaded image's own ESP volume first
    loaded_image_protocol *li = (loaded_image_protocol *)0;
    if (!EFI_ERR(bs->HandleProtocol(imageHandle, &LoadedImageGuid, (void **)&li)) && li && li->DeviceHandle) {
        try_consume_req(bs, li->DeviceHandle, &root, &reqChar);
    }

    // 2. Fallback: scan all SimpleFileSystem volumes for \EFI\OC\gpumux.req
    if (!root) {
        uintn nh = 0;
        handle_t *handles = (handle_t *)0;
        if (!EFI_ERR(bs->LocateHandleBuffer(BY_PROTOCOL, &SimpleFsGuid, (void *)0, &nh, &handles)) && handles) {
            for (uintn i = 0; i < nh; i++) {
                if (try_consume_req(bs, handles[i], &root, &reqChar)) {
                    break;
                }
            }
            bs->FreePool(handles);
        }
    }

    // Normal boot: no pending request
    if (!root) {
        return EFI_SUCCESS;
    }

    u8 wantPbs = 0xFFu;
    u8 wantSetup = 0xFFu;
    if (reqChar == 'H' || reqChar == 'h') {
        wantPbs = 0x01u;
        wantSetup = 0x00u;
    } else if (reqChar == 'D' || reqChar == 'd') {
        wantPbs = 0x02u;
        wantSetup = 0x01u;
    }

    char log[320];
    char *lp = log;
    char *lend = log + sizeof(log) - 2;
    lp = append_str(lp, lend, "GpuMuxSwitch v2 req=");
    if (lp < lend) *lp++ = (reqChar >= 0x20 && reqChar <= 0x7E) ? (char)reqChar : '?';

    if (wantPbs == 0xFFu) {
        lp = append_str(lp, lend, " err=bad_req\n");
        write_log(root, log, (uintn)(lp - log));
        root->Flush(root);
        root->Close(root);
        return EFI_SUCCESS;
    }

    static const char16 varPbs[]   = u"AMD_PBS_SETUP";
    static const char16 varSetup[] = u"Setup";

    u8 pbsBuf[256];
    u8 setupBuf[242], setupVer[242];
    u32 pbsAttr = 0, setupAttr = 0;
    uintn pbsSz = sizeof(pbsBuf), setupSz = sizeof(setupBuf);

    status_t stPbsGet   = rs->GetVariable(varPbs,   &AmdPbsGuid, &pbsAttr,   &pbsSz,   pbsBuf);
    status_t stSetupGet = rs->GetVariable(varSetup, &SetupGuid,  &setupAttr, &setupSz, setupBuf);

    lp = append_str(lp, lend, " getP=");
    lp = append_hex(lp, lend, stPbsGet, 4);
    lp = append_str(lp, lend, "/");
    lp = append_hex(lp, lend, pbsSz, 3);
    lp = append_str(lp, lend, " getS=");
    lp = append_hex(lp, lend, stSetupGet, 4);
    lp = append_str(lp, lend, "/");
    lp = append_hex(lp, lend, setupSz, 3);

    if (EFI_ERR(stPbsGet) || pbsSz != 256u || EFI_ERR(stSetupGet) || setupSz != 242u) {
        lp = append_str(lp, lend, " err=get_mismatch\n");
        write_log(root, log, (uintn)(lp - log));
        root->Flush(root);
        root->Close(root);
        return EFI_SUCCESS;
    }

    u8 oldPbs   = pbsBuf[0x002];
    u8 oldSetup = setupBuf[0x0dd];
    lp = append_str(lp, lend, " old=");
    lp = append_hex(lp, lend, oldPbs, 2);
    lp = append_str(lp, lend, "/");
    lp = append_hex(lp, lend, oldSetup, 2);
    lp = append_str(lp, lend, " attr=");
    lp = append_hex(lp, lend, pbsAttr, 2);
    lp = append_str(lp, lend, "/");
    lp = append_hex(lp, lend, setupAttr, 2);

    // Guard: refuse if current values are outside verified F10 set
    if ((oldPbs != 0x01u && oldPbs != 0x02u) || (oldSetup != 0x00u && oldSetup != 0x01u)) {
        lp = append_str(lp, lend, " err=unexpected_val\n");
        write_log(root, log, (uintn)(lp - log));
        root->Flush(root);
        root->Close(root);
        return EFI_SUCCESS;
    }

    if (oldSetup == wantSetup && oldPbs == wantPbs) {
        lp = append_str(lp, lend, " already=1 reset=0\n");
        write_log(root, log, (uintn)(lp - log));
        root->Flush(root);
        root->Close(root);
        return EFI_SUCCESS;
    }

    // Write Setup (primary F10 Graphics Switch) first, then AMD_PBS_SETUP best-effort
    setupBuf[0x0dd] = wantSetup;
    pbsBuf[0x002]   = wantPbs;

    status_t stSetupSet = rs->SetVariable(varSetup, &SetupGuid,  setupAttr, 242u, setupBuf);
    status_t stPbsSet   = rs->SetVariable(varPbs,   &AmdPbsGuid, pbsAttr,   256u, pbsBuf);

    lp = append_str(lp, lend, " setS=");
    lp = append_hex(lp, lend, stSetupSet, 4);
    lp = append_str(lp, lend, " setP=");
    lp = append_hex(lp, lend, stPbsSet, 4);

    int verS = 0;
    if (!EFI_ERR(stSetupSet)) {
        uintn vSetupSz = sizeof(setupVer);
        u32 va2 = 0;
        status_t v2 = rs->GetVariable(varSetup, &SetupGuid, &va2, &vSetupSz, setupVer);
        if (!EFI_ERR(v2) && vSetupSz == 242u && bytes_equal(setupBuf, setupVer, 242u)) {
            verS = 1;
        }
    }

    lp = append_str(lp, lend, " verS=");
    lp = append_hex(lp, lend, (u64)verS, 1);

    if (verS) {
        lp = append_str(lp, lend, " newS=");
        lp = append_hex(lp, lend, wantSetup, 2);
        lp = append_str(lp, lend, " ok=1 reset=1\n");
        write_log(root, log, (uintn)(lp - log));
        root->Flush(root);
        root->Close(root);
        bs->Stall(200000u);
        rs->ResetSystem(EFI_RESET_COLD, EFI_SUCCESS, 0u, (void *)0);
        // Should not reach here
        return EFI_SUCCESS;
    }

    // Roll back NVRAM if Setup write or readback verification failed
    setupBuf[0x0dd] = oldSetup;
    rs->SetVariable(varSetup, &SetupGuid, setupAttr, 242u, setupBuf);
    if (!EFI_ERR(stPbsSet)) {
        pbsBuf[0x002] = oldPbs;
        rs->SetVariable(varPbs, &AmdPbsGuid, pbsAttr, 256u, pbsBuf);
    }

    lp = append_str(lp, lend, " ok=0 rolledback=1\n");
    write_log(root, log, (uintn)(lp - log));
    root->Flush(root);
    root->Close(root);
    return EFI_SUCCESS;
}
