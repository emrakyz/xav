%include "dav1d_x86inc.asm"
%include "scd_ctx.asm"

SECTION_RODATA 64
idx_ab: dw 0,8,16,24,32,40,48,56
        times 24 dw 0
idx_c:  dw 0,8,16,24
        times 28 dw 0
idx_a:  dq 0,2,4,6,8,10,12,14
idx_b:  dq 1,3,5,7,9,11,13,15
idx_t:  dw 0,8,16,24,1,9,17,25,2,10,18,26,3,11,19,27
        dw 4,12,20,28,5,13,21,29,6,14,22,30,7,15,23,31
idx_t8: dd 0,4,8,12,1,5,9,13,2,6,10,14,3,7,11,15
pw_1:   times 32 dw 1
pw_8:   times 32 dw 8
pw_32:  times 32 dw 32
pw_n16: times 32 dw -16
pw_136: times 32 dw 136
pd_128: dq 128.0
pd_40:  dq 40.0
pd_560: dq 560.0
pd_m:   dq 0.001
; x, 0.35x
pd_x:   dq 1.0
pd_l:   dq 0.35

SECTION .text align=64
INIT_ZMM avx512

%macro LD 2
%if MODE == 0
    vpmovzxbw m%[%1], %2
%elif MODE == 1
    vmovdqu64 m%[%1], %2
%else
    vpsrlw    m%[%1], %2, 6
%endif
%endmacro

%macro BF 4
    vpaddw    m%[%1], m%[%3], m%[%4]
    vpsubw    m%[%2], m%[%3], m%[%4]
%endmacro

%macro UP 5
    vpunpckl%1 m%[%2], m%[%4], m%[%5]
    vpunpckh%1 m%[%3], m%[%4], m%[%5]
%endmacro

%macro SA 2
    vpaddw    m%[%1], m%[%1], m%[%eval(%1+1)]
    vpaddw    m%[%eval(%1+2)], m%[%eval(%1+2)], m%[%eval(%1+3)]
    vpaddw    m%[%1]{k2}{z}, m%[%1], m%[%eval(%1+2)]
    vpdpwssd  m%[%2], m%[%1], [pw_1]
%endmacro

%define W0 pq
%define W1 pq+sq
%define W2 pq+sq*2
%define W3 pq+s3q
%define W4 pq+sq*4
%define W5 pq+s5q
%define W6 pq+s3q*2
%define W7 pq+s7q

%macro PC 2-*
%if MODE == %1
%rep %0-1
%rotate 1
    prefetcht0 [W%1+128]
%endrep
%endif
%endmacro

%macro PN 2-*
%if MODE == %1 && SL
%rep %0-1
%rotate 1
%if MODE
    prefetcht0 [tq+uq+%1*64]
%else
    prefetcht0 [tq+%1*64]
%endif
%endrep
%endif
%endmacro

%macro FR 3
%assign SL %1
%assign D0 %2
%assign D1 %2+1
%assign D2 %2+2
%assign D3 %2+3
%assign D4 %2+4
%assign D5 %2+5
%assign D6 %2+6
%assign D7 %2+7
%if SL == 0 && FST == 0
%assign %%i 0
%rep 8
    vmovdqa64 m%[%eval(%2+%%i)], [uq+%%i*64]
%assign %%i %%i+1
%endrep
%else
%if SL
    mov       pq, [hq+P_FP+(SL-1)*8]
%else
    mov       pq, [cxq+C_FP]
%endif
    lea       pq, [pq+iq*PXS]
    LD        D0, [pq]
%if SL
%if MODE
    mov       tq, [hq+P_SZ+P_NP+(SL-1)*8]
%else
    mov       tq, iq
    shl       tq, 5
    add       tq, [hq+P_SZ+P_FP+(SL-1)*8]
