%include "dav1d_x86inc.asm"

SECTION_RODATA 32

b_last:   times 31 db -1
          db 0
          times 32 db -1
b_80:     times 32 db 0x80
b_16:     times 32 db 16
b_15:     times 32 db 15
w_1:      times 16 dw 1
w_8:      times 16 dw 8
w_255:    times 16 dw 255
w_hi:     times 8 dw 0xff00
w_256:    times 8 dw 256
w_far8:   times 16 dw 32 << 8
w_far10:  times 16 dw 32 << 6
w_rare:   times 16 dw 256 << 6
b_127:    times 32 db 127
b_index:
%assign octet 0
%rep 256
%assign place 0
%assign room 8
%rep 8
%if (octet >> place) & 1
    db place
%assign room room-1
%endif
%assign place place+1
%endrep
    times room db 0
%assign octet octet+1
%endrep

cextern ffv1_quant
cextern ffv1_tab

%define Q_T0  96
%define Q_T1  128
%define Q_W1  160
%define Q_WT  192
%define Q_SZ  224
%define T_ROWS 0
%define T_NEXT 256
%define T_BINS 512
%define T_LEN  (T_BINS + 56)
%define T_SIGN (T_BINS + 1024*64)
%define T_FARS (T_SIGN + 1024*32)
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

%macro QUANT 2-3 0
    vpabsb        m13, m%1
    vbroadcasti128 m12, [quq + %2*16]
    vpminub       m14, m13, [b_15]
    vpshufb       m12, m12, m14
%if %3
    vpmaxub       m14, m13, [quq + Q_T%2]
    vpcmpeqb      m14, m14, m13
%if %2
    vpand         m14, m14, [quq + Q_W1]
    vpaddb        m12, m12, m14
%else
    vpsubb        m12, m12, m14
%endif
%endif
    vpsignb       m%1, m12, m%1
%endmacro

%macro BYTES 2
    vpand         m%1, m15, [%2]
    vpand         m14, m15, [%2 + 32]
    vpackuswb     m%1, m%1, m14
%endmacro

; context * 4 | residual << 20, pass 1 | flag << 16
%macro PUT 3
    vpor          m13, m%1, [w_1]
    vpsignw       m%2, m%2, m13
%if BITS == 10
    vpsllw        m%2, m%2, 6
%endif
    vpabsw        m13, m%2
    vpabsw        m%1, m%1
%if BITS == 10
    vpminuw       m14, m13, [w_rare]
%endif
    vpminuw       m13, m13, [w_far%[BITS]]
%if BITS == 8
    vpsraw        m%2, m%2, 2
    vpsrlw        m13, m13, 13
%else
    vpsrlw        m13, m13, 11
    vpsrlw        m14, m14, 14
    vpaddw        m13, m13, m14
%endif
    vpsrlw        m%2, m%2, 2
    vpsllw        m%1, m%1, 2
%if LIST == 0
    vpor          m%2, m%2, m13
%elif %3
    vmovdqa       m7, m13
%else
    vmovdqa       m6, m13
%endif
    vpunpcklwd    m13, m%1, m%2
    vpunpckhwd    m%1, m%1, m%2
    vinserti128   m%2, m13, xm%1, 1
    vperm2i128    m%1, m13, m%1, 0x31
%if LIST
    vmovdqu       [outq + nq*4 + %3], m%2
    vmovdqu       [outq + nq*4 + %3 + 32], m%1
%else
    vmovdqu       [outq + %3], m%2
    vmovdqu       [outq + %3 + 32], m%1
%endif
%endmacro

%macro PLACES 0
    vpackuswb     m6, m6, m7
    mov           ed, wd
    sar           ed, 31
    vpermq        m6, m6, 0xd8
    and           ed, wd
    add           ed, 32
%if BITS == 10
    vpsllw        m7, m6, 6
    vpmovmskb     kd, m7
    bzhi          kd, kd, ed
    or            [outq + S_RARE], kd
%endif
    vpaddb        m6, m6, [b_127]
    vpmovmskb     kd, m6
    bzhi          kd, kd, ed
    jz            .none
    vmovd         xm0, nd
    vpbroadcastw  xm0, xm0
