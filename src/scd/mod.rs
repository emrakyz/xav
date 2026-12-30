#[cfg(target_feature = "avx512bw")]
include!("avx512.rs");
#[cfg(all(target_feature = "avx2", not(target_feature = "avx512bw")))]
include!("avx2.rs");

use alloc::{boxed::Box, sync::Arc, vec};
#[cfg(target_os = "linux")]
use alloc::{string::ToString as _, vec::Vec};
use core::mem::offset_of;

use crate::{
    chan::SpscRing,
    error::Xerr,
    fs::write as fs_write,
    path::Path,
    progs::ProgsBar,
    source::{VidDecoder, VidInf},
    thread::{available_parallelism, scope, spawn},
    y4m::Y4mMap,
};

// raw inp ring
const K: usize = 64;
const KR: usize = 8;
const PS: usize = 157504;
const PZ: usize = 35648;

#[repr(C, align(64))]
struct Ctx {
    st: usize,
    nf: usize,
    nt: usize,
    kt: usize,
    hb: usize,
    he: *mut u8,
    o: *mut f32,
    ol: usize,
    q: f64,
    qi: f64,
    cv: usize,
    ch: usize,
    sb: *mut f32,
    it: f32,
    pad: [usize; 2],
    rh: [u8; 64],
    ct: [u32; 128],
    wt: [f32; 2304],
    rm: Rm,
    buf: [u8; PS + K / 4 * PZ + 64],
    fp: [*const u8; K + 1],
    av: [usize; KR + 1],
}

const _: () = assert!(
    offset_of!(Ctx, rh) == 128
        && offset_of!(Ctx, it) == 104
        && offset_of!(Ctx, wt) == 704
        && offset_of!(Ctx, rm) == 9920
        && offset_of!(Ctx, buf) == 11968
);

fn ctx(dims: u64, tot: usize, md: usize, sc: &mut Vec<f32>) -> Box<Ctx> {
    let mut c = unsafe { Box::<Ctx>::new_zeroed().assume_init() };
    let d = |s: u32| (dims >> s) as usize & 0xffff;
    let (wb, hb) = (d(48) / 8, d(32) / 8);
    let (cl, rw) = (wb.min(64), hb.min(36));
    let hbd = md != 0;
    let ol = (tot + 47) & !15;
    *sc = vec![0.0; ol * 3];
    c.sb = unsafe { sc.as_mut_ptr().add(8) };
    c.o = c.sb;
    c.ol = ol * 4;
    c.hb = hb;
    let px = if hbd { 1.0f64 } else { 4.0 };
    c.q = px / 4.0 / (wb * hb) as f64;
    c.qi = 4.0 / px;
    c.it = if hbd { 8.75 } else { 7.0 };
    c.cv = d(16);
    c.ch = d(0) << usize::from(hbd);
    let x = |k: usize| (k.min(cl) * wb).div_ceil(cl);
    let y = |k: usize| (k * hb).div_ceil(rw);
    for r in 0..rw {
        let n = y(r + 1) - y(r);
        c.rh[r] = n as u8;
        for k in 0..cl {
            c.wt[r * 64 + k] = px as f32 * 2.0 / (n * (x(k + 1) - x(k))) as f32;
        }
    }
    tier(&mut c, wb, x);
    c
}