%endif
%endif
    PC        0, 0
    PC        1, 6
    PN        1, 0, 1, 3, 4, 5, 6
    LD        D1, [pq+sq]
    PC        2, 6
    LD        D2, [pq+sq*2]
    PC        0, 1
    LD        D3, [pq+s3q]
    PC        1, 7
    LD        D4, [pq+sq*4]
    PN        0, 0
    PC        2, 7
    PN        2, 0
    LD        D5, [pq+s5q]
    PC        0, 2
    PN        0, 2
    PC        1, 0
    LD        D6, [pq+s3q*2]
    PN        0, 3
    PC        2, 0
    LD        D7, [pq+s7q]
    BF        16, 17, D0, D1
    PC        0, 3
    BF        18, 19, D2, D3
    BF        20, 21, D4, D5
    PC        2, 3
    PN        2, 1
    BF        22, 23, D6, D7
    PC        0, 5
    BF        D0, D2, 16, 18
    PN        0, 1
    BF        D1, D3, 17, 19
    BF        D4, D6, 20, 22
    PC        0, 7
    BF        D5, D7, 21, 23
    PC        1, 5
    BF        16, 20, D0, D4
    PC        1, 3, 4
    PC        2, 5
    BF        17, 21, D1, D5
    PC        0, 4
    PC        2, 4
    PN        2, 3
    BF        18, 22, D2, D6
    BF        19, 23, D3, D7
    UP        wd, D0, D1, 16, 17
    PC        0, 6
    UP        wd, D2, D3, 18, 19
    UP        wd, D4, D5, 20, 21
    UP        wd, D6, D7, 22, 23
    PN        2, 4
    UP        dq, 16, 17, D0, D2
    PN        1, 7
    UP        dq, 18, 19, D1, D3
    UP        dq, 20, 21, D4, D6
    UP        dq, 22, 23, D5, D7
    UP        qdq, D0, D1, 16, 20
    UP        qdq, D2, D3, 17, 21
    UP        qdq, D4, D5, 18, 22
    PC        1, 2
    PN        2, 5
    UP        qdq, D6, D7, 19, 23
    PC        2, 2
%if SL
    vmovdqa64 m16, [idx_c]
    vpermw    m16, m16, m%[D7]
    vmovq     [cxq+C_CS+(SL-1)*W_SZ+64+iq], xm16
%endif
    BF        16, 17, D0, D1
    PN        2, 6
    BF        18, 19, D2, D3
    BF        20, 21, D4, D5
    BF        22, 23, D6, D7
    BF        D0, D2, 16, 18
    BF        D1, D3, 17, 19
    BF        D4, D6, 20, 22
    PN        2, 7
    BF        D5, D7, 21, 23
    vmovdqa64 m16, [idx_ab]
    vpermi2w  m16, m%[D0], m%[D4]
    vmovdqu   [cxq+C_AB+SL*A_SZ+iq*2], xm16
%if SL
%assign %%i 0
%rep 8
    vpabsw    m%[%eval(16+%%i)], m%[%eval(%2+%%i)]
%assign %%i %%i+1
%endrep
    vpmaxsw   m16{k1}{z}, m16, m20
    vpmaxsw   m17, m17, m21
    PN        2, 2
    vpmaxsw   m18, m18, m22
    vpmaxsw   m19, m19, m23
    PN        1, 2
    SA        16, %[%eval(23+SL)]
%assign %%i 0
%rep 8
    vpsubw    m%[%eval(%3+%%i)], m%[%eval(%2+%%i)], m%[%eval(%3+%%i)]
    vpabsw    m%[%eval(%3+%%i)], m%[%eval(%3+%%i)]
%assign %%i %%i+1
%endrep
%assign %%i 0
%rep 4
    vpmaxsw   m%[%eval(%3+%%i)], m%[%eval(%3+%%i)], m%[%eval(%3+%%i+4)]
%assign %%i %%i+1
%endrep
    SA        %3, %[%eval(27+SL)]
%endif
%if SL == 4
%assign %%i 0
%rep 8
    vmovdqa64 [uq+%%i*64], m%[%eval(%2+%%i)]
%assign %%i %%i+1
%endrep
%endif
    PC        1, 1
    PC        2, 1
%endif
%endmacro

%macro RP 1
%if %1 || FST
    vmovdqa64 m2, [cxq+C_AB+%1*A_SZ+iq*2+64]
    vmovdqa64 m0, [cxq+C_AB+%1*A_SZ+iq*2]
    vmovdqa64 m1, m6
    vpermi2q  m1, m0, m2
    vpermt2q  m0, m5, m2
    vpaddw    m3, m0, m1
    vpaddw    m3, m3, m7
    vpsrlw    m3, m3, 6
%endif
%if %1
    vpsubw    m2, m3, m4
    vpabsw    m2{k3}{z}, m2
    vpdpwssd  m%[%eval(11+%1)], m2, m8
    vpaddw    m2, m3, [hq+P_CA+(%1-1)*W_SZ+iq]
    vmovdqa64 [hq+P_CA+(%1-1)*W_SZ+iq], m2
    vpaddw    m2, m9, [cxq+C_CS+(%1-1)*W_SZ+62+iq]
    vpaddw    m2, m2, [tq+(%1-1)*W_SZ+iq]
    vpandd    m2, m2, m10
    vpaddw    m2, m2, m2
    vpsubw    m0, m0, m2
    vpsubw    m1, m1, m2
    vpabsw    m0, m0
    vpabsw    m1, m1
    vpmaxsw   m0{k3}{z}, m0, m1
    vpdpwssd  m%[%eval(23+%1)], m0, m8