%assign at 0
%rep 4
    movzx         ed, kb
    vpmovzxbw     xm1, [idq + eq*8]
    popcnt        ed, ed
    vpaddw        xm1, xm1, xm0
    vmovdqu       [farq], xm1
    lea           farq, [farq + eq*2]
%if at < 3
    vpaddw        xm0, xm0, [w_8]
    shr           kd, 8
%endif
%assign at at+1
%endrep
.none:
%endmacro

%macro RES 1
    vmovdqu       m2, [cq + %1 - 2]
    vmovdqu       m3, [tq + %1]
    vpminsw       m4, m2, m3
    vpaddw        m5, m2, m3
    vpmaxsw       m2, m2, m3
    vpsubw        m5, m5, [tq + %1 - 2]
    vmovdqu       m3, [cq + %1]
    vpminsw       m2, m2, m5
    vpmaxsw       m4, m4, m2
    vpsubw        m3, m3, m4
%endmacro

; reads up to 66 bytes past end
%macro ROW 4
%assign BITS %3
%assign LIST %4
%assign B    (BITS + 7) / 8
%define edge_c rsp + 16
%define edge_t rsp + 128 + 16
%if LIST
cglobal ffv1_%1%3, 7, 15, 16, -256, c, t, tt, w, last, out, down, qu, cn, tn, e, far, n, k, id
    xor           nd, nd
    lea           farq, [outq + S_FAR]
    lea           idq, [b_index]
%if BITS == 10
    mov           [outq + S_RARE], nd
%endif
%else
cglobal ffv1_%1%3, 7, 11, 16, 256, c, t, tt, w, last, out, down, qu, cn, tn, e
%endif
    lea           quq, [ffv1_quant + %2*Q_SZ]
    mov           cnq, cq
    mov           tnq, tq
%assign at 0
%rep B + 1
    vmovdqu       m0, [cq + at]
    vmovdqu       m1, [tq + at]
    vmovdqu       [edge_c + at], m0
    vmovdqu       [edge_t + at], m1
%assign at at+32
%endrep
%if B == 1
    movzx         ed, byte [tq]
    mov           byte [edge_c - 2], 0
    mov           [edge_c - 1], eb
    movzx         ed, byte [ttq]
    mov           [edge_t - 1], eb
%else
    movzx         ed, word [tq]
    shl           ed, 16
    mov           [edge_c - 4], ed
    movzx         ed, word [ttq]
    mov           [edge_t - 2], ew
    vmovdqa       m15, [w_255]
%endif
    lea           cq, [edge_c]
    lea           tq, [edge_t]
.loop:
    prefetcht1    [cnq + downq]
%if B == 1
    vmovdqu       m0, [cq - 1]
    vmovdqu       m1, [tq]
    vmovdqu       m2, [tq - 1]
    vmovdqu       m5, [tq + 1]
    vmovdqu       m6, [cq - 2]
    vmovdqu       m7, [ttq]
%else
    BYTES         0, cq - 2
    BYTES         1, tq
    BYTES         2, tq - 2
    BYTES         5, tq + 2
    BYTES         6, cq - 4
    BYTES         7, ttq
%endif
    vpsubb        m3, m0, m2
    vpsubb        m4, m2, m1
    vpsubb        m5, m1, m5
    vpsubb        m6, m6, m0
    vpsubb        m7, m7, m1
    sub           wq, 32
    jg            .more
    lea           eq, [b_last + 31]
    sub           eq, lastq
    vpand         m5, m5, [eq]
.more:
%if B == 1
    vpminub       m8, m0, m1
    vpmaxub       m9, m0, m1
    vpsubusb      m10, m2, m8
    vpsubb        m8, m9, m8
    vpminub       m10, m10, m8
    vmovdqu       m8, [cq]
    vpsubb        m9, m9, m10
    vpsubb        m8, m8, m9
    vpermq        m8, m8, 0xd8
%endif
    QUANT         3, 0, 1
    QUANT         4, 1, 1
    QUANT         5, 2
    QUANT         6, 3
    QUANT         7, 4
    vpaddb        m3, m3, m4
    vpaddb        m5, m5, m6
    vpaddb        m5, m5, m7
