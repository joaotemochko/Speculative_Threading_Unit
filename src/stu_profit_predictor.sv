`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_profit_predictor
 * @brief "Vai compensar?" — um placar saturado por laço acumula ganho e perda.
 *
 * Entrada (com tag, indexada pelo PC do início do laço): placar 0..7, maior K que
 * coube no laço e se o lucro já foi medido. Placar >= PROBE aceita. Laço novo
 * começa em PROBE (sondagem); rejeitados sobem 1 ponto a cada volta do
 * envelhecimento e acabam sondados de novo.
 *
 * Lucro medido: a cada EVAL/REEVAL épocas o laço roda CAL_LEN instruções num
 * núcleo só, e compara-se ciclos/instrução. Os ciclos das épocas incluem fork,
 * junção e squashes, isto é, C_fork, C_commit e C_squash reais.
 */
module stu_profit_predictor #(
  parameter int DEPTH         = 64,
  parameter int TARGET_LEN    = 1024,
  parameter int MIN_LEN       = 128,
  parameter int EVAL_EPOCHS   = 4,
  parameter int REEVAL_EPOCHS = 32,
  parameter int CAL_LEN       = 128,
  parameter int AGE_BITS      = 10
)(
  input  wire                      clk,
  input  wire                      rst,

  input  stu_pkg::addr_t [stu_pkg::TW-1:0] query_in,          // laços vistos pelo detector
  output logic [stu_pkg::TW-1:0]   accept_out,

  input  stu_pkg::addr_t           head_in,           // candidato
  input  wire  [15:0]              body_len_in, iters_in,
  input  wire                      trained_in, cand_v_in,
  output logic                     ok_out,            // placar aceita e chunk compensa
  output logic                     judge_out,         // precisa de amostra serial antes de seguir
  output logic [stu_pkg::KW-1:0]   k_log_out,
  output logic [25:0]              chunk_out,

  input  wire                      new_loop_in,
  input  wire                      exit_in, had_commit_in,
  input  wire                      reject_in,         // L0 ou opaco
  input  wire                      commit_in, squash_in,
  input  stu_pkg::squash_cause_t   cause_in,
  input  wire                      timeout_in, sync_body_in,
  input  wire                      epoch_cyc_in, serial_cyc_in,
  input  wire  [stu_pkg::TW-1:0]   h_ret_in,
  input  wire  [23:0]              h_count_in,
  input  wire  [15:0]              s_count_in,
  input  wire                      s_early_in,        // especulativo encheu antes do head chegar
  output logic                     unprofitable_out
);
  import stu_pkg::*;
  localparam int HW = $clog2(DEPTH);
  localparam int KMAX = 10;
  localparam logic [2:0] PROBE = 3'd4;

  typedef struct packed { logic v; logic [11:0] tag; logic [2:0] score; logic [KW-1:0] kcap; logic paid; } ent_t;
  ent_t tab [DEPTH];
  function automatic logic [HW-1:0] idx(input addr_t a); return a[HW:1]; endfunction
  function automatic logic [11:0]   tg(input addr_t a);  return a[HW+1 +: 12]; endfunction
  function automatic ent_t look(input ent_t e, input addr_t a);
    return (e.v && e.tag == tg(a)) ? e : '{v: 1'b1, tag: tg(a), score: PROBE, kcap: KW'(KMAX), paid: 1'b0};
  endfunction
  function automatic logic [2:0] up(input logic [2:0] s, input logic [2:0] n);
    return (s > 3'd7 - n) ? 3'd7 : s + n;
  endfunction
  function automatic logic [2:0] dn(input logic [2:0] s, input logic [2:0] n);
    return (s < n) ? 3'd0 : s - n;
  endfunction

  ent_t c;
  assign c = look(tab[idx(head_in)], head_in);
  always_comb begin
    for (int s = 0; s < TW; s++) begin
      ent_t e;
      e = look(tab[idx(query_in[s])], query_in[s]);
      accept_out[s] = (e.score >= PROBE);
    end
    // K: menor potência de 2 que atinge TARGET_LEN, limitada ao que cabe no laço
    k_log_out = KW'(KMAX);
    for (int k = KMAX; k >= 0; k--) if ((26'(body_len_in) << k) >= 26'(TARGET_LEN)) k_log_out = KW'(k);
    if (k_log_out > c.kcap) k_log_out = c.kcap;
    chunk_out = 26'(body_len_in) << k_log_out;
  end
  assign ok_out = (c.score >= PROBE) && (chunk_out >= 26'(MIN_LEN));

  // --- lucro medido ---
  logic [15:0] ser_c, ser_i;
  logic [19:0] par_c, par_i;
  logic [5:0]  n_ep;
  logic        ev_q;
  logic [19:0] hn_q, sn_q;
  logic        decide, loses;
  assign judge_out = (n_ep >= (c.paid ? 6'(REEVAL_EPOCHS) : 6'(EVAL_EPOCHS)));
  assign decide    = judge_out && cand_v_in && serial_cyc_in && (ser_i >= 16'(CAL_LEN));
  assign loses     = (36'(par_c) * 36'(ser_i)) >= (36'(ser_c) * 36'(par_i));
  assign unprofitable_out = decide && loses;

  logic [HW+AGE_BITS-1:0] age;
  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      for (int i = 0; i < DEPTH; i++) tab[i] <= '0;
      ser_c <= '0; ser_i <= '0; par_c <= '0; par_i <= '0; n_ep <= '0; age <= '0;
      ev_q <= 1'b0; hn_q <= '0; sn_q <= '0;
    end else begin
      ent_t e; logic w;
      age <= age + 1'b1;
      if (&age[AGE_BITS-1:0]) begin
        e = tab[age[AGE_BITS +: HW]];
        if (e.v && e.score < PROBE) begin
          e.score = e.score + 1'b1;
          if (e.score == PROBE) begin e.kcap = KW'(KMAX); e.paid = 1'b0; end
          tab[age[AGE_BITS +: HW]] <= e;
        end
      end

      if (epoch_cyc_in) par_c <= par_c + 1'b1;
      if (serial_cyc_in && judge_out && cand_v_in && !ser_c[15]) begin
        ser_c <= ser_c + 1'b1;
        ser_i <= ser_i + 16'(popc(h_ret_in));
      end

      e = c; w = 1'b0;
      if (exit_in && !had_commit_in) begin
        // saiu sem nenhum commit: guarda o maior K que caberia nesta contagem
        e.kcap = '0;
        for (int k = 0; k < KMAX; k++) if ((iters_in >> (k + 1)) != '0) e.kcap = KW'(k);
        if (!trained_in || iters_in < 16'd2 || (26'(body_len_in) << e.kcap) < 26'(MIN_LEN)) e.score = 3'd2;
        w = 1'b1;
      end
      if (reject_in) begin e.score = 3'd0; w = 1'b1; end
      if (decide) begin
        if (loses) e.score = 3'd1;
        else begin e.score = up(e.score, 3'd2); e.paid = 1'b1; end
        w = 1'b1;
        par_c <= '0; par_i <= '0; n_ep <= '0; ser_c <= '0; ser_i <= '0;
      end
      if (commit_in) begin
        e.score = (s_count_in >= 16'(MIN_LEN / 2)) ? up(e.score, 3'd1) : dn(e.score, 3'd1);
        if (s_early_in && 24'(s_count_in) < (h_count_in >> 1) && k_log_out != '0 && (chunk_out >> 1) >= 26'(MIN_LEN))
          e.kcap = k_log_out - 1'b1;
        w = 1'b1;
      end
      if (squash_in) begin
        case (cause_in)
          SQ_MEM, SQ_REG, SQ_EXC: begin e.score = dn(e.score, 3'd2); w = 1'b1; end
          // fora do corpo: o laço acabou por um desvio do meio e a sincronização veio depois
          SQ_SYNC:                begin e.score = sync_body_in ? 3'd0 : dn(e.score, 3'd1); w = 1'b1; end
          SQ_EXIT: if (timeout_in) begin e.score = dn(e.score, 3'd2); w = 1'b1; end
          default: ;                        // interrupção e warm não dizem nada sobre o laço
        endcase
      end
      // contagem do lucro um ciclo depois do evento
      ev_q <= (commit_in || squash_in) && !new_loop_in;
      hn_q <= 20'(h_count_in);
      sn_q <= commit_in ? 20'(s_count_in) : 20'd0;
      if (ev_q) begin
        par_i <= par_i + hn_q + sn_q;
        if (!(&n_ep)) n_ep <= n_ep + 1'b1;
      end
      if (w) tab[idx(head_in)] <= e;
      if (new_loop_in) begin par_c <= '0; par_i <= '0; n_ep <= '0; ser_c <= '0; ser_i <= '0; end
    end
  end

endmodule
