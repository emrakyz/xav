use crate::{
    error::Xerr,
    paramerr::{auto_err, chk_custom, chk_frange, chk_range, chk_switch, err, name_of, off_err},
    util::{C, W, Y},
};

const NOT_RELEVANT: &[&str] = &[
    "help",
    "color-help",
    "version",
    "config",
    "c",
    "errlog",
    "recon",
    "r",
    "ivf",
    "obu",
    "stat-file",
    "progress",
    "no-progress",
    "hide-banner",
    "crop",
    "svtav1-params",
    "allow-mmap-file",
    "inj",
    "inj-frm-rt",
    "enable-stat-report",
    "asm",
    "tier",
    "qpfile",
    "use-q-file",
    "max-qp",
    "min-qp",
    "max-intra-bitrate-pct",
    "max-inter-bitrate-pct",
    "use-fixed-qindex-offsets",
    "key-frame-qindex-offset",
    "key-frame-chroma-qindex-offset",
    "qindex-offsets",
    "chroma-qindex-offsets",
    "luma-y-dc-qindex-offset",
    "chroma-u-dc-qindex-offset",
    "chroma-u-ac-qindex-offset",
    "chroma-v-dc-qindex-offset",
    "chroma-v-ac-qindex-offset",
    "lambda-scale-factors",
    "undershoot-pct",
    "overshoot-pct",
    "gop-constraint-rc",
    "buf-sz",
    "buf-initial-sz",
    "buf-optimal-sz",
    "recode-loop",
    "minsection-pct",
    "maxsection-pct",
    "roi-map-file",
    "irefresh-type",
    "min-keyint",
    "startup-qp-offset",
    "superres-mode",
    "superres-denom",
    "superres-kf-denom",
    "superres-qthres",
    "superres-kf-qthres",
    "sframe-dist",
    "sframe-mode",
    "sframe-posi",
    "sframe-qp",
    "sframe-qp-offset",
    "resize-mode",
    "resize-denom",
    "resize-kf-denom",
    "frame-resz-events",
    "frame-resz-kf-denoms",
    "frame-resz-denoms",
    "lossless",
    "avif",
    "zones",
    "quality",
    "speed",
    "auto-tiling",
    "low-memory",
    "fgs-table",
    "enable-mfmv",
    "dolby-vision-rpu",
    "hdr10plus-json",
];

// svt-av2 auto-sets the same
pub const AUTO_SET: &[&str] = &[
    "width",
    "w",
    "height",
    "h",
    "forced-max-frame-width",
    "forced-max-frame-height",
    "skip",
    "n",
    "frames",
    "nb",
    "color-format",
    "profile",
    "level",
    "fps-num",
    "fps-denom",
    "rc",
    "input",
    "i",
    "output",
    "b",
    "color-primaries",
    "transfer-characteristics",
    "matrix-coefficients",
    "color-range",
    "chroma-sample-position",
    "mastering-display",
    "content-light",
];

fn reject_msg(name: &str, key: &str) -> Option<Xerr> {
    if NOT_RELEVANT.contains(&name) {
        return Some(off_err(key));
    }
    if AUTO_SET.contains(&name) {
        return Some(auto_err(key));
    }
    Some(match name {
        "input-depth" => err(
            key,
            format_args!(
                "{Y}xav only encodes in 10bit (yuv420p10le), and preferably with high-bit-depth \
                 mode decisions as it's objectively superior This parameter should not be set"
            ),
        ),
        "qp" | "q" | "cqp" => err(
            key,
            format_args!(
                "{Y}xav does not use q|qp|cqp mode. CRF mode is used. It should not be set"
            ),
        ),
        "tbr" => err(
            key,
            format_args!(
                "{Y}Target bitrate can not be used with CRF mode and should not be set\nxav only \
                 encodes in CRF"
            ),
        ),
        "aq-mode" => err(
            key,
            format_args!("{Y}aq-mode should not be changed as aq-mode 2 is objectively superior"),
        ),
        "pred-struct" => err(
            key,
            format_args!("{Y}pred-struct should not be changed as 2 is objectively superior"),
        ),
        "pass" | "passes" | "stats" => err(
            key,
            format_args!(
                "{Y}2 pass is not relevant for svt-av1 CRF encoding. This should not be set"
            ),
        ),
        "keyint" | "intra-period" | "force-key-frames" => err(
            key,
            format_args!(
                "{Y}This parameter is set by xav automatically. You should not change it.\nWith \
                 chunked encoding, the optimal is to have keyframes at scene changes,\nmeaning \
                 each chunk's starting frame will be a keyframe. This should not be set."
            ),
        ),
        "scd" => err(
            key,
            format_args!(
                "{Y}xav already does scene change detection, you should not set this encoder \
                 parameter"
            ),
        ),
        "lookahead" => err(
            key,
            format_args!(
                "{Y}svt-av1 locks its lookahead mechanism internally, this parameter does not do \
                 anything\nremove it for safety"
            ),
        ),
        "rtc" => err(
            key,
            format_args!("{Y}Real time modes are not relevant with xav"),
        ),
        "enable-overlays" => err(
            key,
            format_args!("{Y}Overlay frames are always dangerous and not beneficial with svt-av1"),
        ),
        "film-grain-denoise" => err(
            key,
            format_args!(
                "{Y}film-grain-denoise should not be set as it is severely detrimental.\nUse \
                 external denoising if needed; or encoder options that don't\nprioritize sharpness"
            ),
        ),
        _ => return None,
    })
}

