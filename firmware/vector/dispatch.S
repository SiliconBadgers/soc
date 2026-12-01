// Blocking mailbox at 0x1000. Reading OP waits for a queued VECTOR_RUN.
// Writing ISSUE launches the assembled SIMD instruction on its SRAM operands.
.option norvc
.option norelax
.text
.global _start
_start:
    lui t0, 1
next_command:
    lw t1, 0(t0)
    li t2, 1
    beq t1, t2, add_row
    li t2, 2
    bne t1, t2, reject
    lw t3, 4(t0)
    j issue
add_row:
    // ALU.ADD.I32 V2,V0,V1 with P0 selecting every active lane.
    li t3, (1 << 29) | (2 << 22) | (2 << 18) | (1 << 8)
issue:
    sw t3, 8(t0)
    j next_command
reject:
    sw zero, 12(t0)
    j next_command
