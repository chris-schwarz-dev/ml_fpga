// sat_shift.v
//
// Requantize: arithmetic right-shift renormalize (Q(2m).(2n) -> Qm.n),
// saturate on overflow rather than truncate/wrap. One instance per
// neuron.v, right after bias is added into the wide accumulator.
// Shift amount is one constant per layer (forced per-tensor, not
// per-channel) -- a parameter, not a runtime input.
