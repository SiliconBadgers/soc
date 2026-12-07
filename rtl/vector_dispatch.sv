// The local Ibex runs one queued VECTOR_RUN at a time through a blocking mailbox.
module vector_dispatch
  import sram_arbiter_pkg::*;
#(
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
  output logic kernel_active_o,
  output logic action_valid_o,
  input logic action_ready_i,
  output logic [1:0] action_kind_o,
  output logic [31:0] action_addr_o,
  output logic [2:0] action_reg_o,
  output logic [4:0] action_element_o,
  output logic action_wide_o,
  output logic [31:0] action_instruction_o,
  input logic action_done_i,
  input logic action_fault_i,
  input logic [63:0] scalar_rdata_i,
  output logic [1:0] kernel_increment_o,
  output logic idle_o,
  output logic fault_o
);
  localparam int unsigned OP_LSB = 2 + 2 * CounterWidth;
  localparam int unsigned A_LSB = OP_LSB + 8;
  localparam int unsigned B_LSB = A_LSB + ADDR_WIDTH;
  localparam int unsigned DST_LSB = B_LSB + ADDR_WIDTH;
  localparam int unsigned TRANSPOSE_BIT = DST_LSB + ADDR_WIDTH;
  localparam int unsigned SIMD_LSB = TRANSPOSE_BIT + 1;
  localparam int unsigned C_LSB = SIMD_LSB + 32;
  localparam int unsigned PAYLOAD_BITS = CommandWidth - A_LSB;
  localparam int unsigned PAYLOAD_WORDS = (PAYLOAD_BITS + 31) / 32;
  localparam int unsigned PAYLOAD_PAD_BITS = PAYLOAD_WORDS * 32 - PAYLOAD_BITS;
  localparam logic [31:0] MAILBOX = 32'h1000;
  localparam logic [31:0] PAYLOAD_BASE = MAILBOX + 'h100;
  localparam logic [31:0] ROM_BASE = 32'h80;

  // RV32I text of firmware/vector/dispatch.S, linked at Ibex's reset PC.
  localparam logic [31:0] ROM[261] = '{
    32'h000012b7,
    32'h0002a303,
    32'h00100393,
    32'h02730663,
    32'h00200393,
    32'h02730863,
    32'h00300393,
    32'h02730a63,
    32'h00400393,
    32'h12730863,
    32'h00500393,
    32'h2a730063,
    32'h0002a623,
    32'hfd1ff06f,
    32'h20880e37,
    32'h100e0e13,
    32'h0080006f,
    32'h0042ae03,
    32'h01c2a423,
    32'hfb9ff06f,
    32'h088000ef,
    32'h00024337,
    32'h0262a423,
    32'h20e25337,
    32'h20030313,
    32'h0262a423,
    32'h20e11337,
    32'h80030313,
    32'h0262a423,
    32'h00010337,
    32'h0262a423,
    32'h208c0737,
    32'h10070713,
    32'h229067b7,
    32'h20078793,
    32'h00000393,
    32'h0482ae03,
    32'h003e1e13,
    32'h00756333,
    32'h0262a023,
    32'h0075e333,
    32'h00136313,
    32'h0262a023,
    32'h00766333,
    32'h00236313,
    32'h0262a023,
    32'h02e2a423,
    32'h02f2a423,
    32'h0076e333,
    32'h00436313,
    32'h0262a223,
    32'h00838393,
    32'hfdc394e3,
    32'h1f00006f,
    32'h0102a503,
    32'h0142a583,
    32'h0182a603,
    32'h01c2a683,
    32'h00b56333,
    32'h00c36333,
    32'h00d36333,
    32'h0442a383,
    32'h007373b3,
    32'hf2039ae3,
    32'h0402a383,
    32'hf27376e3,
    32'h10c2a303,
    32'hf20312e3,
    32'h1102a303,
    32'h00137313,
    32'hf0031ce3,
    32'h1142a303,
    32'h00200393,
    32'hf07316e3,
    32'h03c2a383,
    32'h00239393,
    32'h10028e13,
    32'h007e03b3,
    32'h018e0e13,
    32'h007e0a63,
    32'h000e2303,
    32'hee0316e3,
    32'h004e0e13,
    32'hff1ff06f,
    32'h00008067,
    32'hf85ff0ef,
    32'h40068713,
    32'h60070793,
    32'h0402a383,
    32'hec77f6e3,
    32'h40e50333,
    32'h40e583b3,
    32'h00100e13,
    32'h00be1e13,
    32'hebc36ce3,
    32'hebc3eae3,
    32'h00024337,
    32'h0262a423,
    32'h20e25337,
    32'h20030313,
    32'h0262a423,
    32'h20e11337,
    32'h80030313,
    32'h0262a423,
    32'h20e11337,
    32'h80030313,
    32'h0262a423,
    32'h00566313,
    32'h0262a023,
    32'h00e66313,
    32'h0262a023,
    32'h00000393,
    32'h08000e13,
    32'h00756333,
    32'h0262a023,
    32'h0075e333,
    32'h00136313,
    32'h0262a023,
    32'h20de1337,
    32'h0262a423,
    32'h20e61337,
    32'h0262a423,
    32'h00070813,
    32'h85881337,
    32'h0262a423,
    32'h8c484337,
    32'h50030313,
    32'h0262a423,
    32'h224e2337,
    32'h20030313,
    32'h0262a423,
    32'ha3cc6337,
    32'h0262a423,
    32'h204c7337,
    32'h20030313,
    32'h0262a423,
    32'ha0484337,
    32'h30030313,
    32'h0262a423,
    32'h00786333,
    32'h00236313,
    32'h0262a223,
    32'h858c3337,
    32'h0262a423,
    32'h8c4c7337,
    32'h0262a423,
    32'h40484337,
    32'h38830313,
    32'h0262a423,
    32'h83884337,
    32'h60030313,
    32'h0262a423,
    32'h8c885337,
    32'h0262a423,
    32'h2ec85337,
    32'h90030313,
    32'h0262a423,
    32'h20dce337,
    32'h20030313,
    32'h0262a423,
    32'h02f80863,
    32'h20e53337,
    32'h80030313,
    32'h0262a423,
    32'h30c01337,
    32'h80030313,
    32'h0262a423,
    32'h30c43337,
    32'h80030313,
    32'h0262a423,
    32'h20080813,
    32'hf41ff06f,
    32'h0076e333,
    32'h00736313,
    32'h0262a223,
    32'h00838393,
    32'hf1c392e3,
    32'h0202a623,
    32'hd3dff06f,
    32'he0dff0ef,
    32'h0402a383,
    32'h00002e37,
    32'h41c383b3,
    32'hd4a3eae3,
    32'hd4b3e8e3,
    32'hd4d3e6e3,
    32'h40d50333,
    32'h40a683b3,
    32'hd5c360e3,
    32'hd3c3eee3,
    32'h40d58333,
    32'h40b683b3,
    32'hd3c368e3,
    32'hd3c3e6e3,
    32'h00024337,
    32'h0262a423,
    32'h02c2a023,
    32'h60600337,
    32'h0262a423,
    32'h00866313,
    32'h0262a023,
    32'h60640337,
    32'h0262a423,
    32'h20ea5337,
    32'h20030313,
    32'h0262a423,
    32'h20e95337,
    32'ha0030313,
    32'h0262a423,
    32'h00014337,
    32'h0262a423,
    32'h20461337,
    32'h0262a423,
    32'h40440737,
    32'h00870713,
    32'h000027b7,
    32'h0482af03,
    32'h003f1f13,
    32'h00000e93,
    32'h00000393,
    32'h01d50333,
    32'h00736333,
    32'h0262a023,
    32'h02e2a423,
    32'h00838393,
    32'hffe3e6e3,
    32'h200e8e93,
    32'hfefee0e3,
    32'h60682337,
    32'h0262a423,
    32'h40695337,
    32'h84830313,
    32'h0262a423,
    32'ha4694337,
    32'h0262a423,
    32'h20443737,
    32'h20070713,
    32'h40401837,
    32'ha8080813,
    32'h404008b7,
    32'h18088893,
    32'h00000e93,
    32'h00000393,
    32'h01d50333,
    32'h00736333,
    32'h0262a023,
    32'h01d58333,
    32'h00736333,
    32'h00136313,
    32'h0262a023,
    32'h02e2a423,
    32'h0302a423,
    32'h0312a423,
    32'h01d68333,
    32'h00736333,
    32'h0262a223,
    32'h00838393,
    32'hfde3e4e3,
    32'h200e8e93,
    32'hfafeeee3,
    32'heb5ff06f
  };
  localparam int unsigned ROM_INDEX_WIDTH = $clog2($size(ROM));

  logic pending_q, action_pending_q;
  logic [CommandWidth-1:0] record_q;
  logic [2:0] scalar_reg_q;
  logic instr_req, instr_valid_q, data_req, data_we, data_gnt, data_valid_q;
  logic [31:0] instr_addr, instr_data_q, instr_offset;
  logic [31:0] data_addr, data_wdata, data_rdata_q, mailbox_rdata, payload_offset;
  logic [PAYLOAD_WORDS*32-1:0] payload;
  logic [3:0] data_be;
  logic read_op, read_arg, issue_row, reject_op, load, store, execute, complete;
  logic select_scalar, invalid_access, invalid_record;
  logic start_action, memory_action, legacy;
  logic [7:0] operation_id;

  assign operation_id = record_q[OP_LSB+:8];
  assign legacy = operation_id inside {8'd1, 8'd2};
  assign invalid_record = (record_q[1:0] != 2'b10) ||
      ((operation_id == 8'd1) && (record_q[CommandWidth-1:SIMD_LSB] != '0));
  assign kernel_active_o = pending_q && !legacy && !invalid_record && (operation_id != '0);
  assign payload_offset = data_addr - PAYLOAD_BASE;
  assign payload = {{PAYLOAD_PAD_BITS{1'b0}}, record_q[CommandWidth-1:A_LSB]};

  // Offset and access width are part of the mailbox register interface.
  assign read_op = !data_we && data_addr == MAILBOX;
  assign issue_row = data_we && legacy && data_addr == MAILBOX + 'h08;
  assign reject_op = data_we && data_addr == MAILBOX + 'h0c;
  assign load = data_we && kernel_active_o && data_addr == MAILBOX + 'h20;
  assign store = data_we && kernel_active_o && data_addr == MAILBOX + 'h24;
  assign execute = data_we && kernel_active_o && data_addr == MAILBOX + 'h28;
  assign complete = data_we && kernel_active_o && data_addr == MAILBOX + 'h2c;
  assign select_scalar = data_we && kernel_active_o && data_addr == MAILBOX + 'h30 &&
                         data_wdata[31:3] == '0;
  assign invalid_access = (data_be != 4'hf) ||
      !(read_op || read_arg || issue_row || reject_op || start_action || complete || select_scalar);

  always_comb begin
    mailbox_rdata = '0;
    read_arg = 1'b0;
    if (!data_we) begin
      if (read_op) begin
        mailbox_rdata = invalid_record ? '0 : 32'(operation_id);
      end else if (payload_offset < 4 * PAYLOAD_WORDS && payload_offset[1:0] == '0) begin
        mailbox_rdata = payload[(payload_offset<<3)+:32];
        read_arg = kernel_active_o;
      end else begin
        case (data_addr)
          MAILBOX + 'h04: begin
            mailbox_rdata = record_q[SIMD_LSB+:32];
            read_arg = legacy;
          end
          MAILBOX + 'h10: begin
            mailbox_rdata = record_q[A_LSB+:ADDR_WIDTH];
            read_arg = kernel_active_o;
          end
          MAILBOX + 'h14: begin
            mailbox_rdata = record_q[B_LSB+:ADDR_WIDTH];
            read_arg = kernel_active_o;
          end
          MAILBOX + 'h18: begin
            mailbox_rdata = record_q[C_LSB+:ADDR_WIDTH];
            read_arg = kernel_active_o;
          end
          MAILBOX + 'h1c: begin
            mailbox_rdata = record_q[DST_LSB+:ADDR_WIDTH];
            read_arg = kernel_active_o;
          end
          MAILBOX + 'h34: begin
            mailbox_rdata = scalar_rdata_i[31:0];
            read_arg = kernel_active_o;
          end
          MAILBOX + 'h38: begin
            mailbox_rdata = scalar_rdata_i[63:32];
            read_arg = kernel_active_o;
          end
          MAILBOX + 'h3c: begin
            mailbox_rdata = 32'(PAYLOAD_WORDS);
            read_arg = kernel_active_o;
          end
          MAILBOX + 'h40: begin
            mailbox_rdata = 32'(SRAM_BYTES);
            read_arg = kernel_active_o;
          end
          MAILBOX + 'h44: begin
            mailbox_rdata = 32'(ROW_BYTES - 1);
            read_arg = kernel_active_o;
          end
          MAILBOX + 'h48: begin
            mailbox_rdata = 32'(LANE_BYTES / 4);
            read_arg = kernel_active_o;
          end
          default: begin
          end
        endcase
      end
    end
  end

  assign memory_action = load || store;
  assign start_action = memory_action || execute;
  assign action_kind_o = execute ? 2'd2 : {1'b0, store};
  assign action_addr_o = {data_wdata[31:9], 9'b0};
  assign action_wide_o = data_wdata[8];
  assign action_element_o = data_wdata[7:3];
  assign action_reg_o = memory_action ? data_wdata[2:0] : scalar_reg_q;
  assign action_instruction_o = data_wdata;

  assign cmd_ready_o = rst_ni && !pending_q && !fault_o && !action_fault_i && row_ready_i;
  assign idle_o = !pending_q && (kernel_increment_o == '0);
  assign row_valid_o = rst_ni && !fault_o && pending_q && data_req && issue_row && !invalid_access;
  assign action_valid_o = rst_ni && !fault_o && !action_fault_i && !action_pending_q &&
                          data_req && start_action && !invalid_access;
  // Later accesses, including COMPLETE and scalar reads, wait for the prior
  // action's done pulse. A ready handshake only accepts the action.
  assign data_gnt = rst_ni && !fault_o && !action_fault_i && data_req && !action_pending_q &&
      (invalid_access || (pending_q &&
         (!issue_row || row_ready_i) && (!start_action || action_ready_i)));
  assign instr_offset = instr_addr - ROM_BASE;

  always_comb begin
    row_o = record_q;
    row_o[OP_LSB+:8] = 8'd2;
    row_o[SIMD_LSB+:32] = data_wdata;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      pending_q <= 1'b0;
      action_pending_q <= 1'b0;
      fault_o <= 1'b0;
      record_q <= '0;
      scalar_reg_q <= '0;
      kernel_increment_o <= '0;
      instr_valid_q <= 1'b0;
      instr_data_q <= '0;
      data_valid_q <= 1'b0;
      data_rdata_q <= '0;
    end else begin
      instr_valid_q <= instr_req;
      if (instr_req) begin
        // Ibex prefetches past taken branches. Supply NOPs beyond the ROM.
        instr_data_q <= (instr_offset < 4 * $size(
          ROM
        )) ? ROM[ROM_INDEX_WIDTH'(instr_offset>>2)] : 32'h00000013;
      end
      data_valid_q <= data_gnt;
      kernel_increment_o <= '0;
      if (cmd_valid_i && cmd_ready_o) begin
        pending_q <= 1'b1;
        record_q  <= cmd_i;
      end
      if (action_done_i) action_pending_q <= 1'b0;
      if (data_gnt) begin
        data_rdata_q <= mailbox_rdata;
        if (start_action && !invalid_access) action_pending_q <= 1'b1;
        if (select_scalar && !invalid_access) scalar_reg_q <= data_wdata[2:0];
        if (issue_row || complete || reject_op || invalid_access) pending_q <= 1'b0;
        if (complete && !invalid_access) kernel_increment_o <= 2'd2;
        if (reject_op || invalid_access) fault_o <= 1'b1;
      end
      if (action_fault_i) begin
        pending_q <= 1'b0;
        action_pending_q <= 1'b0;
        fault_o <= 1'b1;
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