fn check_param(name: &str, key: &str, val: &str) -> Result<(), Xerr> {
    match name {
        "preset" => {
            chk_custom(
                key,
                val,
                -1,
                10,
                format_args!(
                    "{Y}--preset should be between {C}-1 {Y}and {C}7\n{Y}presets 8+ are intended \
                     for real-time usage and inconsistent"
                ),
            )?;
        }

        "lp" => {
            chk_custom(
                key,
                val,
                1,
                6,
                format_args!(
                    "{Y}lp must be between 1 and 5 and it is the level of parallelism (it is not \
                     the number of cores/threads used). It adapts the per-worker CPU usage based \
                     on the input video and your CPU\n{Y}For less workers, higher values are \
                     recommended\nFor many workers, lower values are recommended\nIt is always \
                     advised to test {C}5{Y}/{C}4{Y}/{C}3 {Y}first\n lp-6 is harmful and foced \
                     disabled"
                ),
            )?;
        }

        "crf" => match val.parse::<f32>() {
            Ok(v) if (0.0..=70.0).contains(&v) => {}
            Ok(_) => {
                return Err(err(
                    key,
                    format_args!(
                        "{Y}Valid CRF levels are between {C}0 {Y}and {C}70\n{Y}Lower CRF is \
                         higher quality and higher bitrate"
                    ),
                ));
            }
            Err(_) => {
                return Err(err(key, format_args!("{Y}{val} {W}is not a valid number")));
            }
        },

        "mbr" => {
            chk_custom(
                key,
                val,
                1,
                100_000,
                format_args!("{Y}Maximum bitrate can be between {C}1 {Y}and {C}100000 {Y}kbps"),
            )?;
        }

        "enable-qm"
        | "enable-cdef"
        | "enable-restoration"
        | "enable-dg"
        | "enable-variance-boost"
        | "adaptive-film-grain"
        | "alt-lambda-factors"
        | "noise-chroma-from-luma"
        | "enable-kf-tf"
        | "enable-intrabc"
        | "sharp-tx" => {
            chk_switch(key, name, val)?;
        }

        "fast-decode" | "hbd-mds" => {
            chk_range(key, name, val, 0, 2)?;
        }

        "scm" => {
            if chk_range(key, name, val, 0, 3)? == 0 {
                return Err(err(
                    key,
                    format_args!(
                        "{Y}XAV already disables SCM by default; duplication not needed\nEnable \
                         it with {C}--scm 1 {Y}(forced enabled) or {C}--scm 3 {Y}(advanced \
                         detection) if needed"
                    ),
                ));
            }
        }

        "enable-dlf"
        | "enable-tf"
        | "variance-boost-curve"
        | "enable-alt-cdef"
        | "enable-alt-dlf"
        | "tx-bias" => {
            chk_range(key, name, val, 0, 3)?;
        }

        "tf-strength"
        | "noise-norm-strength"
        | "kf-tf-strength"
        | "noise-adaptive-filtering"
        | "enable-daala"
        | "distortion-bias-preset" => {
            chk_range(key, name, val, 0, 4)?;
        }

        "tile-rows" | "tile-columns" => {
            chk_range(key, name, val, 0, 6)?;
        }

        "sharpness" => {
            chk_range(key, name, val, 0, 7)?;
        }

        "film-grain" => {
            chk_range(key, name, val, -1, 50)?;
        }

        "fgs-multiplier" => {
            chk_frange(key, name, val, 0.00, 2.00)?;
        }

        "fgs-seed" => {
            if val != "-1" && !val.split(',').all(|s| matches!(s.parse::<u16>(), Ok(1..))) {
                return Err(err(
                    key,
                    format_args!(
                        "{Y}fgs-seed must be {C}-1{Y}, a seed between {C}1 {Y}and {C}65535{Y}, or \
                         a comma-separated list of such seeds"
                    ),
                ));
            }
        }

        "mbr-overshoot-pct" | "luminance-qp-bias" => {
            chk_range(key, name, val, 0, 100)?;
        }

        "noise" => {
            chk_range(key, name, val, 0, 200)?;
        }

        "noise-chroma" => {
            chk_range(key, name, val, -1, 200)?;
        }

        "noise-size" => {
            chk_range(key, name, val, -1, 13)?;
        }

        "complex-hvs" => {
            chk_range(key, name, val, 0, 1)?;
        }

        "enable-qmpsnr" => {
            chk_range(key, name, val, -1, 1)?;
        }

        "variance-boost-strength" => {
            chk_range(key, name, val, 1, 4)?;
        }

        "variance-octile" => {
            chk_range(key, name, val, 1, 8)?;
        }

        "cdef-scaling" => {
            chk_range(key, name, val, 1, 30)?;
        }

        "qp-scale-compress-strength" | "ac-bias" => {
            chk_frange(key, name, val, 0.0, 8.0)?;
        }

        _ => {
            return Err(err(key, format_args!("{Y}unknown or wrong parameter")));
        }
    }
    Ok(())
}

