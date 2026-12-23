#[cfg(any(feature = "x264", feature = "x265"))]
use alloc::boxed::Box;
use alloc::ffi::CString;
#[cfg(any(feature = "vvenc", feature = "x264", feature = "x265"))]
use alloc::vec::Vec;
#[cfg(target_os = "linux")]
use alloc::{borrow::ToOwned as _, string::String};
use core::mem::size_of;
#[cfg(any(feature = "vvenc", feature = "x264", feature = "x265"))]
use core::{fmt::Arguments, ptr::copy_nonoverlapping};

#[cfg(all(feature = "dsv2", feature = "vship"))]
use crate::dsv2::DSV2_CRF_MAX;
#[cfg(all(target_os = "linux", not(test)))]
use crate::fmath::FloatExt as _;
#[cfg(any(feature = "vvenc", feature = "x264", feature = "x265"))]
use crate::io::Write as _;
#[cfg(any(feature = "x264", feature = "x265"))]
use crate::source::gcd;
#[cfg(any(feature = "vship", test))]
use crate::svt::{MAX_QP_VALUE, SVT_AV1_RC_MODE_CQP_OR_CRF};
#[cfg(feature = "svtav2")]
use crate::svt2::{SvtAv2EncConfiguration, svt_av2_enc_parse_parameter};
#[cfg(not(all(
    feature = "svtav2",
    feature = "avm",
    feature = "vvenc",
    feature = "x264",
    feature = "x265",
    feature = "dsv2"
)))]
use crate::util::assume_unreachable;
#[cfg(all(feature = "vvenc", feature = "vship"))]
use crate::vvenc::VVENC_MAX_QP;
use crate::{
    Encoder::{Avm, Dsv2, Ffv1, SvtAv1, SvtAv2, Vvenc, X264, X265},
    source::{Mastering, VidInf},
    svt::{
        ChromaPoints, ContentLightLevel, EbSvtAv1EncConfiguration, MasteringDisplayInfo,
        svt_av1_enc_parse_parameter,
    },
};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Encoder {
    #[default]
    SvtAv1,
    SvtAv2,
    Avm,
    Vvenc,
    X265,
    X264,
    Dsv2,
    Ffv1,
}

impl Encoder {
    pub fn from_str(s: &str) -> Option<Self> {
        match s.to_lowercase().as_str() {
            "svt-av1" => Some(SvtAv1),
            #[cfg(feature = "svtav2")]
            "svt-av2" => Some(SvtAv2),
            #[cfg(feature = "avm")]
            "avm" => Some(Avm),
            #[cfg(feature = "vvenc")]
            "vvenc" => Some(Vvenc),
            #[cfg(feature = "x265")]
            "x265" => Some(X265),
            #[cfg(feature = "x264")]
            "x264" => Some(X264),
            #[cfg(feature = "dsv2")]
            "dsv2" => Some(Dsv2),
            #[cfg(feature = "ffv1")]
            "ffv1" => Some(Ffv1),
            _ => None,
        }
    }

