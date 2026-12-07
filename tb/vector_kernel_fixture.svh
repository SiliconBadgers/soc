localparam logic [33:0] HBM_INTERMEDIATE = 34'h7000;
localparam logic [31:0] SRAM_INTERMEDIATE = 32'h1000;
localparam logic [31:0] SRAM_RELOADED = 32'h1200;
localparam logic [31:0] KERNEL_ADD = 32'h208c0100;
localparam logic [31:0] KERNEL_SUB = 32'h22906200;
localparam int KERNEL_SETUP_ACTIONS = 4;
localparam int KERNEL_SIMD_ACTIONS = KERNEL_SETUP_ACTIONS + 2 * 32;
int unsigned kernel_simd_actions;
int unsigned kernel_completions;
wire kernel_action_valid = u_system.u_datapath.u_vector_dispatch.action_valid_o;
wire kernel_simd_accepted = kernel_action_valid &&
                            u_system.u_datapath.u_vector_dispatch.action_ready_i &&
                            u_system.u_datapath.u_vector_dispatch.action_kind_o == 2'd2;
wire [31:0] kernel_instruction = u_system.u_datapath.u_vector_dispatch.action_instruction_o;
wire [1:0] kernel_increment = u_system.u_datapath.u_vector_dispatch.kernel_increment_o;

always @(posedge clk) begin
  if (!rst_n) begin
    kernel_simd_actions <= 0;
    kernel_completions  <= 0;
  end else if (scenario == VectorKernel) begin
    if (kernel_simd_accepted) begin
      int action_index;
      logic [31:0] expected;
      action_index = int'(kernel_simd_actions) % KERNEL_SIMD_ACTIONS;
      case (action_index)
        0: expected = 32'h00024000;  // Set VL to one.
        1: expected = 32'h20e25200;  // Set S0 to two.
        2: expected = 32'h20e10800;  // Double S0.
        3: expected = 32'h00010000;  // Set VL from S0.
        default: expected = action_index[0] ? KERNEL_SUB : KERNEL_ADD;
      endcase
      if (kernel_instruction !== expected)
        $fatal(
          1,
          "VECTOR_RUN SIMD action %0d expected=%08h actual=%08h",
          kernel_simd_actions,
          expected,
          kernel_instruction
        );
      kernel_simd_actions <= kernel_simd_actions + 1;
    end
    if (kernel_increment != 0) begin
      if (kernel_increment != 2 ||
            kernel_simd_actions != (kernel_completions + 1) * KERNEL_SIMD_ACTIONS)
        $fatal(
          1,
          "VECTOR_RUN completed with %0d SIMD actions across %0d commands",
          kernel_simd_actions,
          kernel_completions + 1
        );
      kernel_completions <= kernel_completions + 1;
    end
  end else if (scenario == VectorKernelFault &&
               (kernel_action_valid || kernel_increment != 0)) begin
    $fatal(1, "Malformed VECTOR_RUN offered a kernel action or reported progress");
  end
end

function automatic command_t vector_run_record(input logic [31:0] a, input logic [31:0] dst,
                                               input logic [31:0] memory_wait, input bit use_c = 1);
  return {276'b0, use_c, SRAM_C, 32'b0, 1'b0, dst, SRAM_B, a, 8'd3, 32'b0, memory_wait, 2'b10};
endfunction

function automatic command_t kernel_expected_record(input int queue, input int index);
  case (queue)
    MEMORY_QUEUE:
    case (index)
      0: return transfer_record(0, HBM_A, SRAM_A, SRAM_ROW_BYTES);
      1: return transfer_record(0, HBM_B, SRAM_B, SRAM_ROW_BYTES);
      2: return transfer_record(0, HBM_C, SRAM_C, SRAM_ROW_BYTES);
      3: return transfer_record(1, HBM_INTERMEDIATE, SRAM_INTERMEDIATE, SRAM_ROW_BYTES, 0, 2);
      4: return transfer_record(0, HBM_INTERMEDIATE, SRAM_RELOADED, SRAM_ROW_BYTES);
      5: return transfer_record(1, HBM_RESULT, SRAM_RESULT, SRAM_ROW_BYTES, 0, 4);
      default: return 'x;
    endcase
    VECTOR_QUEUE:
    case (index)
      0: return vector_run_record(SRAM_A, SRAM_INTERMEDIATE, 6);
      1: return vector_run_record(SRAM_RELOADED, SRAM_RESULT, 10);
      default: return 'x;
    endcase
    default: return 'x;
  endcase
endfunction

task automatic check_kernel_dependencies(input int queue, input int index);
  if (queue == MEMORY_QUEUE) begin
    if ((index == 3 && progress[VECTOR_QUEUE] < 2) ||
          (index == 5 && progress[VECTOR_QUEUE] < 4)) begin
      $fatal(1, "HBM store %0d offered before its VECTOR_RUN completed", index);
    end
  end else if (queue == VECTOR_QUEUE) begin
    if ((index == 0 && progress[MEMORY_QUEUE] < 6) ||
          (index == 1 && progress[MEMORY_QUEUE] < 10)) begin
      $fatal(1, "VECTOR_RUN %0d offered before its source rows were loaded", index);
    end
  end
endtask

function automatic int kernel_a(input int cell_index);
  return 1009 * cell_index - 61043;
endfunction

function automatic int kernel_b(input int cell_index);
  return 131 * (cell_index % 17) - 912;
endfunction

function automatic int kernel_c(input int cell_index);
  return 701 - 41 * cell_index;
endfunction

task automatic seed_kernel_hbm();
  for (int word_idx = 0; word_idx < WORDS_PER_ROW; word_idx++) begin
    hbm_word_t a, b, c;
    for (int lane = 0; lane < LOGITS_PER_WORD; lane++) begin
      int idx;
      idx = word_idx * LOGITS_PER_WORD + lane;
      a[32*lane+:32] = kernel_a(idx);
      b[32*lane+:32] = kernel_b(idx);
      c[32*lane+:32] = kernel_c(idx);
    end
    u_hbm.hbm_write(HBM_A + 34'(word_idx * HBM_WORD_BYTES), a);
    u_hbm.hbm_write(HBM_B + 34'(word_idx * HBM_WORD_BYTES), b);
    u_hbm.hbm_write(HBM_C + 34'(word_idx * HBM_WORD_BYTES), c);
    u_hbm.hbm_write(HBM_INTERMEDIATE + 34'(word_idx * HBM_WORD_BYTES), c_initial_word());
    u_hbm.hbm_write(HBM_RESULT + 34'(word_idx * HBM_WORD_BYTES), c_initial_word());
  end
endtask

task automatic check_kernel_output(input logic [33:0] address, input int runs);
  for (int word_idx = 0; word_idx < WORDS_PER_ROW; word_idx++) begin
    hbm_word_t actual;
    u_hbm.hbm_read(address + 34'(word_idx * HBM_WORD_BYTES), actual);
    for (int lane = 0; lane < LOGITS_PER_WORD; lane++) begin
      int idx;
      logic [31:0] expected;
      idx = word_idx * LOGITS_PER_WORD + lane;
      expected = kernel_a(idx) + runs * (kernel_b(idx) - kernel_c(idx));
      if (corrupt_expected != 0 && runs == 2 && idx == 0) expected ^= 1;
      if (actual[32*lane+:32] !== expected) begin
        $fatal(1, {"VECTOR_KERNEL_MISMATCH run=%0d hbm=%09h word=%0d lane=%0d ",
                   "expected=%08h actual=%08h"}, runs, address, word_idx, lane, expected,
               actual[32*lane+:32]);
      end
    end
  end
endtask
