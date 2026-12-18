use core::{
    ffi::c_void,
    mem::{offset_of, size_of},
};

use crate::svt::{
    ContentLightLevel, EbBufferHeaderType, EbComponentType, FRAME_UPDATE_TYPES, FixedBuf,
    FrameScaleEvts, MAX_TEMPORAL_LAYERS, MasteringDisplayInfo, SFramePositions,
};

// packet: hidden frame shown later; no bytes
pub const SVT_BUFFERFLAG_IMPLICIT_FRAME: u32 = 0x0000_0010;
// get_packet found none; on --lp 1 its kernels run first
pub const SVT_NO_ERROR_EMPTY_QUEUE: i32 = 0x8000_2033u32 as i32;

const MAX_NUM_VIEWS: usize = 8;

#[repr(C)]
pub struct SvtAv2EncConfiguration {
    enc_mode: i8,
    pub intra_period_length: i32,
    intra_refresh_type: i32,
    hierarchical_levels: u32,
    pred_structure: i32,
    pub source_width: u32,
    pub source_height: u32,
    forced_max_frame_width: u32,
    forced_max_frame_height: u32,
    pub frame_rate_numerator: u32,
    pub frame_rate_denominator: u32,
    pub encoder_bit_depth: u32,
    pub encoder_color_format: i32,
    pub profile: i32,
    tier: u32,
    level: u32,
    pub color_primaries: i32,
    pub transfer_characteristics: i32,
    pub matrix_coefficients: i32,
    pub color_range: i32,
    pub mastering_display: MasteringDisplayInfo,
    pub content_light_level: ContentLightLevel,
    pub chroma_sample_position: i32,
    pub rate_control_mode: u8,
    pub qp: i32,
    use_qp_file: bool,
    target_bit_rate: u32,
    max_bit_rate: u32,
    max_qp_allowed: i32,
    min_qp_allowed: i32,
    vbr_min_section_pct: u32,
    vbr_max_section_pct: u32,
    under_shoot_pct: u32,
    over_shoot_pct: u32,
    mbr_over_shoot_pct: u32,
    max_intra_bitrate_pct: u32,
    max_inter_bitrate_pct: u32,
    starting_buffer_level_ms: i64,
    optimal_buffer_level_ms: i64,
    maximum_buffer_size_ms: i64,
    rc_stats_buffer: FixedBuf,
    pass: i32,
    use_fixed_qindex_offsets: u8,
    qindex_offsets: [i32; MAX_TEMPORAL_LAYERS],
    key_frame_chroma_qindex_offset: i32,
    key_frame_qindex_offset: i32,
    chroma_qindex_offsets: [i32; MAX_TEMPORAL_LAYERS],
    luma_y_dc_qindex_offset: i32,
    chroma_u_dc_qindex_offset: i32,
    chroma_u_ac_qindex_offset: i32,
    chroma_v_dc_qindex_offset: i32,
    chroma_v_ac_qindex_offset: i32,
    enable_dlf_flag: u8,
    film_grain_denoise_strength: u32,
    film_grain_denoise_apply: u8,
    cdef_level: i32,
    enable_restoration_filtering: i32,
    enable_gdf: i32,
    enable_mfmv: i32,
    pub scene_change_detection: u32,
    tile_columns: i32,
    tile_rows: i32,
    look_ahead_distance: u32,
    recode_loop: u32,
    pub screen_content_mode: u32,
    pub aq_mode: u8,
    enable_tf: u8,
    enable_overlays: bool,
    tune: u8,
    fast_decode: u8,
    sframe_dist: i32,
    sframe_mode: i32,
    pub level_of_parallelism: u32,
    use_cpu_flags: u64,
    stat_report: u32,
    recon_enabled: bool,
    force_key_frames: bool,
    multiply_keyint: bool,
    resize_mode: u8,
    resize_denom: u8,
    resize_kf_denom: u8,
    enable_qm: bool,
    min_qm_level: u8,
    max_qm_level: u8,
    gop_constraint_rc: bool,
    lambda_scale_factors: [i32; FRAME_UPDATE_TYPES],
    enable_dg: bool,
    startup_mg_size: u8,
    startup_qp_offset: i8,
    frame_scale_evts: FrameScaleEvts,
    enable_roi_map: bool,
    tf_strength: u8,
    fgs_table: *mut c_void,
    enable_variance_boost: bool,
    variance_boost_strength: u8,
    variance_octile: u8,
    sharpness: i8,
    variance_boost_curve: u8,
    luminance_qp_bias: u8,
    lossless: bool,
    avif: bool,
    min_chroma_qm_level: u8,
    max_chroma_qm_level: u8,
    rtc: bool,
    qp_scale_compress_strength: u8,
    sframe_posi: SFramePositions,
    sframe_qp: u8,
    sframe_qp_offset: i8,
    adaptive_film_grain: bool,
    max_tx_size: u8,
    ac_bias: f64,
    enable_tf_key: bool,
    num_views: u8,
    multiview_view_types: [u8; MAX_NUM_VIEWS],
    multiview_view_ids: [u8; MAX_NUM_VIEWS],
    multiview_dep_qindex_offset: i8,
    _padding: [u8; 128],
}

