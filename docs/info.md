<!---

This file is used to generate your project datasheet. Please fill in the information below and delete any unused
sections.

You can also include images in this folder and reference them in the markdown. Each image must be less than
512 kb in size, and the combined size of all images must be less than 1 MB.
-->

## How it works

A programmable protocol engine in the style of the RP2040 PIO: a small core runs a program that toggles,
samples and shifts pins with cycle-accurate timing, so serial protocols such as UART, SPI and I2C are
implemented in software rather than as fixed hardware peripherals. The program can be reloaded after
fabrication.

This design is under development. The current build (Checkpoint 1) is a fixed UART transmitter that
sends `Hello\r\n` in a loop on `uo[4]` (8N1, LSB first). The baud divisor is held in a register, so it
can be changed at runtime. Frames are sent back to back, exactly 10 bit periods apart.

| `ui[1:0]` | Divisor (clocks/bit) | Baud at 50 MHz |
|---|---|---|
| 0 | 434 | 115200 |
| 1 | 217 | 230400 |
| 2 | 868 | 57600 |
| 3 | 5208 | 9600 |

At any other clock frequency the baud rate is `f_clk / divisor`. A divisor change takes effect from the
next frame, never mid-frame.

## How to test

1. Clock the design at 50 MHz and pulse `rst_n` low.
2. Connect a USB-UART adapter (or the demo board's RP2350) to `uo[4]` (TX), 8N1.
3. Set `ui[1:0]` to pick the baud rate (0 = 115200), then set `ui[2]` (TX_EN) high.
4. The terminal shows `Hello` repeating, one per line. Pull `ui[2]` low to stop. The byte in progress
   finishes, and the next enable starts again from `H`.

`ui[3]` (UART RX) is reserved and not used yet.

## External hardware

A USB-UART adapter, or the RP2350 on the Tiny Tapeout demo board, to talk to the UART pins.