%if B == 1
    vpermq        m3, m3, 0xd8
    vpermq        m5, m5, 0xd8
%endif
    vmovdqa       m2, [quq + Q_WT]
    vpunpcklbw    m0, m3, m5
    vpunpckhbw    m1, m3, m5
    vpmaddubsw    m0, m2, m0
    vpmaddubsw    m1, m2, m1
%if B == 1
    vpxor         m14, m14, m14
    vpunpcklbw    m3, m14, m8
    PUT           0, 3, 0
    vpunpckhbw    m3, m14, m8
    PUT           1, 3, 64
%else
    RES           0
    PUT           0, 3, 0
    RES           32
    PUT           1, 3, 64
%endif
    add           cnq, 32*B
    add           tnq, 32*B
    add           ttq, 32*B
%if LIST
    PLACES
    add           nd, 32
%else
    add           outq, 128
%endif
    mov           cq, cnq
    mov           tq, tnq
    test          wq, wq
    jg            .loop
%if LIST
    sub           farq, outq
    sub           farq, S_FAR
    shr           fard, 1
    mov           [outq + S_CNT], fard
%endif
    RET
%undef edge_c
%undef edge_t
%endmacro

INIT_YMM avx2
ROW flag_l, 0, 8, 0
ROW flag_c, 1, 8, 0
ROW flag_l, 0, 10, 0
ROW flag_c, 1, 10, 0
ROW list_l, 0, 8, 1
ROW list_c, 1, 8, 1
ROW list_l, 0, 10, 1
ROW list_c, 1, 10, 1

%macro NEXT 0
    vpsignb       m2, m0, m1
    vpor          m4, m1, m2
    vpshufb       m5, m7, m2
    vpxor         m3, m2, [b_80]
    vpandn        m0, m4, m0
    vpshufb       m4, m15, m3
    vpxor         m5, m5, m4
%assign up 9
%rep 7
    vpsubsb       m2, m2, m6
    vpsubsb       m3, m3, m6
    vpshufb       m4, m%[row], m2
    vpxor         m5, m5, m4
    vbroadcasti128 m4, [tabq + T_ROWS + up*16]
    vpshufb       m4, m4, m3
    vpxor         m5, m5, m4
%assign up up+1
%assign row row+1
%endrep
    vpsignb       m5, m5, m1
    vpor          m0, m0, m5
%endmacro

%macro NEAR 3
    vbroadcasti128 m2, [stq + %1*4]
    vmovdqa       xm1, [tabq + %2*2 + T_SIGN]
    vpshufb       m4, m2, [tabq + %2*4 + T_BINS]
    vmovdqa       xm0, xm2
    mov           [srcq + nq*2 + S_POS + (%3)*2], ow
    vmovdqu       [qq + oq], m4
    add           oq, [tabq + %2*4 + T_LEN]
%assign row 8
    NEXT
    vmovdqa       [stq + %1*4], xm0
%endmacro

; top bit is no word
%macro WORDS 4
    vmovdqa       m%2, [tabq + %3*2 + T_FARS]
    vpshufb       m4, m%1, m%2
    vpsraw        m%2, m%2, 15
    vpand         m%2, m%2, [qq + %4 + 10]
    vpor          m4, m4, m%2
    vmovdqu       [qq + %4 + 10], m4
%endmacro

%macro FAR1 3
    vbroadcasti128 m2, [stq + %1*4 + FAR]
    WORDS         2, 5, %2, %3
    vmovdqa       xm1, [tabq + %2*2 + T_SIGN + 16]
    vmovdqa       xm0, xm2
%assign row 8
    NEXT
    vmovdqa       [stq + %1*4 + FAR], xm0
%endmacro

%macro ZERO 1
    movzx         sd, byte [stq + %1*4]
    movzx         td, byte [tabq + sq + T_NEXT]
    imul          sd, 0x101
    mov           [qq + oq], sw
    add           oq, 2
    mov           [stq + %1*4], tb
%endmacro

%macro SYM 1
cglobal ffv1_sym%1, 5, 15, 16, st, src, w, q, next, tab, n, x, a, b, v, s, t, o, any
    lea           tabq, [ffv1_tab]
    vmovdqa       m6, [b_16]
