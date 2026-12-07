localparam logic [31:0] QWEN_WGATE_ADDR = 'h20000;
localparam logic [31:0] QWEN_WUP_ADDR = 'h20200;
localparam logic [31:0] QWEN_WDOWN_ADDR = 'h20400;
localparam logic [31:0] QWEN_X_ADDR = 'h20600;
localparam logic [31:0] QWEN_CONST_ADDR = 'h20800;
localparam logic [31:0] QWEN_GATE_ADDR = 'h20a00;
localparam logic [31:0] QWEN_UP_ADDR = 'h20c00;
localparam logic [31:0] QWEN_PRODUCT_ADDR = 'h20e00;
localparam logic [31:0] QWEN_DOWN_ADDR = 'h21000;
localparam logic [31:0] QWEN_SILU_ADDR = 'h21200;
localparam int QWEN_HBM_READS = 4 + WORDS_PER_ROW;
localparam int QWEN_HBM_WRITES = 3 + 2 * C_WORDS;
localparam int QWEN_HOST_WRITES = QWEN_HBM_READS + QWEN_HBM_WRITES;
localparam int QWEN_RESULTS = 5 * ROWS * COLS;

// Each fixture beat is serialized as sixteen 32-bit words, low lane first.
localparam int QWEN_WGATE_OFFSET = 0;
localparam int QWEN_WUP_OFFSET = QWEN_WGATE_OFFSET + LOGITS_PER_WORD;
localparam int QWEN_WDOWN_OFFSET = QWEN_WUP_OFFSET + LOGITS_PER_WORD;
localparam int QWEN_X_OFFSET = QWEN_WDOWN_OFFSET + LOGITS_PER_WORD;
localparam int QWEN_CONST_OFFSET = QWEN_X_OFFSET + LOGITS_PER_WORD;
localparam int QWEN_GATE_OFFSET = QWEN_CONST_OFFSET + SRAM_ROW_BYTES / 4;
localparam int QWEN_UP_OFFSET = QWEN_GATE_OFFSET + LOGITS_PER_WORD;
localparam int QWEN_SILU_OFFSET = QWEN_UP_OFFSET + LOGITS_PER_WORD;
localparam int QWEN_PRODUCT_OFFSET = QWEN_SILU_OFFSET + ROWS * COLS;
localparam int QWEN_DOWN_OFFSET = QWEN_PRODUCT_OFFSET + LOGITS_PER_WORD;
logic [31:0] qwen_fixture_words[QWEN_DOWN_OFFSET + ROWS * COLS];

localparam int QWEN_MEMORY_COMMANDS = 13;
localparam int QWEN_MATRIX_COMMANDS = 3;
localparam int QWEN_VECTOR_COMMANDS = 1;
localparam int QWEN_LOAD_PROGRESS = 10;
localparam int QWEN_GATE_PROGRESS = 3;
localparam int QWEN_UP_PROGRESS = 6;
localparam int QWEN_DOWN_PROGRESS = 9;
localparam int QWEN_ACT_PROGRESS = 2;
localparam int QWEN_SIMD_ACTIONS = 1012;
localparam int QWEN_SILU_MAX_ULPS = 4;
int unsigned qwen_simd_actions;

function automatic int qwen_expected_commands(input int queue);
  case (queue)
    MEMORY_QUEUE: return QWEN_MEMORY_COMMANDS;
    MATRIX_QUEUE: return QWEN_MATRIX_COMMANDS;
    VECTOR_QUEUE: return QWEN_VECTOR_COMMANDS;
    default: return 0;
  endcase
endfunction

function automatic int unsigned qwen_expected_progress(input int queue);
  return (queue == MATRIX_QUEUE ? 3 : 2) * qwen_expected_commands(queue);
endfunction

