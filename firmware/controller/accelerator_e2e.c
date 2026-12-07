#include "controller_regs.h"

_Static_assert(CONTROLLER_PAYLOAD_WIDTH == 512, "Commands use 16 payload words");
_Static_assert(CONTROLLER_COUNTER_WIDTH == 32, "Commands use 32-bit waits");

enum {
    CONTROLLER_BASE = 0x40000000u,
    COMMAND_WORDS = CONTROLLER_PAYLOAD_WIDTH / 32,
    HBM_A = 0x1000,
    HBM_B = 0x2000,
    HBM_C = 0x3000,
    HBM_ZERO = 0x4000,
    HBM_BIAS = 0x5000,
    HBM_RESULT = 0x6000,
    SRAM_A = 0x0000,
    SRAM_B = 0x0200,
    SRAM_C = 0x0400,
    SRAM_A_RAW = 0x0600,
    SRAM_ZERO = 0x0800,
    SRAM_BIAS = 0x0a00,
    SRAM_RESULT = 0x0c00,
    ROW_BYTES = 512,
    INPUTS = 8,
    CLASSES = 8,
    SAMPLES = 8,
    CLASSIFIER = 0,
    MATRIX_FAULT = 1,
    VECTOR_FAULT = 2,
    MEMORY_FAULT = 3,
    HBM_FAULT = 4,
    ODD_INT4 = 5,
    MNIST_MLP = 6,
    VECTOR_KERNEL = 7,
    VECTOR_KERNEL_FAULT = 8,
    QWEN_GATED_MLP = 9,
    QWEN_RMSNORM = 10,
    ODD_M = 5,
    ODD_N = 3,
    ODD_K = 7,
    INPUT_LOADS_COMPLETE = 10,
    COPY_COMPLETE = 2,
    GEMM_COMPLETE = 3,
    BIAS_COMPLETE = 4,
    STORE_COMPLETE = 12,
    WAIT_ALL_QUEUES = 7,
    RESULT_SUCCESS = 0x600dc0deu,
};

#define TRANSFER_WORDS(store, hbm, sram, length, matrix_wait, vector_wait)        \
    [0] = (uint32_t)(matrix_wait) << 2,                                         \
    [1] = ((uint32_t)(matrix_wait) >> 30) | ((uint32_t)(vector_wait) << 2),        \
    [2] = ((uint32_t)(vector_wait) >> 30) | ((uint32_t)(store) << 2) |            \
          ((uint32_t)(hbm) << 3),                                               \
    [3] = (uint32_t)((uint64_t)(hbm) >> 29) | ((uint32_t)(sram) << 5),            \
    [4] = ((uint32_t)(sram) >> 27) | ((uint32_t)(length) << 5),                   \
    [5] = (uint32_t)(length) >> 27

#define GEMM_WORDS(m, memory_wait, vector_wait)                                 \
    [0] = 0x101, [1] = (memory_wait), [2] = (vector_wait),                       \
    [3] = SRAM_A, [4] = SRAM_B, [5] = SRAM_C,                                   \
    [8] = (m) | (CLASSES << 16), [9] = INPUTS | (1u << 18) | (1u << 19)

#define VECTOR_HEADER(op, a, b, dst, memory_wait, matrix_wait)                 \
    [0] = ((uint32_t)(memory_wait) << 2) | 2u,                                \
    [1] = ((uint32_t)(memory_wait) >> 30) | ((uint32_t)(matrix_wait) << 2),   \
    [2] = ((uint32_t)(matrix_wait) >> 30) | ((uint32_t)(op) << 2) |           \
          ((uint32_t)(a) << 10),                                              \
    [3] = ((uint32_t)(a) >> 22) | ((uint32_t)(b) << 10),                      \
    [4] = ((uint32_t)(b) >> 22) | ((uint32_t)(dst) << 10)

