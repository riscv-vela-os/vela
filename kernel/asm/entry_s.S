        # S-mode entry point.
        #
        # Entered from OpenSBI / U-Boot with:
        #   a0 = hart id
        #   a1 = physical address of the device tree
        #
        # We set up a per-hart stack and call startS(hartid, dtb) in Zig.
        # M-mode CSRs (mhartid, mstatus, ...) must never be touched here.

        .section .text.entry
        .global _entry
_entry:
        mv s0, a0
        la sp, stack0
        li t0, 16384
        addi t1, s0, 1
        mul t0, t0, t1
        add sp, sp, t0
        mv a0, s0
        # a1 still holds the dtb pointer
        call startS
1:
        wfi
        j 1b

        .text
        .global sbiSetTimer
sbiSetTimer:
        # a0 = absolute stime (64-bit).
        # Prefer the SBI v0.2 TIME extension (EID 0x54494D45), but fall back
        # to the legacy v0.1 set_timer call (EID 0) if it is unsupported or
        # returns an error.  Older vendor OpenSBI images only implement one
        # or the other.
        mv t0, a0
        li a1, 0
        li a6, 0
        li a7, 0x54494D45        # SBI TIME extension
        ecall
        beqz a0, 1f
        mv a0, t0
        li a6, 0
        li a7, 0                 # SBI v0.1 legacy set_timer
        ecall
1:
        ret

        .global sbiShutdown
sbiShutdown:
        li a6, 0
        li a0, 0
        li a1, 0
        li a7, 0x53525354        # SBI SRST extension: shutdown
        ecall
1:
        wfi
        j 1b