%assign row 0
%rep 9
%assign reg row+7
    vbroadcasti128 m%[reg], [tabq + T_ROWS + row*16]
%assign row row+1
%endrep
    xor           od, od
    xor           nd, nd
%if %1 == 10
    cmp           dword [srcq + S_RARE], 0
    jne           .rare
%endif
    mov           anyq, 0xffff0000ffff0000
    dec           wq
.loop:
    movzx         ad, word [nextq + nq*4]
    movzx         bd, word [nextq + nq*4 + 4]
    mov           xq, [srcq + nq*4]
    prefetcht0    [stq + aq*4]
    prefetcht0    [stq + bq*4]
    movzx         ad, xw
    mov           bq, xq
    mov           vd, xd
    shr           bq, 32
    shr           vd, 16
    movzx         bd, bw
    test          xq, anyq
    jz            .zeros
    shr           xq, 48
    cmp           ad, bd
    je            .same
    vbroadcasti128 m2, [stq + aq*4]
    vbroadcasti128 m3, [stq + bq*4]
    vpshufb       m4, m2, [tabq + vq*4 + T_BINS]
    vpshufb       m5, m3, [tabq + xq*4 + T_BINS]
    vmovdqa       xm1, [tabq + vq*2 + T_SIGN]
    vpblendd      m0, m2, m3, 0xf0
    vinserti128   m1, m1, [tabq + xq*2 + T_SIGN], 1
    mov           [srcq + nq*2 + S_POS], ow
    vmovdqu       [qq + oq], m4
    add           oq, [tabq + vq*4 + T_LEN]
    mov           [srcq + nq*2 + S_POS + 2], ow
    vmovdqu       [qq + oq], m5
    add           oq, [tabq + xq*4 + T_LEN]
%assign row 8
    NEXT
    vmovdqa       [stq + aq*4], xm0
    vextracti128  [stq + bq*4], m0, 1
.next:
    add           nq, 2
    cmp           nq, wq
    jl            .loop
    jg            .far
    movzx         ad, word [srcq + nq*4]
    movzx         vd, word [srcq + nq*4 + 2]
    NEAR          aq, vq, 0
.far:
    mov           sd, [srcq + S_CNT]
    lea           nextq, [srcq + S_FAR]
    sub           sd, 2
    jl            .last
.pair:
    movzx         nd, word [nextq]
    movzx         wd, word [nextq + 2]
    movzx         ad, word [srcq + nq*4]
    movzx         vd, word [srcq + nq*4 + 2]
    movzx         bd, word [srcq + wq*4]
    movzx         xd, word [srcq + wq*4 + 2]
    movzx         nd, word [srcq + nq*2 + S_POS]
    movzx         td, word [srcq + wq*2 + S_POS]
    cmp           ad, bd
    je            .same_far
    vbroadcasti128 m2, [stq + aq*4 + FAR]
    vbroadcasti128 m3, [stq + bq*4 + FAR]
    WORDS         2, 5, vq, nq
    WORDS         3, 5, xq, tq
    vmovdqa       xm1, [tabq + vq*2 + T_SIGN + 16]
    vpblendd      m0, m2, m3, 0xf0
    vinserti128   m1, m1, [tabq + xq*2 + T_SIGN + 16], 1
%assign row 8
    NEXT
    vmovdqa       [stq + aq*4 + FAR], xm0
    vextracti128  [stq + bq*4 + FAR], m0, 1
.more:
    add           nextq, 4
    sub           sd, 2
    jge           .pair
.last:
    test          sb, 1
    jz            .end
    movzx         nd, word [nextq]
    movzx         ad, word [srcq + nq*4]
    movzx         vd, word [srcq + nq*4 + 2]
    movzx         nd, word [srcq + nq*2 + S_POS]
    FAR1          aq, vq, nq
.end:
    lea           rax, [qq + oq]
    RET
.zeros:
    ZERO          aq
    ZERO          bq
    jmp           .next
.same:
    NEAR          aq, vq, 0
    NEAR          bq, xq, 1
    jmp           .next
