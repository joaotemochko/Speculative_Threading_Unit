`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_nax
 * @brief A STU para um par de harts do NaxRiscv: portas simples (BlackBox do
 * SpinalHDL), stu_engine e stu_l1_buffer. Índice 0 = head, 1 = worker.
 *
 * Papéis: head é o hart que está trabalhando. Se o head do momento dorme em WFI e o outro
 * não, com nada emprestado nem pendente, 'swap' inverte e o StuSoc cruza as portas.
 */
module stu_nax #(
  parameter int TARGET_LEN  = 1024,
  parameter int MIN_LEN     = 128,
  parameter int PRED_DEPTH  = 64,
  parameter int READ_DEPTH  = 128,
  parameter int WRITE_DEPTH = 32,
  parameter bit TRIP        = 1'b1,
  parameter bit PRE         = 1'b0,    // pré-rolagem (H4): nenhum programa real ganhou com ela
  parameter bit RS_SRAM     = 1'b1,
  parameter int GRAN        = 1,
  parameter bit OWN         = 1'b1,
  parameter bit SWAP        = 1'b1,    // qualquer hart pode ser o head
  parameter int HDR         = 2        // quem drena: 0 = worker, 1 = head, 2 = conforme o uso das linhas
)(
  input  wire              clk, rst,
  input  wire              enable, compose,

  // --- tap: 2 instruções por ciclo e por hart ---
  input  wire  [1:0][1:0]        tap_valid, tap_rd_en, tap_rd_fp,
  input  wire  [1:0][1:0][63:0]  tap_pc, tap_npc,
  input  wire  [1:0][1:0][31:0]  tap_instr,
  input  wire  [1:0][1:0][15:0]  tap_rd_val, tap_rd_old,
  // --- estado dos núcleos ---
  input  wire  [1:0]             frozen, spec, exc, idle, wake, irq, trap, quiet, refill,
  input  wire  [1:0][63:0]       pc,
  input  wire  [1:0][4:0]        fflags,
  input  wire  [1:0][63:0]       rf_rd0, rf_rd1,
  input  wire                    ctx_ok,
  // --- controle ---
  output logic                   head_v,
  output logic [63:0]            head, bpc,
  output logic [1:0]             stop_en, hold, halt, grab, drop, go,
  output logic [1:0][63:0]       go_pc,
  output logic [1:0][15:0]       go_cnt,
  output logic [5:0]             rf_ra0, rf_ra1, rf_wa0, rf_wa1,
  output logic [1:0][1:0]        rf_we,
  output logic [1:0][63:0]       rf_wd0, rf_wd1,
  output logic [4:0]             c_fflags,
  output logic                   c_fp_dirty, wbuf_empty,
  // --- loads: consulta (com o PA) e resposta no ciclo seguinte ---
  input  wire  [1:0]             lk_valid,
  input  wire  [1:0][63:0]       lk_addr,
  input  wire  [1:0][7:0]        lk_strb,
  output logic [1:0][7:0]        lk_mask, lk_own,
  output logic [63:0]            lk_data,
  output logic [1:0]             lk_redo,
  // load concluído (lido da memória) e store realizado / retido
  input  wire  [1:0]             ld_valid, st_valid,
  input  wire  [1:0][63:0]       ld_addr, st_addr,
  input  wire  [1:0][7:0]        ld_strb, st_strb,
  // --- stores do worker -> buffer; drenagem -> L1D do worker ---
  input  wire                    sb_valid,
  output logic                   sb_ready,
  input  wire  [63:0]            sb_addr, sb_data,
  input  wire  [7:0]             sb_strb,
  input  wire  [63:0]            h_st_addr,
  output logic                   h_st_hold,
  output logic                   dr_valid, dr_own, dr_head,
  output logic [63:0]            dr_addr, dr_data,
  output logic [7:0]             dr_strb,
  input  wire                    dr_ready, dr_ack, dr_redo,

  output logic                   swap,       // 1: o hart 1 é o head
  output logic                   epoch, commit, squash,
  output logic [639:0]           stats
);
  import stu_pkg::*;
  core_ctl_t [1:0] ctl;
  core_sts_t [1:0] sts;

  for (genvar c = 0; c < 2; c++) begin : g_core
    commit_tap_t [1:0] t;
    for (genvar s = 0; s < 2; s++) begin : g_tap
      stu_tap_decode u_dec (
        .valid_in(tap_valid[c][s]), .rd_en_in(tap_rd_en[c][s]), .rd_fp_in(tap_rd_fp[c][s]),
        .pc_in(tap_pc[c][s]), .npc_in(tap_npc[c][s]), .instr_in(tap_instr[c][s]),
        .rd_val_in(tap_rd_val[c][s]), .rd_old_in(tap_rd_old[c][s]), .tap_out(t[s]));
    end
    always_comb begin
      sts[c] = '0;
      sts[c].tap     = t;
      sts[c].frozen  = frozen[c]; sts[c].spec = spec[c]; sts[c].pc = pc[c]; sts[c].exc = exc[c];
      sts[c].idle    = idle[c];   sts[c].wake = wake[c]; sts[c].irq = irq[c]; sts[c].trap = trap[c];
      sts[c].quiet   = quiet[c];  sts[c].fflags = fflags[c];
      sts[c].rf_rd   = {rf_rd1[c], rf_rd0[c]};
      sts[c].ld_v    = ld_valid[c]; sts[c].ld_line = ld_addr[c][6 +: LINE_W];
      sts[c].ld_mask = 64'(ld_strb[c]) << {ld_addr[c][5:3], 3'b0};
      sts[c].st_v    = st_valid[c]; sts[c].st_line = st_addr[c][6 +: LINE_W];
      sts[c].st_mask = 64'(st_strb[c]) << {st_addr[c][5:3], 3'b0};
      stop_en[c] = ctl[c].stop_en; hold[c] = ctl[c].hold; halt[c] = ctl[c].halt; grab[c] = ctl[c].grab; drop[c] = ctl[c].drop; go[c] = ctl[c].go;
      go_pc[c]   = ctl[c].go_pc;   go_cnt[c] = ctl[c].go_cnt;
      rf_we[c]   = ctl[c].rf_we;   rf_wd0[c] = ctl[c].rf_wd[0]; rf_wd1[c] = ctl[c].rf_wd[1];
    end
  end
  assign head_v = ctl[0].head_v; assign head = ctl[0].head; assign bpc = ctl[0].bpc | 64'(ctl[0].far);
  assign rf_ra0 = ctl[0].rf_ra[0]; assign rf_ra1 = ctl[0].rf_ra[1];
  assign rf_wa0 = ctl[0].rf_wa[0]; assign rf_wa1 = ctl[0].rf_wa[1];
  assign c_fflags = ctl[0].fflags; assign c_fp_dirty = ctl[0].fp_dirty;

  logic flush, discard, bsoft, bhard, bover, spec_empty, comm_empty;
  localparam int ROLE_WAIT = 5;            // 2^5 ciclos assim antes de trocar
  logic [ROLE_WAIT-1:0] role_n;
  logic                 role_can, role_new;
  assign role_can = SWAP && enable && idle[MASTER] && !idle[WORKER] && spec == '0 && frozen == '0 &&
                    u_engine.tracking && !(|grab) && !(|go) && spec_empty && comm_empty;
  always_ff @(posedge clk or posedge rst)
    if (rst) begin swap <= 1'b0; role_n <= '0; role_new <= 1'b0; end
    else begin
      role_n   <= role_can ? role_n + 1'b1 : '0;
      role_new <= role_can && (&role_n);          // o motor esquece o laço do outro hart
      if (role_can && (&role_n)) swap <= !swap;
    end

  assign wbuf_empty = comm_empty;
  assign lk_own[0] = 8'd0;
  stu_engine #(.TARGET_LEN(TARGET_LEN), .MIN_LEN(MIN_LEN), .PRED_DEPTH(PRED_DEPTH), .READ_DEPTH(READ_DEPTH), .TRIP(TRIP), .OWN_W(1'b0), .RS_SRAM(RS_SRAM), .PRE(PRE), .GRAN(GRAN)) u_engine (
    .clk, .rst, .enable_in(enable && !role_new), .role_new_in(role_new), .compose_en_in(compose), .warm_en_in(1'b0),
    .ctl_out(ctl), .sts_in(sts), .ctx_ok_in(ctx_ok), .refill_in(refill),
    .m_valid_in(st_valid[0]), .m_line_in(sts[0].st_line), .m_mask_in(sts[0].st_mask),
    .buf_joining_out(), .buf_commit_out(), .buf_flush_out(flush), .buf_discard_out(discard),
    .buf_soft_in(bsoft), .buf_hard_in(bhard), .buf_over_in(bover),
    .buf_spec_empty_in(spec_empty), .buf_comm_empty_in(comm_empty), .buf_stale_in(1'b0),
    .epoch_start_out(epoch), .commit_out(commit), .squash_out(squash), .stats_out(stats)
  );

`ifndef SYNTHESIS
  // +stutap: imprime os taps do head
  logic [31:0] cyc;
  logic show; initial show = $test$plusargs("stutap");
  always_ff @(posedge clk) if (show) for (int s = 0; s < 2; s++) if (tap_valid[0][s])
    $display("TAP %0d %x -> %x  %x we=%b rd=%0d.%0d val=%x old=%x red=%0d src=%b,%0d,%0d,%0d", cyc, tap_pc[0][s], tap_npc[0][s], tap_instr[0][s], tap_rd_en[0][s], sts[0].tap[s].rd_fp, sts[0].tap[s].rd, tap_rd_val[0][s], tap_rd_old[0][s], sts[0].tap[s].red,
      {sts[0].tap[s].rs3_en, sts[0].tap[s].rs2_en, sts[0].tap[s].rs1_en}, {sts[0].tap[s].rs1_fp, sts[0].tap[s].rs1}, {sts[0].tap[s].rs2_fp, sts[0].tap[s].rs2}, {1'b1, sts[0].tap[s].rs3});
  always_ff @(posedge clk) if (show && u_engine.rej_op) begin
    $display("OPQ head=%x bpc=%x len=%0d it=%0d", u_engine.head, u_engine.bpc, u_engine.body_len, u_engine.iters);
    for (int r = 0; r < 64; r++) if (u_engine.cls[r] == CLS_OPAQUE)
      $display("  OPQ r%0d exp=%b redexp=%b other=%b sbad=%b stride=%x op=%0d", r, u_engine.u_lct.exp[r], u_engine.u_lct.redexp[r], u_engine.u_lct.other[r], r < 32 ? u_engine.u_lct.sbad[r[4:0]] : 1'b1, u_engine.u_lct.stride[r[4:0]], u_engine.u_lct.op[r[4:0]]);
  end
  always_ff @(posedge clk) if (show && spec[1]) for (int s = 0; s < 2; s++) if (tap_valid[1][s])
    $display("WTAP %0d %x -> %x  %x", cyc, tap_pc[1][s], tap_npc[1][s], tap_instr[1][s]);
  logic [63:0] dbg_red;
  always_comb for (int r = 0; r < 64; r++) dbg_red[r] = u_engine.ep_cls[r] == CLS_REDUCTION;
  // os opacos do laço se refazem em até 3 iterações, FP incluído? (medição da H4)
  logic dbg_refaz;
  if (PRE) begin : g_dbg assign dbg_refaz = u_engine.u_lct.g_pre.ok[1] && !u_engine.u_lct.g_pre.no; end
  else begin : g_dbg0 assign dbg_refaz = 1'b0; end
  // +stuev: uma linha por mudança de estado do controlador
  logic ev; initial ev = $test$plusargs("stuev");
  logic [3:0] fs_q; logic sq_q;
  always_ff @(posedge clk) if (ev) begin
    if (u_engine.rej_op) for (int r = 0; r < 64; r++) if (u_engine.cls[r] == CLS_OPAQUE)
      $display("EV %0d OPACO head=%x len=%0d r%0d exp=%b other=%b sbad=%b red=%0d refaz=%b", cyc, u_engine.head, u_engine.body_len, r, u_engine.u_lct.exp[r] | u_engine.u_lct.redexp[r], u_engine.u_lct.other[r], r < 32 ? u_engine.u_lct.sbad[r[4:0]] : 1'b1, u_engine.u_lct.op[r[4:0]], dbg_refaz);
    if (u_engine.squash && u_engine.sq_cause == SQ_REG) begin
      for (int r = 0; r < 64; r++) if (u_engine.u_lct.s_exp[r] && u_engine.u_lct.h_wr[r] && !u_engine.u_lct.is_stride[r]) $display("EV %0d DESVIO head=%x r%0d mudou no head cls=%0d", cyc, u_engine.head, r, u_engine.ep_cls[r]);
      if (u_engine.u_lct.dev) $display("EV %0d DESVIO head=%x dev naodisp=%x red=%x", cyc, u_engine.head, u_engine.u_lct.s_exp & ~u_engine.u_lct.avail, dbg_red);
      if (u_engine.stride_bad) $display("EV %0d DESVIO head=%x stride", cyc, u_engine.head);
    end
    if (u_engine.violation) $display("EV %0d CONFLITO head=%x falta=%0d lag=%0d linha=%x mask=%x", cyc, u_engine.head, {u_engine.need, 5'd0}, {u_engine.u_forker.lag, 5'd0}, {u_engine.g_rs.u_tracker.s2_line, 6'd0}, u_engine.g_rs.u_tracker.s2_mask);
    if (u_engine.snap_start) $display("EV %0d ROLOU W=%0d head=%x", cyc, u_engine.pre_w, u_engine.head);
    if (u_engine.s_start)    $display("EV %0d PARTIU h_ep=%0d", cyc, u_engine.h_ep);
    if (u_engine.stride_bad) $display("EV %0d REGERRADO pst=%0d s_pc=%x", cyc, u_engine.u_forker.pst, pc[1]);
  end
  always_ff @(posedge clk) begin
    cyc <= rst ? 32'd0 : cyc + 1;
    fs_q <= u_engine.u_forker.state; sq_q <= u_engine.squash;
    if (ev && u_engine.squash) $display("EV %0d SQUASH causa=%0d head=%x h=%0d s=%0d", cyc, u_engine.sq_cause, u_engine.head, u_engine.h_count, u_engine.s_count);
    if (ev && u_engine.commit) $display("EV %0d COMMIT head=%x h=%0d s=%0d spc=%x", cyc, u_engine.head, u_engine.h_count, u_engine.s_count, pc[1]);
    if (ev && u_engine.u_profit.g2_v) $display("EV %0d GANHO head=%x sq=%b n=%0d cpi=%0d T=%0d d=%0d bal=%0d", cyc, u_engine.u_profit.g_head, u_engine.u_profit.g_sq, u_engine.u_profit.g2_w / (u_engine.u_profit.g1_cpi + 30'(u_engine.u_profit.g1_cpi == 0)), u_engine.u_profit.g1_cpi, u_engine.u_profit.g2_c, u_engine.u_profit.g_diff, u_engine.u_profit.g.bal);
    if (ev && u_engine.trip_v) $display("EV %0d VOLTAS head=%x t=%0d antes=%0d conf=%b exit=%b", cyc, u_engine.head, u_engine.trip, u_engine.u_profit.c.trip, u_engine.u_profit.c.tconf, u_engine.loop_exit);
    if (ev && (u_engine.u_profit.w || u_engine.u_profit.g3_v) && u_engine.u_profit.tab[u_engine.u_profit.wi][u_engine.u_profit.ww].v && u_engine.u_profit.tab[u_engine.u_profit.wi][u_engine.u_profit.ww].tag != u_engine.u_profit.tg(u_engine.u_profit.wa))
      $display("EV %0d EXPULSA set=%0d tag=%x por head=%x bal=%0d trip=%0d", cyc, u_engine.u_profit.wi, u_engine.u_profit.tab[u_engine.u_profit.wi][u_engine.u_profit.ww].tag, u_engine.u_profit.wa, $signed(u_engine.u_profit.tab[u_engine.u_profit.wi][u_engine.u_profit.ww].bal), u_engine.u_profit.tab[u_engine.u_profit.wi][u_engine.u_profit.ww].trip);
    if (ev && u_engine.unprofitable) $display("EV %0d NAOLUCRA head=%x", cyc, u_engine.head);
    if (ev && fs_q != u_engine.u_forker.state) $display("EV %0d st=%0d head=%x len=%0d k=%0d it=%0d h=%0d s=%0d sfrz=%b soft=%b%b hard=%b%b", cyc, u_engine.u_forker.state, u_engine.head, u_engine.body_len,
      u_engine.k_iters, u_engine.iters, u_engine.h_count, u_engine.s_count, frozen[1], u_engine.trk_soft, bsoft, u_engine.trk_hard, bhard);
  end
  // +stulx: contexto e disponibilidade do worker, a cada mudança
  logic lx; initial lx = $test$plusargs("stulx");
  logic [8:0] lx_q; wire [8:0] lx_n = {ctx_ok, spec[1], frozen[1], idle[1], wake[1], quiet[1], u_engine.ok, u_engine.judge, irq[0]};
  always_ff @(posedge clk) begin
    lx_q <= lx_n;
    if (lx && lx_q[8:1] != lx_n[8:1]) $display("LX %0d ctx_ok=%b spec=%b frozen=%b idle=%b wake=%b quiet=%b ok=%b judge=%b irq=%b", cyc, ctx_ok, spec[1], frozen[1], idle[1], wake[1], quiet[1], u_engine.ok, u_engine.judge, irq[0]);
  end
  // +studb=N: tráfego da L1D nos 400 ciclos a partir de N
  int db; initial if (!$value$plusargs("studb=%d", db)) db = 0;
  always_ff @(posedge clk) if (db != 0 && cyc > db && cyc < db + 400) begin
    for (int c = 0; c < 2; c++) begin
      if (refill[c]) $display("DB %0d c%0d REFILL", cyc, c);
      if (lk_valid[c]) $display("DB %0d c%0d LK %x strb=%x", cyc, c, lk_addr[c][31:0], lk_strb[c]);
      if (lk_mask[c] != 0 || lk_redo[c]) $display("DB %0d c%0d   mask=%x redo=%b", cyc, c, lk_mask[c], lk_redo[c]);
      if (st_valid[c]) $display("DB %0d c%0d ST %x", cyc, c, st_addr[c][31:0]);
    end
    if (dr_valid) $display("DB %0d DR own=%b %x rdy=%b", cyc, dr_own, dr_addr[31:0], dr_ready);
  end
`endif
  line_t      dr_line;
  logic [2:0] dr_dw;
  assign dr_addr = 64'({dr_line, dr_dw, 3'd0});
  stu_l1_buffer #(.DEPTH(WRITE_DEPTH), .SOFT(WRITE_DEPTH/2), .HARD(WRITE_DEPTH*11/16), .OWN(OWN), .HDR(HDR)) u_buffer (
    .clk, .rst, .commit_in(commit), .squash_in(flush), .discard_in(discard), .dr_head_out(dr_head),
    .st_valid_in(sb_valid), .st_ready_out(sb_ready), .st_line_in(sb_addr[6 +: LINE_W]), .st_dw_in(sb_addr[5:3]),
    .st_strb_in(sb_strb), .st_data_in(sb_data),
    .ld_valid_in(lk_valid), .ld_line_in({lk_addr[1][6 +: LINE_W], lk_addr[0][6 +: LINE_W]}), .ld_dw_in({lk_addr[1][5:3], lk_addr[0][5:3]}),
    .ld_strb_in(lk_strb), .ld_mask_out(lk_mask), .ld_own_out(lk_own[1]), .ld_data_out(lk_data), .ld_redo_out(lk_redo),
    .h_st_line_in(h_st_addr[6 +: LINE_W]), .h_st_hold_out(h_st_hold), .h_st_v_in(st_valid[0]), .h_st_done_in(sts[0].st_line),
    .dr_valid_out(dr_valid), .dr_own_out(dr_own), .dr_line_out(dr_line), .dr_dw_out(dr_dw), .dr_strb_out(dr_strb), .dr_data_out(dr_data),
    .dr_ready_in(dr_ready), .dr_ack_in(dr_ack), .dr_redo_in(dr_redo),
    .soft_full_out(bsoft), .hard_full_out(bhard), .overflow_out(bover), .spec_empty_out(spec_empty), .comm_empty_out(comm_empty)
  );
endmodule
