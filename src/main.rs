#![feature(get_mut_unchecked, thread_local)]
#![cfg_attr(all(target_os = "linux", not(test)), no_std)]
#![cfg_attr(all(target_os = "linux", not(test)), no_main)]

#[macro_use]
extern crate alloc;

#[cfg(all(target_os = "linux", not(test), feature = "vship"))]
use alloc::borrow::ToOwned as _;
#[cfg(all(target_os = "linux", not(test)))]
use alloc::{
    string::{String, ToString as _},
    vec::Vec,
};
#[cfg(all(target_os = "linux", not(test)))]
use core::ffi::CStr;
use core::{
    fmt::Write as _,
    hash::{Hash as _, Hasher as _},
    mem::transmute_copy,
    sync::atomic::Ordering::Relaxed,
    time::Duration as Durat,
};
#[cfg(any(not(target_os = "linux"), test))]
use std::{env::args as env_args, panic::set_hook};

#[cfg(unix)]
use crate::process::{Command, Stdio};
#[cfg(all(target_os = "linux", not(test)))]
use crate::sync::OnceLock;
#[cfg(not(xav_pgo))]
use crate::thread::available_parallelism;
use crate::{
    clk::Mono,
    encoder::Encoder::{Dsv2, Ffv1, SvtAv1},
    error::Xerr::Help,
    fs::{
        create_dir_all, read_to_string as read_to_str, remove_dir_all as rm_dir_all,
        remove_file as rm_file, write as write_to,
    },
    io::{Write as _, print_fmt, println_fmt, stdout},
    path::{Path, PathBuf},
};

macro_rules! print {
    ($($arg:tt)*) => { print_fmt(format_args!($($arg)*)) };
}
macro_rules! println {
    () => { print_fmt(format_args!("\n")) };
    ($($arg:tt)*) => { println_fmt(format_args!($($arg)*)) };
}

#[cfg(all(feature = "vship", any(feature = "x264", feature = "x265")))]
mod annexb;
#[cfg(feature = "vship")]
mod atofu;
mod audio;
#[cfg(any(feature = "avm", feature = "svtav2"))]
mod av2_parse;
#[cfg(feature = "avm")]
mod avm;
#[cfg(feature = "avm")]
mod avmerr;
mod byte_range;
mod chan;
mod chunk;
mod clk;
mod copy;
mod crop;
#[cfg(feature = "vship")]
mod dav1d;
#[cfg(all(feature = "vship", any(feature = "avm", feature = "svtav2")))]
mod dav2d;
mod dec;
#[cfg(feature = "dsv2")]
mod dsv2;
mod enc;
mod encoder;
mod error;
#[cfg(feature = "ffv1")]
mod ffv1;
#[cfg(all(target_os = "linux", not(test)))]
mod fmath;
mod fs;
#[cfg(target_os = "linux")]
mod galloc;
#[cfg(any(feature = "x264", feature = "x265"))]
mod h26x;
#[cfg(feature = "vship")]
mod interp;
mod io;
mod lang;
mod lavf;
mod mkv;
mod mkv_mux;
mod mux_webm;
mod nal_config;
mod nal_parse;
mod nal_scan;
mod norm;
mod obu_parse;
mod opus;
mod pack;
mod paramerr;
mod path;
#[cfg(xav_pgo)]
mod pgo;
pub mod pipeline;
mod plat;
mod platform;
mod process;
mod progs;
mod scal;
mod scd;
mod source;
mod svt;
#[cfg(feature = "svtav2")]
mod svt2;
#[cfg(feature = "svtav2")]
mod svt2err;
mod svterr;
mod sync;
#[cfg(target_os = "linux")]
mod sys;
mod thread;
#[cfg(feature = "vship")]
mod tq;
#[cfg(target_os = "linux")]
mod uring;
mod util;
#[cfg(feature = "vship")]
mod vship;
#[cfg(all(feature = "vvenc", feature = "vship"))]
mod vvdec;
#[cfg(feature = "vvenc")]
mod vvenc;
#[cfg(feature = "vvenc")]
mod vvencerr;
mod worker;
#[cfg(feature = "x264")]
mod x264;
#[cfg(feature = "x264")]
mod x264err;
#[cfg(feature = "x265")]
mod x265;
#[cfg(feature = "x265")]
mod x265err;
mod y4m;

use audio::{AuSpec, AuStream, enc_au_streams, frame_samp, parse_au_arg};
#[cfg(feature = "vship")]
use chunk::has_rc;
use chunk::{
    Chunk, Scene, chnkify, init_elapsed, load_scenes, merge_out, read_done, trans_scenes,
    val_scenes,
};
#[cfg(not(xav_pgo))]
use crop::detect_crop;
#[cfg(feature = "vship")]
use enc::TQCtx;
use enc::enc_all;
use encoder::Encoder;
use error::{IN_ALT_SCREEN, Xerr, eprint, exit, fatal, reraise, signals, winch_hook};
use paramerr::val;
use scd::fd_scenes;
#[cfg(all(feature = "intel", target_os = "linux"))]
use source::anv_dec;
use source::{DecStrat, VidDecoder, VidInf, get_dec_strat, get_vidinf, vid_bytes};
#[cfg(feature = "vship")]
use vship::{Disp, load_disp};
#[cfg(target_os = "linux")]
use y4m::vspipe_resume;
use y4m::{PipeReader, init_pipe, is_pipe};

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]
mod tests;

