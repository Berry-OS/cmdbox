//! On 32-bit processors musl keeps the plain names for old programs whose
//! time_t has 32 bits; its headers send new ones to __localtime64_r and so on,
//! which translated headers do not show. Without this, dates after January 2038
//! come out in the last century. main.zig exports these functions there.
const builtin = @import("builtin");
const Tm = opaque {};

pub const needed = @sizeOf(usize) == 4 and builtin.abi.isMusl() and switch (builtin.cpu.arch) {
    .x86, .arm, .thumb, .mips, .mipsel, .powerpc => true,
    else => false, // the newer ones never had a short time_t
};

extern fn __localtime64_r(*const i64, *Tm) ?*Tm;
extern fn __gmtime64_r(*const i64, *Tm) ?*Tm;
extern fn __localtime64(*const i64) ?*Tm;
extern fn __gmtime64(*const i64) ?*Tm;
extern fn __time64(?*i64) i64;
extern fn __mktime64(*Tm) i64;
extern fn __timegm_time64(*Tm) i64;

pub fn localtime_r(t: *const i64, tm: *Tm) callconv(.c) ?*Tm {
    return __localtime64_r(t, tm);
}
pub fn gmtime_r(t: *const i64, tm: *Tm) callconv(.c) ?*Tm {
    return __gmtime64_r(t, tm);
}
pub fn localtime(t: *const i64) callconv(.c) ?*Tm {
    return __localtime64(t);
}
pub fn gmtime(t: *const i64) callconv(.c) ?*Tm {
    return __gmtime64(t);
}
pub fn time(t: ?*i64) callconv(.c) i64 {
    return __time64(t);
}
pub fn mktime(tm: *Tm) callconv(.c) i64 {
    return __mktime64(tm);
}
pub fn timegm(tm: *Tm) callconv(.c) i64 {
    return __timegm_time64(tm);
}
