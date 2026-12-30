use std::{env, error::Error, fs, path::Path, process::Command, slice};

const SYS_PATHS: [&str; 6] = [
    "/usr/lib64",
    "/usr/lib",
    "/usr/local/lib64",
    "/usr/local/lib",
    "/lib64",
    "/lib",
];

fn fd_static_libs(primary_paths: &[String], lib_name: &str) {
    for path in primary_paths
        .iter()
        .map(String::as_str)
        .chain(SYS_PATHS.iter().copied())
    {
        if Path::new(&format!("{path}/{lib_name}")).exists() {
            println!("cargo:rustc-link-search=native={path}");
            return;
        }
    }
}

fn lib(name: &str) -> String {
    if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        format!("{name}.lib")
    } else {
        format!("lib{name}.a")
    }
}

// nasm-rs knows lib.exe for msvc host
fn nasm() -> nasm_rs::Build {
    let mut b = nasm_rs::Build::new();
    if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        b.archiver("llvm-lib");
        b.archiver_is_msvc(true);
    }
    b
}

fn git(dir: &str, args: &[&str]) -> String {
    Command::new("git")
        .args(["-C", dir])
        .args(args)
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map_or_else(String::new, |o| {
            String::from_utf8_lossy(&o.stdout).trim().to_owned()
        })
}

fn field(path: &str, key: &str) -> Option<String> {
    let t = fs::read_to_string(path).ok()?;
    t.lines()
        .find_map(|l| l.trim_start().strip_prefix(key))
        .and_then(|r| {
            r.split([' ', '\t', '\'', '"', ',', ')'])
                .find(|s| !s.is_empty())
        })
        .map(str::to_owned)
}

fn stamp(var: &str, ver: Option<String>, dir: &str) {
    let v = ver.unwrap_or_default();
    let h = git(dir, &["rev-parse", "--short", "HEAD"]);
    println!(
        "cargo:rustc-env=XAV_V_{var}={}{}{h}",
        if v.is_empty() { "unknown" } else { v.as_str() },
        if h.is_empty() { "" } else { "-" }
    );
    println!(
        "cargo:rustc-env=XAV_D_{var}={}",
        git(dir, &["log", "-1", "--format=%cs"])
    );
    for f in ["HEAD", "logs/HEAD"] {
        let p = format!("{dir}/.git/{f}");
        if Path::new(&p).exists() {
            println!("cargo:rerun-if-changed={p}");
        }
    }
}

fn triple(path: &str, key: &str, parts: [&str; 3]) -> Option<String> {
    let p = |k: &str| field(path, &format!("{key}{k}"));
    match (p(parts[0]), p(parts[1]), p(parts[2])) {
        (Some(a), Some(b), Some(c)) => Some(format!("{a}.{b}.{c}")),
        _ => None,
    }
}

#[cfg(all(feature = "vship", not(windows)))]
fn mesa() -> Option<String> {
    [
        "/usr/lib64/pkgconfig/dri.pc",
        "/usr/lib/pkgconfig/dri.pc",
        "/usr/share/pkgconfig/dri.pc",
    ]
    .iter()
    .find_map(|p| field(p, "Version:"))
    .or_else(|| {
        Command::new("pkg-config")
            .args(["--modversion", "dri"])
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
            .filter(|s| !s.is_empty())
    })
}

#[cfg(all(feature = "vship", windows))]
fn gpu() -> String {
    let out = Command::new("powershell")
        .args([
            "-NoProfile",
            "-Command",
            "Get-CimInstance Win32_VideoController | % { $_.PNPDeviceID + ' ' + $_.DriverVersion }",
        ])
        .output()
        .ok()
        .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
        .unwrap_or_default();
    for (id, name) in [
        ("VEN_10DE", "NVIDIA"),
        ("VEN_1002", "AMD"),
        ("VEN_8086", "Intel"),
    ] {
        if let Some(l) = out.lines().find(|l| l.contains(id)) {
            return format!("{name} {}", l.rsplit(' ').next().unwrap_or_default().trim());
        }
    }
    "unknown".to_owned()
}

#[cfg(all(feature = "vship", not(windows)))]
fn gpu() -> String {
    let ids: Vec<String> = fs::read_dir("/sys/class/drm")
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| fs::read_to_string(e.path().join("device/vendor")).ok())
        .map(|v| v.trim().to_owned())
        .collect();
    for (id, name) in [("0x10de", "NVIDIA"), ("0x1002", "AMD"), ("0x8086", "Intel")] {
        if ids.iter().any(|v| v.as_str() == id) {
            return if id == "0x10de" {
                fs::read_to_string("/sys/module/nvidia/version")
                    .map_or_else(|_| name.to_owned(), |v| format!("{name} {}", v.trim()))
            } else {
                mesa().map_or_else(|| name.to_owned(), |m| format!("{name} Mesa {m}"))
            };
        }
    }
    "unknown".to_owned()
}

#[cfg(feature = "vvenc")]
const VVENC_LAYOUT: &str = r#"#include <cstddef>
#include "vvenc/vvencCfg.h"
static_assert(sizeof(vvenc_config)==CFG_SIZE,"");
static_assert(offsetof(vvenc_config,m_SourceWidth)==0,"");
static_assert(offsetof(vvenc_config,m_SourceHeight)==4,"");
static_assert(offsetof(vvenc_config,m_FrameRate)==8,"");
static_assert(offsetof(vvenc_config,m_FrameScale)==12,"");
static_assert(offsetof(vvenc_config,m_TicksPerSecond)==16,"");
static_assert(offsetof(vvenc_config,m_framesToBeEncoded)==20,"");
static_assert(offsetof(vvenc_config,m_inputBitDepth)==24,"");
static_assert(offsetof(vvenc_config,m_numThreads)==32,"");
static_assert(offsetof(vvenc_config,m_QP)==36,"");
"#;

