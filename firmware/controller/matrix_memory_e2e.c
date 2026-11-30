#include "controller_regs.h"

_Static_assert(CONTROLLER_PAYLOAD_WIDTH == 512, "Commands use 16 payload words");
_Static_assert(CONTROLLER_COUNTER_WIDTH == 32, "Transfer header uses 32-bit waits");

enum {
    CONTROLLER_BASE = 0x40000000u,
    COMMAND_WORDS = CONTROLLER_PAYLOAD_WIDTH / 32,
    HBM_A = 0x1000,
    HBM_B = 0x2000,
    HBM_C = 0x3000,
    SRAM_A = 0x0000,
    SRAM_B = 0x0200,
    SRAM_C = 0x0400,
    M = 8,
    N = 8,
    K = 8,
    LOADS_COMPLETE = 4,
    GEMM_COMPLETE = 3,
    STORE_COMPLETE = 6,
    WAIT_MEMORY_AND_MATRIX = 3,
    WAIT_SATISFIED = 2,
    RESULT_SUCCESS = 0x600dc0deu,
};

// The Memory Unit packs kind, Matrix wait, and Vector wait in bits 0 through
// 65. Direction, the 34-bit HBM byte address, the 32-bit SRAM byte address,
// and the 32-bit length in bytes follow at bits 66, 67, 101 and 133.
#define TRANSFER_WORDS(store, hbm, sram, length, matrix_wait)                   \
    [0] = (uint32_t)(matrix_wait) << 2,                                        \
    [1] = (uint32_t)(matrix_wait) >> 30,                                       \
    [2] = ((uint32_t)(store) << 2) | ((uint32_t)(hbm) << 3),                   \
    [3] = (uint32_t)((uint64_t)(hbm) >> 29) | ((uint32_t)(sram) << 5),         \
    [4] = ((uint32_t)(sram) >> 27) | ((uint32_t)(length) << 5),                \
    [5] = (uint32_t)(length) >> 27

static const uint32_t load_a[COMMAND_WORDS] = {
    TRANSFER_WORDS(0, HBM_A, SRAM_A, M * K, 0),
};
static const uint32_t load_b[COMMAND_WORDS] = {
    TRANSFER_WORDS(0, HBM_B, SRAM_B, K * N, 0),
};
static const uint32_t store_c[COMMAND_WORDS] = {
    TRANSFER_WORDS(1, HBM_C, SRAM_C, M * N * sizeof(int32_t), GEMM_COMPLETE),
};

// Matrix v1 uses word-aligned fields. Legacy output for unscaled INT8 inputs
// is signed INT32. The command clears the accumulators and writes C.
static const uint32_t gemm[COMMAND_WORDS] = {
    [0] = (1u << 8) | 1u,
    [1] = LOADS_COMPLETE,
    [3] = SRAM_A,
    [4] = SRAM_B,
    [5] = SRAM_C,
    [8] = M | (N << 16),
    [9] = K | (1u << 18) | (1u << 19),
};

static void submit(uint32_t queue_offset, uint32_t dependency, const uint32_t *record)
{
    const uint32_t vector_wait_offset =
        CONTROLLER_QUEUE_0_DEPENDENCY_1_OFFSET - CONTROLLER_QUEUE_0_DEPENDENCY_0_OFFSET;
    const uint32_t payload_offset =
        CONTROLLER_QUEUE_0_PAYLOAD_0_OFFSET - CONTROLLER_QUEUE_0_DEPENDENCY_0_OFFSET;
    const uint32_t commit_offset =
        CONTROLLER_QUEUE_0_COMMIT_OFFSET - CONTROLLER_QUEUE_0_DEPENDENCY_0_OFFSET;

    // The controller schedules from the sideband registers. Each unit receives
    // its own full record, including the corresponding waits.
    controller_write32(CONTROLLER_BASE, queue_offset, dependency);
    controller_write32(CONTROLLER_BASE, queue_offset + vector_wait_offset, 0);
    for (unsigned word = 0; word < COMMAND_WORDS; ++word) {
        controller_write32(CONTROLLER_BASE, queue_offset + payload_offset + word * 4,
                           record[word]);
    }
    controller_write32(CONTROLLER_BASE, queue_offset + commit_offset, 1);
}

int main(void)
{
    submit(CONTROLLER_QUEUE_0_DEPENDENCY_0_OFFSET, 0, load_a);
    submit(CONTROLLER_QUEUE_0_DEPENDENCY_0_OFFSET, 0, load_b);
    submit(CONTROLLER_QUEUE_1_DEPENDENCY_0_OFFSET, LOADS_COMPLETE, gemm);
    submit(CONTROLLER_QUEUE_0_DEPENDENCY_0_OFFSET, GEMM_COMPLETE, store_c);

    controller_write32(CONTROLLER_BASE, CONTROLLER_WAIT_TARGET_0_OFFSET, STORE_COMPLETE);
    controller_write32(CONTROLLER_BASE, CONTROLLER_WAIT_TARGET_1_OFFSET, GEMM_COMPLETE);
    controller_write32(CONTROLLER_BASE, CONTROLLER_WAIT_ARM_OFFSET, WAIT_MEMORY_AND_MATRIX);
    while ((controller_read32(CONTROLLER_BASE, CONTROLLER_WAIT_STATUS_OFFSET) &
            WAIT_SATISFIED) == 0) {
    }
    controller_write32(CONTROLLER_BASE, CONTROLLER_RESULT_OFFSET, RESULT_SUCCESS);
    controller_write32(CONTROLLER_BASE, CONTROLLER_FINISH_OFFSET, 1);
    return 0;
}
