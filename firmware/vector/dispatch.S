// Blocking mailbox at 0x1000. OP waits for a queued VECTOR_RUN.
.equ OP,                 0x00
.equ INLINE_INSTRUCTION, 0x04
.equ ISSUE_ROW,          0x08
.equ REJECT,             0x0c
.equ SRC_A,              0x10
.equ SRC_B,              0x14
.equ SRC_C,              0x18
.equ DST,                0x1c
.equ LOAD,               0x20
.equ STORE,              0x24
.equ EXECUTE,            0x28
.equ COMPLETE,           0x2c
.equ PAYLOAD_WORD_COUNT, 0x3c
.equ SRAM_SIZE_BYTES,    0x40
.equ SRAM_ROW_MASK,      0x44
.equ I32_ELEMENTS,       0x48
.equ PAYLOAD,            0x100

.equ ADD_ROW, 1
.equ INLINE_ROW, 2
.equ ADD_SUB_ROW, 3

// P0 selects every active lane. These instructions use the SIMD encoding.
.equ ADD_V2_V0_V1, (1 << 29) | (2 << 22) | (2 << 18) | (1 << 8)
.equ ADD_V3_V0_V1, (1 << 29) | (2 << 22) | (3 << 18) | (1 << 8)
.equ SUB_V4_V3_V2, (1 << 29) | (10 << 22) | (4 << 18) | (3 << 13) | (2 << 8)
.equ SET_VL_ONE, 18 << 13
.equ SET_S0_TWO, (1 << 29) | (3 << 22) | (8 << 18) | (18 << 13) | (18 << 8)
.equ SET_S0_FOUR, (1 << 29) | (3 << 22) | (8 << 18) | (8 << 13) | (8 << 8)
.equ SET_VL_S0, 8 << 13

.option norvc
.option norelax
.text
.global _start
_start:
    lui t0, 1
next_command:
    lw t1, OP(t0)
    li t2, ADD_ROW
    beq t1, t2, add_row
    li t2, INLINE_ROW
    beq t1, t2, inline_row
    li t2, ADD_SUB_ROW
    beq t1, t2, add_sub_row
reject:
    sw zero, REJECT(t0)
    j next_command

add_row:
    li t3, ADD_V2_V0_V1
    j issue_row
inline_row:
    lw t3, INLINE_INSTRUCTION(t0)
issue_row:
    sw t3, ISSUE_ROW(t0)
    j next_command

add_sub_row:
    lw a0, SRC_A(t0)
    lw a1, SRC_B(t0)
    lw a2, SRC_C(t0)
    lw a3, DST(t0)

    // Validate all four rows and the packed flags before issuing any action.
    or t1, a0, a1
    or t1, t1, a2
    or t1, t1, a3
    lw t2, SRAM_ROW_MASK(t0)
    and t2, t1, t2
    bnez t2, reject
    lw t2, SRAM_SIZE_BYTES(t0)
    bgeu t1, t2, reject

    // In this op, the transpose and inline instruction bits must be zero
    // and the use-C bit must be one. The final payload words are reserved.
    lw t1, PAYLOAD + 12(t0)
    bnez t1, reject
    lw t1, PAYLOAD + 16(t0)
    andi t1, t1, 1
    bnez t1, reject
    lw t1, PAYLOAD + 20(t0)
    li t2, 2
    bne t1, t2, reject
    lw t2, PAYLOAD_WORD_COUNT(t0)
    slli t2, t2, 2
    addi t3, t0, PAYLOAD
    add t2, t3, t2
    addi t3, t3, 24
check_padding:
    beq t3, t2, initialize
    lw t1, 0(t3)
    bnez t1, reject
    addi t3, t3, 4
    j check_padding

initialize:
    // Initialize VL regardless of the SIMD state left by the previous command.
    li t1, SET_VL_ONE
    sw t1, EXECUTE(t0)
    li t1, SET_S0_TWO
    sw t1, EXECUTE(t0)
    li t1, SET_S0_FOUR
    sw t1, EXECUTE(t0)
    li t1, SET_VL_S0
    sw t1, EXECUTE(t0)

    li a4, ADD_V3_V0_V1
    li a5, SUB_V4_V3_V2
    li t2, 0
    lw t3, I32_ELEMENTS(t0)
    slli t3, t3, 3
next_element:
    // Bits 7:0 select the element and register. Bit 8 stays clear for I32.
    // Each operation accesses the same element in all four SRAM lane slices.
    or t1, a0, t2
    sw t1, LOAD(t0)  // V0
    or t1, a1, t2
    ori t1, t1, 1
    sw t1, LOAD(t0)  // V1
    or t1, a2, t2
    ori t1, t1, 2
    sw t1, LOAD(t0)  // V2
    sw a4, EXECUTE(t0)
    sw a5, EXECUTE(t0)
    or t1, a3, t2
    ori t1, t1, 4
    sw t1, STORE(t0)  // V4
    addi t2, t2, 1 << 3
    bne t2, t3, next_element

    sw zero, COMPLETE(t0)
    j next_command
