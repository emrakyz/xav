%include "dav1d_x86inc.asm"

SECTION_RODATA 64

; unpack restores order
b_pack:   db  0,  2,  4,  6,  8, 10, 12, 14, 64, 66, 68, 70, 72, 74, 76, 78
          db 16, 18, 20, 22, 24, 26, 28, 30, 80, 82, 84, 86, 88, 90, 92, 94
          db 32, 34, 36, 38, 40, 42, 44, 46, 96, 98,100,102,104,106,108,110
          db 48, 50, 52, 54, 56, 58, 60, 62,112,114,116,118,120,122,124,126
q_pack:   dq 0, 4, 1, 5, 2, 6, 3, 7
%macro ZIP 2
%1:
%assign %%i %2
%rep 16
    dw %%i, %%i+32
%assign %%i %%i+1
%endrep
%endmacro
ZIP w_zip0, 0
ZIP w_zip1, 16
w_rare:   times 32 dw 256 << 6
w_index:
%assign i 0
%rep 32
    dw i
%assign i i+1
%endrep
b_even:
%assign i 0
%rep 64
    db i
%assign i i+2
%endrep
b_min_l:  times 4 db -64
b_max_l:  times 4 db 63
b_min:    times 4 db -32
b_max:    times 4 db 31
b_ff:     times 4 db 255
w_1:      times 2 dw 1
w_255:    times 2 dw 255
w_far8:   times 2 dw 32 << 8
w_far10:  times 2 dw 32 << 6
w_256:    times 2 dw 256
w_hi:     times 2 dw 0xff00
w_32:     times 2 dw 32
w_far:    times 2 dw 16 << 8

cextern ffv1_quant
cextern ffv1_tab

%define Q_TOP 320
%define Q_WT  384
%define Q_SZ  448
%define T_BINS 256
%define T_LEN  (T_BINS + 56)
%define T_SIGN (T_BINS + 1024*64)
; Syms
%define S_POS  3328
%define S_FAR  4992
%define S_CNT  6720
%define S_RARE 6724
; far halves follow near ones
%define FAR (30876*16)
; Eng
%define E_RNG 0
%define E_LOW 16
%define E_SRC 32
%define E_SUM 96
%define E_BIN 192

SECTION .text

; context * 4 | residual << 20, pass 1 | flag << 16
%macro PUT 4
    vpcmpw        k4, m%1, m31, 5
    vpsubw        m%2{k4}, m31, m%2
    vpabsw        m%1, m%1
%if BITS == 10
    vpsllw        m%2, m%2, 6
%endif
    vpsllw        m%1, m%1, 2
    vpabsw        m15, m%2
%if LIST
    kmovd         k4, %4
    vpcmpuw       k5{k4}, m15, m16, 5
%if BITS == 10
    vpcmpuw       k6{k4}, m15, [w_rare], 5
%endif
%else
    vpcmpuw       k5, m15, m16, 5
%if BITS == 10
    vpcmpuw       k6, m15, [w_rare], 5
%endif
%endif
%if BITS == 8
    vpsraw        m%2, m%2, 2
%endif
    vpsrlw        m%2, m%2, 2
%if LIST
    vpcompressw   m10{k5}{z}, m26
    kmovd         nd, k5
    vpaddw        m26, m26, m25
    vmovdqu64     [farq], m10
    popcnt        nd, nd
    lea           farq, [farq + nq*2]
%if BITS == 10
    kord          k7, k7, k6
%endif
%else
    vpsubw        m%2{k5}, m%2, m12
%if BITS == 10
    vpsubw        m%2{k6}, m%2, m12
%endif
%endif
    vmovdqa64     m15, m29
    vpermi2w      m15, m%1, m%2
    vpermt2w      m%1, m30, m%2
    vmovdqu64     [outq + %3], m15
    vmovdqu64     [outq + %3 + 64], m%1
%endmacro

