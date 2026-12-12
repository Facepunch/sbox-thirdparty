#!/usr/bin/env python3
"""Collects the symbol files that match a laid-out .NET root, from the build that made it.

    runtime-symbols.py --layout <dotnet root> --search <dir> [--search <dir>...] --output <dir>
                       [--prebuilt <file name>...]

For every native binary in the layout it finds, among the files under the --search folders (the
runtime tree's artifacts), the symbol file the binary was linked with, and copies it to --output at
the binary's path in the layout:

  Windows  PE files: the PDB named in the CodeView record, with the same GUID and age
  Linux    ELF files: <name>.dbg with the same GNU build ID
  macOS    Mach-O files: <name>.dwarf (or a .dSYM's DWARF file) with the same LC_UUID

For every managed assembly it copies the portable PDB whose ID the assembly's CodeView record names.

Symbols that only look alike are no use to a debugger, so identity is checked, not names, and the
script fails when any binary in the layout, native or managed, has no positive match, including one
that carries no identity at all. Only binaries the build takes prebuilt from packages (--prebuilt, by file
name) may go without; they are listed. Standard library only.
"""

import argparse
import os
import shutil
import struct
import sys
import uuid

# ---------------------------------------------------------------------------------------------------
# PE and PDB
# ---------------------------------------------------------------------------------------------------


