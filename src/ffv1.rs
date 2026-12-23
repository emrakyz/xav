#[cfg(target_os = "linux")]
use alloc::{boxed::Box, vec::Vec};
use alloc::{collections::BTreeSet, sync::Arc};
use core::{
    arch::x86_64::__cpuid_count,
    array::from_fn,
    cell::UnsafeCell,
    hint::{cold_path, spin_loop},
    iter::repeat_with,
    mem::{ManuallyDrop, zeroed},
    ptr::{copy_nonoverlapping, from_ref, null, null_mut},
    slice::{from_raw_parts, from_raw_parts_mut},
    sync::atomic::{
        AtomicPtr, AtomicU32, AtomicU64, AtomicUsize,
        Ordering::{AcqRel, Acquire, Relaxed, Release, SeqCst},
    },
};

#[cfg(target_os = "windows")]
use crate::plat::{xav_plat_wait as futex_wait, xav_plat_wake as futex_wake};
#[cfg(target_os = "linux")]
use crate::sys::{futex_wait, futex_wake};
use crate::{
    Args,
    chan::{SeqRing, spmc_close, spmc_recv, spmc_send},
    chunk::{Chunk, ChunkComp},
    dec::{Bufs, dec_chnks},
    enc::{WorkerStats, build_skip_set, load_resume_data, max_chnk_bytes},
    error::fatal,
    fs::{File, read, write, write_at},
    io::{Write as _, print_fmt, stdout},
    path::Path,
    pipeline::Pipeline,
    platform::mapped,
    progs::{ProgsTrack, Tracker},
    scal,
    source::{DecStrat, VidInf},
    thread::{available_parallelism, scope, spawn},
    worker::WorkPkg,
    y4m::Y4mMap,
};

// 10x10 slices; gop = chunk
const AX: usize = 10;
pub const NS: usize = AX * AX;
// frames/task
const SEG: usize = 16;
const COUNTED: usize = 256 * 1920 * 1080 * 3 / 2;

const LANES: usize = 8;
const BLOCK: usize = 64;

const WIDE: bool = cfg!(target_feature = "avx512bw");
const PACK: usize = if WIDE { 64 } else { 32 };
// 0 is no sum in wide coder
const BIAS: u16 = WIDE as u16;

// vectors read & write past end
const ROW: usize = 7680 / AX;
const PAD: usize = 64;
// 21/symbol, end bin, zeros to whole block
const BINS: usize = ROW * 21 + 3 * BLOCK;

const LUMA: [&[i16]; 5] = [
    &[0, 1, 4, 11, 34],
    &[0, 1, 3, 6, 11, 26],
    &[0, 5],
    &[0, 2, 5, 12],
    &[0, 3],
];
const CHROMA: [&[i16]; 5] = [
    &[0, 1, 2, 4, 8, 16],
    &[0, 1, 2, 4, 8, 16],
    &[0, 1],
    &[0, 1, 3],
    &[0, 2],
];
const TABS: [[&[i16]; 5]; 2] = [LUMA, CHROMA];

const fn weights(t: [&[i16]; 5]) -> ([i16; 5], usize) {
    let (mut m, mut p, mut k) = ([0; 5], 1, 0);
    while k < 5 {
        m[k] = p as i16;
        p *= 2 * t[k].len() + 1;
        k += 1;
    }
    (m, p.div_ceil(2))
}
const W: [([i16; 5], usize); 2] = [weights(LUMA), weights(CHROMA)];
// ffmpeg max 32768 unfolded
const _: () = assert!(W[0].1 <= 1 << 14 && W[1].1 <= 1 << 14, "ffmpeg cap");
const CTX: usize = W[0].1 + W[1].1;

#[repr(C, align(64))]
struct Syms([u32; 2 * (ROW + PAD) + 32]);
#[repr(C, align(64))]
struct Queue([u16; BINS]);
type St = [[u8; 32]; CTX];
// 8 slices stay in l2
#[repr(C, align(64))]
struct Mem([[[u8; 16]; CTX]; 2]);
// near, far & rare residuals; then chroma
type Sets<T> = [[[T; 16]; 1 << 14]; 6];
#[repr(C, align(64))]
struct Cnt(Sets<u8>);
#[repr(C, align(64))]
struct Big(Sets<u64>);
type Next = [[u8; 256]; 2];

// 14 is never used
const fn slot(set: usize, k: usize) -> usize {
    let (e, n) = [(0, 5), (5, 3), (8, 2)][set];
    match k {
        0 => 0,
        1..=20 => match (k - 1).wrapping_sub(2 * e) {
            0 => 1,
            // shares byte with next step; 1 in both
            1 => 15,
            j if j < 2 * n => j,
            _ => 14,
        },
        _ if k - 21 < e + n - 1 => 2 * n + k - 21,
        _ => 14,
    }
}
const SLOT: [[u8; 32]; 3] = {
    let mut t = [[14; 32]; 3];
    let mut i = 0;
    while i < 90 {
        t[i / 30][i % 30] = slot(i / 30, i % 30) as u8;
        i += 1;
    }
    t
};

#[repr(C, align(64))]
struct Steps([u8; 1024 * 16 + 16]);
#[unsafe(export_name = "xav_ffv1_step")]
static STEP: Steps = {
    let mut t = [0; 1024 * 16 + 16];
    let mut i = 0usize;
    while i < 1024 {
        let (a, s) = if i < 512 { (i, 1) } else { (1024 - i, 2) };
        let set = (a > 31) as usize + (a > 255) as usize;
        let mut k = 0;
        while k < 30 {
            let on = if k == 0 {
                true
            } else if a == 0 {
                false
            } else if k < 21 {
                k == s + 2 * a.ilog2() as usize
            } else {
                k - 21 < a.ilog2() as usize && (a >> (k - 21)) & 1 != 0
            };
            if on {
                t[i * 16 + set + slot(set, k)] = 1;
            }
            k += 1;
        }
        i += 1;
    }
    Steps(t)
};