    pub const fn extension(self) -> &'static str {
        match self {
            SvtAv1 | SvtAv2 | Avm => "obu",
            Vvenc => "266",
            X265 => "265",
            X264 => "264",
            Dsv2 => "dsv",
            Ffv1 => "fv1",
        }
    }

    pub const fn codec_id(self) -> &'static [u8] {
        match self {
            SvtAv1 => b"V_AV1",
            SvtAv2 | Avm => b"V_AV2",
            Vvenc => b"V_MPEGI/ISO/VVC",
            X265 => b"V_MPEGH/ISO/HEVC",
            X264 => b"V_MPEG4/ISO/AVC",
            Dsv2 => b"V_DSV2",
            Ffv1 => b"V_FFV1",
        }
    }

    pub const fn codec_name(self) -> &'static [u8] {
        match self {
            SvtAv1 => b"Alliance for Open Media AV1 Video codec",
            SvtAv2 | Avm => b"Alliance for Open Media AV2 Video codec",
            Vvenc => b"VVC/H.266",
            X265 => b"HEVC/H.265",
            X264 => b"AVC/H.264",
            Dsv2 => b"Digital Subband Video 2",
            Ffv1 => b"FFV1",
        }
    }

    pub fn version(self) -> String {
        match self {
            SvtAv1 => concat!("SVT-AV1 v", env!("XAV_V_SVT")).to_owned(),
            #[cfg(feature = "svtav2")]
            SvtAv2 => concat!("SVT-AV2 v", env!("XAV_V_SVT2")).to_owned(),
            #[cfg(not(feature = "svtav2"))]
            SvtAv2 => assume_unreachable(),
            #[cfg(feature = "avm")]
            Avm => concat!("AVM v", env!("XAV_V_AVM")).to_owned(),
            #[cfg(not(feature = "avm"))]
            Avm => assume_unreachable(),
            #[cfg(feature = "vvenc")]
            Vvenc => concat!("VVenC v", env!("XAV_V_VVENC")).to_owned(),
            #[cfg(not(feature = "vvenc"))]
            Vvenc => assume_unreachable(),
            #[cfg(feature = "x265")]
            X265 => concat!("x265 v", env!("XAV_V_X265")).to_owned(),
            #[cfg(not(feature = "x265"))]
            X265 => assume_unreachable(),
            #[cfg(feature = "x264")]
            X264 => concat!("x264 v", env!("XAV_V_X264")).to_owned(),
            #[cfg(not(feature = "x264"))]
            X264 => assume_unreachable(),
            #[cfg(feature = "dsv2")]
            Dsv2 => concat!("DSV2 v", env!("XAV_V_DSV2")).to_owned(),
            #[cfg(not(feature = "dsv2"))]
            Dsv2 => assume_unreachable(),
            Ffv1 => concat!("xav v", env!("XAV_V_XAV"), " FFV1 v3.4").to_owned(),
        }
    }

    // tq crf grid step; default -f & highest -f in 1 test when args are parsed
    // av2 crf is qindex (av1 crf x4 ~ qindex)
    #[cfg(feature = "vship")]
    #[cfg_attr(
        not(any(
            feature = "avm",
            feature = "svtav2",
            feature = "vvenc",
            feature = "dsv2"
        )),
        expect(clippy::unused_self, reason = "svt-av1 & x26* share one grid")
    )]
    pub const fn tq_grid(self) -> (f32, [f32; 2], f32) {
        #[cfg(any(feature = "avm", feature = "svtav2"))]
        if matches!(self, SvtAv2 | Avm) {
            return (1.0, [32.0, 192.0], 255.0);
        }
        #[cfg(feature = "vvenc")]
        if matches!(self, Vvenc) {
            return (1.0, [8.0, 48.0], VVENC_MAX_QP as f32);
        }
        #[cfg(feature = "dsv2")]
        if matches!(self, Dsv2) {
            return (0.25, [8.0, 48.0], DSV2_CRF_MAX);
        }
        (0.25, [8.0, 48.0], f32::INFINITY)
    }

    // rest read raw
    pub const fn lib_params(self) -> bool {
        matches!(self, Vvenc | X264 | X265)
    }
}

#[cfg(any(feature = "vvenc", feature = "x264", feature = "x265"))]
pub struct ParamBufs {
    buf: Vec<u64>,
    #[cfg(all(feature = "vvenc", feature = "vship"))]
    qlo: u32,
}

#[cfg(any(feature = "vvenc", feature = "x264", feature = "x265"))]
impl ParamBufs {
    pub const fn new() -> Self {
        Self {
            buf: Vec::new(),
            #[cfg(all(feature = "vvenc", feature = "vship"))]
            qlo: 0,
        }
    }

