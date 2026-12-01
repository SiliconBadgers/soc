localparam int ODD_ROWS = 5;
localparam int ODD_COLS = 3;
localparam int ODD_K = 7;
localparam int ODD_B_BYTES = (ODD_K * COLS + 1) / 2;
// ALU SUB.I32 V3,V0,V1 with the all-active P0 predicate.
localparam logic [31:0] SUB_I32 = 32'h228c_0100;

function automatic int odd_a(input int row, input int k);
  return (4 * row + 7 * k + row * k) % 19 - 9;
endfunction

function automatic int odd_b(input int k, input int col);
  return (5 * k + 3 * col + k * col) % 16 - 8;
endfunction

function automatic int odd_bias(input int index);
  if (index / COLS >= ODD_ROWS || index % COLS >= ODD_COLS) return 0;
  return (index * 3) % 17 - 8;
endfunction

function automatic hbm_word_t odd_a_word();
  hbm_word_t data = '0;
  // The physical stride is eight even when only five rows are active.
  for (int k = 0; k < ODD_K; k++) begin
    for (int row = 0; row < ROWS; row++) begin
      data[8*(k*ROWS+row)+:8] = 8'(odd_a(row, k));
    end
  end
  return data;
endfunction

function automatic hbm_word_t odd_b_word();
  hbm_word_t data = '0;
  // Nibbles are packed low first. Inactive columns also carry signed input data.
  for (int k = 0; k < ODD_K; k++) begin
    for (int col = 0; col < COLS; col++) begin
      data[4*(k*COLS+col)+:4] = 4'(odd_b(k, col));
    end
  end
  return data;
endfunction

function automatic hbm_word_t odd_bias_word(input int word_index);
  hbm_word_t data = '0;
  for (int lane = 0; lane < LOGITS_PER_WORD; lane++) begin
    data[32*lane+:32] = odd_bias(word_index * LOGITS_PER_WORD + lane);
  end
  return data;
endfunction

function automatic logic [31:0] odd_reference(input int index);
  int row = index / COLS;
  int col = index % COLS;
  int sum = 0;
  if (index >= ROWS * COLS) return padding(index);
  if (row >= ODD_ROWS || col >= ODD_COLS) return 0;
  for (int k = 0; k < ODD_K; k++) begin
    sum += odd_a(row, k) * odd_b(k, col);
  end
  return 32'(sum - odd_bias(index));
endfunction