const ONE: [u8; 256] = [
    0, 31, 3, 5, 5, 5, 7, 9, 11, 12, 10, 9, 14, 16, 25, 25, 14, 29, 29, 29, 31, 31, 31, 31, 34, 31,
    34, 34, 35, 35, 38, 36, 39, 39, 40, 41, 42, 43, 43, 44, 46, 48, 48, 49, 50, 50, 52, 53, 53, 54,
    54, 45, 55, 60, 60, 61, 61, 45, 62, 63, 62, 65, 74, 74, 50, 71, 71, 77, 59, 75, 76, 77, 84, 66,
    71, 88, 84, 84, 82, 82, 89, 91, 87, 90, 88, 69, 97, 96, 89, 91, 97, 96, 103, 81, 99, 101, 97,
    103, 105, 104, 99, 105, 100, 104, 105, 107, 112, 109, 113, 112, 102, 116, 116, 119, 122, 120,
    119, 115, 126, 122, 123, 125, 120, 126, 129, 127, 125, 132, 108, 131, 138, 135, 129, 136, 141,
    138, 141, 143, 133, 137, 145, 142, 143, 145, 147, 144, 145, 150, 139, 151, 149, 155, 157, 159,
    146, 158, 156, 161, 161, 164, 165, 162, 164, 153, 166, 169, 170, 174, 178, 175, 173, 163, 181,
    169, 176, 174, 177, 178, 181, 186, 184, 180, 190, 185, 187, 189, 185, 186, 183, 190, 191, 193,
    188, 194, 195, 197, 200, 198, 196, 198, 201, 202, 203, 204, 206, 199, 207, 209, 210, 208, 212,
    211, 213, 214, 215, 216, 217, 218, 219, 220, 221, 222, 223, 224, 226, 227, 225, 228, 229, 230,
    232, 233, 231, 234, 235, 236, 237, 238, 239, 241, 243, 241, 240, 243, 247, 248, 245, 246, 248,
    250, 250, 252, 252, 254, 254, 227,
];
// start at n/256 odds of 1
const START: [u8; 256] = [
    128, 2, 3, 3, 4, 5, 7, 7, 8, 11, 12, 12, 13, 13, 16, 14, 14, 17, 18, 19, 20, 21, 22, 25, 25,
    26, 26, 28, 29, 31, 31, 32, 32, 34, 35, 36, 37, 37, 39, 39, 41, 41, 43, 43, 46, 46, 46, 48, 48,
    48, 49, 53, 53, 53, 54, 55, 55, 55, 60, 60, 60, 62, 62, 62, 63, 63, 65, 67, 67, 67, 71, 71, 72,
    72, 72, 76, 76, 76, 76, 76, 84, 84, 80, 82, 87, 87, 87, 87, 87, 87, 87, 90, 90, 92, 92, 92, 97,
    97, 97, 98, 98, 98, 98, 101, 105, 105, 107, 107, 106, 109, 109, 112, 112, 112, 113, 116, 114,
    119, 119, 120, 120, 120, 123, 121, 121, 125, 127, 127, 127, 129, 129, 131, 131, 130, 135, 136,
    136, 136, 136, 137, 137, 140, 140, 144, 144, 144, 144, 147, 150, 150, 149, 151, 151, 155, 158,
    158, 153, 158, 159, 164, 159, 164, 164, 164, 166, 164, 170, 169, 169, 169, 169, 169, 169, 169,
    168, 172, 172, 172, 180, 180, 180, 180, 180, 180, 184, 185, 185, 185, 189, 189, 191, 194, 193,
    193, 194, 194, 194, 196, 196, 196, 200, 201, 201, 203, 203, 203, 207, 207, 208, 208, 208, 210,
    210, 213, 213, 214, 215, 215, 216, 218, 218, 220, 221, 222, 223, 223, 226, 225, 227, 228, 228,
    230, 232, 231, 233, 234, 236, 237, 238, 242, 242, 242, 242, 240, 243, 243, 244, 247, 248, 249,
    250, 250, 251, 251, 254, 254,
];
static NX: Next = both(&ONE);

const fn both(one: &[u8; 256]) -> Next {
    let mut t = [[0; 256], *one];
    let mut i = 1;
    while i < 256 {
        t[0][i] = one[256 - i].wrapping_neg();
        i += 1;
    }
    t
}

const DEF: [u8; 256] = {
    const fn up(p: i64) -> i64 {
        p + ((((1 << 32) - p) * 214_748_364 + (1 << 31)) >> 32)
    }
    const fn p8(p: i64) -> i64 {
        (256 * p + (1 << 31)) >> 32
    }
    let mut t = [0; 256];
    let (mut last, mut p, mut i) = (0, 1 << 31, 0);
    while i < 128 {
        let v = if p8(p) > last { p8(p) } else { last + 1 };
        if last != 0 && last < 256 && v <= 248 {
            t[last as usize] = v as u8;
        }
        p = up(p);
        last = v;
        i += 1;
    }
    let mut i = 8;
    while i <= 248 {
        if t[i as usize] == 0 {
            let v = p8(up(((i << 32) + 128) >> 8));
            let v = if v > i { v } else { i + 1 };
            t[i as usize] = if v > 248 { 248 } else { v as u8 };
        }
        i += 1;
    }
    t
};

// 15 stays 0
const fn byte_of(k: usize) -> usize {
    match k {
        0..=5 => k,
        6..=10 | 16..=20 => k + 10,
        11..=15 => k - 1,
        21 => 15,
        22..=25 => 31 - k,
        26..=30 => 51 - k,
        _ => 31,
    }
}

const fn quant(d: i32, at: &[i16]) -> i32 {
    let a = d.unsigned_abs() as i16;
    let (mut s, mut i) = (0, 0);
    while i < at.len() {
        s += (a > at[i]) as i32;
        i += 1;
    }
    if d < 0 { -s } else { s }
}

const fn weight(pl: usize, k: usize) -> i32 {
    let w = W[pl].0;
    (if k < 2 { w[k] } else { w[k] / w[2] }) as i32
}

#[cfg(target_feature = "avx512bw")]
#[repr(C, align(64))]
struct Quant {
    q: [[i8; 64]; 6],
    w: [u8; 4],
}

#[cfg(target_feature = "avx512bw")]
const fn quants(pl: usize) -> Quant {
    let mut q = [[0; 64]; 6];
    let mut k = 0;
    while k < 6 {
        let mut i = 0;
        while i < 64 {
            let d = match k {
                0 if pl == 0 => i,
                5 => i - 64,
                _ => (i ^ 32) - 32,
            };
            let v = quant(d, TABS[pl][k % 5]) * weight(pl, k % 5);
            q[k][i as usize] = v as i8;
            i += 1;
        }
        k += 1;
    }
    let w = W[pl].0[2] as u8;
    Quant { q, w: [1, w, 1, w] }
}

#[cfg(not(target_feature = "avx512bw"))]
#[repr(C, align(32))]
struct Quant {
    q: [[i8; 16]; 6],
    over: [[u8; 32]; 2],
    step: [u8; 32],
    w: [[u8; 2]; 16],
}

#[cfg(not(target_feature = "avx512bw"))]
const fn quants(pl: usize) -> Quant {
    let t = TABS[pl];
    let (mut q, mut over) = ([[0; 16]; 6], [[0; 32]; 2]);
    let mut k = 0;
    while k < 5 {
        let mut i = 0;
        while i < 16 {
            q[k][i as usize] = (quant(i, t[k]) * weight(pl, k)) as i8;
            i += 1;
        }
        let last = t[k][t[k].len() - 1];
        if k < 2 {
            over[k] = [last as u8 + 1; 32];
        }
        assert!((last < 15) == (k > 1), "kernel");
        k += 1;
    }
    Quant {
        q,
        over,
        step: [weight(pl, 1) as u8; 32],
        w: [[1, W[pl].0[2] as u8]; 16],
    }
}

#[unsafe(export_name = "xav_ffv1_quant")]
static QUANT: [Quant; 2] = [quants(0), quants(1)];

#[repr(C, align(64))]
struct Tab {
    #[cfg(not(target_feature = "avx512bw"))]
    rows: [[u8; 16]; 16],
    next: [u8; 256],
    seq: [Seq; 1024],
    // -1 at 0, 127 at 1
    sign: [[i8; 32]; 1024],
    // bins 5-20
    #[cfg(not(target_feature = "avx512bw"))]
    far: [[[u8; 2]; 16]; 1024],
}
#[repr(C)]
#[derive(Clone, Copy)]
struct Seq {
    pick: [[u8; 2]; 28],
    len: u64,
}

