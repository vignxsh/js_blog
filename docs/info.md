## How it works

This project is a general-purpose, 16-bit programmable protocol emulator ASIC inspired by RP2040 PIO state machines. Instead of fixed-function peripherals, it executes small pin-toggling programs loaded after reset so the same silicon can emulate UART, SPI, I2C, or custom bit-banged protocols.

Key components:
- **32 × 16-bit Instruction Memory:** Stores up to 32 instructions (`SET`, `OUT`, `IN`, `PULL`, `PUSH`, `WAIT`, `JMP`, `MOV`), each with a built-in 5-bit post-execution cycle delay (`0–31`).
- **4-bit Nibble Host Interface (`ui_in`):** Loads instructions, pushes TX bytes, and configures the 8-bit clock divider:
  - `ui_in[7]`: `run_en` (`1` = run state machine, `0` = pause for loading)
  - `ui_in[6]`: `wr_stb` (rising-edge write strobe)
  - `ui_in[5:4]`: Command (`00` = load instruction, `01` = push TX byte, `10` = set clock divider, `11` = soft reset PC & loader)
  - `ui_in[3:0]`: 4-bit data nibble (MSB-first)
- **TX/RX FIFOs & Bidirectional I/O:** 4-entry byte FIFOs feed the output/input shift registers (`OSR`/`ISR`), while `uo_out` and `uio_out` drive protocol signals and `uio_oe` controls open-drain/bidirectional direction (`PINDIRS`).

## How to test

1. Assemble a protocol program (such as the built-in UART TX example in `assembler.py`) into 16-bit machine words.
2. Reset the chip (`rst_n = 0` then `1`) with `run_en = 0`.
3. Use the `ui_in` nibble interface to set the clock divider (`cmd = 10`), load the assembled instructions (`cmd = 00`), and push test bytes into the TX FIFO (`cmd = 01`).
4. Set `ui_in[7] = 1` (`run_en = 1`) and observe the generated protocol waveform on `uo_out[0]` (or run the automated `cocotb` simulation via `cd test && make -B`).

## External hardware

No external hardware is required for basic UART/SPI testing. For open-drain protocols such as I2C, connect external pull-up resistors (e.g., 4.7 kΩ to 3.3V) on a Tiny Tapeout Pmod.
