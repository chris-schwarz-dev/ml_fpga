// MNIST INT8 MLP inference on an Arduino Uno (ATmega328P @ 16MHz), bit-exact
// with the RTL datapath (python/src/mnist_fpga/reference.py) and with
// tools/gpu_int8_benchmark.cu / tools/cpu_int8_benchmark.cpp -- the low end
// of the FPGA vs CPU vs GPU throughput comparison in docs/build_log.md.
//
// Weights and a small sample of real MNIST test images/labels live in
// model_data.h, generated from the same checkpoints/mlp_int8_hw.npz the
// FPGA build uses -- see tools/gen_arduino_header.py. Regenerate that file
// if the checkpoint changes; don't hand-edit it.
//
// The Uno has no cycle counter accessible without touching timers already
// used by millis()/micros(), so throughput is measured via micros()
// (4us resolution) over many repeated inferences, then converted to
// cycles/image using F_CPU (16,000,000 Hz, the Uno's fixed clock -- no
// dynamic boost to worry about, unlike the CPU/GPU numbers).
//
// Flash usage: ~21.3KB of PROGMEM data + sketch code, well under the Uno's
// 32KB. SRAM usage: a few hundred bytes of activation scratch, well under
// the Uno's 2KB.

#include "model_data.h"

static int8_t y1[H1];
static int8_t y2[H2];
static int8_t y3[NUM_CLASSES];

// Same math as reference.py / the CUDA and CPU benchmarks: 24-bit
// two's-complement wrapping accumulator, arithmetic shift, clamp to
// int8, ReLU on hidden layers only.
static void linear_layer(const int8_t *x, const int8_t *w, const int32_t *b,
                          int8_t *y, uint8_t in_dim, uint8_t out_dim,
                          int32_t shift, bool relu)
{
    for (uint8_t o = 0; o < out_dim; ++o) {
        const int8_t *wo = w + (uint16_t)o * in_dim;
        int32_t acc = (int32_t)pgm_read_dword(&b[o]);
        for (uint8_t i = 0; i < in_dim; ++i) {
            int8_t wv = (int8_t)pgm_read_byte(&wo[i]);
            acc += (int32_t)x[i] * (int32_t)wv;
        }
        acc &= 0x00FFFFFFL;
        if (acc & 0x00800000L) acc |= ~0x00FFFFFFL;
        int32_t yv = acc >> shift;
        yv = yv < -128 ? -128 : (yv > 127 ? 127 : yv);
        if (relu) yv = yv < 0 ? 0 : yv;
        y[o] = (int8_t)yv;
    }
}

static uint8_t forward_one(const int8_t *x)
{
    linear_layer(x, W1, BIAS1, y1, IN_DIM, H1, SHIFT1, true);
    linear_layer(y1, W2, BIAS2, y2, H1, H2, SHIFT2, true);
    linear_layer(y2, W3, BIAS3, y3, H2, NUM_CLASSES, SHIFT3, false);
    uint8_t best = 0;
    for (uint8_t c = 1; c < NUM_CLASSES; ++c)
        if (y3[c] > y3[best]) best = c;
    return best;
}

// Classic Arduino free-SRAM probe: distance from the current stack pointer
// down to the top of the heap (or start of heap if nothing's been malloc'd).
extern int __heap_start, *__brkval;
static int free_ram()
{
    int v;
    return (int)&v - (__brkval == 0 ? (int)&__heap_start : (int)__brkval);
}

void setup()
{
    Serial.begin(115200);
    while (!Serial) {}
    delay(1500);  // let the USB-serial bridge settle after auto-reset
    Serial.println(F("MNIST INT8 MLP on Arduino Uno (ATmega328P @ 16MHz)"));
    Serial.print(F("in_dim=")); Serial.print(IN_DIM);
    Serial.print(F(" h1=")); Serial.print(H1);
    Serial.print(F(" h2=")); Serial.print(H2);
    Serial.print(F(" classes=")); Serial.println(NUM_CLASSES);
    Serial.print(F("free RAM: ")); Serial.print(free_ram()); Serial.println(F(" bytes"));
    Serial.flush();

    // --- correctness check on the embedded sample images ---
    int8_t x[IN_DIM];
    uint8_t correct = 0;
    for (uint8_t n = 0; n < N_SAMPLES; ++n) {
        for (uint16_t i = 0; i < IN_DIM; ++i)
            x[i] = (int8_t)pgm_read_byte(&SAMPLE_IMAGES[(uint16_t)n * IN_DIM + i]);
        uint8_t pred = forward_one(x);
        uint8_t label = pgm_read_byte(&SAMPLE_LABELS[n]);
        if (pred == label) correct++;
        Serial.print('.');
        Serial.flush();
    }
    Serial.println();
    Serial.print(F("free RAM after correctness loop: ")); Serial.print(free_ram()); Serial.println(F(" bytes"));
    Serial.flush();
    Serial.print(F("accuracy on "));
    Serial.print(N_SAMPLES);
    Serial.print(F(" embedded sample images: "));
    Serial.print(correct);
    Serial.print('/');
    Serial.println(N_SAMPLES);

    // --- throughput: repeat one image many times, time with micros() ---
    for (uint16_t i = 0; i < IN_DIM; ++i)
        x[i] = (int8_t)pgm_read_byte(&SAMPLE_IMAGES[i]);

    const uint16_t warmup_iters = 20;
    for (uint16_t i = 0; i < warmup_iters; ++i)
        (void)forward_one(x);

    const uint16_t iters = 200;
    unsigned long t0 = micros();
    volatile uint8_t sink = 0;
    for (uint16_t i = 0; i < iters; ++i)
        sink = forward_one(x);
    unsigned long t1 = micros();
    (void)sink;

    unsigned long elapsed_us = t1 - t0;
    double us_per_image = (double)elapsed_us / iters;
    double img_per_s = 1e6 / us_per_image;
    double cycles_per_image = us_per_image * (F_CPU / 1e6);

    Serial.println();
    Serial.print(F("us/image: "));
    Serial.println(us_per_image);
    Serial.print(F("img/s: "));
    Serial.println(img_per_s, 3);
    Serial.print(F("cycles/image @ "));
    Serial.print((unsigned long)F_CPU);
    Serial.print(F(" Hz: "));
    Serial.println(cycles_per_image, 1);
}

void loop() {}