pub fn val(params: &str) -> Result<(), Xerr> {
    let mut hl: i64 = 5;
    let mut smgs: Option<(i64, &str)> = None;
    let mut tune: Option<i64> = None;
    let mut ast: Option<&str> = None;
    let mut qm: [Option<(i64, &str)>; 2] = [None; 2];
    let mut cqm: [Option<(i64, &str)>; 2] = [None; 2];
    let mut iter = params.split_whitespace();

    while let Some(key) = iter.next() {
        let name = name_of(key)?;

        if let Some(e) = reject_msg(name, key) {
            return Err(e);
        }

        let Some(val) = iter.next() else {
            return Err(err(key, format_args!("{Y}missing value")));
        };

        match name {
            "hierarchical-levels" => {
                hl = chk_range(key, name, val, 2, 5)?;
            }
            "startup-mg-size" => {
                let v = val
                    .parse::<i64>()
                    .map_err(|_e| err(key, format_args!("{Y}{val} {W}is not a valid integer")))?;
                if !matches!(v, 0 | 2 | 3 | 4) {
                    return Err(err(
                        key,
                        format_args!(
                            "{Y}startup-mg-size can only be set to {C}0{Y}, {C}2{Y}, {C}3{Y}, or \
                             {C}4"
                        ),
                    ));
                }
                smgs = Some((v, key));
            }
            "tune" => {
                tune = Some(chk_range(key, name, val, 0, 6)?);
            }
            "alt-ssim-tuning" => {
                chk_switch(key, name, val)?;
                ast = Some(key);
            }
            "qm-min" => {
                qm[0] = Some((chk_range(key, name, val, 0, 15)?, key));
            }
            "qm-max" => {
                qm[1] = Some((chk_range(key, name, val, 0, 15)?, key));
            }
            "chroma-qm-min" => {
                cqm[0] = Some((chk_range(key, name, val, 0, 15)?, key));
            }
            "chroma-qm-max" => {
                cqm[1] = Some((chk_range(key, name, val, 0, 15)?, key));
            }
            _ => check_param(name, key, val)?,
        }
    }

    if let Some((v, key)) = smgs
        && v >= hl
    {
        return Err(err(
            key,
            format_args!("{Y}startup-mg-size must be lower than hierarchical-levels"),
        ));
    }

    if let Some(key) = ast
        && !matches!(tune, Some(2))
    {
        return Err(err(
            key,
            format_args!("{Y}alt-ssim-tuning is only relevant with {C}--tune 2"),
        ));
    }

    if let Some((lo, _)) = qm[0]
        && let Some((hi, key)) = qm[1]
        && lo > hi
    {
        return Err(err(
            key,
            format_args!("{Y}qm-max ({C}{hi}{Y}) must be >= qm-min ({C}{lo}{Y})"),
        ));
    }

    if let Some((lo, _)) = cqm[0]
        && let Some((hi, key)) = cqm[1]
        && lo > hi
    {
        return Err(err(
            key,
            format_args!("{Y}chroma-qm-max ({C}{hi}{Y}) must be >= chroma-qm-min ({C}{lo}{Y})"),
        ));
    }

    Ok(())
}
