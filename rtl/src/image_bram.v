// image_bram.v
//
// $readmemh-initialized memory holding the preloaded test-image batch
// (10-100 downsampled images, exported by the compiler). Word width
// matched to whichever per-cycle input parallelism layer 1's chosen
// iteration factor uses, so loading and computing overlap.
