#!/usr/bin/env python3
"""
Minimal 16-bit Protocol Emulator Assembler (v0.1)
Instruction format: [15:13] opcode | [12:8] delay (0..31) | [7:0] payload
"""

import re
import sys
from pathlib import Path

OPCODES = {
    "SET": 0b000,
    "OUT": 0b001,
    "IN": 0b010,
    "PULL": 0b011,
    "PUSH": 0b100,
    "WAIT": 0b101,
    "JMP": 0b110,
    "MOV": 0b111,
}

SET_OUT_DST = {"PINS": 0, "PINDIRS": 1, "X": 2, "Y": 3}
IN_SRC = {"PINS": 0, "X": 1, "Y": 2, "NULL": 3}
MOV_REG = {"PINS": 0, "X": 1, "Y": 2, "ISR": 3, "OSR": 4, "NULL": 5}
JMP_COND = {"ALWAYS": 0, "X--": 1, "Y--": 2, "PIN": 3, "!OSRE": 4}


def parse_int(token: str) -> int:
    return int(token.strip(), 0)


def strip_comment(line: str) -> str:
    for marker in (";", "#", "//"):
        if marker in line:
            line = line.split(marker, 1)[0]
    return line.strip()


def extract_delay(text: str) -> tuple[str, int]:
    match = re.search(r"\[([^\]]+)\]\s*$", text)
    if not match:
        return text.strip(), 0
    delay = parse_int(match.group(1))
    if not (0 <= delay <= 31):
        raise ValueError(f"Delay out of range (0..31): {delay}")
    return text[: match.start()].strip(), delay


