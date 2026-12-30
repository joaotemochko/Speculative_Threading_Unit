`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_read_set
 * @brief O read-set do "Espião" em SRAM, associativo por conjunto.
 *
 * Mesmo contrato e mesma latência de stu_memory_tracker com OWN_W = 0: quem informa o
 * load já tirou dele os bytes escritos pelo próprio worker. Só erra para o lado do squash.
 *
 * Conjunto cheio: a linha que não coube marca o conjunto como transbordado e, até o fim
 * da época, qualquer escrita do mestre nesse conjunto conta como conflito. Nada se perde
 * e nenhuma leitura precisa esperar.
 *
 * Duas cópias da SRAM (1 leitura + 1 escrita cada): uma para o load do worker, que lê,
 * acumula a máscara e escreve no ciclo seguinte; outra para a escrita do mestre.
 */
module stu_read_set #(
  parameter int DEPTH = 128,
  parameter int WAYS  = 4,
  parameter int SOFT  = 80,
  parameter int HARD  = 112,
  parameter int GRAN  = 1
)(
  input  wire               clk,
  input  wire               rst,
  input  wire               clear_in,
  input  wire               active_in,

  input  wire               ld_valid_in,
  input  stu_pkg::line_t    ld_line_in,
  input  wire  [63:0]       ld_mask_in,

  input  wire               m_valid_in,
  input  stu_pkg::line_t    m_line_in,
  input  wire  [63:0]       m_mask_in,

  output logic              soft_full_out,
  output logic              hard_full_out,
  input  wire  [stu_pkg::LGW-1:0] pos_in,
  output logic [stu_pkg::LGW-1:0] pos_out,
  output logic              violation_out
);
  localparam int SETS = DEPTH / WAYS;
  localparam int SW   = $clog2(SETS);
  localparam int CW   = $clog2(DEPTH) + 1;
  localparam int MW   = 64 / GRAN;
  localparam int TGW  = $bits(stu_pkg::line_t) - SW;
  localparam int EW   = MW + stu_pkg::LGW + TGW;
  typedef logic [SW-1:0] set_t;
  typedef logic [MW-1:0] gmask_t;
  typedef struct packed { logic [TGW-1:0] tag; logic [stu_pkg::LGW-1:0] pos; gmask_t mask; } ent_t;

  function automatic gmask_t any(input logic [63:0] b);
    for (int g = 0; g < MW; g++) any[g] = |b[g*GRAN +: GRAN];
  endfunction
  // espalha passos em potência de 2 (colunas de matriz); a etiqueta guarda o resto da linha
  function automatic set_t idx(input stu_pkg::line_t l);
    idx = l[0 +: SW] ^ l[SW +: SW] ^ l[2*SW +: SW];
  endfunction
  function automatic logic [TGW-1:0] tg(input stu_pkg::line_t l);
    tg = l[$bits(stu_pkg::line_t)-1:SW];
  endfunction

  logic [WAYS-1:0] used [SETS];
  logic [SETS-1:0] over;
  logic [CW-1:0]   count;

  // estágio 1 do load: a SRAM lê junto com o registro
  logic           l_v, s1_v, s2_v;
  stu_pkg::line_t l_line, s1_line, s2_line;
  gmask_t         l_mask, s1_mask, s2_mask;
  ent_t           l_rd [WAYS], c_rd [WAYS], l_e [WAYS], c_e [WAYS];

  // última escrita, para a leitura feita na mesma borda
  logic            w_v;
  set_t            w_set;
  logic [WAYS-1:0] w_way;
  ent_t            w_ent;

  wire set_t l_set = idx(l_line);
  wire set_t s_set = idx(s2_line);

  logic [WAYS-1:0] l_hit, free1, way;
  logic            hit, full, we;
  ent_t            ent, old;
  always_comb begin
    old = '0;
    for (int w = 0; w < WAYS; w++) begin
      l_e[w]   = (w_v && w_way[w] && w_set == l_set) ? w_ent : l_rd[w];
      l_hit[w] = used[l_set][w] && l_e[w].tag == tg(l_line);
      if (l_hit[w]) old = old | l_e[w];
    end
    hit   = |l_hit;
    full  = &used[l_set];
    free1 = ~used[l_set] & (used[l_set] + 1'b1);             // vias ocupadas em ordem
    way   = hit ? l_hit : free1;
    we    = l_v && active_in && !clear_in && (hit || !full);
    ent.tag  = tg(l_line);
    ent.mask = old.mask | l_mask;
    // a última leitura que trouxe byte novo: é a melhor aposta de quem leu o byte em conflito
    ent.pos  = (!hit || (l_mask & ~old.mask) != '0) ? pos_in : old.pos;
  end

  for (genvar w = 0; w < WAYS; w++) begin : g_way
    logic [EW-1:0] mem_l [SETS];
    logic [EW-1:0] mem_c [SETS];
    always_ff @(posedge clk) begin
      if (we && way[w]) mem_l[l_set] <= ent;
      l_rd[w] <= mem_l[idx(ld_line_in)];
    end
    always_ff @(posedge clk) begin
      if (we && way[w]) mem_c[l_set] <= ent;
      c_rd[w] <= mem_c[idx(s1_line)];
    end
  end

  always_comb begin
    violation_out = 1'b0; pos_out = '0;
    for (int w = 0; w < WAYS; w++) begin
      c_e[w] = (w_v && w_way[w] && w_set == s_set) ? w_ent : c_rd[w];
      if (active_in && s2_v && used[s_set][w] && c_e[w].tag == tg(s2_line) && (c_e[w].mask & s2_mask) != '0) begin
        violation_out = 1'b1; pos_out = pos_out | c_e[w].pos;
      end
    end
    if (active_in && s2_v && over[s_set]) violation_out = 1'b1;
  end

  always_ff @(posedge clk) begin
    w_set <= l_set; w_way <= way; w_ent <= ent;
    l_line <= ld_line_in; l_mask <= any(ld_mask_in);
    s1_line <= m_line_in; s1_mask <= any(m_mask_in); s2_line <= s1_line; s2_mask <= s1_mask;
  end

  always_ff @(posedge clk or posedge rst)
    if (rst) begin
      for (int s = 0; s < SETS; s++) used[s] <= '0;
      over <= '0; count <= '0; w_v <= 1'b0; l_v <= 1'b0; s1_v <= 1'b0; s2_v <= 1'b0;
      soft_full_out <= 1'b0; hard_full_out <= 1'b0;
    end else begin
      l_v <= ld_valid_in && active_in; s1_v <= m_valid_in; s2_v <= s1_v; w_v <= we;
      soft_full_out <= count >= CW'(SOFT);
      hard_full_out <= count >= CW'(HARD);
      if (we && !hit) begin used[l_set] <= used[l_set] | free1; count <= count + 1'b1; end
      if (l_v && active_in && !hit && full) over[l_set] <= 1'b1;
      if (clear_in) begin
        for (int s = 0; s < SETS; s++) used[s] <= '0;
        over <= '0; count <= '0; l_v <= 1'b0; s1_v <= 1'b0; s2_v <= 1'b0;
        soft_full_out <= 1'b0; hard_full_out <= 1'b0;
      end
    end
endmodule
