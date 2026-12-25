/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * hello_seq: feeds "Hello\r\n" to a uart_tx in an endless loop.
 *
 * Checkpoint 1-2 stepping stone only: the programmable core replaces this
 * fixed sequencer in Checkpoint 3+.
 *
 * While `en` is high, `start` is asserted whenever the transmitter is idle,
 * and the byte index advances on each accepted handshake (start & !busy).
 * When `en` is low the index returns to 0, so the next message starts at
 * 'H'. A frame already in flight always completes.
 */

`default_nettype none

module hello_seq (
    input  wire       clk,
    input  wire       rst_n,  // active-low synchronous reset
    input  wire       en,     // send while high
    input  wire       busy,   // from uart_tx
    output wire [7:0] data,   // to uart_tx
    output wire       start   // to uart_tx
);

  localparam [2:0] LAST = 3'd6;  // index of the final byte ("\n")

  reg [2:0] idx;
  reg [7:0] rom_byte;

  // Message ROM. Synthesis turns this into a few gates, not a memory.
  always @(*) begin
    case (idx)
      3'd0:    rom_byte = 8'h48;  // 'H'
      3'd1:    rom_byte = 8'h65;  // 'e'
      3'd2:    rom_byte = 8'h6C;  // 'l'
      3'd3:    rom_byte = 8'h6C;  // 'l'
      3'd4:    rom_byte = 8'h6F;  // 'o'
      3'd5:    rom_byte = 8'h0D;  // '\r'
      3'd6:    rom_byte = 8'h0A;  // '\n'
      default: rom_byte = 8'h00;  // unreachable
    endcase
  end

  wire accept = en & ~busy;

  always @(posedge clk) begin
    if (!rst_n || !en) begin
      idx <= 3'd0;
    end else if (accept) begin
      idx <= (idx == LAST) ? 3'd0 : idx + 3'd1;
    end
  end

  assign data  = rom_byte;
  assign start = accept;

endmodule
