use alloc::boxed::Box;
use core::{
    ffi::{c_int, c_void},
    hint::cold_path,
    mem::{offset_of, size_of, zeroed},
    ptr::null_mut,
};

use crate::{
    Xerr,
    error::fatal,
    vship::{HOLD, PinPool},
};

const PIC_ALIGN: usize = 64;

#[repr(C)]
struct PicAllocator {
    cookie: *const c_void,
    alloc: Option<unsafe extern "C" fn(*mut Picture, *const c_void) -> c_int>,
    release: Option<unsafe extern "C" fn(*mut Picture, *const c_void)>,
}

#[repr(C, align(8))]
struct Settings {
    n_threads: c_int,
    max_frame_delay: c_int,
    apply_grain: c_int,
    _mid: [c_int; 3],
    allocator: PicAllocator,
    _rest: [u8; 48],
}

#[repr(C)]
struct Data {
    _ptr: *const u8,
    _rest: [u8; 64],
}

#[repr(C)]
struct Picture {
    _hdr: [*mut c_void; 2],
    data: [*mut c_void; 3],
    stride: [isize; 2],
    _mid: [u8; 240],
    allocator_data: *mut u8,
}

// build.rs holds these against dav2d's headers
pub const DAV2D_SETTINGS_SIZE: usize = 96;
pub const DAV2D_PICTURE_SIZE: usize = 304;
const _: () = {
    assert!(
        size_of::<Settings>() == DAV2D_SETTINGS_SIZE,
        "dav2d settings"
    );
    assert!(size_of::<Picture>() == DAV2D_PICTURE_SIZE, "dav2d picture");
    assert!(offset_of!(Settings, allocator) == 24, "dav2d allocator");
    assert!(
        offset_of!(Picture, allocator_data) == 296,
        "dav2d allocator_data"
    );
};

// size, align, pin, resolve only once
#[repr(align(64))]
struct PicCtx {
    pool: PinPool<1>,
    stride: [isize; 2],
    off: [u32; 2],
    total: u32,
}

impl PicCtx {
    const fn new(w: u32, h: u32) -> Self {
        let aligned_w = (w as usize + 127) & !127;
        let aligned_h = (h as usize + 127) & !127;
        let mut y_stride = aligned_w * 2;
        let mut uv_stride = aligned_w;
        if y_stride.trailing_zeros() >= 10 {
            y_stride += PIC_ALIGN;
        }
        if uv_stride.trailing_zeros() >= 10 {
            uv_stride += PIC_ALIGN;
        }
        let y_sz = y_stride * aligned_h;
        let uv_sz = uv_stride * (aligned_h >> 1);
        Self {
            pool: PinPool::new(),
            stride: [y_stride as isize, uv_stride as isize],
            off: [y_sz as u32, (y_sz + uv_sz) as u32],
            total: (y_sz + 2 * uv_sz + PIC_ALIGN) as u32,
        }
    }
}

const _: [(); 64] = [(); size_of::<PicCtx>()];

unsafe extern "C" fn pic_alloc(pic: *mut Picture, ctx: *const c_void) -> c_int {
    let c = unsafe { &*ctx.cast::<PicCtx>() };
    let base = c.pool.get(0, || c.total as usize);
    let p = unsafe { &mut *pic };
    p.allocator_data = base;
    p.stride = c.stride;
    unsafe {
        p.data[0] = base.cast();
        p.data[1] = base.add(c.off[0] as usize).cast();
        p.data[2] = base.add(c.off[1] as usize).cast();
    }
    0
}

unsafe extern "C" fn pic_release(pic: *mut Picture, ctx: *const c_void) {
    unsafe { &*ctx.cast::<PicCtx>() }
        .pool
        .put(0, unsafe { (*pic).allocator_data });
}

unsafe extern "C" {
    fn dav2d_default_settings(s: *mut Settings);
    fn dav2d_open(c_out: *mut *mut c_void, s: *const Settings) -> c_int;
    fn dav2d_send_data(c: *mut c_void, data: *mut Data) -> c_int;
    fn dav2d_get_picture(c: *mut c_void, out: *mut Picture) -> c_int;
    fn dav2d_data_wrap(
        data: *mut Data,
        buf: *const u8,
        sz: usize,
        free_callback: unsafe extern "C" fn(*const u8, *mut c_void),
        cookie: *mut c_void,
    ) -> c_int;
    fn dav2d_picture_unref(p: *mut Picture);
    fn dav2d_flush(c: *mut c_void);
    fn dav2d_close(c_out: *mut *mut c_void);
}

const unsafe extern "C" fn noop_free(_: *const u8, _: *mut c_void) {}

pub struct Dav2dDec {
    _pic_ctx: Box<PicCtx>,
    ctx: *mut c_void,
    pics: [Picture; HOLD],
}

impl Dav2dDec {
    pub fn new(threads: i32, w: u32, h: u32) -> Result<Self, Xerr> {
        let pic_ctx = Box::new(PicCtx::new(w, h));
        let mut s = unsafe { zeroed::<Settings>() };
        unsafe { dav2d_default_settings(&raw mut s) };
        s.n_threads = threads.min(256);
        s.apply_grain = 0;
        s.allocator = PicAllocator {
            cookie: (&raw const *pic_ctx).cast(),
            alloc: Some(pic_alloc),
            release: Some(pic_release),
        };
        let mut ctx: *mut c_void = null_mut();
        if unsafe { dav2d_open(&raw mut ctx, &raw const s) } < 0 {
            return Err("dav2d: open failed".into());
        }
        Ok(Self {
            _pic_ctx: pic_ctx,
            ctx,
            pics: unsafe { zeroed() },
        })
    }

    // whole chunk then drain: the last frames (implicit ones too) come out;
    // drain waits on frame threads, no EAGAIN
    pub fn load(&mut self, obu: &[u8]) {
        unsafe {
            dav2d_flush(self.ctx);
            let mut data = zeroed::<Data>();
            dav2d_data_wrap(
                &raw mut data,
                obu.as_ptr(),
                obu.len(),
                noop_free,
                null_mut(),
            );
            dav2d_send_data(self.ctx, &raw mut data);
            dav2d_send_data(self.ctx, null_mut());
        }
    }

    pub const fn strides(&self) -> [i64; 3] {
        let p = &self.pics[0];
        [p.stride[0] as i64, p.stride[1] as i64, p.stride[1] as i64]
    }

    // picture of `i` stays alive until its next call
    pub fn dec_next(&mut self, i: usize) -> [*const u8; 3] {
        unsafe {
            let p = self.pics.get_unchecked_mut(i);
            dav2d_picture_unref(p);
            let r = dav2d_get_picture(self.ctx, p);
            if r != 0 {
                cold_path();
                fatal(format_args!("dav2d: probe truncated or decode error {r}"));
            }
            [
                p.data[0].cast::<u8>().cast_const(),
                p.data[1].cast::<u8>().cast_const(),
                p.data[2].cast::<u8>().cast_const(),
            ]
        }
    }
}

impl Drop for Dav2dDec {
    fn drop(&mut self) {
        unsafe {
            for p in &mut self.pics {
                dav2d_picture_unref(p);
            }
            dav2d_close(&raw mut self.ctx);
        }
    }
}
