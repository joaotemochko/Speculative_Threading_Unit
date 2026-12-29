(* blackbox *) module MEMBB #(parameter SIZE = 4, WIDTH = 8, ABITS = 2, RP = 1, WP = 1)
  (input clk, input [RP*ABITS-1:0] ra, output [RP*WIDTH-1:0] rd, input [WP*WIDTH-1:0] we, input [WP*ABITS-1:0] wa, input [WP*WIDTH-1:0] wd);
endmodule