use util::{B, C, Fnv, G, N, P, R, W, Y};

#[derive(Clone)]
pub struct Args {
    pub encoder: Encoder,
    pub worker: usize,
    pub sc_file: PathBuf,
    pub params: String,
    pub au: Option<AuSpec>,
    pub inp: PathBuf,
    pub out: PathBuf,
    pub dec_strat: Option<DecStrat>,
    pub chnk_buff: usize,
    pub ranges: Option<Vec<(usize, usize)>>,
    #[cfg(feature = "vship")]
    pub metric_worker: usize,
    #[cfg(feature = "vship")]
    pub tq: Option<TQCtx>,
    #[cfg(feature = "vship")]
    pub metric_mode: String,
    #[cfg(feature = "vship")]
    pub cvvdp_conf: Option<String>,
    #[cfg(feature = "vship")]
    pub disp: Option<Disp>,
    #[cfg(feature = "vship")]
    pub alt_param: Option<String>,
    pub sc_only: bool,
    pub hwdec: bool,
    pub scale: u8,
    #[cfg(xav_pgo)]
    pub crop: (u32, u32),
}

extern "C" fn restore() {
    if IN_ALT_SCREEN.load(Relaxed) {
        print!("\x1b[?25h\x1b[?1049l");
        _ = stdout().flush();
    }
}
extern "C" fn exit_restore(s: i32) {
    restore();
    reraise(s);
    exit(128 + s)
}

const fn wmax(a: usize, b: usize) -> usize {
    if a > b { a } else { b }
}

const VW: usize = {
    let w = wmax(env!("XAV_V_XAV").len(), env!("XAV_V_SVT").len());
    let w = wmax(w, env!("XAV_V_DAV1D").len());
    #[cfg(feature = "svtav2")]
    let w = wmax(w, env!("XAV_V_SVT2").len());
    #[cfg(feature = "avm")]
    let w = wmax(w, env!("XAV_V_AVM").len());
    #[cfg(all(feature = "vship", any(feature = "avm", feature = "svtav2")))]
    let w = wmax(w, env!("XAV_V_DAV2D").len());
    #[cfg(feature = "vvenc")]
    let w = wmax(w, env!("XAV_V_VVENC").len());
    #[cfg(feature = "x265")]
    let w = wmax(w, env!("XAV_V_X265").len());
    #[cfg(feature = "x264")]
    let w = wmax(w, env!("XAV_V_X264").len());
    #[cfg(feature = "dsv2")]
    let w = wmax(w, env!("XAV_V_DSV2").len());
    #[cfg(all(feature = "vvenc", feature = "vship"))]
    let w = wmax(w, env!("XAV_V_VVDEC").len());
    #[cfg(feature = "vship")]
    let w = wmax(w, env!("XAV_V_VSHIP").len());
    #[cfg(feature = "vship")]
    let w = wmax(w, env!("XAV_V_VULKAN").len());
    w
};

const ENC_NAMES: &[&str] = &[
    #[cfg(feature = "svtav2")]
    "svt-av2",
    #[cfg(feature = "avm")]
    "avm",
    #[cfg(feature = "vvenc")]
    "vvenc",
    #[cfg(feature = "x265")]
    "x265",
    #[cfg(feature = "x264")]
    "x264",
    #[cfg(feature = "dsv2")]
    "dsv2",
    #[cfg(feature = "ffv1")]
    "ffv1",
];

fn enc_list() -> String {
    let mut s = format!("{R}<{G}svt-av1");
    for name in ENC_NAMES {
        _ = write!(s, "{P}┃{G}{name}");
    }
    _ = write!(s, "{R}>");
    s
}