%macro RES 4
    vpminsw       m9, m%1, m%2
    vpmaxsw       m10, m%1, m%2
    vpaddw        m11, m%1, m%2
    vpsubw        m11, m11, m%3
    vpminsw       m10, m10, m11
    vpmaxsw       m9, m9, m10
    vpsubw        m9, m9, [cq + %4]
%endmacro

; reads up to 126 bytes past end
%macro ROW 4
%assign BITS %3
%assign LIST %4
%assign B    (BITS + 7) / 8
%if LIST
cglobal ffv1_%1%3, 7, 13, 32, c, t, tt, w, last, out, down, qu, far, n, lo, hi, base
    mov           baseq, outq
    lea           farq, [outq + S_FAR]
    mov           lod, -1
    mov           hid, -1
    vmovdqa64     m26, [w_index]
    vpbroadcastd  m25, [w_32]
%if BITS == 10
    kxord         k7, k7, k7
%endif
%else
cglobal ffv1_%1%3, 7, 8, 32, c, t, tt, w, last, out, down, qu
%endif
    lea           quq, [ffv1_quant + %2*Q_SZ]
    vpbroadcastd  m16, [w_far%3]
    vpxor         xm31, xm31, xm31
%if %2 == 0
    vpbroadcastd  m17, [b_min_l]
    vpbroadcastd  m18, [b_max_l]
    vmovdqa64     m22, [quq + Q_TOP]
%endif
    vpbroadcastd  m19, [b_min]
    vpbroadcastd  m20, [b_max]
    vmovdqa64     m21, [quq]
    vmovdqa64     m23, [quq + 64]
    vmovdqa64     m24, [quq + 128]
    vpbroadcastd  m27, [quq + Q_WT]
%if BITS == 8
    vmovdqa64     m28, [q_pack]
%else
    vmovdqa64     m28, [b_pack]
%endif
    vmovdqa64     m29, [w_zip0]
    vmovdqa64     m30, [w_zip1]
    kxnorq        k3, k3, k3
    kaddq         k1, k3, k3
    kaddq         k2, k1, k1
    kandnq        k4, k2, k1
%if BITS == 8
    vpbroadcastb  m0, [tq]
    vpbroadcastb  m2, [ttq]
    vmovdqu8      m1{k4}{z}, m0
%else
    vpbroadcastw  m0, [tq]
    vpbroadcastw  m2, [ttq]
    vmovdqu16     m1{k4}{z}, m0
%endif
.loop:
    sub           wq, 64
    jg            .more
    kmovq         k3, lastq
%if LIST
    lea           nd, [wq + 64]
    mov           hiq, -1
    bzhi          hiq, hiq, nq
    mov           lod, hid
    shr           hiq, 32
%endif
.more:
    prefetcht1    [cq + downq]
%if BITS == 10
    prefetcht1    [cq + downq + 64]
%endif
%if BITS == 8
    vmovdqu8      m0{k1}, [cq - 1]
    vmovdqu8      m1{k2}, [cq - 2]
    vmovdqu8      m2{k1}, [tq - 1]
    vmovdqa64     m7, m0
    vmovdqa64     m8, m2
    vmovdqu8      m9, [tq]
    vmovdqu8      m10, [tq + 1]
    vmovdqu8      m11, [ttq]
    vpminub       m3, m7, m9
    vpmaxub       m4, m7, m9
    vpsubusb      m5, m8, m3
    vpsubb        m3, m4, m3
    vpminub       m5, m5, m3
    vpsubb        m4, m4, m5
    vpsubb        m6, m4, [cq]
    vpermq        m6, m28, m6
%else
    vmovdqu16     m0{k1}, [cq - 2]
    vmovdqu16     m1{k2}, [cq - 4]
    vmovdqu16     m2{k1}, [tq - 2]
    vmovdqu64     m3, [cq + 62]
    vmovdqu64     m4, [tq + 62]
    vmovdqu64     m5, [tq]
    vmovdqu64     m6, [tq + 64]
    vmovdqu64     m10, [tq + 2]
    vmovdqu64     m11, [ttq]
    vmovdqa64     m7, m28
    vmovdqa64     m8, m28
    vmovdqa64     m9, m28
    vpermi2b      m7, m0, m3
    vpermi2b      m8, m2, m4
    vpermi2b      m9, m5, m6
    vpermt2b      m10, m28, [tq + 66]
    vpermt2b      m1, m28, [cq + 60]
    vpermt2b      m11, m28, [ttq + 64]