#[cfg(feature = "vvenc")]
fn check_vvenc_layout(dir: &str) -> Result<(), Box<dyn Error + Send + Sync>> {
    let hdr = format!("{dir}/include/vvenc/vvencCfg.h");
    println!("cargo:rerun-if-changed={hdr}");
    println!("cargo:rerun-if-changed=src/vvenc.rs");
    let sz = field("src/vvenc.rs", "pub const VVENC_CFG_SIZE: usize =")
        .ok_or("src/vvenc.rs: VVENC_CFG_SIZE not found")?;
    let src = VVENC_LAYOUT.replace("CFG_SIZE", sz.trim_end_matches(';'));
    Command::new("clang++")
        .args(["-std=c++20", "-fsyntax-only"])
        .arg(format!("-I{dir}/include"))
        .arg(&src_file("vvenc_layout.cpp", &src)?)
        .status()
        .is_ok_and(|s| s.success())
        .then_some(())
        .ok_or_else(|| "vvenc_config layout changed: update src/vvenc.rs".into())
}

#[cfg(feature = "x265")]
const X265_LAYOUT: &str = r#"#include <cstddef>
#include "x265.h"
static_assert(sizeof(x265_param)==PARAM_SIZE,"");
static_assert(sizeof(x265_picture)==PIC_SIZE,"");
static_assert(offsetof(x265_param,totalFrames)==OFF_TOTAL_FRAMES,"");
static_assert(offsetof(x265_param,rc.rfConstant)==OFF_RF_CONSTANT,"");
static_assert(offsetof(x265_param,sourceBitDepth)==OFF_SOURCE_BIT_DEPTH,"");
static_assert(offsetof(x265_picture,planes)==32,"");
static_assert(offsetof(x265_picture,stride)==64,"");
static_assert(offsetof(x265_picture,bitDepth)==80,"");
static_assert(offsetof(x265_picture,forceqp)==96,"");
static_assert(offsetof(x265_picture,analysisData)==104,"");
static_assert(sizeof(x265_nal)==16,"");
"#;

#[cfg(feature = "x265")]
fn check_x265_layout(dir: &str, build: &str) -> Result<(), Box<dyn Error + Send + Sync>> {
    println!("cargo:rerun-if-changed={dir}/source/x265.h");
    println!("cargo:rerun-if-changed=src/x265.rs");
    let mut src = X265_LAYOUT.to_owned();
    for k in [
        "PARAM_SIZE",
        "PIC_SIZE",
        "OFF_TOTAL_FRAMES",
        "OFF_RF_CONSTANT",
        "OFF_SOURCE_BIT_DEPTH",
    ] {
        let key = format!("pub const X265_{k}: usize =");
        let v = field("src/x265.rs", &key)
            .or_else(|| field("src/x265.rs", &format!("pub const {k}: usize =")))
            .ok_or_else(|| format!("src/x265.rs: {k} not found"))?;
        src = src.replace(k, v.trim_end_matches(';'));
    }
    Command::new("clang++")
        .args(["-std=c++20", "-fsyntax-only"])
        .arg(format!("-I{dir}/source"))
        .arg(format!("-I{build}"))
        .arg(&src_file("x265_layout.cpp", &src)?)
        .status()
        .is_ok_and(|s| s.success())
        .then_some(())
        .ok_or_else(|| "x265 public struct layout changed: update src/x265.rs".into())
}

#[cfg(feature = "x264")]
const X264_LAYOUT: &str = r#"#include <stdint.h>
#include <stddef.h>
#include "x264.h"
_Static_assert(sizeof(x264_param_t)==PARAM_SIZE,"");
_Static_assert(sizeof(x264_picture_t)==PIC_SIZE,"");
_Static_assert(offsetof(x264_param_t,i_width)==OFF_WIDTH,"");
_Static_assert(offsetof(x264_param_t,i_height)==OFF_WIDTH+4,"");
_Static_assert(offsetof(x264_param_t,i_frame_total)==OFF_FRAME_TOTAL,"");
_Static_assert(offsetof(x264_param_t,i_log_level)==OFF_LOG_LEVEL,"");
_Static_assert(offsetof(x264_param_t,rc.f_rf_constant)==OFF_RF_CONSTANT,"");
_Static_assert(offsetof(x264_picture_t,i_pts)==16,"");
_Static_assert(offsetof(x264_picture_t,img.i_csp)==40,"");
_Static_assert(offsetof(x264_picture_t,img.i_stride)==48,"");
_Static_assert(offsetof(x264_picture_t,img.plane)==64,"");
_Static_assert(offsetof(x264_picture_t,prop)==96,"");
_Static_assert(sizeof(x264_nal_t)==40,"");
_Static_assert(offsetof(x264_nal_t,p_payload)==24,"");
_Static_assert(X264_CSP_I420==2,"");
_Static_assert(X264_CSP_HIGH_DEPTH==0x2000,"");
_Static_assert(X264_LOG_WARNING==1,"");
"#;

#[cfg(feature = "x264")]
fn check_x264_layout(dir: &str) -> Result<(), Box<dyn Error + Send + Sync>> {
    println!("cargo:rerun-if-changed={dir}/x264.h");
    println!("cargo:rerun-if-changed=src/x264.rs");
    let mut src = X264_LAYOUT.to_owned();
    for k in [
        "PARAM_SIZE",
        "PIC_SIZE",
        "OFF_WIDTH",
        "OFF_FRAME_TOTAL",
        "OFF_LOG_LEVEL",
        "OFF_RF_CONSTANT",
    ] {
        let key = format!("pub const X264_{k}: usize =");
        let v = field("src/x264.rs", &key)
            .or_else(|| field("src/x264.rs", &format!("pub const {k}: usize =")))
            .ok_or_else(|| format!("src/x264.rs: {k} not found"))?;
        src = src.replace(k, v.trim_end_matches(';'));
    }
    Command::new("clang")
        .args(["-std=c11", "-fsyntax-only"])
        .arg(format!("-I{dir}"))
        .arg(&src_file("x264_layout.c", &src)?)
        .status()
        .is_ok_and(|s| s.success())
        .then_some(())
        .ok_or_else(|| "x264 public struct layout changed: update src/x264.rs".into())
}