// rows are deltas but 1st of each half
#[cfg(not(target_feature = "avx512bw"))]
const fn deltas() -> [[u8; 16]; 16] {
    let mut t = [[0; 16]; 16];
    let mut i = 0;
    while i < 256 {
        t[i / 16][i % 16] = ONE[i] ^ if i % 128 < 16 { 0 } else { ONE[i - 16] };
        i += 1;
    }
    t
}

// vpermb takes byte 15, vpshufb 0
const NIL: u8 = 0x8F;

#[unsafe(export_name = "xav_ffv1_tab")]
static TAB: Tab = {
    let mut t = Tab {
        #[cfg(not(target_feature = "avx512bw"))]
        rows: deltas(),
        next: ONE,
        seq: [Seq {
            pick: [[0; 2]; 28],
            len: 0,
        }; 1024],
        sign: [[0; 32]; 1024],
        #[cfg(not(target_feature = "avx512bw"))]
        far: [[[0x80; 2]; 16]; 1024],
    };
    let mut i = 0;
    while i < 1024 {
        let v = (i as i32 ^ 512) - 512;
        let a = v.unsigned_abs();
        let e = if a == 0 { 0 } else { a.ilog2() as usize };
        let bins = if a == 0 { 1 } else { 2 * e + 3 };
        let mut n = 0;
        while n < bins {
            let (k, bit) = if n == 0 {
                (0, a == 0)
            } else if n <= e {
                (n, true)
            } else if n == e + 1 {
                (n, false)
            } else if n < bins - 1 {
                let b = 2 * e + 1 - n;
                (22 + b, (a >> b) & 1 != 0)
            } else {
                (11 + e, v < 0)
            };
            let k = byte_of(k);
            t.sign[i][k] = if bit { 127 } else { -1 };
            t.seq[i].pick[n] = [if bit { k as u8 } else { NIL }, k as u8];
            #[cfg(not(target_feature = "avx512bw"))]
            if k > 15 {
                t.seq[i].pick[n] = [0x80; 2];
                t.far[i][n - 5] = [if bit { k as u8 & 15 } else { NIL }, k as u8 & 15];
            }
            n += 1;
        }
        t.seq[i].len = 2 * bins as u64;
        i += 1;
    }
    t
};

#[repr(C, align(64))]
struct Eng {
    rng: [u16; LANES],
    low: [u16; LANES],
    src: [*const u16; LANES],
    sum: [*mut u16; LANES],
    bin: Bins,
}
#[repr(C, align(64))]
struct Bins([[u16; LANES]; BLOCK]);

type SymFn =
    unsafe extern "C" fn(*mut [u8; 16], *const u32, usize, *mut u16, *const u32) -> *mut u16;
type RowFn = unsafe extern "C" fn(*const u8, *const u8, *const u8, usize, u64, *mut u32, usize);

macro_rules! syms {
    ($($f:ident),*) => {
        unsafe extern "C" {
            $(fn $f(
                st: *mut [u8; 16],
                src: *const u32,
                w: usize,
                q: *mut u16,
                next: *const u32,
            ) -> *mut u16;)*
        }
    };
}
syms!(xav_ffv1_sym8, xav_ffv1_sym10);

macro_rules! rows {
    ($($f:ident),*) => {
        unsafe extern "C" {
            $(fn $f(
                c: *const u8,
                t: *const u8,
                tt: *const u8,
                w: usize,
                last: u64,
                out: *mut u32,
                stride: usize,
            );)*
        }
    };
}
rows!(
    xav_ffv1_flag_l8,
    xav_ffv1_flag_c8,
    xav_ffv1_flag_l10,
    xav_ffv1_flag_c10
);
rows!(
    xav_ffv1_list_l8,
    xav_ffv1_list_c8,
    xav_ffv1_list_l10,
    xav_ffv1_list_c10
);

const FLAG: [[RowFn; 2]; 2] = [
    [xav_ffv1_flag_l8, xav_ffv1_flag_c8],
    [xav_ffv1_flag_l10, xav_ffv1_flag_c10],
];
const LIST: [[RowFn; 2]; 2] = [
    [xav_ffv1_list_l8, xav_ffv1_list_c8],
    [xav_ffv1_list_l10, xav_ffv1_list_c10],
];

unsafe extern "C" {
    fn xav_ffv1_count(cnt: *mut [u8; 16], src: *const u32, w: usize, big: *mut [u64; 16]);
    fn xav_ffv1_code(e: *mut Eng, n: usize);
    fn xav_ffv1_bytes(sum: *const u16, n: usize, out: *mut u8) -> u32;
}

// low holds n unwritten bits above 16
struct Rc {
    low: u64,
    rng: u32,
    n: u32,
    p: *mut u8,
}

impl Rc {
    const fn new(p: *mut u8) -> Self {
        Self {
            low: 0,
            rng: 0xFF00,
            n: 0,
            p,
        }
    }

    fn put(&mut self, s: u8, bit: bool) {
        let one = (self.rng * u32::from(s)) >> 8;
        let zero = self.rng - one;
        if bit {
            self.low += u64::from(zero);
            self.rng = one;
        } else {
            self.rng = zero;
        }
        if self.rng < 256 {
            self.rng <<= 8;
            self.low <<= 8;
            self.n += 8;
            if self.n == 40 {
                self.flush();
            }
        }
    }

    fn sym<const SIGNED: bool>(&mut self, st: &mut [u8; 32], nx: &Next, v: i32) {
        let i = v as usize & 1023;
        let Seq { pick, len } = TAB.seq[i];
        #[cfg(not(target_feature = "avx512bw"))]
        let pick: [[u8; 2]; 28] = from_fn(|n| match TAB.far[i].get(n.wrapping_sub(5)) {
            Some(&[bit, k]) if k != 0x80 => [bit, k + 16],
            _ => pick[n],
        });
        let n = len as usize - usize::from(!SIGNED && v != 0) * 2;
        for &[bit, k] in pick.iter().take(n / 2) {
            let (bit, s) = (bit != NIL, &mut st[usize::from(k)]);
            self.put(*s, bit);
            *s = nx[usize::from(bit)][usize::from(*s)];
        }
    }

    fn flush(&mut self) {
        let top = self.low >> 16;
        unsafe {
            if top >> self.n != 0 {
                ripple(self.p);
            }
            let v = (top << (64 - self.n)).to_be_bytes();
            self.p.cast::<[u8; 8]>().write_unaligned(v);
            self.p = self.p.add(self.n as usize / 8);
        }
        self.low &= 0xFFFF;
        self.n = 0;
    }

    #[inline]
    fn end(mut self) -> *mut u8 {
        self.low = (self.low + 0xFF) << 8;
        self.n += 8;
        self.flush();
        self.p
    }
}

unsafe fn ripple(mut p: *mut u8) {
    loop {
        unsafe {
            p = p.sub(1);
            *p = (*p).wrapping_add(1);
            if *p != 0 {
                break;
            }
        }
    }
}

// low byte of last sum is not out
#[derive(Clone, Copy)]
struct Mid {
    len: usize,
    rng: u16,
    low: u16,
    sum: u16,
}

struct Head {
    buf: [u8; 16],
    mid: Mid,
}