    #[cfg(all(feature = "vvenc", feature = "vship"))]
    #[cold]
    #[inline(never)]
    pub const fn set_qlo(&mut self, q: u32) {
        self.qlo = q;
    }

    #[cfg(all(feature = "vvenc", feature = "vship"))]
    #[inline(always)]
    pub const fn qlo(&self) -> u32 {
        self.qlo
    }

    #[cold]
    #[inline(never)]
    pub fn fill<'a, I: Iterator<Item = &'a [u64]>>(
        &mut self,
        cnt: usize,
        len: usize,
        tmpls: I,
    ) -> usize {
        self.buf.reserve_exact(len * cnt);
        let mut d = self.buf.as_mut_ptr();
        for t in tmpls {
            unsafe {
                copy_nonoverlapping(t.as_ptr(), d, len);
                d = d.add(len);
            }
        }
        len * size_of::<u64>()
    }

    #[inline(always)]
    pub const fn get(&self, off: usize) -> *mut u8 {
        unsafe { self.buf.as_ptr().cast::<u8>().add(off).cast_mut() }
    }
}

pub const SVT_CONF_SIZE: usize = size_of::<EbSvtAv1EncConfiguration>();

const _: [(); 0] = [(); SVT_CONF_SIZE % size_of::<u64>()];

// x26x/vvenc index own, rest read bytes
#[derive(Clone, Copy)]
#[repr(C)]
pub union Tmpl {
    pub ptr: *const u8,
    pub off: usize,
}

pub struct EncConfig {
    pub tmpl: Tmpl,
    #[cfg(feature = "vship")]
    pub crf: Option<f32>,
    pub chnk_idx: u16,
    #[cfg(feature = "avm")]
    pub width: u32,
    #[cfg(feature = "avm")]
    pub height: u32,
    pub frames: usize,
}

// NUL-sep argv arena + token cnt; nothing scans back
#[cfg(any(feature = "vvenc", feature = "x264", feature = "x265"))]
pub struct Argv {
    pub buf: Vec<u8>,
    pub n: usize,
}

#[cfg(feature = "vvenc")]
impl Argv {
    pub const EMPTY: Self = Self {
        buf: Vec::new(),
        n: 0,
    };
}

#[cfg(any(feature = "vvenc", feature = "x264", feature = "x265"))]
fn push_arg(a: &mut Argv, s: &str) {
    a.buf.extend_from_slice(s.as_bytes());
    a.buf.push(0);
    a.n += 1;
}

#[cfg(any(feature = "vvenc", feature = "x264", feature = "x265"))]
fn push_fmt(a: &mut Argv, args: Arguments) {
    _ = a.buf.write_fmt(args);
    a.buf.push(0);
    a.n += 1;
}

#[cfg(feature = "vvenc")]
#[rustfmt::skip]
const VVENC_BASE: &[&str] = &[
    "--InputBitDepth", "10",
    "--InputChromaFormat", "420",
    "--InternalBitDepth", "10",
    "--OutputBitDepth", "10",
    "--MaxBitDepthConstraint", "10",
    "--Profile", "main_10",
    "--Tier", "main",
    "--IntraPeriod", "-1",
    "--RefreshSec", "0",
    "--DecodingRefreshType", "idr",
    "--POC0IDR", "1",
    "--STA", "0",
    "--NumPasses", "1",
    "--Passes", "1",
    "--Threads", "0",
    "--SaoEncodingRate", "0",
    "--Verbosity", "silent",
];

#[cfg(any(feature = "vvenc", feature = "x264", feature = "x265"))]
const fn base_len(list: &[&str]) -> usize {
    let mut n = 0;
    let mut i = 0;
    while i < list.len() {
        n += list[i].len() + 1;
        i += 1;
    }
    n
}

#[cfg(feature = "vvenc")]
const VVENC_BASE_LEN: usize = base_len(VVENC_BASE);