%endif
    kxnorq        k1, k1, k1
    kxnorq        k2, k2, k2
    vpsubb        m12, m7, m8
    vpsubb        m13, m8, m9
    vpsubb        m14{k3}{z}, m9, m10
    vpsubb        m1, m1, m7
    vpsubb        m11, m11, m9
%if %2
    vpmaxsb       m12, m12, m19
    vpminsb       m12, m12, m20
    vpermb        m12, m12, m21
%else
    vpmaxsb       m12, m12, m17
    vpminsb       m12, m12, m18
    vpermi2b      m12, m21, m22
%endif
    vpmaxsb       m13, m13, m19
    vpmaxsb       m14, m14, m19
    vpmaxsb       m1, m1, m19
    vpmaxsb       m11, m11, m19
    vpminsb       m13, m13, m20
    vpminsb       m14, m14, m20
    vpminsb       m1, m1, m20
    vpminsb       m11, m11, m20
    vpermb        m13, m13, m23
    vpermb        m14, m14, m24
    vpermb        m1, m1, [quq + 192]
    vpermb        m11, m11, [quq + 256]
    vpaddb        m12, m12, m13
    vpaddb        m14, m14, m1
    vpaddb        m14, m14, m11
%if BITS == 8
    vpermq        m12, m28, m12
    vpermq        m14, m28, m14
%endif
    vpunpcklbw    m7, m12, m14
    vpunpckhbw    m8, m12, m14
    vpmaddubsw    m7, m27, m7
    vpmaddubsw    m8, m27, m8
    vpternlogd    m12, m12, m12, 0xff
%if BITS == 8
    vpunpcklbw    m9, m31, m6
    PUT           7, 9, 0, lod
    vpunpckhbw    m9, m31, m6
    PUT           8, 9, 128, hid
%else
    RES           0, 5, 2, 0
    PUT           7, 9, 0, lod
    RES           3, 6, 4, 64
    PUT           8, 9, 128, hid
%endif
    add           cq, 64*B
    add           tq, 64*B
    add           ttq, 64*B
    add           outq, 256
    test          wq, wq
    jg            .loop
%if LIST
    lea           nq, [baseq + S_FAR]
    sub           farq, nq
    shr           fard, 1
    mov           [baseq + S_CNT], fard
%if BITS == 10
    kmovd         [baseq + S_RARE], k7
%endif
%endif
    RET
%endmacro

INIT_ZMM avx512
ROW flag_l, 0, 8, 0
ROW flag_c, 1, 8, 0
ROW flag_l, 0, 10, 0
ROW flag_c, 1, 10, 0
ROW list_l, 0, 8, 1
ROW list_c, 1, 8, 1
ROW list_l, 0, 10, 1
ROW list_c, 1, 10, 1

; vpsignb, vpblendvb need low registers
%macro NEXT 1
    vpsignb       %1m19, %1m16, %1m18
    vmovdqa       %1m20, %1m19
    vmovdqa       %1m21, %1m19
    vpermi2b      m20, m0, m1
    vpermi2b      m21, m2, m3
    vpblendvb     %1m20, %1m20, %1m21, %1m19
    vpsignb       %1m20, %1m20, %1m18
    vpternlogd    %1m16, %1m18, %1m19, 0x10
    vpor          %1m16, %1m16, %1m20
%endmacro

; far words are garbage until .half
%macro NEAR 3
    vbroadcasti128 ym16, [stq + %1*4]
    vpshufb       ym17, ym16, [tabq + %2*4 + T_BINS]
    vmovdqa       xm18, [tabq + %2*2 + T_SIGN]
    mov           [posq + nq*2 + (%3)*2], od
    vmovdqu       [qq + oq], ym17
    add           oq, [tabq + %2*4 + T_LEN]
    NEXT          x
    vmovdqa       [stq + %1*4], xm16