#[cfg(feature = "avm")]
const AVM_LAYOUT: &str = r#"#include <stddef.h>
#include "avm/avm_encoder.h"
#include "avm/avmcx.h"
_Static_assert(sizeof(avm_codec_enc_cfg_t)==CFG_SIZE,"");
_Static_assert(offsetof(avm_codec_enc_cfg_t,g_limit)==20,"");
_Static_assert(offsetof(avm_codec_enc_cfg_t,g_timebase)==40,"");
_Static_assert(offsetof(avm_codec_enc_cfg_t,g_lag_in_frames)==56,"");
_Static_assert(offsetof(avm_codec_enc_cfg_t,rc_end_usage)==OFF_END_USAGE,"");
_Static_assert(offsetof(avm_codec_enc_cfg_t,kf_mode)==OFF_KF_MODE,"");
_Static_assert(offsetof(avm_codec_enc_cfg_t,enable_tcq)==OFF_TCQ,"");
_Static_assert(offsetof(avm_codec_enc_cfg_t,enable_lcr)==OFF_TCQ+4,"");
_Static_assert(AVM_Q==3,"");
_Static_assert(AVM_KF_DISABLED==0,"");
_Static_assert(AV2E_SET_COLOR_PRIMARIES==45,"");
_Static_assert(AV2E_SET_TRANSFER_CHARACTERISTICS==46,"");
_Static_assert(AV2E_SET_MATRIX_COEFFICIENTS==47,"");
_Static_assert(AV2E_SET_CHROMA_SAMPLE_POSITION==48,"");
_Static_assert(AV2E_SET_COLOR_RANGE==52,"");
_Static_assert(AVME_SET_QP==25,"");
"#;

#[cfg(feature = "avm")]
fn check_avm_layout(dir: &str) -> Result<(), Box<dyn Error + Send + Sync>> {
    println!("cargo:rerun-if-changed={dir}/avm/avm_encoder.h");
    println!("cargo:rerun-if-changed={dir}/avm/avmcx.h");
    println!("cargo:rerun-if-changed=src/avm.rs");
    let mut src = AVM_LAYOUT.to_owned();
    for (k, key) in [
        ("CFG_SIZE", "pub const AVM_CFG_SIZE: usize ="),
        ("OFF_END_USAGE", "const AVM_OFF_END_USAGE: usize ="),
        ("OFF_KF_MODE", "const AVM_OFF_KF_MODE: usize ="),
        ("OFF_TCQ", "const AVM_OFF_TCQ: usize ="),
    ] {
        let v = field("src/avm.rs", key).ok_or_else(|| format!("src/avm.rs: {k} not found"))?;
        src = src.replace(k, v.trim_end_matches(';'));
    }
    Command::new("clang")
        .args(["-std=c11", "-fsyntax-only"])
        .arg(format!("-I{dir}"))
        .arg(&src_file("avm_layout.c", &src)?)
        .status()
        .is_ok_and(|s| s.success())
        .then_some(())
        .ok_or_else(|| "avm public struct layout changed: update src/avm.rs".into())
}

#[cfg(feature = "svtav2")]
const SVT2_LAYOUT: &str = r#"#include <stddef.h>
#include "svt_av2_enc.h"
_Static_assert(sizeof(SvtAv2EncConfiguration)==CFG_SIZE,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,intra_period_length)==4,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,source_width)==20,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,source_height)==24,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,frame_rate_numerator)==36,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,frame_rate_denominator)==40,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,encoder_bit_depth)==44,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,encoder_color_format)==48,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,profile)==52,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,color_primaries)==OFF_COLOR_PRIMARIES,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,transfer_characteristics)==OFF_COLOR_PRIMARIES+4,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,matrix_coefficients)==OFF_COLOR_PRIMARIES+8,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,color_range)==OFF_COLOR_PRIMARIES+12,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,mastering_display)==OFF_COLOR_PRIMARIES+16,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,content_light_level)==OFF_COLOR_PRIMARIES+40,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,chroma_sample_position)==OFF_COLOR_PRIMARIES+44,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,rate_control_mode)==OFF_COLOR_PRIMARIES+48,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,qp)==OFF_QP,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,scene_change_detection)==OFF_SCD,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,screen_content_mode)==OFF_SCD+20,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,aq_mode)==OFF_SCD+24,"");
_Static_assert(offsetof(SvtAv2EncConfiguration,level_of_parallelism)==OFF_LP,"");
_Static_assert(sizeof(SvtBufferHeaderType)==144,"");
_Static_assert(offsetof(SvtBufferHeaderType,p_buffer)==8,"");
_Static_assert(offsetof(SvtBufferHeaderType,n_filled_len)==16,"");
_Static_assert(offsetof(SvtBufferHeaderType,n_alloc_len)==20,"");
_Static_assert(offsetof(SvtBufferHeaderType,pts)==56,"");
_Static_assert(offsetof(SvtBufferHeaderType,flags)==104,"");
_Static_assert(sizeof(SvtIOFormat)==40,"");
_Static_assert(SVT_BUFFERFLAG_EOS==1,"");
_Static_assert(SVT_BUFFERFLAG_IMPLICIT_FRAME==0x10,"");
_Static_assert(SVT_ErrorNone==0,"");
_Static_assert((int)SVT_NoErrorEmptyQueue==(int)0x80002033,"");
"#;

// svt-av2 changes its public struct with no abi bump
#[cfg(feature = "svtav2")]
fn check_svt2_layout(dir: &str) -> Result<(), Box<dyn Error + Send + Sync>> {
    println!("cargo:rerun-if-changed={dir}/Source/API/svt_av2_enc.h");
    println!("cargo:rerun-if-changed={dir}/Source/API/svt_av2.h");
    println!("cargo:rerun-if-changed=src/svt2.rs");
    let mut src = SVT2_LAYOUT.to_owned();
    for (k, key) in [
        ("CFG_SIZE", "pub const SVT2_CFG_SIZE: usize ="),
        (
            "OFF_COLOR_PRIMARIES",
            "const SVT2_OFF_COLOR_PRIMARIES: usize =",
        ),
        ("OFF_QP", "const SVT2_OFF_QP: usize ="),
        ("OFF_SCD", "const SVT2_OFF_SCD: usize ="),
        ("OFF_LP", "const SVT2_OFF_LP: usize ="),
    ] {
        let v = field("src/svt2.rs", key).ok_or_else(|| format!("src/svt2.rs: {k} not found"))?;
        src = src.replace(k, v.trim_end_matches(';'));
    }
    Command::new("clang")
        .args(["-std=c11", "-fsyntax-only", "-DARCH_X86_64"])
        .arg(format!("-I{dir}/Source/API"))
        .arg(&src_file("svt2_layout.c", &src)?)
        .status()
        .is_ok_and(|s| s.success())
        .then_some(())
        .ok_or_else(|| "svt-av2 public struct layout changed: update src/svt2.rs".into())
}

