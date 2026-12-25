        # 64-byte RISC-V Linux-style Image header, placed first in .text by the
        # linker script when building for the Milk-V Duo / Duo 256M.  U-Boot's booti
        # jumps to the load address (0x80200000), executes code0 (jal +64) and
        # lands on _entry at 0x80200040.  tools/mkimage_riscv.py patches the
        # remaining fields (image_size, magic, ...) into the flat Image.
        .section .image_header, "a"
        .balign 4
        .global _image_header
_image_header:
        .word 0x0400006f        # jal x0, +64
        .word 0x00000013        # nop
        .quad 0x200000          # text_offset
        .quad 0                 # image_size (patched)
        .quad 0                 # flags
        .word 2                 # version 0.2
        .word 0
        .quad 0
        .ascii "RISCV\0\0\0"
        .word 0x05435352        # "RSC\x05"
        .word 0
        .balign 4
