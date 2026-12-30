%include "dav1d_x86inc.asm"
%include "scd_ctx.asm"

%define PF 128

SECTION_RODATA 64
ac_1:   times 2 dw 0,-1,-1,-1,-1,-1,-1,-1
lane0:  dq -1,-1,0,0
pw_1:   times 16 dw 1
pw_8:   times 16 dw 8
pw_32:  times 16 dw 32
pw_n16: times 16 dw -16
pw_136: times 16 dw 136
cmask:  times 16 dw -1
        times 16 dw 0
idx_d:  dd 0,4,1,5,2,6,3,7
shf_w:  times 2 db 0,1,8,9,2,3,10,11,4,5,12,13,6,7,14,15
pd_128: dq 128.0
pd_40:  dq 40.0
pd_560: dq 560.0
pd_m:   dq 0.001
; x, 0.35x
pd_x:   dq 1.0
pd_l:   dq 0.35

SECTION .text align=64
INIT_YMM avx2

%macro LD 2
%if MODE == 0
    vpmovzxbw m%[%1], %2
%elif MODE == 1
    vmovdqu   m%[%1], %2
%else
    vmovdqu   m%[%1], %2
    vpsrlw    m%[%1], m%[%1], 6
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

%macro SA 1
    vpaddw    m8, m8, m9
    vpaddw    m10, m10, m11
    vpaddw    m8, m8, m10
%if TAIL
    vpand     m8, m8, [lane0]
%endif
    vpmaddwd  m8, m8, [pw_1]
    vpaddd    m8, m8, [%1]
    vmovdqa   [%1], m8
%endmacro

%macro FR 1
%assign SL %1
%if SL
    mov       pq, [hq+P_FP+(SL-1)*8]
%else
    mov       pq, [cxq+C_FP]
%endif
    lea       pq, [pq+iq*PXS]
    prefetcht0 [pq+PF]
    prefetcht0 [pq+sq+PF]
    prefetcht0 [pq+sq*2+PF]
    prefetcht0 [pq+s3q+PF]
    prefetcht0 [pq+sq*4+PF]
    prefetcht0 [pq+s5q+PF]
    prefetcht0 [pq+s3q*2+PF]
    prefetcht0 [pq+s7q+PF]
%if SL
%if MODE
    mov       tq, [hq+P_SZ+P_NP+(SL-1)*8]
%assign %%i 0
%rep 4
    prefetcht0 [tq+uq+%%i*64]
%assign %%i %%i+1
%endrep
%else
    mov       tq, iq
    shl       tq, 5
    add       tq, [hq+P_SZ+P_FP+(SL-1)*8]
    prefetcht0 [tq]
    prefetcht0 [tq+64]
%endif
%endif
    LD        0, [pq]
    LD        1, [pq+sq]
    LD        2, [pq+sq*2]
    LD        3, [pq+s3q]
    LD        4, [pq+sq*4]
    LD        5, [pq+s5q]
    LD        6, [pq+s3q*2]
    LD        7, [pq+s7q]
    BF        8, 9, 0, 1
    BF        10, 11, 2, 3
    BF        12, 13, 4, 5
    BF        14, 15, 6, 7
    BF        0, 2, 8, 10
    BF        1, 3, 9, 11
    BF        4, 6, 12, 14
    BF        5, 7, 13, 15
    BF        8, 12, 0, 4
    BF        9, 13, 1, 5
    BF        10, 14, 2, 6
    BF        11, 15, 3, 7
    UP        wd, 0, 1, 8, 9
    UP        wd, 2, 3, 10, 11
    UP        wd, 4, 5, 12, 13
    UP        wd, 6, 7, 14, 15
    UP        dq, 8, 9, 0, 2
    UP        dq, 10, 11, 1, 3
    UP        dq, 12, 13, 4, 6
    UP        dq, 14, 15, 5, 7
    UP        qdq, 0, 1, 8, 12
    UP        qdq, 2, 3, 9, 13
    UP        qdq, 4, 5, 10, 14
    UP        qdq, 6, 7, 11, 15
%if SL
    vextracti128 xm8, m7, 1
    vpunpcklwd xm8, xm7, xm8
    vmovd     [cxq+C_CS+(SL-1)*W_SZ+64+iq], xm8
