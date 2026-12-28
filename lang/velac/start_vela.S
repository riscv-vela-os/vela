// Run a function on a caller-provided heap stack.  Used by the Vela build of
// velac because Vela processes have a 12 KiB user stack, which is too small
// for a recursive-descent compiler.  The target function must not return.
//
//   void velac_call_on_stack(void *new_sp_top, void *fn, usize argc, u8 **argv)
.section .text.velac_call_on_stack, "ax"
.global velac_call_on_stack
velac_call_on_stack:
    mv t1, a1
    mv sp, a0
    mv a0, a2
    mv a1, a3
    jalr ra, 0(t1)
1:
    // Defensive: if the callee ever returned, exit with a failure status.
    li a7, 2
    li a0, 70
    ecall
    j 1b
