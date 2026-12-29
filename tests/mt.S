# mt.S — partida de N harts: cada um com sua pilha chama hmain(hart)
    .section .text.start, "ax"
    .globl _start
_start:
    li    t0, 0x2000
    csrs  mstatus, t0
    csrw  fcsr, zero
    .option push
    .option norelax
    la    gp, __global_pointer$
    .option pop
    la    t0, trap
    csrw  mtvec, t0
    csrr  a0, mhartid
    la    sp, __stack_top
    slli  t1, a0, 14
    sub   sp, sp, t1
    csrsi mie, 8                   # aceita IPI (o tratador só retorna)
    csrsi mstatus, 8
    call  hmain                    # só o hart 0 volta
    fence
    li    t0, 0x100000
    li    t1, 0x5555
    beqz  a0, 1f
    slli  a0, a0, 16
    li    t1, 0x3333
    or    t1, t1, a0
1:  sw    t1, 0(t0)
spin: j   spin
    .align 2
trap:
    csrw  mscratch, t0
    csrr  t0, mcause
    bgez  t0, 2f
    csrr  t0, mscratch
    mret
2:  li    a0, 0xEE
    li    t0, 0x100000
    li    t1, 0x00EE3333
    j     1b
