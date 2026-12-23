%include "dav1d_x86inc.asm"

SECTION_RODATA 32

u_x:      db 0, 1, 1, 2, 2, 3, 3, 4, 5, 6, 6, 7, 7, 8, 8, 9
          db 4, 5, 5, 6, 6, 7, 7, 8, 9,10,10,11,11,12,12,13
u_y:      db 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 8, 9, 9,10,10,11
          db 6, 7, 7, 8, 8, 9, 9,10,11,12,12,13,13,14,14,15
u_mults:  dw 64, 16, 4, 1
u_round:  dw 1 << 7
u_hi:     dw 1 << 8
c_round:  dw 1 << 13
c_two:    dw 2

%macro UNPACK_INIT 0
    vmovdqa       m2, [u_x]
    vmovdqa       m3, [u_y]
    vpbroadcastq  m4, [u_mults]
    vpbroadcastw  m5, [u_round]
    vpbroadcastw  m8, [u_hi]
%endmacro

; low 6 bits stay dirty
; zen2, zen3 shift on shuffle pipes
%macro BLOCK 2
    vmovdqu       m0, [%1]
    vmovdqu       m1, [%1 + 8]
    vpshufb       m0, m0, m2
    vpshufb       m1, m1, m3
    vpmullw       m0, m0, m4
    vpmullw       m1, m1, m4
    vpaddusw      m0, m0, m5
    vpaddusw      m1, m1, m5
    vpmulhuw      m0, m0, m8
    vpsrlw        m1, m1, 8
    vpackuswb     m0, m0, m1
    vmovdqu       [%2], m0
%endmacro

%macro PAIR 2
    vmovdqu       m0, [%1]
    vmovdqu       m1, [%1 + 8]
    vmovdqu       m6, [%1 + 40]
    vmovdqu       m7, [%1 + 48]
    vpshufb       m0, m0, m2
    vpshufb       m1, m1, m3
    vpshufb       m6, m6, m2
    vpshufb       m7, m7, m3
    vpmullw       m0, m0, m4
    vpmullw       m1, m1, m4
    vpmullw       m6, m6, m4
    vpmullw       m7, m7, m4
    vpaddusw      m0, m0, m5
    vpaddusw      m1, m1, m5
    vpaddusw      m6, m6, m5
    vpaddusw      m7, m7, m5
    vpmulhuw      m0, m0, m8
    vpsrlw        m1, m1, 8
    vpsrlw        m6, m6, 8
    vpsrlw        m7, m7, 8
    vpackuswb     m0, m0, m1
    vmovdqu       [%2], m0
    vpackuswb     m6, m6, m7
    vmovdqu       [%2 + 32], m6
%endmacro

SECTION .text

INIT_YMM avx2
cglobal conv_8b, 3, 3, 4, src, dst, n
    vpbroadcastw  m2, [c_round]
    vpbroadcastw  m3, [c_two]
    lea           dstq, [dstq + nq - 1024]
    lea           srcq, [srcq + nq*2 - 2048]
    neg           nq
    add           nq, 1024
.loop:
%assign g 0
%rep 16
    vpmulhrsw     m0, m2, [srcq + nq*2 + g*128]
    vpaddw        m1, m3, [srcq + nq*2 + g*128 + 32]
    vpsrlw        m1, m1, 2
    vpackuswb     m0, m0, m1
    vpermq        m0, m0, q3120
    vmovdqu       [dstq + nq + g*64], m0
    vpmulhrsw     m0, m2, [srcq + nq*2 + g*128 + 64]
    vpmulhrsw     m1, m2, [srcq + nq*2 + g*128 + 96]
    vpackuswb     m0, m0, m1
    vpermq        m0, m0, q3120
    vmovdqu       [dstq + nq + g*64 + 32], m0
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

cglobal unpack_8b, 3, 3, 9, src, dst, n
    UNPACK_INIT
    lea           srcq, [srcq + nq - 1024]
    lea           dstq, [dstq + nq - 1024]
    neg           nq
    add           nq, 1024
    sar           nq, 2
.loop:
%assign g 0
%rep 16
    PAIR          srcq + nq*4 + g*80, dstq + nq*4 + g*64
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
cglobal unpack_8b_rem, 4, 12, 9, src, dst, w, h, grp, i, beg, skip, head, y, p, two
    UNPACK_INIT
    mov           pd, 2
.plane:
    lea           grpd, [wq + 3]
    shr           grpd, 2
    lea           twod, [grpq - 1]
    mov           begd, twod
    and           begd, -16
    and           twod, 8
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
    BLOCK         srcq + 40, dstq + headq + 32
.rest:
    add           srcq, skipq
    mov           iq, begq
.pair:
    PAIR          srcq + iq*4, dstq + iq*4
    add           srcq, 16
    add           iq, 16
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
