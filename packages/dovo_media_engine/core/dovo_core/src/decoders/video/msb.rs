//! MSB-first bit reading over zero-padded packet buffers, shared by the Windows Media video
//! decoders (WMV 7/8, MS-MPEG-4, VC-1) and their IntraX8 picture coding.

/// A big-endian bit cursor whose 32-bit window reads zeros past the end of its data.
pub trait MsbBits {
    /// The next 32 bits, first bit in the most significant place.
    fn window(&self) -> u32;
    /// Moves past `n` bits.
    fn skip(&mut self, n: u32);
    /// Bits before the end of the data (negative once past it).
    fn bits_left(&self) -> isize;

    /// The next `n` (0..=32) bits as a number.
    #[inline]
    fn read_bits(&mut self, n: u32) -> u32 {
        if n == 0 {
            return 0;
        }
        let v = self.window() >> (32 - n);
        self.skip(n);
        v
    }

    #[inline]
    fn read_flag(&mut self) -> bool {
        self.read_bits(1) != 0
    }
}
