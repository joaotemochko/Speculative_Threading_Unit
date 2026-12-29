#undef main
# crt_nax.S — NaxRiscv: hart 0 roda main(); hart 1 dorme em WFI. As caches são
# write-back, então a RAM do simulador não mostra o estado final: o próprio hart 0
# lê .data/.bss ao fim (leituras coerentes) e entrega o hash.
    .section .text.start, "ax"
    .globl _start
_start:
    li    t0, 0x2000              # mstatus.FS = Initial
    csrs  mstatus, t0
    csrw  fcsr, zero
    # todo software real já escreveu os 31 registradores; sem isto o núcleo original
    # teria registradores físicos a mais do que teria sob um sistema operacional
    .irp r,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    li    x\r, 0
    .endr
    csrr  a0, mhartid
    bnez  a0, idle
    .option push
    .option norelax
    la    gp, __global_pointer$
    .option pop
    la    sp, __stack_top
    la    t0, trap
    csrw  mtvec, t0
    call  main
    fence
    li    t0, 0x10000000
    la    t1, __data_start
    la    t2, __bss_end
    li    a1, 0x5bd1e9955bd1e995
    li    a2, 7
hash:
    ld    a3, 0(t1)
    xor   a2, a2, a3
    mul   a2, a2, a1
    srli  a3, a2, 29
    xor   a2, a2, a3
    addi  t1, t1, 8
    bltu  t1, t2, hash
    csrr  a3, fcsr                 # as flags FP também têm que ser iguais
    xor   a2, a2, a3
    sw    a2, 8(t0)
    srli  a2, a2, 32
    sw    a2, 12(t0)
1:  sw    a0, 0(t0)
    fence
    .globl spin
spin: j   spin
    .align 2
trap:                              # trap inesperado = falha 0xEE
    li    a0, 0xEE
    li    t0, 0x10000000
    j     1b

# worker: o contexto (s0/s1) tem que sobreviver aos empréstimos para a STU
idle:
    la    t0, wtrap
    csrw  mtvec, t0
    li    s0, 0x1234
    li    s1, 0
    li    t0, 0x800
    csrs  mie, t0                  # MEIE: interrupção externa
    csrsi mstatus, 8
3:  wfi
    li    t1, 0x1234
    bne   s0, t1, 4f
    j     3b
4:  li    a0, 0xED
    li    t0, 0x10000000
    j     1b
    .align 2
wtrap:
    addi  s1, s1, 1
    mret
