%include "dav1d_x86inc.asm"

SECTION_RODATA 64
ic:     dq 0x3FEF07C1F07C1F08, 0x3FED41D41D41D41D, 0x3FEBACF914C1BAD0, 0x3FEA41A41A41A41A
        dq 0x3FE8F9C18F9C18FA, 0x3FE7D05F417D05F4, 0x3FE6C16C16C16C17, 0x3FE5C9882B931057
        dq 0x3FE4E5E0A72F0539, 0x3FE4141414141414, 0x3FE3521CFB2B78C1, 0x3FE29E4129E4129E
        dq 0x3FE1F7047DC11F70, 0x3FE15B1E5F75270D, 0x3FE0C9714FBCDA3B, 0x3FE0410410410410
lc:     dq 0xC0A03EC64CC849AA, 0xC0A03E0EE3DC6BFB, 0xC0A03D7E2274355E, 0xC0A03D0FF62A1B96
        dq 0xC0A03CC0E918D413, 0xC0A03C8E04040658, 0xC0A03C74B74B3D16, 0xC0A03C72C8E10CC9
        dq 0xC0A03C8646050278, 0xC0A03CAD77D909FC, 0xC0A03CE6DA295492, 0xC0A03D3113E9A297
        dq 0xC0A03D8AF10A2285, 0xC0A03DF35D5CC0F9, 0xC0A03E69605462A4, 0xC0A03EEC1973D393
ex:     dq 0x3FF0000000000000, 0x3FEFB5586CF9890F, 0x3FEF72B83C7D517B, 0x3FEF387A6E756238
        dq 0x3FEF06FE0A31B715, 0x3FEEDEA64C123422, 0x3FEEBFDAD5362A27, 0x3FEEAB07DD485429
        dq 0x3FEEA09E667F3BCD, 0x3FEEA11473EB0187, 0x3FEEACE5422AA0DB, 0x3FEEC49182A3F090
        dq 0x3FEEE89F995AD3AD, 0x3FEF199BDD85529C, 0x3FEF5818DCFBA487, 0x3FEFA4AFA2A490DA
d1:     dq 0x405716FF873041DF
d2:     dq 0xC05152218688AF5C
d3:     dq 0x403ECBBE80476A08
d4:     dq 0xC01718E60C519D72
e0:     dq 0x3FA62E4326E3B617
e1:     dq 0x3F4EBF0A7AE98D84
e2:     dq 0x3EECE261F4F72AA6
fmask:  dq 0x000FFFFFFFFFFFFF, 0
s2frac: dq 0x0006A09E667F3BCD, 0
bit52:  dq 0x0010000000000000, 0
magic:  dq 0x4330000000000000, 0
m1023:  dq 0x43300000000003FF
half:   dq 0x3FE0000000000000
one:    dq 0x3FF0000000000000
p5:     dq 0x3FC999999999999A
p3:     dq 0x3FD5555555555555
l2e:    dq 0x3FF71547652B82FE
l102:   dq 0x3FD34413509F79FF

SECTION .text

INIT_XMM avx2
cglobal powf32, 0, 4, 6
    vmovd        r0d, xmm0
    vcvtss2sd    xmm0, xmm0, xmm0
    vcvtss2sd    xmm1, xmm1, xmm1
    shr          r0d, 19
    mov          r1d, r0d
    and          r1d, 15
    lea          r2, [ic]
    vandpd       xmm2, xmm0, [fmask]
    vorpd        xmm2, xmm2, [one]
    vcvtsi2sd    xmm0, xmm0, r0d
    vmulsd       xmm2, xmm2, [r2 + r1 * 8]
    vaddsd       xmm0, xmm0, [r2 + r1 * 8 + 128]
    vmulsd       xmm3, xmm2, xmm2
    vmovsd       xmm4, [d2]
    vfmadd213sd  xmm4, xmm2, [d1]
    vmovsd       xmm5, [d4]
    vfmadd213sd  xmm5, xmm2, [d3]
    vfmadd213sd  xmm5, xmm3, xmm4
    vfmadd213sd  xmm5, xmm2, xmm0
    vmulsd       xmm0, xmm5, xmm1
    vroundsd     xmm2, xmm0, xmm0, 9
    vcvttsd2si   r3, xmm2
    vsubsd       xmm2, xmm0, xmm2
    mov          r1d, r3d
    and          r1d, 15
    shl          r3, 48
    add          r3, [r2 + r1 * 8 + 256]
    test         r0d, r0d
    cmovz        r3, r0
    vmovq        xmm3, r3
    vmovsd       xmm4, [e2]
    vfmadd213sd  xmm4, xmm2, [e1]
    vfmadd213sd  xmm4, xmm2, [e0]
    vfmadd213sd  xmm4, xmm2, [one]
    vmulsd       xmm4, xmm4, xmm3
    vcvtsd2ss    xmm0, xmm4, xmm4
    RET

cglobal log10, 0, 0, 6
    vpand        xmm1, xmm0, [fmask]
    vpsrlq       xmm2, xmm0, 52
    vpor         xmm3, xmm1, [half]
    vpcmpgtq     xmm1, xmm1, [s2frac]
    vpandn       xmm4, xmm1, [bit52]
    vpor         xmm3, xmm3, xmm4
    vpor         xmm2, xmm2, [magic]
    vsubsd       xmm2, xmm2, [m1023]
    vmovsd       xmm4, [one]
    vandpd       xmm1, xmm1, xmm4
    vaddsd       xmm2, xmm2, xmm1
    vsubsd       xmm5, xmm3, xmm4
    vaddsd       xmm3, xmm3, xmm4
    vdivsd       xmm5, xmm5, xmm3
    vmulsd       xmm3, xmm5, xmm5
    vmovsd       xmm0, [p5]
    vfmadd213sd  xmm0, xmm3, [p3]
    vfmadd213sd  xmm0, xmm3, xmm4
    vaddsd       xmm5, xmm5, xmm5
    vmulsd       xmm5, xmm5, xmm0
    vfmadd132sd  xmm5, xmm2, [l2e]
    vmulsd       xmm0, xmm5, [l102]
    RET
