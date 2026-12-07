localparam int NORM_RESULTS = 2048;
localparam int NORM_BYTES = NORM_RESULTS * 4;
localparam int NORM_WORDS = NORM_BYTES / HBM_WORD_BYTES;
localparam int NORM_INPUT = 'h20000;
localparam int NORM_WEIGHTS = 'h22000;
localparam int NORM_CONSTANTS = 'h24000;
localparam int NORM_OUTPUT = 'h26000;
localparam int NORM_HBM_READS = 2 * NORM_WORDS + WORDS_PER_ROW;
localparam int NORM_HBM_WRITES = NORM_WORDS;
localparam int NORM_HOST_WRITES = NORM_HBM_READS + NORM_HBM_WRITES;
localparam int NORM_SIMD_ACTIONS = 10 + (NORM_RESULTS / 4) * 4;
localparam int NORM_ALL_ACTIONS = 12 + (NORM_RESULTS / 4) * 8;
localparam logic [31:0] NORM_RSQRT_S2 = (5 << 29) | (17 << 22) | (10 << 18) | (10 << 13);
logic [31:0] norm_fixture[3*NORM_RESULTS];
int unsigned norm_simd_actions, norm_all_actions, norm_rsqrt_actions;
wire norm_action_accepted = u_system.u_datapath.u_vector_dispatch.action_valid_o &&
                            u_system.u_datapath.u_vector_dispatch.action_ready_i;

always @(posedge clk) begin
  if (!rst_n) begin
    norm_simd_actions <= 0;
    norm_all_actions <= 0;
    norm_rsqrt_actions <= 0;
  end else if (scenario == QwenRmsnorm && norm_action_accepted) begin
    norm_all_actions <= norm_all_actions + 1;
    if (kernel_simd_accepted) begin
      norm_simd_actions <= norm_simd_actions + 1;
      if (kernel_instruction == NORM_RSQRT_S2) norm_rsqrt_actions <= norm_rsqrt_actions + 1;
    end
  end
end

