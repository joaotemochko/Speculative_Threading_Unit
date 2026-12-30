`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_l1_buffer
 * @brief O "Cofre" para núcleos com L1D write-back coerente.
 *
 * Fica entre a fila de stores do worker e a L1D dele: um store especulativo nunca
 * entra na cache, então o squash não precisa invalidar nada. Por linha de 64 B há
 * tag, estado e máscara de bytes em flip-flops; os dados ficam numa SRAM de
 * DEPTH*8 palavras de 64 bits com 1 escrita e 1 leitura por ciclo.
 *   SPEC : só o worker enxerga.
 *   COMM : época aceita; worker e head enxergam. Drenada pela porta de stores da L1D
 *          do worker, e a coerência da cache a leva aos demais.
 * A porta de leitura serve, nesta ordem: load do worker, load do head, drenagem.
 * Load que perde a porta, ou que precisa de SPEC e COMM ao mesmo tempo, é refeito.
 */
module stu_l1_buffer #(
  parameter int DEPTH = 32,
  parameter int SOFT  = 16,
  parameter int HARD  = 22,
  parameter int HDR   = 2,           // quem drena: 0 = worker, 1 = head, 2 = conforme o uso das linhas
  parameter int FEW   = 4,           // época com até FEW linhas escritas: todas do head
  parameter bit OWN   = 1'b1         // pede a linha em modo exclusivo já no 1º store
)(
  input  wire                 clk,
  input  wire                 rst,
  input  wire                 commit_in, squash_in, discard_in,
  output logic                dr_head_out,      // a drenagem em curso é feita pela L1D do head

  // stores efetivados do worker
  input  wire                 st_valid_in,
  output logic                st_ready_out,
  input  stu_pkg::line_t      st_line_in,
  input  wire  [2:0]          st_dw_in,
  input  wire  [7:0]          st_strb_in,
  input  wire  [63:0]         st_data_in,

  // loads (0 = head, 1 = worker): consulta num ciclo, resposta no seguinte
  input  wire  [1:0]          ld_valid_in,
  input  stu_pkg::line_t [1:0] ld_line_in,
  input  wire  [1:0][2:0]     ld_dw_in,
  input  wire  [1:0][7:0]     ld_strb_in,
  output logic [1:0][7:0]     ld_mask_out,
  output logic [7:0]          ld_own_out,       // bytes que o worker mesmo escreveu nesta época
  output logic [63:0]         ld_data_out,
  output logic [1:0]          ld_redo_out,

  // store do head sobre linha ainda não drenada: espera
  input  stu_pkg::line_t      h_st_line_in,
  output logic                h_st_hold_out,
  input  wire                 h_st_v_in,        // store do head que chegou à L1D
  input  stu_pkg::line_t      h_st_done_in,

  // drenagem -> porta de stores da L1D do worker
  output logic                dr_valid_out,
  output logic                dr_own_out,       // só pede a linha, não escreve
  output stu_pkg::line_t      dr_line_out,
  output logic [2:0]          dr_dw_out,
  output logic [7:0]          dr_strb_out,
  output logic [63:0]         dr_data_out,
  input  wire                 dr_ready_in,
  input  wire                 dr_ack_in, dr_redo_in,   // em ordem; redo refaz tudo que não teve ack

  output logic                soft_full_out, hard_full_out, overflow_out,
  output logic                spec_empty_out, comm_empty_out
);
  import stu_pkg::*;
  localparam int IW = $clog2(DEPTH);
  localparam int AW = IW + 3;
  localparam int QN = 8;                        // palavras drenadas aguardando ack

  typedef enum logic [1:0] { E_FREE, E_SPEC, E_COMM } est_t;
  est_t        st   [DEPTH];
  line_t       tag  [DEPTH];
  logic [63:0] strb [DEPTH];

  function automatic logic [DEPTH-1:0] first(input logic [DEPTH-1:0] v);
    return v & (~v + 1'b1);
  endfunction
  function automatic logic [IW-1:0] enc(input logic [DEPTH-1:0] v);
    enc = '0;
    for (int e = 0; e < DEPTH; e++) enc = enc | (IW'(e) & {IW{v[e]}});
  endfunction

  logic [DEPTH-1:0] v_free, v_spec, v_comm, w_oh, w_sel;
  logic             w_hit;
  logic [IW:0]      n_spec;
  always_comb begin
    n_spec = '0; h_st_hold_out = 1'b0;
    for (int e = 0; e < DEPTH; e++) begin
      v_free[e] = st[e] == E_FREE; v_spec[e] = st[e] == E_SPEC; v_comm[e] = st[e] == E_COMM;
      w_oh[e]   = v_spec[e] && tag[e] == st_line_in;
      if (v_comm[e] && tag[e] == h_st_line_in) h_st_hold_out = 1'b1;
      n_spec = n_spec + (IW+1)'(v_spec[e]);
    end
    w_hit = |w_oh;
    w_sel = w_hit ? w_oh : first(v_free);
  end
  assign spec_empty_out = (v_spec == '0);
  assign comm_empty_out = (v_comm == '0);

  // ---------------- escrita ----------------
  logic w_fit, w_go, over;
  assign w_fit        = w_hit || (v_free != '0);
  assign over         = st_valid_in && !w_fit && (v_comm == '0);
  assign st_ready_out = w_fit || (over && discard_in);
  assign w_go         = st_valid_in && w_fit;

  always_ff @(posedge clk or posedge rst)
    if (rst) begin soft_full_out <= 1'b0; hard_full_out <= 1'b0; overflow_out <= 1'b0; end
    else begin
      soft_full_out <= n_spec >= (IW+1)'(SOFT);
      hard_full_out <= n_spec >= (IW+1)'(HARD);
      overflow_out  <= over;
    end

  // ---------------- consulta dos loads ----------------
  logic [1:0][7:0]    s_b, c_b;            // bytes pedidos que estão em SPEC / COMM
  logic [1:0][IW-1:0] s_i, c_i;
  logic [1:0]         want, mix, win;
  always_comb begin
    for (int c = 0; c < 2; c++) begin
      s_b[c] = '0; c_b[c] = '0; s_i[c] = '0; c_i[c] = '0;
      for (int e = 0; e < DEPTH; e++) if (tag[e] == ld_line_in[c]) begin
        if (v_spec[e] && c == WORKER) begin s_b[c] |= strb[e][{ld_dw_in[c], 3'b0} +: 8]; s_i[c] |= IW'(e); end
        if (v_comm[e])                begin c_b[c] |= strb[e][{ld_dw_in[c], 3'b0} +: 8]; c_i[c] |= IW'(e); end
      end
      s_b[c]  = s_b[c] & ld_strb_in[c];
      c_b[c]  = c_b[c] & ld_strb_in[c] & ~s_b[c];
      want[c] = ld_valid_in[c] && (s_b[c] != '0 || c_b[c] != '0);
      mix[c]  = (s_b[c] != '0) && (c_b[c] != '0);
    end
    win[WORKER] = want[WORKER] && !mix[WORKER];
    win[MASTER] = want[MASTER] && !win[WORKER];
  end
  always_ff @(posedge clk or posedge rst)
    if (rst) begin ld_mask_out <= '0; ld_redo_out <= '0; ld_own_out <= '0; end
    else begin
      ld_own_out <= win[WORKER] ? s_b[WORKER] : 8'd0;
      for (int c = 0; c < 2; c++) begin
        ld_mask_out[c] <= win[c] ? (s_b[c] | c_b[c]) : 8'd0;
        ld_redo_out[c] <= want[c] && !win[c];
      end
    end

  // ---------------- drenagem ----------------
  // Ordem crescente de (entrada, palavra). e_sent/c_sent marcam o que já saiu; o ack
  // vem na mesma ordem e libera a palavra (fila q). Um redo zera as marcas.
  logic [DEPTH-1:0] e_sent, e_oh, shared;       // shared: linha disputada, quem drena é o head
  logic [IW-1:0]    e_i;
  logic [7:0]       c_sent, c_has, c_rem, c_nxt;
  logic [2:0]       c_dw;
  logic             dr_pick, rd_free, s1_v, s1_fresh, out_free;
  logic [IW-1:0]    s1_e;
  logic [2:0]       s1_dw;
  logic [7:0]       s1_b;
  line_t            s1_line;
  logic [63:0]      s1_hold, ram_q;
  logic [AW-1:0]    q [QN];
  logic [$clog2(QN)-1:0] q_h, q_t;
  logic [$clog2(QN):0]   q_n;
  always_comb begin
    e_oh = first(v_comm & ~e_sent & (dr_head_out ? shared : ~shared) & {DEPTH{dr_head_out || (v_comm & shared) == '0}});
    e_i  = enc(e_oh);
    for (int d = 0; d < 8; d++) c_has[d] = |strb[e_i][d*8 +: 8];
    c_rem = c_has & ~c_sent;
    c_nxt = c_rem & (~c_rem + 1'b1);
    c_dw  = '0;
    for (int d = 0; d < 8; d++) c_dw |= 3'(d) & {3{c_nxt[d]}};
    rd_free  = (win == '0);
    out_free = !s1_v || (dr_valid_out && !dr_own_out && dr_ready_in);
    dr_pick  = (e_oh != '0) && (c_rem != '0) && rd_free && out_free && !dr_redo_in &&
               (q_n + ($clog2(QN)+1)'(s1_v) < ($clog2(QN)+1)'(QN));
  end

  // Quem drena cada linha? A que o head escreveu nesta época, ou que o worker já tinha escrito na
  // anterior (pilha, contadores, a linha de saída na fronteira), é disputada: vai para a L1D do
  // head, que a usa a seguir, e o worker nem pede a posse. Linha nova (vetor) fica com o worker.
  // Época que escreve poucas linhas também: o próximo chunk do head continua nelas.
  // Primeiro saem todas as do head; a troca espera a última confirmação.
  logic [63:0]      w_now, w_last, h_now;    // linhas escritas pelo worker nesta época e na última, e pelo head; 6 bits de hash
  logic             w_new, w_share;
  logic [2:0]       n_now, n_last;           // linhas por época (satura)
  function automatic logic [5:0] hx(input line_t l); return l[5:0] ^ l[11:6]; endfunction
  assign w_new   = w_go && !w_hit;
  assign w_share = (HDR == 1) || (HDR == 2 && (n_last <= 3'(FEW) || w_last[hx(st_line_in)] || h_now[hx(st_line_in)]));
  always_ff @(posedge clk or posedge rst)
    if (rst) begin w_now <= '0; w_last <= '0; h_now <= '0; shared <= '0; dr_head_out <= 1'b0; n_now <= '0; n_last <= '0; end
    else begin
      if (commit_in) begin w_last <= w_now; n_last <= n_now; end
      if (commit_in || squash_in) begin w_now <= '0; n_now <= '0; h_now <= '0; end
      else begin
        if (w_new)     begin w_now[hx(st_line_in)] <= 1'b1; n_now <= n_now + 3'(!(&n_now)); end
        if (h_st_v_in) h_now[hx(h_st_done_in)] <= 1'b1;
      end
      for (int e = 0; e < DEPTH; e++)
        if (w_new && w_sel[e]) shared[e] <= w_share;
      if (q_n == '0 && !s1_v && !dr_pick) dr_head_out <= (v_comm & shared) != '0;
    end

  // pedido antecipado de posse da linha
  logic  own_v;
  line_t own_line;
  assign dr_valid_out = s1_v || own_v;
  assign dr_own_out   = !s1_v;
  assign dr_line_out  = s1_v ? s1_line : own_line;
  assign dr_dw_out    = s1_v ? s1_dw : 3'd0;
  assign dr_strb_out  = s1_b;
  assign dr_data_out  = s1_fresh ? ram_q : s1_hold;

  logic drop, last_dw;
  logic [IW-1:0] a_e;
  logic [2:0]    a_dw;
  assign {a_e, a_dw} = q[q_h];
  assign drop = dr_ack_in;
  always_comb begin
    last_dw = 1'b1;
    for (int d = 0; d < 8; d++) if (3'(d) != a_dw && strb[a_e][d*8 +: 8] != '0) last_dw = 1'b0;
  end

  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      e_sent <= '0; c_sent <= '0; s1_v <= 1'b0; s1_fresh <= 1'b0; s1_e <= '0; s1_dw <= '0; s1_b <= '0; s1_line <= '0;
      s1_hold <= '0; q_h <= '0; q_t <= '0; q_n <= '0; own_v <= 1'b0; own_line <= '0;
      for (int i = 0; i < QN; i++) q[i] <= '0;
    end else begin
      if (s1_fresh) s1_hold <= ram_q;
      s1_fresh <= dr_pick;
      if (dr_pick) begin
        s1_v <= 1'b1; s1_e <= e_i; s1_dw <= c_dw; s1_line <= tag[e_i]; s1_b <= strb[e_i][{c_dw, 3'b0} +: 8];
        if (c_rem == c_nxt) begin e_sent[e_i] <= 1'b1; c_sent <= '0; end
        else c_sent <= c_sent | c_nxt;
      end else if (s1_v && dr_ready_in) s1_v <= 1'b0;
      if (s1_v && dr_ready_in) begin q[q_t] <= {s1_e, s1_dw}; q_t <= q_t + 1'b1; end
      if (drop) begin
        q_h <= q_h + 1'b1;
        if (last_dw) e_sent[a_e] <= 1'b0;
      end
      q_n <= q_n + ($clog2(QN)+1)'(s1_v && dr_ready_in) - ($clog2(QN)+1)'(drop);
      if (dr_redo_in) begin
        q_h <= '0; q_t <= '0; q_n <= '0; e_sent <= '0; c_sent <= '0; s1_v <= 1'b0; s1_fresh <= 1'b0;
      end
      if (own_v && !s1_v && dr_ready_in) own_v <= 1'b0;
      if (OWN && w_new && !w_share) begin own_v <= 1'b1; own_line <= st_line_in; end
    end
  end

  // ---------------- estado das entradas ----------------
  for (genvar e = 0; e < DEPTH; e++) begin : g_ent
    logic we, ack;
    assign we  = w_go && w_sel[e];
    assign ack = drop && a_e == IW'(e);
    always_ff @(posedge clk or posedge rst)
      if (rst) st[e] <= E_FREE;
      else if (squash_in && st[e] == E_SPEC) st[e] <= E_FREE;
      else if (commit_in && st[e] == E_SPEC) st[e] <= E_COMM;
      else if (we && !w_hit)                 st[e] <= E_SPEC;
      else if (ack && last_dw)               st[e] <= E_FREE;
    always_ff @(posedge clk) if (we && !w_hit) tag[e] <= st_line_in;
    for (genvar d = 0; d < 8; d++) begin : g_dw
      always_ff @(posedge clk)
        if (we)                         strb[e][d*8 +: 8] <= (w_hit ? strb[e][d*8 +: 8] : 8'd0) | (st_strb_in & {8{st_dw_in == 3'(d)}});
        else if (ack && a_dw == 3'(d))  strb[e][d*8 +: 8] <= '0;
    end
  end

  // ---------------- dados ----------------
  logic [AW-1:0] ra;
  always_comb begin
    if      (win[WORKER]) ra = {(s_b[WORKER] != '0) ? s_i[WORKER] : c_i[WORKER], ld_dw_in[WORKER]};
    else if (win[MASTER]) ra = {c_i[MASTER], ld_dw_in[MASTER]};
    else                  ra = {e_i, c_dw};
  end
  stu_sram_1r1w #(.AW(AW)) u_data (
    .clk, .we(w_go), .wa({enc(w_sel), st_dw_in}), .wm(st_strb_in), .wd(st_data_in),
    .re(win != '0 || dr_pick), .ra, .rd(ram_q)
  );
  assign ld_data_out = ram_q;

`ifndef SYNTHESIS
  always_ff @(posedge clk) if (!rst) begin
    if (w_go && (commit_in || squash_in)) $fatal(1, "STU: store do worker no ciclo do veredito");
    if (dr_ack_in && q_n == '0)           $fatal(1, "STU: ack de drenagem sem pedido");
    if (commit_in && v_comm != '0)        $fatal(1, "STU: commit com escritas da época anterior pendentes");
  end
`endif
endmodule

/// SRAM de 1 leitura e 1 escrita, 64 bits, máscara de bytes, leitura registrada.
module stu_sram_1r1w #(parameter int AW = 8)(
  input  wire           clk, we, re,
  input  wire  [AW-1:0] wa, ra,
  input  wire  [7:0]    wm,
  input  wire  [63:0]   wd,
  output logic [63:0]   rd
);
  logic [63:0] mem [1 << AW];
  always_ff @(posedge clk) begin
    if (we) for (int b = 0; b < 8; b++) if (wm[b]) mem[wa][b*8 +: 8] <= wd[b*8 +: 8];
    if (re) rd <= mem[ra];
  end
endmodule