function automatic command_t qwen_move(input bit store, input logic [31:0] addr,
                                       input logic [31:0] length, input int matrix_wait = 0,
                                       input int vector_wait = 0);
  return transfer_record(store, 34'(addr), addr, length, matrix_wait, vector_wait);
endfunction

function automatic command_t qwen_memory_record(input int index);
  case (index)
    0: return qwen_move(0, QWEN_WGATE_ADDR, HBM_WORD_BYTES);
    1: return qwen_move(0, QWEN_WUP_ADDR, HBM_WORD_BYTES);
    2: return qwen_move(0, QWEN_WDOWN_ADDR, HBM_WORD_BYTES);
    3: return qwen_move(0, QWEN_X_ADDR, HBM_WORD_BYTES);
    4: return qwen_move(0, QWEN_CONST_ADDR, SRAM_ROW_BYTES);
    5: return qwen_move(1, QWEN_GATE_ADDR, HBM_WORD_BYTES, QWEN_GATE_PROGRESS);
    6: return qwen_move(1, QWEN_UP_ADDR, HBM_WORD_BYTES, QWEN_UP_PROGRESS);
    7: return qwen_move(1, QWEN_PRODUCT_ADDR, HBM_WORD_BYTES, QWEN_UP_PROGRESS, QWEN_ACT_PROGRESS);
    8, 9, 10, 11:
    return transfer_record(
      1,
      34'(QWEN_SILU_ADDR + (index - 8) * HBM_WORD_BYTES),
      QWEN_SILU_ADDR + (index - 8) * SRAM_ROW_BYTES,
      HBM_WORD_BYTES,
      QWEN_UP_PROGRESS,
      QWEN_ACT_PROGRESS
    );
    12: return qwen_move(1, QWEN_DOWN_ADDR, C_BYTES, QWEN_DOWN_PROGRESS, QWEN_ACT_PROGRESS);
    default: return 'x;
  endcase
endfunction

function automatic command_t qwen_matrix_record(input int index);
  logic [15:0][31:0] words = '0;
  words[0] = 'h101;
  words[1] = QWEN_LOAD_PROGRESS;
  words[2] = index == 2 ? QWEN_ACT_PROGRESS : 0;
  case (index)
    0: {words[3], words[4], words[5]} = {QWEN_WGATE_ADDR, QWEN_X_ADDR, QWEN_GATE_ADDR};
    1: {words[3], words[4], words[5]} = {QWEN_WUP_ADDR, QWEN_X_ADDR, QWEN_UP_ADDR};
    2: {words[3], words[4], words[5]} = {QWEN_WDOWN_ADDR, QWEN_PRODUCT_ADDR, QWEN_DOWN_ADDR};
    default: return 'x;
  endcase
  words[8] = {16'(COLS), 16'(ROWS)};
  words[9] = {7'b0, (index == 2 ? 3'd0 : 3'd4), 2'b0, 2'b11, 2'b0, 16'(REDUCTION)};
  if (index != 2) begin
    words[10] = 1;
    words[11] = 7;
  end
  return words;
endfunction

function automatic command_t qwen_expected_record(input int queue, input int index);
  case (queue)
    MEMORY_QUEUE: return qwen_memory_record(index);
    MATRIX_QUEUE: return qwen_matrix_record(index);
    VECTOR_QUEUE: begin
      command_t words;
      words = vector_record(4, QWEN_GATE_ADDR, QWEN_UP_ADDR, QWEN_PRODUCT_ADDR, QWEN_LOAD_PROGRESS,
                            QWEN_UP_PROGRESS);
      words[234:203] = QWEN_CONST_ADDR;
      words[235] = 1'b1;
      return words;
    end
    default: return 'x;
  endcase
endfunction

task automatic check_qwen_dependencies(input int queue, input int index);
  command_t expected = qwen_expected_record(queue, index);
  bit early;
  case (queue)
    MEMORY_QUEUE:
    early = progress[MATRIX_QUEUE] < expected[33:2] || progress[VECTOR_QUEUE] < expected[65:34];
    MATRIX_QUEUE:
    early = progress[MEMORY_QUEUE] < expected[63:32] || progress[VECTOR_QUEUE] < expected[95:64];
    VECTOR_QUEUE:
    early = progress[MEMORY_QUEUE] < expected[33:2] || progress[MATRIX_QUEUE] < expected[65:34];
    default: early = 1;
  endcase
  if (early) begin
    $fatal(1, "Qwen gated MLP queue %0d offered command %0d before its inputs were ready", queue,
           index);
  end
endtask

always @(posedge clk) begin
  if (!rst_n) begin
    qwen_simd_actions <= 0;
  end else if (scenario == QwenGatedMlp) begin
    if (kernel_simd_accepted) qwen_simd_actions <= qwen_simd_actions + 1;
    if (kernel_increment != 0 &&
        (kernel_increment != QWEN_ACT_PROGRESS || qwen_simd_actions != QWEN_SIMD_ACTIONS)) begin
      $fatal(1, "Qwen gated MLP Vector completed with progress=%0d and SIMD actions=%0d",
             kernel_increment, qwen_simd_actions);
    end
  end
end

task automatic read_qwen_fixture();
  string path, extra;
  int fd;
  if (!$value$plusargs("qwen_fixture=%s", path)) begin
    $fatal(1, "The qwen_gated_mlp scenario requires +qwen_fixture");
  end
  fd = $fopen(path, "r");
  if (!fd) $fatal(1, "Cannot open Qwen gated MLP fixture %s", path);
  foreach (qwen_fixture_words[i]) begin
    if ($fscanf(fd, "%h", qwen_fixture_words[i]) != 1 || $isunknown(qwen_fixture_words[i])) begin
      $fatal(1, "Invalid Qwen gated MLP fixture word %0d", i);
    end
  end
  if ($fscanf(fd, "%s", extra) == 1) $fatal(1, "Trailing Qwen gated MLP fixture data");
  $fclose(fd);
endtask

function automatic hbm_word_t qwen_fixture_beat(input int word_offset);
  hbm_word_t data;
  for (int lane = 0; lane < LOGITS_PER_WORD; lane++) begin
    data[32*lane+:32] = qwen_fixture_words[word_offset+lane];
  end
  return data;
endfunction

task automatic write_qwen_region(input logic [33:0] addr, input int beats, input int offset);
  for (int beat = 0; beat < beats; beat++) begin
    hbm_word_t data;
    data = offset < 0 ? c_initial_word() : qwen_fixture_beat(offset + beat * LOGITS_PER_WORD);
    u_hbm.hbm_write(addr + 34'(beat * HBM_WORD_BYTES), data);
  end
endtask

function automatic bit qwen_silu_matches(input logic [31:0] actual, input logic [31:0] expected,
                                         output real abs_error, output int unsigned ulps);
  real delta;
  abs_error = 0.0;
  ulps = 0;
  if ($isunknown({actual, expected}) || actual[30:23] == 8'hff || expected[30:23] == 8'hff) begin
    return 0;
  end
  if (actual[30:0] == '0 && expected[30:0] == '0) return 1;
  if (actual[31] != expected[31]) return 0;
  delta = real'($bitstoshortreal(actual)) - real'($bitstoshortreal(expected));
  abs_error = delta < 0.0 ? -delta : delta;
  ulps = actual >= expected ? actual - expected : expected - actual;
  return ulps <= QWEN_SILU_MAX_ULPS;
endfunction

task automatic check_qwen_stage(input string stage, input logic [33:0] addr, input int offset,
                                input bit wide_output);
  int cell_bytes, cells_per_beat, beats;
  bit silu_output = stage == "silu";
  real max_abs = 0.0;
  int unsigned max_ulps = 0;
  cell_bytes = wide_output ? 4 : 1;
  cells_per_beat = HBM_WORD_BYTES / cell_bytes;
  beats = ROWS * COLS / cells_per_beat;
  for (int beat = 0; beat < beats; beat++) begin
    hbm_word_t actual, expected;
    u_hbm.hbm_read(addr + 34'(beat * HBM_WORD_BYTES), actual);
    expected = qwen_fixture_beat(offset + beat * LOGITS_PER_WORD);
    if (corrupt_expected != 0 && stage == "down" && beat == 0) expected[0] ^= 1'b1;
    for (int lane = 0; lane < cells_per_beat; lane++) begin
      int cell_idx, row, col;
      logic [31:0] actual_cell, expected_cell;
      bit match;
      real abs_error;
      int unsigned ulps;
      // A SiLU beat has one result for each packed word's byte at this beat index.
      cell_idx = silu_output ? 4 * lane + beat : beat * cells_per_beat + lane;
      row = cell_idx % ROWS;
      col = cell_idx / ROWS;
      actual_cell = wide_output ? actual[32*lane+:32] : {24'b0, actual[8*lane+:8]};
      expected_cell = wide_output ? expected[32*lane+:32] : {24'b0, expected[8*lane+:8]};
      if (silu_output) begin
        match = qwen_silu_matches(actual_cell, expected_cell, abs_error, ulps);
        if (abs_error > max_abs) max_abs = abs_error;
        if (ulps > max_ulps) max_ulps = ulps;
      end else begin
        match = actual_cell === expected_cell;
      end
      if (!match) begin
        $fatal(1, {"QWEN_GATED_MLP_MISMATCH stage=%s row=%0d col=%0d ", "expected=%08h actual=%08h"
               }, stage, row, col, expected_cell, actual_cell);
      end
    end
  end
  $display("QWEN_GATED_MLP_STAGE stage=%s elements=%0d", stage, ROWS * COLS);
  $display("QWEN_GATED_MLP_ERROR stage=%s max_abs=%0.9g max_ulps=%0d", stage, max_abs, max_ulps);
endtask

task automatic seed_qwen_hbm();
  write_qwen_region(34'(QWEN_WGATE_ADDR), 1, QWEN_WGATE_OFFSET);
  write_qwen_region(34'(QWEN_WUP_ADDR), 1, QWEN_WUP_OFFSET);
  write_qwen_region(34'(QWEN_WDOWN_ADDR), 1, QWEN_WDOWN_OFFSET);
  write_qwen_region(34'(QWEN_X_ADDR), 1, QWEN_X_OFFSET);
  write_qwen_region(34'(QWEN_CONST_ADDR), WORDS_PER_ROW, QWEN_CONST_OFFSET);
  write_qwen_region(34'(QWEN_GATE_ADDR), 1, -1);
  write_qwen_region(34'(QWEN_UP_ADDR), 1, -1);
  write_qwen_region(34'(QWEN_SILU_ADDR), C_WORDS, -1);
  write_qwen_region(34'(QWEN_PRODUCT_ADDR), 1, -1);
  write_qwen_region(34'(QWEN_DOWN_ADDR), C_WORDS, -1);
endtask

task automatic check_qwen_output();
  check_qwen_stage("gate", 34'(QWEN_GATE_ADDR), QWEN_GATE_OFFSET, 0);
  check_qwen_stage("up", 34'(QWEN_UP_ADDR), QWEN_UP_OFFSET, 0);
  check_qwen_stage("silu", 34'(QWEN_SILU_ADDR), QWEN_SILU_OFFSET, 1);
  check_qwen_stage("product", 34'(QWEN_PRODUCT_ADDR), QWEN_PRODUCT_OFFSET, 0);
  check_qwen_stage("down", 34'(QWEN_DOWN_ADDR), QWEN_DOWN_OFFSET, 1);
endtask
