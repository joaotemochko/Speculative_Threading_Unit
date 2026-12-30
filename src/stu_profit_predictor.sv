`timescale 1ns/1ps
`default_nettype none

/**
 * @module stu_profit_predictor
 * @brief "Vai compensar, e com quantas iterações?" — uma entrada com tag por laço.
 *
 * Lucro (saldo em ciclos, por laço, não esquecido quando outro laço entra):
 *   ciclos por 64 instruções num núcleo só são medidos nas iterações de treino;
 *   cada época soma (h + s) * cpi - ciclos gastos, o que inclui fork, junção e
 *   squash reais. Saldo >= 0 aceita o laço. Quem fica negativo só é sondado de
 *   novo depois de 4, 8, 16, 32 voltas do envelhecimento. E cada rejeição segura as
 *   sondagens de todos os laços ainda não provados, por um tempo que dobra até
 *   algum dar lucro: num programa sem laços bons o custo tende a zero.
 *
 * Revisão: a amostra serial pode ter caído num trecho atípico (dados já na cache). Se as
 * épocas são aceitas e mesmo assim dão prejuízo, mede de novo antes de rejeitar, uma vez.
 *
 * Voltas: o total de iterações das últimas passagens. Se ele se repete, as que
 * faltam são divididas ao meio entre os núcleos; senão vale a menor potência de 2
 * que atinge TARGET_LEN, limitada pelo que já coube no laço (kcap). Sem histórico, a
 * melhor aposta é que falte tanto quanto já passou: K não excede as voltas dadas, e
 * um laço que ainda não rodou ENTRY_LEN instruções espera (programa curto não paga).
 */