#define VECTOR_WORDS(op, a, b, dst, memory_wait, matrix_wait, instr)            \
    VECTOR_HEADER(op, a, b, dst, memory_wait, matrix_wait),                     \
    [5] = ((uint32_t)(dst) >> 22) | ((uint32_t)(instr) << 11),                \
    [6] = (uint32_t)(instr) >> 21

#define VECTOR_RUN_WORDS(op, a, b, c, dst, memory_wait, matrix_wait, use_c)   \
    VECTOR_HEADER(op, a, b, dst, memory_wait, matrix_wait),                    \
    [5] = (uint32_t)(dst) >> 22,                                               \
    [6] = (uint32_t)(c) << 11,                                                  \
    [7] = ((uint32_t)(c) >> 21) | ((uint32_t)(use_c) << 11)

static const uint32_t loads[][COMMAND_WORDS] = {
    {TRANSFER_WORDS(0, HBM_A, SRAM_A_RAW, ROW_BYTES, 0, 0)},
    {TRANSFER_WORDS(0, HBM_ZERO, SRAM_ZERO, ROW_BYTES, 0, 0)},
    {TRANSFER_WORDS(0, HBM_B, SRAM_B, INPUTS * CLASSES, 0, 0)},
    {TRANSFER_WORDS(0, HBM_BIAS, SRAM_BIAS, ROW_BYTES, 0, 0)},
    {TRANSFER_WORDS(0, HBM_C, SRAM_C, ROW_BYTES, 0, 0)},
};
static const uint32_t copy_a[COMMAND_WORDS] = {
    VECTOR_WORDS(1, SRAM_A_RAW, SRAM_ZERO, SRAM_A, 4, 0, 0),
};
static const uint32_t gemm[COMMAND_WORDS] = {
    GEMM_WORDS(SAMPLES, INPUT_LOADS_COMPLETE, COPY_COMPLETE),
};
static const uint32_t add_bias[COMMAND_WORDS] = {
    VECTOR_WORDS(1, SRAM_C, SRAM_BIAS, SRAM_RESULT, INPUT_LOADS_COMPLETE, GEMM_COMPLETE, 0),
};
static const uint32_t store_logits[COMMAND_WORDS] = {
    TRANSFER_WORDS(1, HBM_RESULT, SRAM_RESULT, ROW_BYTES, GEMM_COMPLETE, BIAS_COMPLETE),
};

static const uint32_t packed_weights[COMMAND_WORDS] = {
    TRANSFER_WORDS(0, HBM_B, SRAM_B, (ODD_K * CLASSES + 1) / 2, 0, 0),
};
static const uint32_t odd_gemm[COMMAND_WORDS] = {
    [0] = 0x101, [1] = INPUT_LOADS_COMPLETE, [2] = COPY_COMPLETE,
    [3] = SRAM_A, [4] = SRAM_B, [5] = SRAM_C,
    [8] = ODD_M | (ODD_N << 16),
    [9] = ODD_K | (1u << 18) | (1u << 19) | (1u << 20) | (1u << 22),
};

enum { SUB_I32 = (1u << 29) | (10u << 22) | (3u << 18) | (1u << 8) };
static const uint32_t sub_bias[COMMAND_WORDS] = {
    VECTOR_WORDS(2, SRAM_C, SRAM_BIAS, SRAM_RESULT, INPUT_LOADS_COMPLETE, GEMM_COMPLETE, SUB_I32),
};

static const uint32_t invalid_matrix[COMMAND_WORDS] = {GEMM_WORDS(0, 0, 0)};
static const uint32_t invalid_vector[COMMAND_WORDS] = {
    VECTOR_WORDS(255, SRAM_A, SRAM_ZERO, SRAM_RESULT, 0, 0, 0),
};
static const uint32_t invalid_vector_run[COMMAND_WORDS] = {
    VECTOR_RUN_WORDS(3, SRAM_A, SRAM_B, SRAM_C, SRAM_RESULT, 0, 0, 0),
};
static const uint32_t invalid_memory[COMMAND_WORDS] = {
    TRANSFER_WORDS(0, HBM_A, SRAM_A, 0, 0, 0),
};

