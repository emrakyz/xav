#![cfg(windows)]

use core::{ffi::c_void, slice::from_raw_parts};
use std::io::{Write as _, stdout};

use crate::clk::mono;

#[repr(C)]
pub struct Ts {
    sec: i64,
    nsec: i64,
}

#[unsafe(no_mangle)]
extern "C" fn xav_plat_now(_clk: i32, out: *mut Ts) -> i32 {
    let d = mono();
    unsafe {
        (*out).sec = d.as_secs() as i64;
        (*out).nsec = i64::from(d.subsec_nanos());
    }
    0
}

#[unsafe(no_mangle)]
extern "C" fn xav_plat_write(buf: *const u8, len: usize) {
    let s = unsafe { from_raw_parts(buf, len) };
    let mut o = stdout();
    _ = o.write_all(s);
    _ = o.flush();
}

unsafe extern "system" {
    fn GetStdHandle(id: u32) -> *mut c_void;
    fn GetConsoleMode(con: *mut c_void, mode: *mut u32) -> i32;
    fn SetConsoleMode(con: *mut c_void, mode: u32) -> i32;
}

// a console prints escape sequences as text until its screen buffer is told to interpret them
pub fn vt() {
    const STD_OUTPUT_HANDLE: u32 = 0xFFFF_FFF5;
    const ENABLE_VIRTUAL_TERMINAL_PROCESSING: u32 = 0x0004;
    let mut mode = 0;
    unsafe {
        let out = GetStdHandle(STD_OUTPUT_HANDLE);
        GetConsoleMode(out, &raw mut mode);
        SetConsoleMode(out, mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
    }
}

unsafe extern "system" {
    fn WaitOnAddress(addr: *const c_void, cmp: *const c_void, size: usize, ms: u32) -> i32;
    fn WakeByAddressSingle(addr: *const c_void);
}

#[unsafe(no_mangle)]
pub extern "C" fn xav_plat_wait(addr: *const u32, val: u32) {
    unsafe { WaitOnAddress(addr.cast(), (&raw const val).cast(), 4, u32::MAX) };
}

pub fn wait_ms(addr: *const u32, val: u32, ms: u64) {
    unsafe { WaitOnAddress(addr.cast(), (&raw const val).cast(), 4, ms as u32) };
}

#[unsafe(no_mangle)]
pub extern "C" fn xav_plat_wake(addr: *const u32) {
    unsafe { WakeByAddressSingle(addr.cast()) };
}

#[unsafe(no_mangle)]
extern "C" fn xav_plat_park(addr: *const u32) {
    let want = u32::MAX;
    unsafe { WaitOnAddress(addr.cast(), (&raw const want).cast(), 4, 512) };
}