%endif
    BF        8, 9, 0, 1
    BF        10, 11, 2, 3
    BF        12, 13, 4, 5
    BF        14, 15, 6, 7
    BF        0, 2, 8, 10
    BF        1, 3, 9, 11
    BF        4, 6, 12, 14
    BF        5, 7, 13, 15
    vpunpcklwd m8, m0, m4
    vextracti128 xm9, m8, 1
    vpunpcklwd xm8, xm8, xm9
    vmovq     [cxq+C_AB+SL*A_SZ+iq*2], xm8
%if SL
%assign %%i 0
%rep 8
    vpabsw    m%[%eval(8+%%i)], m%[%%i]
%assign %%i %%i+1
%endrep
    vpmaxsw   m8, m8, m12
    vpand     m8, m8, [ac_1]
    vpmaxsw   m9, m9, m13
    vpmaxsw   m10, m10, m14
    vpmaxsw   m11, m11, m15
    SA        hq+P_IA+(SL-1)*64
%if SL == 1 && FST == 0
    %define SRC uq
%else
    %define SRC cxq+C_PV
%endif
%assign %%i 0
%rep 8
    vpsubw    m%[%eval(8+%%i)], m%[%%i], [SRC+%%i*32]
    vpabsw    m%[%eval(8+%%i)], m%[%eval(8+%%i)]
%assign %%i %%i+1
%endrep
%endif
%if SL == 4
    %define DST uq
%else
    %define DST cxq+C_PV
%endif
%assign %%i 0
%rep 8
    vmovdqa   [DST+%%i*32], m%[%%i]
%assign %%i %%i+1
%endrep
%if SL
    vpmaxsw   m8, m8, m12
    vpmaxsw   m9, m9, m13
    vpmaxsw   m10, m10, m14
    vpmaxsw   m11, m11, m15
    SA        hq+P_IE+(SL-1)*64
%endif
%endmacro

%macro GRP 1
%assign TAIL %1
%if FST
    FR        0
%endif
    FR        1
    FR        2
    FR        3
    FR        4
%endmacro

%macro RP 1
%assign SL %1
%if SL || FST
    vmovdqa   m0, [cxq+C_AB+%1*A_SZ+iq*2]
    vmovdqa   m2, [cxq+C_AB+%1*A_SZ+iq*2+32]
    vshufps   m1, m0, m2, 0xdd
    vshufps   m0, m0, m2, 0x88
    vpermq    m1, m1, 0xd8
    vpermq    m0, m0, 0xd8
    vpaddw    m3, m0, m1
    vpaddw    m3, m3, [pw_32]
    vpsrlw    m3, m3, 6
%endif
%if SL
    vpsubw    m2, m3, m4
    vpabsw    m2, m2
    vpand     m2, m2, m5
    vpmaddwd  m2, m2, m6
    vpaddd    m%[%eval(7+SL)], m%[%eval(7+SL)], m2
    vpaddw    m2, m3, [hq+P_CA+(SL-1)*W_SZ+iq]
    vmovdqa   [hq+P_CA+(SL-1)*W_SZ+iq], m2
    vmovdqu   m2, [cxq+C_CS+(SL-1)*W_SZ+62+iq]
    vpaddw    m2, m2, [tq+(SL-1)*W_SZ+iq]
    vpaddw    m2, m2, [pw_8]
    vpand     m2, m2, m7
    vpaddw    m2, m2, m2
    vpsubw    m0, m0, m2
    vpsubw    m1, m1, m2
    vpabsw    m0, m0
    vpabsw    m1, m1
    vpmaxsw   m0, m0, m1
    vpand     m0, m0, m5
    vpmaddwd  m0, m0, m6
    vpaddd    m%[%eval(11+SL)], m%[%eval(11+SL)], m0
%endif
%if SL == 0 && FST == 0
    vmovdqa   m4, [cxq+C_MN+iq]
%elif SL == 4
    vmovdqa   [cxq+C_MN+iq], m3
%else
    vmovdqa   m4, m3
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
    vpsadbw   m0, m5, [pq+iq*4]
    vpsadbw   m1, m5, [pq+iq*4+32]
    vpsadbw   m2, m5, [pq+iq*4+64]
    vpsadbw   m3, m5, [pq+iq*4+96]
    vpackusdw m0, m0, m1
    vpackusdw m2, m2, m3
    vpackusdw m0, m0, m2
    vpermd    m0, m6, m0
