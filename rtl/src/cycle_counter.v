// cycle_counter.v
//
// Free-running counter, started on first BRAM-loop input-valid, latched
// on last output-valid, read back over UART alongside results. Used to
// verify the identical-cycle-count-per-image determinism claim.
