# fw.S — firmware M-mode mínimo (SBI) para o Linux no NaxRiscv de 2 harts.
    .section .text.start, "ax"
    .globl _start
_start:
    .irp r,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    li    x\r, 0
    .endr
    la    t0, trap_entry
    csrw  mtvec, t0
    csrr  a0, mhartid
    la    sp, stacks
    addi  t0, a0, 1
    slli  t0, t0, 12
    add   sp, sp, t0
    csrw  mscratch, sp
    call  fw_main                 # não volta
1:  j     1b

    .globl enter_s                # enter_s(hartid, opaque, pc)
enter_s:
    csrw  mepc, a2
    li    t0, 0x1800
    csrc  mstatus, t0
    li    t0, 0x0800
    csrs  mstatus, t0
    csrr  t0, mscratch
    mret

    .align 2
trap_entry:
    csrrw sp, mscratch, sp
    addi  sp, sp, -256
    .irp r,1,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    sd    x\r, 8*\r(sp)
    .endr
    csrr  t0, mscratch
    sd    t0, 16(sp)
    addi  t0, sp, 256
    csrw  mscratch, t0
    mv    a0, sp
    call  fw_trap
    ld    t0, 16(sp)
    csrw  mscratch, t0
    .irp r,1,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    ld    x\r, 8*\r(sp)
    .endr
    addi  sp, sp, 256
    csrrw sp, mscratch, sp
    mret

    .section .kernel, "a"
    .incbin KERNEL
    .section .dtb, "a"
    .incbin DTB
    .section .initrd, "a"
    .incbin INITRD
