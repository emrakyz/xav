use core::{
    ffi::{c_int, c_uint, c_void},
    mem::{MaybeUninit, offset_of, size_of},
    slice::from_raw_parts,
};
#[cfg(feature = "vship")]
use core::{hint::cold_path, ptr::null_mut};

use crate::{
    error::Xerr,
    io::Write,
    paramerr::{auto_err, chk_custom, chk_range, chk_switch, err, name_of, off_err},
    source::VidInf,
    util::{C, W, Y},
};
#[cfg(feature = "vship")]
use crate::{error::fatal, vship::HOLD};

pub const DSV2_ENC_SIZE: usize = 576;
pub const DSV2_OFF_META: usize = 392;
#[cfg(feature = "vship")]
const DSV2_DEC_SIZE: usize = 72;

const SUB420: c_int = 5;
// 0.25 crf = 1 step of dsv2, 100% quality is lossless
const QUAL_SCALE: f32 = 4.0;
const QUAL_MAX: c_int = 400;
pub const DSV2_CRF_MAX: f32 = 100.0;
const CRF_DEF: f32 = 15.0;
const GOP: c_int = 300;

#[repr(C)]
struct Meta {
    width: c_int,
    height: c_int,
    subsamp: c_int,
    fps_num: c_int,
    fps_den: c_int,
    aspect: [c_int; 2],
    filter: c_int,
    has_colour: c_int,
    colour: c_int,
}

#[repr(C, align(8))]
pub struct Dsv2Enc {
    quality: c_int,
    effort: c_int,
    gop: c_int,
    obmc: c_int,
    chroma_me: c_int,
    scd: c_int,
    _temporal_aq: c_int,
    psy: c_int,
    dark_boost: c_int,
    intra_filter: c_int,
    inter_filter: c_int,
    skip_thresh: c_int,
    block_x: c_int,
    block_y: c_int,
    _rate: [c_int; 7],
    min_quality: c_int,
    _max_quality: c_int,
    min_i_quality: c_int,
    max_i_quality: c_int,
    _pct: [c_int; 3],
    stable_refresh: c_uint,
    pyramid_levels: c_int,
    _state: [u8; DSV2_OFF_META - 120],
    meta: Meta,
    _tail: [u8; DSV2_ENC_SIZE - DSV2_OFF_META - size_of::<Meta>()],
}

// build.rs checks against dsv2 headers
const _: () = {
    assert!(size_of::<Dsv2Enc>() == DSV2_ENC_SIZE, "dsv2 encoder");
    assert!(offset_of!(Dsv2Enc, scd) == 20, "dsv2 do_scd");
    assert!(offset_of!(Dsv2Enc, min_quality) == 84, "dsv2 min_quality");
    assert!(offset_of!(Dsv2Enc, stable_refresh) == 112, "dsv2 refresh");
    assert!(offset_of!(Dsv2Enc, meta) == DSV2_OFF_META, "dsv2 vidmeta");
    assert!(size_of::<Meta>() == 40, "dsv2 meta");
};

#[repr(C)]
struct Buf {
    data: *mut u8,
    len: c_uint,
}

unsafe extern "C" {
    fn dsv_enc_init(e: *mut Dsv2Enc);
    fn dsv_enc_start(e: *mut Dsv2Enc);
    fn dsv_load_planar_frame(fmt: c_int, yuv: *mut u8, w: c_int, h: c_int) -> *mut c_void;
    fn dsv_enc(e: *mut Dsv2Enc, f: *mut c_void, out: *mut Buf) -> c_int;
    fn dsv_buf_free(b: *mut Buf);
    fn dsv_enc_free(e: *mut Dsv2Enc);
}

const NOT_RELEVANT: &[&str] = &[
    "rc_mode",
    "rc_pergop",
    "kbps",
    "tempaq",
    "stabref",
    "minqstep",
    "maxqstep",
    "nfr",
    "sfr",
    "noeos",
    "y4m",
    "inp",
    "out",
];

const AUTO_SET: &[&str] = &[
    "w",
    "h",
    "fmt",
    "fps_num",
    "fps_den",
    "aspect_num",
    "aspect_den",
    "colorspace",
    "fullrange",
    "gop",
    "scd",
    "scpct",
    "ipct",
    "varint",
    "minqp",
    "maxqp",
    "iminqp",
    "imaxqp",
];

fn chk_crf(key: &str, v: &str) -> Result<(), Xerr> {
    let on_grid = |v: f32| {
        let q = v * QUAL_SCALE;
        (0.0..=DSV2_CRF_MAX).contains(&v) && q.to_bits() == ((q as c_int) as f32).to_bits()
    };
    if v.parse().is_ok_and(on_grid) {
        return Ok(());
    }
    let what = format_args!("{W}{v} {Y}must be {C}0-{DSV2_CRF_MAX} {Y}in 0.25 steps");
    Err(err(key, what))
}