function automatic command_t norm_expected_record(input int queue, input int index);
  case (queue)
    MEMORY_QUEUE:
    case (index)
      0: return transfer_record(0, 34'(NORM_INPUT), NORM_INPUT, NORM_BYTES);
      1: return transfer_record(0, 34'(NORM_WEIGHTS), NORM_WEIGHTS, NORM_BYTES);
      2: return transfer_record(0, 34'(NORM_CONSTANTS), NORM_CONSTANTS, SRAM_ROW_BYTES);
      3: return transfer_record(1, 34'(NORM_OUTPUT), NORM_OUTPUT, NORM_BYTES, 0, 2);
      default: return 'x;
    endcase
    VECTOR_QUEUE:
    if (index == 0)
      return {276'b0, 1'b1, 32'(NORM_CONSTANTS), 32'b0, 1'b0,
              32'(NORM_OUTPUT), 32'(NORM_WEIGHTS), 32'(NORM_INPUT), 8'd5, 32'b0, 32'd6, 2'b10};
    default: return 'x;
  endcase
  return 'x;
endfunction

function automatic int norm_expected_commands(input int queue);
  case (queue)
    MEMORY_QUEUE: return 4;
    VECTOR_QUEUE: return 1;
    default: return 0;
  endcase
endfunction

function automatic int norm_expected_progress(input int queue);
  return 2 * norm_expected_commands(queue);
endfunction

task automatic norm_check_dependency(input int queue, input int index);
  if (queue == VECTOR_QUEUE && progress[MEMORY_QUEUE] < 6)
    $fatal(1, "RMSNorm command offered before input HBM loads completed");
  if (queue == MEMORY_QUEUE && index == 3 && progress[VECTOR_QUEUE] < 2)
    $fatal(1, "RMSNorm HBM output store offered before Vector completed");
endtask

task automatic norm_read_fixture();
  string fixture_path;
  int fixture_fd;
  if (!$value$plusargs("qwen_rmsnorm_fixture=%s", fixture_path))
    $fatal(1, "RMSNorm requires +qwen_rmsnorm_fixture=<path>");
  fixture_fd = $fopen(fixture_path, "r");
  if (fixture_fd == 0) $fatal(1, "Cannot open RMSNorm fixture %s", fixture_path);
  $fclose(fixture_fd);
  $readmemh(fixture_path, norm_fixture);
  foreach (norm_fixture[i]) begin
    if ($isunknown(norm_fixture[i]) || norm_fixture[i][30:23] == 8'hff)
      $fatal(1, "Missing or nonfinite RMSNorm fixture word %0d", i);
  end
endtask

task automatic norm_seed_inputs();
  for (int i = 0; i < NORM_WORDS; ++i) begin
    hbm_word_t x, w;
    for (int j = 0; j < LOGITS_PER_WORD; ++j) begin
      x[j*32+:32] = norm_fixture[i*LOGITS_PER_WORD+j];
      w[j*32+:32] = norm_fixture[NORM_RESULTS+i*LOGITS_PER_WORD+j];
    end
    u_hbm.hbm_write(34'(NORM_INPUT + i * HBM_WORD_BYTES), x);
    u_hbm.hbm_write(34'(NORM_WEIGHTS + i * HBM_WORD_BYTES), w);
    u_hbm.hbm_write(34'(NORM_OUTPUT + i * HBM_WORD_BYTES), c_initial_word());
  end
  for (int i = 0; i < WORDS_PER_ROW; ++i) begin
    hbm_word_t constants;
    constants = '0;
    // Lane zero, element zero and one. Other lanes are inactive during the load/reduce.
    if (i == 0) constants[63:0] = {32'h358637bd, 32'h3a000000};  // 1e-6, 1/2048
    u_hbm.hbm_write(34'(NORM_CONSTANTS + i * HBM_WORD_BYTES), constants);
  end
endtask

task automatic norm_check_output();
  real max_abs, max_rel;
  int differing_bits;
  max_abs = 0.0;
  max_rel = 0.0;
  differing_bits = 0;
  if (norm_simd_actions != NORM_SIMD_ACTIONS || norm_all_actions != NORM_ALL_ACTIONS ||
      norm_rsqrt_actions != 1)
    $fatal(1, "RMSNorm actions=%0d SIMD=%0d RSQRT=%0d expected=%0d/%0d/1",
           norm_all_actions, norm_simd_actions, norm_rsqrt_actions,
           NORM_ALL_ACTIONS, NORM_SIMD_ACTIONS);
  for (int i = 0; i < NORM_WORDS; ++i) begin
    hbm_word_t output_word;
    u_hbm.hbm_read(34'(NORM_OUTPUT + i * HBM_WORD_BYTES), output_word);
    if (corrupt_expected == 0) $display("QWEN_RMSNORM_OUTPUT beat=%0d bits=%0128h", i, output_word);
    for (int j = 0; j < LOGITS_PER_WORD; ++j) begin
      int channel;
      logic [31:0] actual_bits, expected_bits;
      real actual, expected, error, magnitude;
      channel = i * LOGITS_PER_WORD + j;
      actual_bits = output_word[j*32+:32];
      expected_bits = norm_fixture[2*NORM_RESULTS+channel];
      if ($isunknown(actual_bits) || actual_bits[30:23] == 8'hff)
        $fatal(1, "QWEN_RMSNORM_MISMATCH channel=%0d actual_bits=%08h expected_bits=%08h",
               channel, actual_bits, expected_bits);
      actual = real'($bitstoshortreal(actual_bits));
      expected = real'($bitstoshortreal(expected_bits));
      if (corrupt_expected != 0 && channel == 0) expected += 1.0;
      error = actual > expected ? actual - expected : expected - actual;
      magnitude = expected < 0.0 ? -expected : expected;
      if (error > 1e-8 + 4e-6 * magnitude)
        $fatal(1, "QWEN_RMSNORM_MISMATCH channel=%0d actual=%0.9g expected=%0.9g abs=%0.9g",
               channel, actual, expected, error);
      if (error > max_abs) max_abs = error;
      if (magnitude != 0.0 && error / magnitude > max_rel) max_rel = error / magnitude;
      if (actual_bits != expected_bits) ++differing_bits;
    end
  end
  $display("QWEN_RMSNORM_RESULTS channels=%0d max_abs=%0.9g max_rel=%0.9g bitwise_differences=%0d",
           NORM_RESULTS, max_abs, max_rel, differing_bits);
endtask