static void submit(uint32_t queue, uint32_t first_wait, uint32_t second_wait,
                   const uint32_t *record)
{
    const uint32_t base = CONTROLLER_BASE + queue;
    const uint32_t second_wait_offset =
        CONTROLLER_QUEUE_0_DEPENDENCY_1_OFFSET - CONTROLLER_QUEUE_0_DEPENDENCY_0_OFFSET;
    const uint32_t payload_offset =
        CONTROLLER_QUEUE_0_PAYLOAD_0_OFFSET - CONTROLLER_QUEUE_0_DEPENDENCY_0_OFFSET;
    const uint32_t commit_offset =
        CONTROLLER_QUEUE_0_COMMIT_OFFSET - CONTROLLER_QUEUE_0_DEPENDENCY_0_OFFSET;

    controller_write32(base, 0, first_wait);
    controller_write32(base, second_wait_offset, second_wait);
    for (unsigned word = 0; word < COMMAND_WORDS; ++word) {
        controller_write32(base, payload_offset + word * 4, record[word]);
    }
    controller_write32(base, commit_offset, 1);
}

enum {
    MEMORY_QUEUE = CONTROLLER_QUEUE_0_DEPENDENCY_0_OFFSET,
    MATRIX_QUEUE = CONTROLLER_QUEUE_1_DEPENDENCY_0_OFFSET,
    VECTOR_QUEUE = CONTROLLER_QUEUE_2_DEPENDENCY_0_OFFSET,
    MATRIX_CLEAR = 1u << 18,
    MATRIX_WRITE = 1u << 19,
    MATRIX_PACKED_INT8 = 4u << 22,
    MNIST_TILE = 8,
    MNIST_INPUTS = 197,
    MNIST_BATCHES = 2,
    MNIST_HIDDEN_GROUPS = 4,
    MNIST_CLASS_GROUPS = 2,
    MNIST_TILE_BYTES = MNIST_TILE * MNIST_TILE,
    MNIST_LOGIT_BYTES = MNIST_TILE_BYTES * sizeof(int32_t),
    MNIST_INPUT_BYTES = 4 * ROW_BYTES,
    MNIST_W1 = 0x10000,
    MNIST_X = 0x12000,
    MNIST_W2 = 0x13000,
    MNIST_B2 = 0x14000,
    MNIST_SIGN_BITS = 0x14800,
    MNIST_SHIFT_SEVEN = 0x14a00,
    MNIST_LOW_BITS = 0x14c00,
    MNIST_PREACTIVATIONS = 0x16000,
    MNIST_ACTIVATIONS = 0x17000,
    MNIST_LOGITS = 0x18000,
    MNIST_UNBIASED = 0x19000,
    MNIST_MASK = 0x19800,
    MNIST_SIGN = 0x19a00,
    MNIST_ZERO = 0x1a000,
    SIMD_AND_U32 = 43,
    SIMD_SHR_U32 = 67,
    SIMD_SUB_U32 = 11,
    SIMD_XOR_U32 = 51,
    MNIST_INPUTS_READY = 2 * (MNIST_HIDDEN_GROUPS + MNIST_BATCHES + 5),
};

static void submit_transfer(uint32_t store, uint32_t hbm, uint32_t sram, uint32_t length,
                            uint32_t matrix_wait, uint32_t vector_wait)
{
    const uint32_t record[COMMAND_WORDS] = {
        TRANSFER_WORDS(store, hbm, sram, length, matrix_wait, vector_wait),
    };
    submit(MEMORY_QUEUE, matrix_wait, vector_wait, record);
}

static void load_in_place(uint32_t address, uint32_t length)
{
    submit_transfer(0, address, address, length, 0, 0);
}