%endmacro

%macro TWO 1
    mov           vq, [nextq + nq*4 + %1*4]
    movzx         yd, vw
    shr           vq, 32
    movzx         vd, vw
    prefetcht0    [stq + yq*4]
    prefetcht0    [stq + vq*4]
    mov           xq, [srcq + nq*4 + %1*4]
    movzx         yd, xw
    mov           vd, xd
    shr           xq, 32
    shr           vd, 16
    NEAR          yq, vq, %1
    movzx         yd, xw
    shr           xd, 16
    NEAR          yq, xq, %1+1
%endmacro

%macro SYM 1
cglobal ffv1_sym%1, 5, 15, 23, st, src, w, q, next, tab, n, x, v, y, o, pos, far, k, row
    lea           tabq, [ffv1_tab]
    vmovdqa64     m0, [tabq]
    vmovdqa64     m1, [tabq + 64]
    vmovdqa64     m2, [tabq + 128]
    vmovdqa64     m3, [tabq + 192]
    xor           od, od
%if %1 == 10
    cmp           dword [srcq + S_RARE], 0
    jne           .rare
%endif
    mov           nq, wq
    mov           rowq, srcq
    and           nq, -4
    lea           posq, [srcq + nq*2 + S_POS]
    lea           srcq, [srcq + nq*4]
    lea           nextq, [nextq + nq*4]
    neg           nq
.loop:
    TWO           0
    TWO           2
    add           nq, 4
    jl            .loop
    and           wd, 3
    jz            .far
.tail:
    movzx         yd, word [srcq + nq*4]
    movzx         vd, word [srcq + nq*4 + 2]
    NEAR          yq, vq, 0
    inc           nd
    cmp           nd, wd
    jl            .tail
.far:
    mov           kd, [rowq + S_CNT]
    lea           farq, [rowq + kq*2 + S_FAR]
    neg           kq
    jz            .end
    vpbroadcastd  ym22, [w_far]
.half:
    movzx         nd, word [farq + kq*2]
    movzx         xd, word [rowq + nq*2 + S_POS]
    movzx         yd, word [rowq + nq*4]
    movzx         vd, word [rowq + nq*4 + 2]
    vbroadcasti128 ym16, [stq + yq*4 + FAR]
    vmovdqu       ym17, [tabq + vq*4 + T_BINS + 8]
    vmovdqa       xm18, [tabq + vq*2 + T_SIGN + 16]
    vptestmw      k1, ym17, ym22
    vpshufb       ym17, ym16, ym17
    vmovdqu16     [qq + xq + 8]{k1}, ym17
    NEXT          x
    vmovdqa       [stq + yq*4 + FAR], xm16
    inc           kq
    jnz           .half
.end:
    lea           rax, [qq + oq]
    RET
%if %1 == 10
.rare:
    lea           srcq, [srcq + wq*4]
    neg           wq
.any:
    movzx         yd, word [srcq + wq*4]
    movzx         vd, word [srcq + wq*4 + 2]
    vmovdqa       xm16, [stq + yq*4]
    vinserti128   ym16, ym16, [stq + yq*4 + FAR], 1
    vmovdqa       ym17, [tabq + vq*4 + T_BINS]
    vmovdqa       xm19, [tabq + vq*4 + T_BINS + 32]
    vmovdqa       ym18, [tabq + vq*2 + T_SIGN]
    vpermb        ym17, ym17, ym16
    vpermb        ym19, ym19, ym16
    vmovdqu       [qq + oq], ym17
    vmovdqu       [qq + oq + 32], xm19
    add           oq, [tabq + vq*4 + T_LEN]
    NEXT          y
    vmovdqa       [stq + yq*4], xm16
    vextracti128  [stq + yq*4 + FAR], ym16, 1
    inc           wq
    jnz           .any
    jmp           .end
%endif
%endmacro

SYM 8
SYM 10

