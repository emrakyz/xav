use alloc::{
    alloc::{alloc, dealloc},
    string::String,
};
use core::{
    alloc::Layout,
    cell::Cell,
    ffi::{CStr, c_void},
    hint::cold_path,
    mem::MaybeUninit,
    ptr::null_mut,
    sync::atomic::{
        AtomicPtr,
        Ordering::{Acquire, Relaxed, Release},
    },
};

use crate::{
    error::{Xerr, Xerr::Msg, fatal},
    fs::read_to_string,
    source::VidInf,
    vship::{
        VshipChromaLocation::{Left, TopLeft},
        VshipPrimaries::{
            Bt470Bg as PrimBt470Bg, Bt470M as PrimBt470M, Bt709 as PrimBt709, Bt2020, Internal,
        },
        VshipRange::{Full, Limited},
        VshipSample::{Uint8, Uint10, Uint10P},
        VshipStructType::{InitButter, InitCvvdp, InitSsimu2, ScoreButter},
        VshipTransferFunction::{
            Bt470Bg as TrBt470Bg, Bt470M as TrBt470M, Bt601, Bt709 as TrBt709, Hlg, Linear, Pq,
            Srgb, St428,
        },
        VshipYuvMatrix::{
            Bt470Bg as YmBt470Bg, Bt709 as YmBt709, Bt2020Cl, Bt2020Ncl, Bt2100Ictcp, St170M,
        },
    },
};

#[cold]
#[inline(never)]
fn vship_err_str(buf: &MaybeUninit<[u8; 1024]>) -> Xerr {
    unsafe {
        Msg(CStr::from_ptr(buf.as_ptr().cast())
            .to_string_lossy()
            .into_owned())
    }
}

#[inline]
fn vship_get_err(buf: &mut MaybeUninit<[u8; 1024]>) {
    unsafe {
        Vship_GetDetailedLastError(buf.as_mut_ptr().cast(), 1024);
    }
}

const DKEYS: [&str; 6] = ["dist", "size", "bright", "illum", "refl", "contrast"];

#[derive(Copy, Clone)]
pub struct Disp {
    v: [f32; 6],
    hdr: bool,
}

impl Disp {
    const fn cs(&self) -> &'static str {
        if self.hdr { "HDR" } else { "SDR" }
    }

    fn json(&self, w: u32, h: u32) -> String {
        let [dist, size, bright, illum, refl, contrast] = self.v;
        format!(
            concat!(
                r#"{{"xav":{{"resolution":[{},{}],"colorspace":"{}","viewing_distance_meters":{},"diagonal_size_inches":{},"max_luminance":{},"E_ambient":{},"k_refl":{},"contrast":{}}}}}"#,
                "\0"
            ),
            w,
            h,
            self.cs(),
            dist,
            size,
            bright,
            illum,
            refl,
            contrast
        )
    }

    #[must_use]
    pub fn tag(&self, w: u32, h: u32) -> String {
        let [dist, size, bright, illum, refl, contrast] = self.v;
        format!(
            "{w}x{h} {} dist={dist} size={size} bright={bright} illum={illum} refl={refl} \
             contrast={contrast}",
            self.cs()
        )
    }
}

pub fn load_disp(conf: Option<&str>, inf: &VidInf) -> Result<Disp, Xerr> {
    let path = conf.ok_or("CVVDP requires -d/--display <file> argument")?;
    let txt = read_to_string(path)?;
    let hdr = matches!(inf.transfer_characteristics, 16 | 18);
    let mut v = [f32::NAN; 6];

    for line in txt.lines() {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let (key, val) = line
            .split_once('=')
            .ok_or_else(|| Msg(format!("display: expected key = value: {line}")))?;
        let (key, val) = (key.trim(), val.trim());
        let i = DKEYS
            .iter()
            .position(|k| *k == key)
            .ok_or_else(|| Msg(format!("display: unknown key: {key}")))?;
        let n = val
            .parse::<f32>()
            .ok()
            .filter(|n| n.is_finite() && *n >= 0.0)
            .ok_or_else(|| Msg(format!("display: bad {key}: {val}")))?;
        unsafe { *v.get_unchecked_mut(i) = n };
    }

    for (key, n) in DKEYS.iter().zip(v) {
        if n.is_nan() {
            return Err(Msg(format!("display: missing {key}")));
        }
    }
    if hdr && v[2] < 500.0 {
        return Err(
            "Brightness is too low for HDR. Lowest grade HDR brightness is considered >=500 \
             minimum"
                .into(),
        );
    }
    if !hdr && v[2] > 500.0 {
        return Err(
            "Brightness is too high for SDR. No consumer TV can reach that brightness level".into(),
        );
    }
    Ok(Disp { v, hdr })
}

