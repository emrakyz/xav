unsafe extern "C" {
    fn xav_scd_feed(dc: *mut VidDecoder, rg: *const u8, tt: usize, ln: usize, pb: *mut u8);
    fn xav_scd_feed_hw(dc: *mut VidDecoder, rg: *const u8, tt: usize, ln: usize, pb: *mut u8);
    fn xav_scd_run(rg: *const u8, cx: *mut Ctx, tt: usize, kf: *mut usize, wt: *mut f32,
                   ot: *mut u8) -> usize;
    fn xav_scd_run16(rg: *const u8, cx: *mut Ctx, tt: usize, kf: *mut usize, wt: *mut f32,
                     ot: *mut u8) -> usize;
    fn xav_scd_run16s(rg: *const u8, cx: *mut Ctx, tt: usize, kf: *mut usize, wt: *mut f32,
                      ot: *mut u8) -> usize;
    fn xav_scd_cost(cx: *mut Ctx);
    fn xav_scd_cost16(cx: *mut Ctx);
    fn xav_scd_cut(cx: *mut Ctx, no: usize, tt: usize, kf: *mut usize, wt: *mut f32) -> usize;
    fn xav_refine(kf: *const usize, no: usize, tt: usize, wt: *const f32, ot: *mut u8) -> usize;
}

type Rm = [u16; 1024];

fn tier(c: &mut Ctx, wb: usize, x: impl Fn(usize) -> usize) {
    c.nf = wb / 2 * 4;
    c.nt = wb.div_ceil(2) * 4;
    c.rm[..wb].fill(!0);
    for k in 0..64 {
        let (a, n) = (x(k), x(k + 1) - x(k));
        c.ct[k * 2] = a as u32 * 2;
        c.ct[k * 2 + 1] = 32 - n as u32 * 2;
    }
}
