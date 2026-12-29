`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_live_in_table
 * @brief LCT: aprende a classe de cada registrador no laço e, durante a época,
 * confere cada instrução efetivada contra ela.
 *
 * Aprendizado (só o head), por registrador, desde a entrada no laço:
 *   wr    escrito            exp    lido antes de escrito na mesma iteração
 *   other acesso que não seja a redução 'op'      delta  variação na iteração
 * Classe: !wr&exp -> Invariant; wr&!other -> Reduction; wr&!exp -> Local;
 *         wr&exp com delta constante -> Stride; senão Opaque. FP não tem
 *         Reduction nem Stride. O delta usa só os SW bits baixos: um stride maior
 *         é previsto errado e o VERIFY da junção o pega.
 *
 * Conferência: a classe pode estar errada, então nada depende dela para a
 * correção. Ler no especulativo um valor que não foi enviado, usar um acumulador
 * fora de 'r = r op x' ou escrever um Invariant no head é desvio -> squash.
 */
module stu_live_in_table (
  input  wire                        clk,
  input  wire                        rst,
  input  wire                        compose_en_in,   // 0 = sem reduções (ablação)

  input  stu_pkg::commit_tap_t [stu_pkg::TW-1:0] h_tap_in,
  input  stu_pkg::commit_tap_t [stu_pkg::TW-1:0] s_tap_in,

  input  wire                        new_loop_in,
  input  wire  [stu_pkg::TW-1:0]     iter_end_in, learn_in,
  input  wire                        iter_good_in, iter_first_in, iter_second_in,

  // classes atuais
  output stu_pkg::reg_class_t [63:0] class_out,
  output stu_pkg::red_op_t    [31:0] op_out,
  output stu_pkg::stride_t    [31:0] stride_out,
  output logic                       opaque_out,      // há registrador opaco

  // época
  input  wire                        epoch_start_in, active_in,
  input  wire  [63:0]                desync_in,       // banco especulativo difere do head
  output logic [63:0]                written_out,     // escritos pelo especulativo
  output stu_pkg::reg_class_t [63:0] ep_class_out,
  output stu_pkg::red_op_t    [31:0] ep_op_out,
  output logic                       deviation_out
);
  import stu_pkg::*;

  // =====================================================================
  // Aprendizado
  // =====================================================================
  logic [63:0]      wr, exp, other, redexp;           // no laço
  logic [63:0]      it_wr, it_acc;                    // na iteração
  red_op_t [31:0]   op;
  stride_t [31:0]   delta, stride;
  logic [31:0]      sbad;

  always_comb begin
    opaque_out = 1'b0;
    for (int r = 0; r < 64; r++) begin
      logic red, e;
      red = compose_en_in && (r < 32) && wr[r] && !other[r];
      e   = exp[r] || redexp[r];
      if (r == 0)       class_out[r] = CLS_NONE;
      else if (!wr[r])  class_out[r] = e ? CLS_INVARIANT : CLS_NONE;
      else if (red)     class_out[r] = CLS_REDUCTION;
      else if (!e)      class_out[r] = CLS_LOCAL;
      else if (r < 32 && !sbad[r[4:0]]) class_out[r] = CLS_STRIDE;
      else              class_out[r] = CLS_OPAQUE;
      if (class_out[r] == CLS_OPAQUE) opaque_out = 1'b1;
    end
  end
  assign op_out     = op;
  assign stride_out = stride;

  // o aprendizado trabalha um ciclo depois do detector de laços
  commit_tap_t [TW-1:0] l_tap;
  logic [TW-1:0]        l_end, l_learn;
  logic                 l_new;
  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin l_tap <= '0; l_end <= '0; l_learn <= '0; l_new <= 1'b0; end
    else begin l_tap <= h_tap_in; l_end <= iter_end_in; l_learn <= learn_in; l_new <= new_loop_in; end
  end

  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      wr <= '0; exp <= '0; other <= '0; redexp <= '0; it_wr <= '0; it_acc <= '0;
      op <= '0;
    end else begin
      logic [63:0] v_wr, v_exp, v_oth, v_rx, i_wr, i_acc;
      red_op_t [31:0] v_op;
      v_wr = wr; v_exp = exp; v_oth = other; v_rx = redexp; i_wr = it_wr; i_acc = it_acc; v_op = op;
      for (int s = 0; s < TW; s++) begin
        commit_tap_t t;
        ridx_t [2:0] r; logic [2:0] ren; ridx_t rd; logic red;
        t   = l_tap[s];
        r   = {{1'b1, t.rs3}, {t.rs2_fp, t.rs2}, {t.rs1_fp, t.rs1}};
        ren = {t.rs3_en, t.rs2_en, t.rs1_en};
        rd  = {t.rd_fp, t.rd};
        red = (t.red != RED_NONE);
        if (l_learn[s]) begin
          for (int k = 0; k < 3; k++) if (ren[k]) begin
            if (red && r[k] == rd) begin
              if (!i_wr[rd] || i_acc[rd]) v_rx[rd] = 1'b1;
            end else begin
              v_oth[r[k]] = 1'b1;
              if (!i_wr[r[k]] || i_acc[r[k]]) v_exp[r[k]] = 1'b1;
            end
          end
          if (t.rd_en) begin
            if (red) begin
              if (v_op[t.rd] != RED_NONE && v_op[t.rd] != t.red) v_oth[rd] = 1'b1;
              v_op[t.rd] = t.red;
              i_acc[rd]  = i_acc[rd] || !i_wr[rd];
            end else begin
              v_oth[rd] = 1'b1;
              i_acc[rd] = 1'b0;
            end
            v_wr[rd] = 1'b1; i_wr[rd] = 1'b1;
          end
        end
        if (l_end[s]) begin
          i_wr = '0; i_acc = '0;
          if (l_new) begin v_wr = '0; v_exp = '0; v_oth = '0; v_rx = '0; v_op = '0; end
        end
      end
      wr <= v_wr; exp <= v_exp; other <= v_oth; redexp <= v_rx; it_wr <= i_wr; it_acc <= i_acc; op <= v_op;
    end
  end

  // Strides, no mesmo ciclo das outras classes. Há no máximo uma fronteira por
  // ciclo; 'pre' são as parcelas até ela, 'pos' as seguintes.
  logic [TW-1:0]           q_wr, q_pre;
  logic [TW-1:0][4:0]      q_rd;
  stride_t [TW-1:0]        q_df;
  logic                    q_end, q_good, q_first, q_second, q_new;
  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      q_wr <= '0; q_pre <= '0; q_rd <= '0; q_df <= '0;
      q_end <= 1'b0; q_good <= 1'b0; q_first <= 1'b0; q_second <= 1'b0; q_new <= 1'b0;
    end else begin
      for (int s = 0; s < TW; s++) begin
        q_wr[s]  <= h_tap_in[s].valid && h_tap_in[s].rd_en && !h_tap_in[s].rd_fp;
        q_rd[s]  <= h_tap_in[s].rd;
        q_df[s]  <= h_tap_in[s].rd_val - h_tap_in[s].rd_old;
        q_pre[s] <= |(iter_end_in >> s);
      end
      q_end <= |iter_end_in; q_good <= iter_good_in; q_first <= iter_first_in; q_second <= iter_second_in;
      q_new <= new_loop_in;
    end
  end

  assign delta[0] = '0;
  assign stride[0] = '0;
  assign sbad[0] = 1'b0;
  for (genvar q = 1; q < 32; q++) begin : g_stride
    logic    hit;
    stride_t pre, pos;
    always_comb begin
      pre = delta[q]; pos = '0; hit = 1'b0;
      for (int s = 0; s < TW; s++)
        if (q_wr[s] && q_rd[s] == 5'(q)) begin
          hit = 1'b1;
          if (!q_end || q_pre[s]) pre = pre + q_df[s]; else pos = pos + q_df[s];
        end
    end
    always_ff @(posedge clk or posedge rst)
      if (rst)               delta[q] <= '0;
      else if (q_end || hit) delta[q] <= q_end ? pos : pre;
    always_ff @(posedge clk or posedge rst)
      if (rst)                  stride[q] <= '0;
      else if (q_end && q_good) stride[q] <= pre;
    // a 1ª iteração de cada entrada só mede (vale o que já se sabia do laço), a 2ª
    // recomeça a contagem e as outras confirmam
    always_ff @(posedge clk or posedge rst)
      if (rst)                              sbad[q] <= 1'b0;
      else if (q_end && q_new)              sbad[q] <= 1'b0;
      else if (q_end && q_good && !q_first) sbad[q] <= (sbad[q] && !q_second) || pre != stride[q];
  end

  // =====================================================================
  // Conferência durante a época
  // =====================================================================
  reg_class_t [63:0] ec;
  red_op_t    [31:0] eo;
  logic [63:0]       s_wr, s_exp, h_wr, avail;        // avail: valor inicial correto no especulativo
  logic [63:0]       s_wr_n, s_exp_n, h_wr_n;
  logic              dev, dev_n;
  assign ep_class_out = ec;
  assign ep_op_out    = eo;
  assign written_out  = s_wr;

  always_comb begin
    s_wr_n = s_wr; s_exp_n = s_exp; h_wr_n = h_wr; dev_n = dev;
    for (int c = 0; c < 2; c++)
      for (int s = 0; s < TW; s++) begin
        commit_tap_t t;
        ridx_t [2:0] r; logic [2:0] ren; ridx_t rd; logic red;
        t   = (c == WORKER) ? s_tap_in[s] : h_tap_in[s];
        r   = {{1'b1, t.rs3}, {t.rs2_fp, t.rs2}, {t.rs1_fp, t.rs1}};
        ren = {t.rs3_en, t.rs2_en, t.rs1_en};
        rd  = {t.rd_fp, t.rd};
        red = !t.rd_fp && ec[rd] == CLS_REDUCTION && t.red != RED_NONE && t.red == eo[t.rd];
        if (t.valid && active_in) begin
          for (int k = 0; k < 3; k++)
            if (ren[k] && r[k] != '0 && !(red && r[k] == rd)) begin
              if (ec[r[k]] == CLS_REDUCTION) dev_n = 1'b1;
              if (c == WORKER && !s_wr_n[r[k]]) begin
                s_exp_n[r[k]] = 1'b1;
                if (!avail[r[k]]) dev_n = 1'b1;
              end
            end
          if (t.rd_en) begin
            if (ec[rd] == CLS_REDUCTION && !red)               dev_n = 1'b1;
            if (c == MASTER && ec[rd] == CLS_INVARIANT)        dev_n = 1'b1;
            if (c == WORKER) s_wr_n[rd] = 1'b1; else h_wr_n[rd] = 1'b1;
          end
        end
      end
  end

  logic [63:0] is_stride;
  always_comb for (int r = 0; r < 64; r++) is_stride[r] = (ec[r] == CLS_STRIDE);
  // rede de segurança: valor inicial lido e depois mudado pelo head sem ser stride
  assign deviation_out = dev || |(s_exp & h_wr & ~is_stride);

  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      ec <= '0; eo <= '0; s_wr <= '0; s_exp <= '0; h_wr <= '0; avail <= '0; dev <= 1'b0;
    end else if (epoch_start_in) begin
      ec <= class_out; eo <= op; s_wr <= '0; s_exp <= '0; h_wr <= '0; dev <= 1'b0;
      for (int r = 0; r < 64; r++)
        avail[r] <= (class_out[r] == CLS_INVARIANT) || (class_out[r] == CLS_STRIDE) ||
                    (class_out[r] == CLS_NONE && !desync_in[r]);
    end else if (active_in) begin
      s_wr <= s_wr_n; s_exp <= s_exp_n; h_wr <= h_wr_n; dev <= dev_n;
    end
  end

endmodule
