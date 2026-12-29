`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_validator
 * @brief Decide squash: reúne as condições do README e aponta a causa.
 * A comparação dos strides (condição 2) chega no fim da passada VERIFY.
 * Em época L1 (warm) o resultado será descartado de qualquer forma, então erros
 * de especulação não a interrompem.
 */
module stu_validator (
  input  wire                     active_in, warm_in,
  input  wire                     violation_in,     // read-set x store do head
  input  wire                     deviation_in,     // registrador fora da classe
  input  wire                     stride_bad_in,    // VERIFY terminou com diferença
  input  wire                     s_exception_in, s_wake_in,
  input  wire                     h_trap_in, h_sync_in, h_exit_in,
  output logic                    fail_out,
  output stu_pkg::squash_cause_t  cause_out
);
  import stu_pkg::*;
  always_comb begin
    cause_out = SQ_NONE;
    if (active_in) begin
      if      (h_trap_in || s_wake_in)                   cause_out = SQ_INT;
      else if (h_sync_in)                                cause_out = SQ_SYNC;
      else if (h_exit_in)                                cause_out = SQ_EXIT;
      else if (!warm_in && violation_in)                 cause_out = SQ_MEM;
      else if (!warm_in && s_exception_in)               cause_out = SQ_EXC;
      else if (!warm_in && (deviation_in || stride_bad_in)) cause_out = SQ_REG;
    end
    fail_out = (cause_out != SQ_NONE);
  end
endmodule
