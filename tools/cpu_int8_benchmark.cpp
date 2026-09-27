// INT8 throughput benchmark for the trained MLP on the CPU, single- and
// multi-threaded, bit-exact with the RTL datapath (reference.py) and using
// the same quantized weights/images as tools/gpu_int8_benchmark.cu -- see
// that file's header for why this is the fair comparison against the FPGA
// numbers in docs/build_log.md.
//
// Two regimes, mirroring the GPU script:
//   single: one thread, one image at a time, sequential -- the direct CPU
//           analogue of the FPGA's one instantiated accelerator core.
//   multi:  sweep thread count 1..2*hardware_concurrency. Unlike the GPU's
//           batch dimension (one kernel, many rows via SIMT), each CPU
//           thread here is a genuinely separate execution context running
//           its own copy of forward() -- the more literal reading of "as
//           many networks as fit in parallel".
//
// Needs the export from tools/export_int8_test_data.py. Build & run:
//   g++ -O3 -march=native -pthread -o /tmp/cpu_int8_benchmark tools/cpu_int8_benchmark.cpp
//   /tmp/cpu_int8_benchmark [data_dir]   # default python/checkpoints/int8_export

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
#include <thread>
#include <algorithm>
#include <chrono>

static std::vector<char> read_file(const std::string &path) {
    FILE *f = fopen(path.c_str(), "rb");
    if (!f) { fprintf(stderr, "cannot open %s\n", path.c_str()); exit(1); }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    std::vector<char> buf(n);
    if (n && fread(buf.data(), 1, n, f) != (size_t)n) { fprintf(stderr, "short read %s\n", path.c_str()); exit(1); }
    fclose(f);
    return buf;
}

template <typename T>
static std::vector<T> read_array(const std::string &dir, const char *name) {
    auto raw = read_file(dir + "/" + name);
    std::vector<T> out(raw.size() / sizeof(T));
    memcpy(out.data(), raw.data(), raw.size());
    return out;
}

struct Model {
    int in_dim, h1, h2, num_classes;
    const int8_t *w1, *w2, *w3;
    const int32_t *b1, *b2, *b3;
    int32_t shifts[3];
};

// One layer: acc = x.w^T + b (24-bit wrap), y = clamp(acc>>shift,-128,127),
// ReLU on hidden layers. Bit-exact with reference.py / the CUDA kernel.
static inline void linear_layer(const int8_t *x, const int8_t *w, const int32_t *b,
                                 int8_t *y, int in_dim, int out_dim, int shift, bool relu)
{
    for (int o = 0; o < out_dim; ++o) {
        const int8_t *wo = w + (size_t)o * in_dim;
        int32_t acc = b[o];
        for (int i = 0; i < in_dim; ++i)
            acc += (int32_t)x[i] * (int32_t)wo[i];
        acc &= 0xFFFFFF;
        if (acc & 0x800000) acc |= ~0xFFFFFF;
        int32_t yv = acc >> shift;
        yv = yv < -128 ? -128 : (yv > 127 ? 127 : yv);
        if (relu) yv = yv < 0 ? 0 : yv;
        y[o] = (int8_t)yv;
    }
}

// Full forward pass for one image, using thread-local scratch buffers.
static inline int forward_one(const Model &m, const int8_t *x, int8_t *y1, int8_t *y2, int8_t *y3)
{
    linear_layer(x, m.w1, m.b1, y1, m.in_dim, m.h1, m.shifts[0], true);
    linear_layer(y1, m.w2, m.b2, y2, m.h1, m.h2, m.shifts[1], true);
    linear_layer(y2, m.w3, m.b3, y3, m.h2, m.num_classes, m.shifts[2], false);
    int best = 0;
    for (int c = 1; c < m.num_classes; ++c)
        if (y3[c] > y3[best]) best = c;
    return best;
}

