/*
 * Copyright (c) 2026 Taha Raja
 * SPDX-License-Identifier: Apache-2.0
 *
 * Checkpoint 1-2 top level: sends "Hello\r\n" in a loop on uo_out[4].
 *
 *   ui_in[1:0]  baud select (see table below)
 *   ui_in[2]    TX enable (1 = send)
 *   ui_in[3]    UART RX (reserved, not used yet)
 *   uo_out[4]   UART TX
 */

`default_nettype none

module tt_um_taha0605_protoemu (
    input  wire [7:0] ui_in,    // Dedicated inputs
    output wire [7:0] uo_out,   // Dedicated outputs
    input  wire [7:0] uio_in,   // IOs: Input path
    output wire [7:0] uio_out,  // IOs: Output path
    output wire [7:0] uio_oe,   // IOs: Enable path (active high: 0=input, 1=output)
    input  wire       ena,      // always 1 when the design is powered, so you can ignore it
    input  wire       clk,      // clock
    input  wire       rst_n     // reset_n - low to reset
);

  localparam DIV_W = 16;

  // ---------------------------------------------------------------------
  // Input synchronizer. ui_in comes from off-chip with no relation to clk,
  // so a flop sampling it directly can go metastable. Two flops in series
  // give the first one a full cycle to settle before anything uses it.
  // ---------------------------------------------------------------------
  reg [2:0] ctrl_meta, ctrl_sync;

  always @(posedge clk) begin
    if (!rst_n) begin
      ctrl_meta <= 3'b000;
      ctrl_sync <= 3'b000;
    end else begin
      ctrl_meta <= ui_in[2:0];
      ctrl_sync <= ctrl_meta;
    end
  end

  wire [1:0] baud_sel = ctrl_sync[1:0];

  // ---------------------------------------------------------------------
  // Baud divisor register: clock cycles per bit = f_clk / baud.
  // Loaded from a small table for now; in later checkpoints the program
  // loader writes it directly. Baud rates below assume a 50 MHz clock.
  // ---------------------------------------------------------------------
  reg [DIV_W-1:0] baud_div;
  reg             tx_en;  // TX_EN delayed one cycle so it never runs ahead
                          // of a baud_div update made in the same cycle

  always @(posedge clk) begin
    if (!rst_n) begin
      baud_div <= 16'd434;
      tx_en    <= 1'b0;
    end else begin
      tx_en <= ctrl_sync[2];
      case (baud_sel)
        2'd0: baud_div <= 16'd434;   // 115200
        2'd1: baud_div <= 16'd217;   // 230400
        2'd2: baud_div <= 16'd868;   //  57600
        2'd3: baud_div <= 16'd5208;  //   9600
      endcase
    end
  end

  // ---------------------------------------------------------------------
  // Message sequencer + transmitter
  // ---------------------------------------------------------------------
  wire [7:0] tx_data;
  wire       tx_start;
  wire       tx_busy;
  wire       tx_pin;

  hello_seq u_seq (
      .clk  (clk),
      .rst_n(rst_n),
      .en   (tx_en),
      .busy (tx_busy),
      .data (tx_data),
      .start(tx_start)
  );

  uart_tx #(
      .DIV_W(DIV_W)
  ) u_tx (
      .clk  (clk),
      .rst_n(rst_n),
      .div  (baud_div),
      .data (tx_data),
      .start(tx_start),
      .busy (tx_busy),
      .tx   (tx_pin)
  );

  // All output pins must be assigned. If not used, assign to 0.
  assign uo_out  = {3'b000, tx_pin, 4'b0000};
  assign uio_out = 8'h00;
  assign uio_oe  = 8'h00;

  // List all unused inputs to prevent warnings
  wire _unused = &{ena, ui_in[7:3], uio_in, 1'b0};

endmodule
