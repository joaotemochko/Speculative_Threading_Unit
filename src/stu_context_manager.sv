`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_context_manager
 * @brief Envia o contexto por classe no fork e compõe os registradores no commit.
 *
 * Passadas de 2 registradores por ciclo, com o(s) núcleo(s) congelado(s):
 *   VERIFY  todo Stride tem que ter valor final do head == valor previsto.
 *   COPY    na junção calcula o valor final F e o escreve no head:
 *             Reduction -> r_head op r_spec;  outro escrito -> r_spec;  senão r_head.
 *           No fork escreve no especulativo:
 *             Stride -> F + K*stride;  Reduction -> identidade;  Invariant -> F.
 *           Junção e novo fork cabem na mesma passada.
 *   SNAP    fim da pré-rolagem: guarda, para o VERIFY, os Stride e Opaque com que o
 *             especulativo vai começar e zera os acumuladores. O head segue rodando.
 * Só trafega o que saiu de sincronia: um Invariant é enviado uma vez por entrada
 * no laço. Com compose_en=0 copia o banco inteiro (ablação do README).
 */
module stu_context_manager (
  input  wire                        clk,
  input  wire                        rst,
  input  wire                        compose_en_in,
  input  stu_pkg::commit_tap_t [stu_pkg::TW-1:0] h_tap_in,
  input  stu_pkg::commit_tap_t [stu_pkg::TW-1:0] s_tap_in,

  input  wire                        bank_clr_in,              // banco especulativo recém-criado
  input  wire                        verify_start_in, copy_start_in, snap_start_in,
  input  wire                        pre_in,                   // o próximo fork / a época atual tem pré-rolagem
  input  wire                        copy_join_in, copy_fork_in,
  input  wire  [stu_pkg::NW-1:0]     k_in,                     // iterações do head na próxima época
  output logic                       busy_out, verify_ok_out,
  output logic [63:0]                desync_out,
  output logic [1:0]                 sent_out, merged_out,     // contagem por ciclo

  input  stu_pkg::reg_class_t [63:0] class_in,                 // para o próximo fork
  input  stu_pkg::red_op_t    [31:0] op_in,
  input  stu_pkg::stride_t    [31:0] stride_in,
  input  stu_pkg::reg_class_t [63:0] ep_class_in,              // da época que termina
  input  stu_pkg::red_op_t    [31:0] ep_op_in,
  input  wire  [63:0]                written_in, exposed_in,

  output stu_pkg::ridx_t [1:0]       rf_ra_out,
  input  stu_pkg::reg_t  [1:0]       h_rd_in, s_rd_in,
  output logic [1:0]                 h_we_out, s_we_out,
  output stu_pkg::ridx_t [1:0]       rf_wa_out,
  output stu_pkg::reg_t  [1:0]       h_wd_out, s_wd_out
);
  import stu_pkg::*;

  // [0:31] inteiros; [32:43] fs0-fs11, os únicos FP que podem ser Stride (de passo 0)
  localparam int NP = 32 + NFS;
  function automatic logic [5:0] pix(input ridx_t r); pix = r[5] ? {2'b10, fs_idx(r)} : r; endfunction
  function automatic logic       pok(input ridx_t r); pok = !r[5] || is_fs(r); endfunction
  reg_t        pred [NP];
  logic [63:0] desync, todo, todo_n;
  logic        is_verify, is_join, is_fork, is_snap;
  logic  [1:0] p_we;                          // valor inicial a conferir
  assign desync_out = desync;

  for (genvar r = 0; r < NP; r++) begin : g_pred
    logic [1:0] we;
    assign we = {p_we[1] && pok(rf_wa_out[1]) && pix(rf_wa_out[1]) == 6'(r), p_we[0] && pok(rf_wa_out[0]) && pix(rf_wa_out[0]) == 6'(r)};
    always_ff @(posedge clk) if (|we) pred[r] <= we[1] ? s_wd_out[1] : s_wd_out[0];
  end

  logic [63:0] send, stride_set, snap_set;
  always_comb
    for (int r = 0; r < 64; r++) begin
      stride_set[r] = (ep_class_in[r] == CLS_STRIDE) || (pre_in && r < 32 && ep_class_in[r] == CLS_OPAQUE && exposed_in[r]);
      snap_set[r]   = (r < 32) && (ep_class_in[r] == CLS_STRIDE || ep_class_in[r] == CLS_OPAQUE || ep_class_in[r] == CLS_REDUCTION);
      case (class_in[r])
        CLS_INVARIANT:           send[r] = desync[r];
        CLS_STRIDE, CLS_OPAQUE:  send[r] = desync[r] || (r < 32 && stride_in[r[4:0]] != '0);
        CLS_REDUCTION:           send[r] = 1'b1;
        default:                 send[r] = 1'b0;
      endcase
      if (!compose_en_in) send[r] = (r != 0);
    end

  // 2 registradores por ciclo: o menor e o maior pendentes
  logic  [1:0] pick_v, p_v;
  ridx_t [1:0] pick, p_r;
  always_comb begin
    pick = '0;
    for (int r = 63; r >= 0; r--) if (todo[r]) pick[0] = ridx_t'(r);
    for (int r = 0; r < 64; r++)  if (todo[r]) pick[1] = ridx_t'(r);
    pick_v[0] = (todo != '0);
    pick_v[1] = (todo != '0) && (pick[1] != pick[0]);
    todo_n = todo;
    for (int r = 0; r < 64; r++) if (pick[0] == ridx_t'(r) || pick[1] == ridx_t'(r)) todo_n[r] = 1'b0;
  end
  assign rf_ra_out = p_r;

  logic  [1:0] q_v, bad;
  ridx_t [1:0] q_r;
  reg_t  [1:0] q_h, q_s, fin, nxt;
  // 4 estágios: escolha (p) -> leitura (q) -> valor final e parcela do stride (w) -> soma e escrita
  logic  [1:0] w_v, w_hwe, w_red;
  ridx_t [1:0] w_r;
  reg_t  [1:0] w_fin, w_base, w_inc, base, inc;
  always_ff @(posedge clk or posedge rst)
    if (rst) begin
      w_v <= '0; w_hwe <= '0; w_red <= '0; w_r <= '0; w_fin <= '0; w_base <= '0; w_inc <= '0;
    end else begin
      w_r <= q_r; w_fin <= fin; w_base <= base; w_inc <= inc;
      for (int p = 0; p < 2; p++) begin
        w_v[p]   <= q_v[p] && !is_verify;
        w_red[p] <= (ep_class_in[q_r[p]] == CLS_REDUCTION);
        w_hwe[p] <= q_v[p] && !is_verify && is_join && written_in[q_r[p]];
      end
    end
  for (genvar p = 0; p < 2; p++) begin : g_w
    assign nxt[p] = w_base[p] + w_inc[p];
  end
  logic signed [1:0][SW+NW:0] prod;           // K * stride
  always_comb for (int p = 0; p < 2; p++) prod[p] = $signed(stride_in[q_r[p][4:0]]) * $signed({1'b0, k_in});
  assign rf_wa_out = w_r;
  assign h_wd_out  = w_fin;
  assign s_wd_out  = nxt;
  assign h_we_out  = w_hwe;
  assign s_we_out  = is_snap ? (w_v & w_red) : w_v;
  assign p_we      = w_v;
  assign busy_out  = (todo != '0) || (p_v != '0) || (q_v != '0) || (w_v != '0);

  always_comb
    for (int p = 0; p < 2; p++) begin
      logic [4:0] i; logic xr;
      i  = q_r[p][4:0];
      xr = !q_r[p][5];
      merged_out[p] = 1'b0;
      sent_out[p]   = 1'b0;
      fin[p] = q_h[p];
      if (is_join && written_in[q_r[p]]) begin
        fin[p] = q_s[p];
        if (ep_class_in[q_r[p]] == CLS_REDUCTION) begin
          fin[p] = red_merge(ep_op_in[i], q_h[p], q_s[p]);
          merged_out[p] = q_v[p] && !is_verify;
        end
      end
      base[p] = fin[p]; inc[p] = '0;
      if (is_fork) begin
        case (class_in[q_r[p]])
          CLS_STRIDE, CLS_OPAQUE: if (xr && !(pre_in && class_in[q_r[p]] == CLS_OPAQUE)) inc[p] = {{(REG_WIDTH-SW-NW-1){prod[p][SW+NW]}}, prod[p]};
          CLS_REDUCTION:          base[p] = red_identity(op_in[i]);
          default: ;
        endcase
        sent_out[p] = q_v[p] && !is_verify && (!compose_en_in || class_in[q_r[p]] == CLS_INVARIANT ||
                                               class_in[q_r[p]] == CLS_STRIDE || class_in[q_r[p]] == CLS_OPAQUE);
      end
      if (is_snap) base[p] = (ep_class_in[q_r[p]] == CLS_REDUCTION) ? red_identity(ep_op_in[i]) : q_s[p];
      bad[p]      = q_v[p] && is_verify && (q_h[p] != pred[pix(q_r[p])]);
    end

  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      desync <= {{63{1'b1}}, 1'b0}; todo <= '0;
      is_verify <= 1'b0; is_join <= 1'b0; is_fork <= 1'b0; is_snap <= 1'b0;
      p_v <= '0; p_r <= '0; q_v <= '0; q_r <= '0; q_h <= '0; q_s <= '0; verify_ok_out <= 1'b0;
    end else begin
      p_v <= pick_v; p_r <= pick; q_v <= p_v; q_r <= p_r; q_h <= h_rd_in; q_s <= s_rd_in;
      todo <= todo_n;
      if (|bad) verify_ok_out <= 1'b0;
      if (verify_start_in) begin
        is_verify <= 1'b1; is_snap <= 1'b0; verify_ok_out <= 1'b1; todo <= stride_set;
      end
      if (copy_start_in) begin
        is_verify <= 1'b0; is_snap <= 1'b0; is_join <= copy_join_in; is_fork <= copy_fork_in;
        todo <= (copy_join_in ? written_in : 64'd0) | (copy_fork_in ? send : 64'd0);
      end
      if (snap_start_in) begin
        is_verify <= 1'b0; is_snap <= 1'b1; is_join <= 1'b0; is_fork <= 1'b0;
        todo <= snap_set;
      end
      for (int p = 0; p < 2; p++)
        if (s_we_out[p]) begin
          desync[w_r[p]] <= is_snap || (nxt[p] != w_fin[p]);
        end
      for (int s = 0; s < TW; s++) begin
        if (h_tap_in[s].valid && h_tap_in[s].rd_en) desync[{h_tap_in[s].rd_fp, h_tap_in[s].rd}] <= 1'b1;
        if (s_tap_in[s].valid && s_tap_in[s].rd_en) desync[{s_tap_in[s].rd_fp, s_tap_in[s].rd}] <= 1'b1;
      end
      if (bank_clr_in) desync <= {{63{1'b1}}, 1'b0};
    end
  end

endmodule
