// INT8 throughput benchmark for the trained MLP, bit-exact with the RTL
// datapath (python/src/mnist_fpga/reference.py) and using the *same*
// quantized weights the FPGA runs (checkpoints/mlp_int8_hw.npz), on the
// same MNIST test images -- for a fair comparison against the FPGA numbers
// in docs/build_log.md, unlike tools/gpu_benchmark.py which used fp32
// weights and random input tensors.
//
// Per layer, matching reference.py exactly:
//   acc = sum_i x_i * w_ji + b_j          (24-bit two's complement, wraps)
//   y_j = clamp(acc >> shift, -128, 127)  (arithmetic/floor shift)
//   y_j = max(y_j, 0)                     (hidden layers only)
//   label = argmax(y)                     (strict '>', lowest index wins ties)
//
// Data files are produced by tools/export_int8_test_data.py (run that
// first). Build & run in WSL2 (needs nvcc + the CUDA-capable driver):
//
//   nvcc -O3 -arch=sm_86 -o /tmp/gpu_int8_benchmark tools/gpu_int8_benchmark.cu
//   /tmp/gpu_int8_benchmark [data_dir]   # default python/checkpoints/int8_export

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <string>
#include <algorithm>
#include <chrono>
#include <cuda_runtime.h>

#define CUDA_CHECK(call) do { \
    cudaError_t err = (call); \
    if (err != cudaSuccess) { \
        fprintf(stderr, "CUDA error %s:%d: %s\n", __FILE__, __LINE__, cudaGetErrorString(err)); \
        exit(1); \
    } \
} while (0)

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

// One thread per (image, output neuron); each thread does the full dot
// product over in_dim. Layers are tiny (<=196 in, <=64 out) so this is
// launch/latency bound at low batch, matching the fp32 benchmark's regime.
__global__ void linear_layer_int8(
    const int8_t *__restrict__ x, const int8_t *__restrict__ w, const int32_t *__restrict__ b,
    int8_t *__restrict__ y, int batch, int in_dim, int out_dim, int shift, bool relu)
{
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx >= batch * out_dim) return;
    int img = idx / out_dim;
    int o = idx % out_dim;
    const int8_t *xi = x + (size_t)img * in_dim;
    const int8_t *wo = w + (size_t)o * in_dim;

    int32_t acc = b[o];
    for (int i = 0; i < in_dim; ++i)
        acc += (int32_t)xi[i] * (int32_t)wo[i];

    // wrap to 24-bit two's complement, like reference.py's wrap()
    acc &= 0xFFFFFF;
    if (acc & 0x800000) acc |= ~0xFFFFFF;

    int32_t yv = acc >> shift;  // arithmetic shift on a signed 32-bit int = floor, matches reference.py
    yv = yv < -128 ? -128 : (yv > 127 ? 127 : yv);
    if (relu) yv = yv < 0 ? 0 : yv;
    y[(size_t)img * out_dim + o] = (int8_t)yv;
}

__global__ void argmax_kernel(const int8_t *__restrict__ logits, int32_t *__restrict__ pred, int batch, int num_classes)
{
    int img = blockIdx.x * blockDim.x + threadIdx.x;
    if (img >= batch) return;
    const int8_t *row = logits + (size_t)img * num_classes;
    int best = 0;
    int8_t bestv = row[0];
    for (int c = 1; c < num_classes; ++c)
        if (row[c] > bestv) { bestv = row[c]; best = c; }  // strict '>', matches argmax.v
    pred[img] = best;
}

struct Model {
    int in_dim, h1, h2, num_classes;
    int8_t *w1, *w2, *w3;
    int32_t *b1, *b2, *b3;
    int32_t shifts[3];
};

