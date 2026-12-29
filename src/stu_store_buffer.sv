`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_store_buffer
 * @brief O "Cofre": retém as escritas do worker até o veredito.
 *
 * Fica entre as portas de dados dos dois núcleos e a interconexão. Cada entrada
 * é uma linha de 64 B com máscara de bytes:
 *   SPEC : escrita especulativa; só o próprio worker a enxerga.
 *   COMM : época aceita; já é estado arquitetural (todos enxergam) e é drenada
 *          para a memória em segundo plano, sem parar o mestre.
 * COMMIT = SPEC -> COMM em 1 ciclo. SQUASH = descarta SPEC e invalida essas
 * linhas na L1D do worker. Refills recebem por cima os bytes pendentes.
 */
module stu_store_buffer #(
  parameter int DEPTH = 32,
  parameter int SOFT  = 16,
  parameter int HARD  = 22       // folga >= profundidade do store buffer do núcleo
)(
  input  wire                 clk,
  input  wire                 rst,

  input  wire                 w_spec_in,       // worker em modo especulativo
  input  wire                 joining_in,      // mestre parado na junção
  input  wire                 commit_in,
  input  wire                 squash_in,
  input  wire                 discard_in,      // época perdida: escrita que não couber é descartada

  // portas dos núcleos
  input  wire  [1:0]          c_req, c_we, c_unc, c_amo,
  input  wire  [1:0][55:0]    c_addr,
  input  wire  [1:0][511:0]   c_wdata,
  input  wire  [1:0][63:0]    c_wstrb,
  output logic [1:0]          c_ack,
  output logic [1:0][511:0]   c_rdata,
  output logic [1:0]          c_error,

  // portas da interconexão
  output logic [1:0]          x_req, x_we, x_unc, x_amo,
  output logic [1:0][55:0]    x_addr,
  output logic [1:0][511:0]   x_wdata,
  output logic [1:0][63:0]    x_wstrb,
  input  wire  [1:0]          x_ack,
  input  wire  [511:0]        x_rdata,
  input  wire                 x_error,

  // invalidações da interconexão -> L1D dos núcleos
  input  wire  [1:0]          x_inv_valid,
  input  stu_pkg::line_t      x_inv_line,
  output logic [1:0]          c_inv_valid,
  output stu_pkg::line_t [1:0] c_inv_line,

  output logic                soft_full_out,
  output logic                hard_full_out,
  output logic                overflow_out,    // escrita sem lugar: a época não pode ser aceita
  output logic                spec_empty_out,
  output logic                comm_empty_out,
  output logic                stale_out        // L1D do mestre ainda pode ter linha antiga
);
  import stu_pkg::*;
  localparam int IW = $clog2(DEPTH);

  typedef enum logic [1:0] { E_FREE, E_SPEC, E_COMM } est_t;
  est_t              st    [DEPTH];
  line_t             tag   [DEPTH];
  logic [511:0]      data  [DEPTH];
  logic [63:0]       strb  [DEPTH];
  logic [DEPTH-1:0]  stale;          // mestre pode ter cópia antiga na L1D
  logic [DEPTH-1:0]  seen;           // já invalidada uma vez (evita pingue-pongue)
  logic              squashing;

  // ---------------- buscas ----------------
  // Vetores um bit por entrada; o primeiro livre/pendente sai de v & -v, em árvore.
  function automatic logic [DEPTH-1:0] first(input logic [DEPTH-1:0] v);
    return v & (~v + 1'b1);
  endfunction
  function automatic logic [IW-1:0] enc(input logic [DEPTH-1:0] v);
    enc = '0;
    for (int e = 0; e < DEPTH; e++) enc = enc | (IW'(e) & {IW{v[e]}});
  endfunction

  logic [DEPTH-1:0]    v_free, v_spec, v_comm, v_minv, w_oh, w_sel;
  logic [1:0]          comm_hit;
  logic                w_hit, free_v, comm_v, spec_v, minv_v;
  logic [IW-1:0]       comm_i, spec_i, minv_i;
  logic [IW:0]         n_spec;
  always_comb begin
    comm_hit = '0; n_spec = '0;
    for (int e = 0; e < DEPTH; e++) begin
      v_free[e] = (st[e] == E_FREE);
      v_spec[e] = (st[e] == E_SPEC);
      v_comm[e] = (st[e] == E_COMM);
      v_minv[e] = !v_free[e] && stale[e] && (!seen[e] || joining_in);
      w_oh[e]   = v_spec[e] && tag[e] == c_addr[WORKER][55:6];
      for (int c = 0; c < 2; c++) comm_hit[c] = comm_hit[c] | (v_comm[e] && tag[e] == c_addr[c][55:6]);
      n_spec = n_spec + (IW+1)'(v_spec[e]);
    end
    free_v = |v_free; comm_v = |v_comm; spec_v = |v_spec; minv_v = |v_minv; w_hit = |w_oh;
    comm_i = enc(first(v_comm)); spec_i = enc(first(v_spec)); minv_i = enc(first(v_minv));
    w_sel  = w_hit ? w_oh : first(v_free);             // entrada que recebe a escrita do worker
  end

  assign spec_empty_out = !spec_v && !squashing;
  assign comm_empty_out = !comm_v;
  always_comb begin
    stale_out = 1'b0;
    for (int e = 0; e < DEPTH; e++) if (st[e] != E_FREE && stale[e]) stale_out = 1'b1;
  end

  // ---------------- roteamento das portas ----------------
  // refill cacheável passa sempre; escrita espera a linha COMM igual ser
  // drenada; MMIO e atômicos esperam o buffer inteiro (ordem dos efeitos).
  logic [1:0]    pass;
  logic          absorb, absorb_ok, over, toss;
  logic          drain, drain_go;
  logic [IW-1:0] drain_i;
  always_comb begin
    absorb    = w_spec_in && c_req[WORKER] && c_we[WORKER];
    absorb_ok = absorb && (w_hit || free_v);
    over      = absorb && !absorb_ok && !comm_v;
    toss      = over && discard_in && !x_inv_valid[WORKER];   // a L1D perde a linha junto
    for (int c = 0; c < 2; c++) begin
      logic rd;
      rd      = !c_we[c] && !c_unc[c] && !c_amo[c];
      pass[c] = c_req[c] && (rd || ((c_unc[c] || c_amo[c]) ? !comm_v : !comm_hit[c]));
    end
    if (w_spec_in && c_we[WORKER]) pass[WORKER] = 1'b0;
    // a drenagem toma a porta no ciclo seguinte à decisão, sem depender de c_addr
    drain_go = !drain && !pass[WORKER] && comm_v;

    for (int c = 0; c < 2; c++) begin
      x_req[c]   = pass[c];
      x_we[c]    = c_we[c];
      x_unc[c]   = c_unc[c];
      x_amo[c]   = c_amo[c];
      x_addr[c]  = c_addr[c];
      x_wdata[c] = c_wdata[c];
      x_wstrb[c] = c_wstrb[c];
      c_ack[c]   = x_ack[c];
      c_error[c] = x_error;
    end
    if (drain) begin
      x_req[WORKER]   = 1'b1;
      x_we[WORKER]    = 1'b1;
      x_unc[WORKER]   = 1'b0;
      x_amo[WORKER]   = 1'b0;
      x_addr[WORKER]  = {tag[drain_i], 6'b0};
      x_wdata[WORKER] = wc_d;
      x_wstrb[WORKER] = wc_b;
      c_ack[WORKER]   = 1'b0;
    end
    if (absorb) begin
      c_ack[WORKER]   = absorb_ok || toss;
      c_error[WORKER] = 1'b0;
    end
  end

  // registrados: vão direto para o controle do núcleo, e as margens cobrem o ciclo a mais
  always_ff @(posedge clk or posedge rst)
    if (rst) begin soft_full_out <= 1'b0; hard_full_out <= 1'b0; overflow_out <= 1'b0; end
    else begin
      soft_full_out <= n_spec >= (IW+1)'(SOFT);
      hard_full_out <= n_spec >= (IW+1)'(HARD);
      overflow_out  <= over;
    end

  // ---------------- leitura das entradas ----------------
  // Há no máximo uma entrada COMM e uma SPEC por linha, então a seleção é AND-OR. O
  // refill recebe os bytes pendentes por cima (SPEC vence COMM). A leitura do worker
  // serve também à drenagem: as duas nunca usam a porta ao mesmo tempo.
  // O barramento mantém o endereço até o ack, que nunca vem no ciclo do pedido: a
  // comparação parte do endereço registrado.
  logic [DEPTH-1:0]      h_sel, wc_sel, ws_sel;
  logic [1:0][49:0]      line_q;
  always_ff @(posedge clk or posedge rst)
    if (rst) line_q <= '0;
    else for (int c = 0; c < 2; c++) if (c_req[c]) line_q[c] <= c_addr[c][55:6];
`ifndef SYNTHESIS
  always_ff @(posedge clk)
    if (!rst) for (int c = 0; c < 2; c++)
      if (c_ack[c] && !c_we[c] && line_q[c] != c_addr[c][55:6]) $fatal(1, "STU: ack no ciclo do pedido");
  // o hart do worker enxerga as escritas aceitas antes dos outros: só volta sem nenhuma pendente
  always_ff @(posedge clk)
    if (!rst && comm_v && !w_spec_in) $fatal(1, "STU: worker devolvido com escritas pendentes");
