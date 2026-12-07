// Capture the inputs and outputs of the first post-attention RMSNorm during prefill.
#include "ggml-backend.h"
#include "llama.h"

#include <array>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <vector>

namespace {
constexpr int tokens = 8;
constexpr int hidden = 2048;
struct Capture {
    std::filesystem::path output;
    std::array<bool, 2> captured{};
    bool failed = false;
};

bool capture_tensor(ggml_tensor *tensor, bool ask, void *opaque) {
    auto &capture = *static_cast<Capture *>(opaque);
    constexpr std::array<const char *, 2> names{"attn_residual-0", "attn_post_norm-0"};
    for (size_t index = 0; index < names.size(); ++index) {
        if (std::strcmp(tensor->name, names[index]) != 0) continue;
        if (ask) return true;
        if (capture.captured[index] || tensor->type != GGML_TYPE_F32 ||
            tensor->ne[0] != hidden || tensor->ne[1] != tokens ||
            ggml_nelements(tensor) != hidden * tokens || !ggml_is_contiguous(tensor)) {
            std::cerr << "Unexpected shape, type or duplicate tensor: " << tensor->name << '\n';
            capture.failed = true;
            return false;
        }
        std::vector<float> values(hidden * tokens);
        ggml_backend_tensor_get(tensor, values.data(), 0, ggml_nbytes(tensor));
        std::ofstream file(capture.output / (std::string(tensor->name) + ".f32"), std::ios::binary);
        file.write(reinterpret_cast<const char *>(values.data()), ggml_nbytes(tensor));
        file.close();
        capture.captured[index] = file.good();
        capture.failed |= !file.good();
        return file.good();
    }
    return !ask;
}
} // namespace

int main(int argc, char **argv) {
    if (argc != 3) {
        std::cerr << "Usage: capture-qwen-layer MODEL.gguf OUTPUT_DIRECTORY\n";
        return 1;
    }
    std::filesystem::create_directories(argv[2]);
    Capture capture{argv[2]};
    ggml_backend_load_all();
    llama_backend_init();
    auto model_params = llama_model_default_params();
    model_params.n_gpu_layers = 0;
    llama_model *model = llama_model_load_from_file(argv[1], model_params);
    if (!model) return 1;
    auto params = llama_context_default_params();
    params.n_ctx = 64;
    params.n_batch = params.n_ubatch = tokens;
    params.n_threads = params.n_threads_batch = 4;
    params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED;
    params.offload_kqv = params.op_offload = false;
    params.cb_eval = capture_tensor;
    params.cb_eval_user_data = &capture;
    auto *ctx = llama_init_from_model(model, params);
    if (!ctx) return 1;
    // First eight tokens of the QwenProfiling prefill workload.
    std::array<llama_token, tokens> ids{760, 7193, 314, 411, 51797, 369, 310, 11969};
    int rc = llama_decode(ctx, llama_batch_get_one(ids.data(), tokens));
    llama_synchronize(ctx);
    llama_free(ctx);
    llama_model_free(model);
    llama_backend_free();
    if (rc != 0 || capture.failed || !capture.captured[0] || !capture.captured[1]) {
        std::cerr << "Failed to capture both RMSNorm tensors, llama_decode returned " << rc << '\n';
        return 1;
    }
    return 0;
}
