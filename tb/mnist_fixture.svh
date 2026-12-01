localparam int MNIST_BATCHES = 2;
localparam int MNIST_SAMPLES = MNIST_BATCHES * ROWS;
localparam int MNIST_FEATURES = 197;
localparam int MNIST_HIDDEN_GROUPS = 4;
localparam int MNIST_CLASSES = 10;
localparam int MNIST_CLASS_GROUPS = 2;
localparam int MNIST_HIDDEN_TILES = MNIST_BATCHES * MNIST_HIDDEN_GROUPS;
localparam int MNIST_LOGIT_TILES = MNIST_BATCHES * MNIST_CLASS_GROUPS;
localparam int MNIST_MATRIX_ELEMENTS = MNIST_SAMPLES * (MNIST_HIDDEN_GROUPS * COLS + MNIST_CLASSES);

localparam logic [31:0] MNIST_W1_ADDR = 'h10000;
localparam logic [31:0] MNIST_X_ADDR = 'h12000;
localparam logic [31:0] MNIST_W2_ADDR = 'h13000;
localparam logic [31:0] MNIST_BIAS_ADDR = 'h14000;
localparam logic [31:0] MNIST_CONST_ADDR = 'h14800;
localparam logic [31:0] MNIST_RAW_ADDR = 'h16000;
localparam logic [31:0] MNIST_ACT_ADDR = 'h17000;
localparam logic [31:0] MNIST_RESULT_ADDR = 'h18000;
localparam logic [31:0] MNIST_ACC_ADDR = 'h19000;
localparam logic [31:0] MNIST_TMP0_ADDR = 'h19800;
localparam logic [31:0] MNIST_TMP1_ADDR = 'h19a00;
localparam logic [33:0] MNIST_ZERO_ADDR = 'h1a000;

localparam int MNIST_INPUT_TILE_BYTES = 4 * SRAM_ROW_BYTES;
localparam int MNIST_W1_BYTES = MNIST_HIDDEN_GROUPS * MNIST_INPUT_TILE_BYTES;
localparam int MNIST_X_BYTES = MNIST_BATCHES * MNIST_INPUT_TILE_BYTES;
localparam int MNIST_W2_BYTES = MNIST_CLASS_GROUPS * MNIST_HIDDEN_GROUPS * SRAM_ROW_BYTES;
localparam int MNIST_BIAS_BYTES = MNIST_CLASS_GROUPS * SRAM_ROW_BYTES;
localparam int MNIST_CONST_BYTES = 3 * SRAM_ROW_BYTES;
localparam int MNIST_RAW_SEED_BYTES = MNIST_HIDDEN_TILES * SRAM_ROW_BYTES;
localparam int MNIST_ACC_SEED_BYTES = MNIST_LOGIT_TILES * SRAM_ROW_BYTES;
localparam int MNIST_HBM_READS =
    (MNIST_W1_BYTES + MNIST_X_BYTES + MNIST_W2_BYTES + MNIST_BIAS_BYTES +
     MNIST_CONST_BYTES + MNIST_RAW_SEED_BYTES + MNIST_ACC_SEED_BYTES) / HBM_WORD_BYTES;
localparam int MNIST_HBM_WRITES = 2 * MNIST_HIDDEN_TILES + MNIST_LOGIT_TILES * C_WORDS;
localparam int MNIST_HOST_WRITES =
    MNIST_HBM_READS + MNIST_HBM_WRITES - MNIST_ACC_SEED_BYTES / HBM_WORD_BYTES;

