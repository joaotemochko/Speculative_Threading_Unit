`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_memory_tracker
 * @brief O "Espião": detecta dependências RAW entre mestre e worker.
 *
 * Para cada linha física tocada pelo worker guarda quais bytes ele leu antes de
 * escrever (rmask) e quais escreveu (wmask). Uma escrita do mestre que se torna
 * visível (ponto de serialização da interconexão) sobre um byte de rmask é
 * violação: o worker leu o valor antigo. Bytes escritos antes pelo próprio
 * worker não contam (renomeação de memória). A máscara por byte evita falso
 * compartilhamento na fronteira entre os blocos de iterações.
 */
module stu_memory_tracker #(
  parameter int DEPTH = 64,
  parameter int SOFT  = 40,
  parameter int HARD  = 56
)(
  input  wire               clk,
  input  wire               rst,
  input  wire               clear_in,        // início de época
  input  wire               active_in,

  // acessos do worker (load e store no mesmo ciclo: o store é mais antigo)
  input  wire               ld_valid_in, st_valid_in,
  input  stu_pkg::line_t    ld_line_in, st_line_in,
  input  wire  [63:0]       ld_mask_in, st_mask_in,

  // escrita do mestre se tornando visível
  input  wire               m_valid_in,
  input  stu_pkg::line_t    m_line_in,
  input  wire  [63:0]       m_mask_in,

  output logic              soft_full_out,
  output logic              hard_full_out,
  output logic              violation_out
);
  localparam int IW = $clog2(DEPTH);

  stu_pkg::line_t    tag   [DEPTH];
  logic [63:0]       rmask [DEPTH];
  logic [63:0]       wmask [DEPTH];
  logic [DEPTH-1:0]  used;
  logic [IW:0]       count;

  // acesso do worker: registrado 1 ciclo; escrita do mestre: 2 ciclos. Assim a
  // comparação já enxerga toda leitura feita até o ciclo da escrita, inclusive.
  logic           l_v, t_v;
  stu_pkg::line_t l_line, t_line;
  logic [63:0]    l_mask, t_mask;
  logic           s1_v, s2_v;
  stu_pkg::line_t s1_line, s2_line;
  logic [63:0]    s1_mask, s2_mask;

  logic          l_hit, t_hit, same, l_new, t_new;
  logic [IW-1:0] l_hit_i, t_hit_i, l_i, t_i;
  logic [1:0]    n_new;
  always_comb begin
    l_hit = 1'b0; l_hit_i = '0; t_hit = 1'b0; t_hit_i = '0;
    for (int e = 0; e < DEPTH; e++) begin
      if (used[e] && tag[e] == l_line) begin l_hit = 1'b1; l_hit_i = IW'(e); end
      if (used[e] && tag[e] == t_line) begin t_hit = 1'b1; t_hit_i = IW'(e); end
    end
    same  = l_v && t_v && l_line == t_line;
    t_new = t_v && !t_hit;
    l_new = l_v && !l_hit && !same;
    n_new = 2'(t_new) + 2'(l_new);
    t_i   = t_hit ? t_hit_i : count[IW-1:0];
    l_i   = l_hit ? l_hit_i : same ? t_i : count[IW-1:0] + IW'(t_new);
  end

  logic overflow, over_q;
  assign overflow      = (count + (IW+1)'(n_new)) > (IW+1)'(DEPTH);
  always_ff @(posedge clk or posedge rst)
    if (rst) begin soft_full_out <= 1'b0; hard_full_out <= 1'b0; over_q <= 1'b0; end
    else begin
      soft_full_out <= !clear_in && count >= (IW+1)'(SOFT);
      hard_full_out <= !clear_in && count >= (IW+1)'(HARD);
      over_q        <= !clear_in && active_in && overflow;   // antes do s_calm, que espera 3 ciclos
    end

  always_comb begin
    violation_out = 1'b0;
    if (active_in) begin
      if (over_q) violation_out = 1'b1;
      if (s2_v) begin
        for (int e = 0; e < DEPTH; e++)
          if (used[e] && tag[e] == s2_line && (rmask[e] & s2_mask) != '0) violation_out = 1'b1;
      end
    end
  end

  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      used <= '0; count <= '0;
      l_v <= 1'b0; t_v <= 1'b0; l_line <= '0; t_line <= '0; l_mask <= '0; t_mask <= '0;
      s1_v <= 1'b0; s2_v <= 1'b0;
      s1_line <= '0; s2_line <= '0; s1_mask <= '0; s2_mask <= '0;
    end else begin
      l_v <= ld_valid_in && active_in; l_line <= ld_line_in; l_mask <= ld_mask_in;
      t_v <= st_valid_in && active_in; t_line <= st_line_in; t_mask <= st_mask_in;
      s1_v <= m_valid_in; s1_line <= m_line_in; s1_mask <= m_mask_in;
      s2_v <= s1_v;       s2_line <= s1_line;   s2_mask <= s1_mask;
      if (clear_in) begin
        used <= '0; count <= '0; l_v <= 1'b0; t_v <= 1'b0; s1_v <= 1'b0; s2_v <= 1'b0;
      end else if (active_in && !overflow) begin
        count <= count + (IW+1)'(n_new);
        if (t_v) used[t_i] <= 1'b1;
        if (l_v) used[l_i] <= 1'b1;
      end
    end
  end

  for (genvar e = 0; e < DEPTH; e++) begin : g_ent
    logic        t_we, l_we;
    logic [63:0] r0, w0;
    assign t_we = active_in && !overflow && t_v && t_i == IW'(e);
    assign l_we = active_in && !overflow && l_v && l_i == IW'(e);
    assign r0   = used[e] ? rmask[e] : 64'd0;
    assign w0   = (used[e] ? wmask[e] : 64'd0) | (t_we ? t_mask : 64'd0);
    always_ff @(posedge clk) if ((t_we || l_we) && !used[e]) tag[e] <= t_we ? t_line : l_line;
    always_ff @(posedge clk) if (t_we || l_we) begin
      wmask[e] <= w0;
      rmask[e] <= r0 | (l_we ? (l_mask & ~w0) : 64'd0);
    end
  end

endmodule
