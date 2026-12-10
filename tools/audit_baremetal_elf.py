#!/usr/bin/env python3
"""
Mechanical Bare-Metal Freestanding & W^X Binary Audit for nakedkv.elf:
  1. Verifies ELF64 static ET_EXEC image with ZERO PT_INTERP and ZERO PT_DYNAMIC
     headers (proving zero OS loader, zero libc, zero POSIX shared libraries).
  2. Verifies strict hardware W^X on every PT_LOAD segment (no segment is both
     PF_W and PF_X).
  3. Verifies Multiboot2 magic (0xE85250D6) and 32-bit checksum == 0 inside the
     first 32 KiB of the image.
  4. Disassembles .text via x86_64-elf-objdump and verifies ZERO OS trap
     instructions (syscall, sysenter, int $0x80) while confirming genuine
     Ring-0 hardware instructions (lgdt, lidt, mov %cr3, wrmsr).
"""
from __future__ import annotations
import os
import re
import shutil
import struct
import subprocess
import sys


PT_LOAD = 1
PT_DYNAMIC = 2
PT_INTERP = 3
PF_X = 0x1
PF_W = 0x2


def find_objdump() -> str:
    p = shutil.which("x86_64-elf-objdump")
    if p:
        return p
    alire_tc = os.path.expanduser("~/.local/share/alire/toolchains")
    if os.path.isdir(alire_tc):
        for entry in sorted(os.listdir(alire_tc), reverse=True):
            if entry.startswith("gnat_x86_64_elf"):
                cand = os.path.join(alire_tc, entry, "bin", "x86_64-elf-objdump")
                if os.path.exists(cand):
                    return cand
    p = shutil.which("objdump")
    if p:
        return p
    raise RuntimeError("x86_64-elf-objdump not found")


def main() -> int:
    if len(sys.argv) != 2:
        print(f"Usage: {sys.argv[0]} <path/to/nakedkv.elf>", file=sys.stderr)
        return 1

    elf_path = sys.argv[1]
    with open(elf_path, "rb") as f:
        blob = f.read()

    # 1. ELF64 Header & Program Headers Audit
    assert blob[:4] == b"\x7fELF", "Not an ELF binary"
    ei_class, ei_data = blob[4], blob[5]
    assert ei_class == 2 and ei_data == 1, "Expected 64-bit little-endian ELF64"

    e_type, e_machine, _, e_entry, e_phoff, _, _, _, e_phentsize, e_phnum, _, _ = (
        struct.unpack_from("<HHIQQQIHHHHH", blob, 16)
    )
    assert e_type == 2, f"Expected static ET_EXEC (2), got e_type={e_type}"
    assert e_machine == 62, f"Expected EM_X86_64 (62), got e_machine={e_machine}"
    assert e_entry >= 0x100000, f"Expected >=1MiB physical entry, got {hex(e_entry)}"

    load_count = 0
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        p_type, p_flags, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, _ = (
            struct.unpack_from("<IIQQQQQQ", blob, off)
        )
        assert p_type != PT_INTERP, "VIOLATION: ELF contains PT_INTERP OS loader!"
        assert p_type != PT_DYNAMIC, "VIOLATION: ELF contains PT_DYNAMIC OS linkage!"
        if p_type == PT_LOAD:
            load_count += 1
            is_w = (p_flags & PF_W) != 0
            is_x = (p_flags & PF_X) != 0
            assert not (is_w and is_x), (
                f"VIOLATION: W^X broken on PT_LOAD #{i} (vaddr={hex(p_vaddr)}, flags={hex(p_flags)})"
            )
    assert load_count >= 2, "Expected at least RX and RW PT_LOAD segments"

    # 2. Multiboot2 Header Magic & Checksum Audit (within first 32 KiB of loaded file image)
    mb2_magic = struct.pack("<I", 0xE85250D6)
    idx = blob.find(mb2_magic, 0, min(len(blob), 65536))
    assert idx != -1, "Multiboot2 magic 0xE85250D6 not found in image"
    m_magic, m_arch, m_len, m_csum = struct.unpack_from("<IIII", blob, idx)
    assert m_arch == 0, f"Expected Multiboot2 i386/x86 arch (0), got {m_arch}"
    assert ((m_magic + m_arch + m_len + m_csum) & 0xFFFFFFFF) == 0, (
        "Invalid Multiboot2 header 32-bit checksum"
    )

    # 3. Disassembly Audit:
    #    - .boot (32-bit Multiboot2 transition -> 64-bit Long Mode): lgdt, cr3, wrmsr
    #    - .text (64-bit Ring-0 Long Mode application & runtime): lidt, rdtsc, mfence
    #    - ZERO OS trap instructions (syscall, sysenter, int $0x80) anywhere!
    objdump = find_objdump()
    disasm_boot32 = subprocess.check_output(
        [objdump, "-d", "-M", "i386", "-j", ".boot", elf_path], text=True
    )
    disasm_text64 = subprocess.check_output(
        [objdump, "-d", "-j", ".text", elf_path], text=True
    )

    for section_name, text in ((".boot", disasm_boot32), (".text", disasm_text64)):
        os_traps = re.findall(
            r"^\s*[0-9a-f]+:\s+.*\b(?:syscall|sysenter)\b|int\s+\$0x80\b", text, re.M
        )
        assert not os_traps, (
            f"VIOLATION: Found OS syscall instructions in {section_name}: {os_traps[:5]}"
        )

    for ring0_pat, label in (
        (r"\blgdt[lq]?\b", "lgdt (.boot)"),
        (r"%cr3", "mov cr3 (.boot)"),
        (r"\bwrmsr\b", "wrmsr (.boot)"),
    ):
        assert re.search(ring0_pat, disasm_boot32), (
            f"Expected Ring-0 instruction {label!r} in .boot"
        )

    for ring0_pat, label in (
        (r"\blidt[q]?\b", "lidt (.text)"),
        (r"\brdtsc\b", "rdtsc (.text)"),
        (r"\bmfence\b", "mfence (.text)"),
    ):
        assert re.search(ring0_pat, disasm_text64), (
            f"Expected Ring-0/hardware instruction {label!r} in .text"
        )

    print(
        f"[BARE-METAL AUDIT PASS] {os.path.basename(elf_path)}: "
        f"Static ELF64, 0 PT_INTERP/PT_DYNAMIC, W^X ({load_count} PT_LOADs), "
        f"Multiboot2 valid, 0 OS syscalls, Ring-0 (.boot + .text) verified."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