def assemble(source: str) -> list[tuple[int, str]]:
    lines = source.splitlines()
    labels: dict[str, int] = {}
    parsed: list[tuple[int, str]] = []

    # Pass 1: collect labels and clean instructions
    pc = 0
    for lineno, raw in enumerate(lines, 1):
        clean = strip_comment(raw)
        if not clean:
            continue
        while ":" in clean:
            label, rest = clean.split(":", 1)
            label = label.strip()
            if not label.isidentifier():
                raise ValueError(f"Line {lineno}: invalid label '{label}'")
            if label in labels:
                raise ValueError(f"Line {lineno}: duplicate label '{label}'")
            labels[label] = pc
            clean = rest.strip()
        if clean:
            parsed.append((lineno, clean))
            pc += 1

    if pc > 32:
        raise ValueError(f"Program too large ({pc} instructions; max 32 for 5-bit PC)")

    # Pass 2: encode instructions
    program: list[tuple[int, str]] = []
    for addr, (lineno, text) in enumerate(parsed):
        instr_text, delay = extract_delay(text)
        parts = re.split(r"[\s,]+", instr_text)
        mnemonic = parts[0].upper()
        args = [a for a in parts[1:] if a]

        if mnemonic == "NOP":
            mnemonic = "MOV"
            args = ["Y", "Y"]

        if mnemonic not in OPCODES:
            raise ValueError(f"Line {lineno}: unknown instruction '{mnemonic}'")

        op = OPCODES[mnemonic]
        payload = 0

        if mnemonic == "SET":
            if len(args) != 2:
                raise ValueError(f"Line {lineno}: SET expects 'SET dst, val'")
            dst = SET_OUT_DST.get(args[0].upper())
            if dst is None:
                raise ValueError(f"Line {lineno}: invalid SET dst '{args[0]}'")
            val = parse_int(args[1])
            if not (0 <= val <= 31):
                raise ValueError(f"Line {lineno}: SET val out of range (0..31): {val}")
            payload = (dst << 5) | val

        elif mnemonic == "OUT":
            if len(args) != 2:
                raise ValueError(f"Line {lineno}: OUT expects 'OUT dst, n'")
            dst = SET_OUT_DST.get(args[0].upper())
            if dst is None:
                raise ValueError(f"Line {lineno}: invalid OUT dst '{args[0]}'")
            n = parse_int(args[1])
            if not (1 <= n <= 31):
                raise ValueError(f"Line {lineno}: OUT bit count out of range (1..31): {n}")
            payload = (dst << 5) | n

        elif mnemonic == "IN":
            if len(args) != 2:
                raise ValueError(f"Line {lineno}: IN expects 'IN src, n'")
            src = IN_SRC.get(args[0].upper())
            if src is None:
                raise ValueError(f"Line {lineno}: invalid IN src '{args[0]}'")
            n = parse_int(args[1])
            if not (1 <= n <= 31):
                raise ValueError(f"Line {lineno}: IN bit count out of range (1..31): {n}")
            payload = (src << 5) | n

        elif mnemonic in ("PULL", "PUSH"):
            noblock = 1 if (len(args) == 1 and args[0].upper() == "NOBLOCK") else 0
            if len(args) > 1 or (len(args) == 1 and not noblock):
                raise ValueError(f"Line {lineno}: {mnemonic} takes no args or 'NOBLOCK'")
            payload = noblock << 7

        elif mnemonic == "WAIT":
            if len(args) != 2:
                raise ValueError(f"Line {lineno}: WAIT expects 'WAIT pol, pin'")
            pol = parse_int(args[0])
            pin = parse_int(args[1])
            if pol not in (0, 1):
                raise ValueError(f"Line {lineno}: WAIT polarity must be 0 or 1")
            if not (0 <= pin <= 15):
                raise ValueError(f"Line {lineno}: WAIT pin out of range (0..15): {pin}")
            payload = (pol << 7) | pin

        elif mnemonic == "JMP":
            if len(args) == 1:
                cond_name, target = "ALWAYS", args[0]
            elif len(args) == 2:
                cond_name, target = args[0].upper(), args[1]
            else:
                raise ValueError(f"Line {lineno}: JMP expects 'JMP [cond,] label'")
            cond = JMP_COND.get(cond_name)
            if cond is None:
                raise ValueError(f"Line {lineno}: invalid JMP condition '{cond_name}'")
            if target in labels:
                target_addr = labels[target]
            else:
                target_addr = parse_int(target)
            if not (0 <= target_addr <= 31):
                raise ValueError(f"Line {lineno}: JMP target out of range (0..31): {target_addr}")
            payload = (cond << 5) | target_addr

        elif mnemonic == "MOV":
            if len(args) != 2:
                raise ValueError(f"Line {lineno}: MOV expects 'MOV dst, src'")
            dst_name = args[0].upper()
            src_raw = args[1].upper()
            inv = 1 if src_raw.startswith("~") else 0
            src_name = src_raw[1:] if inv else src_raw
            dst = MOV_REG.get(dst_name)
            src = MOV_REG.get(src_name)
            if dst is None or dst == 5:
                raise ValueError(f"Line {lineno}: invalid MOV dst '{args[0]}'")
            if src is None:
                raise ValueError(f"Line {lineno}: invalid MOV src '{args[1]}'")
            payload = (dst << 5) | (inv << 3) | src

        word = (op << 13) | (delay << 8) | payload
        program.append((word, text))

    return program


DEMO_UART_TX = """\
; Minimal UART TX (8x oversampled clock divider)
    SET PINS, 1  [7]  ; Drive TX idle high before starting
loop:
    PULL              ; Fetch next byte into OSR
    SET X, 7          ; 8 data bits (7 down to 0)
    SET PINS, 0  [7]  ; Start bit (low) for 8 cycles
bitloop:
    OUT PINS, 1  [6]  ; Shift 1 LSB to TX pin, hold 7 cycles (+1 JMP = 8)
    JMP X--, bitloop  ; Loop 8 times
    SET PINS, 1  [7]  ; Stop bit (high) for 8 cycles
    JMP loop          ; Wait for next byte
"""


def main() -> None:
    if len(sys.argv) > 1:
        in_path = Path(sys.argv[1])
        source = in_path.read_text(encoding="utf-8")
    else:
        source = DEMO_UART_TX

    program = assemble(source)
    print("Addr | Hex    | Binary              | Source")
    print("-----+--------+---------------------+----------------------------")
    for addr, (word, text) in enumerate(program):
        print(f" {addr:02d}  | 0x{word:04X} | {word:016b}    | {text}")

    if len(sys.argv) > 2:
        out_path = Path(sys.argv[2])
        out_path.write_text("\n".join(f"{w:04x}" for w, _ in program) + "\n", encoding="utf-8")
        print(f"\nWrote {len(program)} instructions to {out_path}")


if __name__ == "__main__":
    main()