#[rustfmt::skip]
fn print_help() {
    println!("{P}Format: {Y}xav {C}[options] {G}<INPUT> {B}[<OUTPUT>]{W}");
    println!();
    if !ENC_NAMES.is_empty() {
        println!("{C}-e {P}┃ {C}--encoder    {}", enc_list());
    }
    println!("{C}-w {P}┃ {C}--worker     {W}Parallelism");
    println!("{C}-b {P}┃ {C}--buff       {W}Chunks to buffer");
    println!("{C}-p {P}┃ {C}--param      {W}Encoder params");
    println!("{C}-s {P}┃ {C}--sc         {W}SCD file");
    println!("   {P}┃ {C}--sc-only    {W}Exit after SCD");
    println!("   {P}┃ {C}--hwdec      {W}GPU decode");
    println!("   {P}┃ {C}--scale      {W}Downscale by {G}N{W} factor or to {G}N{R}p");
    println!("{C}-r {P}┃ {C}--range      {W}Trim/splice: {G}\"10-20,90-100\"");
    println!("{C}-a {P}┃ {C}--audio      {W}Opus Enc: {Y}-a {G}\"{R}<{G}auto{P}┃{G}norm{P}┃{G}bitrate{R}> {R}<{G}all{P}┃{G}stream_ids{R}>{G}\"");
    #[cfg(feature = "vship")]
    {
        println!("{C}-t {P}┃ {C}--tq         {W}TQ Range: {R}<8{B}={W}Butter, {R}8-10{B}={W}CVVDP, {R}>10{B}={W}SSIMU2");
        println!("{C}-m {P}┃ {C}--mode       {W}TQ stat: {G}mean {W}or pN%");
        println!("{C}-f {P}┃ {C}--qp         {W}CRF range: {G}crf-crf{W}");
        println!("{C}-v {P}┃ {C}--vship      {W}Metric parallelism");
        println!("{C}-d {P}┃ {C}--display    {W}CVVDP display file");
        println!("{C}-P {P}┃ {C}--alt-param  {W}Alt params for probes ({R}NOT RECOMMENDED{W}; expert-only)");
    }
    println!("");
    println!("   {P}┃ {C}--guide      {W}Use fullscreen & Nerd Fonts");
    println!();
    println!("{C}XAV:         {G}{:<VW$}  {B}{}{N}", env!("XAV_V_XAV"), env!("XAV_D_XAV"));
    println!("{C}SVT-AV1:     {G}{:<VW$}  {B}{}{N}", env!("XAV_V_SVT"), env!("XAV_D_SVT"));
    println!("{C}DAV1D:       {G}{:<VW$}  {B}{}{N}", env!("XAV_V_DAV1D"), env!("XAV_D_DAV1D"));
    #[cfg(feature = "svtav2")]
    println!("{C}SVT-AV2:     {G}{:<VW$}  {B}{}{N}", env!("XAV_V_SVT2"), env!("XAV_D_SVT2"));
    #[cfg(feature = "avm")]
    println!("{C}AVM:         {G}{:<VW$}  {B}{}{N}", env!("XAV_V_AVM"), env!("XAV_D_AVM"));
    #[cfg(all(feature = "vship", any(feature = "avm", feature = "svtav2")))]
    println!("{C}DAV2D:       {G}{:<VW$}  {B}{}{N}", env!("XAV_V_DAV2D"), env!("XAV_D_DAV2D"));
    #[cfg(feature = "vvenc")]
    println!("{C}VVENC:       {G}{:<VW$}  {B}{}{N}", env!("XAV_V_VVENC"), env!("XAV_D_VVENC"));
    #[cfg(all(feature = "vvenc", feature = "vship"))]
    println!("{C}VVDEC:       {G}{:<VW$}  {B}{}{N}", env!("XAV_V_VVDEC"), env!("XAV_D_VVDEC"));
    #[cfg(feature = "x265")]
    println!("{C}X265:        {G}{:<VW$}  {B}{}{N}", env!("XAV_V_X265"), env!("XAV_D_X265"));
    #[cfg(feature = "x264")]
    println!("{C}X264:        {G}{:<VW$}  {B}{}{N}", env!("XAV_V_X264"), env!("XAV_D_X264"));
    #[cfg(feature = "dsv2")]
    println!("{C}DSV2:        {G}{:<VW$}  {B}{}{N}", env!("XAV_V_DSV2"), env!("XAV_D_DSV2"));
    #[cfg(feature = "vship")]
    {
        println!("{C}VSHIP:       {G}{:<VW$}  {B}{}{N}", env!("XAV_V_VSHIP"), env!("XAV_D_VSHIP"));
        println!("{C}VULKAN:      {G}{:<VW$}  {B}{}{N}", env!("XAV_V_VULKAN"), env!("XAV_D_VULKAN"));
        println!("{C}GPU Drivers: {G}{}{N}", env!("XAV_V_GPU"));
    }
}

fn print_guide() {
    let guide = include_str!("guide.txt")
        .replace("{G}", G)
        .replace("{R}", R)
        .replace("{B}", B)
        .replace("{P}", P)
        .replace("{Y}", Y)
        .replace("{C}", C)
        .replace("{W}", W);

    #[cfg(unix)]
    if let Ok(mut pager) = Command::new("less")
        .args(["-R", "-F", "-n"])
        .env("LESSUTFCHARDEF", "E000-F8FF:p,F0000-FFFFD:p")
        .stdin(Stdio::piped())
        .spawn()
    {
        if let Some(mut si) = pager.stdin.take() {
            _ = si.write_all(guide.as_bytes());
        }
        _ = pager.wait();
        return;
    }

    print!("{guide}");
    _ = stdout().flush();
}

fn parse_args() -> Result<Args, Xerr> {
    let args: Vec<String> = env_args().collect();
    match get_args(&args, !cfg!(xav_pgo)) {
        Ok(args) => Ok(args),
        Err(Help) => Err(Help),
        Err(e) => {
            eprint(format_args!("\n{R}Error: {e}{N}\n"));
            fatal("argument parsing failed");
        }
    }
}

