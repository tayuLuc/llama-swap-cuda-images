#!/usr/bin/env python3
"""ELF64 fixtures for the basalt .nv_fatbin gate + an INDEPENDENT ground-truth reader.

Companion of scripts/test-fatbin-gate.sh: this file writes the corpus, reads it
back with struct, and prints the truth the shell gate is scored against. The
reader is a deliberate second implementation - the gate parses with od/dd in
POSIX sh, this one with struct.pack/unpack - so a bug in one cannot agree with
the same bug in the other.

stdlib only (struct / argparse / sys / tempfile / pathlib); no pyelftools, no
compiler, no binutils, so it runs in CI on the runner's stock python3.

Case set (names are the case ids the harness asserts on). Every "present"
verdict below means: a section whose RESOLVED name is .nv_fatbin, of type
SHT_PROGBITS(1) - the number in elf.h (torvalds/linux
include/uapi/linux/elf.h:281; :287 is SHT_NOTE, the number the merged gate's
comment quoted for PROGBITS), not the number in the merged gate's comment -
with sh_size > 0.

  01_valid_fatbin           .nv_fatbin present, PROGBITS, sh_size=64, content =
                            a file-side fatBinaryHeader (0xBA55ED50, version 1,
                            headerSize 16, fatSize 48) + body - the shape the CI
                            log measured on the shipping binaries. It used to be
                            the wrapper shape (0x466243B1); that payload is now
                            case 11, because the assert refuses it.
  02_fatbin_size_zero       .nv_fatbin present, PROGBITS, sh_size=0.
  03_fatbin_garbage         .nv_fatbin present, PROGBITS, sh_size=80, content =
                            80 bytes of junk (no recognized fatbin header).
  04_name_in_pool_only      NO .nv_fatbin section; the name is left in the
                            shstrtab pool by a build that never created it.
  05_shnum_zero_extended    Legit .nv_fatbin + ELF64 extended numbering:
                            e_shnum == 0, real count in shdr[0].sh_size.
  06_shstrndx_SHN_XINDEX    Legit .nv_fatbin + e_shstrndx == 0xffff
                            (SHN_XINDEX), real index in shdr[0].sh_link.
  07_stripped_no_sht        Legit .nv_fatbin, section header table removed
                            (e_shoff = 0, e_shnum = 0): nothing to read.
  08_nobits_named_section   .nv_fatbin section EXISTS and is named, size > 0,
                            but sh_type = SHT_NOBITS(8) - no file content at
                            all: name and size both green, nothing to run.
  09_objcopy_removed_section A CUDA-shaped file whose .nv_fatbin shdr entry was
                            removed the way objcopy removes a section (shnum -1,
                            shstrndx shifted, section BYTES left in the file, the
                            NAME left in the pool).
  10_real_fatbin_entry      .nv_fatbin present, PROGBITS, sh_size=80, content = a
                            self-consistent fatBinaryHeader (magic, version 1,
                            headerSize 16, fatSize 64) + 64 bytes of body: the
                            shape measured in CI runs 49183073252 (stable) and
                            49183872022 (nightly), quoted in the Dockerfile block.
                            The positive control the magic assert must keep green.
  11_wrapper_form_payload   .nv_fatbin present, PROGBITS, sh_size=64, content =
                            the host-side __fatBinC_Wrapper_t (0x466243B1) + body.
                            Named, typed, sized - and NOT a container: the truth
                            label says "present", so this row can only be got
                            right by a gate that reads the section's CONTENT.
  12_section_shorter_than_header
                            .nv_fatbin present, PROGBITS, sh_size=8: the section
                            is smaller than the 16-byte fatBinaryHeader, so the
                            header fields are not inside it. The bytes after the
                            section are still readable, which is why the floor is
                            on sh_size and not on "bytes od managed to read".

Fatbin header constants, from sources opened in this session (gh api contents,
2026-12-14), used to build the payloads - the gate's own comment carries the
same citations:
  CUDA toolkit include/fatbinary.h:61   #define FATBIN_MAGIC 0xBA55ED50
                                        struct fatBinaryHeader { u32 magic;
                                        u16 version; u16 headerSize; u64 fatSize; }
  Mesa src/nouveau/cubin/nv_fatbin_defs.h:12  #define NV_FATBIN_HEADER_MAGIC 0xBA55ED50
  lupine lupine_fatbin.h:6-15,46        the host-side .nv_fatbin section starts
                                        with the __fatBinC_Wrapper_t whose magic
                                        is 0x466243B1, and its `data` pointer
                                        points at the fatbin proper (0xBA55ED50).
"""

