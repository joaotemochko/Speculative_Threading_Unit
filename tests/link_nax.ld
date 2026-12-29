ENTRY(_start)
SECTIONS {
  . = 0x80000000;
  .text : { *(.text.start) *(.text*) }
  .rodata : { *(.rodata*) *(.srodata*) }
  . = ALIGN(64);
  __data_start = .;
  .data : { __global_pointer$ = . + 0x800; *(.data*) *(.sdata*) }
  .bss : { *(.sbss*) *(.bss*) *(COMMON) . = ALIGN(8); }
  __bss_end = .;
  __stack_top = 0x80000000 + 0x400000;
}
