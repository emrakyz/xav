#[cfg(target_os = "linux")]
use alloc::vec::Vec;
use core::ptr::null;
#[cfg(any(feature = "x264", feature = "x265"))]
use core::{
    ffi::{CStr, c_int},
    ptr::write_bytes,
};

#[cfg(any(feature = "x264", feature = "x265"))]
use crate::annexb::{AnnexbDec, PAD};
#[cfg(any(feature = "avm", feature = "svtav2"))]
use crate::dav2d::Dav2dDec;
#[cfg(feature = "dsv2")]
use crate::dsv2::Dsv2Dec;
#[cfg(all(target_os = "linux", not(test)))]
use crate::fmath::{FloatExt as _, Powf as _};
#[cfg(feature = "x264")]
use crate::source::AV_CODEC_ID_H264;
#[cfg(feature = "x265")]
use crate::source::AV_CODEC_ID_HEVC;
#[cfg(feature = "vvenc")]
use crate::vvdec::VvdecDec;
use crate::{
    dav1d::Dav1dDec,
    error::fatal,
    interp::{fc_spline, lerp, pchip},
    pipeline::{MetricProgs, Pipeline},
    progs::Tracker,
    vship::{BATCH, BATCHES, SLOTS, VshipProcessor},
    worker::WorkPkg,
};

pub struct ProbeDec {
    dav1d: Option<Dav1dDec>,
    #[cfg(any(feature = "avm", feature = "svtav2"))]
    dav2d: Option<Dav2dDec>,
    #[cfg(feature = "vvenc")]
    vvdec: Option<VvdecDec>,
    #[cfg(any(feature = "x264", feature = "x265"))]
    annexb: Option<AnnexbDec>,
}

pub fn make_dav1d(threads: i32, w: u32, h: u32) -> ProbeDec {
    ProbeDec {
        dav1d: Some(Dav1dDec::new(threads, w, h).unwrap_or_else(|e| fatal(e))),
        #[cfg(any(feature = "avm", feature = "svtav2"))]
        dav2d: None,
        #[cfg(feature = "vvenc")]
        vvdec: None,
        #[cfg(any(feature = "x264", feature = "x265"))]
        annexb: None,
    }
}

#[cfg(any(feature = "avm", feature = "svtav2"))]
pub fn make_dav2d(threads: i32, w: u32, h: u32) -> ProbeDec {
    ProbeDec {
        dav1d: None,
        dav2d: Some(Dav2dDec::new(threads, w, h).unwrap_or_else(|e| fatal(e))),
        #[cfg(feature = "vvenc")]
        vvdec: None,
        #[cfg(any(feature = "x264", feature = "x265"))]
        annexb: None,
    }
}

#[cfg(feature = "vvenc")]
pub fn make_vvdec(threads: i32, _: u32, _: u32) -> ProbeDec {
    ProbeDec {
        dav1d: None,
        #[cfg(any(feature = "avm", feature = "svtav2"))]
        dav2d: None,
        vvdec: Some(VvdecDec::new(threads).unwrap_or_else(|e| fatal(e))),
        #[cfg(any(feature = "x264", feature = "x265"))]
        annexb: None,
    }
}

#[cfg(any(feature = "x264", feature = "x265"))]
fn make_annexb(threads: i32, id: c_int, name: &'static CStr, w: u32, h: u32) -> ProbeDec {
    ProbeDec {
        dav1d: None,
        #[cfg(any(feature = "avm", feature = "svtav2"))]
        dav2d: None,
        #[cfg(feature = "vvenc")]
        vvdec: None,
        annexb: Some(AnnexbDec::new(threads, id, name, w, h).unwrap_or_else(|e| fatal(e))),
    }
}

#[cfg(feature = "x265")]
pub fn make_hevc(threads: i32, w: u32, h: u32) -> ProbeDec {
    make_annexb(threads, AV_CODEC_ID_HEVC, c"hevc", w, h)
}

#[cfg(feature = "x264")]
pub fn make_avc(threads: i32, w: u32, h: u32) -> ProbeDec {
    make_annexb(threads, AV_CODEC_ID_H264, c"h264", w, h)
}

pub fn prep_dav1d(d: &mut ProbeDec, pkg: &WorkPkg, _: u16, _: f32) -> u64 {
    unsafe { d.dav1d.as_mut().unwrap_unchecked() }.load(&pkg.probe);
    pkg.probe.len() as u64
}

