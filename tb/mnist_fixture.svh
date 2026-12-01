// The optional MNIST fixture uses the same 8x8 INT8 matrix command as the
// synthetic classifier. Expected INT32 scores come from the host integer model.
logic [31:0] mnist_words[120];
bit mnist_active;

task automatic load_mnist_fixture();
  string path, extra;
  integer fd;
  mnist_active = $value$plusargs("mnist_fixture=%s", path);
  if (mnist_active) begin
    fd = $fopen(path, "r");
    if (!fd) $fatal(1, "Cannot open MNIST fixture %s", path);
    foreach (mnist_words[i]) begin
      if ($fscanf(fd, "%h", mnist_words[i]) != 1 || $isunknown(mnist_words[i])) begin
        $fatal(1, "Invalid MNIST fixture word %0d", i);
      end
    end
    if ($fscanf(fd, "%s", extra) == 1) $fatal(1, "Trailing MNIST fixture data");
    $fclose(fd);
  end
endtask

function automatic hbm_word_t mnist_features();
  hbm_word_t result;
  for (int i = 0; i < 16; i++) result[32*i+:32] = mnist_words[i];
  return result;
endfunction

function automatic hbm_word_t mnist_weights();
  hbm_word_t result;
  for (int i = 0; i < 16; i++) result[32*i+:32] = mnist_words[16+i];
  return result;
endfunction

function automatic hbm_word_t mnist_bias_word(input int word_index);
  hbm_word_t result = '0;
  if (word_index < 4) begin
    for (int i = 0; i < 16; i++) result[32*i+:32] = mnist_words[32+i%8];
  end
  return result;
endfunction

function automatic hbm_word_t mnist_logits_word(input int word_index);
  hbm_word_t result;
  for (int i = 0; i < 16; i++) result[32*i+:32] = mnist_words[40+16*word_index+i];
  return result;
endfunction

function automatic int mnist_label(input int sample_idx);
  return int'(mnist_words[104+sample_idx]);
endfunction

function automatic int mnist_class(input int sample_idx);
  return int'(mnist_words[112+sample_idx]);
endfunction