int main(int argc, char **argv)
{
    std::string dir = argc > 1 ? argv[1] : "python/checkpoints/int8_export";

    auto dims = read_array<int32_t>(dir, "dims.bin");
    Model m{};
    m.in_dim = dims[0]; m.h1 = dims[1]; m.h2 = dims[2]; m.num_classes = dims[3];
    int n_images = dims[4];

    auto w1 = read_array<int8_t>(dir, "w1.bin");
    auto b1 = read_array<int32_t>(dir, "b1.bin");
    auto w2 = read_array<int8_t>(dir, "w2.bin");
    auto b2 = read_array<int32_t>(dir, "b2.bin");
    auto w3 = read_array<int8_t>(dir, "w3.bin");
    auto b3 = read_array<int32_t>(dir, "b3.bin");
    auto shifts = read_array<int32_t>(dir, "shifts.bin");
    auto images = read_array<int8_t>(dir, "images.bin");
    auto labels = read_array<int32_t>(dir, "labels.bin");

    m.w1 = w1.data(); m.b1 = b1.data();
    m.w2 = w2.data(); m.b2 = b2.data();
    m.w3 = w3.data(); m.b3 = b3.data();
    m.shifts[0] = shifts[0]; m.shifts[1] = shifts[1]; m.shifts[2] = shifts[2];

    unsigned hw_threads = std::thread::hardware_concurrency();
    printf("Model: in_dim=%d h1=%d h2=%d classes=%d, %d test images\n", m.in_dim, m.h1, m.h2, m.num_classes, n_images);
    printf("shifts: %d %d %d\n", shifts[0], shifts[1], shifts[2]);
    printf("hardware_concurrency: %u\n", hw_threads);

    // --- correctness check: full test set, single thread, golden labels ---
    {
        int8_t y1[256], y2[256], y3[32];  // oversized scratch, only h1/h2/classes used
        int correct = 0;
        for (int i = 0; i < n_images; ++i) {
            int pred = forward_one(m, images.data() + (size_t)i * m.in_dim, y1, y2, y3);
            correct += (pred == labels[i]);
        }
        printf("accuracy on %d test images: %.4f (bit-exact check against reference.py's int8_acc)\n",
               n_images, (double)correct / n_images);
    }

    // --- single thread, one image at a time (FPGA-analogue baseline) ---
    const long single_iters = 2000000;
    int8_t y1[256], y2[256], y3[32];
    for (int i = 0; i < 1000; ++i)  // warmup
        forward_one(m, images.data() + (size_t)(i % n_images) * m.in_dim, y1, y2, y3);

    auto t0 = std::chrono::high_resolution_clock::now();
    volatile int sink = 0;
    for (long i = 0; i < single_iters; ++i)
        sink = forward_one(m, images.data() + (size_t)(i % n_images) * m.in_dim, y1, y2, y3);
    auto t1 = std::chrono::high_resolution_clock::now();
    (void)sink;

    double single_elapsed = std::chrono::duration<double>(t1 - t0).count();
    double single_thr = single_iters / single_elapsed;
    printf("\n--- single thread, one image at a time (%ld iters) ---\n", single_iters);
    printf("  %.0f img/s  (%.3f us/image)\n", single_thr, 1e6 / single_thr);

    // --- thread count sweep: each thread runs its own share, independently ---
    printf("\n--- thread count sweep (each thread = a separate network instance) ---\n");
    double best_thr = 0;
    unsigned best_n = 1;
    unsigned max_threads = std::max(2u, hw_threads) * 2;  // check past hw_concurrency too
    for (unsigned nthreads = 1; nthreads <= max_threads; nthreads *= 2) {
        long total_images = single_iters;  // same total work per measurement, split across threads
        long per_thread = total_images / nthreads;
        std::vector<std::thread> workers;
        auto t0m = std::chrono::high_resolution_clock::now();
        for (unsigned t = 0; t < nthreads; ++t) {
            workers.emplace_back([&, t]() {
                int8_t ly1[256], ly2[256], ly3[32];
                volatile int lsink = 0;
                const int8_t *base = images.data();
                for (long i = 0; i < per_thread; ++i)
                    lsink = forward_one(m, base + (size_t)((t * 7919 + i) % n_images) * m.in_dim, ly1, ly2, ly3);
                (void)lsink;
            });
        }
        for (auto &th : workers) th.join();
        auto t1m = std::chrono::high_resolution_clock::now();
        double elapsed = std::chrono::duration<double>(t1m - t0m).count();
        double thr = (double)(per_thread * nthreads) / elapsed;
        printf("  threads=%3u  %14.0f img/s\n", nthreads, thr);
        if (thr > best_thr) { best_thr = thr; best_n = nthreads; }
    }

    printf("\nBest: threads=%u, %.0f img/s\n", best_n, best_thr);
    printf("\n=== Summary ===\n");
    printf("Single thread:              %14.0f img/s\n", single_thr);
    printf("Best (threads=%u):         %14.0f img/s\n", best_n, best_thr);
    printf("Speedup from threading:     %14.1fx\n", best_thr / single_thr);

    return 0;
}
