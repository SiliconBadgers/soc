.equ NORM_BYTES, 8192

// SIMD numeric operands 0–7 select vector registers, 8–15 select scalar
// registers, and 16 and 18 select typed zero and one.
#define NORM_INSN(family, sig, d, a, b, c) \
    ((family << 29) | (sig << 22) | (d << 18) | (a << 13) | (b << 8) | (c << 3))
#define NORM_ADD(d, a, b) NORM_INSN(1, 1, d, a, b, 0)
#define NORM_FMA(d, a, b, c) NORM_INSN(2, 1, d, a, b, c)
#define NORM_SUM(d, a) NORM_INSN(3, 1, d, a, 0, 0)

qwen_rmsnorm:
    jal ra, read_row_arguments
    lw t2, SRAM_SIZE_BYTES(t0)
    li t3, NORM_BYTES
    sub t2, t2, t3
    bgtu a0, t2, reject
    bgtu a1, t2, reject
    bgtu a3, t2, reject

    // The output span cannot overwrite input channels that have yet to be loaded.
    sub t1, a0, a3
    sub t2, a3, a0
    bltu t1, t3, reject
    bltu t2, t3, reject
    sub t1, a1, a3
    sub t2, a3, a1
    bltu t1, t3, reject
    bltu t2, t3, reject

    // Load the reciprocal channel count and epsilon from lane zero.
    li t1, SET_VL_ONE
    sw t1, EXECUTE(t0)
    sw a2, LOAD(t0)
    li t1, NORM_SUM(8, 0)  // S0 = 1 / 2048
    sw t1, EXECUTE(t0)
    ori t1, a2, 8
    sw t1, LOAD(t0)
    li t1, NORM_SUM(9, 0)  // S1 = epsilon
    sw t1, EXECUTE(t0)

    // Use S2 for VL so both FP32 constants survive setup.
    li t1, NORM_INSN(1, 3, 10, 18, 18, 0)
    sw t1, EXECUTE(t0)
    li t1, NORM_INSN(1, 3, 10, 10, 10, 0)
    sw t1, EXECUTE(t0)
    li t1, NORM_INSN(0, 0, 0, 10, 0, 0)
    sw t1, EXECUTE(t0)

    li t1, NORM_ADD(1, 16, 16)
    sw t1, EXECUTE(t0)
    li a4, NORM_FMA(1, 0, 0, 1)
    li a5, NORM_BYTES
    lw t5, I32_ELEMENTS(t0)
    slli t5, t5, 3
    li t4, 0
norm_accumulate_row:
    li t2, 0
norm_accumulate_element:
    add t1, a0, t4
    or t1, t1, t2
    sw t1, LOAD(t0)
    sw a4, EXECUTE(t0)
    addi t2, t2, 8
    bltu t2, t5, norm_accumulate_element
    addi t4, t4, 512
    bltu t4, a5, norm_accumulate_row

    // Reduce four lane sums and compute one scale for the full token.
    li t1, NORM_SUM(10, 1)
    sw t1, EXECUTE(t0)
    li t1, NORM_FMA(10, 10, 8, 9)
    sw t1, EXECUTE(t0)
    li t1, NORM_INSN(5, 17, 10, 10, 0, 0)
    sw t1, EXECUTE(t0)

    li a4, NORM_ADD(1, 1, 18)
    li a6, NORM_FMA(0, 0, 10, 16)
    li a7, NORM_FMA(0, 0, 1, 16)
    li t4, 0
norm_apply_row:
    li t2, 0
norm_apply_element:
    add t1, a0, t4
    or t1, t1, t2
    sw t1, LOAD(t0)
    add t1, a1, t4
    or t1, t1, t2
    ori t1, t1, 1
    sw t1, LOAD(t0)
    sw a4, EXECUTE(t0)
    sw a6, EXECUTE(t0)
    sw a7, EXECUTE(t0)
    add t1, a3, t4
    or t1, t1, t2
    sw t1, STORE(t0)
    addi t2, t2, 8
    bltu t2, t5, norm_apply_element
    addi t4, t4, 512
    bltu t4, a5, norm_apply_row
    j complete

#undef NORM_INSN
#undef NORM_ADD
#undef NORM_FMA
#undef NORM_SUM