static void submit_matrix_tile(uint32_t a, uint32_t b, uint32_t c, uint32_t n, uint32_t k,
                               uint32_t flags, uint32_t mul, uint32_t shift,
                               uint32_t memory_wait, uint32_t vector_wait)
{
    const uint32_t record[COMMAND_WORDS] = {
        [0] = 0x101, [1] = memory_wait, [2] = vector_wait,
        [3] = a, [4] = b, [5] = c, [8] = SAMPLES | (n << 16),
        [9] = k | flags, [10] = mul, [11] = shift,
    };
    submit(MATRIX_QUEUE, memory_wait, vector_wait, record);
}

static void mnist_vector(uint32_t a, uint32_t b, uint32_t dst, uint32_t matrix_wait,
                         uint32_t op, uint32_t instruction)
{
    const uint32_t record[COMMAND_WORDS] = {
        VECTOR_WORDS(op, a, b, dst, MNIST_INPUTS_READY, matrix_wait, instruction),
    };
    submit(VECTOR_QUEUE, MNIST_INPUTS_READY, matrix_wait, record);
}

static void mnist_alu(uint32_t a, uint32_t b, uint32_t dst, uint32_t matrix_wait, uint32_t sig)
{
    // ALU.<sig> V2,V0,V1 uses P0 to select every lane.
    uint32_t instruction = (1u << 29) | (sig << 22) | (2u << 18) | (1u << 8);
    mnist_vector(a, b, dst, matrix_wait, 2, instruction);
}

static void finish_job(uint32_t memory, uint32_t matrix, uint32_t vector)
{
    controller_write32(CONTROLLER_BASE, CONTROLLER_WAIT_TARGET_0_OFFSET, memory);
    controller_write32(CONTROLLER_BASE, CONTROLLER_WAIT_TARGET_1_OFFSET, matrix);
    controller_write32(CONTROLLER_BASE, CONTROLLER_WAIT_TARGET_2_OFFSET, vector);
    controller_write32(CONTROLLER_BASE, CONTROLLER_WAIT_ARM_OFFSET, WAIT_ALL_QUEUES);
    while ((controller_read32(CONTROLLER_BASE, CONTROLLER_WAIT_STATUS_OFFSET) & 2u) == 0) {
    }
    controller_write32(CONTROLLER_BASE, CONTROLLER_RESULT_OFFSET, RESULT_SUCCESS);
    controller_write32(CONTROLLER_BASE, CONTROLLER_FINISH_OFFSET, 1);
}

#include "qwen_rmsnorm.h"

static void vector_kernel(void)
{
    enum {
        HBM_INTERMEDIATE = 0x7000,
        SRAM_INTERMEDIATE = 0x1000,
        SRAM_RELOADED = 0x1200,
        INPUTS_READY = 6,
        RELOAD_READY = 10,
        FIRST_VECTOR_DONE = 2,
        SECOND_VECTOR_DONE = 4,
    };
    const uint32_t first[COMMAND_WORDS] = {
        VECTOR_RUN_WORDS(3, SRAM_A, SRAM_B, SRAM_C, SRAM_INTERMEDIATE, INPUTS_READY, 0, 1),
    };
    const uint32_t second[COMMAND_WORDS] = {
        VECTOR_RUN_WORDS(3, SRAM_RELOADED, SRAM_B, SRAM_C, SRAM_RESULT, RELOAD_READY, 0, 1),
    };

    submit(VECTOR_QUEUE, INPUTS_READY, 0, first);
    submit(VECTOR_QUEUE, RELOAD_READY, 0, second);
    submit_transfer(0, HBM_A, SRAM_A, ROW_BYTES, 0, 0);
    submit_transfer(0, HBM_B, SRAM_B, ROW_BYTES, 0, 0);
    submit_transfer(0, HBM_C, SRAM_C, ROW_BYTES, 0, 0);
    // Round-trip the first output through HBM to a different SRAM row before reusing it.
    submit_transfer(1, HBM_INTERMEDIATE, SRAM_INTERMEDIATE, ROW_BYTES, 0, FIRST_VECTOR_DONE);
    submit_transfer(0, HBM_INTERMEDIATE, SRAM_RELOADED, ROW_BYTES, 0, 0);
    submit_transfer(1, HBM_RESULT, SRAM_RESULT, ROW_BYTES, 0, SECOND_VECTOR_DONE);
    finish_job(12, 0, SECOND_VECTOR_DONE);
}