.same_far:
    FAR1          aq, vq, nq
    FAR1          bq, xq, tq
    jmp           .more
%if %1 == 10
.rare:
    lea           srcq, [srcq + wq*4]
    neg           wq
.any:
    movzx         ad, word [srcq + wq*4]
    movzx         vd, word [srcq + wq*4 + 2]
    vbroadcasti128 m2, [stq + aq*4]
    vbroadcasti128 m3, [stq + aq*4 + FAR]
    vpshufb       m0, m2, [tabq + vq*4 + T_BINS]
    vpshufb       m4, m3, [tabq + vq*2 + T_FARS]
    vpshufb       xm1, xm2, [tabq + vq*4 + T_BINS + 32]
    vperm2i128    m5, m4, m4, 0x08
    vpalignr      m5, m4, m5, 6
    vextracti128  xm4, m4, 1
    vpsrldq       xm4, xm4, 6
    vpor          m0, m0, m5
    vpor          xm1, xm1, xm4
    vmovdqu       [qq + oq], m0
    vmovdqu       [qq + oq + 32], xm1
    add           oq, [tabq + vq*4 + T_LEN]
    vmovdqa       m1, [tabq + vq*2 + T_SIGN]
    vpblendd      m0, m2, m3, 0xf0
%assign row 8
    NEXT
    vmovdqa       [stq + aq*4], xm0
    vextracti128  [stq + aq*4 + FAR], m0, 1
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

%assign rng 0
%assign new 8
%assign old 15

; ports take older work first
%macro STEP 1
%define bin engq + E_BIN + %1/16*256 + (%1 & 7)*32 + ((%1 >> 3) & 1)*16
%assign zero 7 + (%1 & 1)*4
%assign over 12 + (%1 & 1)
    vmovdqa       xm4, [bin]
    vpsrlw        xm%[over], xm%[rng], 8
    vpand         xm5, xm4, xm2
    vpsrlw        xm6, xm4, 8
    vpcmpeqw      xm%[zero], xm4, xm5
    vpsubw        xm10, xm14, xm6
    vpcmpeqw      xm%[over], xm%[over], xm3
    vpblendvb     xm6, xm6, xm10, xm%[zero]
    vpmulhuw      xm5, xm5, xm%[rng]
    vpmullw       xm6, xm6, xm%[rng]
    vpandn        xm10, xm%[over], xm%[zero]
    vpsubw        xm9, xm%[rng], xm5
    vpblendvb     xm5, xm5, xm6, xm%[over]
    vpblendvb     xm%[new], xm5, xm9, xm10
%undef bin
%if %1
    REST          %1-1
%endif
%if %1 & 1
    vpacksswb     xm12, xm12, xm13
    vpmovmskb     td, xm12
    mov           [sq + 1056 + %1 - 1], tw
%endif
%assign was old
%assign old rng
%assign rng new
%assign new was
%endmacro

%macro REST 1
%assign zero 7 + ((%1) & 1)*4
%assign over 12 + ((%1) & 1)
    vmovdqa       [sq + (%1)*16], xm1
    vpsllw        xm9, xm%[old], 8
    vpandn        xm1, xm%[over], xm1
    vpblendvb     xm9, xm%[old], xm9, xm%[over]
    vpsubw        xm9, xm9, xm%[rng]
    vpandn        xm9, xm%[zero], xm9
    vpaddw        xm1, xm1, xm9
%endmacro

%macro EMIT 1
%rep 8
    tzcnt         tq, uq
    blsr          uq, uq
    shl           td, 4
    movzx         td, word [sq + tq + %1*2]
    mov           [pq], tw
    add           pq, 2
%endrep
%endmacro

cglobal ffv1_code, 2, 9, 16, 1056 + 64, eng, n, off, p, t, u, s, g, k
    mov           sq, rsp
    xor           offd, offd
    vmovdqa       xm0, [engq + E_RNG]
    vmovdqa       xm1, [engq + E_LOW]
    vmovdqa       xm2, [w_hi]
    vpxor         xm3, xm3, xm3
    vmovdqa       xm14, [w_256]