def pe_info(data):
    """Returns (is_managed, [(guid, age, pdb_name, is_portable, stamp)]) for a PE image, or None."""
    if len(data) < 0x40 or data[:2] != b"MZ":
        return None
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe:pe + 4] != b"PE\0\0":
        return None
    coff = pe + 4
    sections, = struct.unpack_from("<H", data, coff + 2)
    opt_size, = struct.unpack_from("<H", data, coff + 16)
    opt = coff + 20
    magic, = struct.unpack_from("<H", data, opt)
    dirs = opt + (112 if magic == 0x20B else 96)
    count, = struct.unpack_from("<I", data, dirs - 4)
    if count <= 6:
        return False, []
    debug_rva, debug_size = struct.unpack_from("<II", data, dirs + 6 * 8)
    clr_rva = struct.unpack_from("<I", data, dirs + 14 * 8)[0] if count > 14 else 0
    table = opt + opt_size

    def offset(rva):
        for i in range(sections):
            s = table + 40 * i
            vsize, va, raw_size, raw = struct.unpack_from("<IIII", data, s + 8)
            if va <= rva < va + max(vsize, raw_size):
                return raw + rva - va
        return None

    records = []
    portable = False
    o = offset(debug_rva) if debug_rva else None
    if o is not None:
        for k in range(debug_size // 28):
            e = o + 28 * k
            _, stamp, major, minor, kind, size, _, raw = struct.unpack_from("<IIHHIIII", data, e)
            if kind == 2 and data[raw:raw + 4] == b"RSDS":
                guid = uuid.UUID(bytes_le=bytes(data[raw + 4:raw + 20]))
                age, = struct.unpack_from("<I", data, raw + 20)
                name = bytes(data[raw + 24:raw + size]).split(b"\0", 1)[0].decode("utf-8", "replace")
                # A portable PDB's record has minor version 0x504D ('PM')
                records.append((guid, age, name, minor == 0x504D, stamp))
    return clr_rva != 0, records


def msf_pdb_identity(path):
    """(guid, age) of a Windows (MSF 7.0) PDB: the GUID from the PDB stream, the age from the DBI stream."""
    with open(path, "rb") as f:
        head = f.read(56)
        if not head.startswith(b"Microsoft C/C++ MSF 7.00\r\n\x1aDS\0\0\0"):
            return None
        block, _, _, dir_bytes, _, map_block = struct.unpack_from("<IIIIII", head, 32)

        def read_blocks(blocks, length):
            out = bytearray()
            for b in blocks:
                f.seek(b * block)
                out += f.read(block)
            return bytes(out[:length])

        dir_blocks = (dir_bytes + block - 1) // block
        f.seek(map_block * block)
        directory = read_blocks(struct.unpack_from("<%dI" % dir_blocks, f.read(4 * dir_blocks)), dir_bytes)
        streams, = struct.unpack_from("<I", directory, 0)
        sizes = struct.unpack_from("<%dI" % streams, directory, 4)
        pos = 4 + 4 * streams
        stream_blocks = []
        for size in sizes:
            n = 0 if size == 0xFFFFFFFF else (size + block - 1) // block
            stream_blocks.append(struct.unpack_from("<%dI" % n, directory, pos))
            pos += 4 * n
        if streams < 2:
            return None
        info = read_blocks(stream_blocks[1], 28)
        _, _, info_age = struct.unpack_from("<III", info, 0)
        guid = uuid.UUID(bytes_le=info[12:28])
        age = info_age
        if streams > 3 and sizes[3] not in (0, 0xFFFFFFFF):
            dbi = read_blocks(stream_blocks[3], 12)
            age, = struct.unpack_from("<I", dbi, 8)
        return guid, age


def portable_pdb_id(path):
    """The 20-byte ID of a portable PDB (its #Pdb stream), or None."""
    with open(path, "rb") as f:
        data = f.read(4096)
    if not data.startswith(b"BSJB"):
        return None
    version_length, = struct.unpack_from("<I", data, 12)
    pos = 16 + version_length
    _, streams = struct.unpack_from("<HH", data, pos)
    pos += 4
    for _ in range(streams):
        offset, size = struct.unpack_from("<II", data, pos)
        pos += 8
        end = data.index(b"\0", pos)
        name = data[pos:end]
        pos = (end + 4) & ~3
        if name == b"#Pdb":
            with open(path, "rb") as f:
                f.seek(offset)
                return f.read(20)
    return None


# ---------------------------------------------------------------------------------------------------
# ELF and Mach-O
# ---------------------------------------------------------------------------------------------------


def elf_build_id(path):
    """The GNU build ID of an ELF file, as hex, or None."""
    with open(path, "rb") as f:
        data = f.read()
    if data[:4] != b"\x7fELF":
        return None
    is64 = data[4] == 2
    end = "<" if data[5] == 1 else ">"

    def notes(start, size):
        pos, stop = start, start + size
        while pos + 12 <= stop:
            namesz, descsz, kind = struct.unpack_from(end + "III", data, pos)
            pos += 12
            name = data[pos:pos + namesz]
            pos += (namesz + 3) & ~3
            desc = data[pos:pos + descsz]
            pos += (descsz + 3) & ~3
            if kind == 3 and name.rstrip(b"\0") == b"GNU":
                return desc.hex()
        return None

    if is64:
        shoff, = struct.unpack_from(end + "Q", data, 0x28)
        shentsize, shnum = struct.unpack_from(end + "HH", data, 0x3A)
    else:
        shoff, = struct.unpack_from(end + "I", data, 0x20)
        shentsize, shnum = struct.unpack_from(end + "HH", data, 0x2E)
    for i in range(shnum):
        s = shoff + i * shentsize
        kind, = struct.unpack_from(end + "I", data, s + 4)
        if kind != 7:  # SHT_NOTE
            continue
        if is64:
            offset, size = struct.unpack_from(end + "QQ", data, s + 0x18)
        else:
            offset, size = struct.unpack_from(end + "II", data, s + 0x10)
        found = notes(offset, size)
        if found:
            return found
    return None


def macho_uuids(path):
    """The LC_UUIDs of a Mach-O file (one per slice of a universal one), as a sorted tuple, or None."""
    with open(path, "rb") as f:
        data = f.read()
    if len(data) < 8:
        return None
    magic, = struct.unpack_from(">I", data, 0)

    def thin(base):
        m, = struct.unpack_from("<I", data, base)
        if m not in (0xFEEDFACE, 0xFEEDFACF):
            return None
        ncmds, = struct.unpack_from("<I", data, base + 16)
        pos = base + (32 if m == 0xFEEDFACF else 28)
        for _ in range(ncmds):
            cmd, size = struct.unpack_from("<II", data, pos)
            if cmd == 0x1B:  # LC_UUID
                return str(uuid.UUID(bytes=bytes(data[pos + 8:pos + 24])))
            pos += size
        return None

    if magic in (0xCAFEBABE, 0xCAFEBABF):
        count, = struct.unpack_from(">I", data, 4)
        found = []
        for i in range(count):
            if magic == 0xCAFEBABE:
                offset, = struct.unpack_from(">I", data, 8 + 20 * i + 8)
            else:
                offset, = struct.unpack_from(">Q", data, 8 + 32 * i + 8)
            u = thin(offset)
            if u:
                found.append(u)
        return tuple(sorted(found)) or None
    u = thin(0)
    return (u,) if u else None


# ---------------------------------------------------------------------------------------------------
# Matching
# ---------------------------------------------------------------------------------------------------


def index_candidates(roots):
    """Symbol files under the roots by lower-case file name (a dSYM's DWARF file under <name>.dwarf)."""
    found = {}
    for root in roots:
        for folder, dirs, files in os.walk(root):
            dirs.sort()
            for name in sorted(files):
                lower = name.lower()
                path = os.path.join(folder, name)
                if lower.endswith((".pdb", ".dbg", ".dwarf")):
                    found.setdefault(lower, []).append(path)
                elif os.sep + "Contents" + os.sep + "Resources" + os.sep + "DWARF" in folder:
                    found.setdefault(lower + ".dwarf", []).append(path)
    return found


def first_match(candidates, identity, reader):
    for path in candidates:
        try:
            if reader(path) == identity:
                return path
        except (OSError, struct.error, ValueError, IndexError):
            continue
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--layout", required=True)
    parser.add_argument("--search", action="append", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--prebuilt", action="append", default=[])
    args = parser.parse_args()

    layout = os.path.abspath(args.layout)
    output = os.path.abspath(args.output)
    prebuilt = {p.lower() for p in args.prebuilt}
    if os.path.exists(output):
        shutil.rmtree(output)
    os.makedirs(output)

    candidates = index_candidates(args.search)
    copied = {}
    # Every binary without a positive match: (path in the layout, why)
    unmatched = []
    native = managed = 0

    def copy(rel_dir, source, name):
        target = os.path.join(output, rel_dir, name)
        if target not in copied:
            os.makedirs(os.path.dirname(target), exist_ok=True)
            shutil.copyfile(source, target)
            copied[target] = os.path.getsize(target)

    for folder, dirs, files in os.walk(layout):
        dirs.sort()
        for name in sorted(files):
            path = os.path.join(folder, name)
            rel = os.path.relpath(path, layout)
            rel_dir = os.path.dirname(rel)
            with open(path, "rb") as f:
                head = f.read(4)

            if head[:2] == b"MZ":
                with open(path, "rb") as f:
                    try:
                        info = pe_info(f.read())
                    except (struct.error, ValueError, IndexError):
                        info = None
                if info is None:
                    native += 1
                    unmatched.append((rel, "an MZ file that isn't a readable PE image"))
                    continue
                is_managed, records = info
                if is_managed:
                    managed += 1
                    portable = [r for r in records if r[3]]
                    if not portable:
                        unmatched.append((rel, "a managed assembly with no portable PDB record"))
                        continue
                    guid, _, pdb, _, stamp = portable[0]
                    want = guid.bytes_le + struct.pack("<I", stamp)
                    pdb_name = os.path.basename(pdb.replace("\\", "/"))
                    match = first_match(candidates.get(pdb_name.lower(), []), want, portable_pdb_id)
                    if match:
                        copy(rel_dir, match, pdb_name)
                    else:
                        unmatched.append((rel, "no portable PDB %s with ID %s" % (pdb_name, want.hex())))
                    continue
                native += 1
                records = [r for r in records if not r[3]]
                if not records:
                    unmatched.append((rel, "a native PE with no CodeView record"))
                    continue
                guid, age, pdb, _, _ = records[0]
                pdb_name = os.path.basename(pdb.replace("\\", "/"))
                match = first_match(candidates.get(pdb_name.lower(), []), (guid, age), msf_pdb_identity)
                if match:
                    copy(rel_dir, match, pdb_name)
                else:
                    unmatched.append((rel, "no PDB %s with GUID %s and age %d" % (pdb_name, guid, age)))

            elif head == b"\x7fELF":
                native += 1
                build_id = elf_build_id(path)
                if not build_id:
                    unmatched.append((rel, "an ELF file with no GNU build ID"))
                    continue
                symbol = name + ".dbg"
                match = first_match(candidates.get(symbol.lower(), []), build_id, elf_build_id)
                if match:
                    copy(rel_dir, match, symbol)
                else:
                    unmatched.append((rel, "no %s with build ID %s" % (symbol, build_id)))

            elif head in (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
                native += 1
                ids = macho_uuids(path)
                if ids is None:
                    unmatched.append((rel, "a Mach-O file with no LC_UUID"))
                    continue
                symbol = name + ".dwarf"
                match = first_match(candidates.get(symbol.lower(), []), ids, macho_uuids)
                if match:
                    copy(rel_dir, match, symbol)
                else:
                    unmatched.append((rel, "no %s with UUID %s" % (symbol, ", ".join(ids))))

    total = sum(copied.values())
    print("Symbols for %d native binaries and %d managed assemblies: %d files, %.1f MB, in %s"
          % (native, managed, len(copied), total / 1048576.0, output))

    # Only the binaries named as prebuilt may go without; every other one the build made must match
    failed = []
    for rel, why in unmatched:
        if os.path.basename(rel).lower() in prebuilt:
            print("  prebuilt, no symbols from this build: %s (%s)" % (rel, why))
        else:
            failed.append((rel, why))
    if failed:
        for rel, why in failed:
            print("error: no matching symbol file for %s: %s" % (rel, why), file=sys.stderr)
        return 1
    return 0

if __name__ == "__main__":
    sys.exit(main())
