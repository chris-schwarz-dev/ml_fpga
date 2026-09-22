// weight_bram.v
//
// Generic $readmemh-initialized memory wrapper (weights + wide/ACC_WIDTH
// biases), writable from day one (write-enable/addr/data port present
// even though v1 never drives it live). Parameterized by depth/width so
// layer.v can instantiate one sized for its own NUM_INPUTS x NUM_NEURONS.
