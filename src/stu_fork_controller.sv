`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_fork_controller
 * @brief Conduz a época: decide o modo, faz o fork, a junção e o commit/squash.
 *
 *  MON    L0: um núcleo; observa.          ARM    pede ao head para parar no início da iteração.
 *  SYNC   espera os dois núcleos quietos.  COPY   envia os registradores de entrada.
 *  RUN    head roda K iterações; o especulativo, as seguintes.
 *  JOIN   head chegou à fronteira; espera seus stores ficarem visíveis.
 *  VERIFY compara os strides.              WAITS  espera o especulativo parar numa fronteira.
 *  MERGE  compõe os registradores e, se der, já faz o próximo fork.
 *  SQUASH descarta; o head segue de onde está.
 *
 * Pré-rolagem (laço com registrador opaco que se refaz em W iterações): o especulativo
 * parte W iterações antes, roda-as como rascunho (P_ROLL), a STU guarda os registradores
 * com que ele vai começar e descarta as escritas (P_SNAP), e só aí a parte dele conta.
 */
module stu_fork_controller (
  input  wire                      clk,
  input  wire                      rst,
  input  wire                      enable_in, warm_en_in,

  // laço
  input  wire                      cand_v_in, trained_in, partial_in, unsafe_in, missy_in, opaque_in,
  input  stu_pkg::addr_t           head_in,
  input  wire                      pre_ok_in, pre_no_in,
  input  wire  [1:0]               pre_w_in,
  input  wire  [stu_pkg::NW-1:0]   k_next_in,         // K do próximo fork
  input  wire                      ok_in, judge_in,
  input  wire  [stu_pkg::NW-1:0]   k_in, h_ep_in,     // iterações do head: pedidas / já feitas
  input  wire                      h_half_in,         // head passou da metade da iteração
  input  wire                      s_left_in,         // o especulativo saiu do laço: para onde estiver
  input  wire                      s_near_in,         // falta pouco para a fronteira do especulativo
  input  wire  [25:0]              chunk_in,
  input  wire  [stu_pkg::LGW-1:0]  lag_in,            // distância a manter atrás do head (repasse de RAW)
  output logic                     arming_out,
  output logic                     tracking_out, resume_out, drop_out,
  output logic                     reject_l0_out, reject_opaque_out,

  // núcleos
  input  wire                      ctx_ok_in,
  input  wire                      h_frozen_in, h_quiet_in, h_irq_in,
  input  stu_pkg::addr_t           h_pc_in,
  input  wire  [stu_pkg::TW-1:0]   h_ret_in, s_ret_in,
  input  wire                      s_frozen_in, s_quiet_in, s_spec_in, s_idle_in, s_wake_in,
  input  stu_pkg::addr_t           s_pc_in,

  // recursos e veredito
  input  wire                      soft_full_in, hard_full_in,
  input  wire                      spec_empty_in, comm_empty_in, stale_in,
  input  wire                      fail_in,
  input  stu_pkg::squash_cause_t   cause_in,
  input  wire                      ctx_busy_in, verify_ok_in,
  output logic                     stride_bad_out, timeout_out,

  output logic                     verify_start_out, copy_start_out, copy_join_out, copy_fork_out, snap_start_out,
  output logic                     pre_out, rolling_out,        // época com pré-rolagem / ainda nela
  output logic [1:0]               pre_w_out,
  output logic                     s_start_out,                 // o especulativo começa de verdade (pulso)
  output logic                     epoch_start_out, epoch_active_out, warm_out, joining_out,
  output logic                     commit_out, squash_out,      // squash_out: decisão (pulso)
  output stu_pkg::squash_cause_t   cause_out,
  output logic                     flush_out,                   // descarta o buffer (pulso)
  output logic                     discard_out,                 // squash em curso: escritas do worker não valem mais
  output logic [23:0]              h_count_out,
  output logic [15:0]              s_count_out,
  output logic                     s_early_out,
  output logic                     epoch_cyc_out, serial_cyc_out,
  output logic                     cyc_fork_out, cyc_commit_out, cyc_par_out,

  output logic                     h_stop_out, h_go_out,
  output stu_pkg::addr_t           h_go_pc_out,
  output logic [15:0]              h_cnt_out,
  output logic [15:0]              s_cnt_out,
  output logic                     s_hold_out,
  output logic                     s_stop_out, s_halt_out, s_grab_out, s_drop_out, s_go_out
);
  import stu_pkg::*;

  typedef enum logic [3:0] {
    S_MON, S_ARM, S_SYNC, S_COPY, S_RUN, S_JOIN, S_VERIFY, S_WAITS, S_MERGE, S_SQUASH
  } state_t;
  state_t state;
  typedef enum logic [1:0] { P_NONE, P_ROLL, P_SNAP } pre_t;
  pre_t        pst;
  logic        pre, need_pre, pre_bad;
  logic [1:0]  pre_w;

  logic        warm, chain_q, final_v, s_early;
  logic [1:0]  h_set, s_set;
  logic [8:0]  swait;
  logic [23:0] h_count, limit;
  logic [15:0] s_count;
  logic        h_calm, s_calm, base_ok, elig, chain, go, merge_done, warm_end, sync_abort;

  // quieto e com os taps já processados
  assign h_calm = h_frozen_in && (h_set == 2'd3);
  assign s_calm = s_frozen_in && (s_set == 2'd3);

  // =====================================================================
  // Escolha do modo
  // =====================================================================
  stu_mode_t mode;
  always_comb begin
    mode = MODE_L0_BYPASS;
    if (enable_in && cand_v_in && trained_in && !unsafe_in && ok_in && !judge_in) begin
      if (!opaque_in || (pre_ok_in && k_next_in > NW'(pre_w_in))) mode = MODE_L2_SPECULATE;
      else if (warm_en_in && missy_in) mode = MODE_L1_WARM;
    end
  end
  assign need_pre = opaque_in && (mode == MODE_L2_SPECULATE);
  assign base_ok = ctx_ok_in && !s_wake_in && !h_irq_in;
  assign elig    = (mode != MODE_L0_BYPASS) && base_ok && spec_empty_in &&
                   (s_spec_in ? s_frozen_in : s_idle_in);
  assign chain   = (mode == MODE_L2_SPECULATE) && base_ok && (s_pc_in == head_in);

  assign reject_l0_out     = (state == S_MON) && enable_in && cand_v_in && trained_in && unsafe_in;
  assign reject_opaque_out = (state == S_MON) && enable_in && cand_v_in && trained_in && !unsafe_in && opaque_in && pre_no_in &&
                             !(warm_en_in && missy_in);

  // =====================================================================
  assign arming_out       = (state == S_ARM);
  assign tracking_out     = (state == S_MON) || (state == S_ARM);
  assign serial_cyc_out   = tracking_out && !h_frozen_in;
  assign epoch_active_out = (state == S_RUN) || (state == S_JOIN) || (state == S_VERIFY) || (state == S_WAITS);
  assign epoch_cyc_out    = epoch_active_out || (state == S_SYNC) || (state == S_COPY) || (state == S_MERGE);
  assign joining_out      = (state == S_JOIN) || (state == S_VERIFY) || (state == S_WAITS) || (state == S_MERGE);
  assign cyc_fork_out     = (state == S_SYNC) || (state == S_COPY);
  assign cyc_commit_out   = joining_out;
  assign cyc_par_out      = (state == S_RUN) && !s_frozen_in && (pst == P_NONE);
  assign warm_out         = warm;
  assign discard_out      = (state == S_SQUASH);
  assign h_count_out      = h_count;
  assign s_count_out      = s_count;
  assign s_early_out      = s_early;
  assign timeout_out      = (h_count > limit);
  // o rascunho saiu do laço, ou demora com o head já esperando
  assign pre_bad          = (pst == P_ROLL) && ((s_calm && s_pc_in != head_in) || swait[8]);
  assign stride_bad_out   = ((state == S_VERIFY) && !ctx_busy_in && !verify_ok_in) || pre_bad;
  assign pre_out          = pre;
  assign pre_w_out        = pre_w;
  assign rolling_out      = (pst != P_NONE);
  // tem que barrar também o início da cópia: uma passada sem o núcleo especulativo
  // marcaria como enviados registradores que nunca chegaram
  assign sync_abort       = !cand_v_in || h_pc_in != head_in || s_wake_in || mode == MODE_L0_BYPASS;
  assign merge_done       = (state == S_MERGE) && !ctx_busy_in && !stale_in;
  assign warm_end         = (state == S_JOIN) && warm;
  assign squash_out       = epoch_active_out && (fail_in || warm_end);
  assign cause_out        = fail_in ? cause_in : SQ_WARM;
  assign resume_out       = merge_done && !chain_q && (s_pc_in != head_in);
  assign drop_out         = reject_l0_out || reject_opaque_out ||
                            (squash_out && (cause_out == SQ_SYNC || timeout_out));

  always_comb begin
    h_stop_out = 1'b0; h_go_out = 1'b0; h_go_pc_out = h_pc_in; h_cnt_out = '0;
    s_stop_out = 1'b0; s_halt_out = 1'b0; s_grab_out = 1'b0; s_drop_out = 1'b0; s_go_out = 1'b0;
    verify_start_out = 1'b0; copy_start_out = 1'b0; copy_join_out = 1'b0; copy_fork_out = 1'b0;
    snap_start_out = 1'b0; s_start_out = 1'b0; s_cnt_out = '0;
    commit_out = 1'b0; flush_out = 1'b0; go = 1'b0;
    case (state)
      S_MON: begin
        h_go_out   = h_frozen_in;                       // parada que chegou tarde demais
        s_grab_out = elig && !s_spec_in && !h_frozen_in;
        // só devolve com as escritas aceitas já visíveis a todos: o hart do worker não
        // pode observar um store do head antes dos outros harts
        s_drop_out = s_spec_in && s_frozen_in && s_wake_in && spec_empty_in && comm_empty_in;
      end
      S_ARM:  h_stop_out = 1'b1;
      S_SYNC: if (h_calm && s_calm && !sync_abort) begin copy_start_out = 1'b1; copy_fork_out = 1'b1; end
      S_COPY: go = !ctx_busy_in;
      S_RUN: begin
        h_stop_out = !squash_out;
        // cheio, ou head da metade para o fim da última iteração (outra não daria tempo):
        // fecha o chunk na próxima fronteira
        s_stop_out = soft_full_in || (h_ep_in + 1'b1 >= k_in && h_half_in);
        s_halt_out = s_left_in || hard_full_in;
        if (pst == P_ROLL) begin
          s_stop_out = 1'b1;
          if (s_calm && !squash_out) begin snap_start_out = 1'b1; flush_out = 1'b1; end
        end
        if (pst == P_SNAP) begin
          s_stop_out  = 1'b0; s_halt_out = 1'b0;
          s_start_out = !ctx_busy_in && !squash_out;
          s_go_out    = s_start_out;
        end
      end
      S_JOIN: begin
        s_stop_out = 1'b1; s_halt_out = s_left_in || hard_full_in;
        verify_start_out = h_calm && comm_empty_in && !squash_out;
      end
      S_VERIFY: begin
        s_stop_out = 1'b1; s_halt_out = s_left_in || hard_full_in;
        if (!ctx_busy_in && final_v && !squash_out) begin
          commit_out = 1'b1; copy_start_out = 1'b1; copy_join_out = 1'b1; copy_fork_out = chain;
        end
      end
      S_WAITS: begin
        // o head está parado: se a fronteira está longe, aceita o que já foi feito e ele termina a iteração
        s_stop_out = 1'b1; s_halt_out = s_left_in || hard_full_in || h_irq_in || !s_near_in || swait[8];
        verify_start_out = s_calm && !squash_out;
      end
      S_MERGE: if (merge_done) begin
        h_go_out = 1'b1; h_go_pc_out = s_pc_in; go = chain_q;
      end
      S_SQUASH: begin
        h_go_out = h_frozen_in; s_halt_out = 1'b1; flush_out = s_calm && !ctx_busy_in;
      end
      default: ;
    endcase
    if (go) begin
      h_go_out  = 1'b1;
      h_cnt_out = 16'(k_in) - 16'd1;
      s_go_out  = 1'b1;
      s_cnt_out = pre ? 16'(pre_w) - 16'd1 : 16'd0;
    end
  end
  assign epoch_start_out = go;

  // Repasse de RAW: o especulativo só despacha se o head já está 'lag' instruções adiante; o
  // valor escrito chega pela coerência. Com o head parado não há mais o que esperar.
  logic [LGW-1:0] lag;
  always_ff @(posedge clk or posedge rst)
    if (rst) begin lag <= '0; s_hold_out <= 1'b0; end
    else begin
      if (go) lag <= lag_in;
      s_hold_out <= go ? (lag_in != '0) :
                    (state == S_RUN) && !squash_out && !h_frozen_in && !s_halt_out && (lag != '0) &&
                    (h_count < 24'(s_count) + 24'({lag, 5'd0}));
    end

  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      state <= S_MON; pst <= P_NONE; pre <= 1'b0; pre_w <= '0; warm <= 1'b0; chain_q <= 1'b0; final_v <= 1'b0; s_early <= 1'b0;
      h_set <= '0; s_set <= '0; swait <= '0; h_count <= '0; limit <= '1; s_count <= '0;
    end else begin
      h_set <= (h_frozen_in && h_quiet_in) ? ((h_set == 2'd3) ? 2'd3 : h_set + 1'b1) : 2'd0;
      s_set <= (s_frozen_in && s_quiet_in) ? ((s_set == 2'd3) ? 2'd3 : s_set + 1'b1) : 2'd0;
      swait <= (state == S_WAITS || (pst == P_ROLL && h_frozen_in)) ? (swait[8] ? swait : swait + 1'b1) : '0;
      h_count <= h_count + 24'(popc(h_ret_in));
      if (!(&s_count[15:2])) s_count <= s_count + 16'(popc(s_ret_in));
      if (state == S_RUN && pst == P_NONE && s_frozen_in && !h_frozen_in) s_early <= 1'b1;
      if (copy_fork_out) begin pre <= need_pre; pre_w <= pre_w_in; end
      if (go && pre)           pst <= P_ROLL;
      else if (snap_start_out) pst <= P_SNAP;
      else if (s_start_out)    begin pst <= P_NONE; s_count <= '0; end
      if (go) begin
        h_count <= '0; s_count <= '0; s_early <= 1'b0;
        limit   <= 24'((chunk_in << 2) + 26'd256);
      end

      case (state)
        S_MON:  if (elig && !h_frozen_in) state <= S_ARM;
        S_ARM:  if (h_frozen_in) state <= S_SYNC;
                else if (!elig)  state <= S_MON;
        S_SYNC:
          if (sync_abort) state <= S_MON;
          else if (h_calm && s_calm) begin state <= S_COPY; warm <= (mode == MODE_L1_WARM); end
        S_COPY: if (!ctx_busy_in) state <= S_RUN;
        S_RUN:  if (h_frozen_in && pst == P_NONE) state <= S_JOIN;
        S_JOIN: if (h_calm && comm_empty_in) begin state <= S_VERIFY; final_v <= s_calm; end
        S_VERIFY: if (!ctx_busy_in) begin
          if (final_v) begin state <= S_MERGE; chain_q <= chain; end
          else         state <= S_WAITS;
        end
        S_WAITS: if (s_calm) begin state <= S_VERIFY; final_v <= 1'b1; end
        S_MERGE: if (merge_done) state <= chain_q ? S_RUN : S_MON;
        S_SQUASH: if (flush_out) state <= S_MON;
        default: state <= S_MON;
      endcase
      if (squash_out) begin state <= S_SQUASH; pst <= P_NONE; end
    end
  end

endmodule
