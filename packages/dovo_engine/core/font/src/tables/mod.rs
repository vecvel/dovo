//! The sfnt tables every font has or may have, read from the OpenType specification (ISO/IEC
//! 14496-22): header and limits, horizontal and vertical metrics, OS/2 and post metrics, names,
//! and character maps.

pub mod cmap;
pub mod head;
pub mod hmtx;
pub mod name;
pub mod os2;
pub mod post;
