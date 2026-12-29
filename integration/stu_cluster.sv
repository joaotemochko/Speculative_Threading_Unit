`timescale 1ns/1ps
`default_nettype none

// Núcleo escolhido na compilação: Supernova (padrão) ou Nebula (-DSTU_NEBULA)
`ifdef STU_NEBULA
 `define C_PKG  nebula_pkg
 `define C_CORE nebula_core_full
 `define C_IC   nebula_interconnect
`else
 `define C_PKG  supernova_pkg
 `define C_CORE supernova_core
 `define C_IC   supernova_interconnect
`endif

/**
 * @module stu_cluster
 * @brief Cluster SMP de NUM_CORES núcleos com NUM_STU STUs, uma por par de harts
 * vizinhos: a STU p usa o hart 2p como head e o 2p+1 como worker.
 *
 * O worker só é tomado quando está em WFI sem interrupção pendente; fora disso os
 * dois harts são harts comuns. Harts sem STU ligam direto na interconexão.
 */
module stu_cluster
  import `C_PKG::*;
#(
  parameter int NUM_CORES  = 2,
  parameter int NUM_STU    = NUM_CORES / 2,
  parameter int TARGET_LEN = 1024,
  parameter int MIN_LEN    = 128
)(
  input  wire               clk,
  input  wire               rst_n,
  input  wire  [63:0]       reset_vector,
  input  wire  [NUM_STU-1:0] stu_enable,
  input  wire               stu_compose_en, stu_warm_en,

  output logic              mem_req, mem_we,
  output logic [55:0]       mem_addr,
  output logic [511:0]      mem_wdata,
  output logic [63:0]       mem_wstrb,
  output logic              mem_uncached,
  input  wire               mem_ack,
  input  wire  [511:0]      mem_rdata,
  input  wire               mem_error,

  input  wire  [NUM_CORES-1:0] timer_irq, software_irq, external_irq, s_external_irq,
  input  wire  [63:0]       mtime,

  output logic [NUM_CORES-1:0][stu_pkg::TW-1:0]        trace_valid,
  output logic [NUM_CORES-1:0][stu_pkg::TW-1:0][63:0]  trace_pc,
  output logic [NUM_CORES-1:0]                         trace_trap,

  output logic [NUM_STU-1:0] stu_epoch, stu_commit, stu_squash, stu_spec,
  output stu_pkg::stu_stats_t [NUM_STU-1:0] stu_stats
);
  localparam int NC = NUM_CORES;
  if (2 * NUM_STU > NC) $error("cada STU precisa de um par de núcleos");

  logic [NC-1:0]        i_req, i_ack, p_req, p_ack;
  logic [NC-1:0][55:0]  i_addr, p_addr;
  logic [511:0]         i_data;
  logic [63:0]          p_data;
  logic                 i_error, p_error;

  // c_*: núcleos; x_*: interconexão
  logic [NC-1:0]        c_req, c_we, c_unc, c_amo, c_ack, c_error, c_inv_valid;
  logic [NC-1:0]        x_req, x_we, x_unc, x_amo, x_ack, x_inv_valid, rsv_clr;
  logic [NC-1:0][55:0]  c_addr, x_addr;
  logic [NC-1:0][511:0] c_wdata, x_wdata, c_rdata;
  logic [NC-1:0][63:0]  c_wstrb, x_wstrb;
  logic [NC-1:0][4:0]   d_amo_op;
  logic [511:0]         x_rdata;
  logic                 x_error;
  logic [49:0]          x_inv_line;
  logic [NC-1:0][49:0]  c_inv_line;

  stu_pkg::core_ctl_t [NC-1:0] ctl;
  stu_pkg::core_sts_t [NC-1:0] sts;
  logic [NC-1:0][STU_CTX_W-1:0] ctx;
  logic [NC-1:0]                ctx_plain;   // sem triggers de depuração ativos

  for (genvar c = 0; c < NC; c++) begin : g_core
    snoop_req_t snoop;
    assign snoop = '{valid: c_inv_valid[c], op: COH_INVALIDATE, addr: {c_inv_line[c], 6'b0}, requester: '0};
    // enquanto emprestado, o hart recebe pela sua porta stores de outro: uma reserva
    // LR dele não pode sobreviver a isso
    assign rsv_clr[c] = sts[c].spec;