static void mnist_mlp(void)
{
    uint32_t memory_done = MNIST_INPUTS_READY;
    uint32_t matrix_done = 0;
    uint32_t vector_done = 0;

    for (unsigned group = 0; group < MNIST_HIDDEN_GROUPS; ++group) {
        load_in_place(MNIST_W1 + group * MNIST_INPUT_BYTES, MNIST_INPUT_BYTES);
    }
    for (unsigned batch = 0; batch < MNIST_BATCHES; ++batch) {
        load_in_place(MNIST_X + batch * MNIST_INPUT_BYTES, MNIST_INPUT_BYTES);
    }
    load_in_place(MNIST_W2, MNIST_CLASS_GROUPS * MNIST_HIDDEN_GROUPS * ROW_BYTES);
    load_in_place(MNIST_B2, MNIST_CLASS_GROUPS * ROW_BYTES);
    load_in_place(MNIST_SIGN_BITS, 3 * ROW_BYTES);
    // Matrix writes only the tile bytes. SIMD reads the full SRAM row.
    submit_transfer(0, MNIST_ZERO, MNIST_PREACTIVATIONS,
                   MNIST_BATCHES * MNIST_HIDDEN_GROUPS * ROW_BYTES, 0, 0);
    submit_transfer(0, MNIST_ZERO, MNIST_UNBIASED,
                   MNIST_BATCHES * MNIST_CLASS_GROUPS * ROW_BYTES, 0, 0);

    for (unsigned batch = 0; batch < MNIST_BATCHES; ++batch) {
        uint32_t x = MNIST_X + batch * MNIST_INPUT_BYTES;
        uint32_t hidden_offset = batch * MNIST_HIDDEN_GROUPS * ROW_BYTES;
        for (unsigned group = 0; group < MNIST_HIDDEN_GROUPS; ++group) {
            uint32_t w1 = MNIST_W1 + group * MNIST_INPUT_BYTES;
            uint32_t offset = hidden_offset + group * ROW_BYTES;
            uint32_t raw = MNIST_PREACTIVATIONS + offset;
            uint32_t activation = MNIST_ACTIVATIONS + offset;

            // W1^T times X^T puts the sample bytes together for each hidden
            // channel. The last input feature folds in the hidden bias.
            submit_matrix_tile(w1, x, raw, MNIST_TILE, MNIST_INPUTS,
                               MATRIX_CLEAR | MATRIX_WRITE | MATRIX_PACKED_INT8,
                               1, 10, MNIST_INPUTS_READY, 0);
            matrix_done += 3;

            // Turn each packed byte's sign bit into a 0x7f mask for negative
            // bytes. Inverting that mask and ANDing with the input implements
            // ReLU independently for all four bytes of a SIMD word.
            mnist_alu(raw, MNIST_SIGN_BITS, MNIST_MASK, matrix_done, SIMD_AND_U32);
            mnist_alu(MNIST_MASK, MNIST_SHIFT_SEVEN, MNIST_SIGN, matrix_done, SIMD_SHR_U32);
            mnist_alu(MNIST_MASK, MNIST_SIGN, MNIST_SIGN, matrix_done, SIMD_SUB_U32);
            mnist_alu(MNIST_SIGN, MNIST_LOW_BITS, MNIST_MASK, matrix_done, SIMD_XOR_U32);
            mnist_alu(raw, MNIST_MASK, activation, matrix_done, SIMD_AND_U32);
            vector_done += 10;

            submit_transfer(1, raw, raw, MNIST_TILE_BYTES, matrix_done, 0);
            submit_transfer(1, activation, activation, MNIST_TILE_BYTES, matrix_done, vector_done);
            memory_done += 4;
        }

        uint32_t hidden_done = vector_done;
        for (unsigned classes = 0; classes < MNIST_CLASS_GROUPS; ++classes) {
            uint32_t offset = (batch * MNIST_CLASS_GROUPS + classes) * ROW_BYTES;
            uint32_t unbiased = MNIST_UNBIASED + offset;
            uint32_t logits = MNIST_LOGITS + offset;
            uint32_t n = classes == 0 ? MNIST_TILE : 2;

            // Keep each class tile's sums in Matrix across the four K tiles.
            for (unsigned group = 0; group < MNIST_HIDDEN_GROUPS; ++group) {
                uint32_t activation = MNIST_ACTIVATIONS + hidden_offset + group * ROW_BYTES;
                uint32_t w2 = MNIST_W2 + (classes * MNIST_HIDDEN_GROUPS + group) * ROW_BYTES;
                uint32_t flags = (group == 0 ? MATRIX_CLEAR : 0) |
                                 (group == MNIST_HIDDEN_GROUPS - 1 ? MATRIX_WRITE : 0);
                submit_matrix_tile(activation, w2, unbiased, n, MNIST_TILE, flags,
                                   0, 0, MNIST_INPUTS_READY, hidden_done);
                matrix_done += 3;
            }
            mnist_vector(unbiased, MNIST_B2 + classes * ROW_BYTES, logits, matrix_done, 1, 0);
            vector_done += 2;
            submit_transfer(1, logits, logits, MNIST_LOGIT_BYTES, matrix_done, vector_done);
            memory_done += 2;
        }
    }
    finish_job(memory_done, matrix_done, vector_done);
}