#[cfg(all(feature = "vship", any(feature = "avm", feature = "svtav2")))]
const DAV2D_LAYOUT: &str = r#"#include <stddef.h>
#include "dav2d/dav2d.h"
_Static_assert(sizeof(Dav2dSettings)==SETTINGS_SIZE,"");
_Static_assert(offsetof(Dav2dSettings,allocator)==24,"");
_Static_assert(sizeof(Dav2dPicture)==PICTURE_SIZE,"");
_Static_assert(offsetof(Dav2dPicture,data)==16,"");
_Static_assert(offsetof(Dav2dPicture,stride)==40,"");
_Static_assert(offsetof(Dav2dPicture,allocator_data)==296,"");
"#;

#[cfg(all(feature = "vship", any(feature = "avm", feature = "svtav2")))]
fn check_dav2d_layout(dir: &str) -> Result<(), Box<dyn Error + Send + Sync>> {
    println!("cargo:rerun-if-changed={dir}/install/include/dav2d/dav2d.h");
    println!("cargo:rerun-if-changed={dir}/install/include/dav2d/picture.h");
    println!("cargo:rerun-if-changed=src/dav2d.rs");
    let mut src = DAV2D_LAYOUT.to_owned();
    for (k, key) in [
        ("SETTINGS_SIZE", "pub const DAV2D_SETTINGS_SIZE: usize ="),
        ("PICTURE_SIZE", "pub const DAV2D_PICTURE_SIZE: usize ="),
    ] {
        let v = field("src/dav2d.rs", key).ok_or_else(|| format!("src/dav2d.rs: {k} not found"))?;
        src = src.replace(k, v.trim_end_matches(';'));
    }
    Command::new("clang")
        .args(["-std=c11", "-fsyntax-only"])
        .arg(format!("-I{dir}/install/include"))
        .arg(&src_file("dav2d_layout.c", &src)?)
        .status()
        .is_ok_and(|s| s.success())
        .then_some(())
        .ok_or_else(|| "dav2d public struct layout changed: update src/dav2d.rs".into())
}

#[cfg(feature = "dsv2")]
const DSV2_LAYOUT: &str = r#"#include <stddef.h>
#include "dsv_encoder.h"
#include "dsv_decoder.h"
#define AT(T,f,n) _Static_assert(offsetof(T,f)==n,"")
_Static_assert(sizeof(DSV_ENCODER)==ENC_SIZE,"");
AT(DSV_ENCODER,quality,0);
AT(DSV_ENCODER,effort,4);
AT(DSV_ENCODER,gop,8);
AT(DSV_ENCODER,do_adaptive_obmc,12);
AT(DSV_ENCODER,do_chroma_me,16);
AT(DSV_ENCODER,do_scd,20);
AT(DSV_ENCODER,do_temporal_aq,24);
AT(DSV_ENCODER,do_psy,28);
AT(DSV_ENCODER,do_dark_boost,32);
AT(DSV_ENCODER,do_intra_filter,36);
AT(DSV_ENCODER,do_inter_filter,40);
AT(DSV_ENCODER,skip_block_thresh,44);
AT(DSV_ENCODER,block_size_override_x,48);
AT(DSV_ENCODER,block_size_override_y,52);
AT(DSV_ENCODER,min_quality,84);
AT(DSV_ENCODER,max_quality,88);
AT(DSV_ENCODER,min_I_frame_quality,92);
AT(DSV_ENCODER,max_I_frame_quality,96);
AT(DSV_ENCODER,stable_refresh,112);
AT(DSV_ENCODER,pyramid_levels,116);
AT(DSV_ENCODER,vidmeta,OFF_META);
_Static_assert(sizeof(DSV_META)==40,"");
AT(DSV_META,subsamp,8);
AT(DSV_META,aspect_num,20);
AT(DSV_META,filter_strength,28);
AT(DSV_META,reserved,32);
AT(DSV_META,colorspace,36);
_Static_assert(sizeof(DSV_BUF)==16,"");
_Static_assert(sizeof(DSV_DECODER)==DEC_SIZE,"");
AT(DSV_FRAME,planes,8);
_Static_assert(sizeof(DSV_PLANE)==32,"");
AT(DSV_PLANE,stride,16);
_Static_assert(DSV_SUBSAMP_420==5,"");
_Static_assert(DSV_PACKET_NEXT_OFFSET==10,"");
"#;

#[cfg(feature = "dsv2")]
fn check_dsv2_layout(dir: &str) -> Result<(), Box<dyn Error + Send + Sync>> {
    println!("cargo:rerun-if-changed={dir}/src/dsv.h");
    println!("cargo:rerun-if-changed={dir}/src/dsv_encoder.h");
    println!("cargo:rerun-if-changed=src/dsv2.rs");
    let mut src = DSV2_LAYOUT.to_owned();
    for (k, key) in [
        ("ENC_SIZE", "pub const DSV2_ENC_SIZE: usize ="),
        ("OFF_META", "pub const DSV2_OFF_META: usize ="),
        ("DEC_SIZE", "const DSV2_DEC_SIZE: usize ="),
    ] {
        let v = field("src/dsv2.rs", key).ok_or_else(|| format!("src/dsv2.rs: {k} not found"))?;
        src = src.replace(k, v.trim_end_matches(';'));
    }
    Command::new("clang")
        .args(["-std=c11", "-fsyntax-only"])
        .arg(format!("-I{dir}/src"))
        .arg(&src_file("dsv2_layout.c", &src)?)
        .status()
        .is_ok_and(|s| s.success())
        .then_some(())
        .ok_or_else(|| "dsv2 public struct layout changed: update src/dsv2.rs".into())
}

