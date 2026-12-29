// techmap: arrays grandes (caches, BTB) viram a caixa-preta MEMBB; a área vem de sram_area()
// em flow.py. Arrays pequenos (ROB, filas) seguem para flip-flops.
(* techmap_celltype = "$mem_v2" *)
module _mem_big (RD_CLK, RD_EN, RD_ARST, RD_SRST, RD_ADDR, RD_DATA, WR_CLK, WR_EN, WR_ADDR, WR_DATA);
  parameter MEMID = ""; parameter SIZE = 4; parameter OFFSET = 0; parameter ABITS = 2; parameter WIDTH = 8; parameter INIT = 1'bx;
  parameter RD_PORTS = 1; parameter RD_CLK_ENABLE = 1'b0; parameter RD_CLK_POLARITY = 1'b0; parameter RD_TRANSPARENCY_MASK = 1'b0;
  parameter RD_COLLISION_X_MASK = 1'b0; parameter RD_WIDE_CONTINUATION = 1'b0; parameter RD_CE_OVER_SRST = 1'b0;
  parameter RD_ARST_VALUE = 1'b0; parameter RD_SRST_VALUE = 1'b0; parameter RD_INIT_VALUE = 1'b0;
  parameter WR_PORTS = 1; parameter WR_CLK_ENABLE = 1'b0; parameter WR_CLK_POLARITY = 1'b0; parameter WR_PRIORITY_MASK = 1'b0;
  parameter WR_WIDE_CONTINUATION = 1'b0;
  input [RD_PORTS-1:0] RD_CLK, RD_EN, RD_ARST, RD_SRST; input [RD_PORTS*ABITS-1:0] RD_ADDR; output [RD_PORTS*WIDTH-1:0] RD_DATA;
  input [WR_PORTS-1:0] WR_CLK; input [WR_PORTS*WIDTH-1:0] WR_EN, WR_DATA; input [WR_PORTS*ABITS-1:0] WR_ADDR;
  wire _TECHMAP_FAIL_ = (SIZE * WIDTH < 24000);
  MEMBB #(.SIZE(SIZE), .WIDTH(WIDTH), .ABITS(ABITS), .RP(RD_PORTS), .WP(WR_PORTS)) mem
    (.clk(WR_CLK[0]), .ra(RD_ADDR), .rd(RD_DATA), .we(WR_EN), .wa(WR_ADDR), .wd(WR_DATA));
endmodule
