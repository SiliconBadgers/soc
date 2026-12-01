// Real compute and transfer engines sharing the banked SRAM.
module accelerator_datapath
  import sram_arbiter_pkg::*;
#(
  parameter int unsigned CommandWidth = 512,
  parameter int unsigned CounterWidth = 32
) (
  input logic clk_i,
  input logic rst_ni,
  input logic matrix_cmd_valid_i,
  input logic [CommandWidth-1:0] matrix_cmd_i,
  output logic matrix_cmd_ready_o,
  output logic [1:0] matrix_increment_o,
  output logic matrix_idle_o,
  output logic matrix_fault_o,
  input logic memory_cmd_valid_i,
  input logic [CommandWidth-1:0] memory_cmd_i,
  output logic memory_cmd_ready_o,
  output logic [1:0] memory_increment_o,
  output logic memory_idle_o,
  output logic memory_fault_o,
  input logic vector_cmd_valid_i,
  input logic [CommandWidth-1:0] vector_cmd_i,
  output logic vector_cmd_ready_o,
  output logic [1:0] vector_increment_o,
  output logic vector_idle_o,
  output logic vector_fault_o,
  output logic sram_fault_o,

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
  logic matrix_req_valid, matrix_req_ready, matrix_req_is_write, matrix_rsp_valid;
  logic [SIZE_WIDTH-1:0] matrix_req_size_bytes;
  logic [ADDR_WIDTH-1:0] matrix_req_addr;
  logic [DATA_WIDTH-1:0] matrix_req_wdata, matrix_rsp_rdata;
  logic [NUM_LANES-1:0] vec_req_valid, vec_req_ready, vec_req_is_write;
  logic [NUM_LANES-1:0] vec_rsp_valid;
  logic [NUM_LANES-1:0][ADDR_WIDTH-1:0] vec_req_addr;
  logic [NUM_LANES-1:0][LANE_DATA_WIDTH-1:0] vec_req_wdata, vec_rsp_rdata;
  logic vec_req_transpose, sram_write_done;
  logic [1:0] vec_req_element_width, sram_element_width;
  req_tag_e sram_write_tag;
  logic memory_busy;
  logic mm_req_valid, mm_req_ready, mm_req_is_write, mm_rsp_valid;
  logic [ADDR_WIDTH-1:0] mm_req_addr;
  logic [DATA_WIDTH-1:0] mm_req_wdata, mm_rsp_rdata;
  logic sram_rd_req, sram_wr_req, sram_req_ready, sram_transpose;
  logic [ADDR_WIDTH-1:0] sram_addr;
  logic [DATA_WIDTH-1:0] sram_wdata, sram_rdata;
  logic [WR_BE_WIDTH-1:0] sram_wr_be;
  req_tag_e sram_tag, sram_rsp_tag;
  logic sram_rsp_valid, sram_rsp_is_write;

  // Include the increment pulse in the busy interval so the controller can
  // observe the final transfer milestone before accepting firmware completion.
  assign memory_idle_o = !memory_busy && (memory_increment_o == '0);

  bpu_matrix_unit #(
    .PayloadWidth(CommandWidth),
    .DataW(DATA_WIDTH),
    .SizeW(SIZE_WIDTH)
  ) u_matrix (
    .clk_i,
    .rst_ni,
    .cmd_valid_i(matrix_cmd_valid_i),
    .cmd_ready_o(matrix_cmd_ready_o),
    .cmd_payload_i(matrix_cmd_i),
    .milestone_inc_o(matrix_increment_o),
    .idle_o(matrix_idle_o),
    .fault_o(matrix_fault_o),
    .matrix_req_valid_o(matrix_req_valid),
    .matrix_req_ready_i(matrix_req_ready),
    .matrix_req_is_write_o(matrix_req_is_write),
    .matrix_req_size_bytes_o(matrix_req_size_bytes),
    .matrix_req_addr_o(matrix_req_addr),
    .matrix_req_wdata_o(matrix_req_wdata),
    // The version-1 matrix decoder rejects transpose flags.
    .matrix_req_transpose_o(),
    .matrix_req_element_width_o(),
    .matrix_rsp_valid_i(matrix_rsp_valid),
    .matrix_rsp_rdata_i(matrix_rsp_rdata)
  );

  memory_unit #(
    .CommandWidth(CommandWidth),
    .CounterWidth(CounterWidth)
  ) u_memory (
    .clk_i,
    .rst_ni,
    .cmd_valid_i(memory_cmd_valid_i),
    .cmd_ready_o(memory_cmd_ready_o),
    .cmd_i(memory_cmd_i),
    .scoreboard_increment_o(memory_increment_o),
    .busy_o(memory_busy),
    .fault_o(memory_fault_o),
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
    .mu_rready_o,
    .mm_req_valid_o(mm_req_valid),
    .mm_req_ready_i(mm_req_ready),
    .mm_req_is_write_o(mm_req_is_write),
    .mm_req_addr_o(mm_req_addr),
    .mm_req_wdata_o(mm_req_wdata),
    .mm_rsp_rdata_i(mm_rsp_rdata)
  );

  logic row_valid, row_ready, row_idle, row_fault, dispatch_idle, dispatch_fault;
  logic [CommandWidth-1:0] row_command;

  assign vector_idle_o  = dispatch_idle && row_idle;
  assign vector_fault_o = dispatch_fault || row_fault;

  vector_dispatch #(
    .CommandWidth(CommandWidth),
    .CounterWidth(CounterWidth)
  ) u_vector_dispatch (
    .clk_i,
    .rst_ni,
    .cmd_valid_i(vector_cmd_valid_i),
    .cmd_ready_o(vector_cmd_ready_o),
    .cmd_i(vector_cmd_i),
    .row_valid_o(row_valid),
    .row_ready_i(row_ready),
    .row_o(row_command),
    .idle_o(dispatch_idle),
    .fault_o(dispatch_fault)
  );

  vector_unit #(
    .CommandWidth(CommandWidth),
    .CounterWidth(CounterWidth)
  ) u_vector (
    .clk_i,
    .rst_ni,
    .cmd_valid_i(row_valid),
    .cmd_ready_o(row_ready),
    .cmd_payload_i(row_command),
    .milestone_inc_o(vector_increment_o),
    .idle_o(row_idle),
    .fault_o(row_fault),
    .vec_req_valid_o(vec_req_valid),
    .vec_req_ready_i(vec_req_ready),
    .vec_req_is_write_o(vec_req_is_write),
    .vec_req_transpose_o(vec_req_transpose),
    .vec_req_element_width_o(vec_req_element_width),
    .vec_req_addr_o(vec_req_addr),
    .vec_req_wdata_o(vec_req_wdata),
    .vec_rsp_valid_i(vec_rsp_valid),
    .vec_rsp_rdata_i(vec_rsp_rdata),
    .sram_wr_done_i(sram_write_done),
    .sram_wr_tag_i(sram_write_tag)
  );

  sram_arbiter u_arbiter (
    .clk_i,
    .rst_ni,
    .matrix_req_valid_i(matrix_req_valid),
    .matrix_req_ready_o(matrix_req_ready),
    .matrix_req_is_write_i(matrix_req_is_write),
    .matrix_req_size_bytes_i(matrix_req_size_bytes),
    .matrix_req_addr_i(matrix_req_addr),
    .matrix_req_wdata_i(matrix_req_wdata),
    .matrix_rsp_valid_o(matrix_rsp_valid),
    .matrix_rsp_rdata_o(matrix_rsp_rdata),
    .vec_req_valid_i(vec_req_valid),
    .vec_req_ready_o(vec_req_ready),
    .vec_req_is_write_i(vec_req_is_write),
    .vec_req_transpose_i(vec_req_transpose),
    .vec_req_element_width_i(vec_req_element_width),
    .vec_req_addr_i(vec_req_addr),
    .vec_req_wdata_i(vec_req_wdata),
    .vec_rsp_valid_o(vec_rsp_valid),
    .vec_rsp_rdata_o(vec_rsp_rdata),
    .mm_req_valid_i(mm_req_valid),
    .mm_req_ready_o(mm_req_ready),
    .mm_req_is_write_i(mm_req_is_write),
    .mm_req_addr_i(mm_req_addr),
    .mm_req_wdata_i(mm_req_wdata),
    .mm_rsp_valid_o(mm_rsp_valid),
    .mm_rsp_rdata_o(mm_rsp_rdata),
    .sram_rd_req_o(sram_rd_req),
    .sram_wr_req_o(sram_wr_req),
    .sram_req_ready_i(sram_req_ready),
    .sram_addr_o(sram_addr),
    .sram_wdata_o(sram_wdata),
    .sram_wr_be_o(sram_wr_be),
    .sram_tag_o(sram_tag),
    .sram_transpose_o(sram_transpose),
    .sram_element_width_o(sram_element_width),
    .sram_rsp_valid_i(sram_rsp_valid),
    .sram_rsp_tag_i(sram_rsp_tag),
    .sram_rsp_is_write_i(sram_rsp_is_write),
    .sram_rdata_i(sram_rdata),
    .sb_rd_done_o(),
    .sb_rd_tag_o(),
    .sb_wr_done_o(sram_write_done),
    .sb_wr_tag_o(sram_write_tag)
  );

  sram_banked u_sram (
    .clk_i,
    .rst_ni,
    .rd_req_i(sram_rd_req),
    .wr_req_i(sram_wr_req),
    .req_ready_o(sram_req_ready),
    .addr_i(sram_addr),
    .wdata_i(sram_wdata),
    .wr_be_i(sram_wr_be),
    .tag_i(sram_tag),
    .transpose_i(sram_transpose),
    .element_width_i(sram_element_width),
    .rsp_valid_o(sram_rsp_valid),
    .rsp_tag_o(sram_rsp_tag),
    .rsp_is_write_o(sram_rsp_is_write),
    .rdata_o(sram_rdata),
    .fault_o(sram_fault_o)
  );

  // The memory unit samples read data one cycle after SRAM request acceptance.
  assert property (@(posedge clk_i) disable iff (!rst_ni || sram_fault_o)
      mm_req_valid && mm_req_ready && !mm_req_is_write |=> mm_rsp_valid)
  else $fatal(1, "Missing memory unit SRAM read response");
endmodule
