OUTPUT_FORMAT(elf64-x86-64)
ENTRY(_start)

PHDRS {
  note PT_NOTE FLAGS(4);
  text PT_LOAD FLAGS(5);
  data PT_LOAD FLAGS(6);
}

SECTIONS {
  . = 0x200000;
  _kernel_start = .;

  .note : { KEEP(*(.note)) } :note :text

  . = ALIGN(4096);
  _text_start = .;
  .text : { *(.text .text.*) } :text
  _text_end = .;

  . = ALIGN(4096);
  .rodata : { *(.rodata .rodata.*) } :text
  _rodata_end = .;

  . = ALIGN(4096);
  .data : { *(.data .data.*) } :data

  . = ALIGN(4096);
  .bss (NOLOAD) : { *(.bss .bss.*) *(COMMON) } :data
  _kernel_end = .;
}
