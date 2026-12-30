OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS {
  . = 0x80000000;
  .text : { *(.text.start) *(.text*) *(.rodata* .srodata*) }
  .data : { *(.data* .sdata* .got*) *(.bss* .sbss* COMMON) . = ALIGN(4096); stacks = .; . += 8192; }
  . = 0x80200000; .kernel : { kernel_start = .; *(.kernel) }
  . = 0x81000000; .dtb    : { dtb_start = .; *(.dtb) }
  . = 0x81100000; .initrd : { *(.initrd) }
}