static void launch_forward(const Model &m, const int8_t *x_dev, int batch,
                            int8_t *y1, int8_t *y2, int8_t *y3, int32_t *pred_dev)
{
    const int threads = 128;
    auto blocks = [&](int total) { return (total + threads - 1) / threads; };

    linear_layer_int8<<<blocks(batch * m.h1), threads>>>(x_dev, m.w1, m.b1, y1, batch, m.in_dim, m.h1, m.shifts[0], true);
    linear_layer_int8<<<blocks(batch * m.h2), threads>>>(y1, m.w2, m.b2, y2, batch, m.h1, m.h2, m.shifts[1], true);
    linear_layer_int8<<<blocks(batch * m.num_classes), threads>>>(y2, m.w3, m.b3, y3, batch, m.h2, m.num_classes, m.shifts[2], false);
    argmax_kernel<<<blocks(batch), threads>>>(y3, pred_dev, batch, m.num_classes);
}

static double bench_batch(const Model &m, const int8_t *x_dev, int batch, int iters,
                           int8_t *y1, int8_t *y2, int8_t *y3, int32_t *pred_dev)
{
    for (int i = 0; i < 10; ++i)
        launch_forward(m, x_dev, batch, y1, y2, y3, pred_dev);
    CUDA_CHECK(cudaDeviceSynchronize());

    auto t0 = std::chrono::high_resolution_clock::now();
    for (int i = 0; i < iters; ++i)
        launch_forward(m, x_dev, batch, y1, y2, y3, pred_dev);
    CUDA_CHECK(cudaDeviceSynchronize());
    auto t1 = std::chrono::high_resolution_clock::now();

    double elapsed = std::chrono::duration<double>(t1 - t0).count();
    return ((double)iters * batch) / elapsed;
}