import argparse
import struct
import sys
import tempfile
from pathlib import Path

# --- ELF64 constants (elf.h) -------------------------------------------------
SHT_NULL = 0
SHT_PROGBITS = 1
SHT_NOBITS = 8
SHN_XINDEX = 0xFFFF
ELFCLASS64 = 2
ELFDATA2LSB = 1
EM_X86_64 = 0x3E
EHERSIZE = 64
PHENTSIZE = 56
SHENTSIZE = 64
DATA_BASE = 128  # ehdr(64) + 1 phdr(56) + 8 pad

FATBIN_MAGIC = 0xBA55ED50        # CUDA fatbinary.h:61
FATBINC_WRAPPER_MAGIC = 0x466243B1  # lupine lupine_fatbin.h:46 (__fatBinC_Wrapper_t)

# Payload shapes, named because the gate now tells them apart. CONTAINER_PAYLOAD
# is the file-side fatBinaryHeader (magic 0xBA55ED50, version 1, headerSize 16,
# fatSize 48 + a 48-byte body) - the shape the CI log measured on all four
# shipping basalt binaries (runs 49183073252 stable, 49183872022 nightly), so
# every case that must stay green carries it. WRAPPER_PAYLOAD is the host-side
# __fatBinC_Wrapper_t shape a linked .so does NOT store at sh_offset; case
# 11_wrapper_form_payload is exactly that payload, and the magic assert refusing
# it is the proof the assert is live.
CONTAINER_PAYLOAD = struct.pack("<IHHQ", FATBIN_MAGIC, 1, 16, 48) + b"\0" * 48
WRAPPER_PAYLOAD = struct.pack("<IHHQ", FATBINC_WRAPPER_MAGIC, 1, 16, 48) + b"\0" * 48


def shdr(name=0, typ=0, flags=0, addr=0, off=0, size=0, link=0, info=0, align=0, entsz=0):
    """One ELF64 section header, 64 bytes, little endian (elf.h Elf64_Shdr)."""
    return struct.pack("<IIQQQQIIQQ", name, typ, flags, addr, off, size, link, info, align, entsz)


def build(path: Path, *, fatbin=None, fatbin_type=SHT_PROGBITS, name_in_pool_only=False,
          shnum_override=None, shstrndx_override=None, sec0_size=0, sec0_link=0,
          strip_sht=False, machine=EM_X86_64, class_=ELFCLASS64):
    """Write one synthetic ELF64. `fatbin=None` -> no .nv_fatbin section at all.

    The name pool is built CUDA-shaped (it always spells .text, .nv_fatbin and
    .shstrtab), so `fatbin=None` IS the "name left in the pool, no section"
    case; `name_in_pool_only` names that intent at the call site and rejects
    the contradictory combination.

    elf.h layout: Elf64_Ehdr (e_shoff 40, e_shentsize 58, e_shnum 60,
    e_shstrndx 62); Elf64_Shdr (sh_name 0, sh_type 4, sh_offset 24, sh_size 32,
    sh_link 40).
    """
    if name_in_pool_only and fatbin is not None:
        raise ValueError("name_in_pool_only needs fatbin=None")
    # shstrtab: offsets .text=1, .nv_fatbin=7, .shstrtab=18
    shstrtab = b"\0.text\0.nv_fatbin\0.shstrtab\0"
    name_text, name_fatbin, name_shstr = 1, 7, 18

    body = b""
    text_off = DATA_BASE
    body += b"\x90" * 16
    fat_off = DATA_BASE + len(body)
    fat_size = 0
    if fatbin is not None:
        body += fatbin
        fat_size = len(fatbin)
    shstr_off = DATA_BASE + len(body)
    body += shstrtab

    secs = [
        shdr(0, SHT_NULL, 0, 0, 0, sec0_size, sec0_link, 0, 0, 0),
        shdr(name_text, SHT_PROGBITS, 6, 0, text_off, 16, 0, 0, 16, 0),
    ]
    if fatbin is not None:
        secs.append(shdr(name_fatbin, fatbin_type, 6, 0, fat_off, fat_size, 0, 0, 16, 0))
    shstrndx = len(secs)
    secs.append(shdr(name_shstr, 3, 0, 0, shstr_off, len(shstrtab), 0, 0, 1, 0))

    shoff = DATA_BASE + len(body)
    secblob = b"".join(secs)
    e_shnum = len(secs) if shnum_override is None else shnum_override
    e_shstrndx = shstrndx if shstrndx_override is None else shstrndx_override
    if strip_sht:
        shoff, e_shnum, e_shstrndx, secblob = 0, 0, 0, b""

    pad = b"\0" * (DATA_BASE - (EHERSIZE + PHENTSIZE))
    ehdr = (b"\x7fELF" + bytes([class_, ELFDATA2LSB, 1, 0]) + b"\0" * 8 +
            struct.pack("<HHIQQQIHHHHHH", 3, machine, 1, 0, EHERSIZE, shoff, 0,
                        EHERSIZE, PHENTSIZE, 1, SHENTSIZE, e_shnum, e_shstrndx))
    phdr = struct.pack("<IIQQQQQQ", 1, 5, 0, 0x1000, 0,
                       DATA_BASE + len(body) + len(secblob),
                       DATA_BASE + len(body) + len(secblob), 0x1000)
    path.write_bytes(ehdr + phdr + pad + body + secblob)
    return path.stat().st_size


