%include "dav1d_x86inc.asm"
%include "scd_ctx.asm"

SECTION_RODATA 4
ps_h: dd 0.5

SECTION .text align=64
INIT_YMM avx2

%define QNAN 0x7fc00000
%define WNEG 0xbf800000

ALIGN 64
cglobal scd_cut, 5, 13, 5, cx, no, tt, kf, wt, s, ax, p, t, n, m, b, e
    mov       sq, [cxq+C_SB]
    mov       tq, [cxq+C_OL]
    lea       pq, [sq+tq]
    lea       tq, [sq+tq*2]
    mov       eax, QNAN
    mov       [sq], eax
    mov       [sq-8], eax
    mov       [pq], eax
    mov       [pq-8], eax
    mov       eax, [sq+noq*4-4]
    mov       [sq+noq*4], eax
    mov       qword [kfq], 0
    mov       ed, 1
    mov       nd, 1
    sub       noq, 5
    jle       .fill
.l:
    vmovups   m0, [sq+nq*4]
    vmovups   m2, [tq+nq*4]
    vmovups   m1, [sq+nq*4+4]
    vmaxps    m1, m1, [sq+nq*4+8]
    vmaxps    m1, m1, [sq+nq*4+12]
    vmaxps    m1, m1, [sq+nq*4+16]
    vsubps    m1, m0, m1
    vdivps    m0, m0, m2
    vcmpps    m1, m1, m2, 0x1d
    vmovups   [wtq+nq*4], m0
    vmovmskps bd, m1
    test      bd, bd
    jz        .next
.c:
    tzcnt     md, bd
    blsr      bd, bd
    add       mq, nq
    cmp       mq, noq
    ja        .next
    vmovups   xm0, [sq+mq*4+4]
    vmovups   xm1, [sq+mq*4+8]
    vpermilps xm2, xm1, 0xf9
    vmaxps    xm1, xm1, xm2
    vpermilps xm2, xm1, 0xfe
    vmaxps    xm1, xm1, xm2
    vsubps    xm0, xm0, xm1
    vcmpps    xm0, xm0, [tq+mq*4+4], 0x1d
    vtestps   xm0, xm0
    jnz       .skip
    vmovups   ym3, [pq+mq*4-28]
    vbroadcastss ym0, [cxq+C_IT]
    vcmpps    ym0, ym3, ym0, 0x1d
    vmovmskps eax, ym0
    test      al, 0xfc
    jz        .skip
    vmovss    xm0, [sq+mq*4]
    vsubss    xm0, xm0, [tq+mq*4]
    vbroadcastss ym0, xm0
    vmovups   ym4, [sq+mq*4-28]
    vcmpps    ym0, ym4, ym0, 0x16
    vmovmskps eax, ym0
    and       eax, 0x7c
    popcnt    eax, eax
    cmp       eax, 3
    jb        .cut
    vmovss    xm1, [pq+mq*4]
    vmulss    xm1, xm1, [ps_h]
    vbroadcastss ym1, xm1
    vcmpps    ym1, ym3, ym1, 0x16
    vmovmskps eax, ym1
    and       eax, 0x7c
    popcnt    eax, eax
    cmp       eax, 3
    jae       .skip
.cut:
    mov       [kfq+eq*8], mq
    inc       ed
.skip:
    test      bd, bd
    jnz       .c
.next:
    add       nq, 8
    cmp       nq, noq
    jbe       .l
    lea       nq, [noq+1]
.fill:
    mov       dword [wtq], WNEG
.f:
    mov       dword [wtq+nq*4], WNEG
    inc       nq
    cmp       nq, ttq
    jb        .f
    mov       eax, ed
    RET