impl Head {
    fn new(s: usize, key: Option<bool>) -> Self {
        let mut buf = [0; 16];
        let mut rc = Rc::new(buf.as_mut_ptr());
        if let Some(k) = key {
            rc.put(128, k);
        }
        let mut st = [128; 32];
        for v in [s % AX, s / AX, 0, 0, 0, 1, 3, 0, 1] {
            rc.sym::<false>(&mut st, &NX, v as i32);
        }
        if rc.n != 0 {
            rc.flush();
        }
        let mid = Mid {
            len: unsafe { rc.p.offset_from_unsigned(buf.as_ptr()) },
            rng: rc.rng as u16,
            low: rc.low as u16 & 0xFF,
            sum: (rc.low >> 8) as u16 + BIAS,
        };
        Self { buf, mid }
    }
}

#[derive(Clone, Copy)]
struct Rect {
    off: usize,
    stride: usize,
    w: usize,
    h: usize,
    last: u64,
}

fn slice(m: &Pipeline, s: usize, at: [usize; 3], [ys, cs]: [usize; 2], b: usize) -> [Rect; 3] {
    let cut = |n: usize, i: usize| n * i / AX;
    let (x0, x1) = (cut(m.final_w, s % AX), cut(m.final_w, s % AX + 1));
    let (y0, y1) = (cut(m.final_h, s / AX), cut(m.final_h, s / AX + 1));
    from_fn(|p| {
        let (c, stride) = if p == 0 { (0, ys) } else { (1, cs) };
        let w = (x1 - x0).div_ceil(1 + c);
        let i = (w - 1) % PACK;
        let last = if b == 2 {
            i / 8 % (PACK / 16) * 16 + i / (PACK / 2) * 8 + i % 8
        } else {
            i
        };
        Rect {
            off: at[p] + (y0 >> c) * stride + (x0 >> c) * b,
            stride,
            w,
            h: (y1 - y0).div_ceil(1 + c),
            last: if WIDE { !(1 << last) } else { last as u64 },
        }
    })
}

struct Walk {
    c: *const u8,
    t: *const u8,
    tt: *const u8,
    left: usize,
}

impl Walk {
    const fn new(f: *const u8, r: &Rect) -> Self {
        static ZERO: [u16; ROW + PAD] = [0; ROW + PAD];
        let z = ZERO.as_ptr().cast();
        Self {
            c: unsafe { f.add(r.off) },
            t: z,
            tt: z,
            left: r.h,
        }
    }

    #[inline]
    fn row(&mut self, r: &Rect, f: RowFn, out: &mut Syms) {
        let out = out.0.as_mut_ptr();
        unsafe { f(self.c, self.t, self.tt, r.w, r.last, out, r.stride) };
        (self.tt, self.t) = (self.t, self.c);
        self.c = unsafe { self.c.add(r.stride) };
        self.left -= 1;
    }
}

struct Own {
    src: *const u8,
    file: Option<File>,
    // frames; offset << 24 | len
    tab: Vec<u64>,
    trk: Option<Tracker>,
    tasks: usize,
}

struct Chain {
    due: AtomicU32,
    done: AtomicUsize,
}

struct Job {
    pkg: AtomicPtr<WorkPkg>,
    left: AtomicUsize,
    at: AtomicU64,
    chains: [Chain; NS],
    groups: [AtomicUsize; 300usize.div_ceil(SEG)],
    st: *mut Mem,
    own: UnsafeCell<Own>,
}

unsafe impl Sync for Job {}

impl Job {
    fn new() -> Self {
        Self {
            pkg: AtomicPtr::new(null_mut()),
            left: AtomicUsize::new(0),
            at: AtomicU64::new(0),
            chains: from_fn(|_| Chain {
                due: AtomicU32::new(0),
                done: AtomicUsize::new(0),
            }),
            groups: from_fn(|_| AtomicUsize::new(0)),
            st: Vec::with_capacity(NS).leak().as_mut_ptr(),
            own: UnsafeCell::new(Own {
                src: null(),
                file: None,
                tab: Vec::new(),
                trk: None,
                tasks: 0,
            }),
        }
    }
}

trait Pass: Sync {
    const FRAMES: usize;
    const TASKS: usize;
    fn open(&self, j: &Job, o: &mut Own, p: &WorkPkg);
    fn feed(&self, j: &Job, g: usize);
    fn end(&self);
    fn work(&self, x: &Src);
    fn close(&self, j: &Job, o: &mut Own, p: &WorkPkg);
}

struct Src<'a> {
    chnks: &'a [Chunk],
    inf: &'a VidInf,
    path: &'a Path,
    strat: DecStrat,
    bufs: Bufs,
    jobs: Vec<Job>,
    raw: Option<Y4mMap>,
    // raw not fully mapped
    cold: bool,
    fs: usize,
    rows: [[RowFn; 2]; 2],
    sym: SymFn,
    rects: Vec<[Rect; 3]>,
    threads: usize,
}

impl Src<'_> {
    fn done<P: Pass>(&self, ps: &P, j: &Job) {
        let p = unsafe { &*j.pkg.load(Relaxed) };
        let o = j.own.get();
        let (n, trk) = unsafe { ((*o).tasks, (*o).trk.as_ref().unwrap_unchecked()) };
        trk.set((n + 1 - j.left.load(Relaxed)) * p.frame_cnt / n);
        if j.left.fetch_sub(1, AcqRel) == 1 {
            trk.set(p.frame_cnt);
            trk.finish();
            ps.close(j, unsafe { &mut *o }, p);
            self.bufs.give(j.pkg.swap(null_mut(), Release));
        }
    }
}

fn run<const S: bool, P: Pass>(
    x: &Src,
    skip: &BTreeSet<u16>,
    done: usize,
    cnt: &Arc<AtomicUsize>,
    frames: &Arc<AtomicUsize>,
    sz: &Arc<AtomicU64>,
    ps: &P,
) {
    let (track, disp) = ProgsTrack::new(
        x.chnks,
        x.inf,
        x.jobs.len(),
        done,
        Arc::clone(cnt),
        Arc::clone(frames),
        Arc::clone(sz),
    );
    let a = &SeqRing::new();
    let prog = &track;
    scope(|s| {
        s.spawn(move || {
            if S {
                scal::Dec(&x.bufs, None, x.chnks, x.inf, skip, &x.strat, x.path, a).run::<false>();
                return;
            }
            let send = |p: *mut WorkPkg| unsafe { spmc_send(a, p as u64) };
            if x.raw.is_some() {
                for c in x.chnks.iter().filter(|c| !skip.contains(&c.idx)) {
                    let p = x.bufs.take();
                    unsafe {
                        (*p).chnk = *c;
                        (*p).frame_cnt = c.end - c.start;
                    }
                    send(p);
                }
            } else {
                dec_chnks(x.chnks, x.path, x.inf, skip, &x.strat, &x.bufs.sink(&send));
            }
            unsafe { spmc_close(a) };
        });
        s.spawn(move || {
            loop {
                let m = unsafe { spmc_recv(a) };
                if m == 0 {
                    break;
                }
                let p = m as *mut WorkPkg;
                let free = |&(_, j): &(usize, &Job)| j.pkg.load(Acquire).is_null();
                let (i, j) = unsafe { x.jobs.iter().enumerate().find(free).unwrap_unchecked() };
                let (o, pk) = unsafe { (&mut *j.own.get(), &*p) };
                ps.open(j, o, pk);
                let raw = x.raw.as_ref();
                o.src = raw.map_or(pk.yuv.as_ptr(), |r| r.frame(pk.chnk.start));
                o.tasks = pk.frame_cnt.div_ceil(P::FRAMES) * P::TASKS;
                o.trk = Some(Tracker::new(prog, i, pk.chnk.idx, pk.frame_cnt, true, None));
                j.left.store(o.tasks, Relaxed);
                j.pkg.store(p, Release);
                for g in 0..o.tasks / P::TASKS {
                    if let Some(r) = raw
                        && x.cold
                    {
                        // shares lock with allocations; 1/frame
                        for f in (g * P::FRAMES..pk.frame_cnt).take(P::FRAMES) {
                            r.load(pk.chnk.start + f);
                        }
                    }
                    ps.feed(j, g);
                }
            }
            ps.end();
        });
        for _ in 0..x.threads {
            s.spawn(move || ps.work(x));
        }
    });
    drop(track);
    disp.join();
}

