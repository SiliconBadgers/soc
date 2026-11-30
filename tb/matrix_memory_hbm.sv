module matrix_memory_hbm #(
  parameter int unsigned WidthInterface = 512,
  parameter int unsigned NumHbmPorts = 4,
  localparam int unsigned ADDR_WIDTH_HBM = 34 - $clog2(WidthInterface / 8)
) (
  output wire clk_o,
  output wire rst_no,
  input logic mu_wvalid_i,
  output logic mu_wready_o,
  input logic [ADDR_WIDTH_HBM-1:0] mu_waddr_i,
  input logic [WidthInterface-1:0] mu_wdata_i,
  output logic mu_bvalid_o,
  input logic mu_bready_i,
  output logic mu_berror_o,
  input logic mu_arvalid_i,
  output logic mu_arready_o,
  input logic [ADDR_WIDTH_HBM-1:0] mu_araddr_i,
  output logic mu_rvalid_o,
  input logic mu_rready_i,
  output logic [WidthInterface-1:0] mu_rdata_o,
  output logic mu_rerror_o
);
  timeunit 1ns; timeprecision 1ps;

  localparam int unsigned WORD_OFFSET_BITS = $clog2(WidthInterface / 8);
  localparam int unsigned TRANSACTION_TIMEOUT_CYCLES = 4096;
  logic i_clk_250m = 1'b0;
  logic i_clk_hbm_ref = 1'b0;
  logic i_rst_250m_n = 1'b0;
  logic monitor_reset_n = 1'b0;
  logic tlc_wvalid = 1'b0, tlc_wready, tlc_bvalid, tlc_berror;
  logic tlc_bready = 1'b0;
  logic [ADDR_WIDTH_HBM-1:0] tlc_waddr = '0, tlc_araddr = '0;
  logic [WidthInterface-1:0] tlc_wdata = '0, tlc_rdata;
  logic tlc_arvalid = 1'b0, tlc_arready, tlc_rvalid, tlc_rerror;
  logic tlc_rready = 1'b0;
  cfg_bus_t hbm_stat_bus ();
  int unsigned tlc_writes = 0, tlc_reads = 0;
  int unsigned mu_hbm_writes = 0, mu_hbm_reads = 0;

  always #2 i_clk_250m = ~i_clk_250m;
  always #5 i_clk_hbm_ref = ~i_clk_hbm_ref;

  platform_hbm_wrapper #(
    .WidthInterface(WidthInterface),
    .NumHbmPorts(NumHbmPorts),
    .MaxReadsInFlight(8)
  ) u_wrapper (
    .i_clk_250m,
    .i_clk_hbm_ref,
    .i_rst_250m_n,
    .o_clk_450m(clk_o),
    .o_rst_450m_n(rst_no),
    .mu_wvalid_i,
    .mu_wready_o,
    .mu_waddr_i,
    .mu_wdata_i,
    .mu_bvalid_o,
    .mu_bready_i,
    .mu_berror_o,
    .mu_arvalid_i,
    .mu_arready_o,
    .mu_araddr_i,
    .mu_rvalid_o,
    .mu_rready_i,
    .mu_rdata_o,
    .mu_rerror_o,
    .tlc_wvalid_i(tlc_wvalid),
    .tlc_wready_o(tlc_wready),
    .tlc_waddr_i(tlc_waddr),
    .tlc_wdata_i(tlc_wdata),
    .tlc_bvalid_o(tlc_bvalid),
    .tlc_bready_i(tlc_bready),
    .tlc_berror_o(tlc_berror),
    .tlc_arvalid_i(tlc_arvalid),
    .tlc_arready_o(tlc_arready),
    .tlc_araddr_i(tlc_araddr),
    .tlc_rvalid_o(tlc_rvalid),
    .tlc_rready_i(tlc_rready),
    .tlc_rdata_o(tlc_rdata),
    .tlc_rerror_o(tlc_rerror),
    .hbm_stat_bus,
    .o_cl_sh_hbm_stat_int(),
    .i_hbm_apb_preset_n_0(monitor_reset_n),
    .o_hbm_apb_paddr_0(),
    .o_hbm_apb_pprot_0(),
    .o_hbm_apb_psel_0(),
    .o_hbm_apb_penable_0(),
    .o_hbm_apb_pwrite_0(),
    .o_hbm_apb_pwdata_0(),
    .o_hbm_apb_pstrb_0(),
    .o_hbm_apb_pready_0(),
    .o_hbm_apb_prdata_0(),
    .o_hbm_apb_pslverr_0(),
    .i_hbm_apb_preset_n_1(monitor_reset_n),
    .o_hbm_apb_paddr_1(),
    .o_hbm_apb_pprot_1(),
    .o_hbm_apb_psel_1(),
    .o_hbm_apb_penable_1(),
    .o_hbm_apb_pwrite_1(),
    .o_hbm_apb_pwdata_1(),
    .o_hbm_apb_pstrb_1(),
    .o_hbm_apb_pready_1(),
    .o_hbm_apb_prdata_1(),
    .o_hbm_apb_pslverr_1()
  );

  initial begin
    hbm_stat_bus.addr = '0;
    hbm_stat_bus.wdata = '0;
    hbm_stat_bus.wr = 1'b0;
    hbm_stat_bus.rd = 1'b0;
    hbm_stat_bus.user = '0;
    repeat (100) @(negedge i_clk_250m);
    monitor_reset_n = 1'b1;
    repeat (2) @(negedge i_clk_250m);
    i_rst_250m_n = 1'b1;
    repeat (25000) begin
      @(negedge i_clk_250m);
      if (rst_no === 1'b1) break;
    end
    if (rst_no !== 1'b1) begin
      $fatal(1, "MATRIX_MEMORY_HBM_STARTUP_TIMEOUT lock=%b complete=%b initialized=%b health=%b",
             u_wrapper.mmcm_locked, u_wrapper.apb_complete, u_wrapper.initialized_sync_q,
             u_wrapper.health_good_q);
    end
  end

  always @(posedge clk_o) begin
    if (rst_no) begin
      if (mu_wvalid_i && mu_wready_o) mu_hbm_writes++;
      if (mu_arvalid_i && mu_arready_o) mu_hbm_reads++;
    end
  end

  // The host submits one full HBM word at a time through the wrapper's TLC client.
  task automatic hbm_write(input logic [33:0] byte_address, input logic [WidthInterface-1:0] data);
    int unsigned cycles;
    @(negedge clk_o);
    if (rst_no !== 1'b1 || byte_address[WORD_OFFSET_BITS-1:0] !== '0) begin
      $fatal(1, "MATRIX_MEMORY_TLC_BAD_WRITE address=%h reset_n=%b", byte_address, rst_no);
    end
    tlc_waddr = byte_address[33:WORD_OFFSET_BITS];
    tlc_wdata = data;
    tlc_wvalid = 1'b1;
    cycles = 0;
    do begin
      @(posedge clk_o);
      cycles++;
    end while (tlc_wready !== 1'b1 && cycles < TRANSACTION_TIMEOUT_CYCLES);
    if (tlc_wready !== 1'b1) begin
      $fatal(1, "MATRIX_MEMORY_TLC_WRITE_TIMEOUT address=%h", byte_address);
    end
    @(negedge clk_o);
    tlc_wvalid = 1'b0;
    tlc_bready = 1'b1;
    cycles = 0;
    do begin
      @(posedge clk_o);
      cycles++;
    end while (tlc_bvalid !== 1'b1 && cycles < TRANSACTION_TIMEOUT_CYCLES);
    if (tlc_bvalid !== 1'b1 || tlc_berror !== 1'b0) begin
      $fatal(1, "MATRIX_MEMORY_TLC_WRITE_RESPONSE address=%h valid=%b error=%b", byte_address,
             tlc_bvalid, tlc_berror);
    end
    @(negedge clk_o);
    tlc_bready = 1'b0;
    tlc_writes++;
  endtask

  task automatic hbm_read(input logic [33:0] byte_address, output logic [WidthInterface-1:0] data);
    int unsigned cycles;
    @(negedge clk_o);
    if (rst_no !== 1'b1 || byte_address[WORD_OFFSET_BITS-1:0] !== '0) begin
      $fatal(1, "MATRIX_MEMORY_TLC_BAD_READ address=%h reset_n=%b", byte_address, rst_no);
    end
    tlc_araddr = byte_address[33:WORD_OFFSET_BITS];
    tlc_arvalid = 1'b1;
    cycles = 0;
    do begin
      @(posedge clk_o);
      cycles++;
    end while (tlc_arready !== 1'b1 && cycles < TRANSACTION_TIMEOUT_CYCLES);
    if (tlc_arready !== 1'b1) begin
      $fatal(1, "MATRIX_MEMORY_TLC_READ_TIMEOUT address=%h", byte_address);
    end
    @(negedge clk_o);
    tlc_arvalid = 1'b0;
    tlc_rready = 1'b1;
    cycles = 0;
    do begin
      @(posedge clk_o);
      cycles++;
    end while (tlc_rvalid !== 1'b1 && cycles < TRANSACTION_TIMEOUT_CYCLES);
    if (tlc_rvalid !== 1'b1 || tlc_rerror !== 1'b0) begin
      $fatal(1, "MATRIX_MEMORY_TLC_READ_RESPONSE address=%h valid=%b error=%b", byte_address,
             tlc_rvalid, tlc_rerror);
    end
    data = tlc_rdata;
    @(negedge clk_o);
    tlc_rready = 1'b0;
    tlc_reads++;
  endtask
endmodule