#[cfg(all(feature = "vship", any(feature = "x264", feature = "x265")))]
const FFMPEG_LAYOUT: &str = r#"#include <stddef.h>
#include <libavcodec/avcodec.h>
#define AT(T,f,n) _Static_assert(offsetof(T,f)==n,"")
AT(AVCodecContext,opaque,OPAQUE_OFFSET);
AT(AVCodecContext,get_buffer2,GET_BUFFER_OFFSET);
AT(AVFrame,linesize,64);
AT(AVFrame,extended_data,96);
AT(AVFrame,buf,184);
"#;

#[cfg(all(feature = "vship", any(feature = "x264", feature = "x265")))]
fn check_ffmpeg_layout(dir: &str) -> Result<(), Box<dyn Error + Send + Sync>> {
    println!("cargo:rerun-if-changed=src/source.rs");
    let mut src = FFMPEG_LAYOUT.to_owned();
    for k in ["OPAQUE_OFFSET", "GET_BUFFER_OFFSET"] {
        let v = field("src/source.rs", &format!("const {k}: usize ="))
            .ok_or_else(|| format!("src/source.rs: {k} not found"))?;
        src = src.replace(k, v.trim_end_matches(';'));
    }
    Command::new("clang")
        .args(["-std=c11", "-fsyntax-only"])
        .arg(format!("-I{dir}/install/include"))
        .arg(&src_file("ffmpeg_layout.c", &src)?)
        .status()
        .is_ok_and(|s| s.success())
        .then_some(())
        .ok_or_else(|| "ffmpeg public struct layout changed: update src/source.rs".into())
}

fn src_file(name: &str, src: &str) -> Result<String, Box<dyn Error + Send + Sync>> {
    let probe = format!("{}/{name}", env::var("OUT_DIR")?);
    fs::write(&probe, src)?;
    Ok(probe)
}

fn stamp_versions(home: &str) -> Result<(), Box<dyn Error + Send + Sync>> {
    let src = format!("{home}/.local/src");

    stamp(
        "XAV",
        env::var("CARGO_PKG_VERSION").ok(),
        &env::var("CARGO_MANIFEST_DIR")?,
    );

    let svt = format!("{src}/SVT-AV1");
    let url = git(&svt, &["remote", "get-url", "origin"]);
    let base = url
        .rsplit('/')
        .next()
        .unwrap_or_default()
        .trim_end_matches(".git");
    let fork = base
        .strip_prefix("SVT-AV1-")
        .or_else(|| base.strip_prefix("svt-av1-"))
        .map_or_else(String::new, |f| format!("-{f}"));
    stamp(
        "SVT",
        triple(
            &format!("{svt}/Source/API/EbSvtAv1.h"),
            "#define SVT_AV1_VERSION_",
            ["MAJOR", "MINOR", "PATCHLEVEL"],
        )
        .map(|v| v + &fork),
        &svt,
    );

    let dav1d = format!("{src}/dav1d");
    stamp(
        "DAV1D",
        field(&format!("{dav1d}/meson.build"), "version:"),
        &dav1d,
    );

    #[cfg(feature = "svtav2")]
    {
        let svt2 = format!("{src}/SVT-AV2");
        stamp(
            "SVT2",
            triple(
                &format!("{svt2}/Source/API/svt_av2.h"),
                "#define SVT_AV2_VERSION_",
                ["MAJOR", "MINOR", "PATCHLEVEL"],
            ),
            &svt2,
        );
        check_svt2_layout(&svt2)?;
    }

    #[cfg(all(feature = "vship", any(feature = "avm", feature = "svtav2")))]
    {
        let dav2d = format!("{src}/dav2d");
        stamp(
            "DAV2D",
            field(&format!("{dav2d}/meson.build"), "version:"),
            &dav2d,
        );
        check_dav2d_layout(&dav2d)?;
    }

    #[cfg(feature = "avm")]
    {
        let avm = format!("{src}/avm");
        stamp(
            "AVM",
            field(
                &format!("{avm}/build/config/avm_version.h"),
                "#define VERSION_STRING_NOSP",
            )
            .map(|v| v.trim_start_matches('v').to_owned()),
            &avm,
        );
        check_avm_layout(&avm)?;
    }

    #[cfg(feature = "vvenc")]
    {
        let vvenc = format!("{src}/vvenc");
        stamp(
            "VVENC",
            field(&format!("{vvenc}/CMakeLists.txt"), "project( vvenc VERSION"),
            &vvenc,
        );
        check_vvenc_layout(&vvenc)?;

        #[cfg(feature = "vship")]
        {
            let vvdec = format!("{src}/vvdec");
            stamp(
                "VVDEC",
                field(&format!("{vvdec}/CMakeLists.txt"), "project( vvdec VERSION"),
                &vvdec,
            );
        }
    }

    #[cfg(feature = "x265")]
    {
        let x265 = format!("{src}/x265_git");
        stamp(
            "X265",
            field(&format!("{x265}/x265Version.txt"), "releasetag:"),
            &x265,
        );
        check_x265_layout(&x265, &format!("{x265}/source/build-xav"))?;
    }

    #[cfg(feature = "x264")]
    {
        let x264 = format!("{src}/x264");
        stamp(
            "X264",
            field(&format!("{x264}/x264.h"), "#define X264_BUILD"),
            &x264,
        );
        check_x264_layout(&x264)?;
    }

    #[cfg(feature = "dsv2")]
    {
        let dsv2 = format!("{src}/Digital-Subband-Video-2");
        stamp(
            "DSV2",
            field(&format!("{dsv2}/src/dsv.h"), "#define DSV_VERSION_MINOR")
                .map(|v| format!("2.{v}")),
            &dsv2,
        );
        check_dsv2_layout(&dsv2)?;
    }

    #[cfg(feature = "vship")]
    {
        let vship = format!("{src}/Vship");
        stamp(
            "VSHIP",
            triple(
                &format!("{vship}/Makefile"),
                "VSHIP_VERSION_",
                ["MAJOR=", "MINOR=", "MINORMINOR="],
            ),
            &vship,
        );

        let vk = format!("{src}/vulkan/Vulkan-Loader");
        stamp(
            "VULKAN",
            field(
                &format!("{vk}/CMakeLists.txt"),
                "project(VULKAN_LOADER VERSION",
            ),
            &vk,
        );

        println!("cargo:rustc-env=XAV_V_GPU={}", gpu());
    }

    Ok(())
}

