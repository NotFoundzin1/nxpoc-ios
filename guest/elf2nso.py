#!/usr/bin/env python3
"""ELF (the synthetic guest, linked with guest.ld) -> NSO0, uncompressed, with the segments' SHA-256 and a build ID.
Usage: elf2nso.py <in.elf> <out.nso>
Expects three PT_LOAD segments in order: text (r-x), rodata (r--), data (rw-), each 4 KiB aligned; bss is the data segment's memsz beyond filesz."""
import hashlib, struct, sys

PAGE = 0x1000


def segments(elf):
    assert elf[:4] == b'\x7fELF' and elf[4] == 2 and elf[5] == 1, 'not a little-endian ELF64'
    phoff, = struct.unpack_from('<Q', elf, 0x20)
    phentsize, phnum = struct.unpack_from('<HH', elf, 0x36)
    loads = []
    for i in range(phnum):
        p_type, p_flags, p_offset, p_vaddr, _, p_filesz, p_memsz, _ = struct.unpack_from('<IIQQQQQQ', elf, phoff + i * phentsize)
        if p_type == 1: loads.append((p_flags, p_offset, p_vaddr, p_filesz, p_memsz))
    assert [f for f, *_ in loads] == [5, 4, 6], f'expected r-x, r--, rw- loads, got flags {[f for f, *_ in loads]}'
    return loads


def main(src, dst):
    elf = open(src, 'rb').read()
    loads = segments(elf)
    datas, hdr = [], bytearray(0x100)
    hdr[:4] = b'NSO0'
    off = 0x100
    for i, (_, p_off, vaddr, filesz, memsz) in enumerate(loads):
        assert vaddr % PAGE == 0, f'segment {i} at {vaddr:#x} is not page aligned'
        if i: assert vaddr >= loads[i - 1][2] + loads[i - 1][4], 'segments overlap'
        data = elf[p_off:p_off + filesz]
        if i < 2: data += bytes(-len(data) % PAGE)          # text and ro whole pages; data keeps its file size
        struct.pack_into('<III', hdr, 0x10 + 0x10 * i, off, vaddr, len(data))
        struct.pack_into('<I', hdr, 0x60 + 4 * i, len(data))
        hdr[0xa0 + 0x20 * i:0xc0 + 0x20 * i] = hashlib.sha256(data).digest()
        datas.append(data); off += len(data)
    _, _, dvaddr, dfilesz, dmemsz = loads[2]
    bss = (dvaddr + dmemsz) - (dvaddr + len(datas[2]))
    struct.pack_into('<I', hdr, 0x3c, (bss + PAGE - 1) & ~(PAGE - 1))
    struct.pack_into('<I', hdr, 0xc, 0x38)                   # flags: hash checks of the three segments, no compression
    hdr[0x40:0x60] = hashlib.sha256(b''.join(datas)).digest()   # build ID: the content's hash (tools key on the first 16 bytes)
    open(dst, 'wb').write(bytes(hdr) + b''.join(datas))
    print(f'{dst}: text {len(datas[0]):#x} ro {len(datas[1]):#x} data {len(datas[2]):#x} bss {bss:#x} build {hdr[0x40:0x50].hex()}')


if __name__ == '__main__':
    main(*sys.argv[1:3])