#[cfg(any(feature = "avm", feature = "svtav2"))]
pub fn prep_dav2d(d: &mut ProbeDec, pkg: &WorkPkg, _: u16, _: f32) -> u64 {
    unsafe { d.dav2d.as_mut().unwrap_unchecked() }.load(&pkg.probe);
    pkg.probe.len() as u64
}

#[cfg(feature = "vvenc")]
pub fn prep_vvdec(d: &mut ProbeDec, pkg: &WorkPkg, _: u16, _: f32) -> u64 {
    unsafe { d.vvdec.as_mut().unwrap_unchecked() }.load(&pkg.probe, pkg.frame_cnt);
    pkg.probe.len() as u64
}

#[cfg(any(feature = "x264", feature = "x265"))]
pub fn prep_annexb(d: &mut ProbeDec, pkg: &WorkPkg, _: u16, _: f32) -> u64 {
    unsafe { d.annexb.as_mut().unwrap_unchecked() }.load(&pkg.probe);
    pkg.probe.len() as u64
}

#[cfg(feature = "dsv2")]
pub const fn make_dsv2(_: i32, _: u32, _: u32) -> Dsv2Dec {
    Dsv2Dec::new()
}

#[cfg(feature = "dsv2")]
pub const fn prep_dsv2(d: &mut Dsv2Dec, pkg: &WorkPkg, _: u16, _: f32) -> u64 {
    d.load(pkg.probe.as_slice());
    pkg.probe.len() as u64
}

// bitreader reads past an au; PAD zeros in spare cap
#[cfg(any(feature = "x264", feature = "x265"))]
pub fn pad_probe(probe: &mut Vec<u8>) {
    let n = probe.len();
    probe.reserve(PAD);
    unsafe { write_bytes(probe.as_mut_ptr().add(n), 0, PAD) };
}

fn frame_dav1d(d: &mut ProbeDec, i: usize) -> [*const u8; 3] {
    unsafe { d.dav1d.as_mut().unwrap_unchecked() }.dec_next(i)
}

const fn strides_dav1d(d: &ProbeDec) -> [i64; 3] {
    unsafe { d.dav1d.as_ref().unwrap_unchecked() }.strides()
}

#[cfg(any(feature = "avm", feature = "svtav2"))]
fn frame_dav2d(d: &mut ProbeDec, i: usize) -> [*const u8; 3] {
    unsafe { d.dav2d.as_mut().unwrap_unchecked() }.dec_next(i)
}

#[cfg(any(feature = "avm", feature = "svtav2"))]
const fn strides_dav2d(d: &ProbeDec) -> [i64; 3] {
    unsafe { d.dav2d.as_ref().unwrap_unchecked() }.strides()
}

#[cfg(feature = "vvenc")]
fn frame_vvdec(d: &mut ProbeDec, i: usize) -> [*const u8; 3] {
    unsafe { d.vvdec.as_mut().unwrap_unchecked() }.dec_next(i)
}

#[cfg(feature = "vvenc")]
fn strides_vvdec(d: &ProbeDec) -> [i64; 3] {
    unsafe { d.vvdec.as_ref().unwrap_unchecked() }.strides()
}

#[cfg(any(feature = "x264", feature = "x265"))]
fn frame_annexb(d: &mut ProbeDec, i: usize) -> [*const u8; 3] {
    unsafe { d.annexb.as_mut().unwrap_unchecked() }.dec_next(i)
}

#[cfg(any(feature = "x264", feature = "x265"))]
fn strides_annexb(d: &ProbeDec) -> [i64; 3] {
    unsafe { d.annexb.as_ref().unwrap_unchecked() }.strides()
}

pub const JOD_A: f32 = 0.043_956_94;
pub const JOD_EXP: f32 = 0.930_204_3;

pub fn inverse_jod(score: f32) -> f32 {
    ((10.0 - score) / JOD_A).powf(1.0 / JOD_EXP)
}

pub fn jod(q: f32) -> f32 {
    JOD_A.mul_add(-q.powf(JOD_EXP), 10.0)
}

#[derive(Clone, Copy)]
pub struct Probe {
    pub crf: f32,
    pub score: f32,
}

pub struct Interp {
    pairs: Vec<(f32, f32)>,
    x: Vec<f32>,
    y: Vec<f32>,
}

impl Interp {
    pub const fn new() -> Self {
        Self {
            pairs: Vec::new(),
            x: Vec::new(),
            y: Vec::new(),
        }
    }

    pub fn clear(&mut self) {
        self.pairs.clear();
        self.x.clear();
        self.y.clear();
    }
}

