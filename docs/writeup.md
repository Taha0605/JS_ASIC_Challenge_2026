# Protocol Emulator: Design and Verification Write-up

*Work in progress. This document grows with each checkpoint.*

## Checkpoint 1: hard-wired UART TX (stepping stone)

Before building the programmable core, a fixed-function UART transmitter proves the I/O path,
the reset/clocking conventions, and the verification flow, from RTL through to gate level.

### Modules

| Module | Role |
|---|---|
| `uart_tx` | 8N1 transmitter. Runtime `div` input (clocks per bit), latched once per frame. A `start`/`busy` handshake allows back-to-back frames |
| `hello_seq` | Message ROM plus sequencer. Feeds `Hello\r\n` to `uart_tx` while enabled |
| `tt_um_taha0605_protoemu` | Top level. Two-flop synchronizer on `ui_in[2:0]`, baud divisor register, pin mapping |

Design notes:

- **Back-to-back frames.** `busy` drops in the last cycle of the stop bit, and the transmitter can
  accept the next byte in that same cycle. Consecutive start bits are therefore exactly `10 * div` cycles
  apart. An earlier version left one idle cycle between frames, and the frame-spacing test caught it.
- **Enable vs. divisor ordering.** `TX_EN` is delayed one cycle after the synchronizer, so that a baud
  select applied at the same time as the enable is already in `baud_div` when the first frame starts.
  Without this, the first byte went out at the previous rate (also caught by the tests).
- **Input synchronizer.** `ui_in` is asynchronous to `clk`, so it passes through two flops before use
  to contain metastability.

### Verification (cocotb + Icarus, `test/test.py`)

All tests drive and observe only top-level pins, so the same file runs on the gate-level netlist.

| Test | Checks |
|---|---|
| `test_idle_when_disabled` | TX stays high with `TX_EN` low. Unused outputs are 0 |
| `test_hello_div434` / `test_hello_div217` | Two full messages decoded by centre-sampling. Stop bits checked. Start bits exactly `10*div` cycles apart. Every TX edge lies on the `div`-cycle bit grid |
| `test_baud_change_between_frames` | Divisor switched mid-frame: the frame in flight finishes at the old rate, and the rest arrive at the new one |
| `test_disable_restarts_message` | Disabling mid-frame finishes that frame, then the line idles. Re-enabling restarts at `H` |

## Use of AI assistance

- **Checkpoint 1:** Claude (Anthropic, via Claude Code) wrote the first drafts of `uart_tx.v`, `hello_seq.v`,
  the top-level wiring, and the cocotb tests, from the project roadmap. It also ran lint and simulation.
  The two RTL bugs above were found by its own tests and fixed in the same session. The author is reviewing the
  design and results.
- **Checkpoint 3 planning:** Claude drafted `docs/isa.md` (architecture, ISA encoding, register map,
  example programs) and the matching ROADMAP update, from a design discussion with the author. The
  architecture choice (identical PIO-style engines rather than per-category hardware) came out of that
  discussion.
