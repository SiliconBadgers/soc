module accelerator_e2e_tb;
  timeunit 1ns; timeprecision 1ps;
  import matrix_memory_case_pkg::*;

  localparam int unsigned MEMORY_QUEUE = 0;
  localparam int unsigned MATRIX_QUEUE = 1;
  localparam int unsigned VECTOR_QUEUE = 2;
  localparam int unsigned COMMAND_WIDTH = 512;
  localparam int unsigned COUNTER_WIDTH = 32;
  localparam int unsigned TRANSFER_BITS = 2 + 2 * COUNTER_WIDTH + 1 + 34 + 32 + 32;
  localparam int unsigned FIRMWARE_WORDS = 4096 - 32;
  localparam logic [31:0] FIRMWARE_BASE = 'h10080;
  localparam logic [31:0] SUCCESS_RESULT = 'h600dc0de;

  typedef enum int {
    Classifier,
    MatrixFault,
    VectorFault,
    MemoryFault,
    HbmFault,
    OddInt4,
    MnistMlp,
    VectorKernel,
    VectorKernelFault,
    QwenGatedMlp,
    QwenRmsnorm
  } scenario_t;
  typedef logic [COMMAND_WIDTH-1:0] command_t;

  scenario_t scenario;
  string scenario_name;
  int corrupt_expected;
  logic clk, hbm_rst_n;
  bit  hold_system_reset;
  bit  reset_restart;
  wire rst_n = hbm_rst_n && !hold_system_reset;
  logic host_req = 1'b0, host_gnt, host_we = 1'b0, host_rvalid, host_error;
  logic [31:0] host_addr = '0, host_wdata = '0, host_rdata;
  logic host_irq, done, fault;
  wire [2:0] issue_valid = u_system.issue_valid;
  wire [2:0] issue_ready = u_system.issue_ready;
  wire [2:0] engine_idle = u_system.engine_idle;
  wire [2:0] engine_fault = u_system.engine_fault;
  wire [2:0][COMMAND_WIDTH-1:0] issue_payload = u_system.issue_payload;
  wire [2:0][1:0] increment = u_system.increment;
  int unsigned commands[3] = '{default: 0};
  int unsigned progress[3] = '{default: 0};
  logic [2:0] observed_fault = '0;
  int unsigned failed_queue;
  logic [31:0] firmware_image[FIRMWARE_WORDS];

  logic mu_wvalid, mu_wready, mu_bvalid, mu_bready, mu_berror;
  logic mu_arvalid, mu_arready, mu_rvalid, mu_rready, mu_rerror;
  logic [27:0] mu_waddr, mu_araddr;
  hbm_word_t mu_wdata, mu_rdata;

  `include "accelerator_axi_host.svh"

  // The AXI case reaches the same native host port through the production bridge.
  accelerator_system #(
    .PayloadWidth(COMMAND_WIDTH),
    .CounterWidth(COUNTER_WIDTH)
  ) u_system (
    .clk_i(clk),
    .rst_ni(rst_n),
    .host_req_i(axi_host ? axi_host_req : host_req),
    .host_gnt_o(host_gnt),
    .host_we_i(axi_host ? axi_host_we : host_we),
    .host_addr_i(axi_host ? axi_host_addr : host_addr),
    .host_wdata_i(axi_host ? axi_host_wdata : host_wdata),
    .host_be_i(axi_host ? axi_host_be : 4'hf),
    .host_rvalid_o(host_rvalid),
    .host_rdata_o(host_rdata),
    .host_error_o(host_error),
    .host_irq_o(host_irq),
    .done_o(done),
    .fault_o(fault),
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
    .mu_rerror_i(mu_rerror || (scenario == HbmFault && mu_rvalid))
  );

  matrix_memory_hbm u_hbm (
    .clk_o(clk),
    .rst_no(hbm_rst_n),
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

  `include "odd_int4_fixture.svh"

  `include "mnist_fixture.svh"

  `include "vector_kernel_fixture.svh"

  `include "qwen_gated_mlp_fixture.svh"

  `include "qwen_rmsnorm_fixture.svh"

  function automatic bit numeric_case();
    return scenario inside {Classifier, OddInt4, MnistMlp, VectorKernel, QwenGatedMlp, QwenRmsnorm};
  endfunction

  function automatic command_t transfer_record(
    input bit store, input logic [33:0] hbm_address, input logic [31:0] sram_address,
    input logic [31:0] length_bytes, input logic [31:0] matrix_wait = 0,
    input logic [31:0] vector_wait = 0);
    return {
      {(COMMAND_WIDTH - TRANSFER_BITS) {1'b0}},
      length_bytes,
      sram_address,
      hbm_address,
      store,
      vector_wait,
      matrix_wait,
      2'b00
    };
  endfunction

  function automatic command_t matrix_record(input logic [15:0] m, input logic [31:0] memory_wait,
                                             input logic [31:0] vector_wait);
    return {
      192'b0,
      scenario == OddInt4 ? 16'h005c : 16'h000c,
      scenario == OddInt4 ? 16'(ODD_K) : 16'(REDUCTION),
      scenario == OddInt4 ? 16'(ODD_COLS) : 16'(COLS),
      m,
      64'b0,
      SRAM_C,
      SRAM_B,
      SRAM_A,
      vector_wait,
      memory_wait,
      32'h00000101
    };
  endfunction

  function automatic command_t vector_record(
    input logic [7:0] op, input logic [31:0] a, input logic [31:0] b, input logic [31:0] dst,
    input logic [31:0] memory_wait, input logic [31:0] matrix_wait, input logic [31:0] instr = 0);
    return {309'b0, instr, 1'b0, dst, b, a, op, matrix_wait, memory_wait, 2'b10};
  endfunction

  function automatic command_t expected_record(input int queue, input int index);
    case (scenario)
      MnistMlp: return mnist_expected_record(queue, index);
      QwenGatedMlp: return qwen_expected_record(queue, index);
      QwenRmsnorm: return norm_expected_record(queue, index);
      VectorKernel: return kernel_expected_record(queue, index);
      VectorKernelFault: return vector_run_record(SRAM_A, SRAM_RESULT, 0, 0);
      MatrixFault: return matrix_record(0, 0, 0);
      VectorFault: return vector_record(255, SRAM_A, SRAM_ZERO, SRAM_RESULT, 0, 0);
      MemoryFault: return transfer_record(0, HBM_A, SRAM_A, 0);
      HbmFault: return transfer_record(0, HBM_A, SRAM_A_RAW, SRAM_ROW_BYTES);
      default: begin
        case (queue)
          MEMORY_QUEUE:
          case (index)
            0: return transfer_record(0, HBM_A, SRAM_A_RAW, SRAM_ROW_BYTES);
            1: return transfer_record(0, HBM_ZERO, SRAM_ZERO, SRAM_ROW_BYTES);
            2:
            return transfer_record(0, HBM_B, SRAM_B, scenario == OddInt4 ? ODD_B_BYTES : B_BYTES);
            3: return transfer_record(0, HBM_BIAS, SRAM_BIAS, SRAM_ROW_BYTES);
            4: return transfer_record(0, HBM_C, SRAM_C, SRAM_ROW_BYTES);
            5: return transfer_record(1, HBM_RESULT, SRAM_RESULT, SRAM_ROW_BYTES, 3, 4);
            default: return 'x;
          endcase
          MATRIX_QUEUE:
          return matrix_record(scenario == OddInt4 ? 16'(ODD_ROWS) : 16'(ROWS), 10, 2);
          VECTOR_QUEUE:
          case (index)
            0: return vector_record(1, SRAM_A_RAW, SRAM_ZERO, SRAM_A, 4, 0);
            1:
            return vector_record(
              scenario == OddInt4 ? 2 : 1,
              SRAM_C,
              SRAM_BIAS,
              SRAM_RESULT,
              10,
              3,
              scenario == OddInt4 ? SUB_I32 : 0
            );
            default: return 'x;
          endcase
          default: return 'x;
        endcase
      end
    endcase
  endfunction

  function automatic int expected_commands(input int queue);
    if (!numeric_case()) return int'(queue == failed_queue);
    if (scenario == MnistMlp) return mnist_expected_commands(queue);
    if (scenario == QwenGatedMlp) return qwen_expected_commands(queue);
    if (scenario == QwenRmsnorm) return norm_expected_commands(queue);
    case (queue)
      MEMORY_QUEUE: return 6;
      MATRIX_QUEUE: return int'(scenario != VectorKernel);
      VECTOR_QUEUE: return 2;
      default: return 0;
    endcase
  endfunction

  // Check dependencies at first offer, including cycles where the engine stalls.
  // The progress totals come from unit outputs.
  task automatic check_dependencies(input int queue, input int index);
    if (scenario == MnistMlp) begin
      check_mnist_dependencies(queue, index);
      return;
    end
    if (scenario == VectorKernel) begin
      check_kernel_dependencies(queue, index);
      return;
    end
    if (scenario == QwenGatedMlp) begin
      check_qwen_dependencies(queue, index);
      return;
    end
    if (scenario == QwenRmsnorm) begin
      norm_check_dependency(queue, index);
      return;
    end
    case (queue)
      MEMORY_QUEUE:
      if (index == 5 && (progress[MATRIX_QUEUE] < 3 || progress[VECTOR_QUEUE] < 4))
        $fatal(1, "Dependent HBM store offered before Matrix and Vector completed");
      MATRIX_QUEUE:
      if (progress[MEMORY_QUEUE] < 10 || progress[VECTOR_QUEUE] < 2)
        $fatal(1, "Matrix offered before input transfers and Vector copy completed");
      VECTOR_QUEUE: begin
        if (index == 0 && progress[MEMORY_QUEUE] < 4)
          $fatal(1, "Vector copy offered before its two source rows were loaded");
        if (index == 1 && (progress[MEMORY_QUEUE] < 10 || progress[MATRIX_QUEUE] < 3))
          $fatal(1, "Vector bias operation offered before input transfers and Matrix completed");
      end
      default: $fatal(1, "Unknown queue %0d", queue);
    endcase
  endtask

  function automatic int unsigned expected_progress(input int queue);
    if (scenario == MnistMlp) return mnist_expected_progress(queue);
    if (scenario == QwenGatedMlp) return qwen_expected_progress(queue);
    if (scenario == QwenRmsnorm) return norm_expected_progress(queue);
    case (queue)
      MEMORY_QUEUE: return 12;
      MATRIX_QUEUE: return scenario == VectorKernel ? 0 : 3;
      VECTOR_QUEUE: return 4;
      default: return 0;
    endcase
  endfunction

  always @(posedge clk) begin
    if (!rst_n) begin
      observed_fault <= '0;
      foreach (commands[queue]) commands[queue] <= 0;
      foreach (progress[queue]) progress[queue] <= 0;
    end else begin
      if ($isunknown({issue_valid, issue_ready, increment, engine_fault, fault, done})) begin
        $fatal(1, "Unknown controller or engine signal");
      end
      if (u_system.sram_fault || mu_rerror || mu_berror) begin
        $fatal(1, "Unexpected SRAM or vendor HBM response error");
      end
      if (numeric_case() && (fault || (|engine_fault))) begin
        $fatal(1, "Unexpected accelerator fault: controller=%b engines=%b", fault, engine_fault);
      end
      observed_fault <= observed_fault | engine_fault;
      for (int queue = 0; queue < 3; queue++) begin
        progress[queue] <= progress[queue] + 32'(increment[queue]);
        if (issue_valid[queue]) begin
          command_t expected;
          if (commands[queue] >= expected_commands(queue) || fault) begin
            $fatal(1, "Unexpected command offer in queue %0d at index %0d", queue, commands[queue]);
          end
          if (numeric_case()) check_dependencies(queue, commands[queue]);
          expected = expected_record(queue, int'(commands[queue]));
          if (issue_payload[queue] !== expected) begin
            $fatal(1, "Queue %0d command %0d: expected %h, got %h", queue, commands[queue],
                   expected, issue_payload[queue]);
          end
          if (issue_ready[queue]) commands[queue] <= commands[queue] + 1;
        end
      end
      if (done) begin
        int unsigned output_words;
        case (scenario)
          MnistMlp: output_words = MNIST_HBM_WRITES;
          QwenGatedMlp: output_words = QWEN_HBM_WRITES;
          QwenRmsnorm: output_words = NORM_HBM_WRITES;
          VectorKernel: output_words = 2 * WORDS_PER_ROW;
          default: output_words = WORDS_PER_ROW;
        endcase
        if (!numeric_case() || engine_idle !== '1 || u_hbm.mu_hbm_writes != output_words) begin
          $fatal(1, "Controller finished before all commands drained and results reached HBM");
        end
        foreach (progress[queue]) begin
          if (progress[queue] != expected_progress(queue)) begin
            $fatal(1, "Controller finished with incomplete progress in queue %0d: %0d", queue,
                   progress[queue]);
          end
        end
      end
    end
  end

  task automatic host_access(input bit write_access, input logic [31:0] address,
                             input logic [31:0] data, output logic [31:0] response);
    if (axi_host) begin
      if (write_access) begin
        axi_write(address, data, 4'hf, AXI_OKAY);
        response = '0;
      end else begin
        axi_read(address, AXI_OKAY, response);
      end
      return;
    end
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

  task automatic seed_hbm();
    if (scenario == QwenGatedMlp) begin
      seed_qwen_hbm();
      return;
    end
    if (scenario == QwenRmsnorm) begin
      norm_seed_inputs();
      return;
    end
    if (scenario == MnistMlp) begin
      seed_mnist_hbm();
      return;
    end
    if (scenario == VectorKernel) begin
      seed_kernel_hbm();
      return;
    end
    if (numeric_case()) begin
      hbm_word_t features, weights;
      if (scenario == OddInt4) begin
        features = odd_a_word();
        weights  = odd_b_word();
      end else begin
        features = features_word();
        weights  = weights_word();
      end
      for (int word_idx = 0; word_idx < WORDS_PER_ROW; word_idx++) begin
        u_hbm.hbm_write(HBM_A + 34'(word_idx * HBM_WORD_BYTES), word_idx == 0 ? features : '0);
        u_hbm.hbm_write(HBM_ZERO + 34'(word_idx * HBM_WORD_BYTES), '0);
        u_hbm.hbm_write(HBM_BIAS + 34'(word_idx * HBM_WORD_BYTES),
                        scenario == OddInt4 ? odd_bias_word(word_idx) : bias_word(word_idx));
        u_hbm.hbm_write(HBM_C + 34'(word_idx * HBM_WORD_BYTES), matrix_output_seed(word_idx));
      end
      u_hbm.hbm_write(HBM_B, weights);
    end else if (scenario == HbmFault) begin
      u_hbm.hbm_write(HBM_A, features_word());
    end
    for (int word_idx = 0; word_idx < WORDS_PER_ROW; word_idx++) begin
      u_hbm.hbm_write(HBM_RESULT + 34'(word_idx * HBM_WORD_BYTES), c_initial_word());
    end
  endtask

  task automatic check_output();
    int logits[ROWS][COLS];
    if (scenario == QwenGatedMlp) begin
      check_qwen_output();
      return;
    end
    if (scenario == QwenRmsnorm) begin
      norm_check_output();
      return;
    end
    if (scenario == MnistMlp) begin
      check_mnist_output();
      return;
    end
    if (scenario == VectorKernel) begin
      check_kernel_output(HBM_INTERMEDIATE, 1);
      check_kernel_output(HBM_RESULT, 2);
      return;
    end
    for (int word_idx = 0; word_idx < WORDS_PER_ROW; word_idx++) begin
      hbm_word_t actual;
      u_hbm.hbm_read(HBM_RESULT + 34'(word_idx * HBM_WORD_BYTES), actual);
      for (int lane = 0; lane < LOGITS_PER_WORD; lane++) begin
        int idx = word_idx * LOGITS_PER_WORD + lane;
        logic [31:0] expected;
        if (scenario == OddInt4) begin
          expected = odd_reference(idx);
        end else if (scenario != Classifier) begin
          expected = 32'ha5a5_a5a5;
        end else if (idx < ROWS * COLS) begin
          expected = reference_logit(idx / COLS, idx % COLS);
          logits[idx/COLS][idx%COLS] = int'(actual[32*lane+:32]);
          if (corrupt_expected != 0 && idx == 0) expected ^= 1;
        end else begin
          expected = padding(idx);
        end
        if (actual[32*lane+:32] !== expected) begin
          $fatal(1, {"ACCELERATOR_E2E_MISMATCH word=%0d lane=%0d ", "expected=%08h actual=%08h"},
                 word_idx, lane, expected, actual[32*lane+:32]);
        end
      end
    end
    if (scenario == Classifier) begin
      for (int sample = 0; sample < ROWS; sample ++) begin
        int prediction = 0;
        int golden_class = expected_class(sample);
        for (int c = 1; c < COLS; c++) begin
          if (logits[sample][c] > logits[sample][prediction]) prediction = c;
        end
        if (prediction != golden_class) begin
          $fatal(1, "Sample %0d: expected class %0d, got %0d", sample, golden_class, prediction);
        end
      end
    end
  endtask

  task automatic check_completion();
    if (done !== 1'b1 || host_irq !== 1'b1 || fault !== 1'b0) begin
      $fatal(1, "Expected completion IRQ: done=%b fault=%b irq=%b", done, fault, host_irq);
    end
    check_csr('h008, 3);
    check_csr('h010, SUCCESS_RESULT);
    check_csr('h014, 1);
    check_csr('h020, expected_progress(MEMORY_QUEUE));
    check_csr('h024, expected_progress(MATRIX_QUEUE));
    check_csr('h028, expected_progress(VECTOR_QUEUE));
    check_csr('h02c, 'h707);
    check_csr('h040, 3);
    host_write('h014, 1);
    if (host_irq !== 1'b0 || done !== 1'b1) begin
      $fatal(1, "Completion acknowledgement failed");
    end
  endtask

  task automatic check_fault();
    logic [2:0] expected_fault = 3'b001 << failed_queue;
    if (fault !== 1'b1 || host_irq !== 1'b1 || done !== 1'b0) begin
      $fatal(1, "Expected fault IRQ: done=%b fault=%b irq=%b", done, fault, host_irq);
    end
    for (int cycle = 0; cycle < 500; cycle++) begin
      @(negedge clk);
      if (engine_idle === '1) break;
    end
    if (engine_idle !== '1 || observed_fault !== expected_fault) begin
      $fatal(1, "Expected fault source %b and drain, got fault %b idle %b", expected_fault,
             observed_fault, engine_idle);
    end
    check_csr('h008, 5);
    check_csr('h010, 0);
    check_csr('h014, 2);
    check_csr('h020, 0);
    check_csr('h024, 0);
    check_csr('h028, 0);
    if (fault !== 1'b1 || done !== 1'b0) $fatal(1, "Fault status changed after draining");
  endtask

  task automatic start_job();
    host_write('h00c, 32'(scenario));
    host_write('h018, 3);
    host_write('h004, 1);
  endtask

  task automatic restart_during_vector();
    for (int cycle = 0; cycle < 30000; cycle++) begin
      @(negedge clk);
      if (commands[VECTOR_QUEUE] == 2) break;
    end
    if (commands[VECTOR_QUEUE] != 2 || progress[VECTOR_QUEUE] != 2 ||
        progress[MEMORY_QUEUE] != 10 || engine_idle[VECTOR_QUEUE] !== 1'b0 ||
        engine_idle[MEMORY_QUEUE] !== 1'b1 || mu_wvalid || mu_arvalid ||
        (|u_system.u_datapath.vec_req_valid) ||
        u_hbm.mu_hbm_writes != 0 || done || fault || host_irq) begin
      $fatal(1, "Reset checkpoint requires the second Vector command in flight before SRAM access");
    end
    hold_system_reset = 1;
    repeat (5) @(negedge clk);
    if (done || fault || host_irq || issue_valid !== '0) begin
      $fatal(1, "Reset failed to cancel the first job");
    end
    hold_system_reset = 0;
    check_csr('h008, 0);
    check_csr('h014, 0);
    check_csr('h020, 0);
    check_csr('h024, 0);
    check_csr('h028, 0);
    check_csr('h02c, 'h707);
    start_job();
  endtask

  initial begin
    string firmware_path;
    int unsigned image_words;
    int unsigned expected_hbm_reads, expected_hbm_writes, expected_host_writes, expected_host_reads;
    int cycle_limit;
    if (!$value$plusargs("scenario=%s", scenario_name)) scenario_name = "classifier";
    case (scenario_name)
      "classifier":          scenario = Classifier;
      "axi_classifier": begin
        scenario = Classifier;
        axi_host = 1;
      end
      "reset_restart": begin
        scenario = Classifier;
        reset_restart = 1;
      end
      "matrix_fault":        scenario = MatrixFault;
      "vector_fault":        scenario = VectorFault;
      "memory_fault":        scenario = MemoryFault;
      "hbm_fault":           scenario = HbmFault;
      "odd_int4":            scenario = OddInt4;
      "mnist_mlp":           scenario = MnistMlp;
      "vector_kernel":       scenario = VectorKernel;
      "vector_kernel_fault": scenario = VectorKernelFault;
      "qwen_gated_mlp":      scenario = QwenGatedMlp;
      "qwen_rmsnorm":        scenario = QwenRmsnorm;
      default:               $fatal(1, "Unknown accelerator scenario %s", scenario_name);
    endcase
    failed_queue = scenario == MatrixFault ? MATRIX_QUEUE :
                   scenario inside {VectorFault, VectorKernelFault} ? VECTOR_QUEUE : MEMORY_QUEUE;
    if (!$value$plusargs("corrupt_expected=%d", corrupt_expected)) corrupt_expected = 0;
    if (scenario == MnistMlp) read_mnist_mlp_fixture();
    if (scenario == QwenGatedMlp) read_qwen_fixture();
    if (scenario == QwenRmsnorm) norm_read_fixture();
    if (!$value$plusargs(
        "firmware=%s", firmware_path
      ) || !$value$plusargs(
        "firmware_words=%d", image_words
      ) || image_words == 0 || image_words > FIRMWARE_WORDS) begin
      $fatal(1, "Supply +firmware and +firmware_words for the controller image");
    end
    $readmemh(firmware_path, firmware_image, 0, image_words - 1);

    wait (rst_n === 1'b1);
    if (axi_host) check_axi_rejections();
    seed_hbm();
    for (int unsigned word_idx = 0; word_idx < image_words; word_idx++) begin
      if ($isunknown(firmware_image[word_idx])) begin
        $fatal(1, "Missing or invalid firmware word %0d", word_idx);
      end
      host_write(FIRMWARE_BASE + word_idx * 4, firmware_image[word_idx]);
    end
    check_csr('h000, 1);
    start_job();
    if (reset_restart) restart_during_vector();
    case (scenario)
      MnistMlp, VectorKernel, QwenGatedMlp: cycle_limit = 200000;
      QwenRmsnorm: cycle_limit = 350000;
      default: cycle_limit = 30000;
    endcase
    for (int cycle = 0; cycle < cycle_limit; cycle++) begin
      @(negedge clk);
      if (done === 1'b1 || fault === 1'b1) break;
    end
    if (!done && !fault) begin
      $fatal(1, {"No completion or fault for %s. Commands=%0d/%0d/%0d progress=%0d/%0d/%0d ",
                 "issue valid/ready=%b/%b idle=%b HBM reads/writes=%0d/%0d"}, scenario_name,
             commands[MEMORY_QUEUE], commands[MATRIX_QUEUE], commands[VECTOR_QUEUE],
             progress[MEMORY_QUEUE], progress[MATRIX_QUEUE], progress[VECTOR_QUEUE], issue_valid,
             issue_ready, engine_idle, u_hbm.mu_hbm_reads, u_hbm.mu_hbm_writes);
    end
    if (numeric_case()) check_completion();
    else check_fault();
    check_output();

    for (int queue = 0; queue < 3; queue++) begin
      if (commands[queue] != expected_commands(queue))
        $fatal(
          1,
          "Queue %0d consumed %0d commands, expected %0d",
          queue,
          commands[queue],
          expected_commands(
            queue
          )
        );
    end
    if (scenario == MnistMlp) begin
      expected_hbm_reads   = MNIST_HBM_READS;
      expected_hbm_writes  = MNIST_HBM_WRITES;
      expected_host_writes = MNIST_HOST_WRITES;
      expected_host_reads  = MNIST_HBM_WRITES;
    end else if (scenario == QwenGatedMlp) begin
      expected_hbm_reads   = QWEN_HBM_READS;
      expected_hbm_writes  = QWEN_HBM_WRITES;
      expected_host_writes = QWEN_HOST_WRITES;
      expected_host_reads  = QWEN_HBM_WRITES;
    end else if (scenario == QwenRmsnorm) begin
      expected_hbm_reads   = NORM_HBM_READS;
      expected_hbm_writes  = NORM_HBM_WRITES;
      expected_host_writes = NORM_HOST_WRITES;
      expected_host_reads  = NORM_HBM_WRITES;
    end else if (scenario == VectorKernel) begin
      expected_hbm_reads   = 4 * WORDS_PER_ROW;
      expected_hbm_writes  = 2 * WORDS_PER_ROW;
      expected_host_writes = 5 * WORDS_PER_ROW;
      expected_host_reads  = 2 * WORDS_PER_ROW;
    end else begin
      if (numeric_case()) expected_hbm_reads = 4 * WORDS_PER_ROW + 1;
      else expected_hbm_reads = int'(scenario == HbmFault);
      expected_hbm_writes  = numeric_case() ? WORDS_PER_ROW : 0;
      expected_host_writes = WORDS_PER_ROW + expected_hbm_reads;
      expected_host_reads  = WORDS_PER_ROW;
    end
    if (reset_restart) expected_hbm_reads *= 2;
    if (u_hbm.tlc_writes != expected_host_writes || u_hbm.tlc_reads != expected_host_reads ||
        u_hbm.mu_hbm_writes != expected_hbm_writes ||
        u_hbm.mu_hbm_reads != expected_hbm_reads) begin
      $fatal(1, "HBM counts differed: host writes/reads=%0d/%0d device writes/reads=%0d/%0d",
             u_hbm.tlc_writes, u_hbm.tlc_reads, u_hbm.mu_hbm_writes, u_hbm.mu_hbm_reads);
    end
    if (axi_host) begin
      if (axi_aw_first == 0 || axi_w_first == 0 || axi_reads == 0 || axi_errors != 2) begin
        $fatal(1, "AXI case missed independent channels, stalled responses, or errors");
      end
      $display("AXI_HOST writes=%0d reads=%0d aw_first=%0d w_first=%0d errors=%0d", axi_writes,
               axi_reads, axi_aw_first, axi_w_first, axi_errors);
    end
    if (numeric_case()) begin
      int predictions, matrix_elements, results, simd_actions;
      predictions = 0;
      matrix_elements = ROWS * COLS;
      results = expected_host_reads * LOGITS_PER_WORD;
      simd_actions = kernel_simd_actions;
      case (scenario)
        Classifier: predictions = ROWS;
        OddInt4: matrix_elements = ODD_ROWS * ODD_COLS;
        VectorKernel: matrix_elements = 0;
        QwenGatedMlp: begin
          matrix_elements = 3 * ROWS * COLS;
          results = QWEN_RESULTS;
          simd_actions = qwen_simd_actions;
        end
        QwenRmsnorm: begin
          matrix_elements = 0;
          results = NORM_RESULTS;
          simd_actions = norm_simd_actions;
        end
        MnistMlp: begin
          predictions = MNIST_SAMPLES;
          matrix_elements = MNIST_MATRIX_ELEMENTS;
        end
        default: $fatal(1, "Unknown numeric scenario %0d", scenario);
      endcase
      $display({"RESULT accelerator_e2e case=%s memory_commands=%0d matrix_commands=%0d ",
                "vector_commands=%0d memory_progress=%0d matrix_progress=%0d vector_progress=%0d ",
                "tlc_writes=%0d tlc_reads=%0d mu_writes=%0d mu_reads=%0d results=%0d ",
                "predictions=%0d resets=%0d matrix_elements=%0d kernel_simd_actions=%0d PASS"},
                 scenario_name, commands[MEMORY_QUEUE], commands[MATRIX_QUEUE],
                 commands[VECTOR_QUEUE], progress[MEMORY_QUEUE], progress[MATRIX_QUEUE],
                 progress[VECTOR_QUEUE], u_hbm.tlc_writes, u_hbm.tlc_reads, u_hbm.mu_hbm_writes,
                 u_hbm.mu_hbm_reads, results, predictions, reset_restart, matrix_elements,
                 simd_actions);
    end else begin
      $display({"RESULT accelerator_e2e case=%s fault_queue=%0d memory_commands=%0d ",
                "matrix_commands=%0d vector_commands=%0d memory_progress=%0d matrix_progress=%0d ",
                "vector_progress=%0d tlc_writes=%0d tlc_reads=%0d mu_writes=%0d mu_reads=%0d ",
                "results=128 PASS"}, scenario_name, failed_queue, commands[MEMORY_QUEUE],
                 commands[MATRIX_QUEUE], commands[VECTOR_QUEUE], progress[MEMORY_QUEUE],
                 progress[MATRIX_QUEUE], progress[VECTOR_QUEUE], u_hbm.tlc_writes, u_hbm.tlc_reads,
                 u_hbm.mu_hbm_writes, u_hbm.mu_hbm_reads);
    end
    $finish;
  end

  initial begin
    #1ms;
    $fatal(1, "Accelerator end-to-end test timed out");
  end

endmodule
