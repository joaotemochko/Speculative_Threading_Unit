`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_loop_detector
 * @brief Encontra laços e fronteiras de iteração a partir de desvios efetivados.
 *
 * O candidato é o laço do último desvio para trás aceito pelo preditor: laços
 * internos rejeitados são ignorados, o que dá vez ao laço externo.
 */
module stu_loop_detector #(
  parameter int TRAIN_ITERS = 2      // iterações completas antes de confiar nas classes
)(
  input  wire                        clk,
  input  wire                        rst,
  input  stu_pkg::commit_tap_t [stu_pkg::TW-1:0] h_tap_in,
  input  wire  [stu_pkg::TW-1:0]     unsafe_in,
  input  wire  [stu_pkg::TW-1:0]     accept_in,       // preditor aceita o laço em npc do slot
  input  wire                        tracking_in,     // pode trocar de candidato
  input  wire                        drop_in,         // abandona o candidato
  input  wire                        resume_in,       // head retomou no meio da iteração
  input  wire                        h_refill_in,

  output logic                       cand_v_out, trained_out, partial_out,
  output stu_pkg::addr_t             head_out, bpc_out,
  output logic [15:0]                body_len_out, iters_out,
  output logic                       unsafe_out,      // corpo contém instrução insegura
  output logic                       missy_out,       // erra muito na cache
  output logic                       exit_out,        // head saiu do laço (pulso)
  output logic                       new_loop_out,    // candidato mudou (pulso)

  // para a LCT, por slot
  output logic [stu_pkg::TW-1:0]     iter_end_out,    // fronteira depois deste slot
  output logic [stu_pkg::TW-1:0]     learn_out,       // slot pertence a uma iteração observável
  output logic                       iter_good_out,   // a iteração que fechou foi observada inteira
  output logic                       iter_first_out,  // e é a primeira desta entrada no laço
  output logic                       iter_second_out
);
  import stu_pkg::*;
  logic        cand_v, partial, unsafe_run;
  addr_t       cand_t, cand_b;
  logic [15:0] len, iters;
  logic [2:0]  seen;
  logic [15:0] miss_i, miss_n;
  logic [3:0]  n_ret;
  always_comb begin
    n_ret = '0;
    for (int s = 0; s < TW; s++) n_ret = n_ret + 4'(h_tap_in[s].valid);
  end

  logic [TW-1:0] edge_b, is_edge, is_new, is_exit;
  always_comb begin
    logic v, p;
    v = cand_v; p = partial;
    for (int s = 0; s < TW; s++) begin
      edge_b[s]    = h_tap_in[s].valid && h_tap_in[s].loop_cf && (h_tap_in[s].npc <= h_tap_in[s].pc);
      is_edge[s]   = edge_b[s] && v && (h_tap_in[s].npc == cand_t);
      is_new[s]    = edge_b[s] && !is_edge[s] && tracking_in && accept_in[s];
      is_exit[s]   = h_tap_in[s].valid && v && (h_tap_in[s].pc == cand_b) && (h_tap_in[s].npc != cand_t);
      learn_out[s] = h_tap_in[s].valid && v && !p;
      if (is_edge[s] || is_new[s]) p = 1'b0;
      if (is_new[s])       v = 1'b1;
      else if (is_exit[s]) v = 1'b0;
    end
  end

  assign iter_end_out   = is_edge | is_new;
  assign iter_good_out  = (|is_edge) && !partial;
  assign iter_first_out = (iters <= 16'd1);
  assign iter_second_out = (iters == 16'd2);
  assign exit_out       = |is_exit;
  always_comb begin
    new_loop_out = 1'b0;
    for (int s = 0; s < TW; s++) if (is_new[s] && h_tap_in[s].npc != cand_t) new_loop_out = 1'b1;
  end
  assign cand_v_out     = cand_v;
  assign trained_out    = (seen >= 3'(TRAIN_ITERS));
  assign partial_out    = partial;
  assign head_out       = cand_t;
  assign bpc_out        = cand_b;
  assign iters_out      = iters;
  assign missy_out      = (miss_n >= 16'd2) && ({miss_n, 6'b0} >= {6'b0, miss_i});  // >= 1 a cada 64 instr.

  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      cand_v <= 1'b0; partial <= 1'b0; cand_t <= '0; cand_b <= '0; len <= '0; iters <= '0; seen <= '0;
      body_len_out <= '0; unsafe_out <= 1'b0; unsafe_run <= 1'b0; miss_i <= '0; miss_n <= '0;
    end else begin
      logic [15:0] l; logic u;
      l = len; u = unsafe_run;
      for (int s = 0; s < TW; s++) if (h_tap_in[s].valid) begin
        if (!(&l[15:4])) l = l + 1'b1;
        u = u | unsafe_in[s];
        if (is_edge[s]) begin
          if (!partial) begin
            body_len_out <= l; unsafe_out <= u;
            if (!(&seen)) seen <= seen + 1'b1;
          end
          partial <= 1'b0; cand_b <= h_tap_in[s].pc;
          if (!(&iters)) iters <= iters + 1'b1;
          l = '0; u = 1'b0;
        end else if (is_new[s]) begin
          cand_v <= 1'b1; cand_t <= h_tap_in[s].npc; cand_b <= h_tap_in[s].pc;
          partial <= 1'b0; iters <= 16'd1;
          if (h_tap_in[s].npc != cand_t) begin       // reentrada no mesmo laço reaproveita tudo
            seen <= '0; miss_i <= '0; miss_n <= '0;
          end
          l = '0; u = 1'b0;
        end else if (is_exit[s]) cand_v <= 1'b0;
      end
      len <= l; unsafe_run <= u;
      if (cand_v && !(&miss_i[15:2])) begin
        miss_i <= miss_i + 16'(n_ret);
        miss_n <= miss_n + 16'(h_refill_in);
      end
      if (resume_in) partial <= 1'b1;
      if (drop_in)   cand_v  <= 1'b0;
    end
  end

endmodule
