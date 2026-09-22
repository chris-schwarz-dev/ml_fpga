// layer.v
//
// generate-instantiates NUM_NEURONS copies of neuron.v. Owns and
// instantiates its own local weight_bram.v internally, feeding its own
// dedicated multiplier pool directly -- not a shared/external memory.
// Applies relu.v as a stage on the output bus, gated by HAS_ACTIVATION.
// Reusable as-is across any layer shape (this is the module worth
// hand-writing once -- network.v is compiler-generated instead, see
// rtl/generated/).