%endif
%if %1 == 0 && FST == 0
    vmovdqa64 m4, [cxq+C_MN+iq]
%elif %1 == 4
    vmovdqa64 [cxq+C_MN+iq], m3
%else
    vmovdqa64 m4, m3
%endif
%endmacro

%macro MW 2
%if MODE == 1
    vpmaddwd  m%[%1], m8, %2
%else
    vpsrlw    m%[%1], %2, 6
    vpmaddwd  m%[%1], m%[%1], m8
%endif
%endmacro

%macro TP 1
    mov       pq, [hq+P_FP+(%1-1)*8]
    add       pq, s7q
    xor       id, id
%%l:
%if MODE == 0
    vpsadbw   m0, m12, [pq+iq*4]
    vpsadbw   m1, m12, [pq+iq*4+64]
    vpsadbw   m2, m12, [pq+iq*4+128]
    vpsadbw   m3, m12, [pq+iq*4+192]
    vpackusdw m0, m0, m1
    vpackusdw m2, m2, m3
    vpackusdw m0, m0, m2
    vpermd    m0, m11, m0
%else
%assign %%j 0
%rep 4
    MW        %%j, [pq+iq*8+%%j*128]
    MW        4, [pq+iq*8+%%j*128+64]
    vpackusdw m%[%%j], m%[%%j], m4
    vpmaddwd  m%[%%j], m%[%%j], m8
%assign %%j %%j+1
%endrep
    vpackusdw m0, m0, m1
    vpackusdw m2, m2, m3
    vpmaddwd  m0, m0, m8
    vpmaddwd  m2, m2, m8
    vpackusdw m0, m0, m2
    vpermw    m0, m11, m0
%endif
    vmovdqa64 [hq+P_TR+(%1-1)*W_SZ+iq], m0
    add       iq, 64
    cmp       iq, nq
    jb        %%l
%endmacro

%macro HA 2
    vshufps   m9, m%[%1], m%[%2], 0x88
    vshufps   m%[%1], m%[%1], m%[%2], 0xdd
    vpaddd    m%[%1], m%[%1], m9
%endmacro

%macro HS 1
    vextracti64x4 ym31, m%1, 1
    vpaddd    ym%1, ym%1, ym31
    vcvtdq2pd m%1, ym%1
    vextractf64x4 ym31, m%1, 1
    vaddpd    ym%1, ym%1, ym31
    vextractf64x2 xm31, ym%1, 1
    vaddpd    xm%1, xm%1, xm31
    vunpckhpd xm31, xm%1, xm%1
    vaddsd    xm%1, xm%1, xm31
%endmacro

%macro CR 2
%assign %%c 0
%rep 4
%assign %%j 0
%rep 8
    mov       pd, [cxq+C_CT+%%c*128+%%j*16]
    mov       s5d, [cxq+C_CT+%%c*128+%%j*16+8]
    kmovd     k4, [cxq+C_CT+%%c*128+%%j*16+4]
    kmovd     k5, [cxq+C_CT+%%c*128+%%j*16+12]
    vmovdqu16 m%[%%j]{k4}{z}, [hq+pq+P_CA+(%1-1)*W_SZ]
    vmovdqu16 m%[%%j]{k5}, [hq+s5q+P_CA+(%1-1)*W_SZ-32]
    vpmaddwd  m%[%%j], m%[%%j], m8
%assign %%j %%j+1
%endrep
    HA        0, 1
    HA        2, 3
    HA        4, 5
    HA        6, 7
    HA        0, 2
    HA        4, 6
    vshufi64x2 m1, m0, m4, 0x88
    vshufi64x2 m0, m0, m4, 0xdd
    vpaddd    m0, m0, m1
    vcvtdq2ps m0, m0
    vmulps    m0, m0, [cxq+gq*2+C_WT+%%c*64]
    vcvtps2dq m0, m0
    vpmovdw   [%2+%%c*32], m0
%assign %%c %%c+1
%endrep
%endmacro

%macro PASS 1
%assign FST %1
%assign %%f 0
%rep 4
    vmovdqa64 m%[%eval(24+%%f)], [hq+P_IA+%%f*64]
    vmovdqa64 m%[%eval(28+%%f)], [hq+P_IE+%%f*64]
%assign %%f %%f+1
%endrep
    kxnord    k2, k2, k2
    xor       id, id
    lea       uq, [cxq+C_CO]
    mov       nq, [cxq+C_NF]
