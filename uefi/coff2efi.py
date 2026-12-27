#!/usr/bin/env python3
"""Minimal strict x86_64 COFF .o -> PE32+ UEFI Boot-Service Driver (.efi) linker.

Matches OpenCore UEFI driver layout (ImageBase=0, SectionAlignment=FileAlignment=0x1000,
Subsystem=11 EFI_BOOT_SERVICE_DRIVER, exact .reloc DIR64 table). Fails loudly on any
unresolved external symbol or unsupported relocation type.
"""
import struct
import sys

IMAGE_FILE_MACHINE_AMD64 = 0x8664
IMAGE_SCN_CNT_CODE = 0x00000020
IMAGE_SCN_CNT_INITIALIZED_DATA = 0x00000040
IMAGE_SCN_CNT_UNINITIALIZED_DATA = 0x00000080
IMAGE_SCN_MEM_DISCARDABLE = 0x02000000
IMAGE_SCN_MEM_EXECUTE = 0x20000000
IMAGE_SCN_MEM_READ = 0x40000000
IMAGE_SCN_MEM_WRITE = 0x80000000

# AMD64 COFF relocation types
IMAGE_REL_AMD64_ADDR64 = 0x0001
IMAGE_REL_AMD64_ADDR32NB = 0x0003
IMAGE_REL_AMD64_REL32 = 0x0004
IMAGE_REL_AMD64_REL32_1 = 0x0005
IMAGE_REL_AMD64_REL32_2 = 0x0006
IMAGE_REL_AMD64_REL32_3 = 0x0007
IMAGE_REL_AMD64_REL32_4 = 0x0008
IMAGE_REL_AMD64_REL32_5 = 0x0009

ALIGN = 0x1000

def align_up(v, a=ALIGN):
    return (v + a - 1) & ~(a - 1)