type Tabs = (Cnt, Big);

struct Count<'a> {
    // counts 1 of skip slices
    skip: usize,
    cnt: &'a AtomicUsize,
    frames: &'a AtomicUsize,
    ring: SeqRing,
    tabs: Vec<AtomicPtr<Tabs>>,
    seat: AtomicUsize,
    over: AtomicU32,
}

impl Count<'_> {
    fn merge(&self, i: usize) {
        let n = self.tabs.len();
        self.over.fetch_add(1, AcqRel);
        loop {
            let v = self.over.load(Acquire);
            if v as usize == n {
                break;
            }
            futex_wait(self.over.as_ptr(), v);
        }
        // wakes only 1
        futex_wake(self.over.as_ptr());
        let (from, to) = ((i << 14) / n, ((i + 1) << 14) / n);
        let tab = |t: usize| self.tabs[t].load(Relaxed);
        for h in 0..6 {
            unsafe {
                let sum = (&raw mut (*tab(0)).1.0[h]).cast::<[u64; 16]>().add(from);
                let sum = from_raw_parts_mut(sum, to - from).as_flattened_mut();
                // own table 1st; else all fault on same pages
                for t in (i..n).chain(0..i) {
                    let cnt = (&raw const (*tab(t)).0.0[h]).cast::<[u8; 16]>().add(from);
                    let cnt = from_raw_parts(cnt, to - from).as_flattened();
                    for (a, b) in sum.iter_mut().zip(cnt) {
                        *a += u64::from(*b);
                    }
                    if t != 0 {
                        let big = (&raw const (*tab(t)).1.0[h]).cast::<[u64; 16]>().add(from);
                        let big = from_raw_parts(big, to - from).as_flattened();
                        for (a, b) in sum.iter_mut().zip(big) {
                            *a += b;
                        }
                    }
                }
            }
        }
    }
}

const PTR: u32 = 48;

impl Pass for Count<'_> {
    const FRAMES: usize = 1;
    const TASKS: usize = AX;

    fn open(&self, _: &Job, _: &mut Own, _: &WorkPkg) {}

    fn feed(&self, j: &Job, g: usize) {
        for t in g * AX..(g + 1) * AX {
            let m = from_ref(j) as u64 | ((t as u64) << PTR);
            unsafe { spmc_send(&raw const self.ring, m) };
        }
    }

    fn end(&self) {
        unsafe { spmc_close(&raw const self.ring) };
    }

    fn work(&self, x: &Src) {
        let tabs = Box::into_raw(unsafe { Box::<Tabs>::new_zeroed().assume_init() });
        let seat = self.seat.fetch_add(1, Relaxed);
        self.tabs[seat].store(tabs, Relaxed);
        let mut syms = Syms([0; 2 * (ROW + PAD) + 32]);
        loop {
            let m = unsafe { spmc_recv(&raw const self.ring) };
            if m == 0 {
                cold_path();
                break;
            }
            let j = unsafe { &*((m & ((1 << PTR) - 1)) as *const Job) };
            let (t, y) = ((m >> PTR) as usize / AX, (m >> PTR) as usize % AX);
            let (p, f) = unsafe {
                let p = &*j.pkg.load(Relaxed);
                (p, (*j.own.get()).src.add(t * x.fs))
            };
            let from = (p.chnk.start + t) % self.skip;
            let row = x.rects.iter().enumerate().skip(y * AX).take(AX);
            for (_, r) in row.filter(|s| s.0 % self.skip == from) {
                for (pl, r) in r.iter().enumerate() {
                    let c = usize::from(pl != 0);
                    let mut walk = Walk::new(f, r);
                    while walk.left != 0 {
                        walk.row(r, x.rows[0][c], &mut syms);
                        unsafe {
                            let cnt = (*tabs).0.0[3 * c].as_mut_ptr();
                            let big = (*tabs).1.0[3 * c].as_mut_ptr();
                            xav_ffv1_count(cnt, syms.0.as_ptr(), r.w, big);
                        }
                    }
                }
            }
            x.done(self, j);
        }
        self.merge(seat);
    }

    fn close(&self, _: &Job, _: &mut Own, p: &WorkPkg) {
        self.cnt.fetch_add(1, Relaxed);
        self.frames.fetch_add(p.frame_cnt, Relaxed);
    }
}

// sparse odds pool; not across planes
fn init(w: &Big) -> Box<St> {
    let mut st: Box<St> = unsafe { Box::new_uninit().assume_init() };
    let (mut from, mut zero, mut one) = ([0; 32], [0.0; 32], [0.0; 32]);
    for j in 0..CTX {
        let (c, i) = if j < W[0].1 { (0, j) } else { (3, j - W[0].1) };
        let n: [f64; 32] = from_fn(|k| {
            let at = |h: usize| w.0[c + h][i][usize::from(SLOT[h][k])];
            (at(0) + at(1) + at(2)) as f64
        });
        let mut up = [0.0; 11];
        for e in (0..10).rev() {
            up[e] = up[e + 1] + n[1 + 2 * e] + n[2 + 2 * e];
        }
        for k in 0..32 {
            let [z, o] = match k {
                0 => [up[0], n[0] - up[0]],
                1..=10 => [up[k - 1] - up[k], up[k]],
                11..=20 => [n[2 * k - 21], n[2 * k - 20]],
                22..=30 => [up[k - 21] - n[k - 1], n[k - 1]],
                _ => [0.0; 2],
            };
            zero[k] += z;
            one[k] += o;
        }
        let last = j == W[0].1 - 1 || j == CTX - 1;
        let p: [u8; 32] = from_fn(|k| {
            let n = zero[k] + one[k];
            (one[k] * 256.0 / n + 0.5) as u8
        });
        for k in 0..32 {
            let n = zero[k] + one[k];
            if n > 200.0 || last {
                let p = if n == 0.0 { 128 } else { p[k].max(1) };
                for s in &mut st[from[k]..=j] {
                    s[k] = START[usize::from(p)];
                }
                (from[k], zero[k], one[k]) = (j + 1, 0.0, 0.0);
            }
        }
    }
    st
}