%%g:
    FR        0, 0, 8
    FR        1, 8, 0
    FR        2, 0, 8
    FR        3, 8, 0
    FR        4, 0, 8
    add       uq, 512
    add       iq, 8
    cmp       iq, nq
    jb        %%g
    mov       nq, [cxq+C_NT]
    kmovd     k2, [cxq+C_KT]
    cmp       iq, nq
    jb        %%g
    lea       tq, [hq+P_TR]
    lea       pq, [cxq+C_CS+62]
    cmp       rd, [cxq+C_HB]
    cmove     tq, pq
%assign %%f 0
%rep 4
    movzx     pd, word [tq+%%f*W_SZ]
    mov       [cxq+C_CS+%%f*W_SZ+62], pw
%assign %%f %%f+1
%endrep
%assign %%f 0
%rep 4
    vmovdqa64 [hq+P_IE+%%f*64], m%[%eval(28+%%f)]
    vmovdqa64 m%[%eval(12+%%f)], [hq+P_IP+%%f*64]
%assign %%f %%f+1
%endrep
    vmovdqa64 m5, [idx_a]
    vmovdqa64 m6, [idx_b]
    vmovdqa64 m7, [pw_32]
    vmovdqa64 m8, [pw_1]
    vmovdqa64 m9, [pw_8]
    vmovdqa64 m10, [pw_n16]
    xor       id, id
    lea       pq, [cxq+C_RM]
%%r:
    kmovd     k3, [pq]
    RP        0
    RP        1
    RP        2
    RP        3
    RP        4
    add       pq, 4
    add       iq, 64
    cmp       iq, nq
    jb        %%r
%assign %%f 0
%rep 4
    vmovdqa64 [hq+P_IP+%%f*64], m%[%eval(12+%%f)]
    vmovdqa64 [hq+P_IA+%%f*64], m%[%eval(24+%%f)]
%assign %%f %%f+1
%endrep
    cmp       rd, 1
    je        %%e
%if MODE
    vmovdqa64 m11, [idx_t]
%else
    vpxord    m12, m12, m12
    vmovdqa64 m11, [idx_t8]
%endif
    TP        1
    TP        2
    TP        3
    TP        4
    lea       pq, [sq*8]
    vpbroadcastq m0, pq
    vpaddq    m0, m0, [hq+P_FP]
    vmovdqa64 [hq+P_FP], m0
%if FST
    mov       pq, [cxq+C_HE]
    vmovdqa64 [pq+P_FP], m0
%endif
%%e:
%endmacro

%macro COST 2
%assign MODE %2
%if MODE
%define PXS 8
%else
%define PXS 4
%endif
ALIGN 64
cglobal %1, 1, 15, 32, cx, s, s3, i, n, p, s5, y, b, g, t, h, u, r, s7
    mov       sq, [cxq+C_ST]
    lea       s3q, [sq*3]
    lea       s7q, [s3q+sq*4]
    mov       pd, 0xfefefefe
    kmovd     k1, pd
    vpxord    m0, m0, m0
    lea       hq, [cxq+C_PS]
    lea       pq, [cxq+C_CO]
    vpbroadcastq ym2, pq
    lea       pq, [cxq+C_FP+8]
.in:
    vmovdqu   ym1, [pq]
    vpsubq    ym3, ym1, ym2
    vmovdqa   [hq+P_FP], ym1
    vmovdqa   [hq+P_NP], ym3
%assign %%f 0
%rep 12
    vmovdqa64 [hq+P_IA+%%f*64], m0
%assign %%f %%f+1
%endrep
    add       pq, 32
    add       hq, P_SZ
    cmp       hq, [cxq+C_HE]
    jb        .in
%assign %%f 0
%rep 4
    mov       word [cxq+C_CS+%%f*W_SZ+62], 1024<<(2*!!MODE)
%assign %%f %%f+1
%endrep
    lea       bq, [cxq+C_RH]
    xor       gd, gd
    mov       rd, [cxq+C_HB]
    movzx     yd, byte [bq]
.top:
    lea       s5q, [sq*5]
    lea       hq, [cxq+C_PS]
    PASS      1
    add       hq, P_SZ
    cmp       hq, [cxq+C_HE]
    jae       .re
.pass:
    PASS      0
    add       hq, P_SZ
    cmp       hq, [cxq+C_HE]
    jb        .pass
.re:
    lea       pq, [sq*8]
    add       [cxq+C_FP], pq
    dec       rd
    dec       yd
    jnz       .top
    lea       hq, [cxq+C_PS]
    vpxord    m10, m10, m10