def build_objcopy_removed(path: Path):
    """Case 09: the .nv_fatbin shdr entry deleted the way objcopy deletes a
    section - shnum -1, later indices shift down (so shstrndx 3 -> 2), the
    section's BYTES stay in the file, the NAME stays in the pool. The table
    keeps its own e_shoff (the file just ends 64 bytes earlier): shifting the
    table backwards would overwrite the section body and the name pool, and
    then the case would test a clobbered file, not a removed section."""
    src = path.with_suffix(".src")
    build(src, fatbin=CONTAINER_PAYLOAD)
    raw = src.read_bytes()
    e_shoff, = struct.unpack_from("<Q", raw, 40)
    e_shnum, = struct.unpack_from("<H", raw, 60)
    e_shstrndx, = struct.unpack_from("<H", raw, 62)
    entries = [raw[e_shoff + i * SHENTSIZE: e_shoff + (i + 1) * SHENTSIZE]
               for i in range(e_shnum)]
    # 2 == the .nv_fatbin entry in the layout build() produces.
    kept = [e for i, e in enumerate(entries) if i != 2]
    assert len(kept) == e_shnum - 1 and e_shstrndx == 3, "fixture layout drifted"
    new_shnum = len(kept)
    new_shstrndx = e_shstrndx - 1
    out = raw[:e_shoff] + b"".join(kept)
    assert len(out) == len(raw) - SHENTSIZE
    out = out[:60] + struct.pack("<HH", new_shnum, new_shstrndx) + out[64:]
    path.write_bytes(out)
    src.unlink()
    return 2


# --- INDEPENDENT ground truth (struct-based reader, not the gate's code) -----
def read_truth(path: Path):
    """Return a dict of what the section header table really says.

    Deliberately written against elf.h layout with struct.unpack_from, sharing
    no code with the shell gate. Knows extended numbering (e_shnum == 0,
    e_shstrndx == SHN_XINDEX) so a legit ELF reads true here.
    """
    raw = path.read_bytes()
    out = {"file": path.name, "bytes": len(raw), "elf": raw[:4] == b"\x7fELF",
           "class": raw[4] if len(raw) > 4 else -1,
           "sht_readable": False, "name_in_pool": False,
           "fatbin_sections": [], "note": ""}
    if not out["elf"]:
        out["note"] = "not an ELF"
        return out
    e_shoff, = struct.unpack_from("<Q", raw, 40)
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", raw, 58)
    if e_shnum == 0 and e_shoff and e_shoff + SHENTSIZE <= len(raw):
        e_shnum, = struct.unpack_from("<Q", raw, e_shoff + 32)  # shdr[0].sh_size
    if e_shstrndx == SHN_XINDEX and e_shoff and e_shoff + SHENTSIZE <= len(raw):
        e_shstrndx, = struct.unpack_from("<I", raw, e_shoff + 40)  # shdr[0].sh_link
    out["e_shoff"], out["e_shnum"], out["e_shstrndx"] = e_shoff, e_shnum, e_shstrndx
    if not e_shoff or not e_shnum or e_shoff + e_shnum * SHENTSIZE > len(raw):
        out["note"] = "section header table unreadable (e_shoff=%d e_shnum=%d)" % (e_shoff, e_shnum)
        return out
    out["sht_readable"] = True
    sn_off, sn_sz = struct.unpack_from("<QQ", raw, e_shoff + e_shstrndx * SHENTSIZE + 24)
    pool = raw[sn_off:sn_off + sn_sz]
    names = [n.decode("ascii", "replace") for n in pool.split(b"\0") if n]
    out["name_in_pool"] = ".nv_fatbin" in names
    for i in range(e_shnum):
        base = e_shoff + i * SHENTSIZE
        sh_name, sh_type = struct.unpack_from("<II", raw, base)
        sh_off, sh_size = struct.unpack_from("<QQ", raw, base + 24)
        z = pool.find(b"\0", sh_name)
        name = pool[sh_name:z].decode("ascii", "replace")
        if name == ".nv_fatbin":
            out["fatbin_sections"].append({
                "index": i, "sh_type": sh_type, "sh_size": sh_size, "sh_offset": sh_off,
                "first4": raw[sh_off:sh_off + 4].hex() if sh_size >= 4 else "",
            })
    return out