fn config(st: &St, bits: u32) -> Vec<u8> {
    let nx = &both(&DEF);
    let mut v = Vec::with_capacity(size_of::<St>() * 2);
    let mut rc = Rc::new(v.as_mut_ptr());
    let s = &mut [128; 32];
    macro_rules! u {
        ($($v:expr),*) => { $(rc.sym::<false>(s, nx, $v);)* };
    }
    macro_rules! b {
        ($v:expr) => {{
            rc.put(s[0], $v);
            s[0] = nx[usize::from($v)][usize::from(s[0])];
        }};
    }
    // v3.4
    u!(3, 4, 2);
    for i in 1..256 {
        let d = i32::from(ONE[i]) - i32::from(DEF[i]);
        rc.sym::<true>(s, nx, d);
    }
    u!(0, bits as i32);
    b!(true);
    u!(1, 1);
    b!(false);
    u!(AX as i32 - 1, AX as i32 - 1, 2);
    for q in TABS.iter().flatten() {
        let mut s = [128; 32];
        let mut last = -1;
        for &t in q.iter().chain(&[127]) {
            rc.sym::<false>(&mut s, nx, i32::from(t - last - 1));
            last = t;
        }
    }
    // prediction restarts/set as ffmpeg
    let mut sk = [[128; 32]; 32];
    for set in [&st[..W[0].1], &st[W[0].1..]] {
        b!(true);
        let mut prev = [128; 32];
        for c in set {
            for k in 0..32 {
                let d = c[k].wrapping_sub(prev[k]).cast_signed();
                rc.sym::<true>(&mut sk[k], nx, i32::from(d));
            }
            prev = *c;
        }
    }
    // no crc
    u!(0, 0);
    let end = rc.end();
    unsafe { v.set_len(end.offset_from_unsigned(v.as_ptr())) };
    let mut crc = 0u32;
    for &x in &v {
        crc ^= u32::from(x) << 24;
        for _ in 0..8 {
            crc = (crc << 1) ^ (0x04C1_1DB7 & (crc.cast_signed() >> 31).cast_unsigned());
        }
    }
    v.extend_from_slice(&crc.to_be_bytes());
    v
}

struct Ready {
    slot: Vec<AtomicUsize>,
    head: AtomicUsize,
    tail: AtomicUsize,
    seq: AtomicU32,
    idle: AtomicU32,
    // 1 more until last is known
    jobs: AtomicUsize,
    live: AtomicUsize,
}

impl Ready {
    fn new(jobs: usize) -> Self {
        let n = (jobs * NS).next_power_of_two();
        Self {
            slot: repeat_with(|| AtomicUsize::new(0)).take(n).collect(),
            head: AtomicUsize::new(0),
            tail: AtomicUsize::new(0),
            seq: AtomicU32::new(0),
            idle: AtomicU32::new(0),
            jobs: AtomicUsize::new(1),
            live: AtomicUsize::new(0),
        }
    }

    fn slot(&self, i: usize) -> &AtomicUsize {
        unsafe { self.slot.get_unchecked(i & (self.slot.len() - 1)) }
    }

    fn wake(&self) {
        self.seq.fetch_add(1, SeqCst);
        if self.idle.load(SeqCst) != 0 {
            cold_path();
            futex_wake(self.seq.as_ptr());
        }
    }

    fn push(&self, j: &Job, s: usize) {
        let q = self.slot(self.tail.fetch_add(1, AcqRel));
        // taker of last round can be late
        while q.load(Acquire) != 0 {
            spin_loop();
        }
        q.store(from_ref(j) as usize | (s << PTR), Release);
        self.wake();
    }

    fn pop(&self) -> Option<(*const Job, usize)> {
        let mut h = self.head.load(Relaxed);
        loop {
            if h == self.tail.load(Acquire) {
                return None;
            }
            match self.head.compare_exchange_weak(h, h + 1, AcqRel, Relaxed) {
                Ok(_) => break,
                Err(n) => h = n,
            }
        }
        let q = self.slot(h);
        loop {
            let v = q.swap(0, AcqRel);
            if v != 0 {
                return Some(((v & ((1 << PTR) - 1)) as *const Job, v >> PTR));
            }
            spin_loop();
        }
    }

    fn wait(&self) -> Option<(*const Job, usize)> {
        self.idle.fetch_add(1, SeqCst);
        let r = loop {
            let seq = self.seq.load(SeqCst);
            let r = self.pop();
            if r.is_some() || self.jobs.load(Acquire) == 0 {
                break r;
            }
            futex_wait(self.seq.as_ptr(), seq);
        };
        self.idle.fetch_sub(1, Relaxed);
        // wakes only 1
        if r.is_none() {
            self.wake();
        }
        r
    }

    fn close(&self) {
        if self.jobs.fetch_sub(1, AcqRel) == 1 {
            self.wake();
        }
    }
}

struct Code<'a> {
    cap: usize,
    init: &'a Mem,
    heads: Vec<Head>,
    stats: &'a WorkerStats,
    dir: &'a Path,
    ready: Ready,
}

struct Lane {
    job: *const Job,
    s: usize,
    from: usize,
    n: usize,
    src: *const u8,
    st: *mut [u8; 16],
    // luma of all frames 1st; states stay in l2
    f: usize,
    pl: usize,
    walk: Walk,
    over: bool,
    syms: [Box<Syms>; 2],
    bins: Box<Queue>,
    at: usize,
    end: usize,
    sums: Vec<u16>,
    mid: [Mid; SEG],
    lum: Vec<u8>,
    used: usize,
    out: Vec<u8>,
    lens: [usize; SEG],
}

// read before 1st sum
const SPARE: usize = 65;

impl Lane {
    fn new(cap: usize) -> Self {
        let bins = unsafe { Box::new_zeroed().assume_init() };
        Self {
            job: null(),
            s: 0,
            from: 0,
            n: 0,
            src: null(),
            st: null_mut(),
            f: 0,
            pl: 0,
            walk: Walk {
                c: null(),
                t: null(),
                tt: null(),
                left: 0,
            },
            over: false,
            syms: from_fn(|_| Box::new(Syms([0; 2 * (ROW + PAD) + 32]))),
            bins,
            at: 0,
            end: 0,
            sums: Vec::with_capacity(cap + 2 * SPARE),
            mid: [Mid {
                len: 0,
                rng: 0,
                low: 0,
                sum: 0,
            }; SEG],
            lum: Vec::new(),
            used: 0,
            out: Vec::new(),
            lens: [0; SEG],
        }
    }

    const fn sums(&mut self) -> *mut u16 {
        unsafe { self.sums.as_mut_ptr().add(SPARE) }
    }

    fn part(&mut self, i: usize, e: &mut Eng, x: &Src, c: &Code) {
        let r = unsafe { x.rects.get_unchecked(self.s) };
        let m = if self.pl == 0 {
            c.head(self).mid
        } else {
            self.mid[self.f]
        };
        (e.rng[i], e.low[i], e.sum[i]) = (m.rng, m.low, self.sums());
        unsafe { e.sum[i].sub(1).write(m.sum) };
        self.walk = Walk::new(unsafe { self.src.add(self.f * x.fs) }, &r[self.pl]);
        (self.at, self.end, self.over) = (0, 0, false);
        self.look(x);
        self.syms.swap(0, 1);
    }

    fn look(&mut self, x: &Src) -> bool {
        let r = unsafe { x.rects.get_unchecked(self.s) };
        if self.walk.left == 0 {
            if self.pl != 1 {
                return false;
            }
            self.pl = 2;
            self.walk = Walk::new(unsafe { self.src.add(self.f * x.fs) }, &r[2]);
        }
        let c = usize::from(self.pl != 0);
        self.walk.row(&r[self.pl], x.rows[1][c], &mut self.syms[1]);
        true
    }