const LDS: &str = "SECTIONS { .tpad : { *(.plt) *(.iplt) *(.tpad) __xav_tlen = ALIGN(0x200000) - \
                   __executable_start; . = ALIGN(0x200000) + (ABSOLUTE(.) & 0x1fffff); } } INSERT \
                   AFTER .fini;\nSECTIONS { .bx : { *libxavds2.a:*(.bss) *libxavgn.a:*(.bss) } \
                   .tx : { *(.txa) *libxavds2.a:*(.text .rodata) *(.text.*7enc_allKb1_* \
                   .text.*6enc_tqKb1_* .text.*12spawn_tq_decKb1_* .text.*3xav4scal* \
                   .text.*xav_ds2*) *libxavds2.a:*(.rofr) *libxavpq2.a:*(.text .rodata) \
                   *libxavds2.a:*(.txg .rog) *libxavgn.a:*(.text .rodata) . = ALIGN(0x200000); } \
                   __xav_txl = SIZEOF(.tx); } INSERT AFTER .bss;\n";

fn ds2(set: &str) -> Result<(), Box<dyn Error + Send + Sync>> {
    let out = env::var("OUT_DIR")?;
    let mut b = nasm();
    b.include("asm");
    b.include(format!("asm/{set}"));
    b.include(format!("asm/{set}/ds2"));
    b.file(format!("asm/{set}/ds2/ro.asm"));
    b.file("asm/srun.asm");
    b.file(format!("asm/{set}/ds2/tab.asm"));
    b.define("PC", Some(if set == "avx512" { "384" } else { "192" }));
    if env::var("CARGO_FEATURE_VSHIP").is_ok() {
        b.define("VSHIP", None);
    }
    for m in 11..=120 {
        let f = format!("{out}/sc_{m}.asm");
        fs::write(&f, format!("%define M {m}\n%include \"scal.asm\"\n"))?;
        b.file(f);
    }
    for m in 11..=120 {
        let f = format!("{out}/ds2_{m}.asm");
        fs::write(&f, format!("%define M {m}\n%include \"ds2.asm\"\n"))?;
        b.file(f);
    }
    b.compile("xavds2")?;
    println!("cargo:rustc-link-lib=static=xavds2");
    let mut p = nasm();
    p.include("asm");
    p.include(format!("asm/{set}/pq2"));
    p.file(format!("asm/{set}/pq2/ro.asm"));
    for m in 11..=120 {
        let f = format!("{out}/pq2_{m}.asm");
        fs::write(&f, format!("%define M {m}\n%include \"pq2.asm\"\n"))?;
        p.file(f);
    }
    p.compile("xavpq2")?;
    println!("cargo:rustc-link-lib=static=xavpq2");
    let mut g = nasm();
    let gn = format!("asm/{set}/gn");
    g.include(&gn);
    let mut v = fs::read_dir(&gn)?.collect::<Result<Vec<_>, _>>()?;
    v.sort_by_key(fs::DirEntry::path);
    for e in v
        .iter()
        .filter(|e| e.path().extension().is_some_and(|x| x == "asm"))
    {
        g.file(e.path());
    }
    g.compile("xavgn")?;
    println!("cargo:rustc-link-lib=static=xavgn");
    Ok(())
}

fn build_asm() -> Result<(), Box<dyn Error + Send + Sync>> {
    if env::var("CARGO_CFG_TARGET_ARCH").as_deref() == Ok("x86_64") {
        let feats = env::var("CARGO_CFG_TARGET_FEATURE").unwrap_or_default();
        let has = |f: &str| feats.split(',').any(|x| x == f);
        let set = if has("avx512bw") {
            Some("avx512")
        } else if has("avx2") {
            Some("avx2")
        } else {
            None
        };
        if let Some(set) = set {
            let mut b = nasm();
            b.include("asm");
            b.file("asm/dec.asm");
            b.file("asm/pb.asm");
            b.file("asm/pbf.asm");
            b.file("asm/crop_detect.asm");
            for k in [
                "pack",
                "unpack",
                "conv",
                "deint_p010",
                "deint_nv12",
                "deint_nv12_10b",
                "shift_p010",
                "nal_scan",
                "fmath",
            ] {
                b.file(format!("asm/{set}/{k}.asm"));
            }
            for k in [
                "pack",
                "unpack",
                "conv",
                "deint_p010",
                "deint_nv12",
                "deint_nv12_10b",
                "shift_p010",
            ] {
                b.file(format!("asm/{set}/rem/{k}_rem.asm"));
            }
            for k in ["frame_u8", "frame_u16", "samp"] {
                b.file(format!("asm/{set}/crop/{k}.asm"));
            }
            for k in ["cost", "split", "deque", "refine", "step", "run", "feed"] {
                b.file(format!("asm/{set}/scd/{k}.asm"));
            }
            for k in ["atou", "atof", "atof2", "scan"] {
                b.file(format!("asm/{set}/atofu/{k}.asm"));
            }
            for k in ["mix", "loud"] {
                b.file(format!("asm/{set}/norm/{k}.asm"));
            }
            #[cfg(feature = "dsv2")]
            b.file(format!("asm/{set}/dsv2.asm"));
            #[cfg(feature = "ffv1")]
            {
                b.file(format!("asm/{set}/ffv1.asm"));
                b.file("asm/avx2/ffv1_count.asm");
            }
            for k in ["pchip", "fc_spline", "lerp", "bs"] {
                b.file(format!("asm/avx2/interp/{k}.asm"));
            }
            if set == "avx512" {
                b.file("asm/avx512/crc32.asm");
                b.file("asm/avx512/crc32_combine.asm");
            } else if set == "avx2" && has("vpclmulqdq") {
                b.file("asm/avx2/crc32.asm");
                b.file("asm/avx2/crc32_combine.asm");
            } else if set == "avx2" && has("pclmulqdq") {
                b.file("asm/avx2/crc32_pclmul.asm");
                b.file("asm/avx2/crc32_combine.asm");
            }
            if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
                b.file("asm/sync/sem_win.asm");
                b.file("asm/sync/ring_spsc_win.asm");
                b.file("asm/sync/ring_spmc_win.asm");
                b.file("asm/sync/ring_mpmc_win.asm");
                b.file("asm/sync/ring_mpsc_win.asm");
                b.file("asm/sync/svt_drain_win.asm");
                if env::var("CARGO_FEATURE_SVTAV2").is_ok() {
                    b.file("asm/sync/svt2_drain_win.asm");
                }
                println!("cargo:rustc-link-lib=dylib=synchronization");
            } else {
                b.file("asm/sync/sem.asm");
                if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux") {
                    b.file("asm/start.asm");
                    b.file("asm/vdso.asm");
                    b.file("asm/sync/svt_drain.asm");
                    if env::var("CARGO_FEATURE_SVTAV2").is_ok() {
                        b.file("asm/sync/svt2_drain.asm");
                    }
                    b.file("asm/sync/ring_spsc.asm");
                    b.file("asm/sync/ring_spmc.asm");
                    b.file("asm/sync/ring_mpmc.asm");
                    b.file("asm/sync/ring_mpsc.asm");
                    b.file("asm/sync/thread.asm");
                }
            }
            b.compile("xavasm")?;
            println!("cargo:rustc-link-lib=static=xavasm");
            ds2(set)?;
        }
        println!("cargo:rerun-if-changed=asm");
    }
    Ok(())
}