CASES = [
    # id, kwargs, expected truth (checked by the harness, machine-read above)
    ("01_valid_fatbin",
     dict(fatbin=CONTAINER_PAYLOAD),
     "present sh_size=64 type=PROGBITS first4=b1436246"),
    ("02_fatbin_size_zero", dict(fatbin=b""), "present sh_size=0 type=PROGBITS"),
    ("03_fatbin_garbage",
     dict(fatbin=b"NOTAFATBIN" * 8), "present sh_size=80 type=PROGBITS first4=4e4f5441"),
    ("04_name_in_pool_only", dict(fatbin=None, name_in_pool_only=True),
     "no section, name in pool"),
    ("05_shnum_zero_extended",
     dict(fatbin=CONTAINER_PAYLOAD,
          shnum_override=0, sec0_size=4),
     "present sh_size=64 type=PROGBITS extended-shnum (e_shnum=0, shdr0.sh_size=4)"),
    ("06_shstrndx_SHN_XINDEX",
     dict(fatbin=CONTAINER_PAYLOAD,
          shstrndx_override=SHN_XINDEX, sec0_link=3),
     "present sh_size=64 type=PROGBITS SHN_XINDEX (e_shstrndx=0xffff, shdr0.sh_link=3)"),
    ("07_stripped_no_sht",
     dict(fatbin=CONTAINER_PAYLOAD,
          strip_sht=True),
     "fatbin bytes present, section header table absent"),
    ("08_nobits_named_section",
     dict(fatbin=b"\0" * 64, fatbin_type=SHT_NOBITS),
     "present sh_size=64 type=NOBITS(8) - named, sized, no file content"),
    ("09_objcopy_removed_section", {"__builder__": "objcopy_removed"},
     "no section, name in pool, section bytes still in file"),
    ("10_real_fatbin_entry",
     dict(fatbin=struct.pack("<IHHQ", FATBIN_MAGIC, 1, 16, 64) + b"\0" * 64),
     "present sh_size=80 type=PROGBITS first4=50ed55ba - the shape CI measured on the shipping binaries"),
    ("11_wrapper_form_payload",
     dict(fatbin=WRAPPER_PAYLOAD),
     "present sh_size=64 type=PROGBITS first4=b1436246 - named, typed, sized, content is the host-side wrapper not the container"),
    ("12_section_shorter_than_header",
     dict(fatbin=b"\0" * 8),
     "present sh_size=8 type=PROGBITS - the declared section is shorter than the 16-byte fatBinaryHeader"),
    ("13_right_magic_wrong_version",
     dict(fatbin=struct.pack("<IHHQ", FATBIN_MAGIC, 2, 16, 48) + b"\0" * 48),
     "present sh_size=64 type=PROGBITS first4=50ed55ba - right magic, version=2"),
    ("14_right_magic_wrong_headersize",
     dict(fatbin=struct.pack("<IHHQ", FATBIN_MAGIC, 1, 32, 48) + b"\0" * 48),
     "present sh_size=64 type=PROGBITS first4=50ed55ba - right magic, headerSize=32"),
]