`endif
  logic [63:0]           h_b, wc_b, ws_b;
  logic [511:0]          h_d, wc_d, ws_d;
  always_comb begin
    for (int e = 0; e < DEPTH; e++) begin
      h_sel[e]  = (st[e] == E_COMM) && tag[e] == line_q[MASTER];
      wc_sel[e] = drain ? (drain_i == IW'(e)) : ((st[e] == E_COMM) && tag[e] == line_q[WORKER]);
      ws_sel[e] = (st[e] == E_SPEC) && tag[e] == line_q[WORKER];
    end
    h_b = '0; wc_b = '0; ws_b = '0; h_d = '0; wc_d = '0; ws_d = '0;
    for (int e = 0; e < DEPTH; e++) begin
      h_b  |= strb[e] & {64{h_sel[e]}};   h_d  |= data[e] & {512{h_sel[e]}};
      wc_b |= strb[e] & {64{wc_sel[e]}};  wc_d |= data[e] & {512{wc_sel[e]}};
      ws_b |= strb[e] & {64{ws_sel[e]}};  ws_d |= data[e] & {512{ws_sel[e]}};
    end
    for (int b = 0; b < 64; b++) begin
      c_rdata[MASTER][b*8 +: 8] = (h_b[b] && !c_unc[MASTER] && !c_amo[MASTER]) ? h_d[b*8 +: 8] : x_rdata[b*8 +: 8];
      c_rdata[WORKER][b*8 +: 8] = (c_unc[WORKER] || c_amo[WORKER]) ? x_rdata[b*8 +: 8] :
                                  ws_b[b] ? ws_d[b*8 +: 8] : wc_b[b] ? wc_d[b*8 +: 8] : x_rdata[b*8 +: 8];
    end
  end

  // ---------------- invalidações ----------------
  // A drenagem usa a porta do worker; a L1D do mestre já está coerente com o
  // valor drenado, então essa invalidação é suprimida.
  logic minv_fire, winv_fire;
  always_comb begin
    c_inv_valid    = x_inv_valid;
    c_inv_line[0]  = x_inv_line;
    c_inv_line[1]  = x_inv_line;
    if (drain && x_inv_valid[MASTER] && !x_inv_valid[WORKER]) c_inv_valid[MASTER] = 1'b0;
    minv_fire = minv_v && !x_inv_valid[MASTER];
    winv_fire = squashing && spec_v && !x_inv_valid[WORKER];
    if (minv_fire) begin c_inv_valid[MASTER] = 1'b1; c_inv_line[MASTER] = tag[minv_i]; end
    if (toss) begin c_inv_valid[WORKER] = 1'b1; c_inv_line[WORKER] = c_addr[WORKER][55:6]; end
    if (winv_fire) begin c_inv_valid[WORKER] = 1'b1; c_inv_line[WORKER] = tag[spec_i]; end
  end

  // conteúdo: um enable por entrada (tag, máscara) e por byte
  for (genvar e = 0; e < DEPTH; e++) begin : g_ent
    logic we;
    assign we = absorb_ok && w_sel[e];
    always_ff @(posedge clk) if (we && !w_hit) tag[e] <= c_addr[WORKER][55:6];
    always_ff @(posedge clk) if (we) strb[e] <= (w_hit ? strb[e] : 64'd0) | c_wstrb[WORKER];
    for (genvar b = 0; b < 64; b++) begin : g_byte
      always_ff @(posedge clk) if (we && c_wstrb[WORKER][b]) data[e][b*8 +: 8] <= c_wdata[WORKER][b*8 +: 8];
    end
  end

  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      for (int e = 0; e < DEPTH; e++) st[e] <= E_FREE;
      stale <= '0; seen <= '0; squashing <= 1'b0; drain <= 1'b0; drain_i <= '0;
    end else begin
      // drenagem
      if (drain && x_ack[WORKER]) begin
        drain <= 1'b0;
        st[drain_i] <= E_FREE;
      end else if (drain_go) begin
        drain <= 1'b1; drain_i <= comm_i;
      end

      if (minv_fire) begin stale[minv_i] <= 1'b0; seen[minv_i] <= 1'b1; end

      // escrita do worker
      if (absorb_ok && !w_hit)
        for (int e = 0; e < DEPTH; e++)
          if (w_sel[e]) begin st[e] <= E_SPEC; stale[e] <= 1'b1; seen[e] <= 1'b0; end

      // o mestre recarregou uma linha que o worker já escreveu
      if (x_ack[MASTER] && !c_we[MASTER])
        for (int e = 0; e < DEPTH; e++)
          if (st[e] == E_SPEC && tag[e] == c_addr[MASTER][55:6]) stale[e] <= 1'b1;

      if (commit_in)
        for (int e = 0; e < DEPTH; e++) if (st[e] == E_SPEC) st[e] <= E_COMM;

      if (squash_in) squashing <= 1'b1;
      if (squashing) begin
        if (!spec_v) squashing <= 1'b0;
        else if (winv_fire) begin st[spec_i] <= E_FREE; stale[spec_i] <= 1'b0; end
      end
    end
  end

endmodule