%else
%assign %%j 0
%rep 4
%if MODE == 1
    vpmaddwd  m%[%%j], m8, [pq+iq*8+%%j*64]
    vpmaddwd  m4, m8, [pq+iq*8+%%j*64+32]
%else
    vmovdqu   m%[%%j], [pq+iq*8+%%j*64]
    vmovdqu   m4, [pq+iq*8+%%j*64+32]
    vpsrlw    m%[%%j], m%[%%j], 6
    vpsrlw    m4, m4, 6
    vpmaddwd  m%[%%j], m%[%%j], m8
    vpmaddwd  m4, m4, m8
%endif
    vpackusdw m%[%%j], m%[%%j], m4
    vpmaddwd  m%[%%j], m%[%%j], m8
%assign %%j %%j+1
%endrep
    vpackusdw m0, m0, m1
    vpackusdw m2, m2, m3
    vpmaddwd  m0, m0, m8
    vpmaddwd  m2, m2, m8
    vpackusdw m0, m0, m2
    vpermq    m0, m0, 0xd8
    vpshufb   m0, m0, m6
%endif
    vmovdqa   [hq+P_TR+(%1-1)*W_SZ+iq], m0
    add       iq, 32
    cmp       iq, nq
    jb        %%l
%endmacro

%macro HA 2
    vshufps   m9, m%[%1], m%[%2], 0x88
    vshufps   m%[%1], m%[%1], m%[%2], 0xdd
    vpaddd    m%[%1], m%[%1], m9
%endmacro

%macro HS 1
    vextracti128 xm15, m%1, 1
    vcvtdq2pd m%1, xm%1
    vcvtdq2pd m15, xm15
    vaddpd    m%1, m%1, m15
    vextractf128 xm15, m%1, 1
    vaddpd    xm%1, xm%1, xm15
    vunpckhpd xm15, xm%1, xm%1
    vaddsd    xm%1, xm%1, xm15
%endmacro

%macro CR 2
%assign %%c 0
%rep 8
%assign %%j 0
%rep 8
    mov       pd, [cxq+C_CT+%%c*64+%%j*8]
    mov       s5d, [cxq+C_CT+%%c*64+%%j*8+4]
    vmovdqu   m%[%%j], [hq+pq+P_CA+(%1-1)*W_SZ]
    vpand     m%[%%j], m%[%%j], [nq+s5q]
    vpmaddwd  m%[%%j], m%[%%j], m8
%assign %%j %%j+1
%endrep
    HA        0, 1
    HA        2, 3
    HA        4, 5
    HA        6, 7
    HA        0, 2
    HA        4, 6
    vperm2i128 m1, m0, m4, 0x20
    vperm2i128 m0, m0, m4, 0x31
    vpaddd    m0, m0, m1
    vcvtdq2ps m0, m0
    vmulps    m0, m0, [cxq+gq*2+C_WT+%%c*32]
%if %%c & 1
    vcvtps2dq m0, m0
    vpackusdw m10, m10, m0
    vmovdqa   [%2+(%%c-1)*16], m10
%else
    vcvtps2dq m10, m0
%endif
%assign %%c %%c+1
%endrep
%endmacro

%macro PASS 1
%assign FST %1
    xor       id, id
    lea       uq, [cxq+C_CO]
    mov       nq, [cxq+C_NF]
%%g:
    GRP       0
    add       uq, 256
    add       iq, 4
    cmp       iq, nq
    jb        %%g
    mov       nq, [cxq+C_NT]
    cmp       iq, nq
    jae       %%n
    GRP       1
%%n:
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
    vmovdqa   m%[%eval(8+%%f)], [hq+P_IP+%%f*64]
    vmovdqa   m%[%eval(12+%%f)], [hq+P_IA+%%f*64]
%assign %%f %%f+1
%endrep
    vmovdqa   m6, [pw_1]
    vmovdqa   m7, [pw_n16]
    xor       id, id
%%r:
    vmovdqa   m5, [cxq+C_RM+iq]
    RP        0
    RP        1
    RP        2
    RP        3
    RP        4
    add       iq, 32
    cmp       iq, nq
    jb        %%r
%assign %%f 0
%rep 4
    vmovdqa   [hq+P_IP+%%f*64], m%[%eval(8+%%f)]
    vmovdqa   [hq+P_IA+%%f*64], m%[%eval(12+%%f)]