fn parse_ranges(s: &str) -> Result<Vec<(usize, usize)>, Xerr> {
    let r: Vec<(usize, usize)> = s
        .split(',')
        .map(|p| {
            let (a, b) = p.split_once('-').ok_or("invalid range")?;
            let b = b.trim();
            Ok((
                a.trim().parse()?,
                if b.is_empty() { usize::MAX } else { b.parse()? },
            ))
        })
        .collect::<Result<_, Xerr>>()?;
    if r.iter().rev().skip(1).any(|&(_, e)| e == usize::MAX) {
        return Err("only the last range may omit its end".into());
    }
    Ok(r)
}

fn apply_defaults(args: &mut Args) {
    if args.out == PathBuf::new() {
        let stem = unsafe { args.inp.file_stem().unwrap_unchecked() }.to_string_lossy();
        args.out = args.inp.with_file_name(format!("{stem}_xav.mkv"));
    }

    if args.sc_file == PathBuf::new() {
        let stem = unsafe { args.inp.file_stem().unwrap_unchecked() }.to_string_lossy();
        args.sc_file = args.inp.with_file_name(format!("{stem}_scd.txt"));
    }
}

fn next_arg<'a>(args: &'a [String], i: &mut usize) -> Option<&'a str> {
    *i += 1;
    args.get(*i).map(String::as_str)
}

fn val_out(out: &Path, encoder: Encoder) -> Result<(), Xerr> {
    let ext = out.extension().and_then(|e| e.to_str()).unwrap_or("");
    match (encoder, ext) {
        (SvtAv1, "webm") | (_, "mkv") => Ok(()),
        (_, "webm") => Err(format!("webm output requires svt-av1, not {encoder:?}").into()),
        (SvtAv1, _) => {
            Err(format!("Invalid extension .{ext} for {encoder:?}. Use: mkv, webm").into())
        }
        _ => Err(format!("Invalid extension .{ext} for {encoder:?}. Use: mkv").into()),
    }
}

#[cfg(feature = "vship")]
#[expect(clippy::float_cmp, reason = "exact grid test")]
fn val_grid(qp: [f32; 2], step: f32) -> Result<(), Xerr> {
    for v in qp {
        let n = v / step;
        if n != (n as i32) as f32 {
            return Err(format!("-f/--qp {v} must be a multiple of {step}").into());
        }
    }
    Ok(())
}

#[cfg(feature = "vship")]
fn val_range(s: &str, name: &str) -> Result<[f32; 2], Xerr> {
    let mut it = s.split('-').filter_map(|v| v.parse().ok());
    let (Some(lo), Some(hi), None) = (it.next(), it.next(), it.next()) else {
        return Err(format!("{name} requires a range: <min>-<max>").into());
    };
    // pgo training probes chunks once, -f c-c
    #[cfg(not(xav_pgo))]
    if lo >= hi {
        return Err(format!("{name} min must be less than max: {s}").into());
    }
    Ok([lo, hi])
}

macro_rules! arg {
    (str $a:ident, $i:ident, $v:expr) => {
        if let Some(v) = next_arg($a, &mut $i) {
            $v = v.to_string();
        }
    };
    (opt $a:ident, $i:ident, $v:expr) => {
        if let Some(v) = next_arg($a, &mut $i) {
            $v = Some(v.to_string());
        }
    };
    (parse $a:ident, $i:ident, $v:expr) => {
        if let Some(v) = next_arg($a, &mut $i) {
            $v = v.parse()?;
        }
    };
    (opt_parse $a:ident, $i:ident, $v:expr) => {
        if let Some(v) = next_arg($a, &mut $i) {
            $v = Some(v.parse()?);
        }
    };
    (path $a:ident, $i:ident, $v:expr) => {
        if let Some(v) = next_arg($a, &mut $i) {
            $v = PathBuf::from(v);
        }
    };
}