static void qwen_gated_mlp(void)
{
    enum {
        QWEN_GATE_ROW = 4,
        W_GATE = 0x20000,
        W_UP = 0x20200,
        W_DOWN = 0x20400,
        X = 0x20600,
        SCALE_EXPONENTS = 0x20800,
        GATE = 0x20a00,
        UP = 0x20c00,
        HIDDEN = 0x20e00,
        Y = 0x21000,
        SILU = 0x21200,
        TILE = 8,
        TILE_BYTES = TILE * TILE,
        TILE_I32_BYTES = TILE_BYTES * sizeof(int32_t),
        GATE_SHIFT = 7,
        UP_SHIFT = 7,
        INPUTS_READY = 10,
        GATE_READY = 3,
        UP_READY = 6,
        HIDDEN_READY = 2,
        Y_READY = 9,
        READBACK_READY = 26,
    };
    const uint32_t gated_mlp[COMMAND_WORDS] = {
        VECTOR_RUN_WORDS(QWEN_GATE_ROW, GATE, UP, SCALE_EXPONENTS, HIDDEN,
                         INPUTS_READY, UP_READY, 1),
    };
    const uint32_t write_tile = MATRIX_CLEAR | MATRIX_WRITE;
    const uint32_t write_i8_tile = write_tile | MATRIX_PACKED_INT8;

    load_in_place(W_GATE, TILE_BYTES);
    load_in_place(W_UP, TILE_BYTES);
    load_in_place(W_DOWN, TILE_BYTES);
    load_in_place(X, TILE_BYTES);
    load_in_place(SCALE_EXPONENTS, ROW_BYTES);

    // Multiply W[out][in] by X^T[in][token] so each output row keeps one
    // channel's tokens together. Matrix reads both operands in K-major order.
    submit_matrix_tile(W_GATE, X, GATE, TILE, TILE, write_i8_tile,
                       1, GATE_SHIFT, INPUTS_READY, 0);
    submit_matrix_tile(W_UP, X, UP, TILE, TILE, write_i8_tile,
                       1, UP_SHIFT, INPUTS_READY, 0);
    submit(VECTOR_QUEUE, INPUTS_READY, UP_READY, gated_mlp);
    submit_matrix_tile(W_DOWN, HIDDEN, Y, TILE, TILE, write_tile,
                       0, 0, INPUTS_READY, HIDDEN_READY);

    submit_transfer(1, GATE, GATE, TILE_BYTES, GATE_READY, 0);
    submit_transfer(1, UP, UP, TILE_BYTES, UP_READY, 0);
    submit_transfer(1, HIDDEN, HIDDEN, TILE_BYTES, UP_READY, HIDDEN_READY);
    // Each SiLU SRAM row holds one FP32 result per packed word. Compact those
    // four rows into consecutive 64-byte HBM words for readback.
    for (unsigned byte = 0; byte < sizeof(int32_t); ++byte) {
        submit_transfer(1, SILU + byte * TILE_BYTES, SILU + byte * ROW_BYTES,
                        TILE_BYTES, UP_READY, HIDDEN_READY);
    }
    submit_transfer(1, Y, Y, TILE_I32_BYTES, Y_READY, HIDDEN_READY);
    finish_job(READBACK_READY, Y_READY, HIDDEN_READY);
}