#[repr(i32)]
#[derive(Copy, Clone)]
enum VshipStructType {
    InitSsimu2 = 1,
    InitButter = 2,
    InitCvvdp = 3,
    ScoreButter = 5,
}

#[repr(C)]
struct VshipInitSsimu2 {
    struct_type: VshipStructType,
    src: VshipColorspace,
    dis: VshipColorspace,
    gpu_id: i32,
}

#[repr(C)]
struct VshipInitButter {
    struct_type: VshipStructType,
    src: VshipColorspace,
    dis: VshipColorspace,
    qnorm: i32,
    intensity: f32,
    gpu_id: i32,
}

#[repr(C)]
struct VshipInitCvvdp {
    struct_type: VshipStructType,
    src: VshipColorspace,
    dis: VshipColorspace,
    fps: f32,
    resize_to_display: bool,
    model_key: *const i8,
    model_config_json: *const i8,
    gpu_id: i32,
}

#[repr(C)]
struct VshipScoreButter {
    struct_type: VshipStructType,
    norm_q: f64,
    norm3: f64,
    norminf: f64,
    dstp: *const u8,
    dststride: i64,
}

#[repr(i32)]
#[derive(Copy, Clone)]
enum VshipSample {
    Uint8 = 0,
    Uint10 = 1,
    Uint10P = 2,
}

#[repr(i32)]
#[derive(Copy, Clone)]
enum VshipRange {
    Limited = 0,
    Full = 1,
}

#[repr(i32)]
#[derive(Copy, Clone)]
#[allow(dead_code)]
enum VshipChromaLocation {
    Left = 0,
    Center = 1,
    TopLeft = 2,
    Top = 3,
}

#[repr(i32)]
#[derive(Copy, Clone)]
enum VshipYuvMatrix {
    Bt709 = 1,
    Bt470Bg = 5,
    St170M = 6,
    Bt2020Ncl = 9,
    Bt2020Cl = 10,
    Bt2100Ictcp = 14,
}

#[repr(i32)]
#[derive(Copy, Clone)]
enum VshipTransferFunction {
    Bt709 = 1,
    Bt470M = 4,
    Bt470Bg = 5,
    Bt601 = 6,
    Linear = 8,
    Srgb = 13,
    Pq = 16,
    St428 = 17,
    Hlg = 18,
}

#[repr(i32)]
#[derive(Copy, Clone)]
enum VshipPrimaries {
    Internal = -1,
    Bt709 = 1,
    Bt470M = 4,
    Bt470Bg = 5,
    Bt2020 = 9,
}

#[repr(C)]
#[derive(Copy, Clone)]
struct VshipCropRectangle {
    top: i32,
    bottom: i32,
    left: i32,
    right: i32,
}

#[repr(C)]
#[derive(Copy, Clone)]
struct VshipColorspace {
    width: i64,
    height: i64,
    target_width: i64,
    target_height: i64,
    sample: VshipSample,
    range: VshipRange,
    chroma_location: VshipChromaLocation,
    yuv_matrix: VshipYuvMatrix,
    transfer_function: VshipTransferFunction,
    primaries: VshipPrimaries,
    crop: VshipCropRectangle,
}

const GPU: i32 = 0;
const PIN_ALIGN: usize = 64;
const PAGE: usize = 4096;
const HUGE: usize = 2 * 1024 * 1024;
// small pictures share a block
const PIN_BLOCK: usize = 2 * HUGE;

// ssimu2/butter frames in flight; cvvdp frames of a batch, 2 batches in flight
pub const SLOTS: usize = 4;
pub const BATCHES: usize = 2;
pub const BATCH: usize = 8;
// decoded pictures alive at once
pub const HOLD: usize = BATCH * BATCHES;