fn parse_args_loop(args: &[String]) -> Result<Args, Xerr> {
    let (mut worker, mut chnk_buff, mut sc_only, mut hwdec) = (1usize, None, false, false);
    let mut scale = 0;
    let (mut sc_file, mut inp, mut out) = (PathBuf::new(), PathBuf::new(), PathBuf::new());
    let (mut encoder, mut params) = (Encoder::default(), String::new());
    let (mut au, mut ranges) = (None, None);
    #[cfg(feature = "vship")]
    let (mut tq, mut qp_range, mut cvvdp_conf, mut alt_param) = (
        None::<String>,
        None::<String>,
        None::<String>,
        None::<String>,
    );
    #[cfg(feature = "vship")]
    let (mut metric_mode, mut metric_worker) = ("mean".to_owned(), 1usize);

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "-e" | "--encoder" => {
                if let Some(v) = next_arg(args, &mut i) {
                    encoder =
                        Encoder::from_str(v).ok_or_else(|| format!("Unknown encoder: {v}"))?;
                }
            }
            "-w" | "--worker" => arg!(parse args, i, worker),
            "-s" | "--sc" => arg!(path args, i, sc_file),
            "-p" | "--param" => arg!(str args, i, params),
            "-b" | "--buff" => arg!(opt_parse args, i, chnk_buff),
            "-r" | "--range" => {
                if let Some(v) = next_arg(args, &mut i) {
                    ranges = Some(parse_ranges(v)?);
                }
            }
            "-a" | "--audio" => {
                if let Some(v) = next_arg(args, &mut i) {
                    au = Some(parse_au_arg(v)?);
                }
            }
            #[cfg(feature = "vship")]
            "-t" | "--tq" => arg!(opt args, i, tq),
            #[cfg(feature = "vship")]
            "-m" | "--mode" => arg!(str args, i, metric_mode),
            #[cfg(feature = "vship")]
            "-f" | "--qp" => arg!(opt args, i, qp_range),
            #[cfg(feature = "vship")]
            "-v" | "--vship" => arg!(parse args, i, metric_worker),
            #[cfg(feature = "vship")]
            "-d" | "--display" => arg!(opt args, i, cvvdp_conf),
            #[cfg(feature = "vship")]
            "-P" | "--alt-param" => arg!(opt args, i, alt_param),
            "--hwdec" => {
                #[cfg(all(feature = "intel", target_os = "linux"))]
                anv_dec();
                hwdec = true;
            }
            "--sc-only" => sc_only = true,
            "-h" | "--help" => {
                print_help();
                return Err(Help);
            }
            "--guide" => {
                print_guide();
                return Err(Help);
            }
            arg if !arg.starts_with('-') => {
                if inp == PathBuf::new() {
                    inp = PathBuf::from(arg);
                } else if out == PathBuf::new() {
                    out = PathBuf::from(arg);
                }
            }
            "--scale" => {
                if !scal::arg(next_arg(args, &mut i)) {
                    return Err(scal::SARG.into());
                }
                scale = 2;
            }
            _ => return Err(format!("Unknown arg: {}", args[i]).into()),
        }
        i += 1;
    }

    #[cfg(all(feature = "vship", feature = "ffv1"))]
    if tq.is_some() && encoder == Ffv1 {
        return Err("-t/--tq: ffv1 is lossless".into());
    }
    #[cfg(feature = "vship")]
    let tq = match tq {
        Some(t) => {
            let r = val_range(&t, "-t/--tq")?;
            let (step, def, max) = encoder.tq_grid();
            // defaults are on the grid & in range by construction: only a given -f is checked
            let q = match qp_range {
                Some(ref q) => {
                    let q = val_range(q, "-f/--qp")?;
                    val_grid(q, step)?;
                    if q[1] > max {
                        return Err(format!("-f/--qp range must be within 0-{max}").into());
                    }
                    q
                }
                None => def,
            };
            if has_rc(&params) || alt_param.as_deref().is_some_and(has_rc) {
                return Err(
                    "-p and -P must not set CRF/QP in target-quality mode: CRF is chosen \
                     automatically"
                        .into(),
                );
            }
            Some(TQCtx::new(r, q, step, t.leak()))
        }
        None => None,
    };

    Ok(Args {
        encoder,
        worker,
        sc_file,
        params,
        au,
        inp,
        out,
        dec_strat: None,
        chnk_buff: worker + chnk_buff.unwrap_or(0),
        ranges,
        sc_only,
        hwdec,
        scale,
        #[cfg(xav_pgo)]
        crop: (0, 0),
        #[cfg(feature = "vship")]
        tq,
        #[cfg(feature = "vship")]
        metric_mode,
        #[cfg(feature = "vship")]
        metric_worker,
        #[cfg(feature = "vship")]
        cvvdp_conf,
        #[cfg(feature = "vship")]
        disp: None,
        #[cfg(feature = "vship")]
        alt_param,
    })
}

fn get_args(args: &[String], allow_resume: bool) -> Result<Args, Xerr> {
    if args.len() < 2 {
        return Err("Usage: xav [options] <input> <output>".into());
    }

    let mut result = parse_args_loop(args)?;

    if result.inp == PathBuf::new() {
        return Err("Missing input".into());
    }

    if allow_resume && let Ok(saved_args) = get_saved_args(&result.inp) {
        return Ok(saved_args);
    }
    if result.out != PathBuf::new() {
        val_out(&result.out, result.encoder)?;
    }

    apply_defaults(&mut result);

    val(result.encoder, &result.params)?;
    #[cfg(feature = "vship")]
    if let Some(ref pp) = result.alt_param {
        val(result.encoder, pp)?;
    }

    if result.hwdec && is_pipe() {
        return Err("Hardware accelerated decoding can not be used with a pipe".into());
    }

    Ok(result)
}

fn hash_inp(canon: &Path) -> String {
    let mut hasher = Fnv::new();
    canon.hash(&mut hasher);
    format!("{:x}", hasher.finish())
}

fn save_args(work_dir: &Path) -> Result<(), Xerr> {
    let cmd: Vec<String> = env_args().collect();
    let quoted_cmd: Vec<String> = cmd
        .iter()
        .map(|arg| {
            if arg.contains(' ') {
                format!("\"{arg}\"")
            } else {
                arg.clone()
            }
        })
        .collect();
    write_to(work_dir.join("cmd.txt"), quoted_cmd.join(" "))?;
    Ok(())
}

