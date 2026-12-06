#!/usr/bin/env python3
"""Writes the Brotli static dictionary (RFC 7932 Appendix A) as raw bytes.

    gen_brotli_dictionary.py <rfc7932.txt> [<output>]

The input is the RFC's plain-text form (https://www.rfc-editor.org/rfc/rfc7932.txt). The hex lines
of Appendix A are joined and checked against what the RFC states for them: 122,784 bytes, CRC-32
0x5136cb04, and a size that matches the NDBITS word counts of Section 8. The SHA-256 below pins the
result we checked in. The output defaults to base/src/compress/brotli_dictionary.bin in the core.
"""

import hashlib
import pathlib
import re
import sys
import zlib

LENGTH = 122_784
CRC32 = 0x5136CB04
SHA256 = "20e42eb1b511c21806d4d227d07e5dd06877d8ce7b3a817f378f313653f35c70"
NDBITS = [0, 0, 0, 0, 10, 10, 11, 11, 10, 10, 10, 10, 10, 9, 9, 8, 7, 7, 8, 7, 7, 6, 6, 5, 5]

HEX_LINE = re.compile(r"^      ([0-9a-f]{2,64})$")


def extract(text: str) -> bytes:
    start = text.index("\nAppendix A.  Static Dictionary Data")
    end = text.index("The number of words for each length is given", start)
    hex_digits = "".join(m.group(1) for line in text[start:end].splitlines() if (m := HEX_LINE.match(line)))
    return bytes.fromhex(hex_digits)


def main() -> int:
    if len(sys.argv) not in (2, 3):
        print(__doc__, file=sys.stderr)
        return 2
    text = pathlib.Path(sys.argv[1]).read_text(encoding="ascii")
    out = (
        pathlib.Path(sys.argv[2])
        if len(sys.argv) == 3
        else pathlib.Path(__file__).resolve().parents[2] / "core/base/src/compress/brotli_dictionary.bin"
    )

    data = extract(text)
    words = sum(length << bits for length, bits in enumerate(NDBITS) if length >= 4)
    checks = [
        ("length", len(data), LENGTH),
        ("NDBITS size", words, LENGTH),
        ("CRC-32", zlib.crc32(data), CRC32),
        ("SHA-256", hashlib.sha256(data).hexdigest(), SHA256),
    ]
    failed = False
    for name, got, want in checks:
        if got != want:
            print(f"{name}: got {got!r}, want {want!r}", file=sys.stderr)
            failed = True
    if failed:
        return 1
    out.write_bytes(data)
    print(f"wrote {out} ({len(data)} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