pub fn interpolate_crf(probes: &[Probe], target: f32, round: u8, sc: &mut Interp) -> f32 {
    sc.clear();
    sc.pairs.extend(probes.iter().map(|p| (p.score, p.crf)));
    sc.pairs.sort_unstable_by(|a, b| a.0.total_cmp(&b.0));

    sc.x.extend(sc.pairs.iter().map(|p| p.0));
    sc.y.extend(sc.pairs.iter().map(|p| p.1));

    match round {
        3 => lerp(&sc.x, &sc.y, target),
        4 => fc_spline(&sc.x, &sc.y, target),
        _ => pchip(&sc.x, &sc.y, target),
    }
}

macro_rules! calc_frames {
    ($name:ident, $dec:ty, $frame:expr, $strides:expr, $submit:ident, $wait:ident) => {
        pub fn $name(
            pkg: &WorkPkg,
            dec: &mut $dec,
            pipe: &Pipeline,
            vship: &VshipProcessor,
            agg: &Agg,
            scores: &mut Vec<f32>,
            mp: &MetricProgs,
        ) -> f32 {
            scores.clear();
            let n = pkg.frame_cnt;
            let tk = Tracker::new_met(
                mp.prog,
                mp.slot,
                pkg.chnk.idx,
                n,
                Some((mp.crf, mp.last_score)),
            );
            let [u, v] = pipe.met_off;
            let mut src = pkg.yuv.as_ptr();
            let mut dis_strides = [0i64; 3];
            let dst = scores.as_mut_ptr();

            macro_rules! submit {
                ($i: expr,$first: expr) => {{
                    let slot = $i % SLOTS;
                    tk.set($i + 1);
                    let dis = ($frame)(dec, slot);
                    if $first {
                        dis_strides = ($strides)(dec);
                    }
                    let planes = unsafe { [src, src.add(u), src.add(v)] };
                    vship.$submit(&planes, &dis, &pipe.met_strides, &dis_strides, slot);
                    src = unsafe { src.add(pipe.frame_sz) };
                }};
            }

            submit!(0, true);
            for i in 1..n.min(SLOTS) {
                submit!(i, false);
            }
            for i in SLOTS..n {
                unsafe { dst.add(i - SLOTS).write(vship.$wait(i % SLOTS)) };
                submit!(i, false);
            }
            for i in n.saturating_sub(SLOTS)..n {
                unsafe { dst.add(i).write(vship.$wait(i % SLOTS)) };
            }

            tk.freeze();
            unsafe { scores.set_len(n) };
            (agg.f)(scores, agg.frac)
        }
    };
}

macro_rules! calc_batches {
    ($name:ident, $dec:ty, $frame:expr, $strides:expr) => {
        pub fn $name(
            pkg: &WorkPkg,
            dec: &mut $dec,
            pipe: &Pipeline,
            vship: &VshipProcessor,
            agg: &Agg,
            scores: &mut Vec<f32>,
            mp: &MetricProgs,
        ) -> f32 {
            vship.reset_cvvdp();
            let n = pkg.frame_cnt;
            let tk = Tracker::new_met(
                mp.prog,
                mp.slot,
                pkg.chnk.idx,
                n,
                Some((mp.crf, mp.last_score)),
            );
            let [u, v] = pipe.met_off;
            let mut src = pkg.yuv.as_ptr();
            let mut dis_strides = [0i64; 3];
            let mut a = [[null(); 3]; BATCH];
            let mut b = [[null(); 3]; BATCH];
            unsafe { scores.set_len(n) };

            let batch = pipe.batch;
            let cnt = n.div_ceil(batch);
            for k in 0..cnt {
                let slot = k % BATCHES;
                let at = k * batch;
                if k >= BATCHES {
                    let i = at - batch * BATCHES;
                    let dst = unsafe { scores.get_unchecked_mut(i..i + batch) };
                    vship.wait_cvvdp(agg.per_frame, dst, slot);
                }
                let m = batch.min(n - at);
                for (j, (a, b)) in a.iter_mut().zip(&mut b).take(m).enumerate() {
                    tk.set(at + j + 1);
                    *b = ($frame)(dec, slot * batch + j);
                    *a = unsafe { [src, src.add(u), src.add(v)] };
                    src = unsafe { src.add(pipe.frame_sz) };
                }
                if k == 0 {
                    dis_strides = ($strides)(dec);
                }
                let a = unsafe { a.get_unchecked(..m) };
                vship.submit_cvvdp(a, &b, &pipe.met_strides, &dis_strides, slot);
            }
            for k in cnt.saturating_sub(BATCHES)..cnt {
                let i = k * batch;
                let dst = unsafe { scores.get_unchecked_mut(i..n.min(i + batch)) };
                vship.wait_cvvdp(agg.per_frame, dst, k % BATCHES);
            }

            tk.freeze();
            (agg.f)(scores, agg.frac)
        }
    };
}