int main(void)
{
    const uint32_t memory = CONTROLLER_QUEUE_0_DEPENDENCY_0_OFFSET;
    const uint32_t matrix = CONTROLLER_QUEUE_1_DEPENDENCY_0_OFFSET;
    const uint32_t vector = CONTROLLER_QUEUE_2_DEPENDENCY_0_OFFSET;
    uint32_t scenario = controller_read32(CONTROLLER_BASE, CONTROLLER_JOB_ARG_OFFSET);
    if (scenario == MNIST_MLP) {
        mnist_mlp();
        return 0;
    }
    if (scenario == VECTOR_KERNEL) {
        vector_kernel();
        return 0;
    }
    if (scenario == QWEN_GATED_MLP) {
        qwen_gated_mlp();
        return 0;
    }
    if (scenario == QWEN_RMSNORM) {
        qwen_rmsnorm();
        return 0;
    }
    if (scenario != CLASSIFIER && scenario != ODD_INT4) {
        switch (scenario) {
        case MATRIX_FAULT: submit(matrix, 0, 0, invalid_matrix); break;
        case VECTOR_FAULT: submit(vector, 0, 0, invalid_vector); break;
        case VECTOR_KERNEL_FAULT: submit(vector, 0, 0, invalid_vector_run); break;
        case MEMORY_FAULT: submit(memory, 0, 0, invalid_memory); break;
        case HBM_FAULT: submit(memory, 0, 0, loads[0]); break;
        }
        for (;;) {
        }
    }

    // Submit dependent heads before their producers so the hardware queues
    // hold them until the required milestones become visible.
    submit(vector, 4, 0, copy_a);
    submit(matrix, INPUT_LOADS_COMPLETE, COPY_COMPLETE,
           scenario == ODD_INT4 ? odd_gemm : gemm);
    submit(vector, INPUT_LOADS_COMPLETE, GEMM_COMPLETE,
           scenario == ODD_INT4 ? sub_bias : add_bias);
    for (unsigned i = 0; i < sizeof loads / sizeof loads[0]; ++i) {
        submit(memory, 0, 0, scenario == ODD_INT4 && i == 2 ? packed_weights : loads[i]);
    }
    submit(memory, GEMM_COMPLETE, BIAS_COMPLETE, store_logits);

    finish_job(STORE_COMPLETE, GEMM_COMPLETE, BIAS_COMPLETE);
    return 0;
}
