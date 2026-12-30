use alloc::boxed::Box;
use core::{
    array::from_fn,
    ffi::{CStr, c_int, c_void},
    hint::cold_path,
    mem::MaybeUninit,
    ptr::{null, null_mut},
};

use crate::{
    Xerr,
    dav1d::PicCtx,
    error::fatal,
    h26x::text,
    source::{
        AVPacket, VidFrame, av_frame_alloc, av_frame_free, av_packet_alloc, av_packet_free,
        avcodec_alloc_context3, avcodec_find_decoder_by_name, avcodec_flush_buffers,
        avcodec_free_context, avcodec_open2, avcodec_receive_frame, avcodec_send_packet, opaque,
        set_get_buffer, set_thread_cnt,
    },
    vship::HOLD,
};

const AVERROR_EAGAIN: c_int = -11;
const AVERROR_ENOMEM: c_int = -12;
// chroma mc reads 1 line past the end
const EXTRA_ROWS: u32 = 2;

// AV_INPUT_BUFFER_PADDING_SIZE: read past an au
pub const PAD: usize = 64;

unsafe extern "C" {
    fn av_buffer_create(
        data: *mut u8,
        size: usize,
        free: unsafe extern "C" fn(*mut c_void, *mut u8),
        opaque: *mut c_void,
        flags: c_int,
    ) -> *mut c_void;
    fn av_parser_init(codec_id: c_int) -> *mut c_void;
    fn av_parser_close(s: *mut c_void);

    fn av_parser_parse2(
        s: *mut c_void,
        avctx: *mut c_void,
        poutbuf: *mut *mut u8,
        poutbuf_size: *mut c_int,
        buf: *const u8,
        buf_size: c_int,
        pts: i64,
        dts: i64,
        pos: i64,
    ) -> c_int;
}

// ffmpeg calls it under a lock
unsafe extern "C" fn get_buffer(ctx: *mut c_void, f: *mut VidFrame, _: c_int) -> c_int {
    let c = unsafe { opaque(ctx) };
    let ctx = unsafe { &*c.cast::<PicCtx>() };
    let f = unsafe { &mut *f };
    let base = ctx.pool.get(0, || ctx.total as usize);
    let [y, uv] = ctx.stride.map(|s| s as c_int);
    let [u, v] = ctx.off.map(|o| unsafe { base.add(o as usize) });
    f.data = [
        base,
        u,
        v,
        null_mut(),
        null_mut(),
        null_mut(),
        null_mut(),
        null_mut(),
    ];
    f.linesize = [y, uv, uv, 0, 0, 0, 0, 0];
    f.extended_data = f.data.as_mut_ptr();
    f.buf[0] = unsafe { av_buffer_create(base, ctx.total as usize, put_buffer, c, 0) };
    if f.buf[0].is_null() {
        cold_path();
        return AVERROR_ENOMEM;
    }
    0
}

unsafe extern "C" fn put_buffer(ctx: *mut c_void, base: *mut u8) {
    unsafe { &*ctx.cast::<PicCtx>() }.pool.put(0, base);
}

pub struct AnnexbDec {
    codec_ctx: *mut c_void,
    parser: *mut c_void,
    pkt: *mut AVPacket,
    frames: [*mut VidFrame; HOLD],
    _pic_ctx: Box<PicCtx>,
    buf: *const u8,
    len: usize,
    pos: usize,
    parsed: bool,
    flushed: bool,
}