.band:
%assign %%f 1
%rep 4
    CR        %%f, hq+gq+P_GR+(%%f-1)*G_SZ
%assign %%f %%f+1
%endrep
    xor       id, id
.cl:
%assign %%f 0
%rep 4
    vmovdqa64 [hq+P_CA+%%f*W_SZ+iq], m10
%assign %%f %%f+1
%endrep
    add       iq, 64
    cmp       iq, nq
    jb        .cl
    add       hq, P_SZ
    cmp       hq, [cxq+C_HE]
    jb        .band
    add       gd, 128
    inc       bq
    movzx     yd, byte [bq]
    test      yd, yd
    jnz       .top
    mov       bq, [cxq+C_O]
    mov       nq, [cxq+C_OL]
    lea       pq, [cxq+C_GR]
    lea       hq, [cxq+C_PS]
    vmovdqa64 m8, [pw_1]
    vmovdqa64 m9, [pw_136]
.sp:
    lea       yq, [hq+P_IA]
    lea       tq, [hq+P_GR]
.sc:
%assign %%i 2
%rep 6
    vpxord    m%[%%i], m%[%%i], m%[%%i]
%assign %%i %%i+1
%endrep
    vpxord    m10, m10, m10
    xor       id, id
.co:
    vmovdqa64 m0, [pq+iq]
    vmovdqa64 m1, [tq+iq]
    vpmaxsw   m11, m0, m1
    vpcmpgtw  k4, m11, m9
    vmovdqu16 m0{k4}{z}, m0
    vmovdqu16 m1{k4}{z}, m1
    vpaddw    m10{k4}, m10, m8
    vpdpwssd  m3, m0, m8
    vpdpwssd  m4, m1, m8
    vpdpwssd  m5, m0, m1
    vpdpwssd  m6, m0, m0
    vpdpwssd  m7, m1, m1
    add       iq, 64
    cmp       iq, gq
    jb        .co
    vpmaddwd  m2, m10, m8
    HS        2
    HS        3
    HS        4
    HS        5
    HS        6
    HS        7
    vmulsd    xm5, xm5, xm2
    vmulsd    xm6, xm6, xm2
    vmulsd    xm7, xm7, xm2
    vfnmadd231sd xm5, xm3, xm4
    vfnmadd231sd xm6, xm3, xm3
    vfnmadd231sd xm7, xm4, xm4
    vmulsd    xm6, xm6, xm7
    vsqrtsd   xm6, xm6, xm6
    vmulsd    xm2, xm2, xm2
    vmulsd    xm2, xm2, [pd_128]
    vsubsd    xm5, xm6, xm5
    vcmpsd    k4, xm2, xm6, 1
    vmulsd    xm3, xm6, [pd_m]
    vmaxsd    xm5, xm5, xm3
    vmulsd    xm6, xm6, [pd_l]
    vdivsd    xm6{k4}{z}, xm6, xm5
    vmaxsd    xm6, xm6, [pd_x]
    vmovdqa64 m0, [yq]
    vmovdqa64 m1, [yq+256]
    vmovdqa64 m2, [yq+512]
    HS        0
    HS        1
    HS        2
    vmovsd    xm3, [cxq+C_Q]
    vmulsd    xm0, xm0, xm3
    vmulsd    xm1, xm1, xm3
    vmulsd    xm2, xm2, xm3
    vmulsd    xm2, xm2, [cxq+C_QI]
    vmaxsd    xm0, xm0, [pd_40]
    vminsd    xm0, xm0, [pd_560]
    vmulsd    xm0, xm0, xm6
    vcvtsd2ss xm0, xm0, xm0
    vcvtsd2ss xm1, xm1, xm1
    vcvtsd2ss xm2, xm2, xm2
    vmovss    [bq], xm1
    vmovss    [bq+nq], xm2
    vmovss    [bq+nq*2], xm0
    add       bq, 4
    mov       pq, tq
    add       tq, G_SZ
    add       yq, 64
    lea       uq, [hq+P_IE]
    cmp       yq, uq
    jb        .sc
    add       hq, P_SZ
    cmp       hq, [cxq+C_HE]
    jb        .sp
    mov       [cxq+C_O], bq
    xor       id, id
.gc:
    vmovdqa64 m0, [pq+iq]
    vmovdqa64 [cxq+C_GR+iq], m0
    add       iq, 64
    cmp       iq, gq
    jb        .gc
    RET
%endmacro

COST scd_cost, 0
COST scd_cost16, 1
COST scd_cost16s, 2
