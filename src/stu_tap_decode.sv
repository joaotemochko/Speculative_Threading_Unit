`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_tap_decode
 * @brief Completa o tap de uma instrução efetivada a partir dos 32 bits dela, para
 * núcleos que não guardam a decodificação no ROB (instruções RVC já expandidas).
 */
module stu_tap_decode (
  input  wire                    valid_in, rd_en_in, rd_fp_in,
  input  stu_pkg::addr_t         pc_in, npc_in,
  input  stu_pkg::instr_t        instr_in,
  input  wire [stu_pkg::SW-1:0]  rd_val_in, rd_old_in,
  output stu_pkg::commit_tap_t   tap_out
);
  import stu_pkg::*;
  logic [6:0] op;
  logic [2:0] f3;
  logic [4:0] f5, rd, rs1, rs2;
  logic       is_op, is_opi, l, r, fp_op, fma, x1;
  always_comb begin
    op = instr_in[6:0]; f3 = instr_in[14:12]; f5 = instr_in[31:27];
    rd = instr_in[11:7]; rs1 = instr_in[19:15]; rs2 = instr_in[24:20];
    tap_out = '0;
    tap_out.valid  = valid_in;
    tap_out.pc     = pc_in;   tap_out.npc    = npc_in;  tap_out.instr = instr_in;
    tap_out.rd_en  = rd_en_in; tap_out.rd_fp = rd_fp_in; tap_out.rd   = rd;
    tap_out.rd_val = rd_val_in; tap_out.rd_old = rd_old_in;
    tap_out.rs1 = rs1; tap_out.rs2 = rs2; tap_out.rs3 = instr_in[31:27];
    tap_out.loop_cf = (op == 7'h63) || (op == 7'h6F && rd == 5'd0);
    is_op  = (op == 7'h33) || (op == 7'h3B);
    is_opi = (op == 7'h13) || (op == 7'h1B);
    fp_op  = (op == 7'h53);
    fma    = (op == 7'h43) || (op == 7'h47) || (op == 7'h4B) || (op == 7'h4F);
    // FMV/FCVT de inteiro têm rs1 inteiro; FCVT, FMV, FCLASS e FSQRT não têm rs2
    x1     = fp_op && (f5 == 5'h1A || f5 == 5'h1E);
    tap_out.rs1_en = is_op || is_opi || fp_op || fma || op == 7'h03 || op == 7'h07 || op == 7'h23 || op == 7'h27 ||
                     op == 7'h63 || op == 7'h67 || op == 7'h2F || (op == 7'h73 && f3 != '0 && !f3[2]);
    tap_out.rs1_fp = fma || (fp_op && !x1);
    tap_out.rs2_en = is_op || fma || op == 7'h23 || op == 7'h27 || op == 7'h63 || op == 7'h2F ||
                     (fp_op && !(f5 == 5'h08 || f5 == 5'h0B || f5[4:3] == 2'b11));
    tap_out.rs2_fp = fma || fp_op || op == 7'h27;
    tap_out.rs3_en = fma;
    if (!tap_out.rs1_fp && rs1 == 5'd0) tap_out.rs1_en = 1'b0;
    if (!tap_out.rs2_fp && rs2 == 5'd0) tap_out.rs2_en = 1'b0;
    // rd = rd op x
    l = (rs1 == rd) && !(is_op && rs2 == rd);
    r = (rs1 != rd) && is_op && (rs2 == rd);
    if (rd_en_in && !rd_fp_in && rd != 5'd0) begin
      if (is_opi) begin
        if (f3 == 3'd0 && l)              tap_out.red = op[3] ? RED_ADDW : RED_ADD;
        if (op == 7'h13 && l && f3 == 3'd4) tap_out.red = RED_XOR;
        if (op == 7'h13 && l && f3 == 3'd6) tap_out.red = RED_OR;
        if (op == 7'h13 && l && f3 == 3'd7) tap_out.red = RED_AND;
      end else if (is_op && (instr_in[31:25] == 7'h00 || (instr_in[31:25] == 7'h20 && f3 == 3'd0))) begin
        if (f3 == 3'd0 && (l || (r && !instr_in[30]))) tap_out.red = op[3] ? RED_ADDW : RED_ADD;
        if (op == 7'h33 && (l || r) && f3 == 3'd4) tap_out.red = RED_XOR;
        if (op == 7'h33 && (l || r) && f3 == 3'd6) tap_out.red = RED_OR;
        if (op == 7'h33 && (l || r) && f3 == 3'd7) tap_out.red = RED_AND;
      end
    end
  end
endmodule