    fn more(&mut self, x: &Src) {
        let c = usize::from(self.pl != 0);
        let w = unsafe { x.rects.get_unchecked(self.s)[c].w };
        let more = self.look(x);
        let q = self.bins.0.as_mut_ptr();
        unsafe {
            let k = self.end - self.at;
            copy_nonoverlapping(q.add(self.at).cast::<[u16; BLOCK]>(), q.cast(), 1);
            let st = self.st.add(c * W[0].1);
            let next = self.syms[usize::from(more)].0.as_ptr();
            let mut end = (x.sym)(st, self.syms[0].0.as_ptr(), w, q.add(k), next);
            if !more {
                if self.pl == 2 {
                    // state 129, bit 0
                    end.write(129 << 8);
                    end = end.add(1);
                }
                // 1 at least does last shift
                end.cast::<[u16; BLOCK]>().write_unaligned([0; BLOCK]);
                end = end.add(BLOCK - (end.offset_from_unsigned(q) & (BLOCK - 1)));
                self.over = true;
            }
            (self.at, self.end) = (0, end.offset_from_unsigned(q));
        }
        self.syms.swap(0, 1);
    }

    fn turn(&mut self, i: usize, e: &Eng, c: &Code) -> bool {
        let sums = self.sums();
        let n = unsafe { e.sum[i].offset_from_unsigned(sums) };
        if self.pl == 0 {
            let &Head { buf, mid } = c.head(self);
            self.lum.reserve(c.cap);
            unsafe {
                let b = self.lum.as_mut_ptr().add(self.lum.len());
                b.cast::<[u8; 16]>().write_unaligned(buf);
                if n != 0 && xav_ffv1_bytes(sums, n, b.add(mid.len)) != 0 {
                    ripple(b.add(mid.len));
                }
                self.mid[self.f] = Mid {
                    len: mid.len + n,
                    rng: e.rng[i],
                    low: e.low[i],
                    sum: *sums.add(n).sub(1),
                };
                self.lum.set_len(self.lum.len() + mid.len + n);
            }
        } else {
            let k = self.mid[self.f].len;
            let len = k + n + 1;
            self.out.reserve(c.cap);
            unsafe {
                let b = self.out.as_mut_ptr().add(self.out.len());
                copy_nonoverlapping(self.lum.as_ptr().add(self.used), b, k);
                sums.add(n).write(e.low[i] + 0xFF + BIAS);
                if xav_ffv1_bytes(sums, n + 1, b.add(k)) != 0 {
                    ripple(b.add(k));
                }
                let size = ((len as u32) << 8).to_be_bytes();
                b.add(len).cast::<[u8; 4]>().write_unaligned(size);
                self.out.set_len(self.out.len() + len + 3);
            }
            self.used += k;
            self.lens[self.f] = len + 3;
        }
        self.f += 1;
        if self.f < self.n {
            self.pl = self.pl.min(1);
            return false;
        }
        self.f = 0;
        self.pl += 1;
        self.pl == 3
    }
}

impl Code<'_> {
    fn head(&self, l: &Lane) -> &Head {
        let s = if l.s == 0 && l.from + l.f != 0 {
            NS
        } else {
            l.s
        };
        unsafe { self.heads.get_unchecked(s) }
    }

    fn start(&self, l: &mut Lane, (job, s): (*const Job, usize), x: &Src) {
        let j = unsafe { &*job };
        let g = j.chains[s].done.load(Relaxed);
        let from = g * SEG;
        unsafe {
            let st = j.st.add(s);
            if g == 0 {
                copy_nonoverlapping(self.init, st, 1);
            }
            l.st = st.cast();
            l.src = (*j.own.get()).src.add(from * x.fs);
            l.n = SEG.min((*j.pkg.load(Relaxed)).frame_cnt - from);
        }
        (l.job, l.s, l.from) = (job, s, from);
        (l.f, l.pl, l.used) = (0, 0, 0);
        l.lum.clear();
        l.out.clear();
    }

    // chain free before write
    fn finish(&self, l: &mut Lane, x: &Src) {
        let j = unsafe { &*l.job };
        let ch = &j.chains[l.s];
        ch.done.store(l.from / SEG + 1, Relaxed);
        let o = j.own.get();
        if ch.due.fetch_sub(1, AcqRel) > 1 {
            self.ready.push(j, l.s);
        } else if (l.from / SEG + 1) * NS == unsafe { (*o).tasks } {
            self.ready.live.fetch_sub(1, Relaxed);
        }
        let mut at = j.at.fetch_add(l.out.len() as u64, Relaxed);
        unsafe {
            let file = (*o).file.as_ref().unwrap_unchecked();
            write_at(file, &l.out, at).unwrap_or_else(|e| fatal(e));
            let mut e = (*o).tab.as_mut_ptr().add(1 + l.from * NS + l.s);
            for &n in l.lens.get_unchecked(..l.n) {
                e.write((at << 24) | n as u64);
                at += n as u64;
                e = e.add(NS);
            }
        }
        l.job = null();
        if let Some(ref r) = x.raw
            && j.groups[l.from / SEG].fetch_add(1, AcqRel) == NS - 1
        {
            let start = unsafe { (*j.pkg.load(Relaxed)).chnk.start };
            r.unload(start + l.from, l.n);
        }
        x.done(self, j);
    }
}