; out 1, 6, 10, 5, 9, 3, 7, 8
%macro T8 10
    vpunpckhwd    m%9, m%1, m%2
    vpunpcklwd    m%1, m%1, m%2
    vpunpckhwd    m%2, m%3, m%4
    vpunpcklwd    m%3, m%3, m%4
    vpunpckhwd    m%4, m%5, m%6
    vpunpcklwd    m%5, m%5, m%6
    vpunpckhwd    m%6, m%7, m%8
    vpunpcklwd    m%7, m%7, m%8
    vpunpckhdq    m%8, m%1, m%3
    vpunpckldq    m%1, m%1, m%3
    vpunpckhdq    m%3, m%9, m%2
    vpunpckldq    m%9, m%9, m%2
    vpunpckhdq    m%2, m%5, m%7
    vpunpckldq    m%5, m%5, m%7
    vpunpckhdq    m%7, m%4, m%6
    vpunpckldq    m%4, m%4, m%6
    vpunpckhqdq   m%6, m%1, m%5
    vpunpcklqdq   m%1, m%1, m%5
    vpunpckhqdq   m%5, m%8, m%2
    vpunpcklqdq   m%10, m%8, m%2
    vpunpckhqdq   m%8, m%3, m%7
    vpunpcklqdq   m%7, m%3, m%7
    vpunpckhqdq   m%3, m%9, m%4
    vpunpcklqdq   m%9, m%9, m%4
%endmacro

%define out0 10
%define out1 15
%define out2 19
%define out3 14
%define out4 18
%define out5 12
%define out6 16
%define out7 17
%assign rng 0
%assign new 2
%assign old 5
%define low  xm1
%define tmp  xm3
%define full xm4
%define c1   xm6
%define c256 xm7
%define chi  xm8
%define clo  xm9

; masked sub into own operand is 1 cycle faster
; ports take older work first
%macro STEP 1
%define bin engq + E_BIN + %1/32*512 + (%1 & 7)*64 + ((%1 >> 3) & 3)*16
%assign one  1 + (%1 & 1)*3
%assign zero 2 + (%1 & 1)*4
%assign over 3 + (%1 & 1)*2
    vptestnmw     k%[zero], clo, [bin]
    vpsrlw        tmp, [bin], 8
    vpandd        xm%[new], chi, [bin]
    vptestmw      k%[one], clo, [bin]
    vpsubw        tmp{k%[zero]}, c256, tmp
    vpmulhuw      xm%[new], xm%[new], xm%[rng]
    vpcmpuw       k%[over], xm%[rng], c256, 1
    vpmullw       tmp, tmp, xm%[rng]
    vpsubw        xm%[new]{k%[zero]}, xm%[rng], xm%[new]
    vmovdqu16     xm%[new]{k%[over]}, tmp
%undef bin
%if %1 & 31
    REST          %1-1
%endif
%assign was old
%assign old rng
%assign rng new
%assign new was
%endmacro

; sum + 1, 0 is no shift
%macro REST 1
%assign one  1 + ((%1) & 1)*3
%assign over 3 + ((%1) & 1)*2
%assign part 10 + ((%1) & 7)
%assign quarter ((%1) >> 3) & 3
    vpsllw        xm%[old]{k%[over]}, xm%[old], 8
    vpaddw        full{k%[over]}{z}, low, c1
    vpsubw        xm%[old], xm%[old], xm%[rng]
    vpsubw        low{k%[over]}, low, low
%if quarter
    vinserti32x4  m%[part], m%[part], full, quarter
%else
    vmovdqa64     xm%[part], full
%endif
    vpaddw        low{k%[one]}, low, xm%[old]
%endmacro

%macro EMIT 2
    vptestmw      k1, m%2, m%2
    mov           pq, [engq + E_SUM + %1*8]
    vpcompressw   m%2{k1}{z}, m%2
    kmovd         cd, k1
    popcnt        cd, cd
    vmovdqu64     [pq], m%2
    lea           pq, [pq + cq*2]
    mov           [engq + E_SUM + %1*8], pq
%endmacro