// everything but the zone shared; built once for all
#[cfg(feature = "vvenc")]
#[cold]
#[inline(never)]
pub fn vvenc_args(inf: &VidInf, params: &str, w: u32, h: u32) -> Argv {
    let mut a = Argv {
        buf: Vec::with_capacity(VVENC_BASE_LEN + params.len() + 1),
        n: 0,
    };

    for &s in VVENC_BASE {
        push_arg(&mut a, s);
    }

    push_arg(&mut a, "--SourceWidth");
    push_fmt(&mut a, format_args!("{w}"));
    push_arg(&mut a, "--SourceHeight");
    push_fmt(&mut a, format_args!("{h}"));
    push_arg(&mut a, "--fps");
    push_fmt(&mut a, format_args!("{}/{}", inf.fps_num, inf.fps_den));

    colorize_vvenc(&mut a, inf);

    for t in params.split_whitespace() {
        push_arg(&mut a, t);
    }
    a
}

#[cfg(feature = "vvenc")]
#[cold]
#[inline(never)]
pub fn vvenc_zone_args(zone: &str) -> Argv {
    let mut a = Argv {
        buf: Vec::with_capacity(zone.len() + 1),
        n: 0,
    };
    for t in zone.split_whitespace() {
        push_arg(&mut a, t);
    }
    a
}

#[cfg(feature = "vvenc")]
#[cold]
#[inline(never)]
fn colorize_vvenc(a: &mut Argv, inf: &VidInf) {
    let tc = inf.transfer_characteristics;
    let cp = inf.color_primaries;

    let is_hlg = tc == 18;
    let is_pq = tc == 16;
    let is_bt2020 = cp == 9;
    let is_bt470bg = cp == 5;

    if is_pq || is_hlg {
        let mode = match (is_pq, is_bt2020) {
            (true, true) => "pq_2020",
            (true, false) => "pq",
            (false, true) => "hlg_2020",
            (false, false) => "hlg",
        };
        push_arg(a, "--Hdr");
        push_arg(a, mode);
    } else {
        let mode = match (is_bt2020, is_bt470bg) {
            (true, _) => "sdr_2020",
            (_, true) => "sdr_470bg",
            _ => "sdr_709",
        };
        push_arg(a, "--Sdr");
        push_arg(a, mode);
    }

    push_arg(a, "--ColourPrimaries");
    push_arg(a, h26x_color_prims_str(inf.color_primaries));
    push_arg(a, "--TransferCharacteristics");
    push_arg(a, h26x_trans_char_str(inf.transfer_characteristics));
    push_arg(a, "--MatrixCoefficients");
    push_arg(a, h26x_matrix_coef_str(inf.matrix_coefficients));
    let cr = inf.color_range;
    push_arg(a, "--Range");
    push_arg(a, if cr == 1 { "full" } else { "limited" });

    let csp = inf.chroma_sample_position;
    if (1..=6).contains(&csp) {
        push_arg(a, "--ChromaSampleLocType");
        push_fmt(a, format_args!("{}", csp - 1));
    }
    if let Some(ref md) = inf.mastering_display
        && let Some(converted) = h26x_mastering(md, false)
    {
        push_arg(a, "--MasteringDisplayColourVolume");
        push_arg(a, &converted);
    }
    if let Some(ref cl) = inf.content_light {
        push_arg(a, "--MaxContentLightLevel");
        push_arg(a, cl);
    }
}

#[cfg(feature = "x265")]
#[rustfmt::skip]
const X265_BASE: &[&str] = &[
    "log-level",        "none",
    "gop-lookahead",    "0",
    "rc-lookahead",     "300",
    "keyint",           "-1",
    "min-keyint",       "9999",
    "scenecut",         "0",
    "lookahead-slices", "0",
    "frame-threads",    "1",
    "slices",           "1",
    "wpp",              "0",
    "ctu",              "64",
    "min-cu-size",      "8",
    "info",             "0",
    "vui-hrd-info",     "0",
    "vui-timing-info",  "0",
];

