// Scribe's single-threaded WebAssembly bridge to whisper.cpp (MIT).
#include "whisper.h"
#include <emscripten/bind.h>
#include <fstream>
#include <string>
#include <vector>
static whisper_context *context = nullptr;
EMSCRIPTEN_BINDINGS(scribe_whisper) {
    emscripten::function("loadModel", emscripten::optional_override([]() {
        if (context) return true;
        auto params = whisper_context_default_params();
        params.use_gpu = false;
        context = whisper_init_from_file_with_params("/model.bin", params);
        return context != nullptr;
    }));
    emscripten::function("transcribe", emscripten::optional_override([](const std::string &language) {
        if (!context) return std::string("ERROR: model unavailable");
        std::ifstream file("/audio.pcm", std::ios::binary | std::ios::ate);
        const auto bytes = file.tellg();
        if (bytes <= 0 || bytes > 16000 * 2 * 61 || bytes % 2 != 0)
            return std::string("ERROR: invalid recording");
        std::vector<int16_t> raw(static_cast<size_t>(bytes) / 2);
        file.seekg(0); file.read(reinterpret_cast<char *>(raw.data()), bytes);
        if (!file) return std::string("ERROR: incomplete recording");
        std::vector<float> pcm(raw.size());
        for (size_t i = 0; i < raw.size(); ++i) pcm[i] = raw[i] / 32768.0f;
        auto params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
        params.n_threads = 1;
        params.language = whisper_lang_id(language.c_str()) >= 0 ? language.c_str() : "auto";
        params.print_realtime = false; params.print_progress = false;
        params.print_timestamps = false; params.print_special = false;
        params.no_context = true;
        if (whisper_full(context, params, pcm.data(), static_cast<int>(pcm.size())) != 0)
            return std::string("ERROR: transcription failed");
        std::string result;
        for (int i = 0; i < whisper_full_n_segments(context); ++i)
            result += whisper_full_get_segment_text(context, i);
        return result;
    }));
}
