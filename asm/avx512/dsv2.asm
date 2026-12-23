%include "dav1d_x86inc.asm"

SECTION_RODATA 64

%macro IDX 2
ALIGN 64
%1:
%assign %%g %2
%rep 8
    db %%g, %%g+1, %%g+1, %%g+2, %%g+2, %%g+3, %%g+3, %%g+4
%assign %%g %%g+5
%endrep
%endmacro

IDX u_0, 0
IDX u_8, 8
IDX u_16, 16
IDX u_24, 24
IDX u_40, 40
u_odd:    db  1,  3,  5,  7,  9, 11, 13, 15, 17, 19, 21, 23, 25, 27, 29, 31
          db 33, 35, 37, 39, 41, 43, 45, 47, 49, 51, 53, 55, 57, 59, 61, 63
          db 65, 67, 69, 71, 73, 75, 77, 79, 81, 83, 85, 87, 89, 91, 93, 95
          db 97, 99,101,103,105,107,109,111,113,115,117,119,121,123,125,127
u_shifts: dw 6, 4, 2, 0
u_round:  dw 1 << 7
c_round:  dw 1 << 13

; low 6 bits stay dirty
%macro FINISH 3
    vpsllvw       m%1, m%1, m9
    vpsllvw       m%2, m%2, m9
    vpaddusw      m%1, m%1, m10
    vpaddusw      m%2, m%2, m10
    vpermt2b      m%1, m8, m%2
    vmovdqu64     [%3], m%1
%endmacro

SECTION .text

; 1 form alone leaves zen5 pipe idle
INIT_ZMM avx512
cglobal conv_8b, 3, 3, 5, src, dst, n
    vmovdqa64     m2, [u_odd]
    vpbroadcastw  m3, [c_round]
    vpbroadcastw  m4, [u_round]
    lea           dstq, [dstq + nq - 1024]
    lea           srcq, [srcq + nq*2 - 2048]
    neg           nq
    add           nq, 1024
.loop:
%assign g 0
%rep 8
    vpsllw        m0, [srcq + nq*2 + g*256], 6
    vpsllw        m1, [srcq + nq*2 + g*256 + 64], 6
    vpaddusw      m0, m0, m4
    vpaddusw      m1, m1, m4
    vpermt2b      m0, m2, m1
    vmovdqu64     [dstq + nq + g*128], m0
    vpmulhrsw     m0, m3, [srcq + nq*2 + g*256 + 128]
    vpmovuswb     [dstq + nq + g*128 + 64], m0
    vpmulhrsw     m1, m3, [srcq + nq*2 + g*256 + 192]
    vpmovuswb     [dstq + nq + g*128 + 96], m1
%assign g g+1
%endrep
    add           nq, 1024
    jle           .loop
    cmp           nd, 1024
    jne           .tail
    RET
.tail:
    xor           nd, nd
    jmp           .loop

cglobal unpack_8b, 3, 3, 11, src, dst, n
    vmovdqa64     m3, [u_0]
    vmovdqa64     m4, [u_8]
    vmovdqa64     m5, [u_16]
    vmovdqa64     m6, [u_24]
    vmovdqa64     m7, [u_40]
    vmovdqa64     m8, [u_odd]
    vpbroadcastq  m9, [u_shifts]
    vpbroadcastw  m10, [u_round]
    lea           srcq, [srcq + nq - 1024]
    lea           dstq, [dstq + nq - 1024]
    neg           nq
    add           nq, 1024
    sar           nq, 2
.loop:
%assign g 0
%rep 4
%define s srcq + nq*4 + g*320
%define d dstq + nq*4 + g*256
    vmovdqu64     m1, [s]
    vpermb        m0, m3, m1
    vpermt2b      m1, m7, [s + 64]
    FINISH        0, 1, d
    vpermb        m0, m5, [s + 64]
    vpermb        m1, m6, [s + 96]
    FINISH        0, 1, d + 64
    vpermb        m0, m3, [s + 160]
    vpermb        m1, m4, [s + 192]
    FINISH        0, 1, d + 128
    vpermb        m0, m3, [s + 240]
    vpermb        m1, m6, [s + 256]
    FINISH        0, 1, d + 192
%undef s
%undef d
%assign g g+1
%endrep
    add           srcq, 256
    add           nq, 256
    jle           .loop
    cmp           nd, 256
    jne           .tail
    RET
.tail:
    sub           srcq, nq
    xor           nd, nd
    jmp           .loop

; spill is next row
%macro BLOCK 2
    vpermb        m0, m3, [%1]
    vpermb        m1, m6, [%1 + 16]
    FINISH        0, 1, %2
%endmacro

cglobal unpack_8b_rem, 4, 12, 11, src, dst, w, h, grp, i, beg, skip, head, y, p, two
    vmovdqa64     m3, [u_0]
    vmovdqa64     m5, [u_16]
    vmovdqa64     m6, [u_24]
    vmovdqa64     m7, [u_40]
    vmovdqa64     m8, [u_odd]
    vpbroadcastq  m9, [u_shifts]
    vpbroadcastw  m10, [u_round]
    mov           pd, 2
.plane:
    lea           grpd, [wq + 3]
    shr           grpd, 2
    lea           twod, [grpq - 1]
    mov           begd, twod
    and           begd, -32
    and           twod, 16
    lea           skipd, [grpq + grpq*4]
    sub           skipd, begd
    neg           begq
    lea           dstq, [dstq + grpq*4]
    lea           headq, [grpq*4]
    neg           headq
    mov           yd, hd
.row:
    BLOCK         srcq, dstq + headq
    test          twod, twod
    jz            .rest
    BLOCK         srcq + 80, dstq + headq + 64
.rest:
    add           srcq, skipq
    mov           iq, begq
.pair:
    vmovdqu64     m1, [srcq + iq*4]
    vmovdqu64     m2, [srcq + iq*4 + 64]
    vpermb        m0, m3, m1
    vpermt2b      m1, m7, m2
    FINISH        0, 1, dstq + iq*4
    vpermb        m0, m5, m2
    vpermb        m1, m6, [srcq + iq*4 + 96]
    FINISH        0, 1, dstq + iq*4 + 64
    add           srcq, 32
    add           iq, 32
    jl            .pair
    add           dstq, wq
    dec           yd
    jg            .row
    add           dstq, headq
    dec           pd
    js            .done
    jz            .plane
    shr           wd, 1
    shr           hd, 1
    jmp           .plane
.done:
    RET
