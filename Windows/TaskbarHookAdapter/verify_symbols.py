#!/usr/bin/env python3
"""Generate a fail-closed Taskbar.dll symbol manifest from offline evidence.

The script intentionally accepts only exact decorated public names from an
llvm-pdbutil dump and exact bytes from the matching PE. It never downloads
symbols and never emits a header when any required evidence is ambiguous.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import struct
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable


IMAGE_FILE_MACHINE_ARM64 = 0xAA64
IMAGE_FILE_MACHINE_AMD64 = 0x8664
IMAGE_NT_OPTIONAL_HDR64_MAGIC = 0x20B
IMAGE_SCN_MEM_EXECUTE = 0x20000000
IMAGE_SCN_MEM_READ = 0x40000000
IMAGE_SCN_MEM_WRITE = 0x80000000
IMAGE_SCN_MEM_DISCARDABLE = 0x02000000

REQUIRED_FUNCTIONS = {
    "handleClick": "?_HandleClick@CTaskListWnd@@IEAAXPEAUITaskBtnGroup@@HW4eCLICKACTION@1@HH@Z",
    "getGroupType": "?GetGroupType@CTaskBtnGroup@@UEAA?AW4eTBGROUPTYPE@@XZ",
    "getNumItems": "?GetNumItems@CTaskBtnGroup@@UEAAHXZ",
    "getTaskItem": "?GetTaskItem@CTaskBtnGroup@@UEAAPEAUITaskItem@@H@Z",
    "windowGetWindow": "?GetWindow@CWindowTaskItem@@UEAAPEAUHWND__@@XZ",
    "immersiveGetWindow": "?GetWindow@CImmersiveTaskItem@@UEAAPEAUHWND__@@XZ",
}
REQUIRED_VTABLES = {
    "groupVtable": "??_7CTaskBtnGroup@@6BITaskBtnGroup@@@",
    "windowVtable": "??_7CWindowTaskItem@@6BITaskItem@@@",
    "immersiveVtable": "??_7CImmersiveTaskItem@@6BITaskItem@@@",
}


class EvidenceError(RuntimeError):
    pass


@dataclass(frozen=True)
class Section:
    number: int
    name: str
    virtual_address: int
    virtual_size: int
    raw_pointer: int
    raw_size: int
    characteristics: int

    @property
    def mapped_size(self) -> int:
        return max(self.virtual_size, self.raw_size)

    @property
    def is_executable(self) -> bool:
        return bool(self.characteristics & IMAGE_SCN_MEM_EXECUTE)

    @property
    def is_readable(self) -> bool:
        return bool(self.characteristics & IMAGE_SCN_MEM_READ)

    @property
    def is_writable(self) -> bool:
        return bool(self.characteristics & IMAGE_SCN_MEM_WRITE)

    @property
    def is_discardable(self) -> bool:
        return bool(self.characteristics & IMAGE_SCN_MEM_DISCARDABLE)


@dataclass(frozen=True)
class PublicSymbol:
    name: str
    section_number: int
    section_offset: int
    flags: str


@dataclass(frozen=True)
class SymbolEvidence:
    key: str
    name: str
    section_number: int
    section_name: str
    section_offset: int
    rva: int
    prologue: bytes | None
    kind: str


@dataclass(frozen=True)
class PeInfo:
    machine: int
    timestamp: int
    image_size: int
    sections: tuple[Section, ...]
    codeview_guid: str
    codeview_age: int


def checked_slice(data: bytes, offset: int, size: int, label: str) -> bytes:
    if offset < 0 or size < 0 or offset > len(data) or size > len(data) - offset:
        raise EvidenceError(f"{label} is out of file bounds")
    return data[offset : offset + size]


def parse_pe(data: bytes) -> PeInfo:
    if len(data) < 0x40 or data[:2] != b"MZ":
        raise EvidenceError("DLL is not a valid DOS PE image")
    pe_offset = struct.unpack_from("<I", data, 0x3C)[0]
    checked_slice(data, pe_offset, 4 + 20, "PE header")
    if data[pe_offset : pe_offset + 4] != b"PE\0\0":
        raise EvidenceError("DLL has an invalid PE signature")

    file_header = pe_offset + 4
    machine, section_count, timestamp, _, _, optional_size, _ = struct.unpack_from(
        "<HHIIIHH", data, file_header
    )
    if section_count == 0 or section_count > 96:
        raise EvidenceError(f"invalid PE section count {section_count}")
    optional = file_header + 20
    optional_data = checked_slice(data, optional, optional_size, "PE optional header")
    if optional_size < 68:
        raise EvidenceError("PE optional header is truncated")
    magic = struct.unpack_from("<H", optional_data, 0)[0]
    if magic != IMAGE_NT_OPTIONAL_HDR64_MAGIC:
        raise EvidenceError(f"unsupported PE optional-header magic 0x{magic:x}")
    image_size = struct.unpack_from("<I", optional_data, 56)[0]
    if image_size == 0:
        raise EvidenceError("PE SizeOfImage is zero")

    section_table = optional + optional_size
    checked_slice(data, section_table, section_count * 40, "PE section table")
    sections: list[Section] = []
    for index in range(section_count):
        offset = section_table + index * 40
        raw_name = checked_slice(data, offset, 8, "section name")
        name = raw_name.split(b"\0", 1)[0].decode("ascii", errors="replace")
        virtual_size, virtual_address, raw_size, raw_pointer = struct.unpack_from(
            "<IIII", data, offset + 8
        )
        characteristics = struct.unpack_from("<I", data, offset + 36)[0]
        if virtual_address >= image_size or virtual_address + max(virtual_size, raw_size) > image_size:
            raise EvidenceError(f"section {name!r} is outside SizeOfImage")
        if raw_size:
            checked_slice(data, raw_pointer, raw_size, f"section {name!r} raw data")
        sections.append(
            Section(
                number=index + 1,
                name=name,
                virtual_address=virtual_address,
                virtual_size=virtual_size,
                raw_pointer=raw_pointer,
                raw_size=raw_size,
                characteristics=characteristics,
            )
        )

    if machine not in (IMAGE_FILE_MACHINE_ARM64, IMAGE_FILE_MACHINE_AMD64):
        raise EvidenceError(f"expected x64 or ARM64 Taskbar.dll, got machine 0x{machine:04x}")

    # The PE CodeView record is the authoritative identity requested by the
    # loader. Public Microsoft PDBs can have a different PDB info-stream age
    # after stripping; that distinction is checked explicitly below.
    if optional_size < 112 + 7 * 8:
        raise EvidenceError("PE optional header has no debug directory")
    debug_rva, debug_size = struct.unpack_from("<II", optional_data, 112 + 6 * 8)
    if not debug_rva or debug_size < 28 or debug_size % 28:
        raise EvidenceError("PE has no complete CodeView debug directory")
    debug_file_offset = None
    for section in sections:
        if section.virtual_address <= debug_rva < section.virtual_address + section.mapped_size:
            debug_file_offset = raw_offset_for(debug_rva, section, debug_size)
            break
    if debug_file_offset is None:
        raise EvidenceError("PE debug directory is outside a file-backed section")
    codeview_records: list[tuple[str, int]] = []
    for index in range(debug_size // 28):
        entry = debug_file_offset + index * 28
        _, _, _, _, debug_type, data_size, _, data_pointer = struct.unpack_from(
            "<IIHHIIII", data, entry
        )
        if debug_type != 2:
            continue
        record = checked_slice(data, data_pointer, data_size, "CodeView record")
        if record[:4] != b"RSDS" or len(record) < 24:
            continue
        d1, d2, d3 = struct.unpack_from("<IHH", record, 4)
        d4 = record[12:20]
        guid = f"{d1:08X}-{d2:04X}-{d3:04X}-{d4[:2].hex().upper()}-{d4[2:].hex().upper()}"
        codeview_records.append((guid, struct.unpack_from("<I", record, 20)[0]))
    if len(codeview_records) != 1:
        raise EvidenceError(f"expected exactly one PE CodeView RSDS record, found {len(codeview_records)}")
    return PeInfo(
        machine=machine,
        timestamp=timestamp,
        image_size=image_size,
        sections=tuple(sections),
        codeview_guid=codeview_records[0][0],
        codeview_age=codeview_records[0][1],
    )


def parse_publics(text: str) -> dict[str, PublicSymbol]:
    lines = text.splitlines()
    wanted = {**REQUIRED_FUNCTIONS, **REQUIRED_VTABLES}
    found: dict[str, PublicSymbol] = {}
    for key, decorated in wanted.items():
        matches = [index for index, line in enumerate(lines) if f"`{decorated}`" in line]
        if len(matches) != 1:
            raise EvidenceError(
                f"{key}: expected exactly one public symbol {decorated!r}, found {len(matches)}"
            )
        index = matches[0]
        if index + 1 >= len(lines):
            raise EvidenceError(f"{key}: public symbol has no address line")
        address_line = lines[index + 1]
        address = re.search(r"flags = ([^,]+), addr = ([0-9A-Fa-f]{4}):(\d+)", address_line)
        if not address:
            raise EvidenceError(f"{key}: malformed public-symbol address line")
        flags, section, section_offset = address.groups()
        found[key] = PublicSymbol(
            name=decorated,
            section_number=int(section, 16),
            section_offset=int(section_offset),
            flags=flags.strip(),
        )
    return found


def section_for(pe: PeInfo, public: PublicSymbol) -> Section:
    if public.section_number < 1 or public.section_number > len(pe.sections):
        raise EvidenceError(f"{public.name}: section number {public.section_number} is invalid")
    section = pe.sections[public.section_number - 1]
    if public.section_offset >= section.mapped_size:
        raise EvidenceError(f"{public.name}: section offset is out of range")
    return section


def rva_for(public: PublicSymbol, section: Section) -> int:
    rva = section.virtual_address + public.section_offset
    if rva >= section.virtual_address + section.mapped_size:
        raise EvidenceError(f"{public.name}: computed RVA is out of section range")
    return rva


def raw_offset_for(rva: int, section: Section, size: int) -> int:
    relative = rva - section.virtual_address
    if relative < 0 or relative + size > section.raw_size:
        raise EvidenceError(f"RVA 0x{rva:x}: requested bytes are not backed by file data")
    return section.raw_pointer + relative


def parse_pdb_identity(data: bytes) -> tuple[str, int, int, int]:
    magic = b"Microsoft C/C++ MSF 7.00"
    if not data.startswith(magic):
        raise EvidenceError("PDB is not an MSF 7.00 database")
    if len(data) < 56:
        raise EvidenceError("PDB superblock is truncated")
    block_size = struct.unpack_from("<I", data, 32)[0]
    num_blocks = struct.unpack_from("<I", data, 40)[0]
    directory_bytes = struct.unpack_from("<I", data, 44)[0]
    block_map_address = struct.unpack_from("<I", data, 52)[0]
    if block_size < 512 or block_size & (block_size - 1):
        raise EvidenceError("PDB has an invalid block size")
    if num_blocks == 0 or num_blocks * block_size > len(data):
        raise EvidenceError("PDB block count is out of bounds")
    directory_block_count = (directory_bytes + block_size - 1) // block_size
    map_bytes = checked_slice(
        data, block_map_address * block_size, directory_block_count * 4, "PDB directory block map"
    )
    directory_blocks = struct.unpack_from("<" + "I" * directory_block_count, map_bytes)
    directory = b"".join(
        checked_slice(data, block * block_size, block_size, "PDB directory block")
        for block in directory_blocks
    )[:directory_bytes]
    if len(directory) < 4:
        raise EvidenceError("PDB stream directory is truncated")
    stream_count = struct.unpack_from("<I", directory, 0)[0]
    position = 4
    sizes: list[int] = []
    for _ in range(stream_count):
        if position + 4 > len(directory):
            raise EvidenceError("PDB stream-size table is truncated")
        sizes.append(struct.unpack_from("<I", directory, position)[0])
        position += 4
    streams: list[bytes] = []
    for size in sizes:
        if size == 0xFFFFFFFF:
            streams.append(b"")
            continue
        block_count = (size + block_size - 1) // block_size
        if position + block_count * 4 > len(directory):
            raise EvidenceError("PDB stream block list is truncated")
        blocks = struct.unpack_from("<" + "I" * block_count, directory, position)
        position += block_count * 4
        stream = b"".join(
            checked_slice(data, block * block_size, block_size, "PDB stream block")
            for block in blocks
        )[:size]
        streams.append(stream)
    if len(streams) <= 3 or len(streams[1]) < 28 or len(streams[3]) < 12:
        raise EvidenceError("PDB info/DBI streams are missing or truncated")
    stream = streams[1]
    signature, age = struct.unpack_from("<II", stream, 4)
    d1, d2, d3 = struct.unpack_from("<IHH", stream, 12)
    d4 = stream[20:28]
    guid = f"{d1:08X}-{d2:04X}-{d3:04X}-{d4[:2].hex().upper()}-{d4[2:].hex().upper()}"
    dbi_age = struct.unpack_from("<I", streams[3], 8)[0]
    return guid, age, dbi_age, signature


def normalize_guid(value: str) -> str:
    compact = re.sub(r"[^0-9A-Fa-f]", "", value)
    if len(compact) != 32:
        raise EvidenceError(f"invalid PDB GUID in llvm-pdbutil summary: {value!r}")
    return compact.upper()


def parse_pdb_summary(text: str) -> tuple[str, int]:
    guid_match = re.search(r"(?im)^\s*GUID\s*:\s*\{?([0-9A-Fa-f-]{32,36})\}?\s*$", text)
    age_match = re.search(r"(?im)^\s*Age\s*:\s*(\d+)\s*$", text)
    if not guid_match or not age_match:
        raise EvidenceError("llvm-pdbutil summary must contain GUID and Age")
    return normalize_guid(guid_match.group(1)), int(age_match.group(1))


def run_pdbutil(pdb: Path, executable: str | None) -> str:
    command = executable or shutil.which("llvm-pdbutil")
    if not command:
        raise EvidenceError("llvm-pdbutil is required; pass --llvm-pdbutil or add it to PATH")
    try:
        completed = subprocess.run(
            [command, "dump", "-summary", str(pdb)],
            check=True,
            capture_output=True,
            text=True,
        )
    except (OSError, subprocess.CalledProcessError) as error:
        raise EvidenceError(f"llvm-pdbutil summary failed: {error}") from error
    return completed.stdout


def build_evidence(dll: bytes, pe: PeInfo, publics: dict[str, PublicSymbol]) -> dict:
    evidence: dict[str, SymbolEvidence] = {}
    for key, public in publics.items():
        section = section_for(pe, public)
        rva = rva_for(public, section)
        is_function = key in REQUIRED_FUNCTIONS
        if is_function:
            if public.flags != "function":
                raise EvidenceError(f"{key}: public symbol is not marked as a function")
            if not section.is_executable or not section.is_readable or section.is_writable or section.is_discardable:
                raise EvidenceError(f"{key}: target section is not a non-writable executable image section")
            file_offset = raw_offset_for(rva, section, 16)
            prologue = dll[file_offset : file_offset + 16]
        else:
            if not section.is_readable or section.is_writable or section.is_executable or section.is_discardable:
                raise EvidenceError(f"{key}: vtable is not in a read-only image section")
            if rva % 8:
                raise EvidenceError(f"{key}: vtable RVA 0x{rva:x} is not pointer aligned")
            prologue = None
        evidence[key] = SymbolEvidence(
            key=key,
            name=public.name,
            section_number=public.section_number,
            section_name=section.name,
            section_offset=public.section_offset,
            rva=rva,
            prologue=prologue,
            kind="function" if is_function else "vtable",
        )

    addresses = [item.rva for item in evidence.values()]
    if len(addresses) != len(set(addresses)):
        raise EvidenceError("required symbols contain duplicate RVAs")
    return {
        "format": 1,
        "source": "offline llvm-pdbutil publics dump",
        "pe": {
            "machine": f"0x{pe.machine:04X}",
            "timestamp": pe.timestamp,
            "image_size": pe.image_size,
            "sha256": hashlib.sha256(dll).hexdigest(),
            "codeview_guid": pe.codeview_guid,
            "codeview_age": pe.codeview_age,
        },
        "symbols": {
            key: {
                "decorated_name": item.name,
                "kind": item.kind,
                "section_number": item.section_number,
                "section_name": item.section_name,
                "section_offset": item.section_offset,
                "rva": item.rva,
                **({"prologue": item.prologue.hex()} if item.prologue is not None else {}),
            }
            for key, item in evidence.items()
        },
        "sections": [
            {
                "number": section.number,
                "name": section.name,
                "virtual_address": section.virtual_address,
                "virtual_size": section.virtual_size,
                "raw_pointer": section.raw_pointer,
                "raw_size": section.raw_size,
                "characteristics": f"0x{section.characteristics:08X}",
            }
            for section in pe.sections
        ],
    }, evidence


def header_bytes(values: bytes) -> str:
    return ", ".join(f"0x{value:02X}" for value in values)


def render_header(manifest: dict, pdb_guid: str, pdb_info_age: int, pdb_dbi_age: int, pdb_signature: int) -> str:
    pe = manifest["pe"]
    machine = int(pe["machine"], 16)
    if machine == IMAGE_FILE_MACHINE_ARM64:
        namespace = "verified_build_arm64"
    elif machine == IMAGE_FILE_MACHINE_AMD64:
        namespace = "verified_build_x64"
    else:
        raise EvidenceError(f"unsupported manifest architecture 0x{machine:04X}")
    lines = [
        "// Generated by verify_symbols.py. Do not edit by hand.",
        "#pragma once",
        "",
        '#include "VerifiedBuildTypes.h"',
        "",
        f"namespace ledge::taskbarhook::{namespace} {{",
        "",
        f"inline constexpr std::uint16_t kMachine = 0x{int(pe['machine'], 16):04X};",
        f"inline constexpr std::uint32_t kTimestamp = {pe['timestamp']}u;",
        f"inline constexpr std::uint32_t kImageSize = 0x{pe['image_size']:X}u;",
        f"inline constexpr std::array<std::uint8_t, 32> kSha256 = {{{header_bytes(bytes.fromhex(pe['sha256']))}}};",
        f"inline constexpr char kPdbGuid[] = \"{pdb_guid}\";",
        f"inline constexpr std::uint32_t kPdbAge = {pdb_dbi_age}u; // PE RSDS / DBI age",
        f"inline constexpr std::uint32_t kPdbInfoAge = {pdb_info_age}u; // llvm-pdbutil summary age",
        f"inline constexpr std::uint32_t kPdbSignature = {pdb_signature}u;",
        "",
    ]
    for key in REQUIRED_FUNCTIONS:
        item = manifest["symbols"][key]
        lines.extend(
            [
                f"inline constexpr Function k{key[0].upper() + key[1:]} = {{",
                f"    \"{item['decorated_name']}\",",
                f"    0x{item['rva']:X}u,",
                f"    {{{header_bytes(bytes.fromhex(item['prologue']))}}},",
                "};",
                "",
            ]
        )
    for key in REQUIRED_VTABLES:
        item = manifest["symbols"][key]
        lines.extend(
            [
                f"inline constexpr Vtable k{key[0].upper() + key[1:]} = {{",
                f"    \"{item['decorated_name']}\",",
                f"    0x{item['rva']:X}u,",
                "};",
                "",
            ]
        )
    lines.extend([f"}} // namespace ledge::taskbarhook::{namespace}", ""])
    return "\n".join(lines)


def main(argv: Iterable[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--dll", type=Path, required=True)
    parser.add_argument("--pdb", type=Path, required=True)
    parser.add_argument("--publics", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--evidence", type=Path, required=True)
    parser.add_argument("--pdb-summary", type=Path)
    parser.add_argument("--llvm-pdbutil")
    args = parser.parse_args(list(argv))

    try:
        dll = args.dll.read_bytes()
        pdb = args.pdb.read_bytes()
        publics_text = args.publics.read_text(encoding="utf-8", errors="strict")
        pe = parse_pe(dll)
        pdb_guid, pdb_info_age, pdb_dbi_age, pdb_signature = parse_pdb_identity(pdb)
        summary_text = (
            args.pdb_summary.read_text(encoding="utf-8", errors="strict")
            if args.pdb_summary
            else run_pdbutil(args.pdb, args.llvm_pdbutil)
        )
        summary_guid, summary_age = parse_pdb_summary(summary_text)
        if normalize_guid(pdb_guid) != summary_guid or pdb_info_age != summary_age:
            raise EvidenceError(
                "PDB identity mismatch: MSF info stream does not match llvm-pdbutil summary"
            )
        if normalize_guid(pe.codeview_guid) != normalize_guid(pdb_guid):
            raise EvidenceError("PE CodeView GUID does not match the PDB GUID")
        if pe.codeview_age != pdb_dbi_age:
            raise EvidenceError(
                f"PE CodeView age {pe.codeview_age} does not match PDB DBI age {pdb_dbi_age}; "
                f"PDB info-stream/llvm-pdbutil age is {pdb_info_age}"
            )
        if pdb_signature != pe.timestamp:
            raise EvidenceError("PDB signature does not match the PE timestamp")
        publics = parse_publics(publics_text)
        manifest, _ = build_evidence(dll, pe, publics)
        manifest["pdb"] = {
            "guid": pdb_guid,
            "info_age": pdb_info_age,
            "dbi_age": pdb_dbi_age,
            "pe_codeview_age": pe.codeview_age,
            "signature": pdb_signature,
            "llvm_pdbutil_summary_sha256": hashlib.sha256(summary_text.encode()).hexdigest(),
        }
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.evidence.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(
            render_header(manifest, pdb_guid, pdb_info_age, pdb_dbi_age, pdb_signature), encoding="utf-8"
        )
        args.evidence.write_text(
            json.dumps(
                {
                    **manifest,
                    "inputs": {
                        "dll": str(args.dll),
                        "pdb": str(args.pdb),
                        "publics": str(args.publics),
                    },
                },
                indent=2,
                sort_keys=True,
            )
            + "\n",
            encoding="utf-8",
        )
        return 0
    except (OSError, EvidenceError, struct.error, ValueError) as error:
        print(f"verify_symbols.py: error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
