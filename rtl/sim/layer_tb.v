// layer_tb.v
//
// Testbench for layer.v -- hand/NumPy layer output for a small fixed
// topology. layer.v owns its own weight_bram.v, so this can preload its
// own test weights directly via $readmemh, standalone.
