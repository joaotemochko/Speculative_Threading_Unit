`timescale 1ns/1ps
`ifndef STU_PKG_SV
`define STU_PKG_SV

/**
 * @package stu_pkg
 * @brief Tipos e parâmetros globais da STU (Speculative Threading Unit).
 *
 * Papéis: head (core 0, MASTER) roda o chunk mais antigo e nunca é especulativo;
 * o especulativo (core 1, WORKER) roda o chunk seguinte. Uma "época" vai do fork
 * ao commit/squash.
 */
`ifndef STU_TAPS
 `define STU_TAPS 2
`endif
`ifndef STU_PA
 `define STU_PA 56
`endif
package stu_pkg;

  // --- Configuração ---
  parameter int NUM_CORES  = 2;      // 0 = mestre, 1 = worker
  parameter int MASTER     = 0;
  parameter int WORKER     = 1;
  parameter int ADDR_WIDTH = 64;
  parameter int REG_WIDTH  = 64;
  parameter int TW         = `STU_TAPS;  // instruções efetivadas por ciclo e por núcleo
  parameter int KW         = 4;      // log2(K) ocupa KW bits
  parameter int NW         = 11;     // K, iterações por chunk (até 1024)
  parameter int SW         = 16;     // bits do stride aprendido (com sinal)
  parameter int LINE_W     = `STU_PA - 6;   // linha de 64 B; STU_PA = bits de endereço físico do núcleo

  typedef logic [ADDR_WIDTH-1:0] addr_t;
  typedef logic [31:0]           instr_t;
  typedef logic [REG_WIDTH-1:0]  reg_t;
  typedef logic [LINE_W-1:0]     line_t;
  typedef logic signed [SW-1:0]  stride_t;
  typedef logic [5:0]            ridx_t;   // {fp, índice}

  // --- Os 3 modos ---
  typedef enum logic [1:0] {
    MODE_L0_BYPASS    = 2'd0,   // um núcleo só
    MODE_L1_WARM      = 2'd1,   // roda adiantado só para aquecer a cache; sempre descarta
    MODE_L2_SPECULATE = 2'd2    // roda adiantado e aproveita se validar
  } stu_mode_t;

  // --- Classes de registrador (LCT) ---
  typedef enum logic [2:0] {
    CLS_NONE      = 3'd0,       // não apareceu no laço
    CLS_INVARIANT = 3'd1,       // lido, nunca escrito
    CLS_STRIDE    = 3'd2,       // varia por uma constante a cada iteração
    CLS_LOCAL     = 3'd3,       // escrito antes de ser lido em toda iteração
    CLS_REDUCTION = 3'd4,       // só usado como r = r op x
    CLS_OPAQUE    = 3'd5        // qualquer outra coisa
  } reg_class_t;

  // --- Operações de redução (associativas e comutativas) ---
  typedef enum logic [3:0] {
    RED_NONE = 4'd0, RED_ADD = 4'd1, RED_ADDW = 4'd2, RED_AND = 4'd3, RED_OR = 4'd4, RED_XOR = 4'd5,
    RED_MIN  = 4'd6, RED_MAX = 4'd7, RED_MINU = 4'd8, RED_MAXU = 4'd9
  } red_op_t;

  function automatic reg_t red_identity(input red_op_t op);
    case (op)
      RED_AND, RED_MINU: return '1;
      RED_MIN:           return {1'b0, {63{1'b1}}};
      RED_MAX:           return {1'b1, 63'b0};
      default:           return '0;
    endcase
  endfunction

  // r = r_head op r_spec
  function automatic reg_t red_merge(input red_op_t op, input reg_t h, input reg_t s);
    reg_t a;
    a = h + s;
    case (op)
      RED_ADD:  return a;
      RED_ADDW: return {{32{a[31]}}, a[31:0]};
      RED_AND:  return h & s;
      RED_OR:   return h | s;
      RED_XOR:  return h ^ s;
      RED_MIN:  return ($signed(h) < $signed(s)) ? h : s;
      RED_MAX:  return ($signed(h) > $signed(s)) ? h : s;
      RED_MINU: return (h < s) ? h : s;
      RED_MAXU: return (h > s) ? h : s;
      default:  return s;
    endcase
  endfunction

  // --- Causas de SQUASH ---
  typedef enum logic [2:0] {
    SQ_NONE = 3'd0,
    SQ_MEM  = 3'd1,   // store mais antigo tocou dado já lido
    SQ_REG  = 3'd2,   // stride errado ou registrador fora da classe
    SQ_EXIT = 3'd3,   // o head saiu do laço antes da fronteira
    SQ_EXC  = 3'd4,   // exceção, MMIO ou instrução de sistema no núcleo especulativo
    SQ_SYNC = 3'd5,   // o head executou FENCE/AMO/SYSTEM
    SQ_INT  = 3'd6,   // trap no head ou interrupção para o especulativo
    SQ_WARM = 3'd7    // fim normal de uma época L1
  } squash_cause_t;

  parameter int LGW = 8;             // atraso do especulativo, em unidades de 32 instruções

  function automatic logic [3:0] popc(input logic [TW-1:0] v);
    popc = '0;
    for (int i = 0; i < TW; i++) popc = popc + 4'(v[i]);
  endfunction

  // FP preservados pela convenção de chamada: fs0-fs1 (f8-f9) e fs2-fs11 (f18-f27)
  parameter int NFS = 12;
  function automatic logic is_fs(input ridx_t r);
    is_fs = r[5] && (r[4:1] == 4'd4 || (r[4:0] >= 5'd18 && r[4:0] <= 5'd27));
  endfunction
  function automatic logic [3:0] fs_idx(input ridx_t r);     // f8 -> 0, f9 -> 1, f18 -> 2, ..., f27 -> 11
    fs_idx = {r[3] & r[4], r[2:0]};
  endfunction

  // --- Uma instrução efetivada, vista pela STU ---
  typedef struct packed {
    logic       valid;
    addr_t      pc, npc;      // npc = próximo PC arquitetural
    instr_t     instr;        // bits originais (RVC com zeros à esquerda)
    logic       loop_cf;      // desvio condicional ou JAL sem link
    logic       rd_en, rd_fp;
    logic [4:0] rd;
    logic [SW-1:0] rd_val, rd_old;  // bits baixos do valor novo e do anterior de rd
    logic       rs1_en, rs2_en, rs3_en, rs1_fp, rs2_fp;   // rs3 é sempre FP
    logic [4:0] rs1, rs2, rs3;
    red_op_t    red;          // instrução da forma rd = rd op x
  } commit_tap_t;

  // --- STU -> núcleo ---
  typedef struct packed {
    logic             head_v;
    addr_t            head, bpc;       // início do laço / PC do desvio de laço
    logic             far;             // o corpo não cabe em [head, bpc]: só o desvio de laço marca a saída
    logic             stop_en;         // congela ao chegar em 'head' com contador 0
    logic             exit_stop;       // (worker) congela ao sair do laço
    logic             hold;            // (worker) não despacha: espera o head escrever o que ele vai ler
    logic             halt;            // (worker) congela na próxima fronteira de instrução
    logic             grab, drop;      // toma / devolve o worker (parado em WFI)
    logic             go;              // descongela em go_pc
    addr_t            go_pc;
    logic [15:0]      go_cnt;          // chegadas em 'head' a ignorar
    ridx_t [1:0]      rf_ra;           // cópia de contexto (núcleo congelado)
    logic  [1:0]      rf_we;
    ridx_t [1:0]      rf_wa;
    reg_t  [1:0]      rf_wd;
    logic [4:0]       fflags;          // flags FP herdadas do worker
    logic             fp_dirty;
    logic             wbuf_empty;      // nenhuma escrita efetivada pendente na STU
  } core_ctl_t;

  // --- núcleo -> STU ---
  typedef struct packed {
    commit_tap_t [TW-1:0] tap;     // no máximo um desvio tomado por ciclo
    logic              frozen, spec;
    addr_t             pc;             // próximo PC a executar (válido congelado)
    logic              exc;            // worker parou por exceção
    logic              idle, wake, irq, trap;
    logic              quiet;          // LSU sem nada pendente
    reg_t [1:0]        rf_rd;
    logic [4:0]        fflags;         // flags geradas neste ciclo (worker especulando)
    // acessos cacheáveis (PA, pós-MMU). Load: na execução, em qualquer ordem, até
    // os que serão descartados; store: na escrita da L1D
    logic              ld_v, st_v;
    line_t             ld_line, st_line;
    logic [63:0]       ld_mask, st_mask;
  } core_sts_t;

  // --- Contadores de desempenho ---
  typedef struct packed {
    logic [31:0] forks_l1, forks_l2, commits;
    logic [31:0] sq_mem, sq_reg, sq_exit, sq_exc, sq_sync, sq_int;
    logic [31:0] spec_instr, disc_instr;     // instruções aproveitadas / descartadas
    logic [31:0] l0_loops, opaque_loops, unprofitable;
    logic [31:0] regs_sent;                  // invariantes + strides enviados nos forks
    logic [31:0] merges;                     // reduções compostas
    logic [31:0] cyc_fork, cyc_commit;       // head parado: antes do fork / na junção
    logic [31:0] cyc_par;                    // dois núcleos em execução
    logic [31:0] miss_avoided;               // refills feitos pelo especulativo em épocas aceitas
  } stu_stats_t;

endpackage : stu_pkg

`endif
