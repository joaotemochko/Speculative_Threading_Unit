# crt.S — hart 0 roda main(); hart 1 dorme em WFI, disponível para a STU.
    .section .text.start, "ax"
    .globl _start
_start:
    li    t0, 0x2000              # mstatus.FS = Initial (nos dois harts)
    csrs  mstatus, t0
    csrw  fcsr, zero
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
    li    t0, 0x100000
    bnez  a0, 1f
    li    t1, 0x5555
    sw    t1, 0(t0)
spin: j   spin
1:  slli  a0, a0, 16
    li    t1, 0x3333
    or    t1, t1, a0
    sw    t1, 0(t0)
2:  j     2b
trap:                              # trap inesperado = falha 0xEE
    li    a0, 0xEE
    li    t0, 0x100000
    j     1b

# worker: o contexto (s0/s1) tem que sobreviver aos empréstimos para a STU
idle:
    la    t0, wtrap
    csrw  mtvec, t0
    li    s0, 0x1234
    li    s1, 0
    csrsi mie, 8                   # MSIE: aceita IPI
    csrsi mstatus, 8
3:  wfi
    li    t1, 0x1234
    bne   s0, t1, 4f
    j     3b
4:  li    a0, 0xED
    li    t0, 0x100000
    j     1b
    .align 2
wtrap:                             # s1 conta IPIs; só mascara, sem tocar memória
    addi  s1, s1, 1
    mret