fn get_saved_args(inp: &Path) -> Result<Args, Xerr> {
    let canon = inp.canonicalize()?;
    let hash = hash_inp(&canon);
    let work_dir = inp.with_file_name(format!(".{}", &hash[..7]));
    if read_done(&work_dir).is_none_or(|(done, _)| done.is_empty()) {
        return Err("No tmp dir found".into());
    }
    let cmd_line = read_to_str(work_dir.join("cmd.txt"))?;
    get_args(&parse_quoted_args(&cmd_line), false)
}

fn parse_quoted_args(cmd_line: &str) -> Vec<String> {
    let mut args = Vec::new();
    let mut current_arg = String::new();
    let mut in_quotes = false;

    for ch in cmd_line.chars() {
        match ch {
            '"' => in_quotes = !in_quotes,
            ' ' if !in_quotes => {
                if !current_arg.is_empty() {
                    args.push(current_arg.clone());
                    current_arg.clear();
                }
            }
            _ => current_arg.push(ch),
        }
    }

    if !current_arg.is_empty() {
        args.push(current_arg);
    }

    args
}

fn ensure_sc_file(args: &Args, inf: &VidInf, crop: (u32, u32), line: usize) -> Result<(), Xerr> {
    if !args.sc_file.exists() {
        fd_scenes(&args.inp, &args.sc_file, inf, crop, line, args.hwdec)?;
    }
    Ok(())
}

const fn scale_crop(
    crop: (u32, u32),
    orig_w: u32,
    orig_h: u32,
    pipe_w: u32,
    pipe_h: u32,
) -> (u32, u32) {
    let (cv, ch) = crop;
    let scaled_v = (cv * pipe_h / orig_h) & !1;
    let scaled_h = (ch * pipe_w / orig_w) & !1;
    (scaled_v, scaled_h)
}

fn init_pipe_crop(
    inf: VidInf,
    crop: (u32, u32),
    pipe_start: usize,
) -> (VidInf, (u32, u32), Option<PipeReader>) {
    let pipe_init = init_pipe(pipe_start);

    if let Some((y, reader)) = pipe_init {
        let (cv, ch) = crop;
        let target_w = inf.width - ch * 2;
        let target_h = inf.height - cv * 2;
        let match_orig_ar = y.width * inf.height == y.height * inf.width;
        let match_crop_ar = y.width * target_h == y.height * target_w;
        let new_crop = if match_crop_ar {
            (0, 0)
        } else if match_orig_ar {
            scale_crop(crop, inf.width, inf.height, y.width, y.height)
        } else {
            (0, 0)
        };
        let mut inf = inf;
        inf.width = y.width;
        inf.height = y.height;
        inf.is_10b = y.is_10b;
        inf.dar = None;
        (inf, new_crop, Some(reader))
    } else {
        (inf, crop, None)
    }
}

fn acq_au(
    spec: &AuSpec,
    args: &Args,
    inf: &VidInf,
    work_dir: &Path,
) -> Result<Vec<(AuStream, PathBuf)>, Xerr> {
    print!("\x1b[H\x1b[2J");
    _ = stdout().flush();
    let samp_ranges = args.ranges.as_ref().map(|r| {
        r.iter()
            .map(|&(s, e)| {
                (
                    frame_samp(s, inf.fps_num, inf.fps_den, 48000),
                    frame_samp(e, inf.fps_num, inf.fps_den, 48000),
                )
            })
            .collect::<Vec<_>>()
    });
    enc_au_streams(spec, &args.inp, work_dir, samp_ranges.as_deref(), 1)
}

fn val_all_scenes(scenes: &[Scene], enc: Encoder) -> Result<(), Xerr> {
    val_scenes(scenes)?;
    for s in scenes {
        if let Some(p) = s.params {
            val(enc, p)?;
        }
    }
    Ok(())
}

