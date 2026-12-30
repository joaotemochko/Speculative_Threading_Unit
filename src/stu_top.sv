`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_top
 * @brief Topo da STU para L1D write-through: stu_engine + stu_store_buffer.
 *
 * Independe do núcleo: a interface é core_ctl_t / core_sts_t (stu_pkg) mais a
 * porta de dados de linha inteira. Os ganchos do Nebula estão em
 * integration/nebula.
 */
module stu_top #(
  parameter int TARGET_LEN  = 1024,
  parameter int MIN_LEN     = 128,
  parameter int PRED_DEPTH  = 64,
  parameter int READ_DEPTH  = 64,
  parameter int WRITE_DEPTH = 32
)(
  input  wire                      clk,
  input  wire                      rst,
  input  wire                      enable_in,
  input  wire                      compose_en_in,   // 0 = ablação: cópia completa, sem reduções
  input  wire                      warm_en_in,      // 1 = permite L1 (só faz sentido com cache compartilhada)

  output stu_pkg::core_ctl_t [1:0] ctl_out,
  input  stu_pkg::core_sts_t [1:0] sts_in,
  input  wire                      ctx_ok_in,

  // porta de dados: núcleos
  input  wire  [1:0]               c_req, c_we, c_unc, c_amo,
  input  wire  [1:0][55:0]         c_addr,
  input  wire  [1:0][511:0]        c_wdata,
  input  wire  [1:0][63:0]         c_wstrb,
  output logic [1:0]               c_ack,
  output logic [1:0][511:0]        c_rdata,
  output logic [1:0]               c_error,
  output logic [1:0]               c_inv_valid,
  output stu_pkg::line_t [1:0]     c_inv_line,

  // porta de dados: interconexão
  output logic [1:0]               x_req, x_we, x_unc, x_amo,
  output logic [1:0][55:0]         x_addr,
  output logic [1:0][511:0]        x_wdata,
  output logic [1:0][63:0]         x_wstrb,
  input  wire  [1:0]               x_ack,
  input  wire  [511:0]             x_rdata,
  input  wire                      x_error,
  input  wire  [1:0]               x_inv_valid,
  input  stu_pkg::line_t           x_inv_line,
  input  wire  [63:0]              x_inv_strb,     // bytes da escrita que invalidou

  output logic                     epoch_start_out, commit_out, squash_out,
  output stu_pkg::stu_stats_t      stats_out
);
  import stu_pkg::*;

  logic       joining, flush, discard, buf_soft, buf_hard, buf_over, spec_empty, comm_empty, stale;
  logic [1:0] refill;
  assign refill[MASTER] = x_ack[MASTER] && !c_we[MASTER] && !c_unc[MASTER] && !c_amo[MASTER];
  assign refill[WORKER] = c_ack[WORKER] && !c_we[WORKER] && !c_unc[WORKER] && !c_amo[WORKER];

  stu_engine #(.TARGET_LEN(TARGET_LEN), .MIN_LEN(MIN_LEN), .PRED_DEPTH(PRED_DEPTH), .READ_DEPTH(READ_DEPTH), .PRE(1'b0)) u_engine (
    .role_new_in(1'b0),
    .clk, .rst, .enable_in, .compose_en_in, .warm_en_in, .ctl_out, .sts_in, .ctx_ok_in, .refill_in(refill),
    .m_valid_in(x_inv_valid[WORKER]), .m_line_in(x_inv_line), .m_mask_in(x_inv_strb),
    .buf_joining_out(joining), .buf_commit_out(), .buf_flush_out(flush), .buf_discard_out(discard),
    .buf_soft_in(buf_soft), .buf_hard_in(buf_hard), .buf_over_in(buf_over),
    .buf_spec_empty_in(spec_empty), .buf_comm_empty_in(comm_empty), .buf_stale_in(stale),
    .epoch_start_out, .commit_out, .squash_out, .stats_out
  );

  stu_store_buffer #(.DEPTH(WRITE_DEPTH), .SOFT(WRITE_DEPTH/2), .HARD(WRITE_DEPTH-10)) u_buffer (
    .clk, .rst, .w_spec_in(sts_in[WORKER].spec), .joining_in(joining),
    .commit_in(commit_out), .squash_in(flush), .discard_in(discard),
    .c_req, .c_we, .c_unc, .c_amo, .c_addr, .c_wdata, .c_wstrb, .c_ack, .c_rdata, .c_error,
    .x_req, .x_we, .x_unc, .x_amo, .x_addr, .x_wdata, .x_wstrb, .x_ack, .x_rdata, .x_error,
    .x_inv_valid, .x_inv_line, .c_inv_valid, .c_inv_line,
    .soft_full_out(buf_soft), .hard_full_out(buf_hard), .overflow_out(buf_over),
    .spec_empty_out(spec_empty), .comm_empty_out(comm_empty), .stale_out(stale)
  );

endmodule