fn check_param(name: &str, key: &str, v: &str) -> Result<(), Xerr> {
    match name {
        "crf" => return chk_crf(key, v),
        "dboost" | "ifilter" | "pfilter" | "obmc" | "chromame" => chk_switch(key, name, v)?,
        "effort" => chk_range(key, name, v, 0, 10)?,
        "psy" => chk_range(key, name, v, 0, 255)?,
        "filterstr" => chk_range(key, name, v, -3, 3)?,
        "skipthresh" => chk_range(key, name, v, -1, i64::from(c_int::MAX))?,
        "bszx" | "bszy" => chk_range(key, name, v, -1, 1)?,
        "pyrlevels" => {
            let hint = format_args!("{Y}pyrlevels must be {C}0 {Y}(auto) or {C}3-5");
            if matches!(v, "1" | "2") {
                return Err(err(key, hint));
            }
            chk_custom(key, v, 0, 5, hint)?
        }
        "qp" => {
            let what = format_args!("{Y}Use {C}--crf{Y}; it is 100 minus qp");
            return Err(err(key, what));
        }
        _ if NOT_RELEVANT.contains(&name) => return Err(off_err(key)),
        _ if AUTO_SET.contains(&name) => return Err(auto_err(key)),
        _ => return Err(err(key, format_args!("{Y}is not a dsv2 parameter"))),
    };
    Ok(())
}

pub fn val(params: &str) -> Result<(), Xerr> {
    let mut it = params.split_whitespace();
    while let Some(key) = it.next() {
        check_param(name_of(key)?, key, it.next().unwrap_or(""))?;
    }
    Ok(())
}

fn set(e: &mut Dsv2Enc, params: &str) -> Option<f32> {
    let mut crf = None;
    let mut it = params.split_whitespace();
    while let (Some(key), Some(v)) = (it.next(), it.next()) {
        if key == "--crf" {
            crf = v.parse().ok();
            continue;
        }
        let dst = match key {
            "--effort" => &mut e.effort,
            "--obmc" => &mut e.obmc,
            "--chromame" => &mut e.chroma_me,
            "--psy" => &mut e.psy,
            "--dboost" => &mut e.dark_boost,
            "--ifilter" => &mut e.intra_filter,
            "--pfilter" => &mut e.inter_filter,
            "--skipthresh" => &mut e.skip_thresh,
            "--bszx" => &mut e.block_x,
            "--bszy" => &mut e.block_y,
            "--pyrlevels" => &mut e.pyramid_levels,
            _ => &mut e.meta.filter,
        };
        *dst = v.parse().unwrap_or(0);
    }
    crf
}

#[inline]
pub fn dsv2_crf(e: &mut Dsv2Enc, crf: f32) {
    let q = QUAL_MAX - (crf * QUAL_SCALE) as c_int;
    let d = q * q / (8 * QUAL_MAX);
    e.quality = q;
    e.min_i_quality = (q - d).max(60);
    e.max_i_quality = (q + d).clamp(60, QUAL_MAX);
    unsafe { dsv_enc_start(e) };
}

// chunks copy ready encoder
#[cold]
#[inline(never)]
pub fn dsv2_base(e: *mut Dsv2Enc, inf: &VidInf, params: &str, w: u32, h: u32) {
    unsafe { dsv_enc_init(e) };
    let e = unsafe { &mut *e };
    e.gop = GOP;
    e.scd = 0;
    e.min_quality = 0;
    e.stable_refresh = ((inf.fps_num + inf.fps_den / 2) / inf.fps_den).clamp(1, 60);
    let matrix = match inf.matrix_coefficients {
        6 => 1,
        1 => 2,
        9 | 10 => 3,
        5 => 4,
        _ => 0,
    };
    let colour = matrix | (c_int::from(inf.color_range == 1) << 4);
    e.meta = Meta {
        width: w as c_int,
        height: h as c_int,
        subsamp: SUB420,
        fps_num: inf.fps_num as c_int,
        fps_den: inf.fps_den as c_int,
        aspect: [1, 1],
        filter: 0,
        has_colour: c_int::from(colour != 0),
        colour,
    };
    let crf = set(e, params).unwrap_or(CRF_DEF);
    dsv2_crf(e, crf);
}

#[cold]
pub fn dsv2_zone(e: &mut Dsv2Enc, params: &str) {
    if let Some(c) = set(e, params) {
        dsv2_crf(e, c);
    }
}