impl Pass for Code<'_> {
    const FRAMES: usize = SEG;
    const TASKS: usize = NS;

    fn open(&self, j: &Job, o: &mut Own, p: &WorkPkg) {
        let f = File::create(self.dir.join(format!("{}.fv1", p.chnk.idx)));
        o.file = Some(f.unwrap_or_else(|e| fatal(e)));
        let n = 1 + p.frame_cnt * NS;
        o.tab.clear();
        #[expect(clippy::uninit_vec, reason = "tasks fill every entry")]
        unsafe {
            o.tab.reserve(n);
            o.tab.set_len(n);
            *o.tab.get_unchecked_mut(0) = p.frame_cnt as u64;
        }
        j.at.store((n * size_of::<u64>()) as u64, Relaxed);
        for c in &j.chains {
            c.done.store(0, Relaxed);
        }
        for g in &j.groups {
            g.store(0, Relaxed);
        }
        self.ready.jobs.fetch_add(1, Relaxed);
        self.ready.live.fetch_add(NS, Relaxed);
    }

    fn feed(&self, j: &Job, _: usize) {
        for (s, c) in j.chains.iter().enumerate() {
            if c.due.fetch_add(1, AcqRel) == 0 {
                self.ready.push(j, s);
            }
        }
    }

    fn end(&self) {
        self.ready.close();
    }

    fn work(&self, x: &Src) {
        static IDLE: [u16; BINS] = [0; BINS];
        // freeing makes threads take turns
        let mut lanes: ManuallyDrop<[Lane; LANES]> =
            ManuallyDrop::new(from_fn(|_| Lane::new(self.cap)));
        let mut e: Eng = unsafe { zeroed() };
        for (i, l) in lanes.iter_mut().enumerate() {
            (e.rng[i], e.src[i], e.sum[i]) = (0xFF00, IDLE.as_ptr(), l.sums());
        }
        let mut live = 0;
        loop {
            let share = self.ready.live.load(Relaxed).div_ceil(x.threads);
            if live < share.min(LANES) || live == 0 {
                let c = self
                    .ready
                    .pop()
                    .or_else(|| if live == 0 { self.ready.wait() } else { None });
                if let Some(c) = c {
                    let free = lanes.iter_mut().enumerate().find(|l| l.1.job.is_null());
                    let (i, l) = unsafe { free.unwrap_unchecked() };
                    self.start(l, c, x);
                    l.part(i, &mut e, x, self);
                    live += 1;
                } else if live == 0 {
                    break;
                }
            }
            let mut n = BINS;
            for (l, src) in lanes.iter_mut().zip(&mut e.src) {
                if l.job.is_null() {
                    continue;
                }
                while l.end - l.at < BLOCK && !l.over {
                    l.more(x);
                }
                *src = unsafe { l.bins.0.as_ptr().add(l.at) };
                n = n.min(l.end - l.at);
            }
            unsafe { xav_ffv1_code(&raw mut e, n / BLOCK) };
            for (i, l) in lanes.iter_mut().enumerate() {
                if l.job.is_null() {
                    continue;
                }
                l.at += n & !(BLOCK - 1);
                if !l.over || l.at != l.end {
                    continue;
                }
                if !l.turn(i, &e, self) {
                    l.part(i, &mut e, x, self);
                    continue;
                }
                self.finish(l, x);
                (e.rng[i], e.low[i]) = (0xFF00, 0);
                (e.src[i], e.sum[i]) = (IDLE.as_ptr(), l.sums());
                live -= 1;
            }
        }
    }

    fn close(&self, j: &Job, o: &mut Own, p: &WorkPkg) {
        let tab = unsafe { from_raw_parts(o.tab.as_ptr().cast(), size_of_val(&*o.tab)) };
        let file = unsafe { o.file.take().unwrap_unchecked() };
        write_at(&file, tab, 0).unwrap_or_else(|e| fatal(e));
        self.stats.add_completion(ChunkComp {
            idx: p.chnk.idx,
            frames: p.frame_cnt,
            sz: j.at.load(Relaxed) - tab.len() as u64,
        });
        self.ready.close();
    }
}

// resume reuses
const CFG: &str = "cfg";
const PRIVATE: &str = "private";

pub fn codec_private(chnk: &Path) -> Vec<u8> {
    read(chnk.with_file_name(PRIVATE)).unwrap_or_else(|e| fatal(e))
}

pub fn enc<const S: bool>(
    chnks: &[Chunk],
    inf: &VidInf,
    args: &Args,
    path: &Path,
    work_dir: &Path,
) {
    let strat = unsafe { args.dec_strat.unwrap_unchecked() }.to_raw();
    let pipe = Pipeline::new(inf, &strat);
    let raw = if S || inf.raw == 0 {
        None
    } else {
        Y4mMap::open(path, inf.raw)
    };
    // vectors read past end
    let cap = if raw.is_some() {
        0
    } else {
        max_chnk_bytes(chnks, &pipe) + 2 * PAD
    };
    let b = 1 + usize::from(inf.is_10b);
    let (fs, at, strides) = raw.as_ref().map_or_else(
        || {
            let m = &pipe.met;
            let at = [0, m.y_sz, m.cr_off];
            (pipe.frame_sz, at, [m.y_stride, m.c_stride])
        },
        |r| {
            let c = pipe.in_file(inf);
            let at = [c.y_start, c.u_start, c.v_start];
            (r.step, at, [c.y_stride, c.uv_stride])
        },
    );
    // 1/core; smt shares caches
    let threads =
        available_parallelism().div_ceil(__cpuid_count(0xB, 0).ebx.max(1) as u16 as usize);
    let mut x = Src {
        chnks,
        inf,
        path,
        strat,
        bufs: Bufs::new(args.chnk_buff, cap),
        jobs: repeat_with(Job::new).take(args.chnk_buff).collect(),
        raw,
        cold: true,
        fs,
        rows: [FLAG, LIST].map(|r| r[usize::from(inf.is_10b)]),
        sym: if inf.is_10b {
            xav_ffv1_sym10
        } else {
            xav_ffv1_sym8
        },
        rects: (0..NS).map(|s| slice(&pipe, s, at, strides, b)).collect(),
        threads,
    };
    let dir = work_dir.join("encode");
    let res = load_resume_data(work_dir);
    let cfg = dir.join(CFG);
    let done = build_skip_set(&res);
    let bits = 6 + 2 * b as u32;
    let (st, tabs) = if done.cnt == 0 {
        let (cnt, frames) = (Arc::default(), Arc::default());
        let tot: usize = chnks.iter().map(|c| c.end - c.start).sum();
        let ps = Count {
            skip: (tot * (pipe.final_w * pipe.final_h * 3 / 2) / COUNTED).clamp(1, 16),
            cnt: &cnt,
            frames: &frames,
            ring: SeqRing::new(),
            tabs: repeat_with(AtomicPtr::default).take(threads).collect(),
            seat: AtomicUsize::new(0),
            over: AtomicU32::new(0),
        };
        let none = &BTreeSet::new();
        run::<S, _>(&x, none, 0, &cnt, &frames, &Arc::default(), &ps);
        x.cold = mapped() < tot * fs;
        let st = init(unsafe { &(*ps.tabs[0].load(Relaxed)).1 });
        write(&cfg, st.as_flattened()).unwrap_or_else(|e| fatal(e));
        if S {
            scal::rearm();
        }
        print!("\x1b[H\x1b[2J");
        _ = stdout().flush();
        (st, ps.tabs)
    } else {
        let v = read(&cfg).unwrap_or_else(|e| fatal(e));
        let mut st = Box::new_uninit();
        unsafe {
            copy_nonoverlapping(v.as_ptr().cast(), st.as_mut_ptr(), 1);
            (st.assume_init(), Vec::new())
        }
    };
    let mut mem: Box<Mem> = unsafe { Box::new_zeroed().assume_init() };
    for (c, st) in st.iter().enumerate() {
        for (k, &s) in st.iter().enumerate().filter(|k| k.0 != 21 && k.0 != 31) {
            let b = byte_of(k);
            mem.0[b / 16][c][b % 16] = s;
        }
    }
    let private = dir.join(PRIVATE);
    let private = spawn(move || {
        write(private, config(&st, bits)).unwrap_or_else(|e| fatal(e));
        for t in tabs {
            drop(unsafe { Box::from_raw(t.into_inner()) });
        }
    });
    let stats = WorkerStats::new(done.cnt, done.frames, done.sz, res);
    let area = |r: &[Rect; 3]| r.iter().map(|r| r.w * r.h).sum::<usize>();
    let ps = Code {
        cap: x.rects.iter().map(area).max().unwrap_or(0) * (2 * bits as usize + 5) + 64,
        init: &mem,
        heads: (0..=NS)
            .map(|s| Head::new(s % NS, s.is_multiple_of(NS).then_some(s == 0)))
            .collect(),
        stats: &stats,
        dir: &dir,
        ready: Ready::new(x.jobs.len()),
    };
    let (cnt, frames) = (&stats.completed, &stats.completed_frames);
    run::<S, _>(&x, &done.skip, done.frames, cnt, frames, &stats.tot_sz, &ps);
    private.join();
}
