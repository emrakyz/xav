use crate::{
    Args,
    audio::{AuSpec, enc_au_streams},
    crop::detect_crop,
    error::Xerr,
    source::{ff_quiet, get_au_streams, get_vidinf},
    lavf::AuDecoder,
    path::Path,
    scal,
    thread::available_parallelism,
};

include!(concat!(env!("OUT_DIR"), "/pgo.rs"));

// opus training, first 60s input audio via xav path, no vid
pub fn audio(spec: &AuSpec, inp: &Path, out: &Path) -> Result<(), Xerr> {
    ff_quiet();
    let mut n = 60 * 48000;
    for s in get_au_streams(inp)? {
        n = n.min(AuDecoder::new(inp, i32::from(s.0))?.tot_samples());
    }
    enc_au_streams(spec, inp, out.parent().unwrap_or(out), Some(&[(0, n)]), 0)?;
    Ok(())
}

// widest centred WxH-aspect region, down to WxH (cropped b4 if not possible)
pub fn fit(mut args: Args) -> Result<Args, Xerr> {
    let inf = get_vidinf(&args.inp)?;
    args.ranges = Some(vec![(0, FRAMES.min(inf.frames) - 1)]);
    let (cv, ch) =
        detect_crop(&args.inp, &inf, available_parallelism() as i32, 1).unwrap_or((0, 0));
    args.crop = (cv, ch);
    let (sw, sh) = (inf.width - ch * 2, inf.height - cv * 2);
    if W > sw || H > sh {
        return Ok(args);
    }
    for k in (8..=(sw * 8 / W).min(sh * 8 / H).min(240)).rev() {
        let (w, h) = (k * W / 8, k * H / 8);
        if (k * W) % 8 != 0 || (k * H) % 8 != 0 || (sw - w) % 4 != 0 || (sh - h) % 4 != 0 {
            continue;
        }
        let crop = (cv + (sh - h) / 2, ch + (sw - w) / 2);
        if k > 8 {
            let f = if k % 8 == 0 {
                format!("{}", k / 8)
            } else {
                format!("{}.{:03}", k / 8, k % 8 * 125)
            };
            if !scal::arg(Some(&f)) || scal::chk(&inf, crop).is_err() {
                continue;
            }
            args.scale = 2;
        }
        args.crop = crop;
        break;
    }
    Ok(args)
}
