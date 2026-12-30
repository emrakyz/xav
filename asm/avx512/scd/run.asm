%include "dav1d_x86inc.asm"
%include "scd_ctx.asm"

SECTION .text align=64
INIT_XMM avx512

cextern spsc_recv
cextern refine
cextern scd_cut
cextern scd_cost
cextern scd_cost16
cextern scd_cost16s
cextern_naked av_frame_free

%if WIN64
%define SHD 48
%else
%define SHD 0
%endif
%define FRM (40+SHD)

%macro RUN 2
cglobal %1, 6, 15, 0, rg, cx, tt, kf, wt, ot, ax, t1, t2, cb, rb, k, pv, of, no
    sub          rsp, FRM
    mov          [rsp+SHD+0], ttq
    mov          [rsp+SHD+8], kfq
    mov          [rsp+SHD+16], wtq
    mov          [rsp+SHD+24], otq
    mov          cbq, cxq
    mov          rbq, rgq
    xor          nod, nod
    xor          kd, kd
    call         xav_spsc_recv
    test         axq, axq
    jz           .fin
    movsxd       t1q, dword [axq+64]
    mov          [cbq+C_ST], t1q
    mov          ofq, [cbq+C_CV]
    imul         ofq, t1q
    add          ofq, [cbq+C_CH]
    mov          pvq, [axq]
    add          pvq, ofq
    jmp          .have
.recv:
    mov          rgq, rbq
    call         xav_spsc_recv
    test         axq, axq
    jz           .eof
.have:
    inc          kd
    mov          [cbq+C_AV+kq*8], axq
    mov          t1q, [axq]
    add          t1q, ofq
    mov          [cbq+C_FP+kq*8], t1q
    cmp          kd, KR
    jb           .recv
    add          noq, KR
.go:
    mov          [cbq+C_FP], pvq
    mov          pvq, t1q
    mov          rgq, cbq
    call         %2
    xor          kd, kd
.free:
    lea          rgq, [cbq+C_AV+kq*8]
    call         av_frame_free
    inc          kd
    cmp          kd, KR
    jb           .free
    mov          t1q, [cbq+C_AV+KR*8]
    mov          [cbq+C_AV], t1q
    mov          qword [cbq+C_AV+KR*8], 0
    xor          kd, kd
    jmp          .recv
.eof:
    test         kd, kd
    jz           .fin
    add          noq, kq
    mov          t1q, [cbq+C_FP+kq*8]
    lea          t2d, [kq+3]
    and          t2d, -4
.dup:
    mov          [cbq+C_FP+kq*8], t1q
    inc          kd
    cmp          kd, t2d
    jbe          .dup
    imul         t2d, t2d, P_SZ/4
    lea          t2q, [cbq+t2q+C_PS]
    mov          [cbq+C_HE], t2q
    jmp          .go
.fin:
    lea          rgq, [cbq+C_AV]
    call         av_frame_free
    mov          rgq, cbq
    mov          cxq, noq
    mov          ttq, [rsp+SHD+0]
    mov          kfq, [rsp+SHD+8]
    mov          wtq, [rsp+SHD+16]
%if WIN64
    mov          [rsp+32], wtq
%endif
    call         xav_scd_cut
    mov          cxq, axq
    mov          rgq, [rsp+SHD+8]
    mov          ttq, [rsp+SHD+0]
    mov          kfq, [rsp+SHD+16]
    mov          wtq, [rsp+SHD+24]
%if WIN64
    mov          [rsp+32], wtq
%endif
    call         xav_refine
    add          rsp, FRM
    RET
%endmacro

RUN scd_run,    xav_scd_cost
RUN scd_run16,  xav_scd_cost16
RUN scd_run16s, xav_scd_cost16s
