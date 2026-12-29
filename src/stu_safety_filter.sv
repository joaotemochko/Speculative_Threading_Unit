`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_safety_filter
 * @brief Marca instruções que nunca podem ser especuladas (FENCE, AMO, SYSTEM).
 * Um laço que contenha qualquer uma delas fica em L0. Entende RVC (C.EBREAK).
 */
module stu_safety_filter (
  input  stu_pkg::instr_t instr_in,
  input  wire             valid_in,
  output logic            unsafe_out
);
  localparam logic [6:0] OPCODE_SYSTEM = 7'b1110011;
  localparam logic [6:0] OPCODE_FENCE  = 7'b0001111;
  localparam logic [6:0] OPCODE_AMO    = 7'b0101111;

  assign unsafe_out = valid_in && (instr_in[6:0] == OPCODE_SYSTEM || instr_in[6:0] == OPCODE_FENCE ||
                                   instr_in[6:0] == OPCODE_AMO || instr_in == 32'h0000_9002);

endmodule