.loop:
%assign part 0
%rep 4
%assign lane 0
%rep 8
%assign reg lane+4
    mov           pq, [engq + E_SRC + lane*8]
    vmovdqu       m%[reg], [pq + offq + part*32]
%assign lane lane+1
%endrep
    T8            4, 5, 6, 7, 8, 9, 10, 11, 12, 13
%define bin engq + E_BIN + part*256
    vmovdqa       [bin], m4
    vmovdqa       [bin + 32], m9
    vmovdqa       [bin + 64], m13
    vmovdqa       [bin + 96], m8
    vmovdqa       [bin + 128], m12
    vmovdqa       [bin + 160], m6
    vmovdqa       [bin + 192], m10
    vmovdqa       [bin + 224], m11
%undef bin
%assign part part+1
%endrep
%assign step 0
%rep 64
    STEP          step
%assign step step+1
%endrep
    REST          63
    vmovdqa       xm0, xm%[rng]
%assign rng 0
%assign new 8
%assign old 15
    vmovdqa       m4, [sq + 1056]
    vmovdqa       m5, [sq + 1056 + 32]
%assign lane 7
%rep 8
    vpmovmskb     ud, m5
    vpmovmskb     td, m4
    shl           uq, 32
    mov           pq, [engq + E_SUM + lane*8]
    or            uq, tq
    popcnt        kq, uq
    lea           gq, [pq + kq*2]
    mov           [engq + E_SUM + lane*8], gq
.more%[lane]:
    EMIT          lane
    sub           kd, 8
    jg            .more%[lane]
%if lane
    vpaddb        m5, m5, m5
    vpaddb        m4, m4, m4
%endif
%assign lane lane-1
%endrep
    add           offq, 128
    dec           nd
    jnz           .loop
    vmovdqa       [engq + E_RNG], xm0
    vmovdqa       [engq + E_LOW], xm1
    RET

; reads 1 sum before 1st
cglobal ffv1_bytes, 3, 7, 8, sum, n, out, cy, a, b, x
    xor           cyd, cyd
    vmovdqa       m6, [w_255]
    vpxor         m7, m7, m7
    sub           nq, 32
    jl            .tail
.loop:
    vmovdqu       m0, [sumq + nq*2]
    vmovdqu       m1, [sumq + nq*2 + 32]
    vpand         m2, m6, [sumq + nq*2 - 2]
    vpand         m3, m6, [sumq + nq*2 + 30]
    vpsrlw        m0, m0, 8
    vpsrlw        m1, m1, 8
    vpaddw        m0, m0, m2
    vpaddw        m1, m1, m3
    vpand         m2, m0, m6
    vpand         m3, m1, m6
    vpsrlw        m0, m0, 8
    vpsrlw        m1, m1, 8
    vpackuswb     m2, m2, m3
    vpackuswb     m0, m0, m1
    vmovd         xm4, cyd
    vpermq        m2, m2, 0xd8
    vpermq        m0, m0, 0xd8
    vperm2i128    m4, m0, m4, 0x21
    vmovd         ad, xm0
    vpalignr      m4, m4, m0, 1
    vpaddb        m2, m2, m4
    vpcmpeqb      m3, m2, m7
    vptest        m3, m4
    jnz           .ripple
    movzx         cyd, ab
    vmovdqu       [outq + nq], m2
.next:
    sub           nq, 32
    jge           .loop
.tail:
    add           nq, 32
    jz            .end
.one:
    movzx         ad, byte [sumq + nq*2 - 1]
    movzx         bd, byte [sumq + nq*2 - 4]
    add           ad, bd
    add           ad, cyd
    mov           [outq + nq - 1], ab
    mov           cyd, ad
    shr           cyd, 8
    dec           nq
    jnz           .one
.end:
    mov           eax, cyd
    RET
.ripple:
    lea           xd, [nq + 32]
.each:
    movzx         ad, byte [sumq + xq*2 - 1]
    movzx         bd, byte [sumq + xq*2 - 4]
    add           ad, bd
    add           ad, cyd
    mov           [outq + xq - 1], ab
    mov           cyd, ad
    shr           cyd, 8
    dec           xq
    cmp           xq, nq
    jg            .each
    jmp           .next