fn main() -> Result<(), Box<dyn Error + Send + Sync>> {
    let home = env::var("HOME").or_else(|_| env::var("USERPROFILE"))?;

    stamp_versions(&home)?;
    build_asm()?;

    println!("cargo:rerun-if-env-changed=XAV_PGO");
    println!("cargo:rustc-check-cfg=cfg(xav_pgo)");
    let pgo = env::var("XAV_PGO").ok();
    let msvc = env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("msvc");
    let stage_dir = |repo: &str, file: &str, done: &str| {
        let dir = format!("{home}/.local/src/{repo}/pgo");
        if pgo.is_some() && Path::new(&format!("{dir}/{file}")).exists() {
            dir
        } else {
            format!("{home}/.local/src/{repo}{done}")
        }
    };

    #[cfg(all(feature = "vship", any(feature = "x264", feature = "x265")))]
    check_ffmpeg_layout(&format!("{home}/.local/src/FFmpeg"))?;

    let ff = format!("{home}/.local/src/FFmpeg/install/lib");
    let ff_pgo = stage_dir("FFmpeg", &lib("avcodec"), "/install/lib");
    if ff_pgo != ff {
        // pgo stage ffmpeg all in avcodec; install/lib others empty
        println!("cargo:rustc-link-search=native={ff_pgo}");
    }
    println!("cargo:rustc-link-search=native={ff}");
    let dav1d_dir = stage_dir("dav1d", "libdav1d.a", "/install/lib");
    println!("cargo:rustc-link-search=native={dav1d_dir}");
    // not version stamped; rebuilt would not be relinked
    println!("cargo:rerun-if-changed={home}/.local/src/FFmpeg/install/lib");

    println!("cargo:rustc-link-lib=static=swresample");
    println!("cargo:rustc-link-lib=static=avformat");
    println!("cargo:rustc-link-lib=static=avcodec");
    println!("cargo:rustc-link-lib=static=avutil");
    println!("cargo:rustc-link-lib=static=dav1d");

    #[cfg(any(feature = "vship", not(feature = "cuda")))]
    {
        println!("cargo:rustc-link-search=native={home}/.local/src/vulkan/install/lib");
        println!("cargo:rustc-link-lib=static=vulkan");
        println!("cargo:rerun-if-changed={home}/.local/src/vulkan/install/lib");
    }

    let opus_dir = stage_dir("opus", &lib("opus"), "/install/lib");
    fd_static_libs(slice::from_ref(&opus_dir), &lib("opus"));
    println!("cargo:rustc-link-lib=static=opus");
    println!("cargo:rerun-if-changed={opus_dir}/{}", lib("opus"));
    let svt_dir = stage_dir("SVT-AV1", &lib("SvtAv1Enc"), "/Bin/Release");
    fd_static_libs(slice::from_ref(&svt_dir), &lib("SvtAv1Enc"));
    println!("cargo:rustc-link-lib=static=SvtAv1Enc");
    println!("cargo:rerun-if-changed={svt_dir}/{}", lib("SvtAv1Enc"));
    if let Some(stage) = pgo.as_deref() {
        println!("cargo:rustc-cfg=xav_pgo");
        println!("cargo:rerun-if-env-changed=XAV_PGO_FRAMES");
        println!("cargo:rerun-if-env-changed=XAV_PGO_RES");
        let res = env::var("XAV_PGO_RES")?;
        let (w, h) = res.split_once('x').ok_or("XAV_PGO_RES: WxH")?;
        let (n, w, h): (usize, u32, u32) =
            (env::var("XAV_PGO_FRAMES")?.parse()?, w.parse()?, h.parse()?);
        fs::write(
            format!("{}/pgo.rs", env::var("OUT_DIR")?),
            format!("const FRAMES: usize = {n};\nconst W: u32 = {w};\nconst H: u32 = {h};\n"),
        )?;
        let flag = if stage == "cs" {
            "-fcs-profile-generate"
        } else {
            "-fprofile-generate"
        };
        // profile kind (ir/cs) var comes only from flagged compiles, never lto cs passes
        let stub = format!("{}/xav_pgo.o", env::var("OUT_DIR")?);
        let mut cc = Command::new("clang");
        if msvc {
            cc.arg("--target=x86_64-pc-windows-msvc");
        }
        let c = src_file("xav_pgo.c", "")?;
        if !cc
            .args(["-O3", "-flto=full", flag, "-c", &c, "-o", &stub])
            .status()?
            .success()
        {
            return Err("pgo stub: clang failed".into());
        }
        println!("cargo:rustc-link-arg={stub}");
        if msvc {
            // lld-link direct, no driver adds runtime
            let out = Command::new("clang")
                .args([
                    "--target=x86_64-pc-windows-msvc",
                    "-rtlib=compiler-rt",
                    "-print-libgcc-file-name",
                ])
                .output()?;
            let rt = String::from_utf8(out.stdout)?
                .trim()
                .replace("builtins", "profile");
            println!("cargo:rustc-link-arg={rt}");
            println!("cargo:rustc-link-arg=/include:__llvm_profile_runtime");
        } else {
            // driver adds runtime
            println!("cargo:rustc-link-arg={flag}");
        }
    }

    #[cfg(feature = "svtav2")]
    {
        let svt2_dir = stage_dir("SVT-AV2", &lib("svtav2"), "/Bin/Release");
        let svt2_lib = format!("{svt2_dir}/{}", lib("svtav2"));
        if !Path::new(&svt2_lib).exists() {
            return Err(format!("{svt2_lib} not found").into());
        }
        println!("cargo:rerun-if-changed={svt2_lib}");
        println!("cargo:rustc-link-search=native={svt2_dir}");
        println!("cargo:rustc-link-lib=static=svtav2");
    }

    #[cfg(all(feature = "vship", any(feature = "avm", feature = "svtav2")))]
    {
        let dav2d_dir = stage_dir("dav2d", "libdav2d.a", "/install/lib");
        if !Path::new(&format!("{dav2d_dir}/libdav2d.a")).exists() {
            return Err(format!("{dav2d_dir}/libdav2d.a not found").into());
        }
        println!("cargo:rustc-link-search=native={dav2d_dir}");
        println!("cargo:rustc-link-lib=static=dav2d");
    }

    #[cfg(feature = "avm")]
    {
        let avm_dir = format!("{home}/.local/src/avm/build");
        if !Path::new(&format!("{avm_dir}/libavm_full.a")).exists() {
            return Err(format!("{avm_dir}/libavm_full.a not found").into());
        }
        println!("cargo:rustc-link-search=native={avm_dir}");
        println!("cargo:rustc-link-lib=static=avm_full");
    }

    #[cfg(feature = "vvenc")]
    {
        let vvenc_dir = stage_dir("vvenc", &lib("vvenc"), "/lib/release-static");
        let vvenc_lib = format!("{vvenc_dir}/{}", lib("vvenc"));
        if !Path::new(&vvenc_lib).exists() {
            return Err(format!("{vvenc_lib} not found").into());
        }
        println!("cargo:rerun-if-changed={vvenc_lib}");
        println!("cargo:rustc-link-search=native={vvenc_dir}");
        println!("cargo:rustc-link-lib=static=vvenc");

        #[cfg(feature = "vship")]
        {
            let vvdec_dir = stage_dir("vvdec", &lib("vvdec"), "/lib/release-static");
            if !Path::new(&format!("{vvdec_dir}/{}", lib("vvdec"))).exists() {
                return Err(format!("{vvdec_dir}/{} not found", lib("vvdec")).into());
            }
            println!("cargo:rustc-link-search=native={vvdec_dir}");
            println!("cargo:rustc-link-lib=static=vvdec");
        }
    }

    #[cfg(feature = "x265")]
    {
        let x265_dir = stage_dir("x265_git", &lib("x265"), "/source/build-xav");
        let x265_lib = format!("{x265_dir}/{}", lib("x265"));
        if !Path::new(&x265_lib).exists() {
            return Err(format!("{x265_lib} not found").into());
        }
        println!("cargo:rerun-if-changed={x265_lib}");
        println!("cargo:rustc-link-search=native={x265_dir}");
        println!("cargo:rustc-link-lib=static=x265");
    }

    #[cfg(feature = "x264")]
    {
        let x264_dir = stage_dir("x264", "libx264.a", "");
        let x264_lib = format!("{x264_dir}/libx264.a");
        if !Path::new(&x264_lib).exists() {
            return Err(format!("{x264_lib} not found").into());
        }
        println!("cargo:rerun-if-changed={x264_lib}");
        println!("cargo:rustc-link-search=native={x264_dir}");
        println!("cargo:rustc-link-lib=static=x264");
    }

    #[cfg(feature = "dsv2")]
    {
        let dsv2_dir = stage_dir("Digital-Subband-Video-2", &lib("dsv2"), "/lib");
        let dsv2_lib = format!("{dsv2_dir}/{}", lib("dsv2"));
        if !Path::new(&dsv2_lib).exists() {
            return Err(format!("{dsv2_lib} not found").into());
        }
        println!("cargo:rerun-if-changed={dsv2_lib}");
        println!("cargo:rustc-link-search=native={dsv2_dir}");
        println!("cargo:rustc-link-lib=static=dsv2");
    }

    #[cfg(feature = "vship")]
    {
        let vship_dir = format!("{home}/.local/src/Vship");
        if !Path::new(&format!("{vship_dir}/libvship.a")).exists() {
            return Err(format!("{vship_dir}/libvship.a not found").into());
        }
        println!("cargo:rustc-link-search=native={vship_dir}");
        println!("cargo:rustc-link-lib=static=vship");
    }

    #[cfg(any(
        feature = "vship",
        feature = "avm",
        feature = "vvenc",
        feature = "x265"
    ))]
    if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux") {
        println!("cargo:rustc-link-arg=-l:libstdc++.a");
    }

    if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        // ffmpeg's random seed
        println!("cargo:rustc-link-lib=dylib=bcrypt");
        // the ucrt keeps vsnprintf (vvenc.rs) out of line here
        #[cfg(feature = "vvenc")]
        println!("cargo:rustc-link-lib=dylib=legacy_stdio_definitions");
        // asm indexes rodata tables as [table + reg*scale] amd64
        // rip-relative not possible; nasm emits a 32-bit absolute
        // displacement (ADDR32)
        let args: &[&str] = if env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("msvc") {
            &["/BASE:0x10000000", "/FIXED"]
        } else {
            &[
                "-Wl,--image-base=0x10000000",
                "-Wl,--disable-dynamicbase",
                "-Wl,--disable-reloc-section",
            ]
        };
        for a in args {
            println!("cargo:rustc-link-arg={a}");
        }
    }

    if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux") {
        println!("cargo:rustc-link-lib=dylib=m");
        let ld = format!("{}/xav.ld", env::var("OUT_DIR")?);
        fs::write(&ld, LDS)?;
        println!("cargo:rustc-link-arg=-Wl,-T,{ld}");
        println!("cargo:rustc-link-arg=-Wl,-e,xav_start");
    }
    Ok(())
}