fn main_with_args<const S: bool>(args: &Args) -> Result<(), Xerr> {
    IN_ALT_SCREEN.store(true, Relaxed);
    print!("\x1b[?1049h\x1b[H\x1b[?25l");
    _ = stdout().flush();
    winch_hook();

    let canon_inp = args.inp.canonicalize()?;
    let hash = hash_inp(&canon_inp);
    #[cfg(xav_pgo)]
    let work_dir = args.out.with_file_name(format!(".{}", &hash[..7]));
    #[cfg(not(xav_pgo))]
    let work_dir = args.inp.with_file_name(format!(".{}", &hash[..7]));

    create_dir_all(&work_dir)?;

    let done = read_done(&work_dir);
    if done.as_ref().is_none_or(|d| d.0.is_empty()) {
        save_args(&work_dir)?;
    }

    if args.sc_only && args.sc_file.exists() {
        return Err(format!("Scene file already exists: {}", args.sc_file.display()).into());
    }

    let inf = get_vidinf(&args.inp)?;

    let mut args = args.clone();
    if let Some(r) = args.ranges.as_mut() {
        let l = unsafe { r.last_mut().unwrap_unchecked() };
        if l.1 == usize::MAX {
            l.1 = inf.frames - 1;
        }
        if let Some(&(s, e)) = r.iter().find(|&&(_, e)| e >= inf.frames) {
            return Err(format!("-r {s}-{e} is out of source frames: 0-{}", inf.frames - 1).into());
        }
    }
    #[cfg(feature = "vship")]
    if args.tq.is_some_and(|t| t.is_cvvdp()) {
        args.disp = Some(load_disp(args.cvvdp_conf.as_deref(), &inf)?);
    }

    #[cfg(xav_pgo)]
    let crop = args.crop;
    #[cfg(not(xav_pgo))]
    let crop = detect_crop(&args.inp, &inf, available_parallelism() as i32, 1).unwrap_or((0, 0));
    if S {
        scal::chk(&inf, crop)?;
    }

    ensure_sc_file(&args, &inf, crop, 3)?;

    print!("\x1b[H\x1b[2J");
    _ = stdout().flush();

    #[cfg(feature = "vship")]
    let tq = args.tq.is_some();
    #[cfg(not(feature = "vship"))]
    let tq = false;

    let scenes = load_scenes(&args.sc_file, inf.frames, tq)?;

    let scenes = if let Some(ref r) = args.ranges {
        trans_scenes(&scenes, r)
    } else {
        scenes
    };

    val_all_scenes(&scenes, args.encoder)?;
    if args.sc_only {
        return Ok(());
    }

    create_dir_all(work_dir.join("split"))?;
    create_dir_all(work_dir.join("encode"))?;

    let chnks = chnkify(&scenes);
    let vary = tq || scenes.iter().any(|s| s.params.is_some());

    #[cfg(target_os = "linux")]
    let pipe_start = vspipe_resume(&chnks, &work_dir).unwrap_or(0);
    #[cfg(not(target_os = "linux"))]
    let pipe_start = 0usize;

    let (mut inf, crop, pipe_reader) = init_pipe_crop(inf, crop, pipe_start);
    #[cfg(feature = "ffv1")]
    if args.encoder == Ffv1 && pipe_reader.is_some() {
        return Err("ffv1 reads its input twice, pipe can not".into());
    }

    if args.hwdec {
        let mut dec = VidDecoder::new_hw(&args.inp, 1)?;
        let f = unsafe { &*dec.dec_next_hw() };
        inf.y_linesz = f.linesize[0] as usize;
        inf.uv_linesz = f.linesize[1] as usize;
    }
    let crop = if S {
        scal::virt(&mut inf, crop, &mut args.hwdec, pipe_reader.is_some())?
    } else {
        crop
    };
    #[cfg(feature = "dsv2")]
    if args.encoder == Dsv2 && (inf.width - crop.1 * 2) * (inf.height - crop.0 * 2) >= 1 << 24 {
        return Err("dsv2 codes less than 4096x4096 pixels".into());
    }
    let planar = tq || matches!(args.encoder, Dsv2 | Ffv1);
    args.dec_strat = Some(get_dec_strat(&inf, crop, args.hwdec, planar));

    let prior_secs = done.map_or(0, |(_, secs)| secs);
    init_elapsed(prior_secs);
    let enc_start = Mono::now();
    enc_all::<S>(&chnks, &inf, &args, &args.inp, &work_dir, pipe_reader);
    let enc_time = enc_start.elapsed() + Durat::from_secs(prior_secs);

    let au_tracks = if let Some(ref au_spec) = args.au {
        acq_au(au_spec, &args, &inf, &work_dir)?
    } else {
        Vec::new()
    };

    let out_sz = merge_out(
        &args,
        &work_dir.join("encode"),
        &inf,
        &au_tracks,
        crop,
        vary,
    )?;

    for t in &au_tracks {
        _ = rm_file(&t.1);
    }

    print_sum(&args, &inf, &chnks, crop, enc_time, out_sz);
    rm_dir_all(&work_dir)?;
    Ok(())
}

