// The local RISC-V core translates a queued VECTOR_RUN into a SIMD row command.
// Only the accepted record is visible to firmware until it issues or rejects it.
module vector_dispatch #(
  parameter int unsigned CommandWidth = 512,
  parameter int unsigned CounterWidth = 32
) (
  input logic clk_i,
  input logic rst_ni,
  input logic cmd_valid_i,
  output logic cmd_ready_o,
  input logic [CommandWidth-1:0] cmd_i,
  output logic row_valid_o,
  input logic row_ready_i,
  output logic [CommandWidth-1:0] row_o,
  output logic idle_o,
  output logic fault_o
);
  localparam int unsigned OP_LSB = 2 + 2 * CounterWidth;
  localparam int unsigned SIMD_LSB = OP_LSB + 8 + 3 * 32 + 1;
  localparam logic [31:0] MAILBOX = 32'h1000;

  // RV32I text of firmware/vector/dispatch.S, linked at Ibex's reset PC, 0x80.
  localparam logic [31:0] ROM[14] = '{
    32'h000012b7,
    32'h0002a303,
    32'h00100393,
    32'h00730a63,
    32'h00200393,
    32'h00731e63,
    32'h0042ae03,
    32'h00c0006f,
    32'h20880e37,
    32'h100e0e13,
    32'h01c2a423,
    32'hfd9ff06f,
    32'h0002a623,
    32'hfd1ff06f
  };
  logic pending_q;
  logic [CommandWidth-1:0] record_q;
  logic instr_req, instr_valid_q, data_req, data_we, data_gnt, data_valid_q;
  logic [31:0] instr_addr, instr_data_q, data_addr, data_wdata, data_rdata_q;
  logic [3:0] data_be;
  logic read_op, read_word, issue_row, reject_op, invalid_access, invalid_add;

  assign read_op = !data_we && data_addr == MAILBOX;
  assign read_word = !data_we && data_addr == MAILBOX + 4;
  assign issue_row = data_we && data_be == 4'hf && data_addr == MAILBOX + 8;
  assign reject_op = data_we && data_be == 4'hf && data_addr == MAILBOX + 12;
  assign invalid_access = !(read_op || read_word || issue_row || reject_op);
  assign invalid_add = record_q[OP_LSB+:8] == 8'd1 && (|record_q[CommandWidth-1:SIMD_LSB]);
  assign cmd_ready_o = rst_ni && !pending_q && !fault_o && row_ready_i;
  assign idle_o = !pending_q;
  assign row_valid_o = rst_ni && !fault_o && pending_q && data_req && issue_row;
  assign data_gnt = rst_ni && !fault_o && data_req && (invalid_access ||
                    (pending_q && (!issue_row || row_ready_i)));
  always_comb begin
    row_o = record_q;
    row_o[OP_LSB+:8] = 8'd2;
    row_o[SIMD_LSB+:32] = data_wdata;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      pending_q <= 1'b0;
      fault_o <= 1'b0;
      record_q <= '0;
      instr_valid_q <= 1'b0;
      instr_data_q <= '0;
      data_valid_q <= 1'b0;
      data_rdata_q <= '0;
    end else begin
      instr_valid_q <= instr_req;
      if (instr_req) begin
        // Ibex prefetches past taken branches. Supply NOPs beyond the ROM.
        instr_data_q <= (instr_addr >= 'h80 && instr_addr < 'hb8) ?
                         ROM[instr_addr[5:2]] : 32'h00000013;
      end
      data_valid_q <= data_gnt;
      if (cmd_valid_i && cmd_ready_o) begin
        pending_q <= 1'b1;
        record_q  <= cmd_i;
      end
      if (data_gnt) begin
        if (read_op) data_rdata_q <= invalid_add ? '0 : 32'(record_q[OP_LSB+:8]);
        if (read_word) data_rdata_q <= record_q[SIMD_LSB+:32];
        if (issue_row || reject_op) pending_q <= 1'b0;
        if (reject_op || invalid_access) fault_o <= 1'b1;
      end
    end
  end

  riscv_wrapper u_local_cpu (
    .clk_i,
    .rst_ni,
    .fetch_enable_i(!fault_o),
    .irq_external_i(1'b0),
    .instr_req_o(instr_req),
    .instr_gnt_i(instr_req && rst_ni),
    .instr_rvalid_i(instr_valid_q),
    .instr_addr_o(instr_addr),
    .instr_rdata_i(instr_data_q),
    .data_req_o(data_req),
    .data_gnt_i(data_gnt),
    .data_rvalid_i(data_valid_q),
    .data_we_o(data_we),
    .data_be_o(data_be),
    .data_addr_o(data_addr),
    .data_wdata_o(data_wdata),
    .data_rdata_i(data_rdata_q)
  );
endmodule