%assign %%f %%f+1
%endrep
    cmp       rd, 1
    je        %%e
%if MODE
    vmovdqa   m8, [pw_1]
    vmovdqa   m6, [shf_w]
%else
    vpxor     m5, m5, m5
    vmovdqa   m6, [idx_d]
%endif
    TP        1
    TP        2
    TP        3
    TP        4
    lea       pq, [sq*8]
    vmovq     xm0, pq
    vpbroadcastq m0, xm0
    vpaddq    m1, m0, [hq+P_NP]
    vpaddq    m0, m0, [hq+P_FP]
    vmovdqa   [hq+P_NP], m1
    vmovdqa   [hq+P_FP], m0
%if FST
    mov       pq, [cxq+C_HE]
    vmovdqa   [pq+P_NP], m1
    vmovdqa   [pq+P_FP], m0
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
cglobal %1, 1, 15, 16, cx, s, s3, i, n, p, s5, y, b, g, t, h, u, r, s7
    mov       sq, [cxq+C_ST]
    lea       s3q, [sq*3]
    lea       s7q, [s3q+sq*4]
    vpxor     m0, m0, m0
    lea       hq, [cxq+C_PS]
    lea       pq, [cxq+C_CO]
    vmovq     xm2, pq
    vpbroadcastq m2, xm2
    lea       pq, [cxq+C_FP+8]
.in:
    vmovdqu   m1, [pq]
    vpsubq    m3, m1, m2
    vmovdqa   [hq+P_FP], m1
    vmovdqa   [hq+P_NP], m3
%assign %%f 0
%rep 12
    vmovdqa   [hq+P_IA+%%f*64], m0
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
    lea       nq, [cmask]
    vmovdqa   m8, [pw_1]
.band:
%assign %%f 1
%rep 4
    CR        %%f, hq+gq+P_GR+(%%f-1)*G_SZ
%assign %%f %%f+1
%endrep
    vpxor     m0, m0, m0
    xor       id, id
.cl:
%assign %%f 0
%rep 4
    vmovdqa   [hq+P_CA+%%f*W_SZ+iq], m0
%assign %%f %%f+1
%endrep
    add       iq, 32
    cmp       iq, [cxq+C_NT]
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
.sp:
    lea       yq, [hq+P_IA]
    lea       tq, [hq+P_GR]
.sc:
%assign %%i 3
%rep 5
    vpxor     m%[%%i], m%[%%i], m%[%%i]
%assign %%i %%i+1
%endrep
    vmovdqa   m8, [pw_1]
    vmovdqa   m9, [pw_136]
    vpxor     m10, m10, m10
    xor       id, id
.co:
    vmovdqa   m0, [pq+iq]
    vmovdqa   m1, [tq+iq]
    vpmaxsw   m11, m0, m1
    vpcmpgtw  m11, m11, m9
    vpand     m0, m0, m11
    vpand     m1, m1, m11
    vpsubw    m10, m10, m11
    vpmaddwd  m2, m0, m8
    vpmaddwd  m11, m1, m8
    vpmaddwd  m12, m0, m1
    vpmaddwd  m13, m0, m0
    vpmaddwd  m14, m1, m1
    vpaddd    m3, m3, m2
    vpaddd    m4, m4, m11
    vpaddd    m5, m5, m12
    vpaddd    m6, m6, m13
    vpaddd    m7, m7, m14
    add       iq, 32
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
    vcmpsd    xm2, xm2, xm6, 1
    vmulsd    xm3, xm6, [pd_m]
    vmaxsd    xm5, xm5, xm3
    vmulsd    xm6, xm6, [pd_l]
    vdivsd    xm6, xm6, xm5
    vandpd    xm6, xm6, xm2
    vmaxsd    xm6, xm6, [pd_x]
    vmovdqa   m0, [yq]
    vmovdqa   m1, [yq+256]
    vmovdqa   m2, [yq+512]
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
    vmovdqa   m0, [pq+iq]
    vmovdqa   [cxq+C_GR+iq], m0
    add       iq, 32
    cmp       iq, gq
    jb        .gc
    RET
%endmacro

COST scd_cost, 0
COST scd_cost16, 1
COST scd_cost16s, 2