fn print_sum(
    args: &Args,
    inf: &VidInf,
    chnks: &[Chunk],
    crop: (u32, u32),
    enc_time: Durat,
    out_sz: u64,
) {
    let tot_frames: usize = chnks.iter().map(|c| c.end - c.start).sum();
    let inp_sz = if inf.raw == 0 {
        vid_bytes(&args.inp, args.ranges.as_deref(), tot_frames)
    } else {
        (tot_frames * inf.raw) as u64
    };

    print!("\x1b[?25h\x1b[?1049l");
    _ = stdout().flush();
    let durat = tot_frames as f32 * inf.fps_den as f32 / inf.fps_num as f32;
    let inp_br = inp_sz as f32 * 8.0 / durat / 1000.0;
    let out_br = out_sz as f32 * 8.0 / durat / 1000.0;
    let change = ((out_sz as f32 / inp_sz as f32) - 1.0) * 100.0;

    let fmt_sz = |b: u64| {
        if b >= 1_000_000_000 {
            format!("{:.2} GB", b as f32 / 1_000_000_000.0)
        } else if b >= 1_000_000 {
            format!("{:.2} MB", b as f32 / 1_000_000.0)
        } else {
            format!("{} KB", b / 1_000)
        }
    };

    let arrow = if change < 0.0 {
        "\u{f06c0}"
    } else {
        "\u{f06c3}"
    };
    let change_color = if change < 0.0 { G } else { R };
    let fps_rate = inf.fps_num as f32 / inf.fps_den as f32;
    let enc_spd = tot_frames as f32 / enc_time.as_secs_f32();
    let enc_secs = enc_time.as_secs();
    let (eh, em, es) = (enc_secs / 3600, (enc_secs % 3600) / 60, enc_secs % 60);
    let dur_secs = durat as u64;
    let (dh, dm, ds) = (dur_secs / 3600, (dur_secs % 3600) / 60, dur_secs % 60);
    let (final_width, final_height) = (inf.width - crop.1 * 2, inf.height - crop.0 * 2);

    println!(
        "\n{P}┏━━━━━━━━━━━┳━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┓\n\
{P}┃ {G}  {Y}DONE   {P}┃ {R}{:<30.30} {G} {G}{:<30.30} {P}┃\n\
{P}┣━━━━━━━━━━━╋━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┫\n\
{P}┃ {Y}Size      {P}┃ {R}{:<98} {P}┃\n\
{P}┣━━━━━━━━━━━╋━━━━━━━━━━━┳━━━━━━━━━━━━┳━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┫\n\
{P}┃ {Y}Video     {P}┃ {W}{:>4}x{:<4} {P}┃ {B}{:.3} fps {P}┃ {W}{:02}{C}:{W}{:02}{C}:{W}{:02}{:<30} {P}┃\n\
{P}┣━━━━━━━━━━━╋━━━━━━━━━━━┻━━━━━━━━━━━━┻━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┫\n\
{P}┃ {Y}Time      {P}┃ {W}{:02}{C}:{W}{:02}{C}:{W}{:02} {B}@ {:>6.2} fps{:<42} {P}┃\n\
{P}┗━━━━━━━━━━━┻━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┛{N}",
        unsafe { args.inp.file_name().unwrap_unchecked() }.to_string_lossy(),
        unsafe { args.out.file_name().unwrap_unchecked() }.to_string_lossy(),
        format!(
            "{} {C}({:.0} kb/s) {G} {G}{} {C}({:.0} kb/s) {}{} {:.2}%",
            fmt_sz(inp_sz),
            inp_br,
            fmt_sz(out_sz),
            out_br,
            change_color,
            arrow,
            change.abs()
        ),
        final_width,
        final_height,
        fps_rate,
        dh,
        dm,
        ds,
        "",
        eh,
        em,
        es,
        enc_spd,
        ""
    );
}

fn run() -> Result<(), Xerr> {
    let args = match parse_args() {
        Ok(a) => a,
        Err(Help) => return Ok(()),
        Err(e) => return Err(e),
    };

    #[cfg(any(not(target_os = "linux"), test))]
    {
        let out = args.out.clone();
        set_hook(Box::new(move |panic_info| {
            print!("\x1b[?25h\x1b[?1049l");
            _ = stdout().flush();
            eprint(format_args!("{panic_info}"));
            eprint(format_args!("{}, FAIL", out.display()));
        }));
    }

    let h: usize = unsafe { transmute_copy(&(exit_restore as extern "C" fn(i32))) };
    signals(h);

    #[cfg(xav_pgo)]
    if let Some(ref au) = args.au {
        return pgo::audio(au, &args.inp, &args.out);
    }
    #[cfg(xav_pgo)]
    let args = pgo::fit(args)?;
    let r = if args.scale != 0 {
        main_with_args::<true>(&args)
    } else {
        main_with_args::<false>(&args)
    };
    if let Err(e) = r {
        print!("\x1b[?1049l");
        _ = stdout().flush();
        fatal(format_args!("{e}\n{}, FAIL", args.out.display()));
    }

    restore();
    #[cfg(xav_pgo)]
    {
        unsafe extern "C" {
            fn __llvm_profile_write_file() -> i32;
        }
        unsafe { __llvm_profile_write_file() };
    }
    exit(0)
}

#[cfg(all(target_os = "linux", not(test)))]
static ARGS: OnceLock<Vec<String>> = OnceLock::new();

#[cfg(all(target_os = "linux", not(test)))]
fn env_args() -> impl Iterator<Item = String> {
    unsafe { ARGS.get().unwrap_unchecked() }.iter().cloned()
}

#[cfg(all(target_os = "linux", not(test)))]
#[unsafe(no_mangle)]
extern "C" fn main(argc: i32, argv: *const *const u8) -> i32 {
    let mut v = Vec::with_capacity(argc as usize);
    for i in 0..argc as usize {
        v.push(
            unsafe { CStr::from_ptr((*argv.add(i)).cast()) }
                .to_string_lossy()
                .into_owned(),
        );
    }
    _ = ARGS.set(v);
    match run() {
        Ok(()) => 0,
        Err(e) => {
            eprint(format_args!("{e}"));
            1
        }
    }
}

#[cfg(any(not(target_os = "linux"), test))]
fn main() -> Result<(), Xerr> {
    #[cfg(windows)]
    plat::vt();
    run()
}