#[cfg(feature = "x265")]
const X265_BASE_LEN: usize = base_len(X265_BASE);

// x26x keeps tune pointer; arenas outlive every enc
#[cfg(any(feature = "x264", feature = "x265"))]
pub struct H26xArgv {
    pub args: &'static [u8],
    pub preset: &'static [u8],
    pub tune: &'static [u8],
}

#[cfg(any(feature = "x264", feature = "x265"))]
impl H26xArgv {
    pub const EMPTY: Self = Self {
        args: &[],
        preset: &[],
        tune: &[],
    };
}

#[cfg(any(feature = "x264", feature = "x265"))]
fn leak(v: Vec<u8>) -> &'static [u8] {
    if v.is_empty() {
        return &[];
    }
    Box::leak(v.into_boxed_slice())
}

// preset/tune are their own c strings; else joins the arena
#[cfg(any(feature = "x264", feature = "x265"))]
fn finish_h26x(mut a: Argv, params: &str, lossless_qp: bool) -> H26xArgv {
    let (mut preset, mut tune) = (Vec::new(), Vec::new());
    let mut it = params.split_whitespace();
    while let Some(tok) = it.next() {
        let name = tok.trim_start_matches('-');
        let val = unsafe { it.next().unwrap_unchecked() };
        let dst = match name {
            "preset" => &mut preset,
            "tune" => &mut tune,
            _ => {
                if lossless_qp && name == "crf" && val.parse::<f32>().is_ok_and(|v| v <= 0.0) {
                    push_arg(&mut a, "qp");
                    push_arg(&mut a, "0");
                } else {
                    push_arg(&mut a, name);
                    push_arg(&mut a, val);
                }
                continue;
            }
        };
        dst.clear();
        dst.extend_from_slice(val.as_bytes());
        dst.push(0);
    }
    H26xArgv {
        args: leak(a.buf),
        preset: leak(preset),
        tune: leak(tune),
    }
}

#[cfg(any(feature = "x264", feature = "x265"))]
#[cold]
#[inline(never)]
pub fn h26x_zone_args(zone: &str, lossless_qp: bool) -> H26xArgv {
    finish_h26x(
        Argv {
            buf: Vec::with_capacity(zone.len() + 1),
            n: 0,
        },
        zone,
        lossless_qp,
    )
}

#[cfg(feature = "x265")]
#[cold]
#[inline(never)]
pub fn x265_args(inf: &VidInf, params: &str, w: u32, h: u32) -> H26xArgv {
    let mut a = Argv {
        buf: Vec::with_capacity(X265_BASE_LEN + params.len() + 1),
        n: 0,
    };

    for &s in X265_BASE {
        push_arg(&mut a, s);
    }

    push_arg(&mut a, "input-res");
    push_fmt(&mut a, format_args!("{w}x{h}"));
    push_fps_sar(&mut a, inf);
    colorize_h26x(&mut a, inf, X265_COLOR);

    #[cfg(all(target_arch = "x86_64", target_feature = "avx512f"))]
    {
        push_arg(&mut a, "asm");
        push_arg(&mut a, "avx512");
    }

    finish_h26x(a, params, false)
}

#[cfg(feature = "x264")]
#[rustfmt::skip]
const X264_BASE: &[&str] = &[
    "keyint",        "infinite",
    "min-keyint",    "9999",
    "scenecut",      "0",
    "bframes",       "16",
    "b-adapt",       "2",
    "rc-lookahead",  "300",
    "threads",       "1",
    "deterministic", "0",
    "force-cfr",     "1",
    "nal-hrd",       "none",
];

#[cfg(feature = "x264")]
const X264_BASE_LEN: usize = base_len(X264_BASE);