// Each offset counts 32-bit fixture words, with each HBM beat stored low lane first.
localparam int MNIST_X_OFFSET = MNIST_W1_BYTES / 4;
localparam int MNIST_W2_OFFSET = MNIST_X_OFFSET + MNIST_X_BYTES / 4;
localparam int MNIST_BIAS_OFFSET = MNIST_W2_OFFSET + MNIST_W2_BYTES / 4;
localparam int MNIST_RAW_OFFSET = MNIST_BIAS_OFFSET + MNIST_BIAS_BYTES / 4;
localparam int MNIST_ACT_OFFSET = MNIST_RAW_OFFSET + MNIST_HIDDEN_TILES * LOGITS_PER_WORD;
localparam int MNIST_LOGITS_OFFSET = MNIST_ACT_OFFSET + MNIST_HIDDEN_TILES * LOGITS_PER_WORD;
localparam int MNIST_LABELS = MNIST_LOGITS_OFFSET + MNIST_LOGIT_TILES * ROWS * COLS;
localparam int MNIST_PREDICTIONS = MNIST_LABELS + MNIST_SAMPLES;
logic [31:0] mnist_mlp_words[MNIST_PREDICTIONS + MNIST_SAMPLES];

localparam int MNIST_INPUT_LOADS = MNIST_HIDDEN_GROUPS + MNIST_BATCHES + 5;
localparam int MNIST_ACT_COMMANDS = 5;
localparam int MNIST_LOAD_PROGRESS = 2 * MNIST_INPUT_LOADS;
localparam int MNIST_MEMORY_PER_BATCH = 2 * MNIST_HIDDEN_GROUPS + MNIST_CLASS_GROUPS;
localparam int MNIST_MATRIX_PER_BATCH = MNIST_HIDDEN_GROUPS * (1 + MNIST_CLASS_GROUPS);
localparam int MNIST_VECTOR_PER_BATCH =
    MNIST_HIDDEN_GROUPS * MNIST_ACT_COMMANDS + MNIST_CLASS_GROUPS;

function automatic int mnist_expected_commands(input int queue);
  case (queue)
    MEMORY_QUEUE: return MNIST_INPUT_LOADS + MNIST_BATCHES * MNIST_MEMORY_PER_BATCH;
    MATRIX_QUEUE: return MNIST_BATCHES * MNIST_MATRIX_PER_BATCH;
    VECTOR_QUEUE: return MNIST_BATCHES * MNIST_VECTOR_PER_BATCH;
    default: return 0;
  endcase
endfunction

function automatic int unsigned mnist_expected_progress(input int queue);
  return (queue == MATRIX_QUEUE ? 3 : 2) * mnist_expected_commands(queue);
endfunction

function automatic logic [31:0] mnist_row_addr(input logic [31:0] base, input int tile);
  return base + 32'(tile * SRAM_ROW_BYTES);
endfunction

