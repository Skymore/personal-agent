// One model per recording. stdin: Int16 mono PCM samples. stdout: UTF-8 text.
// Both messages start with their byte count as a little-endian UInt32.
#include <whisper.h>
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>
#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#endif

int main(int argc, char **argv) {
    if (argc != 3) return 1;
#ifdef _WIN32
    _setmode(_fileno(stdin), _O_BINARY);
    _setmode(_fileno(stdout), _O_BINARY);
#endif
    auto *model = whisper_init_from_file_with_params(argv[1], whisper_context_default_params());
    if (!model) return 2;
    auto params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    params.language = argv[2];
    params.no_context = true; // Adjacent messages may be from different speakers.
    params.no_timestamps = true;
    params.print_progress = params.print_realtime = params.print_timestamps = false;
    params.greedy.best_of = 1;
    params.temperature_inc = 0;
    params.suppress_nst = true;

    std::vector<int16_t> samples;
    std::vector<float> audio;
    uint32_t bytes;
    while (std::fread(&bytes, sizeof(bytes), 1, stdin) == 1) {
        samples.resize(bytes / sizeof(int16_t));
        if (std::fread(samples.data(), sizeof(int16_t), samples.size(), stdin) != samples.size()) return 3;
        audio.assign(std::max<size_t>(WHISPER_SAMPLE_RATE, samples.size()), 0.f);
        std::transform(samples.begin(), samples.end(), audio.begin(), [](int16_t x) { return x / 32768.f; });
        if (whisper_full(model, params, audio.data(), static_cast<int>(audio.size())) != 0) return 4;
        std::string text;
        for (int i = 0; i < whisper_full_n_segments(model); ++i) {
            text += whisper_full_get_segment_text(model, i);
        }
        bytes = static_cast<uint32_t>(text.size());
        std::fwrite(&bytes, sizeof(bytes), 1, stdout);
        std::fwrite(text.data(), 1, bytes, stdout);
        std::fflush(stdout);
    }
    whisper_free(model);
}
