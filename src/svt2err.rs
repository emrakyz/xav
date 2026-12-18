use crate::{
    error::Xerr,
    paramerr::{auto_err, chk_custom, chk_range, chk_switch, err, name_of, off_err},
    svterr::AUTO_SET,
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
    "check-config",
    "svtav2-params",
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
    "qindex-offsets",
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
    "irefresh-type",
    "startup-qp-offset",
    "enable-mfmv",
    "num-views",
    "multiview-interleaved-input",
    "multiview-recon-interleaved",
    "multiview-view-types",
    "multiview-view-ids",
    "multiview-dep-qindex-offset",
];

// svt-av2 takes these but does not implement them yet
const NOT_DONE: &[&str] = &[
    "film-grain",
    "film-grain-denoise",
    "adaptive-film-grain",
    "fgs-table",
    "enable-qm",
    "qm-min",
    "qm-max",
    "chroma-qm-min",
    "chroma-qm-max",
    "max-tx-size",
    "ac-bias",
    "key-frame-chroma-qindex-offset",
    "chroma-qindex-offsets",
    "luma-y-dc-qindex-offset",
    "chroma-u-dc-qindex-offset",
    "chroma-u-ac-qindex-offset",
    "chroma-v-dc-qindex-offset",
    "chroma-v-ac-qindex-offset",
    "roi-map-file",
    "lossless",
    "avif",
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
];

fn reject_msg(name: &str, key: &str) -> Option<Xerr> {
    if NOT_RELEVANT.contains(&name) {
        return Some(off_err(key));
    }
    if NOT_DONE.contains(&name) {
        return Some(err(
            key,
            format_args!("{Y}svt-av2 does not implement this yet; it is rejected or does nothing"),
        ));
    }
    if AUTO_SET.contains(&name) {
        return Some(auto_err(key));
    }
    Some(match name {
        "input-depth" => err(
            key,
            format_args!(
                "{Y}xav only encodes in 10bit (yuv420p10le). This parameter should not be set"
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
                "{Y}2 pass is not relevant for svt-av2 CRF encoding. This should not be set"
            ),
        ),
        "keyint" | "intra-period" | "force-key-frames" | "enable-force-key-frames" => err(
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
                "{Y}svt-av2 sizes its lookahead from the mini-gop & tpl; remove it for safety"
            ),
        ),
        "rtc" => err(
            key,
            format_args!("{Y}Real time modes are not relevant with xav"),
        ),
        "enable-overlays" => err(
            key,
            format_args!("{Y}Overlay frames are always dangerous and not beneficial with svt-av2"),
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
                -2,
                5,
                format_args!(
                    "{Y}--preset should be between {C}-2 {Y}and {C}5\n{Y}svt-av2 maps presets \
                     above 5 to 5; {C}-2 {Y}(MRS) and {C}-1 {Y}(MR) are research modes"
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
                    "{Y}lp must be between 1 and 6 and it is the level of parallelism (it is not \
                     the number of cores/threads used)\n{C}1 {Y}runs the whole encoder inside the \
                     worker, with no thread of its own: best for many workers\n{Y}For less \
                     workers, higher values are recommended"
                ),
            )?;
        }

        "crf" => {
            chk_custom(
                key,
                val,
                -48,
                255,
                format_args!(
                    "{Y}Valid CRF levels are q-indexes between {C}-48 {Y}and {C}255\n{Y}Lower CRF \
                     is higher quality and higher bitrate"
                ),
            )?;
        }

        "mbr" => {
            chk_custom(
                key,
                val,
                1,
                100_000,
                format_args!("{Y}Maximum bitrate can be between {C}1 {Y}and {C}100000 {Y}kbps"),
            )?;
        }

        "enable-dg"
        | "enable-variance-boost"
        | "enable-kf-tf"
        | "enable-cdef"
        | "enable-restoration"
        | "enable-gdf" => {
            chk_switch(key, name, val)?;
        }

        "enable-dlf" | "enable-tf" | "fast-decode" | "variance-boost-curve" => {
            chk_range(key, name, val, 0, 2)?;
        }

        "scm" => {
            if chk_range(key, name, val, 0, 2)? == 0 {
                return Err(err(
                    key,
                    format_args!(
                        "{Y}XAV already disables SCM by default; duplication not needed\nEnable \
                         it with {C}--scm 1 {Y}(forced enabled) or {C}--scm 2 {Y}(content \
                         adaptive) if needed"
                    ),
                ));
            }
        }

        "qp-scale-compress-strength" => {
            chk_range(key, name, val, 0, 3)?;
        }

        "tf-strength" | "tile-columns" => {
            chk_range(key, name, val, 0, 4)?;
        }

        "tile-rows" => {
            chk_range(key, name, val, 0, 6)?;
        }

        "sharpness" => {
            chk_range(key, name, val, -7, 7)?;
        }

        "mbr-overshoot-pct" | "luminance-qp-bias" => {
            chk_range(key, name, val, 0, 100)?;
        }

        "variance-boost-strength" => {
            chk_range(key, name, val, 1, 4)?;
        }

        "variance-octile" => {
            chk_range(key, name, val, 1, 8)?;
        }

        "tune" => {
            if chk_range(key, name, val, 0, 5)? == 3 {
                return Err(err(
                    key,
                    format_args!("{Y}tune {C}3 {Y}(IQ) is for all intra & low delay only"),
                ));
            }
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

    Ok(())
}