function automatic command_t mnist_move(input bit store, input logic [31:0] addr,
                                        input logic [31:0] length, input int matrix_wait = 0,
                                        input int vector_wait = 0);
  return transfer_record(store, 34'(addr), addr, length, matrix_wait, vector_wait);
endfunction

function automatic command_t mnist_memory_record(input int index);
  int store_index, batch, tile, matrix_wait, vector_wait;
  if (index < MNIST_HIDDEN_GROUPS) begin
    return
      mnist_move(0, MNIST_W1_ADDR + 32'(index * MNIST_INPUT_TILE_BYTES), MNIST_INPUT_TILE_BYTES);
  end
  if (index < MNIST_HIDDEN_GROUPS + MNIST_BATCHES) begin
    return mnist_move(
      0,
      MNIST_X_ADDR + 32'((index - MNIST_HIDDEN_GROUPS) * MNIST_INPUT_TILE_BYTES),
      MNIST_INPUT_TILE_BYTES
    );
  end
  case (index)
    MNIST_INPUT_LOADS - 5: return mnist_move(0, MNIST_W2_ADDR, MNIST_W2_BYTES);
    MNIST_INPUT_LOADS - 4: return mnist_move(0, MNIST_BIAS_ADDR, MNIST_BIAS_BYTES);
    MNIST_INPUT_LOADS - 3: return mnist_move(0, MNIST_CONST_ADDR, MNIST_CONST_BYTES);
    MNIST_INPUT_LOADS - 2:
    return transfer_record(0, MNIST_ZERO_ADDR, MNIST_RAW_ADDR, MNIST_RAW_SEED_BYTES);
    MNIST_INPUT_LOADS - 1:
    return transfer_record(0, MNIST_ZERO_ADDR, MNIST_ACC_ADDR, MNIST_ACC_SEED_BYTES);
    default: begin
      batch = (index - MNIST_INPUT_LOADS) / MNIST_MEMORY_PER_BATCH;
      store_index = (index - MNIST_INPUT_LOADS) % MNIST_MEMORY_PER_BATCH;
      if (store_index < 2 * MNIST_HIDDEN_GROUPS) begin
        tile = batch * MNIST_HIDDEN_GROUPS + store_index / 2;
        matrix_wait = 3 * (batch * MNIST_MATRIX_PER_BATCH + store_index / 2 + 1);
        vector_wait = 2 * (batch * MNIST_VECTOR_PER_BATCH + MNIST_ACT_COMMANDS *
                           (store_index / 2 + 1));
        if (store_index % 2 == 0) begin
          return
            mnist_move(1, mnist_row_addr(MNIST_RAW_ADDR, tile), HBM_WORD_BYTES, matrix_wait, 0);
        end
        return mnist_move(
          1, mnist_row_addr(MNIST_ACT_ADDR, tile), HBM_WORD_BYTES, matrix_wait, vector_wait
        );
      end
      tile = store_index - 2 * MNIST_HIDDEN_GROUPS;
      matrix_wait = 3 * (batch * MNIST_MATRIX_PER_BATCH + MNIST_HIDDEN_GROUPS * (tile + 2));
      vector_wait = 2 * (batch * MNIST_VECTOR_PER_BATCH + MNIST_HIDDEN_GROUPS *
                         MNIST_ACT_COMMANDS + tile + 1);
      return mnist_move(
        1,
        mnist_row_addr(
          MNIST_RESULT_ADDR, batch * MNIST_CLASS_GROUPS + tile
        ),
        C_BYTES,
        matrix_wait,
        vector_wait
      );
    end
  endcase
endfunction

function automatic command_t mnist_matrix_record(input int index);
  int batch = index / MNIST_MATRIX_PER_BATCH;
  int op_index = index % MNIST_MATRIX_PER_BATCH;
  int output_group, hidden_group;
  logic [15:0][31:0] words = '0;
  words[0] = 'h101;
  words[1] = MNIST_LOAD_PROGRESS;
  if (op_index < MNIST_HIDDEN_GROUPS) begin
    words[3]  = MNIST_W1_ADDR + 32'(op_index * MNIST_INPUT_TILE_BYTES);
    words[4]  = MNIST_X_ADDR + 32'(batch * MNIST_INPUT_TILE_BYTES);
    words[5]  = mnist_row_addr(MNIST_RAW_ADDR, batch * MNIST_HIDDEN_GROUPS + op_index);
    words[8]  = {16'(COLS), 16'(ROWS)};
    words[9]  = {7'b0, 3'd4, 2'b0, 2'b11, 2'b0, 16'(MNIST_FEATURES)};
    words[10] = 1;
    words[11] = 10;
  end else begin
    output_group = (op_index - MNIST_HIDDEN_GROUPS) / MNIST_HIDDEN_GROUPS;
    hidden_group = (op_index - MNIST_HIDDEN_GROUPS) % MNIST_HIDDEN_GROUPS;
    words[2] = 2 * (batch * MNIST_VECTOR_PER_BATCH + MNIST_HIDDEN_GROUPS * MNIST_ACT_COMMANDS);
    words[3] = mnist_row_addr(MNIST_ACT_ADDR, batch * MNIST_HIDDEN_GROUPS + hidden_group);
    words[4] = mnist_row_addr(MNIST_W2_ADDR, output_group * MNIST_HIDDEN_GROUPS + hidden_group);
    words[5] = mnist_row_addr(MNIST_ACC_ADDR, batch * MNIST_CLASS_GROUPS + output_group);
    words[8] = {16'(output_group == 0 ? COLS : MNIST_CLASSES - COLS), 16'(ROWS)};
    words[9] = {12'b0, hidden_group == MNIST_HIDDEN_GROUPS - 1, hidden_group == 0, 2'b0, 16'(COLS)};
  end
  return words;
endfunction

function automatic logic [31:0] mnist_simd_instruction(input int op);
  return {3'b001, 7'(op), 4'd2, 9'b0, 1'b1, 8'b0};
endfunction

function automatic command_t mnist_vector_record(input int index);
  int batch = index / MNIST_VECTOR_PER_BATCH;
  int op_index = index % MNIST_VECTOR_PER_BATCH;
  int matrix_wait, tile, group;
  logic [31:0] raw, act, a, b, dst;
  int op;
  if (op_index >= MNIST_HIDDEN_GROUPS * MNIST_ACT_COMMANDS) begin
    group = op_index - MNIST_HIDDEN_GROUPS * MNIST_ACT_COMMANDS;
    tile = batch * MNIST_CLASS_GROUPS + group;
    matrix_wait = 3 * (batch * MNIST_MATRIX_PER_BATCH + MNIST_HIDDEN_GROUPS * (group + 2));
    return vector_record(
      1,
      mnist_row_addr(
        MNIST_ACC_ADDR, tile
      ),
      mnist_row_addr(
        MNIST_BIAS_ADDR, group
      ),
      mnist_row_addr(
        MNIST_RESULT_ADDR, tile
      ),
      MNIST_LOAD_PROGRESS,
      matrix_wait
    );
  end
  group = op_index / MNIST_ACT_COMMANDS;
  tile = batch * MNIST_HIDDEN_GROUPS + group;
  matrix_wait = 3 * (batch * MNIST_MATRIX_PER_BATCH + group + 1);
  raw = mnist_row_addr(MNIST_RAW_ADDR, tile);
  act = mnist_row_addr(MNIST_ACT_ADDR, tile);
  case (op_index % MNIST_ACT_COMMANDS)
    0: {op, a, b, dst} = {32'd43, raw, MNIST_CONST_ADDR, MNIST_TMP0_ADDR};
    1:
    {op, a, b, dst} = {
      32'd67, MNIST_TMP0_ADDR, MNIST_CONST_ADDR + 32'(SRAM_ROW_BYTES), MNIST_TMP1_ADDR
    };
    2: {op, a, b, dst} = {32'd11, MNIST_TMP0_ADDR, MNIST_TMP1_ADDR, MNIST_TMP1_ADDR};
    3:
    {op, a, b, dst} = {
      32'd51, MNIST_TMP1_ADDR, MNIST_CONST_ADDR + 32'(2 * SRAM_ROW_BYTES), MNIST_TMP0_ADDR
    };
    4: {op, a, b, dst} = {32'd43, raw, MNIST_TMP0_ADDR, act};
    default: return 'x;
  endcase
  return vector_record(2, a, b, dst, MNIST_LOAD_PROGRESS, matrix_wait, mnist_simd_instruction(op));
endfunction

function automatic command_t mnist_expected_record(input int queue, input int index);
  case (queue)
    MEMORY_QUEUE: return mnist_memory_record(index);
    MATRIX_QUEUE: return mnist_matrix_record(index);
    VECTOR_QUEUE: return mnist_vector_record(index);
    default: return 'x;
  endcase
endfunction

task automatic check_mnist_dependencies(input int queue, input int index);
  command_t expected = mnist_expected_record(queue, index);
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
    $fatal(1, "MNIST MLP queue %0d offered command %0d before its inputs were ready", queue, index);
  end
endtask

task automatic read_mnist_mlp_fixture();
  string path, extra;
  integer fd;
  if (!$value$plusargs("mnist_fixture=%s", path)) begin
    $fatal(1, "The mnist_mlp scenario requires +mnist_fixture");
  end
  fd = $fopen(path, "r");
  if (!fd) $fatal(1, "Cannot open MNIST MLP fixture %s", path);
  foreach (mnist_mlp_words[i]) begin
    if ($fscanf(fd, "%h", mnist_mlp_words[i]) != 1 || $isunknown(mnist_mlp_words[i])) begin
      $fatal(1, "Invalid MNIST MLP fixture word %0d", i);
    end
  end
  if ($fscanf(fd, "%s", extra) == 1) $fatal(1, "Trailing MNIST MLP fixture data");
  $fclose(fd);
  for (int i = 0; i < MNIST_SAMPLES; i++) begin
    if (mnist_mlp_words[MNIST_LABELS + i] >= MNIST_CLASSES ||
        mnist_mlp_words[MNIST_PREDICTIONS + i] >= MNIST_CLASSES) begin
      $fatal(1, "Invalid MNIST MLP label or prediction for sample %0d", i);
    end
  end
endtask

function automatic hbm_word_t mnist_mlp_word(input int offset);
  hbm_word_t data;
  for (int lane = 0; lane < LOGITS_PER_WORD; lane++) begin
    data[32*lane+:32] = mnist_mlp_words[offset+lane];
  end
  return data;
endfunction

task automatic write_mnist_region(input logic [33:0] addr, input int words, input int offset);
  for (int word_idx = 0; word_idx < words; word_idx++) begin
    u_hbm.hbm_write(addr + 34'(word_idx * HBM_WORD_BYTES),
                    offset < 0 ? c_initial_word() : mnist_mlp_word(
                    offset + word_idx * LOGITS_PER_WORD));
  end
endtask

task automatic seed_mnist_hbm();
  write_mnist_region(34'(MNIST_W1_ADDR), MNIST_W1_BYTES / HBM_WORD_BYTES, 0);
  write_mnist_region(34'(MNIST_X_ADDR), MNIST_X_BYTES / HBM_WORD_BYTES, MNIST_X_OFFSET);
  write_mnist_region(34'(MNIST_W2_ADDR), MNIST_W2_BYTES / HBM_WORD_BYTES, MNIST_W2_OFFSET);
  write_mnist_region(34'(MNIST_BIAS_ADDR), MNIST_BIAS_BYTES / HBM_WORD_BYTES, MNIST_BIAS_OFFSET);
  for (int row = 0; row < MNIST_CONST_BYTES / SRAM_ROW_BYTES; row++) begin
    logic [31:0] value;
    case (row)
      0: value = 'h80808080;
      1: value = 7;
      2: value = 'h7f7f7f7f;
      default: value = 'x;
    endcase
    for (int word_idx = 0; word_idx < WORDS_PER_ROW; word_idx++) begin
      u_hbm.hbm_write(34'(mnist_row_addr(MNIST_CONST_ADDR, row)) + 34'(word_idx * HBM_WORD_BYTES),
                      {LOGITS_PER_WORD{value}});
    end
  end
  for (int word_idx = 0; word_idx < MNIST_RAW_SEED_BYTES / HBM_WORD_BYTES; word_idx++) begin
    u_hbm.hbm_write(MNIST_ZERO_ADDR + 34'(word_idx * HBM_WORD_BYTES), '0);
  end
  for (int tile = 0; tile < MNIST_HIDDEN_TILES; tile++) begin
    write_mnist_region(34'(mnist_row_addr(MNIST_RAW_ADDR, tile)), 1, -1);
    write_mnist_region(34'(mnist_row_addr(MNIST_ACT_ADDR, tile)), 1, -1);
  end
  for (int tile = 0; tile < MNIST_LOGIT_TILES; tile++) begin
    write_mnist_region(34'(mnist_row_addr(MNIST_RESULT_ADDR, tile)), C_WORDS, -1);
  end
endtask

task automatic check_mnist_hidden_byte(input string tensor, input int tile, input int lane,
                                       input logic [7:0] actual, input logic [7:0] expected);
  if (actual !== expected) begin
    $fatal(1, {"MNIST_MLP_MISMATCH tensor=%s tile=%0d byte=%0d ", "expected=%02h actual=%02h"},
           tensor, tile, lane, expected, actual);
  end
endtask

task automatic check_mnist_hidden();
  int negatives = 0;
  int positives = 0;
  for (int tile = 0; tile < MNIST_HIDDEN_TILES; tile++) begin
    hbm_word_t raw, activation, expected_raw, expected_activation;
    u_hbm.hbm_read(34'(mnist_row_addr(MNIST_RAW_ADDR, tile)), raw);
    u_hbm.hbm_read(34'(mnist_row_addr(MNIST_ACT_ADDR, tile)), activation);
    expected_raw = mnist_mlp_word(MNIST_RAW_OFFSET + tile * LOGITS_PER_WORD);
    expected_activation = mnist_mlp_word(MNIST_ACT_OFFSET + tile * LOGITS_PER_WORD);
    for (int lane = 0; lane < HBM_WORD_BYTES; lane++) begin
      logic signed [7:0] preactivation = raw[8*lane+:8];
      logic [7:0] activated = activation[8*lane+:8];
      logic [7:0] relu = preactivation < 0 ? 8'd0 : preactivation;
      check_mnist_hidden_byte("requantized", tile, lane, preactivation, expected_raw[8*lane+:8]);
      check_mnist_hidden_byte("activated", tile, lane, activated, expected_activation[8*lane+:8]);
      check_mnist_hidden_byte("relu", tile, lane, activated, relu);
      if (preactivation < 0) negatives++;
      if (preactivation > 0) positives++;
    end
  end
  if (negatives == 0 || positives == 0) begin
    $fatal(1, "MNIST MLP fixture must exercise both branches of ReLU");
  end
  $display("MNIST_RELU negative_zeroed=%0d positive_preserved=%0d zeros=%0d", negatives, positives,
           MNIST_HIDDEN_TILES * HBM_WORD_BYTES - negatives - positives);
endtask

task automatic check_mnist_output();
  int logits[MNIST_SAMPLES][MNIST_CLASSES];
  int correct = 0;
  check_mnist_hidden();
  for (int tile = 0; tile < MNIST_LOGIT_TILES; tile++) begin
    int batch = tile / MNIST_CLASS_GROUPS;
    int group = tile % MNIST_CLASS_GROUPS;
    for (int word_idx = 0; word_idx < C_WORDS; word_idx++) begin
      hbm_word_t actual;
      u_hbm.hbm_read(34'(mnist_row_addr(MNIST_RESULT_ADDR, tile) + word_idx * HBM_WORD_BYTES),
                     actual);
      for (int lane = 0; lane < LOGITS_PER_WORD; lane++) begin
        int idx = word_idx * LOGITS_PER_WORD + lane;
        int sample = batch * ROWS + idx / COLS;
        int cls = group * COLS + idx % COLS;
        logic [31:0] expected = mnist_mlp_words[MNIST_LOGITS_OFFSET+tile*ROWS*COLS+idx];
        if (corrupt_expected != 0 && tile == 0 && idx == 0) expected ^= 1;
        if (actual[32*lane+:32] !== expected) begin
          $fatal(1, {"MNIST_MLP_MISMATCH tensor=logits sample=%0d class=%0d ",
                     "expected=%08h actual=%08h"}, sample, cls, expected, actual[32*lane+:32]);
        end
        if (cls < MNIST_CLASSES) logits[sample][cls] = int'(actual[32*lane+:32]);
      end
    end
  end
  for (int sample = 0; sample < MNIST_SAMPLES; sample ++) begin
    int prediction = 0;
    int golden_class = int'(mnist_mlp_words[MNIST_PREDICTIONS+sample]);
    for (int cls = 1; cls < MNIST_CLASSES; cls++) begin
      if (logits[sample][cls] > logits[sample][prediction]) prediction = cls;
    end
    if (prediction != golden_class) begin
      $fatal(1, "MNIST MLP sample %0d expected class %0d, got %0d", sample, golden_class,
             prediction);
    end
    if (prediction == int'(mnist_mlp_words[MNIST_LABELS+sample])) correct++;
  end
  $display("MNIST_RESULT correct=%0d samples=%0d", correct, MNIST_SAMPLES);
endtask