pub struct Agg {
    f: fn(&mut [f32], f32) -> f32,
    frac: f32,
    per_frame: bool,
}

impl Agg {
    #[cold]
    #[inline(never)]
    #[must_use]
    pub fn new(mode: &str, reset_cvvdp: bool, sort_desc: bool) -> Self {
        let pct = mode
            .strip_prefix('p')
            .and_then(|p| p.parse::<f32>().ok())
            .map(|p| p / 100.0);
        match (reset_cvvdp, pct) {
            (true, Some(p)) => Self {
                f: agg_cvvdp_pct,
                frac: p,
                per_frame: true,
            },
            (true, None) => Self {
                f: agg_last,
                frac: 0.0,
                per_frame: false,
            },
            (false, Some(p)) => Self {
                f: if sort_desc { agg_pct_desc } else { agg_pct_asc },
                frac: p,
                per_frame: false,
            },
            (false, None) => Self {
                f: agg_mean,
                frac: 0.0,
                per_frame: false,
            },
        }
    }
}

// cvvdp accumulates to last frame
const fn agg_last(scores: &mut [f32], _frac: f32) -> f32 {
    unsafe { *scores.last().unwrap_unchecked() }
}

fn agg_mean(scores: &mut [f32], _frac: f32) -> f32 {
    scores.iter().sum::<f32>() / scores.len() as f32
}

// non-linear jod space
fn agg_cvvdp_pct(scores: &mut [f32], frac: f32) -> f32 {
    for s in &mut *scores {
        *s = inverse_jod(*s);
    }
    scores.sort_unstable_by(|a, b| b.total_cmp(a));
    jod(pct_mean(scores, frac))
}

fn agg_pct_desc(scores: &mut [f32], frac: f32) -> f32 {
    scores.sort_unstable_by(|a, b| b.total_cmp(a));
    pct_mean(scores, frac)
}

fn agg_pct_asc(scores: &mut [f32], frac: f32) -> f32 {
    scores.sort_unstable_by(f32::total_cmp);
    pct_mean(scores, frac)
}

#[inline]
fn pct_mean(scores: &[f32], frac: f32) -> f32 {
    let cutoff = ((scores.len() as f32 * frac).ceil() as usize).min(scores.len());
    unsafe { scores.get_unchecked(..cutoff) }
        .iter()
        .sum::<f32>()
        / cutoff as f32
}

macro_rules! make_metrics {
    ($dec:ty, $frame:expr, $strides:expr, $ss:ident, $bu:ident, $cv:ident) => {
        calc_frames!($ss, $dec, $frame, $strides, submit_ssimu2, wait_ssimu2);
        calc_frames!($bu, $dec, $frame, $strides, submit_butter, wait_butter);
        calc_batches!($cv, $dec, $frame, $strides);
    };
}

make_metrics!(
    ProbeDec,
    frame_dav1d,
    strides_dav1d,
    calc_ssimu2_dav1d,
    calc_butter_dav1d,
    calc_cvvdp_dav1d
);
#[cfg(any(feature = "avm", feature = "svtav2"))]
make_metrics!(
    ProbeDec,
    frame_dav2d,
    strides_dav2d,
    calc_ssimu2_dav2d,
    calc_butter_dav2d,
    calc_cvvdp_dav2d
);
#[cfg(feature = "vvenc")]
make_metrics!(
    ProbeDec,
    frame_vvdec,
    strides_vvdec,
    calc_ssimu2_vvdec,
    calc_butter_vvdec,
    calc_cvvdp_vvdec
);
#[cfg(any(feature = "x264", feature = "x265"))]
make_metrics!(
    ProbeDec,
    frame_annexb,
    strides_annexb,
    calc_ssimu2_annexb,
    calc_butter_annexb,
    calc_cvvdp_annexb
);
#[cfg(feature = "dsv2")]
make_metrics!(
    Dsv2Dec,
    Dsv2Dec::dec_next,
    Dsv2Dec::strides,
    calc_ssimu2_dsv2,
    calc_butter_dsv2,
    calc_cvvdp_dsv2
);