module stu_profit_predictor #(
  parameter int DEPTH         = 64,
  parameter int TARGET_LEN    = 1024,
  parameter int MIN_LEN       = 128,
  parameter int MIN_ONE       = 320,   // com uma iteração por núcleo e RAW entre elas, o corpo tem que pagar época + atraso
  parameter bit TRIP          = 1'b1,  // 0 = sem previsão de voltas (ablação)
  parameter bit REVIEW        = 1'b1,  // confere a amostra serial antes de rejeitar por prejuízo
  parameter int BUDGET        = 4,     // perda tolerada num laço novo, em unidades de 32 ciclos
  parameter int OVERHEAD      = 24,    // retomada dos núcleos, que os contadores não veem
  parameter int MARGIN        = 4,     // ganho menor que 1/2^MARGIN do tempo não conta: o laço de fora pode render mais (0 = sem margem)
  parameter int AGE_BITS      = 10,
  parameter int SETTLE        = 512,   // instruções até a L1D do head se refazer depois de uma época
  parameter int ENTRY_LEN     = 512,   // instruções que um laço novo, de voltas desconhecidas, tem que rodar antes da 1ª época
  parameter int BOLD          = 1,     // log2 de quantas vezes o já rodado se aposta que ainda falte, num laço novo
  parameter int SMALL_LEN     = 512,   // laço que inteiro tem menos instruções que isto (a 0,5 a 1 ciclo cada) não vale época
  parameter int HOLD_BITS     = 13     // 1ª espera depois de uma rejeição: 2^HOLD_BITS ciclos
)(
  input  wire                      clk,
  input  wire                      rst,

  input  stu_pkg::addr_t [stu_pkg::TW-1:0] query_in,          // laços vistos pelo detector
  output logic [stu_pkg::TW-1:0]   accept_out, proven_out, short_out,
  output logic                     cand_proven_out,

  input  stu_pkg::addr_t           head_in,           // candidato
  input  wire  [15:0]              body_len_in,
  input  wire  [15:0]              iters_in,          // iterações desta passagem, dos dois núcleos
  input  wire                      trained_in, cand_v_in,
  input  wire                      pre_in,            // a época atual/última teve pré-rolagem
  output logic                     ok_out,            // saldo aceita e chunk compensa
  output logic                     judge_out,         // precisa de amostra serial antes de seguir
  output logic [stu_pkg::NW-1:0]   k_out,             // iterações do head na próxima época
  output logic [25:0]              chunk_out,         // instruções (limite superior)
  output logic [stu_pkg::LGW-1:0]  lag_out,           // atraso do especulativo que evita o conflito
  input  wire  [stu_pkg::LGW-1:0]  need_in,           // no squash por memória: atraso que teria evitado este

  input  wire                      new_loop_in,
  input  wire                      trip_v_in,         // o laço terminou (visto por qualquer dos dois)
  input  wire  [15:0]              trip_in,
  input  wire                      had_commit_in,
  input  wire                      reject_in,         // L0 ou opaco
  input  wire                      epoch_start_in, commit_in, squash_in,
  input  stu_pkg::squash_cause_t   cause_in,
  input  wire                      timeout_in, sync_body_in,
  input  wire                      epoch_cyc_in, serial_cyc_in,
  input  wire  [stu_pkg::TW-1:0]   h_ret_in,
  input  wire  [23:0]              h_count_in,
  input  wire  [15:0]              s_count_in,
  input  wire                      s_early_in,        // especulativo encheu antes do head chegar
  output logic                     rejected_out,      // o candidato está rejeitado
  output logic                     unprofitable_out   // pulso: rejeitado por prejuízo
);
  import stu_pkg::*;
  localparam int SETS = DEPTH / 2;        // 2 vias: laços que se alternam não se apagam
  localparam int HW = $clog2(SETS);
  localparam int KMAX = NW - 1;
  localparam int TRW = 12;

  typedef struct packed {
    logic v; logic [11:0] tag;
    logic signed [6:0] bal;            // saldo; negativo = rejeitado, contando até a próxima sonda
    logic [1:0] fails;
    logic [9:0] cpi;                   // ciclos por 64 instruções; 0 = não medido
    logic [4:0] n_ep;                  // épocas que ainda valem com esta amostra
    logic [KW-1:0] kcap;
    logic [TRW-1:0] trip; logic tconf;
    logic short_l;                     // o laço inteiro cabe em uma ou duas épocas
    logic [LGW-1:0] lag; logic [1:0] nmem;   // repasse de RAW: atraso aprendido; conflitos já vistos (satura)
    logic rev, again;                  // revisão já gasta / a próxima amostra substitui a atual
    logic one;                         // cada iteração depende da anterior: uma por núcleo, senão o atraso come o chunk
  } ent_t;
  ent_t [1:0]      tab [SETS];
  logic [SETS-1:0] mru;                  // via usada por último
  function automatic logic [HW-1:0] idx(input addr_t a); return a[HW:1] ^ a[2*HW:HW+1]; endfunction
  function automatic logic [11:0]   tg(input addr_t a);  return a[HW+1 +: 12]; endfunction
  function automatic logic way(input ent_t [1:0] t, input logic last, input addr_t a);
    if (t[0].v && t[0].tag == tg(a)) return 1'b0;
    if (t[1].v && t[1].tag == tg(a)) return 1'b1;
    if (!t[0].v || !t[1].v) return t[0].v;
    if ((t[0].bal > 7'(BUDGET)) != (t[1].bal > 7'(BUDGET))) return (t[0].bal > 7'(BUDGET));   // fica quem já deu lucro
    return !last;
  endfunction
  function automatic ent_t look(input ent_t [1:0] t, input addr_t a);
    for (int i = 0; i < 2; i++) if (t[i].v && t[i].tag == tg(a)) return t[i];
    return '{v: 1'b1, tag: tg(a), bal: 7'(BUDGET), fails: '0, cpi: '0, n_ep: '0, kcap: KW'(KMAX), trip: '0, tconf: 1'b0, short_l: 1'b0, lag: '0, nmem: '0, rev: 1'b0, again: 1'b0, one: 1'b0};
  endfunction
  function automatic ent_t punish(input ent_t e);
    punish = e;
    punish.bal = -(7'sd4 <<< e.fails);
    if (!(&e.fails)) punish.fails = e.fails + 1'b1;
  endfunction

  ent_t c;
  assign c = look(tab[idx(head_in)], head_in);
  always_comb
    for (int s = 0; s < TW; s++) begin
      ent_t e;
      e = look(tab[idx(query_in[s])], query_in[s]);
      accept_out[s] = !e.bal[6];
      proven_out[s] = e.bal > 7'(BUDGET);
      short_out[s]  = e.short_l;
    end

  logic [HOLD_BITS+2:0] hold;           // espera até a próxima sondagem
  logic [1:0]           hold_n;

  // ---------------- tamanho do chunk ----------------
  logic [KW-1:0]  k_log, r_log, i_log;
  logic           seen_enough;
  logic [TRW-1:0] left;
  logic           use_trip, fits;
  logic [25:0]    chunk;
  always_comb begin
    k_log = KW'(KMAX);
    for (int k = KMAX; k >= 0; k--) if ((26'(body_len_in) << k) >= 26'(TARGET_LEN)) k_log = KW'(k);
    use_trip = TRIP && c.tconf && 16'(c.trip) > iters_in;
    left     = c.trip - iters_in[TRW-1:0];
    r_log    = '0;
    for (int k = 0; k <= KMAX; k++) if ((left >> k) != '0) r_log = KW'(k);
    if (!use_trip && k_log > c.kcap) k_log = c.kcap;
    if (c.one) k_log = '0;
    i_log = '0;
    for (int k = 0; k <= KMAX; k++) if ((iters_in >> k) != '0) i_log = KW'(k);
    seen_enough = use_trip || cand_proven_out || ((26'(body_len_in) << i_log) >= 26'(ENTRY_LEN));
    if (!use_trip && !cand_proven_out && k_log > i_log + KW'(BOLD)) k_log = i_log + KW'(BOLD);
    chunk    = 26'(body_len_in) << k_log;
    // com o total previsto basta que as duas metades juntas somem MIN_LEN
    fits     = c.one ? (!use_trip || left >= TRW'(2)) : use_trip ? (left >= TRW'(2)) && ((26'(body_len_in) << r_log) >= 26'(MIN_LEN)) : (chunk >= 26'(MIN_LEN));
  end
  always_ff @(posedge clk or posedge rst)
    if (rst) begin ok_out <= 1'b0; k_out <= '0; chunk_out <= '0; lag_out <= '0; end
    else begin
      ok_out    <= !c.bal[6] && fits && seen_enough && (hold == '0 || cand_proven_out);
      k_out     <= NW'(1) << k_log;
      if (use_trip && r_log <= k_log && !c.one) k_out <= NW'((left + 1'b1) >> 1);
      chunk_out <= chunk;
      lag_out   <= c.lag;
    end

  // ---------------- ciclos por 64 instruções num núcleo só ----------------
  logic [9:0] ser_c;
  logic [6:0] ser_i;
  logic       sample;
  logic [10:0] skip;                    // instruções a ignorar: depois de uma época ou de entrar no laço, cache e
  assign judge_out = (c.n_ep == '0);    // preditores estão frios; depois de um squash, o worker já mexeu nas próximas linhas
  assign sample    = ser_i[6];

  // ---------------- ganho da época ----------------
  logic [19:0] par_c;
  logic        g_over;
  logic        g1_v, g2_v, g3_v, g_sq, g_soft, g_mem, g_lost;
  logic [LGW-1:0] g_lag, lag_n;
  logic        to_one, g_one;
  logic        far_raw;                 // conflito que atraso nenhum resolve: comeria quase todo o chunk
  // pelo menos 64 instruções a mais que da última vez
  assign lag_n   = (need_in > c.lag + LGW'(1)) ? ((&need_in) ? need_in : need_in + 1'b1) : (&c.lag[LGW-1:1]) ? '1 : c.lag + LGW'(2);
  assign to_one  = !c.one && k_out != NW'(1) && body_len_in >= 16'(MIN_ONE) && 16'(lag_n) >= {6'd0, body_len_in[15:6]};   // mais de meia iteração
  assign far_raw = !to_one && (&lag_n) || 26'({lag_n, 5'd0}) > (chunk_out >> 1) + (chunk_out >> 2);
  addr_t       g_head;
  logic [19:0] g1_i, g1_c, g2_c;
  logic [9:0]  g1_cpi;
  logic [29:0] g2_w;
  logic signed [24:0] g_diff;
  logic signed [6:0]  g3_d;
  assign g_diff = 25'(g2_w[29:6]) - 25'(g2_c) - 25'(OVERHEAD) - (MARGIN == 0 ? 25'd0 : 25'(g2_c >> MARGIN));

  logic [HW+AGE_BITS:0] age;
  ent_t e, g;
  logic w, lost, tiny, brief;
  always_comb begin                     // o laço inteiro, em instruções, contra o que uma época custa
    logic [KW-1:0] t_log;
    t_log = '0;
    for (int k = 0; k <= KMAX; k++) if ((trip_in >> k) != '0) t_log = KW'(k);
    brief = (26'(body_len_in) << t_log) < 26'(2 * TARGET_LEN);
    tiny = (26'(body_len_in) << t_log) < ((c.cpi >= 10'd128) ? 26'(SMALL_LEN / 4) : (c.cpi >= 10'd64) ? 26'(SMALL_LEN / 2) : 26'(SMALL_LEN));
  end
  always_comb begin
    e = c; w = 1'b0;
    if (sample && cand_v_in) begin
      // desce de uma vez, sobe pela metade: na dúvida, o núcleo sozinho é rápido
      e.again = 1'b0;
      e.cpi  = (c.cpi == '0 || c.again || ser_c < c.cpi) ? (ser_c | 10'd1) : 10'((11'(c.cpi) + 11'(ser_c) + 11'd1) >> 1);
      e.n_ep = (c.cpi == '0 || ser_c < c.cpi - (c.cpi >> 3)) ? 5'd4 : (c.nmem != '0) ? 5'd8 : 5'd31;       // conferida logo até estabilizar
      w = 1'b1;
    end
    if (trip_v_in) begin
      logic [TRW-1:0] t, d;
      t = (trip_in >= 16'((1 << TRW) - 1)) ? '1 : trip_in[TRW-1:0];
      d = (t > c.trip) ? t - c.trip : c.trip - t;
      e.tconf = (c.trip != '0) && !(&t) && (d <= (c.trip >> 2));
      e.trip  = t;
      e.short_l = e.tconf && brief;
      // um laço que inteiro não paga nem uma época: a vez é do laço de fora
      if (e.tconf && !had_commit_in && tiny) e.bal = -7'sd4;
      else if (e.tconf && !c.tconf && c.bal < 7'(BUDGET) && !c.fails[1]) begin   // uma segunda chance: agora dá para dividir direito
        e.bal = 7'(BUDGET); e.fails = 2'd2;
      end
      if (!had_commit_in) begin
        // saiu sem nenhum commit: guarda o maior K que caberia nesta contagem
        e.kcap = '0;
        for (int k = 0; k < KMAX; k++) if ((trip_in >> (k + 1)) != '0) e.kcap = KW'(k);
        // curto demais: a vez é do laço de fora
        if ((26'(body_len_in) << e.kcap) < 26'(MIN_LEN / 2) || (!trained_in && !e.tconf)) e.bal = -7'sd2;
      end
      w = 1'b1;
    end
    if (reject_in) begin e.bal = -7'sd4; w = 1'b1; end
    if (commit_in && s_early_in && 24'(s_count_in) < (h_count_in >> 1) && k_log != '0 && (chunk >> 1) >= 26'(MIN_LEN)) begin
      e.kcap = k_log - 1'b1; w = 1'b1;
    end
    if (squash_in && cause_in == SQ_SYNC && sync_body_in) begin e = punish(e); w = 1'b1; end
  end
  always_comb begin
    logic signed [7:0] n;
    g = look(tab[idx(g_head)], g_head);
    n = 8'(g.bal) + 8'(g3_d);
    if (g.n_ep != '0) g.n_ep = g.n_ep - 1'b1;
    if (g_over) g.cpi = g.cpi - (g.cpi >> 2);           // squash "lucrativo": a estimativa serial está alta
    lost = 1'b0;
    if (g_mem) begin
      if (g.nmem == '0) g.n_ep = '0;                    // confere o tempo serial antes de insistir
      if (!(&g.nmem)) g.nmem = g.nmem + 1'b1;
      if (!g_lost) g.lag = g_lag;
      if (g_one) g.one = 1'b1;
    end
    if (g.bal[6]) ;                                     // já rejeitado por outro motivo
    else if (n < 0 || (g_lost && g.bal <= 7'(BUDGET))) begin   // laço nunca provado, com conflito que não dá para evitar
      if (REVIEW && !g.rev && !g_sq && !(g_lost && g.bal <= 7'(BUDGET))) begin
        g.rev = 1'b1; g.again = 1'b1; g.n_ep = '0; g.bal = 7'(BUDGET);
      end else begin
        g = punish(g); lost = 1'b1;
      end
    end
    else begin
      g.bal = (n > 8'sd63) ? 7'sd63 : 7'(n);
      if (n > 8'sd16) g.fails = '0;
    end
  end
  addr_t         wa;
  logic [HW-1:0] wi;
  logic          ww;
  assign wa = w ? head_in : g_head;
  assign wi = idx(wa);
  assign ww = way(tab[wi], mru[wi], wa);
  assign unprofitable_out = g3_v && !w && lost;
  assign rejected_out     = c.bal[6];
  assign cand_proven_out  = c.bal > 7'(BUDGET);

  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      for (int i = 0; i < SETS; i++) tab[i] <= '0;
      mru <= '0; hold <= '0; hold_n <= '0;
      ser_c <= '0; ser_i <= '0; skip <= 11'd64; age <= '0; par_c <= '0;
      g1_v <= 1'b0; g2_v <= 1'b0; g3_v <= 1'b0; g_sq <= 1'b0; g_soft <= 1'b0; g_mem <= 1'b0; g_lost <= 1'b0; g_lag <= '0; g_one <= 1'b0; g_over <= 1'b0; g_head <= '0; g1_i <= '0; g1_c <= '0; g2_c <= '0; g1_cpi <= '0; g2_w <= '0; g3_d <= '0;
    end else begin
      ent_t a;
      age <= age + 1'b1;
      a = tab[age[AGE_BITS+1 +: HW]][age[AGE_BITS]];
      if (&age[AGE_BITS-1:0] && a.v && a.bal[6]) begin
        a.bal = a.bal + 7'sd1;
        if (!a.bal[6]) begin a.kcap = KW'(KMAX); end
        tab[age[AGE_BITS+1 +: HW]][age[AGE_BITS]] <= a;
      end

      if (sample || new_loop_in || commit_in || squash_in) begin
        ser_c <= '0; ser_i <= '0;
        if (squash_in)                          skip <= 11'(SETTLE) + ((s_count_in > 16'd1024) ? 11'd1024 : 11'(s_count_in));
        else if (commit_in)                     skip <= 11'(SETTLE);
        else if (new_loop_in && skip < 11'd64)  skip <= 11'd64;
      end
      else if (serial_cyc_in && cand_v_in && skip != '0) skip <= (skip > 11'(popc(h_ret_in))) ? skip - 11'(popc(h_ret_in)) : 11'd0;
      else if (serial_cyc_in && cand_v_in) begin
        if (!(&ser_c)) ser_c <= ser_c + 1'b1;
        ser_i <= ser_i + 7'(popc(h_ret_in));
      end

      // um laço com pré-rolagem é aposta à parte: a rejeição dele não adia os outros
      if (unprofitable_out && !pre_in) begin
        hold <= {3'd0, {HOLD_BITS{1'b1}}} << hold_n;
        if (!(&hold_n)) hold_n <= hold_n + 1'b1;
      end else begin
        if (hold != '0) hold <= hold - 1'b1;
        if (g3_v && !w && g3_d > 7'sd1) hold_n <= '0;
      end

      // ganho: multiplica, subtrai, atualiza a entrada
      if (commit_in || squash_in) par_c <= 20'(epoch_cyc_in);
      else if (epoch_start_in && !epoch_cyc_in) par_c <= '0;
      else if (epoch_cyc_in && !(&par_c)) par_c <= par_c + 1'b1;
      g1_v <= commit_in || squash_in;
      if (commit_in || squash_in) begin
        g_sq   <= squash_in;
        g_mem  <= squash_in && cause_in == SQ_MEM;
        g_lost <= squash_in && cause_in == SQ_MEM && (c.nmem != '0) && (far_raw || (&c.nmem));
        g_one  <= squash_in && cause_in == SQ_MEM && (c.nmem != '0) && to_one;
        g_lag  <= (c.nmem != '0 && !to_one) ? lag_n : c.lag;          // o 1º conflito pode ser acaso, ou iteração além do fim
        // não condenam o laço: 1ª época (o outro núcleo está frio) e saída antes de se conhecer o total de voltas
        g_soft <= (commit_in && c.bal == 7'(BUDGET)) || (squash_in && cause_in == SQ_EXIT && !timeout_in && TRIP && !c.tconf) ||
                  (squash_in && cause_in == SQ_MEM && !((c.nmem != '0) && (far_raw || (&c.nmem))));
      end
      if (commit_in || squash_in) begin
        g_head <= head_in; g1_cpi <= c.cpi; g1_c <= par_c;
        g1_i   <= 20'(h_count_in) + (commit_in ? 20'(s_count_in) : 20'd0);
      end
      g2_v <= g1_v; g2_w <= 30'(g1_i) * 30'(g1_cpi); g2_c <= g1_c;
      if (g2_v) begin
        g3_v <= 1'b1; g_over <= g_sq && g_diff >= 0;
        g3_d <= ((g_soft && g_diff < 0) || (g_sq && g_diff >= 0)) ? -7'sd1 :      // squash nunca é ganho
                (g_diff >= 25'sd512) ? 7'sd16 : (g_diff < -25'sd512) ? -7'sd16 : 7'(g_diff >>> 5);
      end else if (!w) g3_v <= 1'b0;

      if (w || g3_v) begin
        tab[wi][ww] <= w ? e : g;
        mru[wi]     <= ww;
      end
    end
  end

endmodule
