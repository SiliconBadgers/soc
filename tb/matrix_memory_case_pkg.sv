package matrix_memory_case_pkg;
  localparam logic [33:0] HBM_A = 34'h1000;
  localparam logic [33:0] HBM_B = 34'h2000;
  localparam logic [33:0] HBM_C = 34'h3000;
  localparam logic [31:0] SRAM_A = 32'h0000;
  localparam logic [31:0] SRAM_B = 32'h0200;
  localparam logic [31:0] SRAM_C = 32'h0400;
  localparam int HBM_WORD_BYTES = 64;
  localparam int ROWS = 8;
  localparam int COLS = 8;
  localparam int REDUCTION = 8;
  localparam int A_BYTES = ROWS * REDUCTION;
  localparam int B_BYTES = REDUCTION * COLS;
  localparam int C_BYTES = ROWS * COLS * 4;
  localparam int C_WORDS = C_BYTES / HBM_WORD_BYTES;

  typedef logic [HBM_WORD_BYTES*8-1:0] hbm_word_t;

  // Distinct signed patterns make packing and row/column swaps visible in C.
  function automatic int a_element(input int row, input int k);
    return (3 * row + 5 * k + row * k) % 17 - 8;
  endfunction

  function automatic int b_element(input int k, input int col);
    return (7 * k + 2 * col + k * col) % 19 - 9;
  endfunction

  function automatic hbm_word_t a_word();
    hbm_word_t word_data = '0;
    // A is k-major, with the first byte at the least-significant end of the word.
    for (int k = 0; k < REDUCTION; k++) begin
      for (int row = 0; row < ROWS; row++) begin
        word_data[8*(k*ROWS+row)+:8] = 8'(a_element(row, k));
      end
    end
    return word_data;
  endfunction

  function automatic hbm_word_t b_word();
    hbm_word_t word_data = '0;
    for (int k = 0; k < REDUCTION; k++) begin
      for (int col = 0; col < COLS; col++) begin
        word_data[8*(k*COLS+col)+:8] = 8'(b_element(k, col));
      end
    end
    return word_data;
  endfunction

  function automatic hbm_word_t c_initial_word();
    return {HBM_WORD_BYTES{8'hA5}};
  endfunction

  function automatic hbm_word_t c_expected_word(input int unsigned word_index);
    localparam int ELEMENTS_PER_WORD = HBM_WORD_BYTES / 4;
    hbm_word_t word_data = '0;
    // C is row-major, with each signed sum stored as a little-endian INT32.
    for (int lane = 0; lane < ELEMENTS_PER_WORD; lane++) begin
      int element_index = int'(word_index) * ELEMENTS_PER_WORD + lane;
      int row = element_index / COLS;
      int col = element_index % COLS;
      int sum = 0;
      for (int k = 0; k < REDUCTION; k++) begin
        sum += a_element(row, k) * b_element(k, col);
      end
      word_data[32*lane+:32] = sum;
    end
    return word_data;
  endfunction

  localparam logic [33:0] HBM_ZERO = 34'h4000;
  localparam logic [33:0] HBM_BIAS = 34'h5000;
  localparam logic [33:0] HBM_RESULT = 34'h6000;
  localparam logic [31:0] SRAM_A_RAW = 32'h0600;
  localparam logic [31:0] SRAM_ZERO = 32'h0800;
  localparam logic [31:0] SRAM_BIAS = 32'h0a00;
  localparam logic [31:0] SRAM_RESULT = 32'h0c00;
  localparam int SRAM_ROW_BYTES = 512;
  localparam int WORDS_PER_ROW = SRAM_ROW_BYTES / HBM_WORD_BYTES;
  localparam int LOGITS_PER_WORD = HBM_WORD_BYTES / 4;

  // Each synthetic feature vector has one strong positive feature. Its class
  // rotates through all eight choices. Other features and the off-diagonal
  // weights are signed, so summing only the positive products cannot pass.
  function automatic int expected_class(input int sample);
    return (3 * sample + 5) % COLS;
  endfunction

  function automatic int feature(input int sample, input int k);
    if (k == expected_class(sample)) return 20 + sample;
    return (3 * sample + 5 * k) % 13 - 10;
  endfunction

  function automatic int weight(input int k, input int class_idx);
    if (k == class_idx) return 7;
    return (2 * k + 3 * class_idx) % 5 - 2;
  endfunction

  function automatic int bias(input int class_idx);
    return 2 * class_idx - 7;
  endfunction

  function automatic hbm_word_t features_word();
    hbm_word_t data = '0;
    for (int k = 0; k < REDUCTION; k++) begin
      for (int sample = 0; sample < ROWS; sample ++) begin
        data[8*(k*ROWS+sample)+:8] = 8'(feature(sample, k));
      end
    end
    return data;
  endfunction

  function automatic hbm_word_t weights_word();
    hbm_word_t data = '0;
    for (int k = 0; k < REDUCTION; k++) begin
      for (int c = 0; c < COLS; c++) begin
        data[8*(k*COLS+c)+:8] = 8'(weight(k, c));
      end
    end
    return data;
  endfunction

  function automatic hbm_word_t bias_word(input int word_index);
    hbm_word_t data = '0;
    for (int lane = 0; lane < LOGITS_PER_WORD; lane++) begin
      int idx = word_index * LOGITS_PER_WORD + lane;
      if (idx < ROWS * COLS) data[32*lane+:32] = bias(idx % COLS);
    end
    return data;
  endfunction

  function automatic logic [31:0] padding(input int index);
    return 32'hc001_0000 + 32'(index);
  endfunction

  function automatic hbm_word_t matrix_output_seed(input int word_index);
    hbm_word_t data = '0;
    for (int lane = 0; lane < LOGITS_PER_WORD; lane++) begin
      data[32*lane+:32] = padding(word_index * LOGITS_PER_WORD + lane);
    end
    return data;
  endfunction

  function automatic int reference_logit(input int sample, input int class_idx);
    int sum = bias(class_idx);
    for (int k = 0; k < REDUCTION; k++) begin
      sum += feature(sample, k) * weight(k, class_idx);
    end
    return sum;
  endfunction
endpackage
