`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_engine
 * @brief A STU sem o buffer de escritas: detector, preditor de lucro, LCT,
 * controlador, contexto, read-set e validador.
 *
 * O buffer depende de como a L1D trata as escritas, então fica do lado de fora:
 *   stu_top (write-through, buffer no barramento) ou stu_l1_buffer (write-back).
 */
module stu_engine #(
  parameter int TARGET_LEN  = 1024,
  parameter int MIN_LEN     = 128,
  parameter int PRED_DEPTH  = 64,
  parameter int READ_DEPTH  = 64,
  parameter bit TRIP        = 1'b1,    // prevê o total de voltas do laço
  parameter bit PRE         = 1'b0,    // pré-rolagem: refaz registradores opacos rodando antes as últimas iterações
  parameter bit OWN_W       = 1'b1,    // read-set com máscara de escrita (0: os loads já vêm sem os bytes próprios)
  parameter bit RS_SRAM     = 1'b0,    // read-set em SRAM (stu_read_set); exige OWN_W = 0
  parameter int GRAN        = 1        // bytes por bit das máscaras do read-set
)(
  input  wire                      clk,
  input  wire                      rst,
  input  wire                      enable_in,
  input  wire                      role_new_in,     // outro hart virou o head: esquece o laço em curso
  input  wire                      compose_en_in,   // 0 = ablação: cópia completa, sem reduções
  input  wire                      warm_en_in,      // 1 = permite L1 (só faz sentido com cache compartilhada)

  output stu_pkg::core_ctl_t [1:0] ctl_out,
  input  stu_pkg::core_sts_t [1:0] sts_in,
  input  wire                      ctx_ok_in,

  input  wire  [1:0]               refill_in,       // refill cacheável na L1D de cada núcleo

  // escrita do head se tornando visível (conflito com o read-set)
  input  wire                      m_valid_in,
  input  stu_pkg::line_t           m_line_in,
  input  wire  [63:0]              m_mask_in,

  // buffer de escritas
  output logic                     buf_joining_out, buf_commit_out, buf_flush_out, buf_discard_out,
  input  wire                      buf_soft_in, buf_hard_in, buf_over_in,
  input  wire                      buf_spec_empty_in, buf_comm_empty_in, buf_stale_in,

  output logic                     epoch_start_out, commit_out, squash_out,
  output stu_pkg::stu_stats_t      stats_out
);
  import stu_pkg::*;

  // taps registrados: tiram a STU do caminho crítico do WB
  commit_tap_t [TW-1:0] h_tap, s_tap, s_tap_c;    // s_tap_c: só o que conta, sem a pré-rolagem
  logic [4:0]        s_fflags;
  logic              h_trap;
  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      h_tap <= '0; s_tap <= '0; s_fflags <= '0; h_trap <= 1'b0;
    end else begin
      h_tap    <= sts_in[MASTER].tap;
      s_tap    <= sts_in[WORKER].spec ? sts_in[WORKER].tap : '0;
      s_fflags <= sts_in[WORKER].fflags;
      h_trap   <= sts_in[MASTER].trap;
    end
  end

  logic  [TW-1:0] h_ret, s_ret, h_unsafe, accept, proven, short_l, iter_end, learn;
  addr_t [TW-1:0] h_npc;
  for (genvar s = 0; s < TW; s++) begin : g_filter
    assign h_ret[s] = h_tap[s].valid;
    assign s_ret[s] = s_tap[s].valid;
    assign h_npc[s] = h_tap[s].npc;
    stu_safety_filter u_filter (.instr_in(h_tap[s].instr), .valid_in(h_tap[s].valid), .unsafe_out(h_unsafe[s]));
  end

  logic h_refill, s_refill;
  assign h_refill = refill_in[MASTER];
  assign s_refill = refill_in[WORKER] && sts_in[WORKER].spec;

  addr_t         head, bpc, h_go_pc;
  logic          cand_v, trained, partial, body_unsafe, missy, loop_exit, new_loop, iter_good, iter_first, iter_second;
  logic [15:0]   body_len, iters, s_count, h_cnt;
  logic          arming, tracking, resume, drop, rej_l0, rej_op, ok, judge, rejected, cand_proven, unprofitable, had_commit;
  logic [NW-1:0] h_ep;
  logic          s_near, h_half, s_left, far;
  logic [NW-1:0] k_iters, k_ep;                // K sugerido / da época que está sendo aberta
  logic          trip_v;
  logic [15:0]   trip;
  logic [25:0]   chunk;
  reg_class_t [63:0] cls, ep_cls;
  red_op_t    [31:0] op, ep_op;
  stride_t    [31:0] stride;
  logic [63:0]   desync, written;
  logic          opaque, deviation, violation, stride_bad, timeout, fail;
  squash_cause_t cause, sq_cause;
  logic          epoch_start, epoch_active, warm, joining, commit, squash, flush, s_early;
  logic          pre_ok, pre_no, pre, rolling, snap_start, s_start;
  assign s_tap_c = rolling ? '0 : s_tap;
  logic [1:0]    pre_w_l, pre_w;
  logic [63:0]   exposed;
  logic [15:0]   s_cnt;
  logic          verify_start, copy_start, copy_join, copy_fork, ctx_busy, verify_ok;
  logic          epoch_cyc, serial_cyc, cyc_fork, cyc_commit, cyc_par;
  logic [23:0]   h_count;
  logic          s_hold;
  logic [LGW-1:0] lag, v_pos, need;          // atraso aprendido / onde o especulativo leu / quanto faltou
  logic          h_stop, h_go, s_stop, s_halt, s_grab, s_drop, s_go;
  logic          trk_soft, trk_hard, buf_soft, buf_hard, buf_over, discard, spec_empty, comm_empty, stale;
  logic [4:0]    ep_fflags;
  logic [1:0]    sent, merged, h_we, s_we;
  ridx_t [1:0]   rf_ra, rf_wa;
  reg_t  [1:0]   h_wd, s_wd;

  stu_loop_detector u_loops (
    .clk, .rst, .h_tap_in(h_tap), .s_tap_in(s_tap_c), .epoch_start_in(epoch_start), .commit_in(commit), .unsafe_in(h_unsafe), .accept_in(accept), .proven_in(proven), .short_in(short_l), .cand_proven_in(cand_proven), .tracking_in(tracking), .arming_in(arming),
    .drop_in(drop | role_new_in | (rejected & tracking & cand_v)), .resume_in(resume), .h_refill_in(h_refill),
    .cand_v_out(cand_v), .trained_out(trained), .partial_out(partial), .head_out(head), .bpc_out(bpc),
    .body_len_out(body_len), .iters_out(iters), .h_ep_out(h_ep), .h_half_out(h_half), .s_near_out(s_near), .s_left_out(s_left), .far_out(far), .trip_v_out(trip_v), .trip_out(trip), .unsafe_out(body_unsafe), .missy_out(missy),
    .exit_out(loop_exit), .new_loop_out(new_loop), .iter_end_out(iter_end), .learn_out(learn),
    .iter_good_out(iter_good), .iter_first_out(iter_first), .iter_second_out(iter_second)
  );

  always_ff @(posedge clk or posedge rst) if (rst) k_ep <= '0; else if (copy_start) k_ep <= k_iters;

  // as classes e os strides da LCT chegam um ciclo depois do detector
  logic trained_q;
  always_ff @(posedge clk or posedge rst) if (rst) trained_q <= 1'b0; else trained_q <= trained;

  // esta passagem pelo laço já teve commit?
  always_ff @(posedge clk or posedge rst)
    if (rst) had_commit <= 1'b0;
    else if (trip_v) had_commit <= 1'b0;
    else if (commit) had_commit <= 1'b1;
    else if (drop || new_loop) had_commit <= 1'b0;

  // instrução de sincronização do head dentro do corpo do laço?
  logic sync_body;
  always_comb begin
    sync_body = 1'b0;
    for (int s = 0; s < TW; s++) if (h_unsafe[s] && h_tap[s].pc >= head && h_tap[s].pc <= bpc) sync_body = 1'b1;
  end

  stu_profit_predictor #(.DEPTH(PRED_DEPTH), .TARGET_LEN(TARGET_LEN), .MIN_LEN(MIN_LEN), .TRIP(TRIP)) u_profit (
    .clk, .rst, .query_in(h_npc), .accept_out(accept), .proven_out(proven), .short_out(short_l), .cand_proven_out(cand_proven),
    .head_in(head), .body_len_in(body_len), .iters_in(iters), .trained_in(trained), .cand_v_in(cand_v),
    .pre_in(pre), .ok_out(ok), .judge_out(judge), .k_out(k_iters), .chunk_out(chunk), .lag_out(lag), .need_in(need),
    .new_loop_in(new_loop), .trip_v_in(trip_v), .trip_in(trip), .epoch_start_in(epoch_start), .had_commit_in(had_commit), .reject_in(rej_l0 | rej_op),
    .commit_in(commit), .squash_in(squash), .cause_in(sq_cause), .timeout_in(timeout), .sync_body_in(sync_body),
    .epoch_cyc_in(epoch_cyc), .serial_cyc_in(serial_cyc), .h_ret_in(h_ret),
    .h_count_in(h_count), .s_count_in(s_count), .s_early_in(s_early), .rejected_out(rejected), .unprofitable_out(unprofitable)
  );

  stu_live_in_table #(.PRE(PRE)) u_lct (
    .clk, .rst, .compose_en_in, .h_tap_in(h_tap), .s_tap_in(s_tap_c),
    .trained_in(trained), .pre_ok_out(pre_ok), .pre_no_out(pre_no), .pre_w_out(pre_w_l), .pre_in(pre), .s_start_in(s_start), .exposed_out(exposed),
    .new_loop_in(new_loop), .iter_end_in(iter_end), .learn_in(learn), .iter_good_in(iter_good),
    .iter_first_in(iter_first), .iter_second_in(iter_second), .class_out(cls), .op_out(op), .stride_out(stride), .opaque_out(opaque),
    .epoch_start_in(epoch_start), .active_in(epoch_active), .desync_in(desync), .written_out(written),
    .ep_class_out(ep_cls), .ep_op_out(ep_op), .deviation_out(deviation)
  );

  stu_context_manager u_context (
    .clk, .rst, .compose_en_in, .h_tap_in(h_tap), .s_tap_in(s_tap),
    .bank_clr_in(s_grab), .verify_start_in(verify_start), .copy_start_in(copy_start), .snap_start_in(snap_start), .pre_in(pre), .exposed_in(exposed), .copy_join_in(copy_join),
    .copy_fork_in(copy_fork), .k_in(pre ? k_ep - NW'(pre_w) : k_ep), .busy_out(ctx_busy), .verify_ok_out(verify_ok),
    .desync_out(desync), .sent_out(sent), .merged_out(merged),
    .class_in(cls), .op_in(op), .stride_in(stride), .ep_class_in(ep_cls), .ep_op_in(ep_op), .written_in(written),
    .rf_ra_out(rf_ra), .h_rd_in(sts_in[MASTER].rf_rd), .s_rd_in(sts_in[WORKER].rf_rd),
    .h_we_out(h_we), .s_we_out(s_we), .rf_wa_out(rf_wa), .h_wd_out(h_wd), .s_wd_out(s_wd)
  );

  if (RS_SRAM && !OWN_W) begin : g_rs
    stu_read_set #(.DEPTH(READ_DEPTH), .GRAN(GRAN), .SOFT(READ_DEPTH*5/8), .HARD(READ_DEPTH*7/8)) u_tracker (
      .clk, .rst, .clear_in(epoch_start | s_start), .active_in(epoch_active),
      .ld_valid_in(!rolling && sts_in[WORKER].ld_v && sts_in[WORKER].spec),
      .ld_line_in(sts_in[WORKER].ld_line),
      .ld_mask_in(sts_in[WORKER].ld_mask),
      .m_valid_in, .m_line_in, .m_mask_in,
      .pos_in((|s_count[15:LGW+5]) ? '1 : s_count[5 +: LGW]), .pos_out(v_pos),
      .soft_full_out(trk_soft), .hard_full_out(trk_hard), .violation_out(violation)
    );
  end else begin : g_rs
    stu_memory_tracker #(.DEPTH(READ_DEPTH), .GRAN(GRAN), .OWN_W(OWN_W), .SOFT(READ_DEPTH*5/8), .HARD(READ_DEPTH*7/8)) u_tracker (
      .clk, .rst, .clear_in(epoch_start | s_start), .active_in(epoch_active),
      .ld_valid_in(!rolling && sts_in[WORKER].ld_v && sts_in[WORKER].spec), .st_valid_in(!rolling && sts_in[WORKER].st_v && sts_in[WORKER].spec),
      .ld_line_in(sts_in[WORKER].ld_line), .st_line_in(sts_in[WORKER].st_line),
      .ld_mask_in(sts_in[WORKER].ld_mask), .st_mask_in(sts_in[WORKER].st_mask),
      .m_valid_in, .m_line_in, .m_mask_in,
      .pos_in((|s_count[15:LGW+5]) ? '1 : s_count[5 +: LGW]), .pos_out(v_pos),
      .soft_full_out(trk_soft), .hard_full_out(trk_hard), .violation_out(violation)
    );
  end

  stu_validator u_validator (
    .active_in(epoch_active), .warm_in(warm), .violation_in(violation | buf_over), .deviation_in(deviation),
    .stride_bad_in(stride_bad), .s_exception_in(sts_in[WORKER].exc && sts_in[WORKER].frozen),
    .s_wake_in(sts_in[WORKER].wake), .h_trap_in(h_trap), .h_sync_in(|h_unsafe),
    .h_exit_in(loop_exit | timeout), .fail_out(fail), .cause_out(cause)
  );

  stu_fork_controller u_forker (
    .clk, .rst, .enable_in, .warm_en_in,
    .cand_v_in(cand_v), .trained_in(trained && trained_q), .partial_in(partial), .unsafe_in(body_unsafe), .missy_in(missy),
    .pre_ok_in(pre_ok), .pre_no_in(pre_no), .pre_w_in(pre_w_l), .k_next_in(k_iters),
    .snap_start_out(snap_start), .pre_out(pre), .rolling_out(rolling), .pre_w_out(pre_w), .s_start_out(s_start), .s_cnt_out(s_cnt),
    .opaque_in(opaque), .head_in(head), .ok_in(ok), .judge_in(judge), .k_in(k_ep), .h_ep_in(h_ep), .h_half_in(h_half), .s_near_in(s_near), .s_left_in(s_left), .chunk_in(chunk), .lag_in(lag), .s_hold_out(s_hold),
    .arming_out(arming), .tracking_out(tracking), .resume_out(resume), .drop_out(drop),
    .reject_l0_out(rej_l0), .reject_opaque_out(rej_op), .ctx_ok_in,
    .h_frozen_in(sts_in[MASTER].frozen), .h_quiet_in(sts_in[MASTER].quiet), .h_irq_in(sts_in[MASTER].irq),
    .h_pc_in(sts_in[MASTER].pc), .h_ret_in(h_ret), .s_ret_in(s_ret),
    .s_frozen_in(sts_in[WORKER].frozen), .s_quiet_in(sts_in[WORKER].quiet), .s_spec_in(sts_in[WORKER].spec),
    .s_idle_in(sts_in[WORKER].idle), .s_wake_in(sts_in[WORKER].wake), .s_pc_in(sts_in[WORKER].pc),
    .soft_full_in(trk_soft | buf_soft), .hard_full_in(trk_hard | buf_hard),
    .spec_empty_in(spec_empty), .comm_empty_in(comm_empty), .stale_in(stale),
    .fail_in(fail), .cause_in(cause), .ctx_busy_in(ctx_busy), .verify_ok_in(verify_ok),
    .stride_bad_out(stride_bad), .timeout_out(timeout),
    .verify_start_out(verify_start), .copy_start_out(copy_start), .copy_join_out(copy_join), .copy_fork_out(copy_fork),
    .epoch_start_out(epoch_start), .epoch_active_out(epoch_active), .warm_out(warm), .joining_out(joining),
    .commit_out(commit), .squash_out(squash), .cause_out(sq_cause), .flush_out(flush), .discard_out(discard),
    .h_count_out(h_count), .s_count_out(s_count), .s_early_out(s_early),
    .epoch_cyc_out(epoch_cyc), .serial_cyc_out(serial_cyc),
    .cyc_fork_out(cyc_fork), .cyc_commit_out(cyc_commit), .cyc_par_out(cyc_par),
    .h_stop_out(h_stop), .h_go_out(h_go), .h_go_pc_out(h_go_pc), .h_cnt_out(h_cnt),
    .s_stop_out(s_stop), .s_halt_out(s_halt), .s_grab_out(s_grab), .s_drop_out(s_drop), .s_go_out(s_go)
  );
  // o head escreveu em h_count o que foi lido em v_pos
  assign need = (|h_count[23:LGW+5]) ? '1 : (h_count[5 +: LGW] > v_pos) ? h_count[5 +: LGW] - v_pos : '0;
  assign epoch_start_out = epoch_start | s_start;     // s_start: o que o especulativo fez até aqui não conta
  assign commit_out      = commit;
  assign squash_out      = squash;

  assign buf_joining_out = joining;
  assign buf_commit_out  = commit;
  assign buf_flush_out   = flush;
  assign buf_discard_out = discard;
  assign buf_soft   = buf_soft_in;
  assign buf_hard   = buf_hard_in;
  assign buf_over   = buf_over_in;
  assign spec_empty = buf_spec_empty_in;
  assign comm_empty = buf_comm_empty_in;
  assign stale      = buf_stale_in;

  stu_perf_counters u_perf (
    .clk, .rst, .fork_in(epoch_start), .warm_in(warm), .commit_in(commit), .squash_in(squash), .cause_in(sq_cause),
    .s_count_in(s_count), .l0_loop_in(rej_l0), .opaque_loop_in(rej_op), .unprofitable_in(unprofitable),
    .sent_in(sent), .merged_in(merged), .cyc_fork_in(cyc_fork), .cyc_commit_in(cyc_commit), .cyc_par_in(cyc_par),
    .s_refill_in(s_refill), .stats_out
  );

  // flags FP geradas no chunk especulativo: vão para o head no commit
  always_ff @(posedge clk or posedge rst)
    if (rst)              ep_fflags <= '0;
    else if (epoch_start || s_start) ep_fflags <= '0;
    else                  ep_fflags <= ep_fflags | s_fflags;

`ifndef SYNTHESIS
  // invariante: só se escreve contexto em núcleo congelado e emprestado
  always_ff @(posedge clk)
    if (!rst) begin
      if (|s_we && !(sts_in[WORKER].frozen && sts_in[WORKER].spec)) $fatal(1, "STU: contexto escrito sem o especulativo");
      if (|h_we && !sts_in[MASTER].frozen)                         $fatal(1, "STU: contexto escrito com o head rodando");
    end
