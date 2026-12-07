static void qwen_rmsnorm(void)
{
    enum {
        NORM_BYTES = 2048 * sizeof(uint32_t),
        NORM_INPUT = 0x20000,
        NORM_WEIGHTS = 0x22000,
        NORM_CONSTANTS = 0x24000,
        NORM_OUTPUT = 0x26000,
        NORM_INPUTS_READY = 6,
        NORM_VECTOR_DONE = 2,
    };
    static const uint32_t norm[COMMAND_WORDS] = {
        VECTOR_HEADER(5, NORM_INPUT, NORM_WEIGHTS, NORM_OUTPUT, NORM_INPUTS_READY, 0),
        [5] = NORM_OUTPUT >> 22,
        [6] = (uint32_t)NORM_CONSTANTS << 11,
        [7] = (NORM_CONSTANTS >> 21) | (1u << 11),
    };

    submit(VECTOR_QUEUE, NORM_INPUTS_READY, 0, norm);
    submit_transfer(0, NORM_INPUT, NORM_INPUT, NORM_BYTES, 0, 0);
    submit_transfer(0, NORM_WEIGHTS, NORM_WEIGHTS, NORM_BYTES, 0, 0);
    submit_transfer(0, NORM_CONSTANTS, NORM_CONSTANTS, ROW_BYTES, 0, 0);
    submit_transfer(1, NORM_OUTPUT, NORM_OUTPUT, NORM_BYTES, 0, NORM_VECTOR_DONE);
    finish_job(8, 0, NORM_VECTOR_DONE);
}
