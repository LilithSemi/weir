//! PCI address windows, bus 0 functions and BAR assignment.

pub const Window = struct { cpu: u64, bus: u64, size: u64 };
pub const Windows = struct { mem: ?Window = null, pref: ?Window = null };