`ifdef STU_HARTID_PORT          // simulação: um modelo só para todos os harts (ver Makefile)
    `C_CORE u_core (.hart_id(64'(c)),
`else
    `C_CORE #(.HART_ID(c)) u_core (
`endif
      .clk, .rst_n, .reset_vector,
      .imem_req(i_req[c]), .imem_addr(i_addr[c]), .imem_ack(i_ack[c]), .imem_data(i_data), .imem_error(i_error),
      .dmem_req(c_req[c]), .dmem_we(c_we[c]), .dmem_addr(c_addr[c]), .dmem_wdata(c_wdata[c]),
      .dmem_wstrb(c_wstrb[c]), .dmem_uncached(c_unc[c]), .dmem_ack(c_ack[c]), .dmem_rdata(c_rdata[c]),
      .dmem_error(c_error[c]), .dmem_is_amo(c_amo[c]), .dmem_amo_op(d_amo_op[c]), .dmem_upgrade(),
      .ptw_mem_req(p_req[c]), .ptw_mem_addr(p_addr[c]), .ptw_mem_we(), .ptw_mem_wdata(),
      .ptw_mem_ack(p_ack[c]), .ptw_mem_data(p_data), .ptw_mem_error(p_error),
      .snoop_req_in(snoop), .snoop_resp_out(),
      .timer_irq(timer_irq[c]), .external_irq(external_irq[c]), .software_irq(software_irq[c]),
      .s_external_irq(s_external_irq[c]), .mtime, .debug_req(1'b0), .debug_halted(),
      .trace_valid(trace_valid[c]), .trace_pc(trace_pc[c]), .trace_instr(), .trace_rd_en(), .trace_rd_fp(),
      .trace_rd(), .trace_rd_val(), .trace_mmio(), .trace_trap(trace_trap[c]), .trace_trap_intr(),
      .trace_trap_cause(), .trace_trap_epc(), .trace_trap_tval(), .trace_priv(),
      .stu_ctl(ctl[c]), .stu_sts(sts[c]), .stu_ctx(ctx[c]), .stu_ctx_plain(ctx_plain[c])
    );
  end

  for (genvar p = 0; p < NUM_STU; p++) begin : g_stu
    logic ctx_ok;
    always_ff @(posedge clk or negedge rst_n)
      if (!rst_n) ctx_ok <= 1'b0;
      else        ctx_ok <= (ctx[2*p] == ctx[2*p+1]) && (&ctx_plain[2*p +: 2]);

    stu_top #(.TARGET_LEN(TARGET_LEN), .MIN_LEN(MIN_LEN)) u_stu (
      .clk, .rst(!rst_n), .enable_in(stu_enable[p]), .compose_en_in(stu_compose_en), .warm_en_in(stu_warm_en),
      .ctl_out(ctl[2*p +: 2]), .sts_in(sts[2*p +: 2]), .ctx_ok_in(ctx_ok),
      .c_req(c_req[2*p +: 2]), .c_we(c_we[2*p +: 2]), .c_unc(c_unc[2*p +: 2]), .c_amo(c_amo[2*p +: 2]),
      .c_addr(c_addr[2*p +: 2]), .c_wdata(c_wdata[2*p +: 2]), .c_wstrb(c_wstrb[2*p +: 2]),
      .c_ack(c_ack[2*p +: 2]), .c_rdata(c_rdata[2*p +: 2]), .c_error(c_error[2*p +: 2]),
      .c_inv_valid(c_inv_valid[2*p +: 2]), .c_inv_line(c_inv_line[2*p +: 2]),
      .x_req(x_req[2*p +: 2]), .x_we(x_we[2*p +: 2]), .x_unc(x_unc[2*p +: 2]), .x_amo(x_amo[2*p +: 2]),
      .x_addr(x_addr[2*p +: 2]), .x_wdata(x_wdata[2*p +: 2]), .x_wstrb(x_wstrb[2*p +: 2]),
      .x_ack(x_ack[2*p +: 2]), .x_rdata, .x_error,
      .x_inv_valid(x_inv_valid[2*p +: 2]), .x_inv_line, .x_inv_strb(mem_wstrb),
      .epoch_start_out(stu_epoch[p]), .commit_out(stu_commit[p]), .squash_out(stu_squash[p]), .stats_out(stu_stats[p])
    );
    assign stu_spec[p] = sts[2*p+1].spec;
  end

  for (genvar c = 2 * NUM_STU; c < NC; c++) begin : g_plain
    always_comb begin
      ctl[c] = '0;
      ctl[c].wbuf_empty = 1'b1;
      x_req[c]   = c_req[c];   x_we[c]    = c_we[c];    x_unc[c]   = c_unc[c]; x_amo[c] = c_amo[c];
      x_addr[c]  = c_addr[c];  x_wdata[c] = c_wdata[c]; x_wstrb[c] = c_wstrb[c];
      c_ack[c]   = x_ack[c];   c_rdata[c] = x_rdata;    c_error[c] = x_error;
      c_inv_valid[c] = x_inv_valid[c]; c_inv_line[c] = x_inv_line;
    end
  end

  `C_IC #(.NC(NC)) u_ic (
    .clk, .rst_n,
    .i_req, .i_addr, .i_ack, .i_data, .i_error,
    .d_req(x_req), .d_we(x_we), .d_addr(x_addr), .d_wdata(x_wdata), .d_wstrb(x_wstrb), .d_uncached(x_unc),
    .d_is_amo(x_amo), .d_amo_op, .d_ack(x_ack), .d_rdata(x_rdata), .d_error(x_error),
    .p_req, .p_addr, .p_ack, .p_data, .p_error,
    .inv_valid(x_inv_valid), .inv_line(x_inv_line), .rsv_clr,
    .mem_req, .mem_we, .mem_addr, .mem_wdata, .mem_wstrb, .mem_uncached,
    .mem_ack, .mem_rdata, .mem_error
  );

endmodule