unsafe extern "C" {
    fn Vship_PinnedMalloc2(ptr: *mut *mut c_void, size: u64, gpu_id: i32) -> i32;
    fn Vship_PinnedFree2(ptr: *mut c_void, gpu_id: i32) -> i32;
    fn Vship_InitHandler(handler: *mut *mut c_void, argument: *const c_void) -> i32;
    fn Vship_FreeHandler(handler: *mut c_void) -> i32;
    fn Vship_HostRegister(ptr: *mut c_void, size: u64, gpu_id: i32) -> i32;
    fn Vship_HostUnregister(ptr: *mut c_void, gpu_id: i32) -> i32;
    fn Vship_SSIMU2Submit(
        handler: *mut c_void,
        srcp1: *const *const u8,
        srcp2: *const *const u8,
        line_size: *const i64,
        line_size2: *const i64,
        slot: i32,
    ) -> i32;
    fn Vship_SSIMU2Wait(handler: *mut c_void, score: *mut f64, slot: i32) -> i32;
    fn Vship_ButterSubmit(
        handler: *mut c_void,
        srcp1: *const *const u8,
        srcp2: *const *const u8,
        line_size: *const i64,
        line_size2: *const i64,
        slot: i32,
    ) -> i32;
    fn Vship_ButterWait(handler: *mut c_void, score: *mut VshipScoreButter, slot: i32) -> i32;
    fn Vship_CVVDPSubmitBatch(
        handler: *mut c_void,
        srcp1: *const *const u8,
        srcp2: *const *const u8,
        line_size: *const i64,
        line_size2: *const i64,
        cnt: i32,
        slot: i32,
    ) -> i32;
    fn Vship_CVVDPWaitBatch(handler: *mut c_void, scores: *mut f64, cnt: i32, slot: i32) -> i32;
    fn Vship_CVVDPWaitBatchFrames(
        handler: *mut c_void,
        scores: *mut f64,
        cnt: i32,
        slot: i32,
    ) -> i32;
    fn Vship_Reset(handler: *mut c_void) -> i32;
    fn Vship_GetDetailedLastError(out_msg: *mut i8, len: i32) -> i32;
    fn Vship_GetDetailedLastErrorHandler(handler: *mut c_void, out_msg: *mut i8, len: i32) -> i32;
}

type Planes = [*const u8; 3];

// head of a block of pictures; `len` 0 is from vship
#[repr(C, align(64))]
struct Block {
    next: *mut Self,
    raw: *mut u8,
    len: usize,
}

pub struct PinPool<const N: usize> {
    shared: [AtomicPtr<u8>; N],
    local: [Cell<*mut u8>; N],
    blocks: Cell<*mut Block>,
}

impl<const N: usize> PinPool<N> {
    pub const fn new() -> Self {
        Self {
            shared: [const { AtomicPtr::new(null_mut()) }; N],
            local: [const { Cell::new(null_mut()) }; N],
            blocks: Cell::new(null_mut()),
        }
    }

    // `sz` reached only when class runs dry; never loads on recycle
    #[inline]
    pub fn get<F: FnOnce() -> usize>(&self, cls: usize, sz: F) -> *mut u8 {
        let l = unsafe { self.local.get_unchecked(cls) };
        let mut h = l.get();
        if h.is_null() {
            h = unsafe { self.shared.get_unchecked(cls) }.swap(null_mut(), Acquire);
            if h.is_null() {
                cold_path();
                return self.grow(l, sz());
            }
        }
        l.set(unsafe { h.cast::<*mut u8>().read() });
        h
    }

    #[inline]
    pub fn put(&self, cls: usize, base: *mut u8) {
        let s = unsafe { self.shared.get_unchecked(cls) };
        let mut h = s.load(Relaxed);
        loop {
            unsafe { base.cast::<*mut u8>().write(h) };
            match s.compare_exchange_weak(h, base, Release, Relaxed) {
                Ok(_) => return,
                Err(cur) => h = cur,
            }
        }
    }

    #[cold]
    #[inline(never)]
    fn grow(&self, l: &Cell<*mut u8>, sz: usize) -> *mut u8 {
        let sz = sz.next_multiple_of(PIN_ALIGN);
        let len = (size_of::<Block>() + sz)
            .max(PIN_BLOCK)
            .next_multiple_of(HUGE);
        let b = pin_block(len).unwrap_or_else(|e| fatal(e));
        unsafe { (*b).next = self.blocks.replace(b) };
        let first = unsafe { b.add(1) }.cast::<u8>();
        let mut h = null_mut();
        for i in 1..(len - size_of::<Block>()) / sz {
            let p = unsafe { first.add(i * sz) };
            unsafe { p.cast::<*mut u8>().write(h) };
            h = p;
        }
        l.set(h);
        first
    }
}

#[cold]
#[inline(never)]
fn pin_err() -> Xerr {
    let mut errbuf = MaybeUninit::<[u8; 1024]>::uninit();
    vship_get_err(&mut errbuf);
    vship_err_str(&errbuf)
}

const unsafe fn pin_layout(len: usize) -> Layout {
    unsafe { Layout::from_size_align_unchecked(len + HUGE, PAGE) }
}

