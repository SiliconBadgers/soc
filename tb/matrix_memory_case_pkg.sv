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
endpackage
