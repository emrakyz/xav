%include "dav1d_x86inc.asm"

cextern ffv1_step

; 1st counter is highest
%define GROUP 8

SECTION .text

; low 18 bits set, high 16 step
%macro TWO 1
    mov           xq, [srcq + %1*4]
    bzhi          ad, xd, md
    mov           bd, xd
    shr           xq, 32
    shr           bd, 16
    vmovdqa       xm0, [cntq + aq*4]
    vpaddb        xm0, xm0, [stepq + bq]
    vmovdqa       [cntq + aq*4], xm0
    bzhi          ad, xd, md
    shr           xd, 16
    vmovdqa       xm1, [cntq + aq*4]
    vpaddb        xm1, xm1, [stepq + xq]
    vmovdqa       [cntq + aq*4], xm1
%endmacro

INIT_YMM avx2
cglobal ffv1_count, 4, 10, 3, cnt, src, w, big, step, m, a, b, x, n
    lea           stepq, [ffv1_step]
    mov           md, 18
    sub           wq, GROUP
    jl            .tail
.loop:
%assign i 0
%rep GROUP/2
    TWO           i
%if i
    vpmaxub       xm2, xm2, xm0
%else
    vmovdqa       xm2, xm0
%endif
    vpmaxub       xm2, xm2, xm1
%assign i i+2
%endrep
    vmovd         ad, xm2
    cmp           ab, 256 - GROUP
    jae           .spill
.next:
    add           srcq, GROUP*4
    sub           wq, GROUP
    jge           .loop
.tail:
    add           wq, GROUP
    jz            .end
    mov           nd, wd
.one:
    bzhi          ad, [srcq + wq*4 - 4], md
    movzx         bd, word [srcq + wq*4 - 2]
    vmovdqa       xm0, [cntq + aq*4]
    vpaddb        xm0, xm0, [stepq + bq]
    vmovdqa       [cntq + aq*4], xm0
    dec           wq
    jnz           .one
    jmp           .check
.end:
    RET
.spill:
    mov           nd, GROUP
.check:
    bzhi          ad, [srcq + nq*4 - 4], md
    cmp           byte [cntq + aq*4], 256 - GROUP
    jb            .less
    mov           bd, ad
    shl           bq, 5
    add           bq, bigq
%assign i 0
%rep 4
    vpmovzxbq     m0, [cntq + aq*4 + i*4]
    vpaddq        m0, m0, [bq + i*32]
    vmovdqa       [bq + i*32], m0
%assign i i+1
%endrep
    vpxor         xm0, xm0, xm0
    vmovdqa       [cntq + aq*4], xm0
.less:
    dec           nd
    jnz           .check
    jmp           .next