EXPECT_RC = {
    # What the FIXED gate must return. The harness asserts the gate's rc
    # against this table, so the expectation is data, not prose.
    "01_valid_fatbin": 0,
    "02_fatbin_size_zero": 1,
    # The boundary PR #24 declared and left open, closed here by measurement.
    # Name + SHT_PROGBITS + sh_size > 0 is a section-EXISTENCE proof: 80 bytes
    # of "NOTAFATBIN" under a real .nv_fatbin name used to pass on the strength
    # of the name alone (first16=4e4f5441 in the log). The gate now asserts the
    # container header measured off the shipping binaries - magic bytes
    # 50 ed 55 ba = 0xBA55ED50, CUDA include/fatbinary.h:61, Mesa
    # nv_fatbin_defs.h:12; the four CI samples are quoted in the Dockerfile
    # block - so this row is 1, and PR #24's block scores 0 on it (that pair is
    # the red row the harness prints).
    "03_fatbin_garbage": 1,
    "04_name_in_pool_only": 1,
    "05_shnum_zero_extended": 0,
    "06_shstrndx_SHN_XINDEX": 0,
    "07_stripped_no_sht": 1,
    "08_nobits_named_section": 1,
    "09_objcopy_removed_section": 1,
    # The payload CI measured (magic 0xBA55ED50, version 1, headerSize 16,
    # fatSize 64, self-consistent single record inside sh_size=80): the positive
    # control the assert must keep green.
    "10_real_fatbin_entry": 0,
    # The section is real, named, PROGBITS and sized, and the content is the
    # host-side __fatBinC_Wrapper_t (0x466243B1) - the shape a linked .so does
    # NOT store at sh_offset (measured: all four shipping samples carry
    # 0xBA55ED50). This is the live-assert discriminator: an existence-checking
    # gate scores 0 here, the asserting gate scores 1, and the truth label says
    # "present", so only a gate that reads CONTENT can get this row right.
    "11_wrapper_form_payload": 1,
    # The sh_size floor is a branch of the assert, so it needs a case of its
    # own: 0 < sh_size < 16 means the header is not inside the section, even
    # though od can read 16 bytes starting at sh_off (the bytes belong to the
    # next section). PR #24's block passes this file: it only asks sh_size > 0.
    "12_section_shorter_than_header": 1,
    # Each asserted field of the header gets its own row: 13 breaks version, 14
    # breaks headerSize, both with the magic intact, so a gate that checks only
    # the magic cannot pass this corpus. PR #24's block is green on both (it
    # reads no fatBinaryHeader fields at all).
    "13_right_magic_wrong_version": 1,
    "14_right_magic_wrong_headersize": 1,
}


def main():
    ap = argparse.ArgumentParser(description="write the ELF corpus + print ground truth")
    ap.add_argument("--dir", default=None,
                    help="write into this dir (default: a fresh tempfile.mkdtemp)")
    ap.add_argument("--keep", action="store_true",
                    help="print the dir and the file list (the harness's mode)")
    args = ap.parse_args()

    out = Path(args.dir) if args.dir else Path(tempfile.mkdtemp(prefix="fatbin-gate-elf-"))
    out.mkdir(parents=True, exist_ok=True)

    print("DIR\t%s" % out)
    for case_id, kwargs, expect in CASES:
        path = out / (case_id + ".elf")
        if "__builder__" in kwargs:
            builder = kwargs["__builder__"]
            if builder != "objcopy_removed":
                raise SystemExit("unknown builder %r" % builder)
            build_objcopy_removed(path)
        else:
            build(path, **kwargs)
        truth = read_truth(path)
        fields = ["CASE\t%s" % case_id,
                  "bytes\t%d" % truth["bytes"],
                  "sht\t%s" % ("yes" if truth["sht_readable"] else "no"),
                  "name_in_pool\t%s" % ("yes" if truth["name_in_pool"] else "no"),
                  "expect\t%s" % expect,
                  "rc\t%d" % EXPECT_RC[case_id]]
        secs = truth["fatbin_sections"]
        if secs:
            s = secs[0]
            fields += ["sections\t%d" % len(secs),
                       "sh_type\t%d" % s["sh_type"],
                       "sh_size\t%d" % s["sh_size"],
                       "first4\t%s" % (s["first4"] or "-")]
        else:
            fields += ["sections\t0", "sh_type\t-", "sh_size\t-", "first4\t-"]
        print("\t".join(fields))
    return 0


if __name__ == "__main__":
    sys.exit(main())
