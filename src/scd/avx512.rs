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

type Rm = [u32; 512];

fn tier(c: &mut Ctx, wb: usize, x: impl Fn(usize) -> usize) {
    c.nf = wb / 4 * 8;
    c.nt = wb.div_ceil(4) * 8;
    c.kt = (1 << (wb % 4 * 8)) - 1;
    for i in 0..wb {
        c.rm[i / 32] |= 1 << (i % 32);
    }
    for i in 0..64 {
        let k = i & 56 | i >> 1 & 3 | (i & 1) << 2;
        let (a, n) = (x(k), x(k + 1) - x(k));
        c.ct[i * 2] = a as u32 * 2;
        c.ct[i * 2 + 1] = ((1 << n) - 1) << ((i & 1) * 16);
    }
}