// cpu gets huge pages, gpu reads them in place; vship memory has small pages
fn pin_block(len: usize) -> Result<*mut Block, Xerr> {
    unsafe {
        let lay = pin_layout(len);
        let raw = alloc(lay);
        if !raw.is_null() {
            let b = raw.map_addr(|a| a.next_multiple_of(HUGE)).cast::<Block>();
            if Vship_HostRegister(b.cast(), len as u64, GPU) == 0 {
                b.write(Block {
                    next: null_mut(),
                    raw,
                    len,
                });
                return Ok(b);
            }
            dealloc(raw, lay);
        }
        let mut raw = MaybeUninit::<*mut u8>::uninit();
        if Vship_PinnedMalloc2(raw.as_mut_ptr().cast(), (len + PIN_ALIGN) as u64, GPU) != 0 {
            return Err(pin_err());
        }
        let raw = raw.assume_init();
        let b = raw
            .map_addr(|a| a.next_multiple_of(PIN_ALIGN))
            .cast::<Block>();
        b.write(Block {
            next: null_mut(),
            raw,
            len: 0,
        });
        Ok(b)
    }
}

impl<const N: usize> Drop for PinPool<N> {
    fn drop(&mut self) {
        let mut b = self.blocks.get();
        while !b.is_null() {
            unsafe {
                let Block { next, raw, len } = b.read();
                if len == 0 {
                    Vship_PinnedFree2(raw.cast(), GPU);
                } else {
                    Vship_HostUnregister(b.cast(), GPU);
                    dealloc(raw, pin_layout(len));
                }
                b = next;
            }
        }
    }
}

// chunk memory is never unmapped; only its new part is registered, all of it is copied if that fails
#[cold]
#[inline(never)]
pub fn pin_chnk(yuv: *mut u8, done: usize, len: usize, cap: usize) -> usize {
    let end = len.next_multiple_of(HUGE).min(cap.next_multiple_of(PAGE));
    if unsafe { Vship_HostRegister(yuv.add(done).cast(), (end - done) as u64, GPU) } == 0 {
        end
    } else {
        usize::MAX
    }
}

pub struct VshipProcessor(*mut c_void);

impl VshipProcessor {
    pub fn new<const DIS_10B: bool>(
        width: u32,
        height: u32,
        inf: &VidInf,
        use_cvvdp: bool,
        use_butter: bool,
        disp: Option<Disp>,
    ) -> Result<Self, Xerr> {
        let src =
            create_yuv_colorspace(width, height, if inf.is_10b { Uint10P } else { Uint8 }, inf);
        let dis = create_yuv_colorspace(width, height, if DIS_10B { Uint10 } else { Uint8 }, inf);
        let mut handler: *mut c_void = null_mut();

        let ret = if use_cvvdp {
            let config = unsafe { disp.unwrap_unchecked() }.json(width, height);
            let init = VshipInitCvvdp {
                struct_type: InitCvvdp,
                src,
                dis,
                fps: inf.fps_num as f32 / inf.fps_den as f32,
                resize_to_display: true,
                model_key: c"xav".as_ptr(),
                model_config_json: config.as_ptr().cast(),
                gpu_id: GPU,
            };
            unsafe { Vship_InitHandler(&raw mut handler, (&raw const init).cast()) }
        } else if use_butter {
            let init = VshipInitButter {
                struct_type: InitButter,
                src,
                dis,
                qnorm: 5,
                intensity: 203.0,
                gpu_id: GPU,
            };
            unsafe { Vship_InitHandler(&raw mut handler, (&raw const init).cast()) }
        } else {
            let init = VshipInitSsimu2 {
                struct_type: InitSsimu2,
                src,
                dis,
                gpu_id: GPU,
            };
            unsafe { Vship_InitHandler(&raw mut handler, (&raw const init).cast()) }
        };

        if ret != 0 {
            let mut errbuf = MaybeUninit::<[u8; 1024]>::uninit();
            vship_get_err(&mut errbuf);
            return Err(vship_err_str(&errbuf));
        }
        Ok(Self(handler))
    }

    #[cold]
    #[inline(never)]
    fn err(&self) -> Xerr {
        let mut errbuf = MaybeUninit::<[u8; 1024]>::uninit();
        if unsafe { Vship_GetDetailedLastErrorHandler(self.0, errbuf.as_mut_ptr().cast(), 1024) }
            == 0
        {
            vship_get_err(&mut errbuf);
        }
        vship_err_str(&errbuf)
    }