// res, csp, depth not on params; x264_parse writes fields
#[cfg(feature = "x264")]
#[cold]
#[inline(never)]
pub fn x264_args(inf: &VidInf, params: &str) -> H26xArgv {
    let mut a = Argv {
        buf: Vec::with_capacity(X264_BASE_LEN + params.len() + 1),
        n: 0,
    };

    for &s in X264_BASE {
        push_arg(&mut a, s);
    }

    push_fps_sar(&mut a, inf);
    colorize_h26x(&mut a, inf, X264_COLOR);

    finish_h26x(a, params, true)
}

#[cfg(any(feature = "x264", feature = "x265"))]
struct ColorNames {
    range: &'static str,
    range_full: &'static str,
    range_lim: &'static str,
    master: &'static str,
    cll: &'static str,
    // x264 sets unset enum "undef"; takes G(x,y).. for disp
    x264_form: bool,
}

#[cfg(feature = "x265")]
const X265_COLOR: &ColorNames = &ColorNames {
    range: "range",
    range_full: "full",
    range_lim: "limited",
    master: "master-display",
    cll: "max-cll",
    x264_form: false,
};

#[cfg(feature = "x264")]
const X264_COLOR: &ColorNames = &ColorNames {
    range: "fullrange",
    range_full: "on",
    range_lim: "off",
    master: "mastering-display",
    cll: "cll",
    x264_form: true,
};

// not --video-signal-type-preset; applied last; overwrites chromal & master disp
#[cfg(any(feature = "x264", feature = "x265"))]
#[cold]
#[inline(never)]
fn colorize_h26x(a: &mut Argv, inf: &VidInf, nm: &ColorNames) {
    let unk = |s| {
        if nm.x264_form && s == "unknown" {
            "undef"
        } else {
            s
        }
    };

    push_arg(a, "colorprim");
    push_arg(a, unk(h26x_color_prims_str(inf.color_primaries)));
    push_arg(a, "transfer");
    push_arg(a, unk(h26x_trans_char_str(inf.transfer_characteristics)));
    push_arg(a, "colormatrix");
    push_arg(a, unk(h26x_matrix_coef_str(inf.matrix_coefficients)));
    push_arg(a, nm.range);
    push_arg(
        a,
        if inf.color_range == 1 {
            nm.range_full
        } else {
            nm.range_lim
        },
    );

    let csp = inf.chroma_sample_position;
    if (1..=6).contains(&csp) {
        push_arg(a, "chromaloc");
        push_fmt(a, format_args!("{}", csp - 1));
    }
    if let Some(ref md) = inf.mastering_display
        && let Some(converted) = h26x_mastering(md, nm.x264_form)
    {
        push_arg(a, nm.master);
        push_arg(a, &converted);
    }
    if let Some(ref cl) = inf.content_light {
        push_arg(a, nm.cll);
        push_arg(a, cl);
    }
}

#[cfg(any(feature = "x264", feature = "x265"))]
fn push_fps_sar(a: &mut Argv, inf: &VidInf) {
    push_arg(a, "fps");
    push_fmt(a, format_args!("{}/{}", inf.fps_num, inf.fps_den));
    let (sar_n, sar_d) = match inf.dar {
        Some((dw, dh)) => {
            let n = u64::from(dw) * u64::from(inf.height);
            let d = u64::from(dh) * u64::from(inf.width);
            let g = gcd(n, d).max(1);
            (n / g, d / g)
        }
        None => (1, 1),
    };
    push_arg(a, "sar");
    push_fmt(a, format_args!("{sar_n}:{sar_d}"));
}