impl AnnexbDec {
    pub fn new(
        threads: i32,
        codec_id: c_int,
        name: &'static CStr,
        w: u32,
        h: u32,
    ) -> Result<Self, Xerr> {
        let n = text(name.to_bytes());
        unsafe {
            let dec = avcodec_find_decoder_by_name(name.as_ptr());
            if dec.is_null() {
                return Err(format!("{n}: decoder missing").into());
            }
            let mut codec_ctx = avcodec_alloc_context3(dec);
            if codec_ctx.is_null() {
                return Err(format!("{n}: alloc codec failed").into());
            }
            set_thread_cnt(codec_ctx, threads);
            let pic_ctx = Box::new(PicCtx::new(w, h + EXTRA_ROWS));
            set_get_buffer(
                codec_ctx,
                get_buffer,
                (&raw const *pic_ctx).cast_mut().cast(),
            );
            if avcodec_open2(codec_ctx, dec, null_mut()) < 0 {
                avcodec_free_context(&raw mut codec_ctx);
                return Err(format!("{n}: codec open failed").into());
            }
            let parser = av_parser_init(codec_id);
            if parser.is_null() {
                avcodec_free_context(&raw mut codec_ctx);
                return Err(format!("{n}: parser missing").into());
            }
            Ok(Self {
                codec_ctx,
                parser,
                pkt: av_packet_alloc(),
                frames: from_fn(|_| av_frame_alloc()),
                _pic_ctx: pic_ctx,
                buf: null(),
                len: 0,
                pos: 0,
                parsed: false,
                flushed: false,
            })
        }
    }

    // guaranteed PAD zero byte past annexb; aus read inplace
    pub fn load(&mut self, annexb: &[u8]) {
        unsafe { avcodec_flush_buffers(self.codec_ctx) };
        // no reset; last au needs 0length call; sets `parsed` first
        self.buf = annexb.as_ptr();
        self.len = annexb.len();
        self.pos = 0;
        self.parsed = false;
        self.flushed = false;
    }

    fn feed(&mut self) -> bool {
        while !self.parsed {
            let mut out = MaybeUninit::<*mut u8>::uninit();
            let mut out_sz = MaybeUninit::<c_int>::uninit();
            let left = self.len - self.pos;
            let used = unsafe {
                av_parser_parse2(
                    self.parser,
                    self.codec_ctx,
                    out.as_mut_ptr(),
                    out_sz.as_mut_ptr(),
                    self.buf.add(self.pos),
                    left as c_int,
                    0,
                    0,
                    0,
                )
            };
            self.pos += used as usize;
            // 0-length is EOS; emits last au
            self.parsed = left == 0;
            let out_sz = unsafe { out_sz.assume_init() };
            if out_sz > 0 {
                unsafe {
                    (*self.pkt).data = out.assume_init();
                    (*self.pkt).size = out_sz;
                    avcodec_send_packet(self.codec_ctx, self.pkt);
                }
                return true;
            }
        }
        if self.flushed {
            return false;
        }
        self.flushed = true;
        unsafe { avcodec_send_packet(self.codec_ctx, null()) };
        true
    }

    pub fn strides(&self) -> [i64; 3] {
        let f = unsafe { &*self.frames[0] };
        [
            i64::from(f.linesize[0]),
            i64::from(f.linesize[1]),
            i64::from(f.linesize[2]),
        ]
    }

    // frame of `i` stays alive until its next call
    pub fn dec_next(&mut self, i: usize) -> [*const u8; 3] {
        let f = unsafe { *self.frames.get_unchecked(i) };
        loop {
            let ret = unsafe { avcodec_receive_frame(self.codec_ctx, f) };
            if ret == 0 {
                let f = unsafe { &*f };
                return [
                    f.data[0].cast_const(),
                    f.data[1].cast_const(),
                    f.data[2].cast_const(),
                ];
            }
            // EAGAIN; feed() sends one au; every frame waits once
            if ret != AVERROR_EAGAIN {
                cold_path();
                fatal(format_args!("annexb: decode error {ret}"));
            }
            if !self.feed() {
                cold_path();
                fatal("annexb: probe truncated");
            }
        }
    }
}

impl Drop for AnnexbDec {
    fn drop(&mut self) {
        unsafe {
            for f in &mut self.frames {
                av_frame_free(f);
            }
            av_packet_free(&raw mut self.pkt);
            av_parser_close(self.parser);
            avcodec_free_context(&raw mut self.codec_ctx);
        }
    }
}
