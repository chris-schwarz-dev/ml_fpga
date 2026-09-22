// neuron.v
//
// Parameterized MAC: NUM_INPUTS, DATA_WIDTH, ACC_WIDTH (sized per layer --
// 24/22/21 bits for layers 1/2/3, see docs). Flattened-bus in (x_flat,
// w_flat), wide (ACC_WIDTH) bias in, DATA_WIDTH out. Instantiates
// sat_shift.v internally as the final step. Always identical -- no
// activation logic, ever; ReLU lives in layer.v.