%macro EMITS 0
    T8            10, 11, 12, 13, 14, 15, 16, 17, 18, 19
%assign lane 0
%rep 8
    EMIT          lane, %[out%[lane]]
%assign lane lane+1
%endrep
%endmacro

%macro LOAD 1
%assign lane 0
%rep 8
%assign part 10 + lane
    vmovdqu64     m%[part], [s%[lane]q + offq + %1*64]
%assign lane lane+1
%endrep
    T8            10, 11, 12, 13, 14, 15, 16, 17, 18, 19
%assign lane 0
%rep 8
    vmovdqa64     [engq + E_BIN + %1*512 + lane*64], m%[out%[lane]]
%assign lane lane+1
%endrep
%endmacro

cglobal ffv1_code, 2, 13, 20, eng, n, off, p, c, s0, s1, s2, s3, s4, s5, s6, s7
    vmovdqa64     xm0, [engq + E_RNG]
    vmovdqa64     low, [engq + E_LOW]
    vpbroadcastd  c1, [w_1]
    vpbroadcastd  c256, [w_256]
    vpbroadcastd  chi, [w_hi]
    vpbroadcastd  clo, [w_255]
%assign lane 0
%rep 8
    mov           s%[lane]q, [engq + E_SRC + lane*8]
%assign lane lane+1
%endrep
    xor           offd, offd
.loop:
    LOAD          0
    LOAD          1
%assign step 0
%rep 64
    STEP          step
%if (step & 31) == 31
    REST          step
    EMITS
%endif
%assign step step+1
%endrep
    vmovdqa64     xm0, xm%[rng]
%assign rng 0
%assign new 2
%assign old 5
    add           offq, 128
    dec           nd
    jnz           .loop
    vmovdqa64     [engq + E_RNG], xm0
    vmovdqa64     [engq + E_LOW], low
    RET

; reads 65 sums before 1st
cglobal ffv1_bytes, 3, 6, 8, sum, n, out, cy, gen, up
    vpbroadcastd  m4, [w_1]
    vpbroadcastd  m5, [w_255]
    vmovdqa64     m6, [b_even]
    vpbroadcastd  m7, [b_ff]
    xor           cyd, cyd
.loop:
    sub           nq, 64
    vmovdqu64     m0, [sumq + nq*2]
    vmovdqu64     m1, [sumq + nq*2 + 64]
    vmovdqu64     m2, [sumq + nq*2 - 2]
    vmovdqu64     m3, [sumq + nq*2 + 62]
    vpsubw        m0, m0, m4
    vpsubw        m1, m1, m4
    vpsubw        m2, m2, m4
    vpsubw        m3, m3, m4
    vpsrlw        m0, m0, 8
    vpsrlw        m1, m1, 8
    vpandd        m2, m2, m5
    vpandd        m3, m3, m5
    vpaddw        m0, m0, m2
    vpaddw        m1, m1, m3
    vpcmpuw       k1, m0, m5, 6
    vpcmpuw       k2, m1, m5, 6
    vpermt2b      m0, m6, m1
    kunpckdq      k1, k2, k1
    vpcmpub       k2, m0, m7, 0
    kmovq         genq, k1
    mov           upq, genq
    shrd          upq, cyq, 1
    kmovq         k3, upq
    ktestq        k3, k2
    jnz           .ripple
.done:
    vpsubb        m0{k3}, m0, m7
    mov           cyd, gend
    test          nq, nq
    jle           .last
    vmovdqu64     [outq + nq], m0
    jmp           .loop
.last:
    neg           nq
    mov           upq, -1
    shlx          upq, upq, nq
    shrx          genq, genq, nq
    kmovq         k1, upq
    neg           nq
    vmovdqu8      [outq + nq]{k1}, m0
    mov           eax, gend
    and           eax, 1
    RET
.ripple:
    kmovq         cyq, k2
    and           cyq, upq
    andn          cyq, genq, cyq
    jz            .done
    or            genq, cyq
    shr           cyq, 1
    or            upq, cyq
    kmovq         k3, upq
    jmp           .ripple