fn detect<const HW: bool>(
    dec: &mut VidDecoder,
    dims: u64,
    tot: usize,
    line: usize,
    md: usize,
) -> Vec<u8> {
    let ring = Arc::new(SpscRing::new());
    let ring2 = Arc::clone(&ring);
    let det = spawn(move || {
        let mut kf: Vec<usize> = Vec::with_capacity(tot + 1);
        let mut wt: Vec<f32> = Vec::with_capacity(tot + 16);
        let mut out: Vec<u8> = Vec::with_capacity((tot + tot / 75 + 3) * 21);
        let mut sc = Vec::new();
        let mut cx = ctx(dims, tot, md, &mut sc);
        cx.he = unsafe { cx.buf.as_mut_ptr().add(PS + KR / 4 * PZ) };
        let n = unsafe {
            [xav_scd_run, xav_scd_run16, xav_scd_run16s][md](
                (&raw const *ring2).cast(),
                &raw mut *cx,
                tot,
                kf.as_mut_ptr(),
                wt.as_mut_ptr(),
                out.as_mut_ptr(),
            )
        };
        unsafe { out.set_len(n) };
        out
    });
    let (rp, mut pb) = (Arc::as_ptr(&ring).cast(), ProgsBar::new());
    let p = (&raw mut pb).cast();
    unsafe {
        if HW {
            xav_scd_feed_hw(dec, rp, tot, line, p);
        } else {
            xav_scd_feed(dec, rp, tot, line, p);
        }
    }
    det.join()
}

// raw frames
fn mapped(map: &Y4mMap, st: usize, dims: u64, tot: usize, line: usize, md: usize) -> Vec<u8> {
    let mut kf: Vec<usize> = Vec::with_capacity(tot + 1);
    let mut wt: Vec<f32> = Vec::with_capacity(tot + 16);
    let mut out: Vec<u8> = Vec::with_capacity((tot + tot / 75 + 3) * 21);
    let mut sc = Vec::new();
    let mut cx = ctx(dims, tot, md, &mut sc);
    let mut pb = ProgsBar::new();
    let cost = [xav_scd_cost, xav_scd_cost16][md];
    let at = cx.cv * st + cx.ch;
    let luma = |i: usize| unsafe { map.frame(i).add(at) };
    cx.st = st;
    scope(|t| {
        t.spawn(|| (0..tot).for_each(|i| map.load(i)));
        for i in (0..tot).step_by(K) {
            let n = (tot - i).min(K);
            cx.fp[0] = luma(i.saturating_sub(1));
            for j in 0..K {
                cx.fp[j + 1] = luma(i + j.min(n - 1));
            }
            cx.he = unsafe { cx.buf.as_mut_ptr().add(PS + n.div_ceil(4) * PZ) };
            unsafe { cost(&raw mut *cx) };
            map.unload(i.max(1) - 1, n);
            pb.up_frames(i + n, tot, line, "SCD");
        }
    });
    unsafe {
        let n = xav_scd_cut(&raw mut *cx, tot, tot, kf.as_mut_ptr(), wt.as_mut_ptr());
        let n = xav_refine(kf.as_ptr(), n, tot, wt.as_ptr(), out.as_mut_ptr());
        out.set_len(n);
    }
    out
}

pub fn fd_scenes(
    vid_path: &Path,
    sc_file: &Path,
    inf: &VidInf,
    crop: (u32, u32),
    line: usize,
    hwdec: bool,
) -> Result<(), Xerr> {
    let tot = inf.frames;
    let (cv, ch) = crop;
    let dims = (u64::from(inf.width - ch * 2) << 48)
        | (u64::from(inf.height - cv * 2) << 32)
        | (u64::from(cv) << 16)
        | u64::from(ch);

    if inf.raw != 0
        && let Some(map) = Y4mMap::open(vid_path, inf.raw)
    {
        let md = usize::from(inf.is_10b);
        let content = mapped(&map, (inf.width as usize) << md, dims, tot, line, md);
        fs_write(sc_file, content)?;
        return Ok(());
    }

    let thr = available_parallelism() as i32;
    let mut dec = if hwdec {
        VidDecoder::new_hw(vid_path, thr)
    } else {
        VidDecoder::new(vid_path, thr)
    }
    .map_err(|e| e.to_string())?;

    let md = usize::from(inf.is_10b) << usize::from(hwdec);
    let content = if hwdec {
        detect::<true>(&mut dec, dims, tot, line, md)
    } else {
        detect::<false>(&mut dec, dims, tot, line, md)
    };

    fs_write(sc_file, content)?;
    Ok(())
}