impl Dsv2Enc {
    // no delay; 1st frame adds metadata packet
    #[inline]
    pub fn step(&mut self, yuv: *mut u8, out: &mut dyn Write) -> u64 {
        let mut b = MaybeUninit::<[Buf; 4]>::uninit();
        let b = b.as_mut_ptr().cast::<Buf>();
        let mut sz = 0;
        unsafe {
            let f = dsv_load_planar_frame(SUB420, yuv, self.meta.width, self.meta.height);
            for i in 0..dsv_enc(self, f, b) as usize & 3 {
                let b = b.add(i);
                _ = out.write_all(from_raw_parts((*b).data, (*b).len as usize));
                sz += u64::from((*b).len);
                dsv_buf_free(b);
            }
        }
        sz
    }

    pub fn close(&mut self) {
        unsafe { dsv_enc_free(self) };
    }
}

// 10b to 8b; conv may be in place, rem rows padded to 4 samples
unsafe extern "C" {
    pub fn xav_conv_8b(src: *const u8, dst: *mut u8, n: usize);
    pub fn xav_unpack_8b(src: *const u8, dst: *mut u8, n: usize);
    pub fn xav_unpack_8b_rem(src: *const u8, dst: *mut u8, w: usize, h: usize);
}

#[cfg(feature = "vship")]
#[repr(C)]
#[derive(Clone, Copy)]
struct Plane {
    data: *const u8,
    _len: [c_int; 2],
    stride: c_int,
    _dim: [c_int; 2],
}

#[cfg(feature = "vship")]
#[repr(C)]
struct Frame {
    _alloc: *mut u8,
    planes: [Plane; 3],
}

#[cfg(feature = "vship")]
const _: () = {
    assert!(size_of::<Plane>() == 32, "dsv2 plane");
    assert!(offset_of!(Plane, stride) == 16, "dsv2 stride");
};

#[cfg(feature = "vship")]
#[repr(C, align(8))]
struct Dec([u8; DSV2_DEC_SIZE]);

#[cfg(feature = "vship")]
unsafe extern "C" {
    fn dsv_dec(d: *mut Dec, b: *mut Buf, out: *mut *mut Frame, n: *mut u32) -> c_int;
    fn dsv_dec_free(d: *mut Dec);
    fn dsv_frame_ref_dec(f: *mut Frame);
}

#[cfg(feature = "vship")]
pub struct Dsv2Dec {
    dec: Dec,
    pos: *mut u8,
    frames: [*mut Frame; HOLD],
}

#[cfg(feature = "vship")]
impl Dsv2Dec {
    pub const fn new() -> Self {
        Self {
            // zeroed is dsv_dec_init
            dec: Dec([0; DSV2_DEC_SIZE]),
            pos: null_mut(),
            frames: [null_mut(); HOLD],
        }
    }

    pub const fn load(&mut self, probe: &[u8]) {
        self.pos = probe.as_ptr().cast_mut();
    }

    pub fn strides(&self) -> [i64; 3] {
        unsafe { &*self.frames[0] }
            .planes
            .map(|p| i64::from(p.stride))
    }

    fn unref(&mut self, i: usize) {
        let f = unsafe { *self.frames.get_unchecked(i) };
        if !f.is_null() {
            unsafe { dsv_frame_ref_dec(f) };
        }
    }

    // frame of `i` stays alive until its next call
    pub fn dec_next(&mut self, i: usize) -> [*const u8; 3] {
        self.unref(i);
        let f = unsafe { self.frames.as_mut_ptr().add(i) };
        loop {
            let mut n = 0;
            let mut b = Buf {
                data: self.pos,
                len: unsafe { packet(self.pos) } as c_uint,
            };
            self.pos = unsafe { self.pos.add(b.len as usize) };
            match unsafe { dsv_dec(&raw mut self.dec, &raw mut b, f, &raw mut n) } {
                0 => return unsafe { &**f }.planes.map(|p| p.data),
                3 => {}
                e => {
                    cold_path();
                    fatal(format_args!("dsv2: decode error {e}"));
                }
            }
        }
    }
}

#[cfg(feature = "vship")]
impl Drop for Dsv2Dec {
    fn drop(&mut self) {
        for i in 0..HOLD {
            self.unref(i);
        }
        unsafe { dsv_dec_free(&raw mut self.dec) };
    }
}

// length, big endian at 10
#[inline]
pub const unsafe fn packet(p: *const u8) -> usize {
    u32::from_be_bytes(unsafe { p.add(10).cast::<[u8; 4]>().read() }) as usize
}