    #[inline(always)]
    fn chk(&self, ret: i32) {
        if ret != 0 {
            cold_path();
            fatal(self.err());
        }
    }

    pub fn submit_ssimu2(
        &self,
        src: &Planes,
        dis: &Planes,
        ls: &[i64; 3],
        ls2: &[i64; 3],
        slot: usize,
    ) {
        self.chk(unsafe {
            Vship_SSIMU2Submit(
                self.0,
                src.as_ptr(),
                dis.as_ptr(),
                ls.as_ptr(),
                ls2.as_ptr(),
                slot as i32,
            )
        });
    }

    pub fn wait_ssimu2(&self, slot: usize) -> f32 {
        let mut score = MaybeUninit::uninit();
        self.chk(unsafe { Vship_SSIMU2Wait(self.0, score.as_mut_ptr(), slot as i32) });
        unsafe { score.assume_init() as f32 }
    }

    pub fn submit_butter(
        &self,
        src: &Planes,
        dis: &Planes,
        ls: &[i64; 3],
        ls2: &[i64; 3],
        slot: usize,
    ) {
        self.chk(unsafe {
            Vship_ButterSubmit(
                self.0,
                src.as_ptr(),
                dis.as_ptr(),
                ls.as_ptr(),
                ls2.as_ptr(),
                slot as i32,
            )
        });
    }

    pub fn wait_butter(&self, slot: usize) -> f32 {
        let mut score = MaybeUninit::<VshipScoreButter>::uninit();
        let p = score.as_mut_ptr();
        unsafe { (*p).struct_type = ScoreButter };
        self.chk(unsafe { Vship_ButterWait(self.0, p, slot as i32) });
        unsafe { (*p).norm_q as f32 }
    }

    pub fn submit_cvvdp(
        &self,
        src: &[Planes],
        dis: &[Planes; BATCH],
        ls: &[i64; 3],
        ls2: &[i64; 3],
        slot: usize,
    ) {
        self.chk(unsafe {
            Vship_CVVDPSubmitBatch(
                self.0,
                src.as_ptr().cast(),
                dis.as_ptr().cast(),
                ls.as_ptr(),
                ls2.as_ptr(),
                src.len() as i32,
                slot as i32,
            )
        });
    }

    pub fn wait_cvvdp(&self, per_frame: bool, dst: &mut [f32], slot: usize) {
        let mut scores = [0.0; BATCH];
        let wait = if per_frame {
            Vship_CVVDPWaitBatchFrames
        } else {
            Vship_CVVDPWaitBatch
        };
        self.chk(unsafe { wait(self.0, scores.as_mut_ptr(), dst.len() as i32, slot as i32) });
        for (d, s) in dst.iter_mut().zip(scores) {
            *d = s as f32;
        }
    }

    pub fn reset_cvvdp(&self) {
        unsafe { Vship_Reset(self.0) };
    }
}

impl Drop for VshipProcessor {
    fn drop(&mut self) {
        unsafe { Vship_FreeHandler(self.0) };
    }
}

fn create_yuv_colorspace(
    width: u32,
    height: u32,
    sample: VshipSample,
    inf: &VidInf,
) -> VshipColorspace {
    let chroma_loc = match inf.chroma_sample_position {
        2 => TopLeft,
        _ => Left,
    };

    let matrix_val = match inf.matrix_coefficients {
        5 => YmBt470Bg,
        6 => St170M,
        9 => Bt2020Ncl,
        10 => Bt2020Cl,
        14 => Bt2100Ictcp,
        _ => YmBt709,
    };

    let transfer_val = match inf.transfer_characteristics {
        4 => TrBt470M,
        5 => TrBt470Bg,
        6 => Bt601,
        8 => Linear,
        13 => Srgb,
        16 => Pq,
        17 => St428,
        18 => Hlg,
        _ => TrBt709,
    };

    let primaries_val = match inf.color_primaries {
        -1 => Internal,
        4 => PrimBt470M,
        5 => PrimBt470Bg,
        9 => Bt2020,
        _ => PrimBt709,
    };

    let range_val = match inf.color_range {
        1 => Full,
        _ => Limited,
    };

    VshipColorspace {
        width: i64::from(width),
        height: i64::from(height),
        target_width: -1,
        target_height: -1,
        sample,
        range: range_val,
        chroma_location: chroma_loc,
        yuv_matrix: matrix_val,
        transfer_function: transfer_val,
        primaries: primaries_val,
        crop: VshipCropRectangle {
            top: 0,
            bottom: 0,
            left: 0,
            right: 0,
        },
    }
}