// svt-av2 changes its public struct with no abi bump; build.rs holds these against its headers
pub const SVT2_CFG_SIZE: usize = 696;
const SVT2_OFF_COLOR_PRIMARIES: usize = 64;
const SVT2_OFF_QP: usize = 116;
const SVT2_OFF_SCD: usize = 320;
const SVT2_OFF_LP: usize = 360;
const _: () = {
    assert!(
        size_of::<SvtAv2EncConfiguration>() == SVT2_CFG_SIZE,
        "svt2 cfg"
    );
    assert!(
        offset_of!(SvtAv2EncConfiguration, intra_period_length) == 4,
        "svt2 intra_period_length"
    );
    assert!(
        offset_of!(SvtAv2EncConfiguration, source_width) == 20,
        "svt2 source_width"
    );
    assert!(
        offset_of!(SvtAv2EncConfiguration, frame_rate_numerator) == 36,
        "svt2 frame_rate_numerator"
    );
    assert!(
        offset_of!(SvtAv2EncConfiguration, encoder_bit_depth) == 44,
        "svt2 encoder_bit_depth"
    );
    assert!(
        offset_of!(SvtAv2EncConfiguration, mastering_display) == SVT2_OFF_COLOR_PRIMARIES + 16,
        "svt2 mastering_display"
    );
    assert!(
        offset_of!(SvtAv2EncConfiguration, rate_control_mode) == SVT2_OFF_COLOR_PRIMARIES + 48,
        "svt2 rate_control_mode"
    );
    assert!(
        offset_of!(SvtAv2EncConfiguration, aq_mode) == SVT2_OFF_SCD + 24,
        "svt2 aq_mode"
    );
    assert!(
        offset_of!(SvtAv2EncConfiguration, color_primaries) == SVT2_OFF_COLOR_PRIMARIES,
        "svt2 color_primaries"
    );
    assert!(
        offset_of!(SvtAv2EncConfiguration, qp) == SVT2_OFF_QP,
        "svt2 qp"
    );
    assert!(
        offset_of!(SvtAv2EncConfiguration, scene_change_detection) == SVT2_OFF_SCD,
        "svt2 scene_change_detection"
    );
    assert!(
        offset_of!(SvtAv2EncConfiguration, level_of_parallelism) == SVT2_OFF_LP,
        "svt2 level_of_parallelism"
    );
};

#[link(name = "svtav2")]
unsafe extern "C" {
    pub fn svt_av2_enc_init_handle(
        p_handle: *mut *mut EbComponentType,
        conf_ptr: *mut SvtAv2EncConfiguration,
    ) -> i32;

    pub fn svt_av2_enc_set_parameter(
        svt_enc_component: *mut EbComponentType,
        conf: *mut SvtAv2EncConfiguration,
    ) -> i32;

    pub fn svt_av2_enc_parse_parameter(
        conf: *mut SvtAv2EncConfiguration,
        name: *const i8,
        value: *const i8,
    ) -> i32;

    pub fn svt_av2_enc_init(svt_enc_component: *mut EbComponentType) -> i32;

    pub fn svt_av2_enc_send_picture(
        svt_enc_component: *mut EbComponentType,
        p_buffer: *mut EbBufferHeaderType,
    ) -> i32;

    pub fn svt_av2_enc_get_packet(
        svt_enc_component: *mut EbComponentType,
        p_buffer: *mut *mut EbBufferHeaderType,
        pic_send_done: u8,
    ) -> i32;

    pub fn svt_av2_enc_release_out_buffer(p_buffer: *mut *mut EbBufferHeaderType);

    pub fn svt_av2_enc_deinit(svt_enc_component: *mut EbComponentType) -> i32;

    pub fn svt_av2_enc_deinit_handle(svt_enc_component: *mut EbComponentType) -> i32;
}