int main(int argc, char **argv)
{
    std::string dir = argc > 1 ? argv[1] : "python/checkpoints/int8_export";

    auto dims = read_array<int32_t>(dir, "dims.bin");  // [in_dim, h1, h2, num_classes, n_images]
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

    printf("Model: in_dim=%d h1=%d h2=%d classes=%d, %d test images\n", m.in_dim, m.h1, m.h2, m.num_classes, n_images);
    printf("shifts: %d %d %d\n", shifts[0], shifts[1], shifts[2]);

    cudaDeviceProp prop;
    CUDA_CHECK(cudaGetDeviceProperties(&prop, 0));
    printf("GPU: %s\n", prop.name);

    CUDA_CHECK(cudaMalloc(&m.w1, w1.size())); CUDA_CHECK(cudaMemcpy(m.w1, w1.data(), w1.size(), cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMalloc(&m.b1, b1.size() * 4)); CUDA_CHECK(cudaMemcpy(m.b1, b1.data(), b1.size() * 4, cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMalloc(&m.w2, w2.size())); CUDA_CHECK(cudaMemcpy(m.w2, w2.data(), w2.size(), cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMalloc(&m.b2, b2.size() * 4)); CUDA_CHECK(cudaMemcpy(m.b2, b2.data(), b2.size() * 4, cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMalloc(&m.w3, w3.size())); CUDA_CHECK(cudaMemcpy(m.w3, w3.data(), w3.size(), cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMalloc(&m.b3, b3.size() * 4)); CUDA_CHECK(cudaMemcpy(m.b3, b3.data(), b3.size() * 4, cudaMemcpyHostToDevice));
    m.shifts[0] = shifts[0]; m.shifts[1] = shifts[1]; m.shifts[2] = shifts[2];

    int8_t *images_dev;
    CUDA_CHECK(cudaMalloc(&images_dev, images.size()));
    CUDA_CHECK(cudaMemcpy(images_dev, images.data(), images.size(), cudaMemcpyHostToDevice));

    const int max_batch = 1 << 18;  // 262,144, same ceiling gpu_benchmark.py saturated at

    // Padded device buffer for the batch sweep: real test images tiled
    // cyclically up to max_batch, so every batch size gets a contiguous
    // block of real (repeated, not random) pixel data.
    std::vector<int8_t> padded((size_t)max_batch * m.in_dim);
    for (int i = 0; i < max_batch; ++i)
        memcpy(&padded[(size_t)i * m.in_dim], &images[(size_t)(i % n_images) * m.in_dim], m.in_dim);
    int8_t *padded_dev;
    CUDA_CHECK(cudaMalloc(&padded_dev, padded.size()));
    CUDA_CHECK(cudaMemcpy(padded_dev, padded.data(), padded.size(), cudaMemcpyHostToDevice));

    int8_t *y1, *y2, *y3; int32_t *pred_dev;
    CUDA_CHECK(cudaMalloc(&y1, (size_t)max_batch * m.h1));
    CUDA_CHECK(cudaMalloc(&y2, (size_t)max_batch * m.h2));
    CUDA_CHECK(cudaMalloc(&y3, (size_t)max_batch * m.num_classes));
    CUDA_CHECK(cudaMalloc(&pred_dev, (size_t)max_batch * 4));

    // --- correctness check: full test set, one shot, compare to golden labels ---
    {
        launch_forward(m, images_dev, n_images, y1, y2, y3, pred_dev);
        CUDA_CHECK(cudaDeviceSynchronize());
        std::vector<int32_t> pred(n_images);
        CUDA_CHECK(cudaMemcpy(pred.data(), pred_dev, (size_t)n_images * 4, cudaMemcpyDeviceToHost));
        int correct = 0;
        for (int i = 0; i < n_images; ++i) correct += (pred[i] == labels[i]);
        printf("accuracy on %d test images: %.4f (bit-exact check against reference.py's int8_acc)\n",
               n_images, (double)correct / n_images);
    }

    // --- single network, batch=1, host-synced per call ---
    // Images cycle through the real test set one at a time, like the
    // FPGA's UART 'I' stream (one distinct real image per call), not one
    // image reused.
    const int single_iters = 5000;
    for (int i = 0; i < 50; ++i)
        launch_forward(m, images_dev + (size_t)(i % n_images) * m.in_dim, 1, y1, y2, y3, pred_dev);
    CUDA_CHECK(cudaDeviceSynchronize());

    auto t0 = std::chrono::high_resolution_clock::now();
    for (int i = 0; i < single_iters; ++i) {
        launch_forward(m, images_dev + (size_t)(i % n_images) * m.in_dim, 1, y1, y2, y3, pred_dev);
        CUDA_CHECK(cudaDeviceSynchronize());
    }
    auto t1 = std::chrono::high_resolution_clock::now();
    double single_elapsed = std::chrono::duration<double>(t1 - t0).count();
    double single_thr = single_iters / single_elapsed;
    printf("\n--- single network, batch=1, synchronized per call (%d iters) ---\n", single_iters);
    printf("  %.0f img/s  (%.1f us/image)\n", single_thr, 1e6 / single_thr);

    // --- batch size sweep (throughput plateau) ---
    printf("\n--- batch size sweep (looking for the throughput plateau) ---\n");
    double best_thr = 0;
    int best_batch = 1, plateaued = 0;
    for (int batch = 1; batch <= max_batch; batch *= 4) {
        int iters = std::max(5, std::min(200, 20000 / batch));
        double thr = bench_batch(m, padded_dev, batch, iters, y1, y2, y3, pred_dev);
        printf("  batch=%8d  %14.0f img/s\n", batch, thr);
        if (thr > best_thr * 1.02) { best_thr = thr; best_batch = batch; plateaued = 0; }
        else if (++plateaued >= 2) break;
    }

    printf("\nBest: batch=%d, %.0f img/s\n", best_batch, best_thr);
    printf("\n=== Summary ===\n");
    printf("Single-image (batch=1):     %14.0f img/s\n", single_thr);
    printf("Saturated batch (batch=%d): %14.0f img/s\n", best_batch, best_thr);
    printf("Speedup from batching:      %14.1fx\n", best_thr / single_thr);

    return 0;
}