#[cfg(any(feature = "vvenc", feature = "x264", feature = "x265"))]
fn h26x_mastering(md: &str, x264_format: bool) -> Option<String> {
    let pair = |s: &str, p: &str| -> Option<(f64, f64)> {
        let start = s.find(p)? + p.len();
        let end = s[start..].find(')')? + start;
        let mut parts = s[start..end].split(',');
        Some((parts.next()?.parse().ok()?, parts.next()?.parse().ok()?))
    };

    let (gx, gy) = pair(md, "G(")?;
    let (bx, by) = pair(md, "B(")?;
    let (rx, ry) = pair(md, "R(")?;
    let (wx, wy) = pair(md, "WP(")?;
    let (lmax, lmin) = pair(md, "L(")?;

    let gx = (gx * 50000.0) as u32;
    let gy = (gy * 50000.0) as u32;
    let bx = (bx * 50000.0) as u32;
    let by = (by * 50000.0) as u32;
    let rx = (rx * 50000.0) as u32;
    let ry = (ry * 50000.0) as u32;
    let wx = (wx * 50000.0) as u32;
    let wy = (wy * 50000.0) as u32;
    let lmax = (lmax * 10000.0) as u32;
    let lmin = (lmin * 10000.0) as u32;

    if x264_format {
        Some(format!(
            "G({gx},{gy})B({bx},{by})R({rx},{ry})WP({wx},{wy})L({lmax},{lmin})"
        ))
    } else {
        Some(format!(
            "{gx},{gy},{bx},{by},{rx},{ry},{wx},{wy},{lmax},{lmin}"
        ))
    }
}

#[cfg(any(feature = "vvenc", feature = "x264", feature = "x265"))]
const fn h26x_color_prims_str(v: i8) -> &'static str {
    match v {
        1 => "bt709",
        4 => "bt470m",
        5 => "bt470bg",
        6 => "smpte170m",
        7 => "smpte240m",
        8 => "film",
        9 => "bt2020",
        10 => "smpte428",
        11 => "smpte431",
        12 => "smpte432",
        _ => "unknown",
    }
}

#[cfg(any(feature = "vvenc", feature = "x264", feature = "x265"))]
const fn h26x_trans_char_str(v: i8) -> &'static str {
    match v {
        1 => "bt709",
        4 => "bt470m",
        5 => "bt470bg",
        6 => "smpte170m",
        7 => "smpte240m",
        8 => "linear",
        9 => "log100",
        10 => "log316",
        11 => "iec61966-2-4",
        12 => "bt1361e",
        13 => "iec61966-2-1",
        14 => "bt2020-10",
        15 => "bt2020-12",
        16 => "smpte2084",
        17 => "smpte428",
        18 => "arib-std-b67",
        _ => "unknown",
    }
}

#[cfg(any(feature = "vvenc", feature = "x264", feature = "x265"))]
const fn h26x_matrix_coef_str(v: i8) -> &'static str {
    match v {
        0 => "gbr",
        1 => "bt709",
        4 => "fcc",
        5 => "bt470bg",
        6 => "smpte170m",
        7 => "smpte240m",
        8 => "ycgco",
        9 => "bt2020nc",
        10 => "bt2020c",
        11 => "smpte2085",
        12 => "chroma-derived-nc",
        13 => "chroma-derived-c",
        14 => "ictcp",
        _ => "unknown",
    }
}

// svt-av1 & svt-av2 take hdr: chroma 2^16, max-luma 2^8, min-luma 2^14
fn svt_md(m: &Mastering) -> MasteringDisplayInfo {
    let q = |v: f64| ((v * 65536.0).round().min(65535.0) as u16).to_be();
    let cp = |(x, y): (f64, f64)| ChromaPoints { x: q(x), y: q(y) };
    MasteringDisplayInfo {
        r: cp(m.r),
        g: cp(m.g),
        b: cp(m.b),
        white_point: cp(m.wp),
        max_luma: ((m.lum_max * 256.0).round() as u32).to_be(),
        min_luma: ((m.lum_min * 16384.0).round() as u32).to_be(),
    }
}

const fn svt_cll((c, f): (u16, u16)) -> ContentLightLevel {
    ContentLightLevel {
        max_cll: c.to_be(),
        max_fall: f.to_be(),
    }
}

