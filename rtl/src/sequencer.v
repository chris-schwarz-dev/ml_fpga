// sequencer.v
//
// Walks the preloaded image_bram.v batch back-to-back with no host
// round-trip, feeds network.v, latches results into result_buffer.v.
// Fixed counter-driven schedule -- must stay data-independent to
// preserve the determinism claim (identical cycle count per image).
