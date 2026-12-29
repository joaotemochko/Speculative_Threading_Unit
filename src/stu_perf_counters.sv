`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_perf_counters
 * @brief Eventos necessários para medir o ganho (seção Evaluation do README).
 */
module stu_perf_counters (
  input  wire                      clk,
  input  wire                      rst,
  input  wire                      fork_in, warm_in, commit_in, squash_in,
  input  stu_pkg::squash_cause_t   cause_in,
  input  wire  [15:0]              s_count_in,
  input  wire                      l0_loop_in, opaque_loop_in, unprofitable_in,
  input  wire  [1:0]               sent_in, merged_in,
  input  wire                      cyc_fork_in, cyc_commit_in, cyc_par_in,
  input  wire                      s_refill_in,
  output stu_pkg::stu_stats_t      stats_out
);
  import stu_pkg::*;
  stu_stats_t  s;
  logic [15:0] refills;
  assign stats_out = s;
  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin s <= '0; refills <= '0; end
    else begin
      if (fork_in && warm_in)  s.forks_l1 <= s.forks_l1 + 1'b1;
      if (fork_in && !warm_in) s.forks_l2 <= s.forks_l2 + 1'b1;
      refills <= fork_in ? '0 : refills + 16'(s_refill_in);
      if (commit_in) begin
        s.commits      <= s.commits + 1'b1;
        s.spec_instr   <= s.spec_instr + 32'(s_count_in);
        s.miss_avoided <= s.miss_avoided + 32'(refills);
      end
      if (squash_in) begin
        s.disc_instr <= s.disc_instr + 32'(s_count_in);
        case (cause_in)
          SQ_MEM:  s.sq_mem  <= s.sq_mem  + 1'b1;
          SQ_REG:  s.sq_reg  <= s.sq_reg  + 1'b1;
          SQ_EXIT: s.sq_exit <= s.sq_exit + 1'b1;
          SQ_EXC:  s.sq_exc  <= s.sq_exc  + 1'b1;
          SQ_SYNC: s.sq_sync <= s.sq_sync + 1'b1;
          SQ_INT:  s.sq_int  <= s.sq_int  + 1'b1;
          default: ;
        endcase
      end
      s.l0_loops     <= s.l0_loops     + 32'(l0_loop_in);
      s.opaque_loops <= s.opaque_loops + 32'(opaque_loop_in);
      s.unprofitable <= s.unprofitable + 32'(unprofitable_in);
      s.regs_sent    <= s.regs_sent    + 32'(sent_in[0]) + 32'(sent_in[1]);
      s.merges       <= s.merges       + 32'(merged_in[0]) + 32'(merged_in[1]);
      s.cyc_fork     <= s.cyc_fork     + 32'(cyc_fork_in);
      s.cyc_commit   <= s.cyc_commit   + 32'(cyc_commit_in);
      s.cyc_par      <= s.cyc_par      + 32'(cyc_par_in);
    end
  end
endmodule