def main():
    if len(sys.argv) != 4:
        sys.exit(f"usage: {sys.argv[0]} <in.o> <entry_symbol> <out.efi>")
    in_path, entry_sym, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
    obj = open(in_path, "rb").read()

    mach, nsec, ts, sym_off, nsym, opt_sz, chars = struct.unpack_from("<HHIIIHH", obj, 0)
    assert mach == IMAGE_FILE_MACHINE_AMD64, f"bad machine 0x{mach:x}"
    assert opt_sz == 0, f"unexpected optional header in COFF ({opt_sz})"

    # String table immediately follows symbol table
    strtab_off = sym_off + nsym * 18
    strtab_sz = struct.unpack_from("<I", obj, strtab_off)[0]
    strtab = obj[strtab_off : strtab_off + strtab_sz]

    def read_name(raw8):
        if raw8[:4] == b"\x00\x00\x00\x00":
            off = struct.unpack_from("<I", raw8, 4)[0]
            end = strtab.find(b"\x00", off)
            return strtab[off:end].decode("ascii", "replace")
        return raw8.rstrip(b"\x00").decode("ascii", "replace")

    # Parse sections
    coff_secs = []
    sec_hdr_off = 20
    for i in range(nsec):
        raw_name, vsize, va, rsz, rptr, rel_ptr, _, nrel, _, schars = struct.unpack_from(
            "<8sIIIIIIHHI", obj, sec_hdr_off + i * 40
        )
        name = read_name(raw_name)
        data = bytearray(obj[rptr : rptr + rsz]) if rptr and rsz else bytearray()
        if schars & IMAGE_SCN_CNT_UNINITIALIZED_DATA:
            data = bytearray(max(vsize, rsz))
        rels = []
        for r in range(nrel):
            rva_in_sec, sym_idx, rtype = struct.unpack_from("<IIH", obj, rel_ptr + r * 10)
            rels.append((rva_in_sec, sym_idx, rtype))
        coff_secs.append({
            "idx": i + 1,
            "name": name,
            "data": data,
            "rels": rels,
            "chars": schars,
        })

    # Parse symbols
    syms = []
    i = 0
    while i < nsym:
        raw_name, val, sec_num, stype, sclass, naux = struct.unpack_from("<8sIhHBB", obj, sym_off + i * 18)
        name = read_name(raw_name)
        syms.append({
            "idx": i,
            "name": name,
            "val": val,
            "sec": sec_num,
            "sclass": sclass,
        })
        for _ in range(naux):
            syms.append(None)
        i += 1 + naux

    # Keep only loadable code/rdata/data/bss sections (drop .drectve, .llvm_addrsig, .pdata, .xdata, .debug*)
    groups = {".text": [], ".rdata": [], ".data": []}
    for s in coff_secs:
        nm = s["name"]
        if nm.startswith((".drectve", ".llvm", ".debug", ".pdata", ".xdata", ".comment")):
            continue
        if s["chars"] & IMAGE_SCN_MEM_DISCARDABLE:
            continue
        if len(s["data"]) == 0:
            continue
        if s["chars"] & IMAGE_SCN_MEM_EXECUTE:
            groups[".text"].append(s)
        elif s["chars"] & IMAGE_SCN_MEM_WRITE:
            groups[".data"].append(s)
        else:
            groups[".rdata"].append(s)

    # Assign final RVAs (file offset == RVA, aligned to 0x1000)
    out_secs = []
    sec_rva_map = {}  # coff sec 1-based idx -> final RVA
    cur_rva = ALIGN
    sec_chars_map = {
        ".text":  IMAGE_SCN_CNT_CODE | IMAGE_SCN_MEM_EXECUTE | IMAGE_SCN_MEM_READ,
        ".rdata": IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ,
        ".data":  IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ | IMAGE_SCN_MEM_WRITE,
    }
    for gname in (".text", ".rdata", ".data"):
        members = groups[gname]
        if not members:
            continue
        blob = bytearray()
        base_rva = cur_rva
        for s in members:
            # 16-byte align each sub-section
            pad = (-len(blob)) & 15
            blob.extend(b"\x00" * pad)
            sec_rva_map[s["idx"]] = base_rva + len(blob)
            blob.extend(s["data"])
        out_secs.append({
            "name": gname,
            "rva": base_rva,
            "data": blob,
            "chars": sec_chars_map[gname],
        })
        cur_rva += align_up(len(blob))

    # Build symbol -> final RVA map
    def sym_rva(sym_idx):
        sym = syms[sym_idx]
        assert sym is not None, f"aux symbol referenced at {sym_idx}"
        if sym["sec"] <= 0:
            raise RuntimeError(f"Unresolved external symbol: {sym['name']!r} (sec={sym['sec']})")
        if sym["sec"] not in sec_rva_map:
            raise RuntimeError(f"Symbol {sym['name']!r} in dropped COFF section #{sym['sec']}")
        return sec_rva_map[sym["sec"]] + sym["val"]

    entry_rva = None
    for sym in syms:
        if sym and sym["name"] == entry_sym and sym["sec"] > 0:
            entry_rva = sym_rva(sym["idx"])
            break
    assert entry_rva is not None, f"entry symbol {entry_sym!r} not found"

    # Build quick lookup from output section RVA to mutable bytearray
    def patch_at(rva, size, fn):
        for os_ in out_secs:
            if os_["rva"] <= rva < os_["rva"] + len(os_["data"]):
                off = rva - os_["rva"]
                cur = struct.unpack_from("<Q" if size == 8 else "<i", os_["data"], off)[0]
                nv = fn(cur)
                struct.pack_into("<Q" if size == 8 else "<i", os_["data"], off, nv)
                return
        raise RuntimeError(f"patch RVA 0x{rva:x} outside sections")

    # Apply relocations and collect DIR64 base relocations
    dir64_rvas = []
    for gname in (".text", ".rdata", ".data"):
        for s in groups[gname]:
            s_base = sec_rva_map[s["idx"]]
            for r_off, sym_idx, rtype in s["rels"]:
                place_rva = s_base + r_off
                target_rva = sym_rva(sym_idx)
                if rtype == IMAGE_REL_AMD64_ADDR64:
                    patch_at(place_rva, 8, lambda addend, t=target_rva: (t + addend) & 0xFFFFFFFFFFFFFFFF)
                    dir64_rvas.append(place_rva)
                elif rtype == IMAGE_REL_AMD64_ADDR32NB:
                    patch_at(place_rva, 4, lambda addend, t=target_rva: t + addend)
                elif IMAGE_REL_AMD64_REL32 <= rtype <= IMAGE_REL_AMD64_REL32_5:
                    extra = rtype - IMAGE_REL_AMD64_REL32
                    delta = target_rva - (place_rva + 4 + extra)
                    patch_at(place_rva, 4, lambda addend, d=delta: d + addend)
                else:
                    raise RuntimeError(f"Unsupported COFF reloc type {rtype} in {s['name']}+0x{r_off:x}")

    # Build .reloc section (even if empty, emit 1 minimal dummy block for strict UEFI loaders)
    reloc_blob = bytearray()
    if dir64_rvas:
        pages = {}
        for rva in sorted(set(dir64_rvas)):
            pages.setdefault(rva & ~0xFFF, []).append(rva & 0xFFF)
        for page_rva in sorted(pages):
            offs = pages[page_rva]
            entries = [(0xA << 12) | o for o in offs]  # IMAGE_REL_BASED_DIR64 = 10
            if len(entries) & 1:
                entries.append(0)  # pad to 4-byte boundary
            blk_sz = 8 + 2 * len(entries)
            reloc_blob.extend(struct.pack("<II", page_rva, blk_sz))
            for e in entries:
                reloc_blob.extend(struct.pack("<H", e))
    else:
        # Empty base relocation block (page=0, size=12, 2x IMAGE_REL_BASED_ABSOLUTE)
        reloc_blob.extend(struct.pack("<IIHH", 0, 12, 0, 0))

    reloc_rva = cur_rva
    reloc_vsz = len(reloc_blob)
    out_secs.append({
        "name": ".reloc",
        "rva": reloc_rva,
        "data": reloc_blob,
        "chars": IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_DISCARDABLE | IMAGE_SCN_MEM_READ,
    })
    cur_rva += align_up(len(reloc_blob))
    image_size = cur_rva

    # Assemble PE32+ headers (0x0..0xFFF)
    hdr = bytearray(ALIGN)
    # Minimal DOS header
    hdr[0:2] = b"MZ"
    pe_off = 0x80
    struct.pack_into("<I", hdr, 0x3C, pe_off)

    # COFF header (24 B)
    pe_chars = 0x002E  # EXECUTABLE_IMAGE | LINE_NUMS_STRIPPED | LOCAL_SYMS_STRIPPED | LARGE_ADDRESS_AWARE
    struct.pack_into("<4sHHIIIHH", hdr, pe_off, b"PE\x00\x00", IMAGE_FILE_MACHINE_AMD64,
                     len(out_secs), 0, 0, 0, 0xF0, pe_chars)

    # Optional Header PE32+ (0xF0 = 240 B)
    opt_off = pe_off + 24
    text_sec = next(s for s in out_secs if s["name"] == ".text")
    code_sz = align_up(len(text_sec["data"]))
    init_sz = sum(align_up(len(s["data"])) for s in out_secs if s["name"] != ".text")
    struct.pack_into("<HBBIIIII", hdr, opt_off,
                     0x020B, 14, 0, code_sz, init_sz, 0, entry_rva, text_sec["rva"])
    struct.pack_into("<QIIHHHHHHIIIIHHQQQQII", hdr, opt_off + 24,
                     0, ALIGN, ALIGN,          # ImageBase=0, SectionAlignment=0x1000, FileAlignment=0x1000
                     0, 0, 0, 0, 0, 0,         # OS/Image/Subsys versions
                     0, image_size, ALIGN, 0,  # Win32Ver, SizeOfImage, SizeOfHeaders, CheckSum
                     11, 0,                    # Subsystem=11 (EFI_BOOT_SERVICE_DRIVER), DllChars=0
                     0, 0, 0, 0,               # Stack/Heap Reserve/Commit
                     0, 16)                    # LoaderFlags, NumberOfRvaAndSizes=16
    # DataDirectory[5] = Base Relocation Table
    struct.pack_into("<II", hdr, opt_off + 112 + 5 * 8, reloc_rva, reloc_vsz)

    # Section table
    sec_off = opt_off + 0xF0
    for i, s in enumerate(out_secs):
        raw_sz = align_up(len(s["data"]))
        struct.pack_into("<8sIIIIIIHHI", hdr, sec_off + i * 40,
                         s["name"].encode("ascii").ljust(8, b"\x00"),
                         len(s["data"]), s["rva"], raw_sz, s["rva"],
                         0, 0, 0, 0, s["chars"])

    # Combine headers + padded sections
    img = bytearray(hdr)
    for s in out_secs:
        assert len(img) == s["rva"], f"layout mismatch {len(img):#x} != {s['rva']:#x}"
        img.extend(s["data"])
        img.extend(b"\x00" * (align_up(len(s["data"])) - len(s["data"])))

    # Compute PE checksum
    csum = 0
    for i in range(0, len(img), 2):
        w = struct.unpack_from("<H", img, i)[0]
        csum += w
        csum = (csum & 0xFFFF) + (csum >> 16)
    csum = (csum & 0xFFFF) + (csum >> 16) + len(img)
    struct.pack_into("<I", img, opt_off + 64, csum)

    open(out_path, "wb").write(img)
    print(f"OK: {out_path} ({len(img)} B, entry=0x{entry_rva:x}, secs={[s['name'] for s in out_secs]}, dir64={len(dir64_rvas)})")

if __name__ == "__main__":
    main()
