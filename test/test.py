# SPDX-FileCopyrightText: © 2026 Taha Raja
# SPDX-License-Identifier: Apache-2.0
#
# Checkpoint 1 tests: the top level sends "Hello\r\n" in a loop on uo_out[4]
# (8N1, LSB first) at a baud divisor picked by ui_in[1:0], enabled by
# ui_in[2]. The tests only touch top-level pins, so they run unchanged on
# the gate-level netlist (make GATES=yes).

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, Timer, with_timeout
from cocotb.utils import get_sim_time

CLK_NS = 20  # 50 MHz, matches clock_hz in info.yaml


def now_ps():
    """Current sim time as an integer (get_sim_time returns a float)."""
    return round(get_sim_time("ps"))
MSG = b"Hello\r\n"

# ui_in[1:0] -> divisor (clock cycles per bit). Must match the RTL table.
BAUD_DIV = {0: 434, 1: 217, 2: 868, 3: 5208}
TX_EN = 1 << 2


async def reset(dut, ui=0):
    """Start the clock, hold reset for 10 cycles with `ui` applied, release."""
    cocotb.start_soon(Clock(dut.clk, CLK_NS, unit="ns").start())
    dut.ena.value = 1
    dut.ui_in.value = ui
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    assert dut.tx_pin.value == 1, "TX must idle high during reset"
    dut.rst_n.value = 1


async def recv_byte(dut, div, timeout_bits=20):
    """Decode one 8N1 frame by sampling at each bit centre.

    Returns (byte, time of the start-bit falling edge in ps).
    """
    bit_ns = div * CLK_NS
    await with_timeout(FallingEdge(dut.tx_pin), timeout_bits * bit_ns, "ns")
    t0 = now_ps()

    await Timer(bit_ns // 2, unit="ns")
    assert dut.tx_pin.value == 0, f"start bit glitched (t={t0} ns)"

    value = 0
    for i in range(8):
        await Timer(bit_ns, unit="ns")
        value |= int(dut.tx_pin.value) << i

    await Timer(bit_ns, unit="ns")
    assert dut.tx_pin.value == 1, f"framing error: stop bit low (byte 0x{value:02x})"
    return value, t0


class EdgeLogger:
    """Records the time of every TX transition, to check bit timing exactly."""

    def __init__(self, dut):
        self.times = []
        self._task = cocotb.start_soon(self._run(dut))

    async def _run(self, dut):
        while True:
            await dut.tx_pin.value_change
            self.times.append(now_ps())

    def stop(self):
        self._task.cancel()


def check_edges_on_bit_grid(edges, div):
    """Every transition must land exactly on a bit boundary of the first one."""
    bit_ps = div * CLK_NS * 1000
    t0 = edges[0]
    for t in edges:
        assert (t - t0) % bit_ps == 0, (
            f"edge at {t} ps is {(t - t0) % bit_ps} ps off the {div}-cycle bit grid"
        )


async def check_hello(dut, sel, messages=2):
    await reset(dut, ui=TX_EN | sel)
    div = BAUD_DIV[sel]
    log = EdgeLogger(dut)

    got = bytearray()
    starts = []
    for _ in range(messages * len(MSG)):
        b, t = await recv_byte(dut, div)
        got.append(b)
        starts.append(t)
    log.stop()

    dut._log.info(f"div={div}: received {bytes(got)!r}")
    assert bytes(got) == MSG * messages

    # Frames are sent back-to-back: each start bit begins exactly 10 bits
    # after the previous one.
    frame_ps = 10 * div * CLK_NS * 1000
    for a, b in zip(starts, starts[1:]):
        assert b - a == frame_ps, f"frame spacing {b - a} ps, expected {frame_ps} ps"

    check_edges_on_bit_grid(log.times, div)


@cocotb.test()
async def test_idle_when_disabled(dut):
    """With TX_EN low, the line stays high and never sends."""
    await reset(dut, ui=0)
    for _ in range(3 * 10 * BAUD_DIV[0] // 100):
        await ClockCycles(dut.clk, 100)
        assert dut.tx_pin.value == 1, "TX left idle while disabled"
    assert dut.uio_oe.value == 0
    assert dut.uio_out.value == 0


@cocotb.test()
async def test_hello_div434(dut):
    """'Hello\\r\\n' x2 at divisor 434 (115200 baud at 50 MHz)."""
    await check_hello(dut, sel=0)


@cocotb.test()
async def test_hello_div217(dut):
    """'Hello\\r\\n' x2 at divisor 217 (230400 baud at 50 MHz)."""
    await check_hello(dut, sel=1)


@cocotb.test()
async def test_baud_change_between_frames(dut):
    """Changing the divisor mid-frame only affects the following frames."""
    await reset(dut, ui=TX_EN | 0)

    old, new = BAUD_DIV[0], BAUD_DIV[1]

    async def switch_mid_frame():
        await FallingEdge(dut.tx_pin)
        await Timer(3 * old * CLK_NS + old * CLK_NS // 2, unit="ns")  # mid D2
        dut.ui_in.value = TX_EN | 1

    cocotb.start_soon(switch_mid_frame())

    # The frame in flight ('H') must finish at the old rate...
    b0, _ = await recv_byte(dut, old)
    assert b0 == MSG[0], f"first frame 0x{b0:02x}, expected 'H'"

    # ...and the rest of the message must arrive at the new rate.
    got = bytearray()
    for _ in range(len(MSG) - 1):
        b, _ = await recv_byte(dut, new)
        got.append(b)
    dut._log.info(f"after switch: {bytes(got)!r}")
    assert bytes(got) == MSG[1:]


@cocotb.test()
async def test_disable_restarts_message(dut):
    """Dropping TX_EN finishes the current frame, then the line idles.
    Re-enabling starts again from 'H'."""
    await reset(dut, ui=TX_EN | 1)
    div = BAUD_DIV[1]

    b0, _ = await recv_byte(dut, div)
    assert b0 == MSG[0]
    # Disable halfway through the second frame ('e').
    await with_timeout(FallingEdge(dut.tx_pin), 20 * div * CLK_NS, "ns")
    await Timer(5 * div * CLK_NS, unit="ns")
    dut.ui_in.value = 1  # TX_EN low

    # Frame in flight completes: line is high after its stop bit and stays high.
    await Timer(6 * div * CLK_NS, unit="ns")
    for _ in range(3 * 10 * div // 100):
        await ClockCycles(dut.clk, 100)
        assert dut.tx_pin.value == 1, "TX sent while disabled"

    dut.ui_in.value = TX_EN | 1
    got = bytearray()
    for _ in range(len(MSG)):
        b, _ = await recv_byte(dut, div)
        got.append(b)
    assert bytes(got) == MSG, f"after re-enable got {bytes(got)!r}"
