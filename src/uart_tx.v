/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * uart_tx: 8N1 UART transmitter with a runtime baud divisor.
 *
 * Frame on `tx` (LSB first, every bit lasts `div` clock cycles):
 *
 *   idle ‾‾‾|_start_|D0|D1|D2|D3|D4|D5|D6|D7|‾stop‾|‾‾‾ idle
 *
 * Handshake: when `start` is high and `busy` is low, `data` and `div` are
 * latched and the frame begins on the next clock edge. `busy` falls in the
 * last cycle of the stop bit, so a client that asserts `start` whenever
 * `busy` is low gets back-to-back frames exactly 10 * div cycles apart.
 * `busy` is combinational (from flops only), so `start` may depend on it.
 *
 * `div` is the number of clock cycles per bit (f_clk / baud). It must be
 * >= 1. It is sampled once per frame, so changing it mid-frame is safe and
 * takes effect from the next frame.
 */

`default_nettype none

module uart_tx #(
    parameter DIV_W = 16  // width of the baud divisor
) (
    input  wire             clk,
    input  wire             rst_n,  // active-low synchronous reset
    input  wire [DIV_W-1:0] div,    // clock cycles per bit, >= 1
    input  wire [7:0]       data,   // byte to send
    input  wire             start,  // request to send `data`
    output wire             busy,   // high while a frame is on the line
    output wire             tx      // serial output, idles high
);

  reg  [DIV_W-1:0] div_q;      // divisor latched for the current frame
  reg  [DIV_W-1:0] baud_cnt;   // cycles left in the current bit, minus 1
  reg  [8:0]       shreg;      // bits still to send: {stop, D7..D0}
  reg  [3:0]       bits_left;  // bits still to send after the current one
  reg              busy_q;
  reg              tx_q;       // registered so the pin never glitches

  wire [DIV_W-1:0] div_m1     = div   - {{(DIV_W-1){1'b0}}, 1'b1};
  wire [DIV_W-1:0] div_q_m1   = div_q - {{(DIV_W-1){1'b0}}, 1'b1};
  wire             bit_done   = (baud_cnt == {DIV_W{1'b0}});

  // Last cycle of the stop bit. A new frame may start here, which is what
  // makes back-to-back frames exactly 10 * div cycles apart.
  wire frame_end = busy_q & bit_done & (bits_left == 4'd0);
  wire ready     = ~busy_q | frame_end;

  always @(posedge clk) begin
    if (!rst_n) begin
      div_q     <= {DIV_W{1'b0}};
      baud_cnt  <= {DIV_W{1'b0}};
      shreg     <= 9'h1FF;
      bits_left <= 4'd0;
      busy_q    <= 1'b0;
      tx_q      <= 1'b1;
    end else if (ready && start) begin
      // Put the start bit on the line now; D0..D7 and stop follow.
      div_q     <= div;
      baud_cnt  <= div_m1;
      shreg     <= {1'b1, data};
      bits_left <= 4'd9;
      busy_q    <= 1'b1;
      tx_q      <= 1'b0;
    end else if (frame_end) begin
      // Stop bit has lasted a full period and nothing is queued: go idle.
      busy_q <= 1'b0;
    end else if (busy_q) begin
      if (bit_done) begin
        tx_q      <= shreg[0];
        shreg     <= {1'b1, shreg[8:1]};
        bits_left <= bits_left - 4'd1;
        baud_cnt  <= div_q_m1;
      end else begin
        baud_cnt <= baud_cnt - {{(DIV_W-1){1'b0}}, 1'b1};
      end
    end
  end

  assign busy = ~ready;
  assign tx   = tx_q;

endmodule
