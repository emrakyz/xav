#!/usr/bin/env bash

((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 501)) || {
    echo "You need Bash 5.1+."
    exit 1
}

set -Eeuo pipefail

# one locale for every tool
export LC_ALL=C.UTF-8
# loginf fd 3 stays terminal; builds send 1 & 2 to logs
exec 3>&1

has_nvidia() { grep -qx 0x10de /sys/bus/pci/devices/*/vendor 2> /dev/null; }
# cards before turing; id below 1E00
old_nvidia() { grep -qE '^pci:v000010DEd0000(0[0-9A-F]|1[0-9A-D])[0-9A-F]{2}sv.*bc03' /sys/bus/pci/devices/*/modalias 2> /dev/null; }

install_deps() {
    ((UID != 0)) && { for i in sudo doas; do command -v "${i}" > /dev/null 2>&1 && priv="${i}"; done; }

    pm="unknown"
    for i in pacman dnf emerge; do command -v "${i}" > /dev/null 2>&1 && pm="${i}"; done

    case "${pm}" in
        "pacman")
            pkgs=(base-devel rustup nasm clang compiler-rt cmake llvm lld ninja meson curl gcc)
            needed=$(pacman -T "${pkgs[@]}") || ${priv:-} pacman -S --needed --noconfirm ${needed}
            ;;
        "dnf")
            pkgs=(
                glibc-static libstdc++-static nasm rustup clang clang-libs
                llvm lld compiler-rt llvm-libunwind-static autoconf automake
                libtool cmake ninja-build pkgconf meson curl gcc procps-ng
            )
            ${priv:-} dnf install -y "${pkgs[@]}"
            ;;
        "emerge")
            echo "You need Rust Nightly (-9999), nasm, clang/llvm toolchain"
            echo "USEFLAGS needed for toolchain: atomic-builtins profile static-libs sanitize compiler-rt"
            ;;
        *)
            echo "ERROR: You need Rust Nightly, nasm, clang/llvm/lld/compiler-rt toolchain"
            ;;
    esac

    command -v rustup > /dev/null 2>&1 && {
        rustup-init || true
        rustup toolchain install nightly
        rustup component add rust-src --toolchain nightly
        rustup default nightly
        rustup update
    }
}

BUILD_DIR="${HOME}/.local/src"
mkdir -p "${BUILD_DIR}"
XAV_DIR="$(realpath "$(dirname "${BASH_SOURCE[0]}")/..")"
export PATH="${BUILD_DIR}/cuda/bin:${PATH}"

R='\e[1;91m' B='\e[1;94m' P='\e[1;95m' Y='\e[1;93m'
N='\033[0m' C='\e[1;96m' G='\e[1;92m' W='\e[1;97m'

loginf() {
    sleep "0.1"

    case "${1}" in
        g) COL="${G}" MSG="DONE!" ;;
        r) COL="${R}" MSG="ERROR!" ;;
        b) COL="${B}" MSG="STARTING." ;;
    esac

    RAWMSG="${2}"
    DATE="$(date "+%Y-%m-%d ${C}/${P} %H:%M:%S")"
    LOG="${C}[${P}${DATE}${C}] ${Y}>>>${COL}${MSG}${Y}<<< - ${COL}${RAWMSG}${N}"

    echo -e "${LOG}" >&3
}

die() {
    loginf r "${1}"
    exit 1
}

handle_err() {
    local exit_code="${?}"
    local failed_command="${BASH_COMMAND}"
    local failed_line="${BASH_LINENO[0]}"

    trap - ERR INT

    [[ "${exit_code}" -eq 130 ]] && {
        echo -e "\n${R}Interrupted by user${N}"
        exit 130
    }

    loginf r "Line ${B}${failed_line}${R}: cmd ${B}'${failed_command}'${R} exited with ${B}\"${exit_code}\""

    [[ -f "${logfile:-}" ]] && {
        echo -e "\n${R}Output:${N}\n"
        cat "${logfile}"
    } >&3

    exit "${exit_code}"
}

handle_int() {
    echo -e "\n${R}Interrupted by user${N}"
    exit 130
}

# drain jobs, inc. descendants; freeze b4 enumerate
# prevent late forks; no logs stay
handle_exit() {
    # ERR too; set -E procsubs inherit traps (pgrep miss)
    trap '' INT TERM HUP ERR

    local pids i
    mapfile -t pids < <(jobs -p)
    for ((i = 0; i < ${#pids[@]}; i++)); do
        kill -STOP "${pids[i]}" 2> /dev/null || continue
        mapfile -t -O "${#pids[@]}" pids < <(pgrep -P "${pids[i]}")
    done
    kill -KILL "${pids[@]}" 2> /dev/null || true

    rm -f /tmp/{clone,build}_*_"$$".log
}

trap 'handle_err' ERR
trap 'handle_int' INT
trap 'handle_exit' EXIT

find_bin() {
    command -v "${1}" 2> /dev/null
}

detect_deps() {
    RUSTC_VERSION="$(rustc --version 2> /dev/null || true)"

    # compiler-rt builtins clang links
    HAS_HARD_REQS=true
    [[ "${RUSTC_VERSION}" == *nightly* &&
        -f "$(clang --rtlib=compiler-rt --print-libgcc-file-name 2> /dev/null)" &&
        -n "$(find_bin nasm)" && -n "$(find_bin ld.lld)" &&
        -n "$(find_bin clang)" && -n "$(find_bin llvm-ar)" ]] || HAS_HARD_REQS=false

    has_nvidia && HW=cuda || HW=vulkan
}

ensure_rustup_nightly() {
    command -v rustup > /dev/null 2>&1 || return 0

    # pin nightly for script regardless of user machine
    export RUSTUP_TOOLCHAIN="nightly"

    rustup toolchain list 2> /dev/null | grep -q '^nightly' || {
        loginf b "Installing Rust ${W}nightly${B} toolchain"
        rustup toolchain install nightly --component rust-src
        loginf g "Rust ${W}nightly${G} installed"
    }

    local sysroot rust_src
    sysroot="$(rustc --print sysroot 2> /dev/null || true)"
    [[ -n "${sysroot}" ]] || {
        loginf r "rustup is installed but nightly ${B}rustc${R} does not run"
        echo -e "${C}Try: ${W}rustup toolchain install nightly${N}"
        exit 1
    }

    rust_src="${sysroot}/lib/rustlib/src/rust/library/Cargo.lock"
    [[ -f "${rust_src}" ]] && return 0

    loginf b "Installing ${W}rust-src${B} for nightly"
    rustup component remove rust-src > /dev/null 2>&1 || true
    rustup component add rust-src

    [[ -f "${rust_src}" ]] || {
        loginf r "${B}rust-src${R} is still missing: ${B}${rust_src}"
        echo -e "${C}Try: ${W}rustup toolchain uninstall nightly && rustup toolchain install nightly --component rust-src${N}"
        exit 1
    }
    loginf g "${W}rust-src${G} installed"
}

show_build_menu() {
    ensure_rustup_nightly
    detect_deps
    "${HAS_HARD_REQS}" || {
        install_deps
        ensure_rustup_nightly
        detect_deps
    }

    for i in cargo clang pkgconf ninja meson cmake; do
        command -v "${i}" > /dev/null 2>&1 || {
            echo "Missing from PATH: ${i}"
            echo "You should restart your terminal to update PATH"
            exit 1
        }
    done

    cargo clean > /dev/null 2>&1
    rm -f Cargo.lock

    for i in "${!BUILD_MODES[@]}"; do
        printf "  ${Y}%d) ${P}%b${N}\n" "$((i + 1))" "${BUILD_MODES[i]}"
    done
    echo
}

select_encoders() {
    local n="${#ENCODER_NAMES[@]}" key i e mark

    echo -e "\n${C}Enabled Encoders ${W}(number toggles, enter confirms)${N}"
    printf "  ${G}[X] ${P}SVT-AV1${N}\n"

    while true; do
        for ((i = 0; i < n; i++)); do
            ((ENC_ON[${ENCODER_FEATS[i]}])) && mark="${G}[X]" || mark="${R}[ ]"
            printf "  ${mark} ${P}%s ${Y}(%d)${N}\n" "${ENCODER_NAMES[i]}" "$((i + 1))"
        done

        read -rsn1 key
        [[ "${key}" ]] || break
        [[ "${key}" =~ ^[1-9]$ ]] && ((key <= n)) && {
            e="${ENCODER_FEATS[key - 1]}"
            ENC_ON["${e}"]=$((1 - ENC_ON[${e}]))
        }
        printf "\e[%dA" "${n}"
    done
}

declare -A ARTIFACT=(
    [dav1d]="install/lib/libdav1d.a"
    [FFmpeg]="install/lib/libavcodec.a"
    [opus]="install/lib/libopus.a"
    ["SVT-AV1"]="Bin/Release/libSvtAv1Enc.a"
    ["SVT-AV2"]="Bin/Release/libsvtav2.a"
    [dav2d]="install/lib/libdav2d.a"
    [vulkan]="install/lib/pkgconfig/vulkan.pc"
    ["nv-codec-headers"]="install/lib/pkgconfig/ffnvcodec.pc"
    [cuda]="bin/nvcc"
    [Vship]="libvship.a"
    [avm]="build/libavm_full.a"
    [vvenc]="lib/release-static/libvvenc.a"
    [vvdec]="lib/release-static/libvvdec.a"
    [x265_git]="source/build-xav/libx265.a"
    [x264]="libx264.a"
    ["Digital-Subband-Video-2"]="lib/libdsv2.a"
)
TREES=(dav1d FFmpeg opus SVT-AV1 nv-codec-headers vulkan Vship cuda SVT-AV2 dav2d avm vvenc vvdec x265_git x264
    Digital-Subband-Video-2)
declare -A ENC_OF=(["SVT-AV1"]=svt-av1 ["SVT-AV2"]=svt-av2 [x264]=x264 [x265_git]=x265 [vvenc]=vvenc
    ["Digital-Subband-Video-2"]=dsv2)
declare -A FFI_OF=(["SVT-AV1"]="svt svt_av1_enc_" ["SVT-AV2"]="svt2 svt_av2_enc_" [x264]="x264 x264_"
    [x265_git]="x265 x265_" [vvenc]="vvenc vvenc_" [opus]="opus opus_" [dav1d]="dav1d dav1d_" [dav2d]="dav2d dav2d_"
    [vvdec]="vvdec vvdec_" ["Digital-Subband-Video-2"]="dsv2 dsv_"
    [FFmpeg]="annexb,source,lavf (av|avcodec|avformat|swr)_")
# tq decoder -> encoder; trained only by encoder probes
declare -A PROBE_OF=([dav1d]="SVT-AV1" [dav2d]="SVT-AV2" [vvdec]=vvenc)
# lib archive if not artifact
declare -A LIB_OUT=([dav1d]=build/src/libdav1d.a [dav2d]=build/src/libdav2d.a)
# training crf/qp if none in -p; tq moves to -f c-c, 1 probe/chunk
declare -A PGO_CRF=(["svt-av1"]="--crf 25" ["svt-av2"]="--crf 110" [x264]="--crf 23" [x265]="--crf 28" [vvenc]="--qp 32"
    [dsv2]="--crf 15")
# peak in 1/10 raw 10bit frames, /frame & fixed; x26* lookahead holds whole chunk
declare -A PGO_MEM=(["SVT-AV1"]="29 2200" ["SVT-AV2"]="32 3000" [x264]="41 180" [x265_git]="34 260"
    [vvenc]="10 760" ["Digital-Subband-Video-2"]="10 100")
# value profile nodes/site = runtime cap (24), never short
VP_NODES=-vp-counters-per-site=24

on() { ((ENC_ON[${1}])); }
tq() { ((mode_choice == 1)); }
built() { [[ -f "${BUILD_DIR}/${1}/${ARTIFACT[${1}]}" ]]; }
trained() {
    [[ "${1}" != Digital-Subband-Video-2 ]] || return # block dsv2 pgo for now
    [[ "${pgo}" == on && -v FFI_OF[${1}] ]] || return
    [[ ! -v PROBE_OF[${1}] ]] || { tq && want "${PROBE_OF[${1}]}"; }
}
in_pgo() { [[ " ${pgo_trees[*]} " == *" ${1} "* ]]; }

want() {
    case "${1}" in
        nv-codec-headers) [[ "${HW}" == cuda ]] ;;
        vulkan) [[ "${HW}" == vulkan ]] ;;
        Vship) tq ;;
        cuda) tq && [[ "${HW}" == cuda ]] ;;
        SVT-AV2) on svtav2 ;;
        dav2d) tq && { on svtav2 || on avm; } ;;
        avm | vvenc | x264) on "${1}" ;;
        vvdec) tq && on vvenc ;;
        x265_git) on x265 ;;
        Digital-Subband-Video-2) on dsv2 ;;
    esac
}