`endif

  // --- controle dos núcleos ---
  always_comb begin
    ctl_out = '0;
    for (int c = 0; c < 2; c++) begin
      ctl_out[c].head_v     = cand_v;
      ctl_out[c].head       = head;
      ctl_out[c].bpc        = bpc;
      ctl_out[c].far        = far;
      ctl_out[c].rf_ra      = rf_ra;
      ctl_out[c].rf_wa      = rf_wa;
      ctl_out[c].wbuf_empty = comm_empty;
    end
    ctl_out[MASTER].stop_en  = h_stop;
    ctl_out[MASTER].go       = h_go;
    ctl_out[MASTER].go_pc    = h_go_pc;
    ctl_out[MASTER].go_cnt   = h_cnt;
    ctl_out[MASTER].rf_we    = h_we;
    ctl_out[MASTER].rf_wd    = h_wd;
    ctl_out[MASTER].fflags   = commit ? ep_fflags : 5'd0;
    ctl_out[MASTER].fp_dirty = commit && ((written[63:32] != '0) || (ep_fflags != '0));
    ctl_out[WORKER].stop_en   = s_stop;
    ctl_out[WORKER].exit_stop = 1'b1;
    ctl_out[WORKER].hold      = s_hold;
    ctl_out[WORKER].halt      = s_halt;
    ctl_out[WORKER].grab      = s_grab;
    ctl_out[WORKER].drop      = s_drop;
    ctl_out[WORKER].go        = s_go;
    ctl_out[WORKER].go_pc     = head;
    ctl_out[WORKER].go_cnt    = s_cnt;
    ctl_out[WORKER].rf_we     = s_we;
    ctl_out[WORKER].rf_wd     = s_wd;
  end

endmodule
