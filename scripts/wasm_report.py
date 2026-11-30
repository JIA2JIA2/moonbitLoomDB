#!/usr/bin/env python3
import gzip
import sys
from pathlib import Path

REQUIRED_EXPORTS = ("loomdb_abi_version", "loomdb_selftest")
SIZE_LIMIT = 500 * 1024

def read_leb(data, i):
    result = 0
    shift = 0
    while True:
        if i >= len(data):
            raise ValueError("truncated LEB128")
        byte = data[i]
        i += 1
        result |= (byte & 0x7F) << shift
        if byte & 0x80 == 0:
            return result, i
        shift += 7

def read_name(data, i):
    size, i = read_leb(data, i)
    return data[i:i + size].decode("utf-8", "replace"), i + size

def read_limits(data, i):
    flags = data[i]
    i += 1
    _, i = read_leb(data, i)
    if flags & 1:
        _, i = read_leb(data, i)
    return i

def parse(data):
    if data[:4] != b"\x00asm":
        raise ValueError("bad wasm magic")
    version = int.from_bytes(data[4:8], "little")
    if version != 1:
        raise ValueError(f"unsupported wasm version {version}")
    i = 8
    imports = []
    exports = []
    while i < len(data):
        section_id = data[i]
        i += 1
        section_size, i = read_leb(data, i)
        end = i + section_size
        if section_id == 2:
            count, j = read_leb(data, i)
            for _ in range(count):
                module, j = read_name(data, j)
                field, j = read_name(data, j)
                kind = data[j]
                j += 1
                if kind == 0:
                    _, j = read_leb(data, j)
                elif kind == 1:
                    j += 1
                    j = read_limits(data, j)
                elif kind == 2:
                    j = read_limits(data, j)
                elif kind == 3:
                    j += 2
                else:
                    raise ValueError(f"bad import kind {kind}")
                imports.append((module, field, kind))
        elif section_id == 7:
            count, j = read_leb(data, i)
            for _ in range(count):
                field, j = read_name(data, j)
                kind = data[j]
                j += 1
                index, j = read_leb(data, j)
                exports.append((field, kind, index))
        i = end
    return version, imports, exports

def report(path):
    data = path.read_bytes()
    version, imports, exports = parse(data)
    gz = gzip.compress(data, compresslevel=9)
    print(f"file: {path}")
    print(f"wasm version: {version}")
    print(f"raw size: {len(data)} bytes")
    print(f"gzip size: {len(gz)} bytes")
    print(f"imports: {len(imports)}")
    for module, field, kind in imports:
        print(f"  {module}.{field} (kind={kind})")
    print(f"exports: {len(exports)}")
    for field, kind, index in exports:
        print(f"  {field} (kind={kind}, index={index})")
    names = {field for field, _, _ in exports}
    failed = False
    for required in REQUIRED_EXPORTS:
        if required not in names:
            print(f"missing export: {required}")
            failed = True
    if len(gz) > SIZE_LIMIT:
        print("FAIL: gzip size exceeds 500KB")
        failed = True
    else:
        print("OK: gzip size within 500KB")
    return failed

def main():
    if len(sys.argv) < 2:
        print("usage: wasm_report.py <file.wasm> [...]")
        return 2
    failed = False
    for item in sys.argv[1:]:
        failed = report(Path(item)) or failed
        print()
    return 1 if failed else 0

if __name__ == "__main__":
    raise SystemExit(main())