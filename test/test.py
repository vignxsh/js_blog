import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, Timer

# Allow importing assembler.py from repo root or parent directory
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from assembler import DEMO_UART_TX, assemble  # noqa: E402

CLK_PERIOD_NS = 20  # 50 MHz
CLK_DIV_MAX = 9     # 10 clocks per state-machine tick (200 ns/tick)
TICKS_PER_BIT = 8
BIT_TIME_NS = CLK_PERIOD_NS * (CLK_DIV_MAX + 1) * TICKS_PER_BIT  # 1600 ns

CMD_LOAD_INSTR = 0b00
CMD_PUSH_TX    = 0b01
CMD_SET_DIV    = 0b10
CMD_SOFT_RST   = 0b11


async def send_nibble(dut, run_en: int, cmd: int, nibble: int) -> None:
    base = ((run_en & 1) << 7) | ((cmd & 0x3) << 4) | (nibble & 0xF)
    dut.ui_in.value = base
    await ClockCycles(dut.clk, 1)
    dut.ui_in.value = base | (1 << 6)  # wr_stb = 1 (rising edge)
    await ClockCycles(dut.clk, 1)
    dut.ui_in.value = base             # wr_stb = 0
    await ClockCycles(dut.clk, 1)


async def load_program(dut, program: list[tuple[int, str]]) -> None:
    await send_nibble(dut, 0, CMD_SOFT_RST, 0)
    for word, _ in program:
        for shift in (12, 8, 4, 0):
            await send_nibble(dut, 0, CMD_LOAD_INSTR, (word >> shift) & 0xF)


async def set_clock_divider(dut, div_max: int) -> None:
    await send_nibble(dut, 0, CMD_SET_DIV, (div_max >> 4) & 0xF)
    await send_nibble(dut, 0, CMD_SET_DIV, div_max & 0xF)


async def push_tx_byte(dut, byte_val: int, run_en: int = 1) -> None:
    await send_nibble(dut, run_en, CMD_PUSH_TX, (byte_val >> 4) & 0xF)
    await send_nibble(dut, run_en, CMD_PUSH_TX, byte_val & 0xF)


async def read_uart_byte(tx_sig, bit_time_ns: int) -> int:
    await FallingEdge(tx_sig)
    await Timer(bit_time_ns // 2, unit="ns")
    assert int(tx_sig.value) == 0, "UART start bit must be low"

    value = 0
    for bit_idx in range(8):
        await Timer(bit_time_ns, unit="ns")
        value |= int(tx_sig.value) << bit_idx

    await Timer(bit_time_ns, unit="ns")
    assert int(tx_sig.value) == 1, "UART stop bit must be high"
    return value


@cocotb.test()
async def test_uart_tx_firmware(dut):
    """Load assembled UART TX firmware, push 'Hi!', and decode serial output."""
    clock = Clock(dut.clk, CLK_PERIOD_NS, unit="ns")
    cocotb.start_soon(clock.start())

    dut.ena.value = 1
    dut.ui_in.value = 0
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 5)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 2)

    program = assemble(DEMO_UART_TX)
    await set_clock_divider(dut, CLK_DIV_MAX)
    await load_program(dut, program)

    # Pre-load 'H', 'i', '!' into TX FIFO while paused, then start engine
    message = b"Hi!"
    for b in message:
        await push_tx_byte(dut, b, run_en=0)

    # Start running (ui_in[7] = 1)
    dut.ui_in.value = 1 << 7

    received = bytes([await read_uart_byte(dut.uart_tx, BIT_TIME_NS) for _ in message])
    assert received == message, f"Expected {message!r}, got {received!r}"