macro_rules! make_parse_svt {
    ($one:ident, $all:ident, $conf:ty, $lib:ident) => {
        #[cold]
        #[inline(never)]
        fn $one(conf: *mut $conf, name: &str, value: &str) {
            let n = unsafe { CString::from_vec_unchecked(name.into()) };
            let v = unsafe { CString::from_vec_unchecked(value.into()) };
            unsafe { $lib(conf, n.as_ptr(), v.as_ptr()) };
        }

        #[cold]
        #[inline(never)]
        pub fn $all(conf: *mut $conf, params: &str) {
            let mut iter = params.split_whitespace();
            while let Some(key) = iter.next() {
                if let Some(name) = key.strip_prefix("--")
                    && let Some(val) = iter.next()
                {
                    $one(conf, name, val);
                }
            }
        }
    };
}

make_parse_svt!(
    parse_svt_param,
    parse_svt_params,
    EbSvtAv1EncConfiguration,
    svt_av1_enc_parse_parameter
);
#[cfg(feature = "svtav2")]
make_parse_svt!(
    parse_svt2_param,
    parse_svt2_params,
    SvtAv2EncConfiguration,
    svt_av2_enc_parse_parameter
);

macro_rules! make_set_svt_base {
    ($name:ident, $conf:ty, $parse:ident) => {
        #[cold]
        #[inline(never)]
        pub fn $name(conf: *mut $conf, inf: &VidInf, params: &str, width: u32, height: u32) {
            unsafe {
                (*conf).intra_period_length = -1;
                (*conf).source_width = width;
                (*conf).source_height = height;
                (*conf).scene_change_detection = 0;
                (*conf).screen_content_mode = 0;
                (*conf).encoder_bit_depth = 10;
                (*conf).encoder_color_format = 1;
                (*conf).profile = 0;
                (*conf).rate_control_mode = 0;
                (*conf).frame_rate_numerator = inf.fps_num;
                (*conf).frame_rate_denominator = inf.fps_den;
                (*conf).color_primaries = i32::from(inf.color_primaries);
                (*conf).transfer_characteristics = i32::from(inf.transfer_characteristics);
                (*conf).matrix_coefficients = i32::from(inf.matrix_coefficients);
                (*conf).color_range = i32::from(inf.color_range);
                (*conf).chroma_sample_position = i32::from(inf.chroma_sample_position);
                if let Some(ref m) = inf.mastering {
                    (*conf).mastering_display = svt_md(m);
                }
                if let Some(cll) = inf.content_light_level {
                    (*conf).content_light_level = svt_cll(cll);
                }
            }

            $parse(conf, params);
        }
    };
}

make_set_svt_base!(set_svt_base, EbSvtAv1EncConfiguration, parse_svt_params);
// colorimetry & hdr not signalled by svt-av2 yet
#[cfg(feature = "svtav2")]
make_set_svt_base!(set_svt2_base, SvtAv2EncConfiguration, parse_svt2_params);

#[cfg(any(feature = "vship", test))]
pub fn set_svt_crf(conf: *mut EbSvtAv1EncConfiguration, crf: f32) {
    let c = f64::from(crf);
    let ext = (c * 4.0) as u32;
    let qp = (c as u32).min(MAX_QP_VALUE);
    unsafe {
        (*conf).qp = qp;
        (*conf).rate_control_mode = SVT_AV1_RC_MODE_CQP_OR_CRF;
        (*conf).aq_mode = 2;
        (*conf).extended_crf_qindex_offset = (ext - qp * 4) as u8;
    }
}

// base holds rc 0 & aq 2; crf is qindex alone
#[cfg(all(feature = "svtav2", feature = "vship"))]
pub fn set_svt2_crf(conf: *mut SvtAv2EncConfiguration, crf: f32) {
    unsafe { (*conf).qp = crf as i32 };
}
