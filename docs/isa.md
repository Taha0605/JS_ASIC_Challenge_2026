# Protocol Engine: Architecture and Instruction Set

**Status: draft v0.1 (2026-12-24).** Nothing here is frozen until Checkpoint 3 closes. Open
questions are collected in [§15](#15-open-decisions). Where this document and the RTL disagree, the RTL
is wrong *or* this document needs updating. Fix one of them, never leave both.

This chip is a **programmable pin engine**. A host microcontroller (the RP2350 on the Tiny Tapeout demo
board) loads small programs into it. Each program wiggles and samples pins with clock-cycle precision, and
that is what implements UART, SPI, I2C, WS2812 and so on. The hardware itself knows nothing about any
protocol.

---

## Contents

1. [ISA basics (read this first)](#1-isa-basics-read-this-first)
2. [Why this architecture](#2-why-this-architecture)
3. [The big picture](#3-the-big-picture)
4. [Pins](#4-pins)
5. [Inside one engine](#5-inside-one-engine)
6. [The instruction set](#6-the-instruction-set)
7. [Encoding quick reference](#7-encoding-quick-reference)
8. [Host interface and register map](#8-host-interface-and-register-map)
9. [Example programs](#9-example-programs)
10. [What protocols this can do](#10-what-protocols-this-can-do)
11. [Extensions (stretch goals)](#11-extensions-stretch-goals)
12. [Limits and gotchas](#12-limits-and-gotchas)
13. [Hardware blocks and area estimate](#13-hardware-blocks-and-area-estimate)
14. [Relation to the RP2040 PIO](#14-relation-to-the-rp2040-pio)
15. [Open decisions](#15-open-decisions)

---

## 1. ISA basics (read this first)

An **ISA (Instruction Set Architecture)** is the contract between hardware and software. It lists every
command the hardware understands, what each one does, and exactly how each is written as bits. Software
people write programs against the ISA, and hardware people build something that obeys it. Once both sides
agree on this document, they can work independently.

Think of the engine as a very fast, very literal cook following a recipe card:

| Term | Meaning | Recipe analogy |
|---|---|---|
| **Instruction** | One command, e.g. "set pin 3 high" | One line of the recipe |
| **Program** | A list of instructions stored in memory | The whole recipe card |
| **Opcode** | The part of an instruction that says *which* command it is (SET, JMP, ...) | The verb: "stir", "bake" |
| **Operand** | The parts that say *what to act on* (which pin, which register, how many bits) | "the eggs", "for 10 minutes" |
| **Immediate** | A number written directly inside the instruction (e.g. the `7` in `set x, 7`) | A quantity printed on the card |
| **Register** | A small storage box inside the engine (here: `X`, `Y`, `ISR`, `OSR`, `PC`) | A bowl on the counter |
| **PC (program counter)** | A register holding the address of the instruction being executed | The cook's finger on the current line |
| **Jump / branch** | An instruction that changes the PC, so execution continues somewhere else | "Go back to step 3" |
| **Encoding** | The exact bit pattern for each instruction. Ours are 16 bits | The recipe written in shorthand |
| **Machine code** | A program as raw numbers, e.g. `0xE027` | The shorthand card |
| **Assembly** | The same program in human-readable text, e.g. `set x, 7` | The card in plain English |
| **Assembler** | A tool (`sw/asm.py`) that translates assembly into machine code | A translator |
| **Clock cycle** | One tick of the chip's clock (20 ns at 50 MHz) | One tick of the kitchen timer |
| **Stall** | The engine waits on an instruction until a condition becomes true | "Wait until the water boils" |
| **FIFO** | First-in, first-out queue that carries data between host and engine | A conveyor belt between kitchen and dining room |
| **Shift register** | A register that pushes bits out (or in) one or more at a time | Slicing a loaf one slice at a time |

How a program runs, in one sentence: on every step, the engine reads the instruction at address `PC`,
does what it says, then moves `PC` to the next instruction (or wherever a jump says).

```mermaid
flowchart LR
    F[Fetch<br/>read instruction at PC] --> D[Decode<br/>split the 16 bits<br/>into opcode + operands]
    D --> E[Execute<br/>drive pins, shift bits,<br/>compare, jump...]
    E --> N[Next PC<br/>PC+1, jump target,<br/>or wrap]
    N --> F
```

### Why a *special-purpose* ISA?

A general CPU (like a RISC-V or an Arduino) needs several instructions per bit ("load byte, mask bit,
shift, write pin, loop"), and its timing depends on which branches it takes. Our instructions are designed
so that **one instruction moves one or more bits, and every instruction takes a known, fixed time**. That
is what lets a few hundred bytes of program produce exact protocol timing.

---

## 2. Why this architecture

Three options were considered:

| Option | Reprogrammable? | Exact timing? | Verdict |
|---|---|---|---|
| Fixed UART/SPI/I2C blocks, selectable by a register | No. Only the protocols you built | Yes | Fails the competition's main criterion (protocols it *wasn't* designed for) |
| Separate engines per protocol *category* (sync / async / half-duplex ...) | Partly | Yes | Still fixed-function, one level up. Protocols that mix categories don't fit |
| General-purpose tiny CPU that bit-bangs pins | Yes | **No**. Timing depends on code path, and it takes many cycles per bit | Too slow and jittery for SPI/USB-class timing |
| **Several identical, specialised pin engines** (chosen) | Yes | Yes. Every instruction is 1 tick plus an explicit delay | Categories become *programs*, not hardware |

The protocol "categories" (synchronous vs. asynchronous, master vs. slave, half vs. full duplex,
single vs. multi-drop) are **not** separate hardware here. Each one is covered by a general feature that
every engine has. [§10](#10-what-protocols-this-can-do) maps each category to the feature that covers it.

---

## 3. The big picture

```mermaid
flowchart LR
    HOST[Host MCU<br/>RP2350] <-->|SPI: load programs,<br/>config, FIFO data| HIF[Host interface<br/>pe_host_spi + pe_regs]
    HIF --> IMEM[(Instruction memory<br/>32 x 16-bit, shared)]
    HIF <--> FIFO0[TX/RX FIFOs<br/>engine 0]
    HIF <--> FIFO1[TX/RX FIFOs<br/>engine 1]
    IMEM --> E0[Engine 0]
    IMEM --> E1[Engine 1]
    FIFO0 <--> E0
    FIFO1 <--> E1
    E0 <--> PINS[Pin block<br/>sync inputs, merge outputs]
    E1 <--> PINS
    PINS <--> IO[Chip pins<br/>uio 0-7, uo_out, ui_in]
    E0 <-->|IRQ flags| E1
```

* **Host** (the RP2350) writes programs and configuration over a simple SPI link, then streams data in
  and out through per-engine FIFOs.
* **Instruction memory (IMEM)**: 32 instructions of 16 bits, shared by all engines. Each engine runs
  its own region of it.
* **Engines**: identical. Each has its own PC, registers, clock divider and FIFOs. They run in parallel
  (e.g. one transmits UART while another receives it).
* **Pin block**: every input passes through a 2-flop synchronizer. Outputs from all engines are merged
  per pin.

### Key parameters

| Parameter | Default | Notes |
|---|---|---|
| `N_ENG` | 2 | Number of engines. Raise to 4 if area allows ([§13](#13-hardware-blocks-and-area-estimate)) |
| `IMEM_DEPTH` | 32 | Fixed by the encoding (5-bit jump addresses) |
| Instruction width | 16 bits | |
| `DATA_W` | 32 | Width of X, Y, ISR, OSR, FIFO entries |
| `FIFO_DEPTH` | 4 | Per direction, per engine. May drop to 2 for area |
| Clock | 50 MHz target | `clk` from the demo board. All timing below assumes this |

---

## 4. Pins

### 4.1 One numbering scheme for every pin

Tiny Tapeout gives the project 24 I/O signals: 8 input-only `ui_in`, 8 output-only `uo_out`, and 8
bidirectional `uio`. Programs refer to pins by a single **pin number 0–31**:

| Pin number | Chip signal | Can read? | Can write? | Can change direction? |
|---|---|---|---|---|
| 0–7 | `uio[0..7]` | Yes (`uio_in`) | Yes (`uio_out`) | **Yes** (`uio_oe`) |
| 8–15 | `uo_out[0..7]` | Reads back the value being driven | Yes | No (always output) |
| 16–23 | `ui_in[0..7]` | Yes | No (writes ignored) | No (always input) |
| 24–31 | none | Reads 0 | Ignored | No |

A pin window (e.g. "4 pins starting at `OUT_BASE`") wraps around modulo 32.

### 4.2 Reserved pins

The host link needs 5 signals, so these pins are not available to programs:

| Pin # | Signal | Use |
|---|---|---|
| 16 | `ui_in[0]` | `HOST_SCK`, the SPI clock from the host |
| 17 | `ui_in[1]` | `HOST_COPI`, data host → chip |
| 18 | `ui_in[2]` | `HOST_CS_N`, chip select, active low |
| 8 | `uo_out[0]` | `HOST_CIPO`, data chip → host |
| 9 | `uo_out[1]` | `HOST_IRQ`, high when an unmasked IRQ flag is set ([§8.4](#84-global-registers)) |

Engine writes to pins 8 and 9 are ignored. Engines may *read* pins 16–18 (harmless), though there is
little reason to.

**Free for protocols: 19 pins.** These are 8 bidirectional (0–7), 6 output-only (10–15) and 5 input-only (19–23).

The TT-recommended UART pins are free on purpose: **pin 19 = `ui_in[3]` (RX into chip)** and
**pin 12 = `uo_out[4]` (TX out of chip)**. On the demo board they connect to the RP2350's UART, so a
UART program's output appears directly on the RP2350 console.

### 4.3 Output value vs. direction

Each bidirectional pin (0–7) has **two** bits of state:

* **value**: what to drive (`uio_out`)
* **direction** (`pindir`): 1 = output (drive the value), 0 = input (high-impedance, let someone else drive)

At reset, all values are 0 and all directions are 0 (input). Nothing is driven until a program or the
host says so. This matters because driving a pin that an external device is also driving can damage
both. Pins 10–15 output 0 at reset.

**Open-drain** (needed by I2C, 1-Wire, PS/2, etc.) is a convention on top of this. Leave the value at 0
and control only the direction:

| Want the line to be | Set direction to | Result |
|---|---|---|
| Low | 1 (output) | We drive 0 |
| High | 0 (input) | We let go; an external **pull-up resistor** makes it high |

Since values reset to 0, open-drain works with no setup: just write directions. External pull-ups (e.g.
4.7 kΩ to 3.3 V) are required on the board.

### 4.4 Inputs are synchronised (2 cycles of latency)

Input pins change at arbitrary times relative to `clk`. A flop that samples a signal exactly while it
changes can go *metastable*: stuck between 0 and 1 for a while. Every input therefore passes through two
flops before any engine sees it. Cost: **an engine sees an input change 2 clock cycles (40 ns) late.** This
matters only for very fast synchronous-slave protocols ([§12](#12-limits-and-gotchas)).

### 4.5 Two engines writing the same pin

If several engines write the same pin's value (or direction) in the same clock cycle, the
**highest-numbered engine wins**. If no engine writes a pin, it keeps its previous value. The host can also
write pin values and directions directly ([§8.4](#84-global-registers)). Engine writes take priority over
host writes in the same cycle. Normally you avoid all of this by giving each engine its own pins.

---

## 5. Inside one engine

### 5.1 Registers (the engine's "programmer's model")

| Register | Width | What it is for |
|---|---|---|
| `PC` | 5 | Address of the current instruction (0–31) |
| `X` | 32 | Scratch register, mostly used as a loop counter (`jmp x--`) |
| `Y` | 32 | Second scratch register |
| `OSR` | 32 | **Output Shift Register.** Data waiting to go *out* of pins, shifted out N bits at a time |
| `ISR` | 32 | **Input Shift Register.** Data coming *in* from pins, shifted in N bits at a time |
| OSR count | 6 | How many bits have been shifted out of OSR (0 = full, 32 = empty) |
| ISR count | 6 | How many bits have been shifted into ISR |
| Delay counter | 5 | Counts down extra ticks after an instruction ([§5.3](#53-delay-and-side-set)) |

Plus per-engine **configuration**, written by the host ([§8.5](#85-per-engine-registers)): clock divider,
pin windows, shift directions, wrap addresses.

```mermaid
flowchart LR
    TXF[TX FIFO<br/>from host] -->|PULL| OSR[OSR]
    OSR -->|OUT n| DST[pins / pindirs /<br/>X / Y / PC / ISR]
    SRC[pins / X / Y / ISR / OSR / zeros] -->|IN n| ISR[ISR]
    ISR -->|PUSH| RXF[RX FIFO<br/>to host]
    X[X] <--> MOV{{MOV / SET / JMP x--}}
    Y[Y] <--> MOV
```

### 5.2 Ticks and the clock divider

The engine does not necessarily run on every clock cycle. Each engine has a 16-bit **clock divider**
`CLKDIV`: the engine takes one **tick** every `CLKDIV` clock cycles (`CLKDIV = 0` behaves like 1, i.e. every cycle).
Everything a program does (instructions, delays) is counted in ticks.

```
tick length = CLKDIV / f_clk          e.g. CLKDIV = 54 at 50 MHz → 1.08 µs per tick
```

Slowing the ticks is how one program serves many speeds: the same UART program runs at 9600 or 115200
baud depending only on `CLKDIV`.

**On every tick**, the engine does exactly this:

1. If the delay counter is not zero: decrement it and do nothing else.
2. Otherwise, take the current instruction (from `IMEM[PC]`, or an instruction the host injected, see
   `INSTR` in [§8.5](#85-per-engine-registers)).
3. If side-set is configured, drive the side-set pins now ([§5.3](#53-delay-and-side-set)).
4. Try to execute it. If it cannot finish yet (e.g. waiting for a pin, FIFO empty), it **stalls**: stay
   on the same instruction and try again next tick.
5. When it finishes, choose the next PC ([§5.4](#54-wrap-free-loops)) and load the delay counter from the
   instruction's delay field.

So **every instruction takes exactly 1 tick + its delay**, unless it stalls. Because of this rule you can
count ticks on paper and know exactly when each pin changes.

Pin outputs are registered: a pin changes right after the clock edge at the end of the tick that wrote it.

### 5.3 Delay and side-set

Bits [12:8] of every instruction form a 5-bit field shared between two features:

* **Delay `[n]`**: after the instruction completes, wait `n` extra ticks. Lets you stretch a pin state
  without spending extra instructions.
* **Side-set `side v`**: drive up to 3 pins to value `v` *at the same time* as the instruction does its main
  job. This is how a program toggles a clock pin while shifting data, in one instruction.

The host chooses how many bits go to side-set with `SIDE_COUNT` (0–3). Side-set takes the **top** bits of
the field and the delay gets the rest:

| `SIDE_COUNT` | Side-set pins | Max delay |
|---|---|---|
| 0 | none | 31 |
| 1 | 1 | 15 |
| 2 | 2 | 7 |
| 3 | 3 | 3 |

When `SIDE_COUNT > 0`, **every** instruction drives the side-set pins, so the assembler requires a
`side` value on each one. Side-set is applied when the instruction *starts*, even if it then stalls. This
is deliberate and useful: a stalled `out` with `side 0` holds an SPI clock low while waiting for data.

If `SIDE_PINDIR = 1`, side-set writes pin **directions** instead of values. That gives an open-drain clock
(I2C SCL).

### 5.4 Wrap: free loops

Most protocol programs are one big loop. Rather than spending an instruction (and a tick) on
`jmp start` at the end, each engine has two config fields, `WRAP_TOP` and `WRAP_BOTTOM`:

```
next PC =  jump target              if the instruction is a jump that was taken
           WRAP_BOTTOM              else if PC == WRAP_TOP
           PC + 1 (mod 32)          otherwise
```

In assembly you mark these with `.wrap_target` (bottom) and `.wrap` (top).

### 5.5 Shift registers and FIFOs, step by step

**Output path** (host → pins):

1. Host writes a 32-bit word into the engine's **TX FIFO**.
2. `pull` moves the oldest FIFO word into `OSR` (OSR count = 0, "full").
3. `out pins, n` takes `n` bits from `OSR` and puts them on pins `OUT_BASE ... OUT_BASE+n-1` (bit 0 →
   `OUT_BASE`). Only pins inside the `OUT_COUNT` window are affected. OSR count increases by `n`.

Which end the bits come from depends on `OUT_SHIFT_RIGHT`:

| `OUT_SHIFT_RIGHT` | Bits leave from | Use for | Where to put the data |
|---|---|---|---|
| 1 | LSB (bit 0) first | **LSB-first** protocols (UART, 1-Wire) | Right-justified, as normal: `0x000000AB` |
| 0 | MSB (bit 31) first | **MSB-first** protocols (SPI, I2C, WS2812) | Left-justify: an 8-bit value goes in as `value << 24` |

**Input path** (pins → host): `in pins, n` shifts `n` bits from pins `IN_BASE...` into `ISR`. `push`
moves `ISR` into the **RX FIFO** and clears it. The host reads the RX FIFO.

| `IN_SHIFT_RIGHT` | New bits enter at | An 8-bit value ends up in |
|---|---|---|
| 0 | the LSB end (shifts left) | `ISR[7:0]` |
| 1 | the MSB end (shifts right) | `ISR[31:24]` (host shifts right by 24) |

**Automatic pull/push.** With `AUTOPULL = 1`, an `out` that finds OSR count ≥ `PULL_THRESH` refills OSR
from the TX FIFO first, at no extra tick cost. If the FIFO is empty, it stalls. With `AUTOPUSH = 1`, an
`in` that makes ISR count ≥ `PUSH_THRESH` pushes ISR to the RX FIFO immediately. If the FIFO is full, it
stalls. Thresholds are 5 bits, and 0 means 32. With these on, a loop never needs explicit `pull`/`push`,
which saves instructions and ticks.

**Worked example.** SPI byte `0xA5` (1010 0101), MSB-first, `OUT_SHIFT_RIGHT = 0`, `PULL_THRESH = 8`:

```
host writes 0xA5000000 → TX FIFO
autopull:   OSR = 1010_0101_0000_...   count 0
out pins,1  → pin = 1  OSR = 0100_101..  count 1
out pins,1  → pin = 0  OSR = 1001_01..   count 2
...         (8 times: 1,0,1,0,0,1,0,1)
count 8 ≥ PULL_THRESH → next out autopulls the next word (or stalls)
```

---

## 6. The instruction set

Eight instructions. Every instruction is **16 bits**:

```
 15  14  13 | 12  11  10   9   8 |  7   6   5   4   3   2   1   0
   OPCODE   |  DELAY / SIDE-SET  |        operands (per opcode)
```

Syntax in this document and in the assembler:

```
label:
    opcode operands   side <v>   [<delay>]   ; comment
```

### 6.1 `JMP`: go to another instruction (maybe)

```
jmp [cond] target
```

If the condition is true, set `PC = target`. Otherwise continue to the next instruction. The delay applies
either way.

| `cond` field [7:5] | Syntax | Jumps when | Side effect |
|---|---|---|---|
| 000 | `jmp label` | always | |
| 001 | `jmp !x label` | X == 0 | |
| 010 | `jmp x-- label` | X != 0 (checked **before** decrementing) | X = X − 1, always |
| 011 | `jmp !y label` | Y == 0 | |
| 100 | `jmp y-- label` | Y != 0 (before decrementing) | Y = Y − 1, always |
| 101 | `jmp x!=y label` | X != Y | |
| 110 | `jmp pin label` | the pin selected by `JMP_PIN` is 1 | |
| 111 | `jmp !osre label` | OSR is **not** empty (count < `PULL_THRESH`) | |

Bits [4:0] = target address (0–31).

**Loop counting:** `set x, 7` followed by a loop ending in `jmp x-- loop` runs the loop body **8 times**
(X goes 7,6,...,0, and the jump is skipped only when X was already 0).

### 6.2 `WAIT`: stall until something is true

```
wait <polarity> gpio <n>     ; absolute pin number n
wait <polarity> pin  <n>     ; pin IN_BASE + n
wait <polarity> irq  <n>     ; IRQ flag n
```

Stalls until the selected signal equals `polarity` (0 or 1). `wait 1 irq n` also **clears** flag `n` when it
completes (so two engines can hand off a token).

| Field | Bits | Values |
|---|---|---|
| polarity | [7] | 0 / 1 |
| source | [6:5] | 00 = gpio (absolute), 01 = pin (relative to `IN_BASE`), 10 = irq, 11 = reserved |
| index | [4:0] | pin number 0–31, or IRQ flag 0–7 |

Waiting for an **edge** is two waits: `wait 1 pin 0` then `wait 0 pin 0` catches a falling edge.

### 6.3 `IN`: shift bits into ISR

```
in <source>, <bitcount>       ; bitcount 1..32
```

Shift `bitcount` bits from `source` into `ISR` (direction per `IN_SHIFT_RIGHT`). Increase ISR count. Autopush
may then happen ([§5.5](#55-shift-registers-and-fifos-step-by-step)).

| source [7:5] | Name | Bits taken from |
|---|---|---|
| 000 | `pins` | pins `IN_BASE`, `IN_BASE+1`, ... (bit 0 = `IN_BASE`) |
| 001 | `x` | low bits of X |
| 010 | `y` | low bits of Y |
| 011 | `null` | zeros (useful for padding) |
| 100, 101 | reserved | |
| 110 | `isr` | ISR itself |
| 111 | `osr` | OSR |

Bits [4:0] = bit count. **0 encodes 32.**

### 6.4 `OUT`: shift bits out of OSR

```
out <destination>, <bitcount>   ; bitcount 1..32
```

Take `bitcount` bits from `OSR` (direction per `OUT_SHIFT_RIGHT`) and write them to `destination`. Increase
OSR count. Autopull may refill OSR first ([§5.5](#55-shift-registers-and-fifos-step-by-step)).

| destination [7:5] | Name | Effect |
|---|---|---|
| 000 | `pins` | pins `OUT_BASE ...` (within `OUT_COUNT`) |
| 001 | `x` | X = the bits (zero-extended) |
| 010 | `y` | Y = the bits |
| 011 | `null` | discard (skip bits) |
| 100 | `pindirs` | directions of pins `OUT_BASE ...` |
| 101 | `pc` | jump to the address in the bits (computed jump / jump table) |
| 110 | `isr` | ISR = the bits, ISR count = bitcount |
| 111 | reserved | |

Bits [4:0] = bit count, 0 encodes 32.

### 6.5 `PUSH` / `PULL`: move data between shift registers and FIFOs

```
push [iffull] [block|noblock]
pull [ifempty] [block|noblock]
```

* `push`: copy ISR to the RX FIFO, then clear ISR (count = 0).
  * `iffull`: only push if ISR count ≥ `PUSH_THRESH`. Otherwise do nothing.
  * `block` (default): if the RX FIFO is full, stall. `noblock`: if full, drop the data and set the
    engine's overflow flag ([§8.5](#85-per-engine-registers)).
* `pull`: load OSR from the TX FIFO (OSR count = 0).
  * `ifempty`: only pull if OSR count ≥ `PULL_THRESH`.
  * `block` (default): if the TX FIFO is empty, stall. `noblock`: if empty, copy X into OSR instead.
    That gives "repeat the last value" behaviour if you keep the last word in X.

| Bit | [7] | [6] | [5] | [4:0] |
|---|---|---|---|---|
| PUSH | 0 | iffull | block | 00000 |
| PULL | 1 | ifempty | block | 00000 |

### 6.6 `MOV`: copy between registers (with optional invert / reverse)

```
mov <destination>, [op]<source>      ; op: none, ~ (invert), :: (bit-reverse)
```

| Field | Bits | Values |
|---|---|---|
| destination | [7:5] | 000 `pins` (OUT window), 001 `x`, 010 `y`, 011 `crc` (extension, [§11](#11-extensions-stretch-goals)), 100 `pindirs` (OUT window), 101 `pc`, 110 `isr`, 111 `osr` |
| op | [4:3] | 00 none, 01 invert (`~`), 10 bit-reverse (`::`), 11 reserved |
| source | [2:0] | 000 `pins` (from `IN_BASE`), 001 `x`, 010 `y`, 011 `null` (zero), 100 `crc` (extension, reads 0 if absent), 101 `status`, 110 `isr`, 111 `osr` |

* `mov isr, ...` sets ISR count to 0. `mov osr, ...` sets OSR count to 0 (full).
* `status` = all ones if this engine's TX FIFO is empty, else all zeros. Use with `jmp !x` to branch on "no
  more data".
* `mov x, ~x` inverts X. `mov osr, ::osr` reverses OSR's bit order (converts MSB-first ↔ LSB-first).
* **`nop`** is not a separate instruction. The assembler writes it as `mov y, y`.

### 6.7 `IRQ`: set, clear, or wait on a shared flag

```
irq [set] <n>     ; set flag n (0..7)
irq wait <n>      ; set flag n, then stall until it is cleared (by another engine or the host)
irq clear <n>     ; clear flag n
```

8 flags are shared by all engines and visible to the host. Flags whose `IRQ_MASK` bit is set drive the
`HOST_IRQ` pin high, so the host learns about events without polling. If one engine sets a flag and
another clears it in the same cycle, set wins.

| Bit | [7] | [6] | [5] | [4:3] | [2:0] |
|---|---|---|---|---|---|
| IRQ | 0 | clear | wait | 00 | index |

### 6.8 `SET`: write a small constant

```
set <destination>, <value>     ; value 0..31
```

| destination [7:5] | Name | Effect |
|---|---|---|
| 000 | `pins` | pins `SET_BASE ...` (up to `SET_COUNT` ≤ 5 pins) get the bits of `value` |
| 001 | `x` | X = value (zero-extended) |
| 010 | `y` | Y = value |
| 100 | `pindirs` | directions of pins `SET_BASE ...` |
| others | reserved | |

Bits [4:0] = value.

`SET` exists separately from `OUT` so that a program can control, say, a chip-select pin and a data pin
independently: `SET` uses its own pin window.

### 6.9 Reserved encodings

Any reserved field value executes as a no-op and sets the engine's sticky `ILLEGAL` status bit. Tests
check that bit stays 0, so an assembler or RTL decoding bug shows up immediately.

---

## 7. Encoding quick reference

Each letter is one bit, most significant (bit 15) on the left:

```
          opcode  delay/side  operands
          15..13  12......8   7.......0
JMP        000     DDDDD      CCC AAAAA        C = condition,   A = address
WAIT       001     DDDDD      P SS IIIII       P = polarity,    S = source,   I = index
IN         010     DDDDD      SSS NNNNN        S = source,      N = bit count (0 = 32)
OUT        011     DDDDD      TTT NNNNN        T = destination, N = bit count (0 = 32)
PUSH       100     DDDDD      0 F B 00000      F = iffull,      B = block
PULL       100     DDDDD      1 E B 00000      E = ifempty,     B = block
MOV        101     DDDDD      TTT OO SSS       T = destination, O = op,       S = source
IRQ        110     DDDDD      0 C W 00 III     C = clear,       W = wait,     I = flag index
SET        111     DDDDD      TTT VVVVV        T = destination, V = value
```

`DDDDD` holds side-set (top `SIDE_COUNT` bits) and delay (the rest), see [§5.3](#53-delay-and-side-set).

### Worked encodings

`set x, 7`:

```
opcode SET = 111 | delay 00000 | dest x = 001 | value 7 = 00111
1110 0000 0010 0111  =  0xE027
```

`jmp x-- 3 [6]` (no side-set, so delay uses all 5 bits):

```
opcode JMP = 000 | delay 6 = 00110 | cond x-- = 010 | address 3 = 00011
0000 0110 0100 0011  =  0x0643
```

With `SIDE_COUNT = 1`, `out pins, 1 side 1 [2]` puts side-set in bit 12 and delay in bits 11–8:

```
011 | 1 0010 | 000 | 00001   →   0111 0010 0000 0001  =  0x7201
```

---

## 8. Host interface and register map

### 8.1 Why SPI

The host link has to load programs and move FIFO data. SPI was chosen over UART because:

* It needs no baud-rate agreement: the host supplies the clock. That avoids a chicken-and-egg problem with
  a runtime-configurable divisor.
* It is simple to implement as a slave (a shift register plus a bit counter) and fast. A 32-word program
  loads in well under a millisecond.
* The RP2350 has SPI hardware, and can also bit-bang or use its own PIO on any GPIO.

UART stays free for *programs* (pins 12/19), which is the better demo.

### 8.2 SPI framing

SPI mode 0 (clock idles low; data sampled on the rising edge), MSB first. Requirement:
**`HOST_SCK` ≤ f_clk / 8** (6.25 MHz at 50 MHz). The chip samples `HOST_SCK` through the synchronizer and
needs a few cycles per edge.

One **transaction** = `HOST_CS_N` low, bytes, `HOST_CS_N` high.

```
Write:  [1 byte: 0 | addr(7)] [4 bytes data, MSB first] [4 bytes for addr+1] ...
Read:   [1 byte: 1 | addr(7)] [1 dummy byte] [4 bytes from addr] [4 bytes from addr+1] ...
```

* Bit 7 of the command byte: 0 = write, 1 = read. Bits 6:0 = register address.
* Every register is accessed as 32 bits. Unused bits read 0 and are ignored on write.
* Bursts: the address increments after each word, **except** at the FIFO registers `TXF`/`RXF`, which stay
  put so the host can stream many words into one FIFO.
* The dummy byte after a read command gives the chip time to fetch the register before shifting it out.
* Raising `HOST_CS_N` mid-word discards that partial word.

### 8.3 Address map

| Address | Contents |
|---|---|
| `0x00`–`0x0F` | Global registers |
| `0x10`–`0x17` | Engine 0 |
| `0x18`–`0x1F` | Engine 1 |
| `0x20`–`0x2F` | Engines 2–3 (if `N_ENG = 4`) |
| `0x30`–`0x37` | CRC extension ([§11](#11-extensions-stretch-goals)) |
| `0x40`–`0x5F` | Instruction memory, word 0–31 (bits [15:0]) |

### 8.4 Global registers

| Addr | Name | Access | Fields |
|---|---|---|---|
| `0x00` | `ID` | R | `0x50450001` ("PE", version 1) |
| `0x01` | `CTRL` | R/W | [3:0] `EN`: engine n runs. [7:4] `RESTART`: write 1 to reset engine n's state (self-clearing). [11:8] `DIV_SYNC`: write 1 to restart those engines' dividers together, so they tick in phase |
| `0x02` | `IRQ_FLAGS` | R / W1C | [7:0] flags. Writing 1 to a bit clears it |
| `0x03` | `IRQ_MASK` | R/W | [7:0] which flags drive `HOST_IRQ` |
| `0x04` | `FIFO_STATUS` | R | Per engine n, byte n: [2:0] TX FIFO level, [6:4] RX FIFO level |
| `0x05` | `PINS_IN` | R | Bit p = current (synchronised) value of pin p |
| `0x06` | `PINS_OUT` | R/W | Bit p = output value of pin p (pins 0–15). Writable by the host for setup and debug |
| `0x07` | `PINS_DIR` | R/W | [7:0] directions of pins 0–7 |
| `0x08` | `PARAMS` | R | [3:0] `N_ENG`, [11:4] `IMEM_DEPTH`, [15:12] `FIFO_DEPTH`, [16] CRC present. Lets software adapt to the build |

### 8.5 Per-engine registers

Engine n's base address = `0x10 + 8·n`.

| Offset | Name | Access | Fields |
|---|---|---|---|
| +0 | `TXF` | W | Write a word into the TX FIFO (dropped if full, setting `TXF_OVER`) |
| +1 | `RXF` | R | Read a word from the RX FIFO (returns 0 if empty, setting `RXF_UNDER`) |
| +2 | `CLKDIV` | R/W | [15:0] clock cycles per tick (0 = 1) |
| +3 | `EXECCTRL` | R/W | [4:0] `WRAP_BOTTOM`, [9:5] `WRAP_TOP`, [14:10] `JMP_PIN`, [19:15] `START_PC` (PC after `RESTART`) |
| +4 | `SHIFTCTRL` | R/W | [0] `OUT_SHIFT_RIGHT`, [1] `IN_SHIFT_RIGHT`, [2] `AUTOPULL`, [3] `AUTOPUSH`, [8:4] `PULL_THRESH`, [13:9] `PUSH_THRESH` |
| +5 | `PINCTRL` | R/W | [4:0] `OUT_BASE`, [10:5] `OUT_COUNT` (0–32), [15:11] `SET_BASE`, [18:16] `SET_COUNT` (0–5), [23:19] `IN_BASE`, [28:24] `SIDE_BASE`, [30:29] `SIDE_COUNT` (0–3), [31] `SIDE_PINDIR` |
| +6 | `INSTR` | W | Execute this 16-bit instruction on the engine's next tick, in place of `IMEM[PC]`. Works whether or not the engine is enabled. Used for setup (`set pins, 1`) and for jumps (`jmp 5`) |
| +7 | `STATUS` | R / W1C | [4:0] PC, [8] stalled, [16] `ILLEGAL` (sticky), [17] `TXF_OVER` (sticky), [18] `RXF_UNDER` (sticky), [19] RX overflow from `push noblock` (sticky) |

`RESTART` clears ISR, OSR, their counts, the delay counter and any stall, and sets `PC = START_PC`. X and Y
are kept (zero after chip reset).

### 8.6 Loading and running a program

```mermaid
sequenceDiagram
    participant H as Host (RP2350)
    participant C as Chip
    H->>C: CTRL.EN[n] = 0 (stop engine)
    H->>C: burst write 0x40.. (program words)
    H->>C: CLKDIV, EXECCTRL, SHIFTCTRL, PINCTRL
    H->>C: INSTR: set-up instructions (e.g. set pins, 1)
    H->>C: CTRL: RESTART[n], then EN[n] = 1
    loop streaming
        H->>C: write TXF (data out)
        C-->>H: HOST_IRQ / read RXF (data in)
    end
```

Example SPI bytes to send `'H'` to engine 0's TX FIFO:

```
CS low → 0x10  0x00 0x00 0x00 0x48 → CS high
         └cmd┘ └──── data word ────┘
```

`sw/asm.py` will output a Python dict or JSON with the program words plus suggested `EXECCTRL` /
`SHIFTCTRL` / `PINCTRL` values, so the host script just writes them in order.

### 8.7 Reset state

After `rst_n`: all engines disabled, PCs = 0, all registers and FIFOs empty, IMEM = 0. Since
`0x0000` = `jmp 0` (always), an engine accidentally enabled with empty memory just spins harmlessly. All
pin directions are input, `uo_out` pins drive 0, and IRQ flags and mask are 0.

---

## 9. Example programs

All timings assume `f_clk = 50 MHz`. These are written against this draft and will be checked in
simulation in Checkpoints 3–5. Until then, treat them as designs, not tested code.

### 9.1 UART transmit (8N1)

**Idea:** 8 ticks per bit. Line idles high. Start bit low, 8 data bits LSB first, stop bit high.

Config: `CLKDIV = 54` (50 MHz / (8 × 115200) = 54.25 → 115741 baud, +0.5%, well within UART tolerance),
`OUT_BASE = SET_BASE = 12` (`uo_out[4]`), `OUT_COUNT = SET_COUNT = 1`, `OUT_SHIFT_RIGHT = 1`,
`SIDE_COUNT = 0`. Setup: `INSTR ← set pins, 1` (idle high).

```
.program uart_tx
.wrap_target
    pull                ; 1 tick  (stalls while TX FIFO empty; line stays high)
    set x, 7            ; 1 tick  loop counter: 8 data bits
    set pins, 0  [7]    ; 8 ticks START bit
bitloop:
    out pins, 1  [6]    ; 7 ticks data bit (LSB first)
    jmp x-- bitloop     ; 1 tick  → 8 ticks per data bit
    set pins, 1  [5]    ; 6 ticks STOP bit ...
.wrap                   ; ... + pull + set x = 8 ticks before the next start bit
```

Tick count per frame when data is waiting: start 8 + data 8×8 + stop (6 + 1 + 1) = **80 ticks = 10 bits** ✓.

Machine code (loaded at address 0, `WRAP_BOTTOM = 0`, `WRAP_TOP = 5`):

| Addr | Assembly | Hex |
|---|---|---|
| 0 | `pull` | `0x80A0` |
| 1 | `set x, 7` | `0xE027` |
| 2 | `set pins, 0 [7]` | `0xE700` |
| 3 | `out pins, 1 [6]` | `0x6601` |
| 4 | `jmp x-- 3` | `0x0043` |
| 5 | `set pins, 1 [5]` | `0xE501` |

The Checkpoint 1 `uart_tx.v` module, about 50 flops of dedicated logic, becomes 6 words of program.

### 9.2 UART receive (8N1)

**Idea:** wait for the falling edge of the start bit, wait 1.5 bits to land in the middle of D0, then
sample every 8 ticks. Check the stop bit.

Config: `CLKDIV = 54`, `IN_BASE = JMP_PIN = 19` (`ui_in[3]`), `IN_SHIFT_RIGHT = 1` (byte ends up in
`[31:24]`), `AUTOPUSH = 0`.

```
.program uart_rx
.wrap_target
start:
    wait 0 pin 0        ; stall until the line goes low (start bit)
    set x, 7     [10]   ; 11 ticks: with the wait's tick, 12 ticks = 1.5 bits → centre of D0
bitloop:
    in pins, 1          ; sample one bit
    jmp x-- bitloop [6] ; 8 ticks per bit
    jmp pin good_stop   ; now at the centre of the stop bit: must be 1
    irq set 4           ; framing error → flag 4 (host can unmask it)
    mov isr, null       ; throw away the bad byte
    wait 1 pin 0        ; wait until the line is idle again
    jmp start
good_stop:
    push                ; byte → RX FIFO (host reads RXF >> 24)
.wrap
```

Full-duplex UART = `uart_tx` on engine 0 + `uart_rx` on engine 1, 16 of 32 words.

### 9.3 SPI master, mode 0, full duplex

**Idea:** side-set drives SCK. Each bit takes 2 instructions: put a bit on COPI with SCK low, then raise SCK and
sample CIPO. Autopull and autopush do all the FIFO work.

Config: `SIDE_COUNT = 1`, `SIDE_BASE = 0` (SCK = `uio[0]`), `OUT_BASE = 1`, `OUT_COUNT = 1` (COPI =
`uio[1]`), `IN_BASE = 2` (CIPO = `uio[2]`), `OUT_SHIFT_RIGHT = 0`, `IN_SHIFT_RIGHT = 0`, `AUTOPULL = AUTOPUSH = 1`,
`PULL_THRESH = PUSH_THRESH = 8`, `CLKDIV = 1`. Host sets `PINS_DIR = 0b0011` (SCK, COPI outputs) and drives
chip select on `uio[3]` through `PINS_OUT` (or a second `SET` window).

```
.program spi_mode0
.side_set 1
.wrap_target
    out pins, 1   side 0 [1]   ; COPI = next bit, SCK low (stalls here, SCK low, when no data)
    in  pins, 1   side 1 [1]   ; SCK rising edge: sample CIPO
.wrap
```

4 ticks per bit → SCK = 50 MHz / 4 = **12.5 MHz** at `CLKDIV = 1`. Host writes bytes as `b << 24`. Received
bytes appear in `RXF[7:0]`.

| SPI mode | CPOL | CPHA | Change |
|---|---|---|---|
| 0 | 0 | 0 | as above |
| 2 | 1 | 0 | swap side values (`side 1` then `side 0`). SCK idles high |
| 1, 3 | x | 1 | data changes on the *leading* edge: needs a 3-instruction loop (`out` on the leading edge, `in` on the trailing edge, with idle-level handling). Written in CP5 |

Word length is just `PULL_THRESH`/`PUSH_THRESH`: 8, 16, 9 or 12 bits all work with the same program.

### 9.4 I2C master: sending one byte (sketch)

**Idea:** open-drain on both lines. SCL comes from side-set with `SIDE_PINDIR = 1`, so `side 1` = drive
low and `side 0` = release. SDA comes from `out pindirs`, with data inverted, because a 1 bit must
*release* SDA. `wait 1 gpio 1` after releasing SCL handles **clock stretching** (the target holding SCL low
to say "wait").

Config: SDA = pin 0, SCL = pin 1, `OUT_BASE = SET_BASE = IN_BASE = 0`, `OUT_COUNT = SET_COUNT = 1`,
`SIDE_BASE = 1`, `SIDE_COUNT = 1`, `SIDE_PINDIR = 1`, `OUT_SHIFT_RIGHT = 0`, `CLKDIV = 30` (0.6 µs ticks; one bit
= 8 + 8 + 1 = 17 ticks ≈ 10.2 µs → ~98 kHz, standard mode). Pin values stay 0 from reset → open-drain with no setup. External pull-ups required.

```
.program i2c_tx_byte
.side_set 1 pindirs
    pull              side 1        ; byte (host wrote b << 24), SCL held low
    mov osr, ~osr     side 1        ; invert: 1-bits must release SDA (dir 0)
    set x, 7          side 1
bitloop:
    out pindirs, 1    side 1 [7]    ; SDA = bit while SCL low
    wait 1 gpio 1     side 0 [7]    ; release SCL; wait until really high (clock stretching)
    jmp x-- bitloop   side 1        ; SCL low again
    set pindirs, 0    side 1 [7]    ; release SDA for the ACK bit
    wait 1 gpio 1     side 0 [7]    ; 9th clock
    in pins, 1        side 0        ; sample ACK (0 = ACK, 1 = NACK)
    push              side 1        ; give the ACK bit to the host, SCL low
```

START (SDA falls while SCL is high) and STOP (SDA rises while SCL is high) are short sequences of
`set pindirs` with the right side values. They'll be added in CP5, along with the read direction. The
point here is to show that every I2C feature (open drain, clock stretching, ACK) maps onto generic
instructions.

### 9.5 WS2812 / NeoPixel LEDs: a protocol nobody designed this chip for

**Idea:** each bit is a 1.2 µs pulse. A long high pulse means 1, a short one means 0. 24 bits per LED (green, red, blue).

Config: `CLKDIV = 6` (120 ns ticks), `SIDE_COUNT = 1`, `SIDE_BASE = 13` (`uo_out[5]`), `OUT_SHIFT_RIGHT = 0`,
`AUTOPULL = 1`, `PULL_THRESH = 24`. Host writes `GRB << 8`.

```
.program ws2812
.side_set 1
.wrap_target
bitloop:
    out x, 1          side 0 [2]   ; 3 ticks low (end of previous bit); stalls low when idle = LED latch
    jmp !x do_zero    side 1 [2]   ; 3 ticks high
    jmp bitloop       side 1 [3]   ; bit 1: 4 more ticks high → 840 ns high, 360 ns low
do_zero:
    nop               side 0 [3]   ; bit 0: 4 ticks low → 360 ns high, 840 ns low
.wrap
```

Four instructions, and the hardware has no idea it is driving LEDs. This is the kind of example the
judges' "flexibility" criterion is about.

---

## 10. What protocols this can do

### 10.1 Protocol categories → the feature that covers them

| Category | How it is done | Features used |
|---|---|---|
| **Synchronous, we are master** | We drive the clock pin | side-set, delay |
| **Synchronous, we are slave** | Wait for the external clock's edges | `wait gpio`/`wait pin` |
| **Asynchronous** (no clock wire) | Clock divider sets bit time. Find the start edge with `wait`, then sample at bit centres | `CLKDIV`, `wait`, delay |
| **Half duplex** (one shared data line) | Switch the pin's direction mid-transfer | `set pindirs`, `out pindirs`, `mov pindirs` |
| **Open drain / wired-AND** | Value stays 0, direction toggles | `SIDE_PINDIR`, `pindirs` destinations |
| **Full duplex** | Separate in and out pins, in one engine (SPI) or two (UART) | `in` + `out` on separate windows, 2 engines |
| **Single target** | Program as written | |
| **Multiple targets (chip selects)** | Extra output pins via `SET` window, `PINS_OUT`, or a wider side-set | `SET`, side-set |
| **Addressed targets (I2C/1-Wire/MDIO addresses)** | Address is just data. Slaves compare with `jmp x!=y` | `out x`, `jmp x!=y` |
| **Multi-master / arbitration** | Read back the line while driving it. Lose arbitration if it differs | `in pins`, `jmp pin` |
| **Clock stretching / handshakes** | Release, then `wait` for the line | `wait gpio` |
| **Variable word lengths** | `PULL_THRESH`/`PUSH_THRESH`, or bit counts in `out`/`in` | thresholds |
| **MSB-first vs LSB-first** | Shift direction config, or `mov osr, ::osr` | `*_SHIFT_RIGHT`, bit-reverse |
| **Parallel buses** | `out pins, 8` writes 8 pins in one tick | wide `OUT_COUNT` |
| **Coordinated multi-engine** (e.g. separate clock and data generators) | IRQ flags hand off, `DIV_SYNC` aligns ticks | `irq`, `wait irq`, `DIV_SYNC` |

### 10.2 Protocol feasibility at 50 MHz

✓ = expected to work with the base ISA. △ = possible but hard, or needs an extension. ✗ = out of scope.

| Protocol | Fit | Engines | Notes |
|---|---|---|---|
| UART TX / RX (any baud, 5–9 data bits, parity in software) | ✓ | 1 each | Up to ~6 Mbaud at 8× oversampling. CP4 target |
| SPI master, modes 0–3, 1–32-bit words | ✓ | 1 | Up to 12.5 MHz SCK. CP5 target |
| SPI slave | ✓ | 1 | SCK ≤ ~5 MHz (input synchroniser + 2 instructions per edge) |
| Dual / Quad SPI | ✓ | 1 | `out pins, 4`, direction switching for reads |
| I2C master (100 k / 400 k / 1 MHz), clock stretching | ✓ | 1 | CP5 target |
| I2C slave | △ | 1 | Needs address compare and fast response; fits in principle, tight in 32 words |
| WS2812 / SK6812 LEDs | ✓ | 1 | Shown above |
| PWM, servo pulses | ✓ | 1 | Count loop with X/Y |
| 1-Wire (DS18B20) | ✓ | 1 | Open drain, µs time slots |
| PS/2 keyboard/mouse | ✓ | 1 | Device-clocked synchronous slave, open drain |
| JTAG, SWD | ✓ | 1 | SWD turnaround = `pindirs` switch |
| MDIO (Ethernet PHY management) | ✓ | 1 | Like I2C with push-pull |
| DMX512 | ✓ | 1 | UART at 250 kbaud plus a long break (`set pins, 0` with loop) |
| IR remote (NEC) TX | ✓ | 1–2 | 38 kHz carrier from one engine, gated by another via IRQ |
| HD44780 LCD / 8080 parallel | ✓ | 1 | `out pins, 8` + strobe on side-set |
| Logic-analyser capture | ✓ | 1 | `in pins, 8` + autopush, limited by host read speed |
| DShot (drone ESC) | ✓ | 1 | Same pattern as WS2812 |
| SD card (SPI mode) | ✓ | 1 | SPI master + chip select |
| CAN 2.0 (500 kbit/s) | △ | 2 | Needs bit stuffing, CRC-15, arbitration readback. Practical only with [§11](#11-extensions-stretch-goals) |
| USB low-speed (1.5 Mbit/s) | △ | 2 | NRZI + stuffing + CRC5/16 + tight turnaround. Signalling demo possible with extensions, full enumeration unlikely |
| 10BASE-T Ethernet | ✗ | | Manchester at 10 Mbit/s needs ~20 MHz edges on an exact grid, plus CRC-32 and analog line drivers. Beyond this chip's clock/pad budget |
| Anything analog (voltage levels, impedance) | ✗ | | Pins are 3.3 V digital only |

---

## 11. Extensions (stretch goals)

These are add-ons that make the △ protocols practical. They are designed so the base ISA does not
change: they use the reserved `crc` source/destination in `MOV` and extra config bits. **Implement only after
CP5 is solid, and only if area allows.**

### 11.1 Programmable CRC unit

Software CRC costs several instructions per bit, which is too slow for CAN/USB. A shared CRC unit
instead watches a chosen engine's bit stream:

| Addr | Register | Fields |
|---|---|---|
| `0x30` | `CRC_CTRL` | [0] enable, [2:1] engine to watch, [3] stream: 0 = bits leaving via `out pins`, 1 = bits entering via `in pins`, [9:4] width (1–32), [10] reflect output |
| `0x31` | `CRC_POLY` | polynomial (e.g. `0x4599` for CAN CRC-15, `0x8005` for USB CRC-16) |
| `0x32` | `CRC_VAL` | current value (host can seed/read) |

A program seeds it with `mov crc, null` (or `mov crc, ~null`), shifts data out normally, then sends the
result with `mov osr, crc` and `out pins, 15`. This is a generic LFSR, so it works for any CRC up to 32 bits,
not one protocol's.

### 11.2 Bit stuffing and line coding (per engine, in `SHIFTCTRL` spare bits)

* **Stuffing**: "after `STUFF_RUN` identical bits on `out pins`, automatically insert one opposite bit". On
  `in pins`, the stuffed bit is dropped instead. Modes: any-level (CAN, run = 5) or ones-only (USB, run = 6).
  The inserted bit takes one bit time, so the `out` stalls for that bit without consuming OSR.
* **NRZI**: `out pins` toggles the pin for a 0 and holds it for a 1 (USB).

Both are small (a run counter and an XOR) and are not tied to any one protocol.

---

## 12. Limits and gotchas

| Limit | Why | Workaround |
|---|---|---|
| Timing resolution = 1 clock (20 ns) | Synchronous design | Pick `f_clk` to suit, e.g. 48 MHz for USB-friendly ratios |
| Inputs seen 2 cycles late | Metastability synchroniser | Budget it in slave timing. Irrelevant below a few MHz |
| 32 instructions total, shared | Flop-based memory, 5-bit addresses | Short programs (most are 4–12 words). The host can reload between tasks |
| One bit per pin per tick | Simple datapath | Wider `out pins, n` for parallel data |
| Host data rate ≈ 80% of the SPI bit rate | Each single-word transaction is 8 command bits + 32 data bits. Bursts to a FIFO approach 100% | FIFOs absorb bursts. Fine for UART/I2C/LEDs. SPI master at full speed can outrun the host |
| `CLKDIV` is integer only | Area | Choose dividers with acceptable error. Most protocols tolerate a few % |
| Max I/O toggle ~66 MHz | Pad limit | Fine: engines toggle at most at f_clk / 2 |
| Pins 8, 9, 16–18 reserved | Host link | 19 pins remain |
| Engine writes to the same pin | Priority mux | Give each engine its own pins |

**Things that commonly break programs:**

* Forgetting that every instruction takes a tick: put ticks in comments and add them up.
* A `jmp x-- loop` loop runs `X + 1` times.
* MSB-first data in a 32-bit OSR must be left-justified (`b << 24`).
* Side-set happens even while stalled. Choose the side value so the stalled state is the idle state.
* Open drain: never `set pins, 1` on an open-drain line. Change the direction instead.

---

## 13. Hardware blocks and area estimate

One module per file in `src/`, named after the module:

| File | Module | Role |
|---|---|---|
| `tt_um_taha0605_protoemu.v` | top | TT wrapper, reserved-pin muxing, instantiates everything |
| `pe_host_spi.v` | `pe_host_spi` | SPI slave: sync `HOST_*`, shift bytes, frame commands |
| `pe_regs.v` | `pe_regs` | Address decode, global registers, IRQ flags, per-engine config |
| `pe_imem.v` | `pe_imem` | 32 × 16 flop memory, 1 write port, `N_ENG` read ports |
| `pe_engine.v` | `pe_engine` | Decode/execute, PC, X, Y, ISR, OSR, delay, side-set, wrap |
| `pe_clkdiv.v` | `pe_clkdiv` | Tick generator |
| `pe_fifo.v` | `pe_fifo` | Parameterised synchronous FIFO |
| `pe_pins.v` | `pe_pins` | Input synchronisers, output/direction merge with priority |
| `pe_crc.v` | `pe_crc` | Extension ([§11](#11-extensions-stretch-goals)) |

**Rough area** (to be replaced by real numbers from the `gds` action; the 8x4 budget is ~32K cells):

| Block | Estimate (cells) |
|---|---|
| IMEM 32×16 flops + 2 read muxes | 2–3K |
| One engine (4×32-bit regs, barrel shifts, decode) | 3–5K |
| FIFOs, 2 × 4 × 32 bits per engine | ~1.5K per engine |
| Host SPI + register file | 1.5–2.5K |
| CRC extension | 0.5–1K |
| **Total, 2 engines** | **~13–20K** → room for 4 engines or extensions, *if* estimates hold |

If area is tight, the first levers are `FIFO_DEPTH = 2` and `DATA_W = 16` (needs a re-check of the
bit-count encodings).

---

## 14. Relation to the RP2040 PIO

The competition brief names the RP2040 PIO as an example of the style it wants. This design deliberately
follows the PIO's proven core ideas: eight 16-bit instructions, shift registers with FIFOs, side-set,
delay and wrap. Re-inventing those would add risk without adding value, and people who know PIO can read
our programs.

Where this design differs (and what the write-up should claim as its own):

| Area | RP2040 PIO | This design |
|---|---|---|
| Pin space | 30 identical GPIOs | Unified numbering over TT's three pin types (bidir, out-only, in-only) and reserved host pins |
| Host interface | On-chip bus from the CPU | External SPI slave with burst/FIFO-streaming framing |
| Host notification | CPU interrupts | `HOST_IRQ` pin driven by maskable flags |
| Side-set | Optional-bit mode | Always-on when configured (simpler decode). The `opt` bit may come back ([§15](#15-open-decisions)) |
| `STATUS` source | Configurable FIFO-level compare | Fixed "TX FIFO empty" |
| Reserved/illegal encodings | Undefined | Defined no-op + sticky `ILLEGAL` flag, for verification |
| CRC, bit-stuffing, NRZI | None | Planned generic extensions ([§11](#11-extensions-stretch-goals)) |
| Scale | 2 blocks × 4 SMs, 32 instr each | 2–4 engines sharing 32 instr (area-limited ASIC) |

---

## 15. Open decisions

| # | Decision | Options | Decide by |
|---|---|---|---|
| 1 | Number of engines | 2 (default) / 4 | First `gds` area report with 1 engine (CP3) |
| 2 | `DATA_W` | 32 / 16 | Same report |
| 3 | `FIFO_DEPTH` | 4 / 2 | Same report |
| 4 | Built-in demo program in ROM, auto-run after reset (lets the chip say "Hello" with no host, and gives gate-level tests a no-loader path) | yes / no | CP4 |
| 5 | Optional side-set (`opt` bit, as in PIO) | add / skip | CP3 ISA freeze |
| 6 | Which extensions (CRC, stuffing, NRZI) | any / none | After CP5 |
| 7 | Host link fallback over UART, for boards without SPI | add / skip | CP4 |

---

*AI assistance: this draft was written with Claude (Anthropic) from the project roadmap and design
discussion. See `docs/writeup.md`.*
