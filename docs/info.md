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

This design is under development. The first milestone is a UART transmitter on `uo[4]`, with the baud
divisor held in a register so it can be changed at runtime.

## How to test

Connect a USB-UART adapter (or the demo board's RP2350) to `uo[4]` (TX) and `ui[3]` (RX), 8N1. The baud
rate is the clock frequency divided by the divisor register. Full test instructions will be added as the
programmable core is completed.

## External hardware

A USB-UART adapter, or the RP2350 on the Tiny Tapeout demo board, to talk to the UART pins.