cleanup_existing() {
    local dir art hw tag successful=() incomplete=()

    for dir in "${TREES[@]}"; do
        want "${dir}" && [[ -d "${BUILD_DIR}/${dir}" ]] || continue
        art="${ARTIFACT[${dir}]}"
        # tree of another svt fork or hw back; not requested
        case "${dir}" in
            SVT-AV1)
                [[ "$(git -C "${BUILD_DIR}/SVT-AV1" config remote.origin.url 2> /dev/null)" == "${svt_fork_url}" ]] || art=""
                ;;
            FFmpeg) grep -qx "#define CONFIG_${HW^^} 1" "${BUILD_DIR}/FFmpeg/config.h" 2> /dev/null || art="" ;;
            Vship)
                [[ -f "${BUILD_DIR}/Vship/include/libvshipSpvShaders.hpp" ]] && hw=vulkan || hw=cuda
                [[ "${hw}" == "${HW}" ]] || art=""
                ;;
        esac
        [[ -v FFI_OF[${dir}] ]] && {
            tag="$(tag_file "${dir}")"
            [[ -f "${tag}" && "$(< "${tag}")" == "$(pgo_tag "${dir}")" ]] || art=""
        }
        [[ -f "${BUILD_DIR}/${dir}/${art}" ]] && successful+=("${dir}") || incomplete+=("${dir}")
    done

    ((${#successful[@]} == 0 && ${#incomplete[@]} == 0)) && return

    ((${#successful[@]})) && {
        echo -e "\n${G}Successful builds:${N}"
        printf "  ${G}✓ %s${N}\n" "${successful[@]}"
    }

    ((${#incomplete[@]})) && {
        echo -e "\n${Y}Incomplete builds (will be deleted and rebuilt):${N}"
        printf "  ${Y}✗ %s${N}\n" "${incomplete[@]}"
    }

    ((interactive)) && ((${#successful[@]})) && {
        echo -ne "\n${C}Update them too (re-clone latest from git)? (y/N): ${N}"
        read -r choice
        [[ "${choice}" =~ ^[Yy]$ ]] && update=1
    }
    ((update)) && {
        incomplete+=("${successful[@]}")
        successful=()
    }

    for dir in "${incomplete[@]}"; do
        rm -rf "${BUILD_DIR:?}/${dir}"
    done

    echo
}

# default clone keeps history (version tags), not old blobs
clone() {
    [[ -d "${BUILD_DIR}/${1}" ]] && return
    (
        logfile="/tmp/clone_${1##*/}_$$.log"
        git clone ${3:---filter=blob:none} "${2}" "${BUILD_DIR}/${1}" > "${logfile}" 2>&1
        rm -f "${logfile}"
    ) &
}

fetch_cuda() {
    local url="https://developer.download.nvidia.com/compute/cuda/redist" json parts redist i file

    # cuda 13 dropped b4 turing; has nvvm and crt in nvcc
    old_nvidia && json="redistrib_12.9.2.json" parts=(cuda_nvcc cuda_cudart cuda_cccl) || {
        json="$(curl -fsSL "${url}/" | grep -o 'redistrib_[0-9.]*\.json' | sort -uV | tail -n 1)"
        parts=(cuda_nvcc libnvvm cuda_crt cuda_cudart cccl)
    }
    redist="$(curl -fsSL "${url}/${json}")"
    # moved into place whole (for incomplete DLs)
    rm -rf "${BUILD_DIR}/cuda.part"
    mkdir "${BUILD_DIR}/cuda.part"
    for i in "${parts[@]}"; do
        file="$(grep -o "\"${i}/linux-x86_64/[^\"]*" <<< "${redist}" | tr -d '"')"
        curl -fsSL "${url}/${file}" | tar -xJ -C "${BUILD_DIR}/cuda.part" --strip-components=1 --no-same-owner
    done
    # cuda 12 and glibc 2.41+ clash; fix
    old_nvidia && sed -i -E -e 's/( (rsqrt|sinpi|cospi)f?\((double|float) x\));$/\1 noexcept (true);/' \
        -e 's/^(__func__\((double|float) (rsqrt|sinpi|cospi)f?\((const )?(double|float) a\))\)$/\1 noexcept (true))/' \
        -e 's/^(#define __NV_ATTR_UNUSED_FOR_LAUNCH __attribute__\(\()unused/\1used/' \
        "${BUILD_DIR}/cuda.part/include/crt/"{math_functions.h,math_functions.hpp,host_runtime.h}
    mv "${BUILD_DIR}/cuda.part" "${BUILD_DIR}/cuda"
}

clone_phase() {
    loginf b "Cloning repositories in parallel"

    clone opus https://github.com/xiph/opus
    clone SVT-AV1 "${svt_fork_url}"
    clone dav1d https://code.videolan.org/videolan/dav1d.git
    clone FFmpeg https://github.com/FFmpeg/FFmpeg
    want nv-codec-headers && clone nv-codec-headers https://github.com/FFmpeg/nv-codec-headers "--depth 1"
    want vulkan && {
        mkdir -p "${BUILD_DIR}/vulkan"
        clone vulkan/Vulkan-Headers https://github.com/KhronosGroup/Vulkan-Headers.git "--depth 1"
        clone vulkan/Vulkan-Loader https://github.com/KhronosGroup/Vulkan-Loader.git "--depth 1"
    }
    want Vship && clone Vship https://codeberg.org/Line-fr/Vship "--depth 1"
    want cuda && [[ ! -d "${BUILD_DIR}/cuda" ]] && { fetch_cuda & }
    want SVT-AV2 && clone SVT-AV2 https://github.com/AOMediaCodec/SVT-AV2
    want dav2d && clone dav2d https://code.videolan.org/videolan/dav2d.git
    want avm && clone avm https://github.com/AOMediaCodec/avm
    want vvenc && clone vvenc https://github.com/fraunhoferhhi/vvenc "--depth 1"
    want vvdec && clone vvdec https://github.com/fraunhoferhhi/vvdec "--depth 1"
    want x265_git && clone x265_git https://bitbucket.org/multicoreware/x265_git "--depth 1"
    want x264 && clone x264 https://code.videolan.org/videolan/x264.git "--depth 1"
    want Digital-Subband-Video-2 && clone Digital-Subband-Video-2 https://github.com/emrakyz/Digital-Subband-Video-2 "--depth 1"

    local pid
    while wait -n -p pid; do :; done
    [[ -v pid ]] && exit 1

    loginf g "Clones complete"
}

enter() {
    built "${1}" && return 1
    loginf b "Building ${2:-${1}}"
    log_to "${1}"
    cd "${BUILD_DIR}/${1}"
}
log_to() {
    logfile="/tmp/build_${1}_$$.log"
    exec > "${logfile}" 2>&1
}
finish() {
    rm -f "${logfile}"
    loginf g "${1}"
}

sedx() {
    local opts=() script=() files=() sums=() i
    while ((${#})); do
        case "${1}" in
            -e) script+=("${1}" "${2}") && shift ;;
            -*) opts+=("${1}") ;;
            *) ((${#script[@]})) && files+=("${1}") || script=("${1}") ;;
        esac
        shift
    done
    for i in "${files[@]}"; do sums+=("$(cksum < "${i}")"); done
    sed -i "${opts[@]}" "${script[@]}" "${files[@]}"
    for i in "${!files[@]}"; do
        [[ "$(cksum < "${files[i]}")" != "${sums[i]}" ]] || die "${PWD#"${BUILD_DIR}/"}: anchor moved in ${files[i]}"
    done
}

# later -D wins
cm() {
    cmake -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER="${CC}" -DCMAKE_CXX_COMPILER="${CXX}" \
        -DCMAKE_C_FLAGS="${CFLAGS}" -DCMAKE_CXX_FLAGS="${CXXFLAGS}" "${@}"
}

build_dav() {
    enter "${1}" || return 0

    # release trim_dsp forces march tiers on & mask ones above
    # slow gather is uarch trait MUST stay runtime
    sedx 's|^    unsigned flags = '"${1}"'_cpu_flags \& '"${1}"'_cpu_flags_mask;$|&\
    flags \&= '"${1}"'_get_default_cpu_flags() \| '"${1^^}"'_X86_CPU_FLAG_SLOW_GATHER; /* xav: -march tier */|' src/cpu.h
    split_x86inc src/ext/x86/x86inc.asm src

    meson setup build --default-library=static \
        --buildtype=release \
        --prefix="${BUILD_DIR}/${1}/install" \
        --libdir=lib \
        -Denable_tools=false \
        -Denable_examples=false \
        "${@:2}" \
        -Denable_asm=true
    # pgo builds stay in build/; plain install first for ffmpeg configure link test
    in_pgo "${1}" && ninja -C build install
    finish_lib "${1}" "${1}"
}

dav_lib() {
    cd "${BUILD_DIR}/${1}"
    if [[ -n "${2}" ]]; then
        meson configure build -Dc_args="${CFLAGS} ${2}"
        ninja -C build "${LIB_OUT[${1}]#build/}"
    else
        ninja -C build install
    fi
}

build_vulkan() {
    enter vulkan "Vulkan (headers + loader)" || return 0
    local install_dir="${BUILD_DIR}/vulkan/install"

    cm -S Vulkan-Headers -B Vulkan-Headers/build \
        -DVULKAN_HEADERS_ENABLE_MODULE=OFF \
        -DCMAKE_INSTALL_PREFIX="${install_dir}"
    ninja -C Vulkan-Headers/build install

    sedx 's/add_library(vulkan SHARED)/add_library(vulkan STATIC)/' Vulkan-Loader/loader/CMakeLists.txt
    sedx '/install(TARGETS vulkan EXPORT/d' Vulkan-Loader/loader/CMakeLists.txt
    sedx '/install(EXPORT VulkanLoaderConfig/d' Vulkan-Loader/loader/CMakeLists.txt

    cm -S Vulkan-Loader -B Vulkan-Loader/build \
        -DCMAKE_INSTALL_PREFIX="${install_dir}" \
        -DCMAKE_INSTALL_LIBDIR=lib \
        -DBUILD_SHARED_LIBS=OFF \
        -DBUILD_WSI_XCB_SUPPORT=OFF \
        -DBUILD_WSI_XLIB_SUPPORT=OFF \
        -DBUILD_WSI_WAYLAND_SUPPORT=OFF \
        -DBUILD_WSI_DIRECTFB_SUPPORT=OFF \
        -DVULKAN_HEADERS_INSTALL_DIR="${install_dir}" \
        -DCMAKE_ASM_COMPILER="${CC}"
    ninja -C Vulkan-Loader/build
    mkdir -p "${install_dir}/lib/pkgconfig"
    cp Vulkan-Loader/build/loader/libvulkan.a "${install_dir}/lib/"
    cat > "${install_dir}/lib/pkgconfig/vulkan.pc" <<- VKPC
	prefix=${install_dir}
	includedir=\${prefix}/include
	libdir=\${prefix}/lib

	Name: Vulkan-Loader
	Description: Vulkan Loader
	Version: 1.4
	Libs: -L\${libdir} -lvulkan
	Libs.private: -ldl -lpthread -lm
	Cflags: -I\${includedir}
	VKPC

    finish "Vulkan built successfully"
}

build_nvheaders() {
    enter nv-codec-headers || return 0
    make PREFIX="${BUILD_DIR}/nv-codec-headers/install" install

    finish "nv-codec-headers installed"
}

build_vship() {
    enter Vship "Vship (${HW})" || return 0
    cp -f "${XAV_DIR}/build/vship.mk" xav.mk
    make -f xav.mk "build${HW}"

    finish "Vship built successfully"
}

build_ffmpeg() {
    enter FFmpeg || return 0
    export PKG_CONFIG_PATH="${BUILD_DIR}/dav1d/install/lib/pkgconfig:${BUILD_DIR}/FFmpeg/install/lib/pkgconfig"

    # vulkan-headers removed VK_KHR_portability_subset; ffmpeg still references that
    sedx '/^static const VulkanOptExtension optional_device_exts\[\] = {$/i\
#ifndef VK_KHR_PORTABILITY_SUBSET_EXTENSION_NAME\
#define VK_KHR_PORTABILITY_SUBSET_EXTENSION_NAME "VK_KHR_portability_subset"\
#endif\
' libavutil/hwcontext_vulkan.c

    # static only, avcodec & avformat copies of avutil vulkan.c & file_open.c clash in own lto
    sedx '/^OBJS-.(CONFIG_VULKAN) .*+= vulkan\.o vulkan_video\.o$/s/ vulkan\.o / /' libavcodec/Makefile
    sedx '/^OBJS-.(HAVE_LIBC_MSVCRT) *+= file_open\.o$/d' libavcodec/Makefile libavformat/Makefile

    # av_get_cpu_flags() as consts; init code folds
    # untaken tiers lose their ref. slow gather stays runtime in
    # out of line probe; const wrapper inlines in every init
    sedx '/^int av_get_cpu_flags(void)$/,/^}$/{
s/^int av_get_cpu_flags(void)$/static __attribute__((noinline)) int xav_ff_cpu_runtime(void)/
/^}$/a\
\
__attribute__((always_inline)) int av_get_cpu_flags(void)\
{\
    return XAV_FF_CPU | (xav_ff_cpu_runtime() \& AV_CPU_FLAG_SLOW_GATHER);\
}
}' libavutil/cpu.c
    use_isa_header libavutil/cpu.c
    split_x86inc libavutil/x86/x86inc.asm libavcodec libavutil libswresample

    # tiers above march are not assembled
    local isa_args=()
    target_avx512 || isa_args+=(--disable-avx512)
    target_avx512icl || isa_args+=(--disable-avx512icl)
    target_has AES || isa_args+=(--disable-aesni)
    target_has XOP || isa_args+=(--disable-xop)
    target_has FMA4 || isa_args+=(--disable-fma4)

    local hw_args=() hw_cflags="" hw_ldflags=""
    [[ "${HW}" == cuda ]] && {
        PKG_CONFIG_PATH+=":${BUILD_DIR}/nv-codec-headers/install/lib/pkgconfig"
        hw_args=(--enable-ffnvcodec --enable-nvdec --enable-cuvid --enable-decoder={h264,hevc,av1,vp9,vc1}_cuvid)
    } || {
        PKG_CONFIG_PATH+=":${BUILD_DIR}/vulkan/install/lib/pkgconfig"
        hw_cflags=" -I${BUILD_DIR}/vulkan/install/include"
        hw_ldflags=" -L${BUILD_DIR}/vulkan/install/lib"
        hw_args=(--enable-vulkan --enable-vulkan-static --enable-hwaccel={h264,hevc,av1,vp9}_vulkan)
    }

    local demuxers=(matroska mov mpegts mpegps flv avi ivf yuv4mpegpipe h264 hevc vvc ogg)
    local decoders=(
        ffv1 rawvideo h264 hevc mpeg2video mpeg1video mpeg4 av1 libdav1d vp9 vc1 vvc
        aac aac_latm ac3 eac3 dca truehd mlp mp1 mp1float mp2 mp2float mp3 mp3float opus vorbis flac alac ape
        tak tta wavpack wmalossless wmapro wmav1 wmav2 mpc7 mpc8 dsd_lsbf dsd_lsbf_planar dsd_msbf dsd_msbf_planar
        pcm_s16le pcm_s16be pcm_s24le pcm_s24be pcm_s32le pcm_s32be pcm_f32le pcm_f32be pcm_f64le pcm_f64be
        pcm_bluray pcm_dvd
    )
    local parsers=(h264 hevc mpeg4video mpegvideo av1 vp9 vvc vc1 aac ac3 dca mpegaudio opus vorbis flac)

    ./configure \
        --cc="${CC}" \
        --cxx="${CXX}" \
        --ar="${AR}" \
        --nm="${NM}" \
        --ranlib="${RANLIB}" \
        --strip="${STRIP}" \
        --extra-cflags="${CFLAGS}${hw_cflags}" \
        --extra-cxxflags="${CXXFLAGS}${hw_cflags}" \
        --extra-ldflags="-fuse-ld=lld -flto=full${hw_ldflags}" \
        --disable-shared \
        --enable-static \
        --disable-debug \
        --pkg-config-flags="--static" \
        --disable-network \
        --disable-autodetect \
        --disable-all \
        --enable-avcodec \
        --enable-avformat \
        --enable-avutil \
        --enable-swresample \
        --enable-protocol=file \
        "${demuxers[@]/#/--enable-demuxer=}" \
        "${decoders[@]/#/--enable-decoder=}" \
        --enable-libdav1d \
        "${parsers[@]/#/--enable-parser=}" \
        --enable-bsf=extract_extradata \
        "${isa_args[@]}" \
        "${hw_args[@]}"

    finish_lib FFmpeg FFmpeg
}

# flag after configure, kept out of probes; with flag, libs merge into 1 archive for own lto
ffmpeg_lib() {
    local l="${BUILD_DIR}/FFmpeg/install/lib" f
    cd "${BUILD_DIR}/FFmpeg"
    if [[ -n "${1}" ]]; then
        [[ -f ffbuild/config.mak.xav ]] || cp ffbuild/config.mak ffbuild/config.mak.xav
        cp -f ffbuild/config.mak.xav ffbuild/config.mak
        sedx "s|^CFLAGS=|CFLAGS=${1} |" ffbuild/config.mak
        make clean
    fi
    make -j"$(nproc)"
    make install DESTDIR="${BUILD_DIR}/FFmpeg/install" prefix=""
    if [[ -n "${1}" ]]; then
        for f in avformat avutil swresample; do
            llvm-ar qL "${l}/libavcodec.a" "${l}/lib${f}.a"
            rm "${l}/lib${f}.a"
            llvm-ar rcs "${l}/lib${f}.a"
        done
    fi
}

opus_lib() {
    cd "${BUILD_DIR}/opus"
    cm -B build \
        -DCMAKE_INSTALL_PREFIX="${BUILD_DIR}/opus/install" \
        -DCMAKE_C_FLAGS="${CFLAGS/ -ffast-math/}${1:+ ${1}}" \
        -DCMAKE_INSTALL_LIBDIR=lib \
        -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
        -DOPUS_BUILD_TESTING=OFF \
        -DOPUS_BUILD_SHARED_LIBRARY=OFF \
        -DOPUS_BUILD_PROGRAMS=OFF \
        -DOPUS_X86_PRESUME_SSE4_1=ON \
        -DOPUS_X86_PRESUME_AVX2=ON \
        -DOPUS_ENABLE_FLOAT_API=ON
    ninja -C build
    ninja -C build install
}

build_opus() {
    enter opus || return 0
    finish_lib opus opus
}

svt_lib() {
    local flag="${1}" out="${2}" isa=disable-avx512
    shift 2
    target_avx512 && isa=enable-avx512
    ./build.sh asm=nasm static disable-lto "${isa}" native jobs="$(nproc)" release verbose log-quiet -- \
        -DCMAKE_C_FLAGS="${CFLAGS} ${flag}" -DCMAKE_C_FLAGS_RELEASE="-DNDEBUG ${CFLAGS}" \
        -DBUILD_APPS=OFF -DCMAKE_OUTPUT_DIRECTORY="${out}" "${@}"
}

# flag after configure, kept out of probes
x264_lib() {
    # c++ flags break -fno-lto probes; -fwhole-program-vtables gives c++ libs split units
    local cf="${CFLAGS//-fwhole-program-vtables/}"
    cd "${BUILD_DIR}/x264"
    find . -name '*.o' -delete
    CFLAGS="${cf//-fvisibility-inlines-hidden/} -fsplit-lto-unit" ./configure \
        --disable-cli \
        --enable-static \
        --disable-opencl \
        --disable-thread \
        --disable-interlaced \
        --disable-avs \
        --disable-swscale \
        --disable-lavf \
        --disable-ffms \
        --disable-gpac \
        --disable-lsmash \
        --disable-bashcompletion \
        --bit-depth=10 \
        --chroma-format=420
    [[ -z "${1}" ]] || sedx "s|^CFLAGS=|CFLAGS=${1} |" config.mak
    make -j"$(nproc)" libx264.a
}

x265_lib() {
    cd "${BUILD_DIR}/x265_git/source"
    cm -S . -B build-xav \
        -DHIGH_BIT_DEPTH=ON \
        -DMAIN12=OFF \
        -DEXPORT_C_API=ON \
        -DENABLE_SHARED=OFF \
        -DENABLE_CLI=OFF \
        -DENABLE_PIC=OFF \
        -DENABLE_ASSEMBLY=ON \
        -DENABLE_LIBNUMA=OFF \
        -DENABLE_HDR10_PLUS=OFF \
        -DENABLE_SVT_HEVC=OFF \
        -DENABLE_LIBVMAF=OFF \
        -DENABLE_ALPHA=OFF \
        -DENABLE_MULTIVIEW=OFF \
        -DENABLE_SCC_EXT=OFF \
        -DENABLE_TESTS=OFF \
        -DDETAILED_CU_STATS=OFF \
        -DCHECKED_BUILD=OFF \
        -DWARNINGS_AS_ERRORS=OFF \
        ${1:+"-DCMAKE_C_FLAGS=${CFLAGS} ${1}" "-DCMAKE_CXX_FLAGS=${CXXFLAGS} ${1}"}
    ninja -C build-xav x265-static
}

vvenc_lib() {
    cd "${BUILD_DIR}/vvenc"
    cm -B build \
        -DCMAKE_CXX_SCAN_FOR_MODULES=OFF \
        -DBUILD_SHARED_LIBS=OFF \
        -DVVENC_ENABLE_WERROR=OFF \
        -DVVENC_ENABLE_INSTALL=OFF \
        -DVVENC_ENABLE_LINK_TIME_OPT=OFF \
        -DVVENC_ENABLE_UNSTABLE_API=OFF \
        -DVVENC_ENABLE_TRACING=OFF \
        ${1:+"-DCMAKE_C_FLAGS=${CFLAGS} ${1}" "-DCMAKE_CXX_FLAGS=${CXXFLAGS} ${1}"}
    ninja -C build vvenc
}

vvdec_lib() {
    cd "${BUILD_DIR}/vvdec"
    cm -B build \
        -DCMAKE_CXX_SCAN_FOR_MODULES=OFF \
        -DBUILD_SHARED_LIBS=OFF \
        -DVVDEC_LIBRARY_ONLY=ON \
        -DVVDEC_ENABLE_WERROR=OFF \
        -DVVDEC_ENABLE_LINK_TIME_OPT=OFF \
        -DVVDEC_ENABLE_UNSTABLE_API=OFF \
        -DVVDEC_ENABLE_TRACING=OFF \
        ${1:+"-DCMAKE_C_FLAGS=${CFLAGS} ${1}" "-DCMAKE_CXX_FLAGS=${CXXFLAGS} ${1}"}
    ninja -C build vvdec
}

dsv2_lib() {
    local f
    cd "${BUILD_DIR}/Digital-Subband-Video-2"
    mkdir -p lib obj
    for f in bmc bs dsv dsv_decoder dsv_encoder frame hme hzcc sbt; do
        "${CC}" ${CFLAGS} ${1} -DDSV_MEMORY_STATS=0 -c "src/${f}.c" -o "obj/${f}.o" &
    done
    reap
    "${AR}" rcs lib/libdsv2.a obj/*.o
}

lib() {
    case "${1}" in
        SVT-AV1)
            cd "${BUILD_DIR}/SVT-AV1/Build/linux"
            svt_lib "${2}" "${BUILD_DIR}/SVT-AV1/Bin/Release"
            ;;
        SVT-AV2)
            cd "${BUILD_DIR}/SVT-AV2/Build/linux"
            svt_lib "${2}" "${BUILD_DIR}/SVT-AV2/Bin/Release" -DSVT_AV2_LOCALIZE_SYMBOLS=OFF
            ;;
        x264) x264_lib "${2}" ;;
        x265_git) x265_lib "${2}" ;;
        Digital-Subband-Video-2) dsv2_lib "${2}" ;;
        vvenc) vvenc_lib "${2}" ;;
        vvdec) vvdec_lib "${2}" ;;
        dav1d | dav2d) dav_lib "${1}" "${2}" ;;
        opus) opus_lib "${2}" ;;
        FFmpeg) ffmpeg_lib "${2}" ;;
    esac
}

# own lto, 1 profile summary/lto link
lto_lib() {
    local t="${1}" a="${2}" out="${3}" d="${2%/*}/lto" cg="${CFLAGS/-flto=full/}" ffi pre m f n=0 bc=() nat=() src=()
    local -A seen=()
    shift 3
    read -r ffi pre <<< "${FFI_OF[${t}]}"
    for f in ${ffi//,/ }; do src+=("${XAV_DIR}/src/${f}.rs"); done
    # ffmpeg calls dav1d too, whole public api
    [[ "${t}" != dav1d ]] || src+=("${BUILD_DIR}/dav1d/include/dav1d")
    rm -rf "${d}"
    mkdir -p "${d}/m"
    # member names repeat (x264), nth each time
    while read -r m; do
        llvm-ar xN "$((++seen[${m}]))" --output="${d}/m" "${a}" "${m}"
        f="${d}/$((n++))-${m}"
        mv "${d}/m/${m}" "${f}"
        if [[ "$(head -c 2 "${f}")" == BC ]]; then bc+=("${f}"); else nat+=("${f}"); fi
    done < <(llvm-ar t "${a}")
    # global, symbols xav calls & native objects use
    {
        grep -rhoE "\b(xav_)?${pre}[A-Za-z0-9_]+" "${src[@]}" "${XAV_DIR}/asm"
        if ((${#nat[@]})); then "${NM}" -u --format=just-symbols "${nat[@]}"; fi
    } | grep -v -e '^$' -e ':$' | sort -u > "${d}/api"
    llvm-link "${bc[@]}" -o "${d}/a.bc"
    opt -passes='internalize,lto<O3>' -internalize-public-api-file="${d}/api" -inline-threshold=1000 \
        -extra-vectorizer-passes "${@}" "${d}/a.bc" -o "${d}/b.bc"
    "${CC}" ${cg/-fwhole-program-vtables/} -c -Xclang -disable-llvm-passes -ffunction-sections -fdata-sections \
        -mllvm -enable-ext-tsp-block-placement "${d}/b.bc" -o "${d}/lto.o"
    # svt-av2 asm names clash with svt-av1, prefix xav2_
    [[ "${t}" == SVT-AV2 ]] && {
        "${NM}" -g --defined-only --format=just-symbols "${nat[@]}" | grep -E '^[A-Za-z_][A-Za-z0-9_]*$' |
            sort -u | sed 's/.*/& xav2_&/' > "${d}/xav2.map"
        for f in "${d}/lto.o" "${nat[@]}"; do llvm-objcopy --redefine-syms="${d}/xav2.map" "${f}"; done
    }
    "${AR}" rcs "${d}/l.a" "${d}/lto.o" "${nat[@]}"
    mv "${d}/l.a" "${out}"
    rm -rf "${d}"
}

own() {
    local t="${BUILD_DIR}/${1}"
    lib "${1}" "${2}"
    mkdir -p "${t}/pgo"
    mv "${t}/${LIB_OUT[${1}]:-${ARTIFACT[${1}]}}" "${t}/pgo/bc.a"
    lto_lib "${1}" "${t}/pgo/bc.a" "${@:3}"
}

finish_lib() {
    local t="${BUILD_DIR}/${1}" a="${ARTIFACT[${1}]}"
    if in_pgo "${1}"; then
        own "${1}" "-fprofile-generate -mllvm ${VP_NODES}" "${t}/pgo/${a##*/}"
        finish "${2} instrumented"
        return
    fi
    stamp "${1}" off
    # svt-av2 asm (xav2_) needs own lto anyway
    if [[ "${1}" == SVT-AV2 ]]; then
        own "${1}" "" "${t}/${a}"
        rm -rf "${t}/pgo"
    else
        lib "${1}" ""
    fi
    finish "${2} built successfully"
}

svt_common() {
    sed -i -e 's/set(CMAKE_POSITION_INDEPENDENT_CODE ON)/set(CMAKE_POSITION_INDEPENDENT_CODE OFF)/' \
        -e 's/set(CMAKE_C_STANDARD 99)/set(CMAKE_C_STANDARD 23)/' -e 's/set(CMAKE_CXX_STANDARD 11)/set(CMAKE_CXX_STANDARD 23)/' \
        -e '/relro/s/^/#/' -e '/mno-avx/s/^/#/' -e '/fstack-protector-strong/s/^/#/' -e '/FORTIFY_SOURCE/s/^/#/' \
        -e '/gdwarf/s/^/#/' -e '/gnull/s/^/#/' CMakeLists.txt

    # 8 MB thread stacks (default 1 MiB overflows with PGO)
    sedx 's|0, // default stack size|8 * 1024 * 1024, // default stack size|' Source/Lib/Codec/svt_threads.c
    sedx 's|0, // thread active when created|STACK_SIZE_PARAM_IS_A_RESERVATION, // thread active when created|' Source/Lib/Codec/svt_threads.c

    sedx '/^#ifndef CONFIG_X86_AVX2_IS_GUARANTEED$/,/^#endif$/s/       0$/       1/' "Source/API/${2}"

    # ModeDecisionContext is alignof 32 came from plain calloc 16B (SIGSEGV full_loop_core)
    sedx '/^\/\/ Returns 0 in case of overflow of nmemb \* size.$/i\
#define XAV_SVT_ALIGN(p) (__alignof__(*(p)) > 16 ? __alignof__(*(p)) : 0)\
static inline void* xav_svt_aligned(size_t align, size_t size, int zero) {\
    void* p = aligned_alloc(align, size);\
    if (p \&\& zero)\
        __builtin_memset(p, 0, size);\
    return p;\
}\
#define XAV_SVT_MALLOC(p, size) \\\
    (XAV_SVT_ALIGN(p) ? xav_svt_aligned(XAV_SVT_ALIGN(p), (size), 0) : '"${1}"'malloc(size))\
#define XAV_SVT_CALLOC(p, count, size) \\\
    (XAV_SVT_ALIGN(p) ? xav_svt_aligned(XAV_SVT_ALIGN(p), (size_t)(count) * (size), 1) : '"${1}"'calloc((count), (size)))\
' Source/Lib/Codec/svt_malloc.h
    sedx "s|void\* malloced_p = ${1}malloc(size);|void* malloced_p = XAV_SVT_MALLOC(pointer, size);|" Source/Lib/Codec/svt_malloc.h
    sedx "s|pointer = ${1}calloc(count, size);|pointer = XAV_SVT_CALLOC(pointer, count, size);|" Source/Lib/Codec/svt_malloc.h

    split_x86inc Source/Lib/ASM_SSE2/x86inc.asm Source/Lib
}

build_svtav1() {
    enter SVT-AV1 "SVT-AV1 (${svt_fork_name})" || return 0
    svt_common svt_ EbConfigMacros.h

    sedx 's|const size_t min_stack_size = 1024 \* 1024;|const size_t min_stack_size = 8 * 1024 * 1024;|' Source/Lib/Codec/svt_threads.c

    sedx '/^    svt_aom_setup_common_rtcd_internal(scs->static_config.use_cpu_flags);$/,/^    svt_aom_build_blk_geom(scs->svt_aom_geom_idx, scs->blk_geom_mds);$/c\
    return_error = svt_shared_setup(scs);\
    if (return_error != EB_ErrorNone)\
        return return_error;' Source/Lib/Globals/enc_handle.c
    sedx '/^DEFINE_ONCE(global_tables_once);$/a\
\
static uint64_t          shared_cpu_flags;\
static uint32_t          shared_geom_idx;\
static uint16_t          shared_geom_cnt;\
static struct BlockGeom *shared_blk_geom;\
static uint32_t          shared_blk_geom_idx;\
\
static ONCE_ROUTINE(init_shared_rtcd) {\
    svt_aom_setup_common_rtcd_internal(shared_cpu_flags);\
    svt_aom_setup_rtcd_internal(shared_cpu_flags);\
    ONCE_ROUTINE_EPILOG;\
}\
DEFINE_ONCE(shared_rtcd_once);\
\
static ONCE_ROUTINE(init_shared_blk_geom) {\
    shared_blk_geom_idx = shared_geom_idx;\
    EB_MALLOC_ARRAY_NO_CHECK(shared_blk_geom, shared_geom_cnt);\
    if (shared_blk_geom)\
        svt_aom_build_blk_geom(shared_blk_geom_idx, shared_blk_geom);\
    ONCE_ROUTINE_EPILOG;\
}\
DEFINE_ONCE(shared_blk_geom_once);\
\
static EbErrorType svt_shared_setup(SequenceControlSet *scs) {\
    shared_cpu_flags = scs->static_config.use_cpu_flags;\
    svt_run_once(\&shared_rtcd_once, init_shared_rtcd);\
    svt_run_once(\&global_tables_once, init_global_tables);\
    shared_geom_idx = scs->svt_aom_geom_idx;\
    shared_geom_cnt = scs->max_block_cnt;\
    svt_run_once(\&shared_blk_geom_once, init_shared_blk_geom);\
    if (shared_blk_geom \&\& shared_blk_geom_idx == scs->svt_aom_geom_idx) {\
        scs->blk_geom_mds = shared_blk_geom;\
        return EB_ErrorNone;\
    }\
    EB_MALLOC_ARRAY(scs->blk_geom_mds, scs->max_block_cnt);\
    svt_aom_build_blk_geom(scs->svt_aom_geom_idx, scs->blk_geom_mds);\
    return EB_ErrorNone;\
}' Source/Lib/Globals/enc_handle.c
    sedx 's|handle->scs_instance->scs->blk_geom_mds != NULL) {|handle->scs_instance->scs->blk_geom_mds != NULL \&\& handle->scs_instance->scs->blk_geom_mds != shared_blk_geom) {|' Source/Lib/Globals/enc_handle.c
    sedx 's/^    if (p_handle == NULL || config_ptr == NULL) {$/    if (p_handle == NULL) {/' Source/Lib/Globals/enc_handle.c
    sedx 's|^        return_error = svt_av1_set_default_params(config_ptr);$|        return_error = config_ptr ? svt_av1_set_default_params(config_ptr) : EB_ErrorNone;|' Source/Lib/Globals/enc_handle.c

    # rtcd flags = march const: every SET_FUNCTIONS chain folds to
    # 1 tier it lands on & lto drops rest; same for direct avx512 calls
    sedx 's|^    flags \&= svt_aom_get_cpu_flags_to_use();$|    flags = XAV_SVT_CPU; /* xav: -march tier */|' Source/Lib/Codec/aom_dsp_rtcd.c Source/Lib/Codec/common_dsp_rtcd.c
    sedx '/^    svt_aom_use_avx512 = (flags \& EB_CPU_FLAGS_AVX512F) != 0;$/d' Source/Lib/Codec/aom_dsp_rtcd.c
    sedx 's|^RTCD_EXTERN bool svt_aom_use_avx512;$|&\
#define svt_aom_use_avx512 XAV_AVX512 /* xav: -march tier */|' Source/Lib/Codec/aom_dsp_rtcd.h
    use_isa_header Source/Lib/Codec/aom_dsp_rtcd.h Source/Lib/Codec/aom_dsp_rtcd.c Source/Lib/Codec/common_dsp_rtcd.c

    # fix SB-size
    sedx -e '/^    \/\/ when resize mode is used, use sb 64 because of a r2r when 128 is used$/,/^    if (scs->super_block_size == 128) {$/d' \
        -e '/^        scs->seq_header.sb_size      = BLOCK_128X128;$/,/^    } else {$/d' \
        -e '/^        scs->seq_header.sb_size      = BLOCK_64X64;$/,/^    }$/c\
    scs->super_block_size        = 64;\
    scs->seq_header.sb_size      = BLOCK_64X64;\
    scs->sb_size                 = 64;\
    scs->seq_header.sb_mi_size   = 16; // Size of the superblock in units of MI blocks\
    scs->seq_header.sb_size_log2 = 4;' Source/Lib/Globals/enc_handle.c
    grep -q '^    scs->super_block_size        = 64;$' Source/Lib/Globals/enc_handle.c &&
        ! grep -q 'BLOCK_128X128;$\|super_block_size = 128;$' Source/Lib/Globals/enc_handle.c ||
        die "SVT-AV1 superblock anchors moved"

    # init & teardown parks
    # 10-bit, 4:2:0 &  64x64 sb; no lock & no clearing must be true
    sedx '/^typedef struct EncDecSet {$/,/^} EncDecSet;$/s|^    uint16_t                        init_b64_total_count;$|&\
    struct EncDecSet*               xav_next;|' Source/Lib/Codec/pcs.h
    sedx 's|^EbErrorType svt_aom_recon_coef_creator(EbPtr\* object_dbl_ptr, EbPtr object_init_data_ptr);$|&\
void        svt_aom_recon_coef_park(EbPtr p);|' Source/Lib/Codec/pcs.h
    sedx '/^EbErrorType svt_aom_recon_coef_creator(EbPtr\* object_dbl_ptr, EbPtr object_init_data_ptr) {$/,/^}$/c\
static __thread EncDecSet* xav_recon_coef_parked;\
\
void svt_aom_recon_coef_park(EbPtr p) {\
    EncDecSet* obj        = p;\
    obj->xav_next         = xav_recon_coef_parked;\
    xav_recon_coef_parked = obj;\
}\
\
static __attribute__((noinline)) EbErrorType recon_coef_new(EbPtr* object_dbl_ptr, EbPtr object_init_data_ptr) {\
    EncDecSet* obj;\
    EB_NEW(obj, recon_coef_ctor, object_init_data_ptr);\
    *object_dbl_ptr = obj;\
    return EB_ErrorNone;\
}\
\
EbErrorType svt_aom_recon_coef_creator(EbPtr* object_dbl_ptr, EbPtr object_init_data_ptr) {\
    EncDecSet* obj = xav_recon_coef_parked;\
    if (!obj)\
        return recon_coef_new(object_dbl_ptr, object_init_data_ptr);\
    xav_recon_coef_parked = obj->xav_next;\
    *object_dbl_ptr       = obj;\
    return EB_ErrorNone;\
}' Source/Lib/Codec/pcs.c
    sedx '/^ *svt_aom_recon_coef_creator,$/,/^ *NULL,$/s|NULL,$|svt_aom_recon_coef_park,|' Source/Lib/Globals/enc_handle.c

    sedx 's|^    if (SVT_EFFECTIVE_BIT_DEPTH(scs->static_config.encoder_bit_depth) == EB_EIGHT_BIT) {$|    if (0) {|' Source/Lib/Globals/enc_handle.c
    sedx 's|^    if (validate_on_the_fly_settings(p_buffer, scs, enc_handle_ptr->scs_instance->config_mutex, &has_protected_event)) {$|    if (0) {|' Source/Lib/Globals/enc_handle.c
    sedx 's|^    EbErrorType return_error = svt_av1_verify_settings(scs);$|    EbErrorType return_error = EB_ErrorNone;|' Source/Lib/Globals/enc_handle.c
    sedx 's|^            if (svt_aom_copy_metadata_buffer(dst, src->metadata) != EB_ErrorNone) {$|            if (1) {|' Source/Lib/Globals/enc_handle.c
    [[ "$(grep -c '^    if (0) {$' Source/Lib/Globals/enc_handle.c)" == 3 ]] &&
        [[ "$(grep -c '^            if (1) {$' Source/Lib/Globals/enc_handle.c)" == 2 ]] &&
        ! grep -q 'svt_av1_verify_settings(scs)' Source/Lib/Globals/enc_handle.c ||
        die "SVT-AV1 input path anchors moved"
    # frame skip is rtc cbr only; xav never skips; no per-frame reserve, branch, drain or stores
    sedx '/^    bool has_protected_event = false;$/d; /^    const bool protected_input = (p_buffer->flags & EB_BUFFERFLAG_EOS) || p_buffer->pic_type == EB_AV1_KEY_PICTURE ||$/,/^        p_buffer->pic_type == EB_AV1_SWITCH_PICTURE || has_protected_event;$/d; /^    input_cmd_obj->skip_frame           = skip_frame;$/d; s|^    const bool    skip_frame    = svt_av1_rc_try_reserve_frame_skip(scs, protected_input);$|    const bool    skip_frame    = false;|' Source/Lib/Globals/enc_handle.c
    sedx 's|^    if (input_cmd_obj->skip_frame) {$|    if (0) {|; /^    const int64_t  frame_skip_drain_bits       = context_ptr->pending_frame_skip_drain_bits;$/,/^    context_ptr->pending_frame_skip_count      = 0;$/d; /^        pcs->frame_skip_drain_bits  = loop_index == 0 ? frame_skip_drain_bits : 0;$/,/^        pcs->frame_skip_count       = loop_index == 0 ? frame_skip_count : 0;$/d' Source/Lib/Codec/resource_coordination_process.c
    grep -q '^    const bool    skip_frame    = false;$' Source/Lib/Globals/enc_handle.c &&
        ! grep -q 'protected_input\|input_cmd_obj->skip_frame\|bool has_protected_event = false;' Source/Lib/Globals/enc_handle.c &&
        [[ "$(grep -c '^    if (0) {$' Source/Lib/Codec/resource_coordination_process.c)" == 1 ]] &&
        ! grep -q '= context_ptr->pending_frame_skip\|pcs->frame_skip_' Source/Lib/Codec/resource_coordination_process.c ||
        die "SVT-AV1 frame skip anchors moved"

    finish_lib SVT-AV1 SVT-AV1
}

build_svtav2() {
    enter SVT-AV2 || return 0
    svt_common "" svt_av2_config_macros.h

    sedx 's|^    size_t stack_size = 2 \* 1024 \* 1024;$|    size_t stack_size = 8 * 1024 * 1024;|' Source/Lib/Codec/svt_threads.c

    # rtcd, tables & block geometry once per process; geometry is one fixed table
    sedx '/^    svt_aom_setup_common_rtcd_internal(scs->static_config.use_cpu_flags);$/,/^    svt_aom_build_blk_geom(scs->blk_geom_mds);$/c\
    svt_run_once(\&shared_once, init_shared);\
    scs->blk_geom_mds = shared_blk_geom;' Source/Lib/Globals/enc_handle.c
    sedx '/^DEFINE_ONCE(global_tables_once);$/a\
\
static BlockGeom* shared_blk_geom;\
\
static ONCE_ROUTINE(init_shared) {\
    svt_aom_setup_common_rtcd_internal(SVT_CPU_FLAGS_ALL);\
    svt_aom_setup_rtcd_internal(SVT_CPU_FLAGS_ALL);\
    svt_run_once(\&global_tables_once, init_global_tables);\
    SVT_MALLOC_ARRAY_NO_CHECK(shared_blk_geom, BLOCK_SIZES_ALL);\
    svt_aom_build_blk_geom(shared_blk_geom);\
    ONCE_ROUTINE_EPILOG;\
}\
DEFINE_ONCE(shared_once);' Source/Lib/Globals/enc_handle.c
    sedx '/^    \/\/ Free per-instance block geometry table$/,/^    }$/d' Source/Lib/Globals/enc_handle.c
    sedx 's|^        return_error = svt_av2_set_default_params(config_ptr);$|        return_error = config_ptr ? svt_av2_set_default_params(config_ptr) : SVT_ErrorNone;|' Source/Lib/Globals/enc_handle.c
    # shared table assignment is the only blk_geom_mds left; nothing frees it
    [[ "$(grep -c blk_geom_mds Source/Lib/Globals/enc_handle.c)" == 1 ]] || die "SVT-AV2 enc_handle setup anchors moved"

    # rtcd flags = march const: every SET_FUNCTIONS chain folds to
    # 1 tier it lands on & lto drops rest; cpuid per chunk goes too
    sedx 's|^    flags \&= svt_aom_get_cpu_flags_to_use();$|    flags = XAV_SVT2_CPU; /* xav: -march tier */|' Source/Lib/Codec/aom_dsp_rtcd.c Source/Lib/Codec/common_dsp_rtcd.c
    sedx 's|^        const SvtCpuFlags cpu_flags        = svt_aom_get_cpu_flags();$|        const SvtCpuFlags cpu_flags        = XAV_SVT2_CPU; /* xav: -march tier */|' Source/Lib/Globals/enc_handle.c
    sedx 's|^        const SvtCpuFlags cpu_flags_to_use = svt_aom_get_cpu_flags_to_use();$|        const SvtCpuFlags cpu_flags_to_use = XAV_SVT2_CPU;|' Source/Lib/Globals/enc_handle.c
    use_isa_header Source/Lib/Codec/aom_dsp_rtcd.c Source/Lib/Codec/common_dsp_rtcd.c Source/Lib/Globals/enc_handle.c

    # init & teardown parks per thread; 10-bit 4:2:0 & 1 size per run
    # border follows sb (64/128/256 by preset); 1 list per sb
    sedx '/^typedef struct EncDecSet {$/,/^} EncDecSet;$/s|^    uint16_t                        init_b64_total_count;$|&\
    struct EncDecSet*               xav_next;\
    uint16_t                        xav_sb;|' Source/Lib/Codec/pcs.h
    sedx 's|^SvtErrorType svt_aom_recon_coef_creator(Ptr\* object_dbl_ptr, Ptr object_init_data_ptr);$|&\
void         svt_aom_recon_coef_park(Ptr p);|' Source/Lib/Codec/pcs.h
    sedx '/^SvtErrorType svt_aom_recon_coef_creator(Ptr\* object_dbl_ptr, Ptr object_init_data_ptr) {$/,/^}$/c\
static __thread EncDecSet* xav_recon_coef_parked[3];\
\
void svt_aom_recon_coef_park(Ptr p) {\
    EncDecSet* obj                     = p;\
    obj->xav_next                      = xav_recon_coef_parked[obj->xav_sb];\
    xav_recon_coef_parked[obj->xav_sb] = obj;\
}\
\
static __attribute__((noinline)) SvtErrorType recon_coef_new(Ptr* object_dbl_ptr, Ptr object_init_data_ptr, uint16_t sb) {\
    EncDecSet* obj;\
    SVT_NEW(obj, recon_coef_ctor, object_init_data_ptr);\
    obj->xav_sb     = sb;\
    *object_dbl_ptr = obj;\
    return SVT_ErrorNone;\
}\
\
SvtErrorType svt_aom_recon_coef_creator(Ptr* object_dbl_ptr, Ptr object_init_data_ptr) {\
    const uint16_t sb  = ((PictureControlSetInitData*)object_init_data_ptr)->sb_size >> 7;\
    EncDecSet*     obj = xav_recon_coef_parked[sb];\
    if (!obj)\
        return recon_coef_new(object_dbl_ptr, object_init_data_ptr, sb);\
    xav_recon_coef_parked[sb] = obj->xav_next;\
    *object_dbl_ptr           = obj;\
    return SVT_ErrorNone;\
}' Source/Lib/Codec/pcs.c
    sedx '/^ *svt_aom_recon_coef_creator,$/,/^ *NULL,$/s|NULL,$|svt_aom_recon_coef_park,|' Source/Lib/Globals/enc_handle.c

    sedx 's|^    if (scs->static_config.encoder_bit_depth == SVT_EIGHT_BIT) {$|    if (0) {|' Source/Lib/Globals/enc_handle.c
    sedx 's|^    if (validate_on_the_fly_settings(p_buffer, scs, enc_handle_ptr->scs_instance->config_mutex)) {$|    if (0) {|' Source/Lib/Globals/enc_handle.c
    sedx 's|^    SvtErrorType return_error = svt_av2_verify_settings(scs);$|    SvtErrorType return_error = SVT_ErrorNone;|' Source/Lib/Globals/enc_handle.c
    sedx 's|^            if (svt_aom_copy_metadata_buffer(dst, src->metadata) != SVT_ErrorNone) {$|            if (1) {|' Source/Lib/Globals/enc_handle.c
    [[ "$(grep -c '^    if (0) {$' Source/Lib/Globals/enc_handle.c)" == 3 ]] &&
        [[ "$(grep -c '^            if (1) {$' Source/Lib/Globals/enc_handle.c)" == 2 ]] &&
        ! grep -q 'svt_av2_verify_settings(scs)' Source/Lib/Globals/enc_handle.c ||
        die "SVT-AV2 input path anchors moved"
    # lp 1: send runs the kernels to the end; get only pops (no 2nd, empty run per frame)
    sedx '/^    if (enc_handle->single_thread && !svt_fifo_has_items_st(enc_handle->output_stream_buffer_consumer_fifo_ptr)) {$/,/^    }$/d' Source/Lib/Globals/enc_handle.c

    finish_lib SVT-AV2 SVT-AV2
}

pgo_tag() {
    if [[ "${pgo}" == off || -n "${1-}" ]] && ! trained "${1:-.}"; then
        echo off
        return
    fi
    local v="${pgo_frames} frames, ${pgo_res}, ${pgo_clips[*]:-sintel clip}" a="${pgo_audio[*]:-sintel audio}"
    case "${1-}" in
        "") echo "cs-pgo ${cs_pgo}, ${v}, ${a}" ;;
        opus) echo "cs-pgo ${cs_pgo}, ${a}" ;;
        FFmpeg) echo "cs-pgo ${cs_pgo}, sintel avc & hevc" ;;
        *) echo "cs-pgo ${cs_pgo}, ${v}, -p ${pgo_params[${ENC_OF[${PROBE_OF[${1}]:-${1}}]}]}" ;;
    esac
}

tag_file() {
    local a="${ARTIFACT[${1}]}"
    echo "${BUILD_DIR}/${1}/${a%"${a##*/}"}pgo.txt"
}

stamp() {
    local f
    f="$(tag_file "${1}")"
    mkdir -p "${f%/*}"
    echo "${2}" > "${f}"
}

reap() {
    local pid
    while wait -n -p pid; do :; done
    [[ ! -v pid ]]
}

pgo_bd() {
    local u=https://github.com/emrakyz/xav-test-files/releases/download/sintelv1 p="${BUILD_DIR}/pgo"
    loginf b "Downloading PGO training Blu-ray"
    log_to bd
    curl -fL --output-dir "${p}" --remote-name-all "${u}/a.mp4" "${u}/a.mkv"
    [[ "$(sha256sum < "${p}/a.mp4")" == "82172ed14d0177bd9b7ee9faad5f7f988abbafa700d1a51bd54451450cfc9e96  -" &&
        "$(sha256sum < "${p}/a.mkv")" == "ff39b9be1083731ad5e633defe36b308a489d8679767bd0b1005ddf568fcf816  -" ]] ||
        die "PGO Blu-ray download corrupt"
    rm -f "${logfile}"
}

pgo_enc() {
    local i
    mkdir -p "${p}/${e}-${stage}"
    for ((i = 1; i <= ${#}; i++)); do
        "${XAV_BIN}" -e "${e}" -p "${par}" "${tqa[@]}" -s "${p}/scd.txt" "${!i}" "${p}/${e}-${stage}/${i}.mkv"
    done
}

# 1 profile/pass for all runs; libs cut own functions
pgo_run() {
    local stage="${1}" t e i m k c par p="${BUILD_DIR}/pgo" au=("${pgo_audio[@]}") tqa=()
    local free used=0 need per fix pid
    local -A job=()
    local -x LLVM_PROFILE_FILE="${p}/${stage}-%p.profraw"
    shift
    ((${#au[@]})) || au=("${p}/a.mp4")
    free="$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)"
    free=$((free * 1024 - (1 << 30)))
    for t in "${pgo_runs[@]}"; do
        case "${t}" in
            FFmpeg)
                for i in a.mp4 a.mkv; do
                    "${XAV_BIN}" --sc-only -s "${p}/FFmpeg-${stage}-${i}_scd.txt" "${p}/${i}" "${p}/FFmpeg-${stage}.mkv"
                done
                ;;
            opus)
                for ((i = 0; i < ${#au[@]}; i++)); do
                    for m in auto norm; do
                        "${XAV_BIN}" -a "${m} all" "${au[i]}" "${p}/opus-${stage}-${i}-${m}.mkv"
                    done
                done
                ;;
            *)
                e="${ENC_OF[${t}]}" par="${pgo_params[${e}]}" k="${PGO_CRF[${e}]% *}" c="${PGO_CRF[${e}]#* }"
                [[ " ${par} " =~ ^(.*)\ ${k}\ ([^ ]+)(\ .*)$ ]] &&
                    par="${BASH_REMATCH[1]}${BASH_REMATCH[3]}" c="${BASH_REMATCH[2]}"
                if tq; then
                    tqa=(-t 78-82 -f "${c}-${c}")
                else
                    par+=" ${k} ${c}"
                fi
                # side by side while free memory lasts
                read -r per fix <<< "${PGO_MEM[${t}]}"
                need=$(((per * pgo_frames + fix) * 3 * ${pgo_res%x*} * ${pgo_res#*x} / 10))
                while ((${#job[@]} && used + need > free)); do
                    wait -n -p pid || exit 1
                    used=$((used - job[${pid}]))
                    unset "job[${pid}]"
                done
                pgo_enc "${@}" &
                job[${!}]="${need}" used=$((used + need))
                ;;
        esac
    done > /dev/null
    reap || exit 1
}

# <tree> <out> <profiles>; own functions only, named by instrumented lib counters (static -;<>/"' & colons as _)
cut_prof() {
    local f="${2}" n="${BUILD_DIR}/pgo/${1}.names"
    "${NM}" --format=just-symbols "${BUILD_DIR}/${1}/pgo/${ARTIFACT[${1}]##*/}" | sed -n 's/^__profc_//p' >> "${n}"
    llvm-profdata merge --text "${@:3}" -o "${f}.txt"
    awk -v n="${n}" 'BEGIN { while ((getline x < n) > 0) k[x]; RS = "" }
        NR == 1 { while (match($0, /^[#:][^\n]*\n/)) { printf "%s", substr($0, 1, RLENGTH); $0 = substr($0, RLENGTH + 1) } }
        { t = $0; sub(/\n.*/, "", t); if (index(t, ";")) gsub(/[-:;<>\/"\047]/, "_", t); if (t in k) printf "%s\n\n", $0 }' \
        "${f}.txt" > "${f}.cut"
    llvm-profdata merge "${f}.cut" -o "${f}"
}

pgo_use() {
    local t="${BUILD_DIR}/${1}" a="${ARTIFACT[${1}]}" prof="${BUILD_DIR}/pgo/${1}.profdata" cs=()
    [[ "${cs_pgo}" == on ]] &&
        cs=(-cspgo-kind=cspgo-instr-gen-pipeline -cs-profilegen-file=default_%m.profraw "${VP_NODES}")
    own "${1}" "-fprofile-use=${prof}" "${t}/pgo/${a##*/}" -pgo-kind=pgo-instr-use-pipeline -profile-file="${prof}" \
        "${cs[@]}"
}

# lib last, cleanup_existing done mark
pgo_final() {
    local t="${BUILD_DIR}/${1}" a="${ARTIFACT[${1}]}" prof="${BUILD_DIR}/pgo/${1}.cs.profdata"
    stamp "${1}" "$(pgo_tag "${1}")"
    if [[ "${cs_pgo}" == on ]]; then
        lto_lib "${1}" "${t}/pgo/bc.a" "${t}/${a}" -pgo-kind=pgo-instr-use-pipeline -profile-file="${prof}" \
            -cspgo-kind=cspgo-instr-use-pipeline
    else
        mv "${t}/pgo/${a##*/}" "${t}/${a}"
    fi
    rm -rf "${t}/pgo"
}

pgo_train() {
    ((${#pgo_trees[@]})) || return 0
    local p="${BUILD_DIR}/pgo" clips=("${pgo_clips[@]}") light="${base_features}" t
    ((${#clips[@]})) || clips=("${p}/a.mp4")
    printf '0\n%s\n' "${pgo_frames}" > "${p}/scd.txt"
    # training builds, running encoders only; libs hold every counter
    for t in "${pgo_runs[@]}"; do
        [[ "${t}" == SVT-AV1 || ! -v ENC_OF[${t}] ]] || light+=" --features ${ENC_OF[${t}]//-/}"
    done
    tq && light+=" --features vship"
    loginf b "Running PGO training"
    logfile="/tmp/build_pgo_$$.log"
    {
        export XAV_PGO_FRAMES="${pgo_frames}" XAV_PGO_RES="${pgo_res}"
        XAV_PGO=gen cargo build --release "${cargo_tgt[@]}" ${light}
        pgo_run ir "${clips[@]}"
        llvm-profdata merge --sparse=true "${p}"/ir-*.profraw -o "${p}/ir.profdata"
        for t in "${pgo_trees[@]}"; do
            cut_prof "${t}" "${p}/${t}.profdata" "${p}/ir.profdata"
            pgo_use "${t}" &
        done
        reap || exit 1

        [[ "${cs_pgo}" == on ]] && {
            XAV_PGO=cs cargo build --release "${cargo_tgt[@]}" ${light}
            pgo_run cs "${clips[@]}"
            llvm-profdata merge --sparse=true "${p}"/cs-*.profraw -o "${p}/cs.profdata"
            for t in "${pgo_trees[@]}"; do
                cut_prof "${t}" "${p}/${t}.cs.profdata" "${p}/${t}.profdata" "${p}/cs.profdata"
            done
        }
        for t in "${pgo_trees[@]}"; do pgo_final "${t}" & done
        reap || exit 1
    } > "${logfile}" 2>&1
    rm -rf "${p}"
    finish "PGO training complete"
}

build_avm() {
    enter avm "AVM (AV2 + TFLite)" || return 0

    sedx '/^static void ensure_tflite_init(void \*\*context, MODEL_TYPE model_type) {$/i\
static thread_local PartSplitContext *tls_part_split;' av2/encoder/part_split_prune_tflite.cc
    sedx 's|^  if (\*context == nullptr) \*context = new PartSplitContext();$|  if (*context == nullptr) {\n    if (tls_part_split == nullptr) tls_part_split = new PartSplitContext();\n    *context = tls_part_split;\n  }|' av2/encoder/part_split_prune_tflite.cc
    sedx '/^extern "C" void av2_part_prune_tflite_close(void \*\*context) {$/,/^}$/c\
extern "C" void av2_part_prune_tflite_close(void **context) { *context = nullptr; }' av2/encoder/part_split_prune_tflite.cc
    sedx '/^static void ensure_tflite_init(void \*\*context, int model_index) {$/i\
static thread_local DipContext *tls_dip;' av2/encoder/intra_dip_mode_prune_tflite.cc
    sedx 's|^    \*context = new DipContext();$|    if (tls_dip == nullptr) tls_dip = new DipContext();\n    *context = tls_dip;|' av2/encoder/intra_dip_mode_prune_tflite.cc
    sedx '/^extern "C" void intra_dip_mode_prune_close(void \*\*context) {$/,/^}$/c\
extern "C" void intra_dip_mode_prune_close(void **context) { *context = nullptr; }' av2/encoder/intra_dip_mode_prune_tflite.cc

    # avm uses MAX_RATIONAL_FACTOR w/ lanczos off too; its header comes only w/ lanczos on
    sedx '0,/^#if CONFIG_LANCZOS_RESAMPLE$/s//#include "common\/lanczos_resample.h"\n&/' av2/encoder/scale.c
    # avm turns fma contraction off for arm64 & x86 determinism
    sedx '/ffp-contract=off/d' cmake/avm_configure.cmake

    sedx 's|^    \*kf_group_err +=$|    if (kf_group_err != NULL) *kf_group_err +=|' av2/encoder/pass2_strategy.c

    sedx '\|generic/avm_scale.c"$|d;\|generic/gen_scalers.c"$|d' avm_scale/avm_scale.cmake

    sedx 's/^#if ARCH_X86 || ARCH_X86_64$/#if 0/' avm/src/avm_encoder.c
    split_x86inc third_party/x86inc/x86inc.asm avm_dsp av2 avm_ports avm_util
    sedx 's/if (!ctx || (img \&\& !duration))/if (0)/' avm/src/avm_encoder.c
    sedx 's/if (!ctx->iface || !ctx->priv)/if (0)/g' avm/src/avm_encoder.c
    sedx 's/if (!(ctx->iface->caps \& AVM_CODEC_CAP_ENCODER))/if (0)/g' avm/src/avm_encoder.c
    sedx 's/if (!iter)/if (0)/' avm/src/avm_encoder.c
    sedx 's|^                                    const avm_image_t \*img) {$|                                    const avm_image_t *img) { return AVM_CODEC_OK;|' av2/av2_cx_iface.c
    sedx 's|^                                       const struct av2_extracfg \*extra_cfg) {$|                                       const struct av2_extracfg *extra_cfg) { return AVM_CODEC_OK;|' av2/av2_cx_iface.c
    sedx '/^static avm_codec_err_t encoder_encode(/,/^    if (res == AVM_CODEC_OK) {$/s|^    if (res == AVM_CODEC_OK) {$|    if (ctx->cx_data == NULL) {|' av2/av2_cx_iface.c

    # tflite bounds are infinite, fast math makes checks random
    cm -B build \
        -DCMAKE_C_FLAGS="${CFLAGS} -fno-finite-math-only" \
        -DCMAKE_CXX_FLAGS="${CXXFLAGS} -fno-finite-math-only" \
        -DBUILD_SHARED_LIBS=OFF \
        -DENABLE_APPS=0 \
        -DENABLE_EXAMPLES=0 \
        -DENABLE_TOOLS=0 \
        -DENABLE_TESTS=0 \
        -DENABLE_DOCS=0 \
        -DENABLE_NASM=1 \
        -DCONFIG_AV2_ENCODER=1 \
        -DCONFIG_AV2_DECODER=0 \
        -DCONFIG_WEBM_IO=0 \
        -DCONFIG_RUNTIME_CPU_DETECT=0 \
        -DCONFIG_MULTITHREAD=0 \
        -DCONFIG_LIBYUV=0 \
        -DCONFIG_LANCZOS_RESAMPLE=0 \
        -DCONFIG_SPATIAL_RESAMPLING=0 \
        -DCONFIG_12BIT_PROFILE=0 \
        -DCONFIG_DENOISE=0 \
        -DENABLE_AVX512="$(target_avx512 && echo 1 || echo 0)" \
        -DCONFIG_TENSORFLOW_LITE=1

    # tflite deps unpacked by conf above
    # isa tests read -march const; lto keeps 1 kernel tier
    local xnn
    for xnn in build/XNNPACK/src/configs/*.c; do
        grep -q 'hardware_config->use_x86_' "${xnn}" || continue
        sedx -E 's/hardware_config->use_x86_([a-z0-9_]+)/XAV_XNN_\U\1/g' "${xnn}"
        use_isa_header "${xnn}"
    done
    # ruy compile only one x86 march path
    sedx 's@^constexpr Path kDefaultArchPaths = Path::kAvx | Path::kAvx2Fma | Path::kAvx512;$@constexpr Path kDefaultArchPaths = XAV_AVX512 ? Path::kAvx512 : Path::kAvx2Fma; /* xav: -march tier */@' build/ruy/ruy/path.h
    grep -q 'xav: -march tier' build/ruy/ruy/path.h && ! grep -rq 'hardware_config->use_x86_' build/XNNPACK/src/configs ||
        die "AVM tflite (xnnpack/ruy) anchors moved"
    use_isa_header build/ruy/ruy/path.h

    ninja -C build avm

    {
        echo "create build/libavm_full.a"
        echo "addlib build/libavm.a"
        find build -name "*.a" ! -name "libavm.a" ! -name "libavm_full.a" -printf "addlib %p\n"
        echo save
        echo end
    } | "${AR}" -M

    finish "AVM built successfully"
}

build_vvenc() {
    enter vvenc "VVenC" || return 0

    sedx 's/set( CMAKE_POSITION_INDEPENDENT_CODE TRUE )/set( CMAKE_POSITION_INDEPENDENT_CODE FALSE )/' CMakeLists.txt
    sedx 's/set( CMAKE_CXX_STANDARD 14 )/set( CMAKE_CXX_STANDARD 20 )/' CMakeLists.txt

    sedx '/setSIMDExtension( nullptr );/d' source/Lib/vvenc/vvencimpl.cpp
    sedx '/m_cEncoderInfo = createEncoderInfoStr();/d' source/Lib/vvenc/vvencimpl.cpp
    sedx '/m_cVVEncCfgExt = \*config;/d' source/Lib/vvenc/vvencimpl.cpp
    sedx '/vvenc_config           m_cVVEncCfgExt;/d' source/Lib/vvenc/vvencimpl.h
    sedx 's/if ( vvenc_init_config_parameter(&m_cVVEncCfg) )/if ( !m_cVVEncCfg.m_configDone \&\& vvenc_init_config_parameter(\&m_cVVEncCfg) )/' source/Lib/vvenc/vvencimpl.cpp
    sedx '/malloc_trim(0);/d' source/Lib/vvenc/vvencimpl.cpp
    sedx 's/! xConvertVerifyYUVBuffer( pcYUVBuffer )/false/' source/Lib/vvenc/vvencimpl.cpp
    sedx '/^int VVEncImpl::encode(/,/^  int iRet= VVENC_OK;$/s|^  if(|  if( false \&\& |' source/Lib/vvenc/vvencimpl.cpp
    sedx '/^    if( m_eState == INTERNAL_STATE_FLUSHING ) { m_cErrorString = "encoder already received flush indication/,/^    if ( false )$/s|^    if(|    if( false \&\& |' source/Lib/vvenc/vvencimpl.cpp
    sedx '/memset( accessUnit->infoString, 0, sizeof( accessUnit->infoString ) );/d' source/Lib/vvenc/vvenc.cpp
    sedx -e '/^  accessUnit->cts             = 0;$/d' -e '/^  accessUnit->dts             = 0;$/d' \
        -e '/^  accessUnit->ctsValid        = false;$/d' -e '/^  accessUnit->dtsValid        = false;$/d' \
        -e '/^  accessUnit->sliceType       = VVENC_NUMBER_OF_SLICE_TYPES;$/d' \
        -e '/^  accessUnit->refPic          = false;$/d' -e '/^  accessUnit->temporalLayer   = 0;$/d' \
        -e '/^  accessUnit->poc             = 0;$/d' -e '/^  accessUnit->status          = 0;$/d' \
        -e '/accessUnit->infoString\[0\]/d' source/Lib/vvenc/vvenc.cpp
    sedx '/^VVENC_DECL void vvenc_accessUnit_reset/,/^}/s|^  if( nullptr == accessUnit )$|  if( false )|' source/Lib/vvenc/vvenc.cpp
    sedx 's|^  if ( ! bflag )$|  if ( true )|' source/Lib/vvenc/vvencCfg.cpp
    sedx 's/m_nalUnitData\.str()\.c_str()/m_nalUnitData.view().data()/g' source/Lib/vvenc/vvencimpl.cpp
    sedx 's/m_nalUnitData\.str()\.size()/m_nalUnitData.view().size()/g' source/Lib/vvenc/vvencimpl.cpp source/Lib/EncoderLib/EncGOP.cpp
    sedx '/xPrintPictureInfo ( pic, au, digestStr, m_pcEncCfg->m_printFrameMSE, isEncodeLtRef );/d' source/Lib/EncoderLib/EncGOP.cpp
    sedx '/xCalcDistortion( pic, \*slice->sps );/d' source/Lib/EncoderLib/EncPicture.cpp
    sedx 's|^#define CHECK(c,x)          if(c){ THROW(x); }$|#define CHECK(c,x)|' source/Lib/CommonLib/TypeDef.h
    # EncSlice calls xDeblockArea<>, implicitly instantiated in LoopFilter.cpp only; pgo inlining there drops symbol
    cat >> source/Lib/CommonLib/LoopFilter.cpp << 'EOF'
template void vvenc::LoopFilter::xDeblockArea<vvenc::EDGE_VER>(const vvenc::CodingStructure&, const vvenc::UnitArea&,
    const vvenc::ChannelType, vvenc::PelUnitBuf&) const;
template void vvenc::LoopFilter::xDeblockArea<vvenc::EDGE_HOR>(const vvenc::CodingStructure&, const vvenc::UnitArea&,
    const vvenc::ChannelType, vvenc::PelUnitBuf&) const;
EOF

    # init x86 switches read march const; lto keeps 1 tier
    sedx '/^X86_VEXT read_x86_extension_flags( X86_VEXT request )$/{n;s|^{$|{\
  return XAV_VVENC_VEXT; /* xav: -march tier */|}' source/Lib/CommonLib/x86/CommonDefX86.cpp
    use_isa_header source/Lib/CommonLib/x86/CommonDefX86.cpp

    finish_lib vvenc VVenC
}

build_x265() {
    enter x265_git x265 || return 0
    cd source

    # 1 memcpy per param clone; no cpu_detect, default fill, field walk
    sedx '/^    if(param) PARAM_NS::x265_param_default(param);$/,/^    x265_copy_params(zoneParam, p);$/c\
    if (!param || !latestParam || !zoneParam)\
        goto fail;\
    memcpy(param, p, sizeof(x265_param));\
    memcpy(latestParam, p, sizeof(x265_param));\
    memcpy(zoneParam, p, sizeof(x265_param));' encoder/api.cpp
    sedx '/x265_log(param, X265_LOG_INFO, "HEVC encoder version/d' encoder/api.cpp
    sedx '/x265_log(param, X265_LOG_INFO, "build info/d' encoder/api.cpp
    sedx '/^    x265_print_params(param);$/d' encoder/api.cpp
    sedx '/^    x265_setup_primitives(param);$/d' encoder/api.cpp

    # asm tables become process wide
    sedx '/^    x265_report_simd(param);$/d' common/primitives.cpp
    cat >> common/primitives.cpp <<- 'X265SETUP'

	extern "C" void xav_x265_setup(x265_param *param) { X265_NS::x265_setup_primitives(param); }
	X265SETUP

    # these land in xav's sink; no buffer built
    sedx 's|^void general_log(const x265_param\* param, const char\* caller, int level, const char\* fmt, ...)$|extern "C" void xav_x265_log(const char *msg, int len);\nvoid general_log(const x265_param* param, const char* caller, int level, const char* fmt, ...)|' common/common.cpp
    sedx 's|^    if (param \&\& level > param->logLevel)$|    if (level > X265_LOG_WARNING)|' common/common.cpp
    sedx 's|^    vsnprintf(buffer + p, bufferSize - p, fmt, arg);$|    p += vsnprintf(buffer + p, bufferSize - p, fmt, arg);\n    if (p >= bufferSize) p = bufferSize - 1;|' common/common.cpp
    sedx 's|^    fputs(buffer, stderr);$|    xav_x265_log(buffer, p);|' common/common.cpp
    sedx 's|^        fputs(buffer, stderr);$|        xav_x265_log(buffer, p);|' common/common.cpp

    # scalar per-pix luma/chroma histog per frame; remove
    sedx 's@^    if (param.csvLogLevel >= 2 || param.maxCLL || param.maxFALL)$@    if (0)@' common/picyuv.cpp
    sedx 's@^    if (param.csvLogLevel >= 2)$@    if (0)@' common/picyuv.cpp

    # remove per frame free, re-malloc
    sedx '/^void NALList::takeContents(NALList& other)$/,/^}$/c\
void NALList::takeContents(NALList\& other)\
{\
    /* xav swap: both lists keep a buffer, neither hits the allocator */\
    uint8_t* buf = m_buffer;\
    uint32_t alloc = m_allocSize;\
\
    m_buffer = other.m_buffer;\
    m_allocSize = other.m_allocSize;\
    m_occupancy = other.m_occupancy;\
\
    m_numNal = other.m_numNal;\
    memcpy(m_nal, other.m_nal, sizeof(x265_nal) * m_numNal);\
\
    other.m_numNal = 0;\
    other.m_occupancy = 0;\
    other.m_buffer = buf;\
    other.m_allocSize = alloc;\
}' encoder/nal.cpp

    sedx 's|^%if FORMAT_ELF$|%if 0 ; xav: non-PIC build has no GOT; the lea is a plain abs32|' common/x86/pixel-util8.asm

    # frame enc; runs on caller; worker is one thread; encode order fixed
    sedx '/^class FrameEncoder : public WaveFront, public Thread$/,/^public:$/s|^public:$|public:\n\n    /* xav: nothing here is threaded; threadMain is only this encoder'"'"'s setup now */\n    void setupInPlace() { threadMain(); }\n|' encoder/frameencoder.h
    sedx 's|^    m_enable.trigger();$|    /* xav: compress in place. the bCTUInfo and AVC_INFO waits that guarded this\n     * in threadMain only ever complete from another thread, and there is none */\n    for (int layer = 0; layer < m_param->numLayers; layer++)\n        compressFrame(layer);|' encoder/frameencoder.cpp
    sedx '/^    m_done.trigger();     \/\* signal that thread is initialized \*\/$/,/^}$/c\
}' encoder/frameencoder.cpp
    sedx '/^        \/\* block here until worker thread completes \*\/$/d' encoder/frameencoder.cpp
    sedx '/^        m_done.wait();$/d' encoder/frameencoder.cpp
    sedx '/^        m_frameEncoder\[i\]->start();$/,/^        m_frameEncoder\[i\]->m_done.wait(); \/\* wait for thread to initialize \*\/$/c\
        m_frameEncoder[i]->setupInPlace();' encoder/encoder.cpp
    sedx '/^            m_frameEncoder\[i\]->m_enable.trigger();$/d' encoder/encoder.cpp

    # with no pool, numaPools strlen+strcmp per encoder goes
    sedx 's|^    bool allowPools = !strlen(p->numaPools) \|\| strcmp(p->numaPools, "none");$|    bool allowPools = false; /* xav: this build has no worker pool to allocate */|' encoder/encoder.cpp
    sedx 's|^    if (m_param->lookaheadThreads > 0)$|    if (0) /* xav: the lookahead runs on the caller, like everything else */|' encoder/encoder.cpp

    # match lookahead with xav cap
    sedx 's|^#define X265_LOOKAHEAD_MAX 250$|#define X265_LOOKAHEAD_MAX 300|' x265.h

    sedx 's@^    pps->numRefIdxDefault\[0\] = 1 + !!m_param->bEnableSCC;;$@    /* xav: the qp a frame of base complexity gets, which is the anchor the\n     * rate factor is built on in RateControl::init and getQScale */\n    double anchor = m_param->rc.rfConstant;\n    if (m_param->rc.cuTree \&\& !m_param->rc.hevcAq)\n        anchor += (1.0 - m_param->rc.qCompress) * (13.5 + 6.0 * X265_LOG2(BASE_FRAME_DURATION /\n                  CLIP_DURATION((double)m_param->fpsDenom / m_param->fpsNum)));\n    m_iPPSQpMinus26 = x265_clip3(-(26 + QP_BD_OFFSET), 25, (int)(anchor + 0.5) - 26);\n\n    pps->numRefIdxDefault[0] = X265_MIN(m_param->maxNumReferences, MAX_NUM_REF - 1);@' encoder/encoder.cpp
    sedx 's@^    pps->numRefIdxDefault\[1\] = 1;$@    pps->numRefIdxDefault[1] = 1 + !!m_param->bBPyramid;@' encoder/encoder.cpp

    # primitive setup & cpuid read march
    # asm tiers nothing selects removed at link
    sedx '0,/^void setupAssemblyPrimitives(EncoderPrimitives &p, int cpuMask) \/\/ Main10$/{//{n;s|^{$|{\
    cpuMask = XAV_X265_CPU; /* xav: -march tier */|}}' common/x86/asm-primitives.cpp
    sedx '/^void setupIntrinsicPrimitives(EncoderPrimitives &p, int cpuMask)$/{n;s|^{$|{\
    cpuMask = XAV_X265_CPU; /* xav: -march tier */|}' common/vec/vec-primitives.cpp
    sedx '0,/^uint32_t cpu_detect(bool benableavx512 )$/{//{n;s|^{$|{\
    return XAV_X265_CPU; /* xav: -march tier */|}}' common/cpu.cpp
    use_isa_header common/x86/asm-primitives.cpp common/vec/vec-primitives.cpp common/cpu.cpp
    # setupAssemblyPrimitives is 3.3k stores in 1 table & cpuMask const
    # most overwritten by higher tiers; lto DSE gives up after 150
    # 1 setup TU compiled out lto DSE unbounded (runs once)
    cat >> common/CMakeLists.txt <<- 'X265DSE'

	# xav: dse
	set_source_files_properties(x86/asm-primitives.cpp PROPERTIES COMPILE_OPTIONS
	    "-fno-lto;-fno-whole-program-vtables;-mllvm;-dse-memoryssa-scanlimit=100000;-mllvm;-dse-memoryssa-walklimit=100000;-mllvm;-dse-memoryssa-defs-per-block-limit=100000;-mllvm;-dse-memoryssa-path-check-limit=100000")
	X265DSE
    split_x86inc common/x86/x86inc.asm common/x86

    finish_lib x265_git x265
}

build_x264() {
    enter x264 || return 0

    # match lookahead with xav cap
    sedx 's|^#define X264_LOOKAHEAD_MAX 250$|#define X264_LOOKAHEAD_MAX 300|' common/base.h

    # these land in xav's sink; stderr holds progs frame
    sedx '/^    fprintf( stderr, "x264 \[%s\]: ", psz_prefix );$/,/^    x264_vfprintf( stderr, psz_fmt, arg );$/c\
    extern void xav_x264_log( const char *msg, int len );\
    char buf[4096];\
    int n = snprintf( buf, sizeof(buf), "x264 [%s]: ", psz_prefix );\
    n += vsnprintf( buf + n, sizeof(buf) - n, psz_fmt, arg );\
    if( n >= (int)sizeof(buf) ) n = (int)sizeof(buf) - 1;\
    xav_x264_log( buf, n );' common/base.c

    # cpu flags march const (detect, validate & all *_init)
    # asm tiers nothing selects removed
    sedx 's|^        uint32_t cpuflags = x264_cpu_detect();$|        uint32_t cpuflags = XAV_X264_CPU; /* xav: -march tier */|' encoder/encoder.c
    sedx '0,/^uint32_t x264_cpu_detect( void )$/{//{n;s|^{$|{\
    return XAV_X264_CPU; /* xav: -march tier */|}}' common/cpu.c
    use_isa_header encoder/encoder.c common/cpu.c
    split_x86inc common/x86/x86inc.asm common/x86

    # we only want highest simd target has
    sedx '/^#if (ARCH_X86 || ARCH_X86_64) \&\& HIGH_BIT_DEPTH$/,/^#endif$/c\
    /* xav: keep avx512; upstream drops it here for hbd */' encoder/encoder.c

    # process wide cpu-dispatch; build tables once
    sedx '/^\/\/#define DEBUG_MB_TYPE$/i\
typedef struct\
{\
    x264_predict_t            predict_16x16[4+3];\
    x264_predict8x8_t         predict_8x8[9+3];\
    x264_predict_t            predict_4x4[9+3];\
    x264_predict_t            predict_8x8c[4+3];\
    x264_predict_t            predict_8x16c[4+3];\
    x264_predict_8x8_filter_t predict_8x8_filter;\
    x264_pixel_function_t     pixf;\
    x264_mc_functions_t       mc;\
    x264_dct_function_t       dctf;\
    x264_zigzag_function_t    zigzagf_progressive;\
    x264_quant_function_t     quantf[2];\
    x264_deblock_function_t   loopf;\
    x264_bitstream_function_t bsf;\
} xav_x264_fns;\
\
static xav_x264_fns xav_fns;\
\
typedef char xav_x264_run_check[\
    offsetof(x264_t, predict_8x8) == offsetof(x264_t, predict_16x16) + sizeof(xav_fns.predict_16x16)\
 \&\& offsetof(x264_t, predict_4x4) == offsetof(x264_t, predict_8x8) + sizeof(xav_fns.predict_8x8)\
 \&\& offsetof(x264_t, predict_8x16c) == offsetof(x264_t, predict_8x8c) + sizeof(xav_fns.predict_8x8c)\
 \&\& offsetof(x264_t, predict_8x8_filter) == offsetof(x264_t, predict_8x16c) + sizeof(xav_fns.predict_8x16c)\
 \&\& offsetof(x264_t, pixf) == offsetof(x264_t, predict_8x8_filter) + sizeof(xav_fns.predict_8x8_filter)\
 \&\& offsetof(x264_t, mc) == offsetof(x264_t, pixf) + sizeof(xav_fns.pixf)\
 \&\& offsetof(x264_t, dctf) == offsetof(x264_t, mc) + sizeof(xav_fns.mc)\
 \&\& offsetof(x264_t, bsf) == offsetof(x264_t, loopf) + sizeof(xav_fns.loopf)\
 \&\& offsetof(xav_x264_fns, predict_8x8) == offsetof(xav_x264_fns, predict_16x16) + sizeof(xav_fns.predict_16x16)\
 \&\& offsetof(xav_x264_fns, predict_4x4) == offsetof(xav_x264_fns, predict_8x8) + sizeof(xav_fns.predict_8x8)\
 \&\& offsetof(xav_x264_fns, predict_8x16c) == offsetof(xav_x264_fns, predict_8x8c) + sizeof(xav_fns.predict_8x8c)\
 \&\& offsetof(xav_x264_fns, predict_8x8_filter) == offsetof(xav_x264_fns, predict_8x16c) + sizeof(xav_fns.predict_8x16c)\
 \&\& offsetof(xav_x264_fns, pixf) == offsetof(xav_x264_fns, predict_8x8_filter) + sizeof(xav_fns.predict_8x8_filter)\
 \&\& offsetof(xav_x264_fns, mc) == offsetof(xav_x264_fns, pixf) + sizeof(xav_fns.pixf)\
 \&\& offsetof(xav_x264_fns, dctf) == offsetof(xav_x264_fns, mc) + sizeof(xav_fns.mc)\
 \&\& offsetof(xav_x264_fns, bsf) == offsetof(xav_x264_fns, loopf) + sizeof(xav_fns.loopf)\
 ? 1 : -1];\
\
void xav_x264_setup( x264_param_t *param )\
{\
    uint32_t cpu = XAV_X264_CPU;\
    x264_predict_16x16_init( cpu, xav_fns.predict_16x16 );\
    x264_predict_8x8c_init( cpu, xav_fns.predict_8x8c );\
    x264_predict_8x16c_init( cpu, xav_fns.predict_8x16c );\
    x264_predict_8x8_init( cpu, xav_fns.predict_8x8, \&xav_fns.predict_8x8_filter );\
    x264_predict_4x4_init( cpu, xav_fns.predict_4x4 );\
    x264_pixel_init( cpu, \&xav_fns.pixf );\
    x264_dct_init( cpu, \&xav_fns.dctf );\
    x264_zigzag_function_t zigzag_il;\
    x264_zigzag_init( cpu, \&xav_fns.zigzagf_progressive, \&zigzag_il );\
    x264_mc_init( cpu, \&xav_fns.mc, param->b_cpu_independent );\
    x264_t *q = calloc( 1, sizeof(x264_t) );\
    q->param = *param;\
    q->param.i_cqm_preset = X264_CQM_FLAT;\
    x264_quant_init( q, cpu, \&xav_fns.quantf[0] );\
    q->param.i_cqm_preset = X264_CQM_JVT;\
    x264_quant_init( q, cpu, \&xav_fns.quantf[1] );\
    free( q );\
    x264_deblock_init( cpu, \&xav_fns.loopf, PARAM_INTERLACED );\
    x264_bitstream_init( cpu, \&xav_fns.bsf );\
}\
' encoder/encoder.c

    sedx '/^    x264_predict_16x16_init( h->param.cpu, h->predict_16x16 );$/,/^    x264_bitstream_init( h->param.cpu, \&h->bsf );$/c\
    /* xav: xav_x264_fns mirrors this field order, so each unbroken run is one\
     * memcpy; predict_chroma, zigzagf and quantf are the breaks */\
    memcpy( h->predict_16x16, xav_fns.predict_16x16,\
            sizeof(h->predict_16x16) + sizeof(h->predict_8x8) + sizeof(h->predict_4x4) );\
    memcpy( h->predict_8x8c, xav_fns.predict_8x8c,\
            sizeof(h->predict_8x8c) + sizeof(h->predict_8x16c) + sizeof(h->predict_8x8_filter)\
            + sizeof(h->pixf) + sizeof(h->mc) + sizeof(h->dctf) );\
    memcpy( \&h->zigzagf_progressive, \&xav_fns.zigzagf_progressive, sizeof(h->zigzagf_progressive) );\
    memcpy( \&h->loopf, \&xav_fns.loopf, sizeof(h->loopf) + sizeof(h->bsf) );\
    h->zigzagf = xav_fns.zigzagf_progressive;\
    h->quantf = xav_fns.quantf[h->param.i_cqm_preset != X264_CQM_FLAT];' encoder/encoder.c

    # full lto 64B stack flag conflicts with ffmpeg 16B; keep abi's 16
    sedx "s/cc_check '' -mpreferred-stack-boundary=6 ;/false ;/; s/cc_check '' -mstack-alignment=64 ;/false ;/" configure

    finish_lib x264 x264
}

build_dsv2() {
    enter Digital-Subband-Video-2 DSV2 || return 0

    # asserts & logs out
    sedx -e 's/^#if 1$/#if 0/' -e 's/if (level <= dsv_get_log_level())/if (0)/' src/dsv.h
    # probe memory is ours
    sedx '/dsv_buf_free(buffer);/d' src/dsv_decoder.c

    finish_lib Digital-Subband-Video-2 DSV2
}

build_vvdec() {
    enter vvdec "VVdeC" || return 0

    sedx 's/set( CMAKE_POSITION_INDEPENDENT_CODE TRUE )/set( CMAKE_POSITION_INDEPENDENT_CODE FALSE )/' source/Lib/vvdec/CMakeLists.txt
    sedx 's/set( CMAKE_CXX_STANDARD 14 )/set( CMAKE_CXX_STANDARD 20 )/' CMakeLists.txt

    sedx '/^int VVDecImpl::decode(/,/not supported feature detected/s|^  if(|  if( false \&\& |' source/Lib/vvdec/vvdecimpl.cpp
    sedx '/^  if( !rcAccessUnit.payload )$/,/^  int iRet = VVDEC_OK;$/s|^  if(|  if( false \&\& |' source/Lib/vvdec/vvdecimpl.cpp
    sedx '/^      bool bStartCodeFound = false;$/,/^      pushNalEndPos( rcAccessUnit.payloadUsedSize );$/c\
      const size_t iStartCodeSizeVec[1] = { rcAccessUnit.payload[2] == 1 ? (size_t)3 : (size_t)4 };\
      const size_t iStartCodePosVec[1] = { iStartCodeSizeVec[0] };\
      int iLastPos = rcAccessUnit.payloadUsedSize;\
      while( iLastPos > 0 \&\& rcAccessUnit.payload[iLastPos-1] == 0 )\
      {\
        iLastPos--;\
      }\
      const size_t iAUEndPosVec[1] = { (size_t)iLastPos };' source/Lib/vvdec/vvdecimpl.cpp
    sedx 's/!iStartCodePosVec.empty() && iStartCodePosVec\[0\] != iStartCodeSizeVec\[0\]/false/' source/Lib/vvdec/vvdecimpl.cpp
    sedx 's/iAU < iStartCodePosVec.size()/iAU < 1/' source/Lib/vvdec/vvdecimpl.cpp
    sedx 's|parserFrameDelay = std::min<int>( ( numDecThreads \* DEFAULT_PARSE_DELAY_FACTOR ) >> 4, DEFAULT_PARSE_DELAY_MAX );|parserFrameDelay = (int) m_decLibRecon.size();|' source/Lib/DecoderLib/DecLib.cpp

    finish_lib vvdec "VVdeC"
}

setup_toolchain() {
    export CC="clang"
    export CXX="clang++"
    export AR="llvm-ar"
    export NM="llvm-nm"
    export RANLIB="llvm-ranlib"
    export STRIP="llvm-strip"
    export VULKAN_SDK="${BUILD_DIR}/vulkan/install"

    export COMMON_FLAGS="-O3 -ffast-math -march=native -mtune=native \
	-flto=full -fno-semantic-interposition \
	-fno-stack-protector -fno-stack-clash-protection -fno-sanitize=all \
	-fno-dwarf2-cfi-asm -fno-pic -fno-pie -fno-unwind-tables \
	-fno-asynchronous-unwind-tables -fno-plt -fno-stack-check \
	-fno-threadsafe-statics -mno-retpoline -mno-lvi-cfi \
	-mharden-sls=none -mno-lvi-hardening -ftls-model=local-exec \
	-fno-use-cxa-atexit -D_FORTIFY_SOURCE=0 -fvisibility=hidden -fvisibility-inlines-hidden -fwhole-program-vtables"
    export CFLAGS="${COMMON_FLAGS}"
    export CXXFLAGS="${COMMON_FLAGS} -stdlib=libstdc++"
    # xav lto link options too, cfgs must match
    export LDFLAGS="-fuse-ld=lld -Wl,-O3,--lto-O3,--lto-whole-program-visibility,--as-needed,--gc-sections,--icf=all \
	-Wl,--strip-all,-z,norelro,--build-id=none,--relax,-z,noseparate-code,-znow,--discard-all \
	-Wl,-mllvm,-inline-threshold=1000,-mllvm,-enable-ext-tsp-block-placement,-mllvm,-extra-vectorizer-passes"

    write_isa_header
}

# march decides asm tiers not host; dump once
target_has() {
    [[ -n "${TARGET_MACROS:-}" ]] || TARGET_MACROS="$("${CC}" ${COMMON_FLAGS} -dM -E -x c /dev/null)"
    [[ $'\n'"${TARGET_MACROS}"$'\n' == *$'\n'"#define __${1}__ 1"$'\n'* ]]
}
target_all() {
    local f
    for f in "${@}"; do target_has "${f}" || return 1; done
}
target_avx512() { target_all AVX512F AVX512CD AVX512BW AVX512DQ AVX512VL; }
target_avx512icl() {
    target_avx512 && target_all AVX512VBMI AVX512VBMI2 AVX512VNNI AVX512BITALG AVX512VPOPCNTDQ GFNI VAES VPCLMULQDQ \
        AVX512IFMA
}

# const cpu dispatch; march allows/drops below/above; no runtime cpuid
write_isa_header() {
    local f v
    {
        echo "#ifndef XAV_ISA_H"
        echo "#define XAV_ISA_H"
        for f in AES PCLMUL XOP FMA4 bdver4 AVXVNNI GFNI VAES VPCLMULQDQ \
            AVX512F AVX512CD AVX512BW AVX512DQ AVX512VL AVX512IFMA AVX512VBMI AVX512VBMI2 \
            AVX512VNNI AVX512BITALG AVX512VPOPCNTDQ AVX512FP16 AMX_TILE AMX_INT8; do
            target_has "${f}" && v=1 || v=0
            echo "#define XAV_${f^^} ${v}"
        done
        cat << 'ISA'

#define XAV_AVX512 (XAV_AVX512F && XAV_AVX512CD && XAV_AVX512BW && XAV_AVX512DQ && XAV_AVX512VL)
/* svt-av1 calls this tier "dl"; ffmpeg & dav1d "icl" also want ifma */
#define XAV_AVX512DL (XAV_AVX512 && XAV_AVX512VBMI && XAV_AVX512VBMI2 && XAV_AVX512VNNI && \
    XAV_AVX512BITALG && XAV_AVX512VPOPCNTDQ && XAV_GFNI && XAV_VAES && XAV_VPCLMULQDQ)
#define XAV_AVX512ICL (XAV_AVX512DL && XAV_AVX512IFMA)

/* slow gathers are a uarch trait, not an isa; ffmpeg keeps that bit at runtime */
#define XAV_FF_CPU (AV_CPU_FLAG_MMX | AV_CPU_FLAG_MMXEXT | AV_CPU_FLAG_SSE | AV_CPU_FLAG_SSE2 | \
    AV_CPU_FLAG_SSE3 | AV_CPU_FLAG_SSSE3 | AV_CPU_FLAG_SSE4 | AV_CPU_FLAG_SSE42 | AV_CPU_FLAG_CMOV | \
    AV_CPU_FLAG_AVX | AV_CPU_FLAG_AVX2 | AV_CPU_FLAG_FMA3 | AV_CPU_FLAG_BMI1 | AV_CPU_FLAG_BMI2 | \
    (XAV_AES ? AV_CPU_FLAG_AESNI : 0) | (XAV_PCLMUL ? AV_CPU_FLAG_CLMUL : 0) | \
    (XAV_XOP ? AV_CPU_FLAG_XOP : 0) | (XAV_FMA4 ? AV_CPU_FLAG_FMA4 : 0) | \
    (XAV_BDVER4 ? AV_CPU_FLAG_AVXSLOW : 0) | (XAV_AVXVNNI ? AV_CPU_FLAG_AVXVNNI : 0) | \
    (XAV_AVX512 ? AV_CPU_FLAG_AVX512 : 0) | (XAV_AVX512ICL ? AV_CPU_FLAG_AVX512ICL : 0))

/* what x264/x265 cpu_detect returns on any avx2 cpu; their slow & cacheline
 * flags only ever fire on pre-avx2 parts */
#define XAV_X26X_CPU(P) (P##MMX | P##MMX2 | P##SSE | P##SSE2 | P##SSE2_IS_FAST | P##SSE3 | \
    P##SSSE3 | P##SSE4 | P##SSE42 | P##AVX | P##FMA3 | P##BMI1 | P##BMI2 | P##AVX2 | P##LZCNT | \
    (XAV_XOP ? P##XOP : 0) | (XAV_FMA4 ? P##FMA4 : 0) | (XAV_AVX512 ? P##AVX512 : 0))
#define XAV_X264_CPU XAV_X26X_CPU(X264_CPU_)
#define XAV_X265_CPU XAV_X26X_CPU(X265_CPU_)

/* svt-av1 & svt-av2 rtcd: same bits, own names */
#define XAV_SVT_FLAGS(P) (P##MMX | P##SSE | P##SSE2 | P##SSE3 | P##SSSE3 | P##SSE4_1 | P##SSE4_2 | P##AVX | \
    P##AVX2 | (XAV_AVX512 ? P##AVX512F | P##AVX512CD | P##AVX512DQ | P##AVX512BW | P##AVX512VL : 0) | \
    (XAV_AVX512DL ? P##AVX512ICL : 0))
#define XAV_SVT_CPU XAV_SVT_FLAGS(EB_CPU_FLAGS_)
#define XAV_SVT2_CPU XAV_SVT_FLAGS(SVT_CPU_FLAGS_)

/* vvenc has no avx-512 kernels; its AVX512 level runs the AVX2 ones */
#define XAV_VVENC_VEXT AVX2

/* xnnpack (tflite in avm) */
#define XAV_XNN_SSSE3 1
#define XAV_XNN_SSE4_1 1
#define XAV_XNN_AVX 1
#define XAV_XNN_F16C 1
#define XAV_XNN_FMA3 1
#define XAV_XNN_AVX2 1
#define XAV_XNN_AVXVNNI XAV_AVXVNNI
#define XAV_XNN_AVX512F XAV_AVX512F
#define XAV_XNN_AVX512SKX (XAV_AVX512F && XAV_AVX512BW && XAV_AVX512DQ && XAV_AVX512VL)
#define XAV_XNN_AVX512VBMI (XAV_XNN_AVX512SKX && XAV_AVX512VBMI)
#define XAV_XNN_AVX512VNNI (XAV_XNN_AVX512SKX && XAV_AVX512VNNI)
#define XAV_XNN_AVX512VNNIGFNI (XAV_XNN_AVX512VNNI && XAV_GFNI)
#define XAV_XNN_AVX512FP16 (XAV_XNN_AVX512VNNIGFNI && XAV_AVX512FP16)
/* amx (xeon sapphire rapids+) also needs the kernel's arch_prctl tile grant, which
 * xnnpack requests at init: keep that runtime result as the gate when -march has it */
#define XAV_XNN_AVX512AMX (XAV_XNN_AVX512FP16 && XAV_AMX_TILE && XAV_AMX_INT8 && \
    hardware_config->use_x86_avx512amx)
ISA
        echo "#endif"
    } > "${BUILD_DIR}/xav_isa.h"
}

#  xav_isa.h into given sources (abspath)
use_isa_header() { sed -i "1i #include \"${BUILD_DIR}/xav_isa.h\"" "${@}"; }

# gets its own section & gc-section & drop tiers no C dispatcher refs
# files addressing tables via "lea reg, [$$]" base share that base across funcs stay unsplit
# split_x86inc <x86inc.asm> <asm dir>...
split_x86inc() {
    local inc="${1}"
    shift
    sed -i '/^%macro cglobal_internal 2-3+$/i\
%macro xav_isa_section 0\
    %ifndef xav_isa_nosplit\
        %ifdef cpuname\
            xav_isa_section_named cpuname\
        %else\
            SECTION .text\
        %endif\
        %define last_branch_adr $$\
    %endif\
%endmacro\
%macro xav_isa_section_named 1\
    %ifndef xav_isa_seen_%1\
        %define xav_isa_seen_%1\
        SECTION .text.xav_%1 progbits alloc exec nowrite align=64\
    %else\
        SECTION .text.xav_%1\
    %endif\
%endmacro\
' "${inc}"
    sed -i '/^%macro cglobal_internal 2-3+$/,/^%endmacro$/s/^    align function_align$/    xav_isa_section\n&/' "${inc}"
    grep -q '^    xav_isa_section$' "${inc}" || die "x86inc anchor moved: ${inc}"
    find "${@}" -name '*.asm' ! -name x86inc.asm -exec sed -i -z '/\$\$/s/^/%define xav_isa_nosplit\n/' {} +
}

ENCODER_NAMES=("SVT-AV2" "AVM" "VVenC" "x265" "x264" "DSV2" "FFV1")
ENCODER_FEATS=("svtav2" "avm" "vvenc" "x265" "x264" "dsv2" "ffv1")
declare -A ENC_ON=()
for i in "${!ENCODER_FEATS[@]}"; do ENC_ON["${ENCODER_FEATS[i]}"]=0; done

SVT_FORK_NAMES=("hdr" "essential" "mainline")
SVT_FORK_URLS=(
    "https://github.com/juliobbv-p/svt-av1-hdr"
    "https://github.com/nekotrix/SVT-AV1-Essential"
    "https://github.com/AOMediaCodec/SVT-AV1"
)

mode_choice=1 fork_idx=0 update=0 pgo=on cs_pgo=on pgo_frames=129 pgo_res=1024x576 pgo_clips=() pgo_audio=()
declare -A pgo_params=(["svt-av1"]="--preset 1" ["svt-av2"]="--preset 2" [x264]="--preset medium"
    [x265]="--preset medium" [vvenc]="--preset medium" [dsv2]="")

check_cpu() {
    grep -qw avx2 /proc/cpuinfo 2> /dev/null && return 0
    loginf r "xav needs an x86-64 CPU with ${B}AVX2${R} (Intel Haswell (2013) / AMD Excavator (2015) or newer)"
    echo -e "${C}Your CPU:${W}$(grep -m1 'model name' /proc/cpuinfo 2> /dev/null | cut -d: -f2-)${N}"
    echo -e "${C}Your instruction sets:${W}$(grep -m1 '^flags' /proc/cpuinfo 2> /dev/null | cut -d: -f2-)${N}"
    exit 1
}

usage() {
    cat << EOF
Usage: build/build.sh [options]          none: interactive

  --tq on|off                 Target Quality Feature (on)
  --encoders LIST             besides svt-av1, comma separated: svt-av2,avm,vvenc,x265,x264,dsv2,ffv1 or all (none)
  --svt-av1-fork NAME         ${SVT_FORK_NAMES[*]} (${SVT_FORK_NAMES[fork_idx]})
  --update-deps               re-clone the built trees too (the update prompt's Y)

  --pgo on|off                PGO of svt-av1, svt-av2, x264, x265, vvenc, dsv2, opus & H.264 Decoder (${pgo})
                              tq: their probes' decoders too: dav1d, dav2d, vvdec & H.264/HEVC
  --cs-pgo on|off             context-sensitive 2nd PGO pass (slower to compile) (${cs_pgo})
  --pgo-content PATH          y4m/mkv/mp4 clip or a folder of them (sintel blu-ray)
  --pgo-audio PATH            mkv/mka/mp4/m4a/m2ts/ts file or a folder of them, first 60 s (sintel blu-ray)
  --pgo-frames N              frames per clip, 17-300, TQ needs 17+ (${pgo_frames})
  --pgo-res WxH               black bars off, then crop/downscale to it, never up (${pgo_res})
  --pgo-params-svt-av1 "..."  (${pgo_params["svt-av1"]})
  --pgo-params-svt-av2 "..."  (${pgo_params["svt-av2"]})
  --pgo-params-x264 "..."     (${pgo_params[x264]})
  --pgo-params-x265 "..."     (${pgo_params[x265]})
  --pgo-params-vvenc "..."    (${pgo_params[vvenc]})
  --pgo-params-dsv2 "..."     (${PGO_CRF[dsv2]})
EOF
}

opts() {
    local o v e f OPTIND=1
    # help before options apply, shows defaults
    for o; do
        [[ "${o}" != @(-h|--help) ]] || {
            usage
            exit 0
        }
    done
    while getopts ':-:' o; do
        case "${o}" in
            -) o="${OPTARG%%=*}" ;;
            *) die "unknown option: -${OPTARG}" ;;
        esac
        [[ "${o}" == update-deps ]] && {
            update=1
            continue
        }
        if [[ "${OPTARG}" == *=* ]]; then
            v="${OPTARG#*=}"
        else
            ((OPTIND <= ${#})) || die "--${o} needs a value"
            v="${!OPTIND}"
            ((++OPTIND))
        fi
        case "${o}" in
            tq | pgo | cs-pgo) [[ "${v}" == @(on|off) ]] || die "--${o}: on or off" ;;&
            tq) [[ "${v}" == on ]] && mode_choice=1 || mode_choice=2 ;;
            pgo) pgo="${v}" ;;
            cs-pgo) cs_pgo="${v}" ;;
            encoders)
                for e in ${v//,/ }; do
                    case "${e}" in
                        svt-av1) ;;
                        all) for f in "${!ENC_ON[@]}"; do ENC_ON["${f}"]=1; done ;;
                        *)
                            [[ -v ENC_ON[${e//-/}] ]] || die "--encoders: ${e} is not svt-av2, avm, vvenc, x265, x264, dsv2, ffv1 or all"
                            ENC_ON["${e//-/}"]=1
                            ;;
                    esac
                done
                ;;
            svt-av1-fork)
                for fork_idx in "${!SVT_FORK_NAMES[@]}"; do
                    [[ "${SVT_FORK_NAMES[fork_idx]}" == "${v}" ]] && continue 2
                done
                die "--svt-av1-fork: ${SVT_FORK_NAMES[*]}"
                ;;
            pgo-content)
                [[ -d "${v}" ]] && mapfile -t pgo_clips < <(find -L "$(realpath "${v}")" -maxdepth 1 -type f \
                    \( -iname '*.y4m' -o -iname '*.mkv' -o -iname '*.mp4' \) | sort)
                [[ -f "${v}" && "${v,,}" == *.@(y4m|mkv|mp4) ]] && pgo_clips=("$(realpath "${v}")")
                ((${#pgo_clips[@]})) || die "--pgo-content: no y4m/mkv/mp4 clip: ${v}"
                ;;
            pgo-audio)
                [[ -d "${v}" ]] && mapfile -t pgo_audio < <(find -L "$(realpath "${v}")" -maxdepth 1 -type f \
                    \( -iname '*.mkv' -o -iname '*.mka' -o -iname '*.mp4' -o -iname '*.m4a' -o -iname '*.m2ts' \
                    -o -iname '*.ts' \) | sort)
                [[ -f "${v}" && "${v,,}" == *.@(mkv|mka|mp4|m4a|m2ts|ts) ]] && pgo_audio=("$(realpath "${v}")")
                ((${#pgo_audio[@]})) || die "--pgo-audio: no mkv/mka/mp4/m4a/m2ts/ts file: ${v}"
                ;;
            pgo-frames)
                [[ "${v}" =~ ^(1[7-9]|[2-9][0-9]|[12][0-9]{2}|300)$ ]] || die "--pgo-frames: 17-300"
                pgo_frames="${v}"
                ;;
            pgo-res)
                if ! [[ "${v}" =~ ^[1-9][0-9]{1,2}[02468]x[1-9][0-9]{1,2}[02468]$ ]] ||
                    ((${v%x*} < 256 || ${v%x*} > 7680 || ${v#*x} < 144 || ${v#*x} > 4320)); then
                    die "--pgo-res: even WxH within 256x144-7680x4320"
                fi
                pgo_res="${v}"
                ;;
            pgo-params-*)
                [[ -v pgo_params[${o#pgo-params-}] ]] || die "unknown option: --${o}"
                pgo_params["${o#pgo-params-}"]="${v}"
                ;;
            *) die "unknown option: --${o}" ;;
        esac
    done
    ((OPTIND > ${#})) || die "unknown argument: ${!OPTIND}"
}

main() {
    opts "${@}"
    check_cpu
    interactive=$((${#} == 0))

    BUILD_MODES=(
        "With TQ"
        "Without TQ"
    )

    if ((interactive)); then
        show_build_menu

        while true; do
            echo -ne "${C}Build Mode: ${N}"
            read -r mode_choice
            [[ "${mode_choice}" =~ ^[1-2]$ ]] && break
        done
    else
        ensure_rustup_nightly
        detect_deps
    fi
    loginf g "Mode: ${BUILD_MODES[mode_choice - 1]}"

    ((interactive)) && select_encoders

    base_features="--no-default-features"
    [[ "${HW}" == cuda ]] && base_features+=" --features cuda"
    cargo_features=""
    tq && cargo_features=" --features vship"

    enc_list="SVT-AV1"
    for i in "${!ENCODER_FEATS[@]}"; do
        on "${ENCODER_FEATS[i]}" && {
            enc_list+=", ${ENCODER_NAMES[i]}"
            cargo_features+=" --features ${ENCODER_FEATS[i]}"
        }
    done
    loginf g "Encoders: ${enc_list}"

    loginf g "Hardware backend: ${HW}"

    if ((interactive)); then
        echo -e "\n${C}Select SVT-AV1 fork:${N}"
        for i in "${!SVT_FORK_NAMES[@]}"; do
            printf "  ${Y}%d) ${P}%s${N}\n" "$((i + 1))" "${SVT_FORK_NAMES[i]}"
        done
        echo
        while true; do
            echo -ne "${C}Fork: ${N}"
            read -r fork_choice
            [[ "${fork_choice}" =~ ^[1-3]$ ]] && break
        done
        fork_idx=$((fork_choice - 1))
    fi
    svt_fork_name="${SVT_FORK_NAMES[fork_idx]}"
    [[ "${svt_fork_name}" == "essential" ]] && base_features+=" --features svt-essential"
    cargo_features="${base_features}${cargo_features}"
    svt_fork_url="${SVT_FORK_URLS[fork_idx]}"
    loginf g "SVT-AV1 fork: ${svt_fork_name}"

    loginf g "PGO: $(pgo_tag)"

    cleanup_existing

    setup_toolchain

    clone_phase

    local t encs=0
    pgo_trees=() pgo_runs=()
    for t in "${TREES[@]}"; do trained "${t}" && want "${t}" && ! built "${t}" && pgo_trees+=("${t}"); done
    # tq decoders train on encoder runs
    for t in "${pgo_trees[@]}"; do
        t="${PROBE_OF[${t}]:-${t}}"
        [[ " ${pgo_runs[*]} " == *" ${t} "* ]] || pgo_runs+=("${t}")
    done
    for t in "${pgo_runs[@]}"; do [[ ! -v ENC_OF[${t}] ]] || ((++encs)); done
    ((${#pgo_trees[@]})) && {
        rm -rf "${BUILD_DIR}/pgo"
        mkdir -p "${BUILD_DIR}/pgo"
        [[ " ${pgo_runs[*]} " != *" FFmpeg "* && (${#pgo_clips[@]} -gt 0 || encs -eq 0) &&
            (${#pgo_audio[@]} -gt 0 || " ${pgo_runs[*]} " != *" opus "*) ]] || { pgo_bd & }
    }

    want SVT-AV2 && { build_svtav2 & }
    want dav2d && { build_dav dav2d -Denable_tests=false -Dbitdepths=16 & }
    want avm && { build_avm & }
    want vvenc && { build_vvenc & }
    want vvdec && { build_vvdec & }
    want x265_git && { build_x265 & }
    want x264 && { build_x264 & }
    want Digital-Subband-Video-2 && { build_dsv2 & }

    build_opus &
    build_svtav1 &
    build_dav dav1d -Dbitdepths=8,16 &
    PID_DAV1D="${!}"
    [[ "${HW}" == cuda ]] && { build_nvheaders & } || { build_vulkan & }
    PID_HW="${!}"

    # reaped as they end: one failing ends the run; ffmpeg & vship start once dav1d and the hw headers are in
    local pid deps=2
    while wait -n -p pid; do
        [[ "${pid}" == "${PID_DAV1D}" || "${pid}" == "${PID_HW}" ]] && ((--deps == 0)) && {
            build_ffmpeg &
            want Vship && { build_vship & }
        }
    done
    [[ -v pid ]] && exit 1

    cd "${XAV_DIR}"

    loginf b "Configuring cargo"
    cp -f ".cargo/config.toml.static" ".cargo/config.toml"
    # rust and build.rs asm pick must target native cpu
    local march="${COMMON_FLAGS#*-march=}" trip
    march="${march%%[[:space:]]*}"
    sed -i "s/target-cpu=[A-Za-z0-9_.-]*/target-cpu=${march}/g" ".cargo/config.toml"
    # rustc linux-gnu target with clang llvm triple, rust & c bitcode lto without triple warnings;
    # script builds only, rust-analyzer & manual builds keep built-in target (prebuilt std)
    trip="$("${CC}" -dumpmachine)"
    cargo_tgt=()
    if [[ "${trip}" != x86_64-unknown-linux-gnu ]]; then
        rustc -Z unstable-options --print target-spec-json --target x86_64-unknown-linux-gnu > ".cargo/${trip}.json"
        sedx "s/\"llvm-target\": \"x86_64-unknown-linux-gnu\"/\"llvm-target\": \"${trip}\"/" ".cargo/${trip}.json"
        cargo_tgt=(--target "${XAV_DIR}/.cargo/${trip}.json" -Zjson-target-spec)
    fi
    XAV_BIN="${XAV_DIR}/target/${trip}/release/xav"
    t="${trip^^}"
    # rustflags from the caller's environment would replace (or add to) the config's
    unset RUSTFLAGS CARGO_ENCODED_RUSTFLAGS CARGO_BUILD_RUSTFLAGS "CARGO_TARGET_${t//-/_}_RUSTFLAGS"

    pgo_train

    loginf b "Building XAV"

    local logfile="/tmp/build_cargo_$$.log"

    # final link only, rust bitcode in one lto with c libs; split lto units, clang full lto default
    cargo build --release "${cargo_tgt[@]}" --config 'build.rustflags=["-C", "linker-plugin-lto", "-Z", "split-lto-unit"]' \
        ${cargo_features} > "${logfile}" 2>&1

    rm -f "${logfile}"
    loginf g "Build complete: ${XAV_BIN}"
    ls -la "${XAV_BIN}" --color=always

    # install unlinks dest first; a running xav can be replaced
    install -D "${XAV_BIN}" "${HOME}/.local/bin/xav"
    loginf g "Copied to: ${HOME}/.local/bin/xav"
    [[ ":${PATH}:" == *":${HOME}/.local/bin"?(/)":"* ]] ||
        echo -e "${R}\"${HOME}/.local/bin\" is not on your PATH; to call xav natively; add it on your path or move the binary to your preferred PATH.${N}"
}

main "${@}"; exit
