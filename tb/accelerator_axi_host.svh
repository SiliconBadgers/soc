  localparam logic [1:0] AXI_OKAY = 2'b00;
  localparam logic [1:0] AXI_SLVERR = 2'b10;
  localparam int AXI_TIMEOUT = 100;
  localparam int AXI_RESPONSE_STALL = 3;

  bit axi_host;
  logic axi_host_req, axi_host_we;
  logic [31:0] axi_host_addr, axi_host_wdata;
  logic [3:0] axi_host_be;
  logic [31:0] awaddr = '0, wdata = '0, araddr = '0, rdata;
  logic [3:0] wstrb = '0;
  logic awvalid = 0, wvalid = 0, arvalid = 0, bready = 0, rready = 0;
  logic awready, wready, arready, bvalid, rvalid;
  logic [1:0] bresp, rresp;
  int unsigned axi_writes = 0, axi_reads = 0;
  int unsigned axi_aw_first = 0, axi_w_first = 0, axi_errors = 0;

  controller_axi_lite u_host_transport (
    .clk_i(clk),
    .rst_ni(rst_n),
    .awaddr_i(awaddr),
    .awvalid_i(awvalid),
    .awready_o(awready),
    .wdata_i(wdata),
    .wstrb_i(wstrb),
    .wvalid_i(wvalid),
    .wready_o(wready),
    .bresp_o(bresp),
    .bvalid_o(bvalid),
    .bready_i(bready),
    .araddr_i(araddr),
    .arvalid_i(arvalid),
    .arready_o(arready),
    .rdata_o(rdata),
    .rresp_o(rresp),
    .rvalid_o(rvalid),
    .rready_i(rready),
    .host_req_o(axi_host_req),
    .host_gnt_i(host_gnt && axi_host),
    .host_we_o(axi_host_we),
    .host_addr_o(axi_host_addr),
    .host_wdata_o(axi_host_wdata),
    .host_be_o(axi_host_be),
    .host_rvalid_i(host_rvalid && axi_host),
    .host_rdata_i(host_rdata),
    .host_error_i(host_error)
  );

  task automatic axi_send_aw(input logic [31:0] address);
    @(negedge clk);
    awaddr  = address;
    awvalid = 1;
    for (int cycle = 0; cycle < AXI_TIMEOUT; cycle++) begin
      @(posedge clk);
      if (awready === 1'b1) begin
        @(negedge clk);
        awvalid = 0;
        awaddr  = '1;
        return;
      end
    end
    $fatal(1, "AXI AW timeout for %08h", address);
  endtask

  task automatic axi_send_w(input logic [31:0] data, input logic [3:0] byte_enable);
    @(negedge clk);
    wdata  = data;
    wstrb  = byte_enable;
    wvalid = 1;
    for (int cycle = 0; cycle < AXI_TIMEOUT; cycle++) begin
      @(posedge clk);
      if (wready === 1'b1) begin
        @(negedge clk);
        wvalid = 0;
        wdata  = '1;
        wstrb  = '0;
        return;
      end
    end
    $fatal(1, "AXI W timeout");
  endtask

  task automatic axi_check_unpaired_write();
    repeat (2) begin
      @(negedge clk);
      if (axi_host_req !== 1'b0 || bvalid !== 1'b0) begin
        $fatal(1, "AXI host issued a write before accepting both AW and W");
      end
    end
  endtask

  task automatic axi_write(input logic [31:0] address, input logic [31:0] data,
                           input logic [3:0] byte_enable, input logic [1:0] expected);
    // Exercise each arrival order with a gap after the first handshake.
    if (axi_writes % 2 == 0) begin
      axi_send_aw(address);
      axi_check_unpaired_write();
      axi_send_w(data, byte_enable);
      axi_aw_first++;
    end else begin
      axi_send_w(data, byte_enable);
      axi_check_unpaired_write();
      axi_send_aw(address);
      axi_w_first++;
    end
    for (int cycle = 0; cycle < AXI_TIMEOUT; cycle++) begin
      @(negedge clk);
      if (bvalid === 1'b1) begin
        repeat (AXI_RESPONSE_STALL) begin
          if (bvalid !== 1'b1 || bresp !== expected || bready !== 1'b0) begin
            $fatal(1, "Stalled AXI B at %08h: expected %b, got %b", address, expected, bresp);
          end
          @(negedge clk);
        end
        bready = 1;
        @(posedge clk);
        if (bvalid !== 1'b1 || bresp !== expected) begin
          $fatal(1, "AXI B handshake failed at %08h", address);
        end
        @(negedge clk);
        bready = 0;
        if (bvalid !== 1'b0) $fatal(1, "AXI B remained valid after handshake");
        axi_writes++;
        if (expected == AXI_SLVERR) axi_errors++;
        return;
      end
    end
    $fatal(1, "AXI B timeout for %08h", address);
  endtask

  task automatic axi_read(input logic [31:0] address, input logic [1:0] expected,
                          output logic [31:0] data);
    @(negedge clk);
    araddr  = address;
    arvalid = 1;
    for (int cycle = 0; cycle < AXI_TIMEOUT; cycle++) begin
      @(posedge clk);
      if (arready === 1'b1) break;
    end
    if (arready !== 1'b1) $fatal(1, "AXI AR timeout for %08h", address);
    @(negedge clk);
    arvalid = 0;
    araddr  = '1;
    for (int cycle = 0; cycle < AXI_TIMEOUT; cycle++) begin
      @(negedge clk);
      if (rvalid === 1'b1) begin
        data = rdata;
        repeat (AXI_RESPONSE_STALL) begin
          if (rvalid !== 1'b1 || rresp !== expected || rdata !== data || rready !== 1'b0) begin
            $fatal(1, "Stalled AXI R at %08h: expected %b, got %b", address, expected, rresp);
          end
          @(negedge clk);
        end
        rready = 1;
        @(posedge clk);
        if (rvalid !== 1'b1 || rresp !== expected || rdata !== data) begin
          $fatal(1, "AXI R handshake failed at %08h", address);
        end
        @(negedge clk);
        rready = 0;
        if (rvalid !== 1'b0) $fatal(1, "AXI R remained valid after handshake");
        axi_reads++;
        if (expected == AXI_SLVERR) axi_errors++;
        return;
      end
    end
    $fatal(1, "AXI R timeout for %08h", address);
  endtask

  task automatic check_axi_rejections();
    logic [31:0] response;
    axi_write('h018, 'h3, 4'b0001, AXI_SLVERR);
    axi_read('h001, AXI_SLVERR, response);
    if (response !== '0) $fatal(1, "Rejected native host read returned data");
    axi_read('h018, AXI_OKAY, response);
    if (response !== '0) $fatal(1, "Rejected native host write modified IRQ enable");
  endtask
