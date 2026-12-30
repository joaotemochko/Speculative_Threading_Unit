`default_nettype none
// Só para medir área: o que StuSoc.connect acrescenta fora dos núcleos e de stu_nax.
// MB = bits que cada papel cruza (entradas e saídas por hart); os bancos guardam o contexto do emprestado.
module stu_role_glue #(parameter int MB = 1300)(
  input  wire               clk, swap, we,
  input  wire  [1:0][MB-1:0] a, output wire [1:0][MB-1:0] y,
  input  wire  [4:0]        i, input wire [1:0][63:0] wd, output logic [1:0][63:0] q
);
  assign y = swap ? {a[0], a[1]} : a;
  logic [63:0] mi [32], mf [32];
  always_ff @(posedge clk) begin
    if (we) begin mi[i] <= wd[0]; mf[i] <= wd[1]; end
    q <= {mf[i], mi[i]};
  end
endmodule
