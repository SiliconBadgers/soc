// Ibex command queues, compute engines, shared SRAM, and the Memory Unit HBM port.
module accelerator_system #(
    parameter int unsigned RamWords = 4096,
    parameter int unsigned PayloadWidth = 512,
    parameter int unsigned CounterWidth = 32,
    parameter int unsigned QueueDepth = 4
) (
    input logic clk_i,
    input logic rst_ni,
    input logic host_req_i,
    output logic host_gnt_o,
    input logic host_we_i,
    input logic [31:0] host_addr_i,
    input logic [31:0] host_wdata_i,
    input logic [3:0] host_be_i,
    output logic host_rvalid_o,
    output logic [31:0] host_rdata_o,
    output logic host_error_o,
    output logic host_irq_o,
    output logic done_o,
    output logic fault_o,

    output logic mu_wvalid_o,
    output logic [27:0] mu_waddr_o,
    output logic [511:0] mu_wdata_o,
    input logic mu_wready_i,
    input logic mu_bvalid_i,
    input logic mu_berror_i,
    output logic mu_bready_o,
    output logic mu_arvalid_o,
    output logic [27:0] mu_araddr_o,
    input logic mu_arready_i,
    input logic mu_rvalid_i,
    input logic [511:0] mu_rdata_i,
    input logic mu_rerror_i,
    output logic mu_rready_o
);
  localparam int unsigned MEMORY_QUEUE = 0;
  localparam int unsigned MATRIX_QUEUE = 1;
  localparam int unsigned VECTOR_QUEUE = 2;

  logic [2:0] issue_valid, issue_ready, engine_idle, engine_fault;
  logic [2:0][PayloadWidth-1:0] issue_payload;
  logic [2:0][1:0] increment;
  logic memory_fault, sram_fault;

  assign engine_fault[MEMORY_QUEUE] = memory_fault || sram_fault;

  controller_system #(
      .RamWords(RamWords),
      .PayloadWidth(PayloadWidth),
      .CounterWidth(CounterWidth),
      .QueueDepth(QueueDepth)
  ) u_controller (
      .clk_i,
      .rst_ni,
      .host_req_i,
      .host_gnt_o,
      .host_we_i,
      .host_addr_i,
      .host_wdata_i,
      .host_be_i,
      .host_rvalid_o,
      .host_rdata_o,
      .host_error_o,
      .issue_valid_o(issue_valid),
      .issue_ready_i(issue_ready),
      .issue_payload_o(issue_payload),
      .increment_i(increment),
      .engine_idle_i(engine_idle),
      .engine_fault_i(engine_fault),
      .host_irq_o,
      .done_o,
      .fault_o
  );

  accelerator_datapath #(
      .CommandWidth(PayloadWidth),
      .CounterWidth(CounterWidth)
  ) u_datapath (
      .clk_i,
      .rst_ni,
      .memory_cmd_valid_i(issue_valid[MEMORY_QUEUE]),
      .memory_cmd_i(issue_payload[MEMORY_QUEUE]),
      .memory_cmd_ready_o(issue_ready[MEMORY_QUEUE]),
      .memory_increment_o(increment[MEMORY_QUEUE]),
      .memory_idle_o(engine_idle[MEMORY_QUEUE]),
      .memory_fault_o(memory_fault),
      .matrix_cmd_valid_i(issue_valid[MATRIX_QUEUE]),
      .matrix_cmd_i(issue_payload[MATRIX_QUEUE]),
      .matrix_cmd_ready_o(issue_ready[MATRIX_QUEUE]),
      .matrix_increment_o(increment[MATRIX_QUEUE]),
      .matrix_idle_o(engine_idle[MATRIX_QUEUE]),
      .matrix_fault_o(engine_fault[MATRIX_QUEUE]),
      .vector_cmd_valid_i(issue_valid[VECTOR_QUEUE]),
      .vector_cmd_i(issue_payload[VECTOR_QUEUE]),
      .vector_cmd_ready_o(issue_ready[VECTOR_QUEUE]),
      .vector_increment_o(increment[VECTOR_QUEUE]),
      .vector_idle_o(engine_idle[VECTOR_QUEUE]),
      .vector_fault_o(engine_fault[VECTOR_QUEUE]),
      .sram_fault_o(sram_fault),
      .mu_wvalid_o,
      .mu_waddr_o,
      .mu_wdata_o,
      .mu_wready_i,
      .mu_bvalid_i,
      .mu_berror_i,
      .mu_bready_o,
      .mu_arvalid_o,
      .mu_araddr_o,
      .mu_arready_i,
      .mu_rvalid_i,
      .mu_rdata_i,
      .mu_rerror_i,
      .mu_rready_o
  );
endmodule
