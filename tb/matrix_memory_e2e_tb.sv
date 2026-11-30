module matrix_memory_e2e_tb;
  timeunit 1ns; timeprecision 1ps;
  import matrix_memory_case_pkg::*;

  localparam int unsigned MEMORY_QUEUE = 0;
  localparam int unsigned MATRIX_QUEUE = 1;
  localparam int unsigned VECTOR_QUEUE = 2;
  localparam int unsigned COMMAND_WIDTH = 512;
  localparam int unsigned COUNTER_WIDTH = 32;
  localparam int unsigned TRANSFER_BITS = 2 + 2 * COUNTER_WIDTH + 1 + 34 + 32 + 32;
  localparam int unsigned RESULTS_PER_WORD = HBM_WORD_BYTES / 4;
  localparam int unsigned FIRMWARE_WORDS = 4096 - 32;
  localparam logic [31:0] FIRMWARE_BASE = 'h10080;
  localparam logic [31:0] SUCCESS_RESULT = 'h600dc0de;

  logic clk, rst_n;
  logic host_req = 1'b0, host_gnt, host_we = 1'b0, host_rvalid, host_error;
  logic [31:0] host_addr = '0, host_wdata = '0, host_rdata;
  logic host_irq, done, fault;
  logic [2:0] issue_valid, issue_ready, engine_idle, engine_fault;
  logic [2:0][COMMAND_WIDTH-1:0] issue_payload;
  logic [2:0][1:0] increment;
  logic sram_fault, memory_fault;
  int unsigned memory_commands = 0, matrix_commands = 0;
  int unsigned memory_progress = 0, matrix_progress = 0;
  logic [31:0] firmware_image[FIRMWARE_WORDS];

  logic mu_wvalid, mu_wready, mu_bvalid, mu_bready, mu_berror;
  logic mu_arvalid, mu_arready, mu_rvalid, mu_rready, mu_rerror;
  logic [27:0] mu_waddr, mu_araddr;
  hbm_word_t mu_wdata, mu_rdata;

  assign issue_ready[VECTOR_QUEUE] = 1'b0;
  assign increment[VECTOR_QUEUE] = '0;
  assign engine_idle[VECTOR_QUEUE] = 1'b1;
  assign engine_fault[VECTOR_QUEUE] = 1'b0;
  assign engine_fault[MEMORY_QUEUE] = memory_fault || sram_fault;

  controller_system #(
    .PayloadWidth(COMMAND_WIDTH),
    .CounterWidth(COUNTER_WIDTH)
  ) u_controller (
    .clk_i(clk),
    .rst_ni(rst_n),
    .host_req_i(host_req),
    .host_gnt_o(host_gnt),
    .host_we_i(host_we),
    .host_addr_i(host_addr),
    .host_wdata_i(host_wdata),
    .host_be_i(4'hf),
    .host_rvalid_o(host_rvalid),
    .host_rdata_o(host_rdata),
    .host_error_o(host_error),
    .issue_valid_o(issue_valid),
    .issue_ready_i(issue_ready),
    .issue_payload_o(issue_payload),
    .increment_i(increment),
    .engine_idle_i(engine_idle),
    .engine_fault_i(engine_fault),
    .host_irq_o(host_irq),
    .done_o(done),
    .fault_o(fault)
  );

  matrix_memory_datapath #(
    .CommandWidth(COMMAND_WIDTH),
    .CounterWidth(COUNTER_WIDTH)
  ) u_datapath (
    .clk_i(clk),
    .rst_ni(rst_n),
    .memory_cmd_valid_i(issue_valid[MEMORY_QUEUE]),
    .memory_cmd_ready_o(issue_ready[MEMORY_QUEUE]),
    .memory_cmd_i(issue_payload[MEMORY_QUEUE]),
    .memory_increment_o(increment[MEMORY_QUEUE]),
    .memory_idle_o(engine_idle[MEMORY_QUEUE]),
    .memory_fault_o(memory_fault),
    .matrix_cmd_valid_i(issue_valid[MATRIX_QUEUE]),
    .matrix_cmd_ready_o(issue_ready[MATRIX_QUEUE]),
    .matrix_cmd_i(issue_payload[MATRIX_QUEUE]),
    .matrix_increment_o(increment[MATRIX_QUEUE]),
    .matrix_idle_o(engine_idle[MATRIX_QUEUE]),
    .matrix_fault_o(engine_fault[MATRIX_QUEUE]),
    .sram_fault_o(sram_fault),
    .mu_wvalid_o(mu_wvalid),
    .mu_wready_i(mu_wready),
    .mu_waddr_o(mu_waddr),
    .mu_wdata_o(mu_wdata),
    .mu_bvalid_i(mu_bvalid),
    .mu_bready_o(mu_bready),
    .mu_berror_i(mu_berror),
    .mu_arvalid_o(mu_arvalid),
    .mu_arready_i(mu_arready),
    .mu_araddr_o(mu_araddr),
    .mu_rvalid_i(mu_rvalid),
    .mu_rready_o(mu_rready),
    .mu_rdata_i(mu_rdata),
    .mu_rerror_i(mu_rerror)
  );

  matrix_memory_hbm u_hbm (
    .clk_o(clk),
    .rst_no(rst_n),
    .mu_wvalid_i(mu_wvalid),
    .mu_wready_o(mu_wready),
    .mu_waddr_i(mu_waddr),
    .mu_wdata_i(mu_wdata),
    .mu_bvalid_o(mu_bvalid),
    .mu_bready_i(mu_bready),
    .mu_berror_o(mu_berror),
    .mu_arvalid_i(mu_arvalid),
    .mu_arready_o(mu_arready),
    .mu_araddr_i(mu_araddr),
    .mu_rvalid_o(mu_rvalid),
    .mu_rready_i(mu_rready),
    .mu_rdata_o(mu_rdata),
    .mu_rerror_o(mu_rerror)
  );

  function automatic logic [COMMAND_WIDTH-1:0] transfer_record(
    input logic store, input logic [33:0] hbm_address, input logic [31:0] sram_address,
    input logic [31:0] length_bytes, input logic [COUNTER_WIDTH-1:0] matrix_wait);
    return {
      {(COMMAND_WIDTH - TRANSFER_BITS) {1'b0}},
      length_bytes,
      sram_address,
      hbm_address,
      store,
      {COUNTER_WIDTH{1'b0}},
      matrix_wait,
      2'b00
    };
  endfunction

  localparam logic [COMMAND_WIDTH-1:0] EXPECTED_GEMM = {
    192'b0,
    16'h000c,
    16'(REDUCTION),
    16'(COLS),
    16'(ROWS),
    64'b0,
    SRAM_C,
    SRAM_B,
    SRAM_A,
    32'b0,
    32'd4,
    32'h00000101
  };

  // The independent progress totals track what the engines publish at the issue boundary.
  always @(posedge clk) begin
    if (rst_n) begin
      if ($isunknown({issue_valid, issue_ready, increment, engine_fault, fault, done})) begin
        $fatal(1, "Unknown controller or engine signal");
      end
      if (fault || (|engine_fault)) begin
        $fatal(1, "Controller or engine fault: controller=%b memory=%b matrix=%b SRAM=%b", fault,
               memory_fault, engine_fault[MATRIX_QUEUE], sram_fault);
      end
      if (issue_valid[VECTOR_QUEUE]) begin
        $fatal(1, "Unexpected Vector command");
      end
      if (issue_valid[MATRIX_QUEUE] && memory_progress != 4) begin
        $fatal(1, "Matrix command offered at Memory progress %0d, expected 4", memory_progress);
      end
      if (issue_valid[MEMORY_QUEUE] && memory_commands == 2 && matrix_progress != 3) begin
        $fatal(1, "Store offered at Matrix progress %0d, expected 3", matrix_progress);
      end
      if (issue_valid[MEMORY_QUEUE] && issue_ready[MEMORY_QUEUE]) begin
        logic [COMMAND_WIDTH-1:0] expected;
        case (memory_commands)
          0: expected = transfer_record(1'b0, HBM_A, SRAM_A, A_BYTES, 0);
          1: expected = transfer_record(1'b0, HBM_B, SRAM_B, B_BYTES, 0);
          2: expected = transfer_record(1'b1, HBM_C, SRAM_C, C_BYTES, 3);
          default: $fatal(1, "Unexpected extra Memory command");
        endcase
        if (issue_payload[MEMORY_QUEUE] !== expected) begin
          $fatal(1, "Memory command %0d: expected %h, got %h", memory_commands, expected,
                 issue_payload[MEMORY_QUEUE]);
        end
        memory_commands <= memory_commands + 1;
      end
      if (issue_valid[MATRIX_QUEUE] && issue_ready[MATRIX_QUEUE]) begin
        if (matrix_commands != 0 || memory_commands != 2) begin
          $fatal(1, "Unexpected Matrix command order");
        end
        if (issue_payload[MATRIX_QUEUE] !== EXPECTED_GEMM) begin
          $fatal(1, "Matrix command: expected %h, got %h", EXPECTED_GEMM,
                 issue_payload[MATRIX_QUEUE]);
        end
        matrix_commands <= matrix_commands + 1;
      end
      memory_progress <= memory_progress + 32'(increment[MEMORY_QUEUE]);
      matrix_progress <= matrix_progress + 32'(increment[MATRIX_QUEUE]);
      if (done && (memory_progress != 6 || matrix_progress != 3 || engine_idle !== '1 ||
                   u_hbm.mu_hbm_writes != C_WORDS)) begin
        $fatal(1, "Controller completed before the engines drained");
      end
    end
  end

  task automatic host_access(input bit write_access, input logic [31:0] address,
                             input logic [31:0] data, output logic [31:0] response);
    @(negedge clk);
    host_req   = 1'b1;
    host_we    = write_access;
    host_addr  = address;
    host_wdata = data;
    for (int cycle = 0; cycle < 100; cycle++) begin
      @(posedge clk);
      if (host_gnt === 1'b1) begin
        @(negedge clk);
        host_req = 1'b0;
        if (host_rvalid !== 1'b1 || host_error !== 1'b0) begin
          $fatal(1, "Controller host response failed at %08h", address);
        end
        response = host_rdata;
        return;
      end
    end
    $fatal(1, "Controller host grant timed out at %08h", address);
  endtask

  task automatic host_write(input logic [31:0] address, input logic [31:0] data);
    logic [31:0] unused_response;
    host_access(1'b1, address, data, unused_response);
  endtask

  task automatic check_csr(input logic [31:0] address, input logic [31:0] expected);
    logic [31:0] response;
    host_access(1'b0, address, '0, response);
    if (response !== expected) begin
      $fatal(1, "Controller CSR %03h: expected %08h, got %08h", address, expected, response);
    end
  endtask

  task automatic readback_output(input bit corrupt_expected);
    hbm_word_t actual, expected;
    logic [33:0] address;
    for (int word_index = 0; word_index < C_WORDS; word_index++) begin
      address = HBM_C + 34'(word_index * HBM_WORD_BYTES);
      u_hbm.hbm_read(address, actual);
      expected = c_expected_word(word_index);
      if (corrupt_expected && word_index == C_WORDS - 1) begin
        expected[32*(RESULTS_PER_WORD-1)] = ~expected[32*(RESULTS_PER_WORD-1)];
      end
      for (int lane = 0; lane < RESULTS_PER_WORD; lane++) begin
        if (actual[32*lane+:32] !== expected[32*lane+:32]) begin
          $fatal(1, {"MATRIX_MEMORY_E2E_MISMATCH address=%09h lane=%0d ",
                     "expected=%08h actual=%08h"}, address, lane, expected[32*lane+:32],
                 actual[32*lane+:32]);
        end
      end
    end
  endtask

  initial begin
    string firmware_path;
    int unsigned image_words;
    int corrupt_expected;
    if (!$value$plusargs(
        "firmware=%s", firmware_path
      ) || !$value$plusargs(
        "firmware_words=%d", image_words
      ) || image_words == 0 || image_words > FIRMWARE_WORDS) begin
      $fatal(1, "Supply +firmware and +firmware_words for the controller image");
    end
    $readmemh(firmware_path, firmware_image, 0, image_words - 1);

    wait (rst_n === 1'b1);
    u_hbm.hbm_write(HBM_A, a_word());
    u_hbm.hbm_write(HBM_B, b_word());
    for (int word_index = 0; word_index < C_WORDS; word_index++) begin
      u_hbm.hbm_write(HBM_C + 34'(word_index * HBM_WORD_BYTES), c_initial_word());
    end

    for (int unsigned word_index = 0; word_index < image_words; word_index++) begin
      if ($isunknown(firmware_image[word_index])) begin
        $fatal(1, "Missing or invalid firmware word %0d", word_index);
      end
      host_write(FIRMWARE_BASE + word_index * 4, firmware_image[word_index]);
    end
    check_csr('h000, 1);
    host_write('h018, 3);
    host_write('h004, 1);
    for (int cycle = 0; cycle < 30000; cycle++) begin
      @(negedge clk);
      if (done === 1'b1) break;
    end
    if (done !== 1'b1 || host_irq !== 1'b1 || fault !== 1'b0) begin
      $fatal(1, "Firmware completion missing: memory progress=%0d matrix progress=%0d",
             memory_progress, matrix_progress);
    end

    check_csr('h008, 3);
    check_csr('h010, SUCCESS_RESULT);
    check_csr('h014, 1);
    check_csr('h020, 6);
    check_csr('h024, 3);
    check_csr('h028, 0);
    check_csr('h040, 3);
    host_write('h014, 1);
    if (host_irq !== 1'b0 || done !== 1'b1) begin
      $fatal(1, "Completion acknowledgement failed");
    end

    if (!$value$plusargs("corrupt_expected=%d", corrupt_expected)) corrupt_expected = 0;
    readback_output(corrupt_expected != 0);
    if (memory_commands != 3 || matrix_commands != 1 ||
        memory_progress != 6 || matrix_progress != 3 ||
        u_hbm.tlc_writes != 2 + C_WORDS || u_hbm.tlc_reads != C_WORDS ||
        u_hbm.mu_hbm_writes != C_WORDS || u_hbm.mu_hbm_reads != 2) begin
      $fatal(1, {"Unexpected command, progress or HBM totals: commands=%0d/%0d progress=%0d/%0d ",
                 "TLC writes/reads=%0d/%0d MU writes/reads=%0d/%0d"}, memory_commands,
             matrix_commands, memory_progress, matrix_progress, u_hbm.tlc_writes, u_hbm.tlc_reads,
             u_hbm.mu_hbm_writes, u_hbm.mu_hbm_reads);
    end
    $display({"RESULT matrix_memory_e2e memory_commands=%0d matrix_commands=%0d ",
              "memory_progress=%0d matrix_progress=%0d tlc_writes=%0d tlc_reads=%0d ",
              "mu_writes=%0d mu_reads=%0d results=64 PASS"}, memory_commands, matrix_commands,
               memory_progress, matrix_progress, u_hbm.tlc_writes, u_hbm.tlc_reads,
               u_hbm.mu_hbm_writes, u_hbm.mu_hbm_reads);
    $finish;
  end

  initial begin
    #1ms;
    $fatal(1, "Matrix/Memory end-to-end test timed out");
  end
endmodule
