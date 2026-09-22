// uart_rx.v
//
// Start-bit edge detection + mid-bit sampling (oversample/majority-vote
// or count-to-middle) + shift register. Trickier direction than TX --
// async signal needs synchronizing into the system clock domain first.
