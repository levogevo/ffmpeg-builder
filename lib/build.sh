#!/usr/bin/env bash

set_compile_opts() {
    test "${FB_COMPILE_OPTS_SET}" == 1 && return 0

    EXPORTED_ENV_NAMES=(
        CC
        CFLAGS
        CXX
        CXXFLAGS
        CPPFLAGS
        LD
        LDFLAGS
        AR
        NM
        STRIP
        RANLIB
        OBJDUMP
        RUSTFLAGS
        PKG_CONFIG_PATH
    )
    BUILD_ENV_NAMES=(
        "${EXPORTED_ENV_NAMES[@]}"
        CFLAGS_ARR
        CPPFLAGS_ARR
        LDFLAGS_ARR
        LD_DRIVER
        USE_LD
        USE_LD_FLAG
        RUSTFLAGS_ARR
        CONFIGURE_FLAGS
        MESON_FLAGS
        CMAKE_FLAGS
        FFMPEG_EXTRA_FLAGS
        CARGO_CINSTALL_FLAGS
        LTO_FLAG
        PGO_FLAG
        LIB_SUFF
        BUILD_TYPE
        NO_BUILD_TYPE
        SHARED
        BINDIR
        LIBDIR
        INCDIR
    )
    unset "${BUILD_ENV_NAMES[@]}"
    export "${EXPORTED_ENV_NAMES[@]}"

    # set job count for all builds
    JOBS="$(nproc)"
    # local vs system prefix
    test "${PREFIX}" == 'local' && PREFIX="${LOCAL_PREFIX}"
    # relevant prefix directories
    BINDIR="${PREFIX}/bin"
    LIBDIR="${PREFIX}/lib"
    INCDIR="${PREFIX}/include"

    # check if we need to handle PREFIX with sudo
    local testfile=''
    if [[ -d ${PREFIX} ]]; then
        testfile="${PREFIX}/ffmpeg-build-testfile"
    else
        # try creating in parent path
        testfile="$(bash_dirname "${PREFIX}")/ffmpeg-build-testfile"
    fi
    unset SUDO_MODIFY
    if touch "${testfile}" 2>/dev/null; then
        SUDO_MODIFY=''
    else
        SUDO_MODIFY="${SUDO}"
        echo_warn "using ${SUDO}to modify PREFIX"
    fi
    test -f "${testfile}" && ${SUDO_MODIFY} rm "${testfile}"
    ensure_dir \
        "${BINDIR}" \
        "${LIBDIR}" \
        "${INCDIR}" || return 1

    LDFLAGS_ARR=("-L${LIBDIR}")

    # android has different library location/names
    # cannot build static due to missing liblog
    if is_android; then
        if [[ ${STATIC} == 'ON' ]]; then
            echo_warn "$(print_os) does not support STATIC=${STATIC}"
            STATIC=OFF
            echo_warn "setting STATIC=${STATIC}"
        fi
        LDFLAGS_ARR+=(
            "-L/system/lib64"
            "-lm"
            "-landroid-shmem"
            "-landroid-posix-semaphore"
        )
    fi

    ensure_llvm
    if is_darwin; then
        LD_DRIVER=ld64
    else
        LD_DRIVER=ld
    fi

    # use clang/lld/llvm
    USE_LD=lld
    USE_LD_FLAG="-fuse-ld=${USE_LD}"

    CC="$(command -v clang)"
    CXX="$(command -v clang++)"
    LD="$(command -v ${LD_DRIVER}.${USE_LD})"
    AR="$(command -v llvm-ar)"
    NM="$(command -v llvm-nm)"
    STRIP="$(command -v llvm-strip)"
    RANLIB="$(command -v llvm-ranlib)"
    OBJDUMP="$(command -v llvm-objdump)"

    # hack PATH to inject use of lld as linker
    # PATH cc/c++ may be hardcoded as gcc
    # which breaks when trying to use clang/lld
    local compilerDir="${LOCAL_PREFIX}/compiler-tools"
    recreate_dir "${compilerDir}" || return 1
    # real:gnu:clang:generic
    local compilerMap="\
${CC}:gcc:clang:cc
${CXX}:g++:clang++:c++
ld.lld:ld:lld:ld"
    local realT gnuT clangT genericT

    while read -r line; do
        IFS=: read -r realT gnuT clangT genericT <<<"${line}"
        # full path to the real tool
        realT="$(command -v "${realT}")"

        # add fuse-ld for the compiler
        local addFlag='-v'
        if line_contains "${realT}" clang; then addFlag+=" ${USE_LD_FLAG}"; fi

        # create generic tool version
        echo "#!/usr/bin/env bash
echo \$@ > ${compilerDir}/${genericT}.last-command
exec \"${realT}\" ${addFlag} \"\$@\"" >"${compilerDir}/${genericT}"
        chmod +x "${compilerDir}/${genericT}"
        echo_if_fail "${compilerDir}/${genericT}" --version || return 1

        # copy generic to gnu/clang variants
        cp "${compilerDir}/${genericT}" "${compilerDir}/${gnuT}" 2>/dev/null
        cp "${compilerDir}/${genericT}" "${compilerDir}/${clangT}" 2>/dev/null
    done <<<"${compilerMap}"

    # TODO remove?
    # export PATH="${compilerDir}:${PATH}"
    # update CC/CXX to point to our new hacked compiler files
    # CC="$(command -v clang)"
    # CXX="$(command -v clang++)"

    # continue configuring for llvm
    CMAKE_FLAGS+=(
        "-DCMAKE_C_COMPILER=${CC}"
        "-DCMAKE_CXX_COMPILER=${CXX}"
        "-DCMAKE_LINKER=${LD}"
        "-DCMAKE_AR=${AR}"
        "-DCMAKE_RANLIB=${RANLIB}"
    )
    # android does not like LINKER_TYPE despite only using lld
    if ! is_android; then
        CMAKE_FLAGS+=("-DCMAKE_LINKER_TYPE=${USE_LD^^}")
    fi
    LDFLAGS_ARR+=("${USE_LD_FLAG}")
    FFMPEG_EXTRA_FLAGS+=(
        "--cc=${CC}"
        "--cxx=${CXX}"
        "--ar=${AR}"
        "--ranlib=${RANLIB}"
    )

    # set prefix flags and basic flags
    CONFIGURE_FLAGS+=(
        "--prefix=${PREFIX}"
        "--libdir=${LIBDIR}"
        "--disable-debug"
        "--enable-pic"
    )
    MESON_FLAGS+=(
        "--prefix=${PREFIX}"
        "--libdir=lib"
        "--bindir=bin"
        "--buildtype=release"
    )
    CMAKE_FLAGS+=(
        "-DCMAKE_PREFIX_PATH=${PREFIX}"
        "-DCMAKE_INSTALL_PREFIX=${PREFIX}"
        "-DCMAKE_INSTALL_LIBDIR=lib"
        "-DCMAKE_BUILD_TYPE=Release"
        "-DCMAKE_C_COMPILER_LAUNCHER=ccache"
        "-DCMAKE_CXX_COMPILER_LAUNCHER=ccache"
        "-DCMAKE_VERBOSE_MAKEFILE=ON"
        "-GNinja"
        "-DENABLE_STATIC=${STATIC}"
        "-DBUILD_STATIC_LIBS=${STATIC}"
        "-DBUILD_TESTING=OFF"
    )
    CARGO_CINSTALL_FLAGS=(
        "--release"
        "--verbose"
        "--prefix" "${PREFIX}"
        "--libdir" "${LIBDIR}"
    )
    PKG_CONFIG_PATH="${LIBDIR}/pkgconfig"

    # add prefix include
    # TODO use cygpath for windows
    CPPFLAGS_ARR+=("-I${INCDIR}")

    # if PGO is enabled, first build run will be to generate
    # second run will be to use generated profdata
    if [[ ${PGO} == 'ON' ]]; then
        if [[ ${PGO_RUN} == 'generate' ]]; then
            PGO_FLAG="-fprofile-generate"
            CFLAGS_ARR+=("${PGO_FLAG}")
            LDFLAGS_ARR+=("${PGO_FLAG}")
        else
            PGO_FLAG="-fprofile-use=${PGO_PROFDATA}"
            CFLAGS_ARR+=("${PGO_FLAG}")
            LDFLAGS_ARR+=("${PGO_FLAG}")
        fi
    fi

    # enabling link-time optimization
    if [[ ${LTO} == 'ON' ]]; then
        LTO_FLAG='-flto=full'
        CFLAGS_ARR+=("${LTO_FLAG}")
        LDFLAGS_ARR+=("${LTO_FLAG}")
        CONFIGURE_FLAGS+=('--enable-lto')
        MESON_FLAGS+=("-Db_lto=true")
    else
        LTO_FLAG='unreachable-flag'
        MESON_FLAGS+=("-Db_lto=false")
    fi
    # setting optimization level
    if [[ ${OPT} == '' ]]; then
        OPT='0'
    fi
    CFLAGS_ARR+=("-O${OPT}")
    MESON_FLAGS+=("--optimization=${OPT}")

    STATIC_LIB_SUFF='a'
    # darwin has different suffix for dynamic libraries
    if is_darwin; then
        SHARED_LIB_SUFF='dylib'
    else
        SHARED_LIB_SUFF='so'
    fi

    # least problematic place to set this
    CMAKE_FLAGS+=("-DCMAKE_EXE_LINKER_FLAGS=${LDFLAGS_ARR[*]}")
    FFMPEG_EXTRA_FLAGS+=("--extra-ldflags=${LDFLAGS_ARR[*]}")

    # static/shared linking
    if [[ ${STATIC} == 'ON' ]]; then
        BUILD_TYPE=static
        NO_BUILD_TYPE=shared
        SHARED=OFF
        MESON_FLAGS+=('--default-library=static')
        FFMPEG_EXTRA_FLAGS+=("--pkg-config-flags=--static")
    else
        BUILD_TYPE=shared
        NO_BUILD_TYPE=static
        SHARED=ON
        CMAKE_FLAGS+=(
            "-DCMAKE_INSTALL_RPATH=${LIBDIR}"
            "-DCMAKE_BUILD_WITH_INSTALL_RPATH=ON"
        )
        if is_darwin; then
            CMAKE_FLAGS+=(
                "-DCMAKE_MACOSX_RPATH=ON"
                "-DCMAKE_INSTALL_NAME_DIR=@rpath"
            )
        fi
        LDFLAGS_ARR+=("-Wl,-rpath,${LIBDIR}")
        FFMPEG_EXTRA_FLAGS+=('--enable-rpath')
    fi
    CMAKE_FLAGS+=(
        "-DENABLE_SHARED=${SHARED}"
        "-DBUILD_SHARED_LIBS=${SHARED}"
    )
    CONFIGURE_FLAGS+=(
        "--enable-${BUILD_TYPE}"
        "--disable-${NO_BUILD_TYPE}"
    )
    declare -gn USE_LIB_SUFF="${BUILD_TYPE^^}_LIB_SUFF"
    declare -gn DEL_LIB_SUFF="${NO_BUILD_TYPE^^}_LIB_SUFF"

    # architecture/cpu compile flags
    # arm prefers -mcpu over -march for native builds
    # https://community.arm.com/arm-community-blogs/b/tools-software-ides-blog/posts/compiler-flags-across-architectures-march-mtune-and-mcpu
    local arch_flags=()
    if [[ ${HOSTTYPE} == "aarch64" && ${ARCH} == 'native' ]]; then
        arch_flags+=("-mcpu=${ARCH}")
    else
        arch_flags+=("-march=${ARCH}")
    fi
    CFLAGS_ARR+=("${arch_flags[@]}")
    RUSTFLAGS_ARR+=(-C "target-cpu=${ARCH}")

    # can fail static builds with -fpic
    # warning: too many GOT entries for -fpic, please recompile with -fPIC
    CFLAGS_ARR+=(-fPIC)
    # add preprocessor flags
    CFLAGS_ARR+=("${CPPFLAGS_ARR[@]}")
    # record flags in binary
    CFLAGS_ARR+=(-frecord-command-line)

    # set exported env names to stringified arrays
    CPPFLAGS="${CPPFLAGS_ARR[*]}"
    CFLAGS="${CFLAGS_ARR[*]}"
    CXXFLAGS="${CFLAGS}"
    LDFLAGS="${LDFLAGS_ARR[*]}"
    RUSTFLAGS="${RUSTFLAGS_ARR[*]}"

    CMAKE_FLAGS+=(
        "-DCMAKE_CFLAGS=${CFLAGS}"
        "-DCMAKE_CXX_FLAGS=${CXXFLAGS}"
    )
    MESON_FLAGS+=(
        "-Dc_args=${CFLAGS}"
        "-Dcpp_args=${CXXFLAGS}"
        "-Dc_link_args=${LDFLAGS}"
        "-Dcpp_link_args=${LDFLAGS}"
    )

    # extra ffmpeg flags
    FFMPEG_EXTRA_FLAGS+=(
        "--extra-cflags=${CFLAGS}"
        "--extra-cxxflags=${CXXFLAGS}"
        '--pkg-config=pkg-config'
    )

    dump_arr "${BUILD_ENV_NAMES[@]}"

    FB_COMPILE_OPTS_SET=1
    echo
}

# BUILDS_CONF intentionally does not expand variables
# shellcheck disable=SC2016
get_build_conf() {
    local getBuild="${1}"
    local getBuildValue="${2:-}"

    local longestBuild=0
    local longestVer=0
    local longestExt=0
    local padding=4

    # name version file-extension url dep1,dep2
    local BUILDS_CONF='
ffmpeg            9.1          tar.gz    https://github.com/FFmpeg/FFmpeg/archive/refs/tags/n${ver}.${ext}
'
    # ffmpeg --enable packages
    BUILDS_CONF+='
lcms2             2.20         tar.gz    https://github.com/mm2/Little-CMS/archive/refs/tags/lcms${ver}.${ext} libtiff,libjpeg
libaom            3.15.3       tar.gz    https://storage.googleapis.com/aom-releases/libaom-${ver}.${ext}
libass            0.17.5       tar.xz    https://github.com/libass/libass/releases/download/${ver}/libass-${ver}.${ext} libfontconfig,libfreetype,libharfbuzz,libfribidi,libunibreak,libxml2,xz
libvpx            1.17.0       tar.gz    https://github.com/webmproject/libvpx/archive/refs/tags/v${ver}.${ext}
libjxl            v0.13.0      git       https://github.com/libjxl/libjxl brotli,libpng,libwebp
libxml2           2.15.4       tar.gz    https://github.com/GNOME/libxml2/archive/refs/tags/v${ver}.${ext}
libvmaf           3.0.0        tar.gz    https://github.com/Netflix/vmaf/archive/refs/tags/v${ver}.${ext}
libx264           master       git       https://code.videolan.org/videolan/x264.git
libx265           4.2          tar.gz    http://ftp.videolan.org/pub/videolan/x265/x265_${ver}.${ext} libnuma,cmake3
libwebp           1.6.0        tar.gz    https://github.com/webmproject/libwebp/archive/refs/tags/v${ver}.${ext} libpng,libjpeg
libopus           1.6.1        tar.gz    https://github.com/xiph/opus/archive/refs/tags/v${ver}.${ext}
librav1e          0.8.1        tar.gz    https://github.com/xiph/rav1e/archive/refs/tags/v${ver}.${ext}
libdav1d          1.5.5        tar.xz    https://downloads.videolan.org/videolan/dav1d/${ver}/dav1d-${ver}.${ext}
libbluray         1.5.0        tar.xz    https://download.videolan.org/pub/videolan/libbluray/${ver}/libbluray-${ver}.${ext} libfontconfig,libfreetype,libxml2
libsnappy         1.3.1        tar.gz    https://github.com/google/snappy/archive/refs/tags/${ver}.${ext}
libvorbis         1.3.7        tar.xz    https://github.com/xiph/vorbis/releases/download/v${ver}/libvorbis-${ver}.${ext} libogg,cmake3
libmp3lame        4.0          tar.gz    https://downloads.sourceforge.net/project/lame/lame/${ver}/lame-${ver}.${ext}
libfribidi        1.0.18       tar.xz    https://github.com/fribidi/fribidi/releases/download/v${ver}/fribidi-${ver}.${ext}
libfreetype       2.15.0       tar.gz    https://downloads.sourceforge.net/project/freetype/freetype2/${ver}/freetype-${ver}.${ext} bzip,libpng,zlib,brotli,libharfbuzzNFTP
libharfbuzz       15.2.0       tar.xz    https://github.com/harfbuzz/harfbuzz/releases/download/${ver}/harfbuzz-${ver}.${ext} libfreetype
libopenjpeg       2.5.4        tar.gz    https://github.com/uclouvain/openjpeg/archive/refs/tags/v${ver}.${ext} libtiff,lcms2
vapoursynth       82           tar.gz    https://github.com/vapoursynth/vapoursynth/archive/refs/tags/R${ver}.${ext}
libsvtav1         4.3.1        tar.gz    https://github.com/AOMediaCodec/SVT-AV1/archive/refs/tags/v${ver}.${ext}
libsvtav1_hdr     4.3.1        tar.gz    https://github.com/juliobbv-p/svt-av1-hdr/archive/refs/tags/v${ver}.${ext} dovi_tool,hdr10plus_tool,cpuinfo
libsvtav1_ess     4.0.1        tar.gz    https://github.com/nekotrix/SVT-AV1-Essential/archive/refs/tags/v${ver}-Essential.${ext} dovi_tool,hdr10plus_tool,cpuinfo
libsvtav1_psy     3.0.2-B      tar.gz    https://github.com/BlueSwordM/svt-av1-psyex/archive/refs/tags/v${ver}.${ext} dovi_tool,hdr10plus_tool,cpuinfo
libfontconfig     2.18.4       tar.xz    https://gitlab.freedesktop.org/api/v4/projects/890/packages/generic/fontconfig/${ver}/fontconfig-${ver}.${ext} libharfbuzz,expat,brotli
'
    # dependencies
    BUILDS_CONF+='
xz                5.8.5        tar.xz    https://github.com/tukaani-project/xz/releases/download/v${ver}/xz-${ver}.${ext}
glad              2.0.8        tar.gz    https://github.com/Dav1dde/glad/archive/refs/tags/v${ver}.${ext}
zlib              1.4          tar.gz    https://github.com/madler/zlib/archive/refs/tags/v${ver}.${ext}
zstd              1.6.0        tar.gz    https://github.com/facebook/zstd/archive/refs/tags/v${ver}.${ext}
bzip              master       git       https://github.com/libarchive/bzip2.git
mold              2.42.1       tar.gz    https://github.com/rui314/mold/archive/refs/tags/v${ver}.${ext}
expat             2.11.0       tar.xz    https://github.com/libexpat/libexpat/releases/download/R_${ver//./_}/expat-${ver}.${ext}
meson             1.12.0       tar.gz    https://github.com/mesonbuild/meson/archive/refs/tags/${ver}.${ext}
brotli            1.2.1        tar.gz    https://github.com/google/brotli/archive/refs/tags/v${ver}.${ext}
cmake3            3.31.8       tar.gz    https://github.com/Kitware/CMake/archive/refs/tags/v${ver}.${ext}
libogg            1.3.6        tar.xz    https://github.com/xiph/ogg/releases/download/v${ver}/libogg-${ver}.${ext}
libpng            1.6.59       tar.gz    https://github.com/pnggroup/libpng/archive/refs/tags/v${ver}.${ext} zlib
libyuv            stable       git       https://chromium.googlesource.com/libyuv/libyuv
libavif           1.4.2        tar.gz    https://github.com/AOMediaCodec/libavif/archive/refs/tags/v${ver}.${ext} libsvtav1_hdr,libdav1d,zlib,libpng,libjpeg,libyuv,libxml2
libtiff           4.7.2        tar.gz    https://github.com/libsdl-org/libtiff/archive/refs/tags/v${ver}.${ext} libwebp,libdeflate,xz,zstd
cpuinfo           main         git       https://github.com/pytorch/cpuinfo/
libjpeg           3.2.1        tar.gz    https://github.com/winlibs/libjpeg/archive/refs/tags/libjpeg-turbo-${ver}.${ext}
glslang           16.0.0       tar.gz    https://github.com/KhronosGroup/glslang/archive/refs/tags/${ver}.${ext} spirv_tools
libnuma           2.0.19       tar.gz    https://github.com/numactl/numactl/archive/refs/tags/v${ver}.${ext}
dovi_tool         2.3.4        tar.gz    https://github.com/quietvoid/dovi_tool/archive/refs/tags/${ver}.${ext}
libcrypto         3.6.1        tar.gz    https://github.com/openssl/openssl/archive/refs/tags/openssl-${ver}.${ext} brotli,zlib,zstd
libdeflate        1.27         tar.gz    https://github.com/ebiggers/libdeflate/archive/refs/tags/v${ver}.${ext} zlib
libunibreak       8.0.1        tar.gz    https://github.com/adah1972/libunibreak/releases/download/libunibreak_${ver//./_}/libunibreak-${ver}.${ext}
spirv_tools       2025.4       tar.gz    https://github.com/KhronosGroup/SPIRV-Tools/archive/refs/tags/v${ver}.${ext} spirv_headers
spirv_headers     1.4.328.1    tar.gz    https://github.com/KhronosGroup/SPIRV-Headers/archive/refs/tags/vulkan-sdk-${ver}.${ext}
hdr10plus_tool    1.7.2        tar.gz    https://github.com/quietvoid/hdr10plus_tool/archive/refs/tags/${ver}.${ext}
libharfbuzzNFTP   15.2.0       tar.xz    https://github.com/harfbuzz/harfbuzz/releases/download/${ver}/harfbuzz-${ver}.${ext} libpng
xxhash            dev          git       https://github.com/Cyan4973/xxHash.git
fftw              3.3.11       tar.gz    https://fftw.org/fftw-${ver}.${ext}
'
    # ffmpeg --enable that are not added to DEFAULT_ENABLE (WIP)
    BUILDS_CONF+='
libssh            0.11.1       tar.gz    https://github.com/canonical/libssh/archive/refs/tags/libssh-${ver}.${ext} libcrypto
libplacebo        7.351.0      tar.gz    https://github.com/haasn/libplacebo/archive/refs/tags/v${ver}.${ext} glslang,vulkan_loader,glad
'
    # encode deps
    BUILDS_CONF+='
supmover          2.5.2        tar.gz    https://github.com/MonoS/SupMover/archive/refs/tags/v${ver}.${ext}
vs_bestsource     23           tar.gz    https://github.com/vapoursynth/bestsource/archive/refs/tags/R${ver}.${ext} ffmpeg,vapoursynth,xxhash,libnuma
vs_mvtools        29           tar.gz    https://github.com/dubhatervapoursynth/vapoursynth-mvtools/archive/refs/tags/v${ver//29/29_2}.${ext} vapoursynth,fftw
vs_mvutensils     10           tar.gz    https://github.com/myrsloik/mvutensils/archive/refs/tags/v${ver}.${ext} vapoursynth,fftw
'
    # meta build target
    BUILDS_CONF+='
encode            0            git       NULL ffmpeg,libsvtav1_hdr,libopus,vs_bestsource,vs_mvtools,vs_mvutensils,supmover
'

    local supported_builds=()
    unset ver ext url deps extractedDir
    while read -r line; do
        test "${line}" == '' && continue
        IFS=$' \t' read -r build ver ext url deps <<<"${line}"
        supported_builds+=("${build}")

        # padding support
        if [[ ${getBuild} == 'formatted' ]]; then
            longestBuild="$(fb_max "${#build}" "${longestBuild}")"
            longestVer="$(fb_max "${#ver}" "${longestVer}")"
            longestExt="$(fb_max "${#ext}" "${longestExt}")"
        fi

        if [[ ${getBuild} != "${build}" ]]; then
            build=''
            continue
        fi
        break
    done <<<"${BUILDS_CONF}"

    # special arg to print supported builds only
    if [[ ${getBuild} == 'supported' ]]; then
        echo "${supported_builds[@]}"
        return 0
    fi

    if [[ ${getBuild} == 'BUILDS_CONF' ]]; then
        while read -r line; do
            [[ ${line} == '' ]] && continue
            echo ${line}
        done <<<"$(sort <<<"${BUILDS_CONF}")"
        return 0
    fi

    # special arg to print BUILDS_CONF but formatted with spaces
    if [[ ${getBuild} == 'formatted' ]]; then
        echo "local BUILDS_CONF='"
        while read -r line; do
            IFS=$' \t' read -r build ver ext url deps <<<"${line}"
            print_padded "${build}" $((padding + longestBuild))
            print_padded "${ver}" $((padding + longestVer))
            print_padded "${ext}" $((padding + longestExt))
            print_padded "${url}" "${padding}"
            echo " ${deps}"
        done <<<"${BUILDS_CONF}"
        echo "'"
        return 0
    fi

    if [[ ${build} == '' ]]; then
        echo_fail "build ${getBuild} is not supported"
        return 1
    fi

    # url uses ver and extension
    eval "url=\"$url\""
    # set dependencies array
    # ffmpeg dependencies are everything enabled
    if [[ ${build} == 'ffmpeg' ]]; then
        # shellcheck disable=SC2153 disable=SC2206
        deps=(${ENABLE})
    else
        # deps not an array during expansion
        # shellcheck disable=SC2128
        IFS=',' read -r -a deps <<<"${deps}"
    fi
    # set extracted directory
    if [[ ${ext} == 'git' ]]; then
        extractedDir="${BUILD_DIR}/${build}-${ext}-${ver}"
    else
        extractedDir="${BUILD_DIR}/${build}-v${ver}"
    fi

    local basename="$(bash_basename "${extractedDir}")"
    download="${DL_DIR}/${basename}"

    if [[ -n ${getBuildValue} ]]; then
        declare -n value=${getBuildValue}
        echo "${value}"
    fi

    return 0
}

download_release() {
    [[ ${build} == 'encode' ]] && return 0

    local basename="$(bash_basename "${extractedDir}")"

    # remove other versions of a download
    for alreadyDownloaded in "${DL_DIR}/${build}-"*; do
        if line_contains "${alreadyDownloaded}" "${basename}"; then
            continue
        fi
        if [[ ! -d ${alreadyDownloaded} && ! -f ${alreadyDownloaded} ]]; then
            continue
        fi
        echo_warn "removing wrong version: ${alreadyDownloaded}"
        rm -rf "${alreadyDownloaded}"
    done
    # remove other versions of a build
    for alreadyBuilt in "${BUILD_DIR}/${build}-"*; do
        if line_contains "${alreadyBuilt}" "${basename}"; then
            continue
        fi
        test -d "${alreadyBuilt}" || continue
        echo_warn "removing wrong version: ${alreadyBuilt}"
        rm -rf "${alreadyBuilt}"
    done

    # enabling a clean build
    if [[ ${CLEAN} == 'ON' ]]; then
        DO_CLEAN="rm -rf"
    else
        DO_CLEAN='void'
    fi

    # create new build dir for clean builds
    test -d "${extractedDir}" &&
        { ${DO_CLEAN} "${extractedDir}" || return 1; }

    if test "${ext}" != "git"; then
        wgetOut="${download}.${ext}"

        # download archive if not present
        if ! test -f "${wgetOut}"; then
            echo_info "downloading ${build} version ${ver}"
            for try in {1..5}; do
                echo_if_fail wget "${url}" -O "${wgetOut}" && break
                echo_warn "try ${try} failed, retrying..."
                sleep "${try}"
            done
        fi

        # create new build directory
        test -d "${extractedDir}" ||
            {
                mkdir "${extractedDir}"
                tar -xf "${wgetOut}" \
                    --strip-components=1 \
                    --no-same-permissions \
                    -C "${extractedDir}" || { rm "${wgetOut}" && return 1; }
            }
    else
        # for git downloads
        test -d "${download}" ||
            git clone \
                --branch "${ver}" \
                --depth 1 \
                --recursive "${url}" "${download}" || return 1
        (
            cd "${download}" || exit 1
            local localHEAD remoteHEAD
            localHEAD="$(git rev-parse HEAD)"
            remoteHEAD="$(get_remote_head "${url}" "${build}" "${ver}")"
            if [[ ${localHEAD} != "${remoteHEAD}" ]]; then
                git stash
                git pull --ff-only
                git submodule update --init --recursive
            fi
            localHEAD="$(git rev-parse HEAD)"
            if [[ ${localHEAD} != "${remoteHEAD}" ]]; then
                echo_warn "local HEAD (${localHEAD})"
                echo_warn "remote HEAD (${remoteHEAD})"
                echo_exit "could not update git for ${build}"
            fi
        ) || return 1

        # create new build directory
        test -d "${extractedDir}" ||
            cp -R "${download}" "${extractedDir}" || return 1
    fi

    # check if the build has dependencies that need downloading
    (
        cd "${extractedDir}" || return 1

        if [[ -f meson.build ]]; then
            if grep -q subproject meson.build || [[ -d subprojects ]]; then
                echo_if_fail meson subprojects download || return 1
            fi
        else
            # early return, no changes
            return 0
        fi

        if test "${ext}" != "git"; then
            tar -cf "${wgetOut}" .
        else
            rsync -a . "${download}"
        fi
    )
}

FB_FUNC_NAMES+=('download_all_releases')
# shellcheck disable=SC2034
FB_FUNC_DESCS['download_all_releases']='download all supported releases'
# shellcheck disable=SC2034
FB_FUNC_COMPLETION['download_all_releases']="$(get_build_conf supported)"
download_all_releases() {
    local builds
    builds=($(get_build_conf supported)) || return 1

    for build in "${builds[@]}"; do
        get_build_conf "${build}" || return 1
        download_release "${build}" || return 1
    done
}

# given a build, topologically sort
# a build and its dependencies
# to minimize rebuilds
_generate_build_order() (
    local build="$1"
    local depMap=("${build} ${build}")
    get_build_conf "${build}" || return 1
    for dep in "${deps[@]}"; do
        _generate_build_order "${dep}" || return 1
        depMap+=("${dep} ${build}")
    done
    printf '%s\n' "${depMap[@]}"
)
generate_build_order() {
    local build="$1"
    local order
    while read -r line; do
        order+="${line} "
    done <<<"$(_generate_build_order "${build}" | tsort)"
    # remove self-inclusive build from order list
    echo "${order// ${build}/}"
}

FB_FUNC_NAMES+=('do_build')
# shellcheck disable=SC2034
FB_FUNC_DESCS['do_build']='build a specific project'
# shellcheck disable=SC2034
FB_FUNC_COMPLETION['do_build']="$(get_build_conf supported)"
do_build() {
    local build="${1:-''}"
    get_build_conf "${build}" || return 1

    set_compile_opts || return 1

    # set BUILD_ORDER only if unset
    # this recursive function needs to be able
    # to control its callstack to minimize re-calls
    if [[ ${BUILD_ORDER} == '' ]]; then
        BUILD_ORDER="$(generate_build_order "${build}")" || return 1
        for b in ${BUILD_ORDER}; do
            test "${b}" == "${build}" && continue
            do_build "${b}" || return 1
        done
        unset BUILD_ORDER
    fi

    # encode meta target has no build
    [[ ${build} == 'encode' ]] && return 0

    get_build_conf "${build}" || return 1

    # save the metadata for a build to skip re-building identical builds
    local oldMetadataFile="${TMP_DIR}/${build}-old-metadata"
    local newMetadataFile="${TMP_DIR}/${build}-new-metadata"
    local ffmpegOldMetadataFile="${TMP_DIR}/ffmpeg-old-metadata"

    # add build function, version, url, and top-level env to metadata
    {
        local buildFunction="$(type "build_${build}")"
        # include meta builds
        for token in ${buildFunction}; do
            if [[ ${token} == "meta_"*"_build" ]]; then
                type "${token}"
            fi
        done
        echo "${buildFunction}"
        echo "ver: ${ver}"
        echo "url: ${url}"
        echo "LOCAL_PREFIX: ${LOCAL_PREFIX}"
        for patch in "${PATCHES_DIR}/${build}"/*.patch; do
            test -f "${patch}" || continue
            echo -e "patch:${patch}\n$(<"${patch}")"
        done
        COLOR=OFF SHOW_SINGLE=true dump_arr "${BUILD_ENV_NAMES[@]}"
    } >"${newMetadataFile}"

    # only ffmpeg cares about ENABLE and has special function
    if [[ ${build} == 'ffmpeg' ]]; then
        # shellcheck disable=SC2153
        echo "ENABLE=${ENABLE}" >>"${newMetadataFile}"
        type add_project_versioning_to_ffmpeg >>"${newMetadataFile}"
    fi

    # rebuild if new metadata is different
    local newMetadata="$(<"${newMetadataFile}")"
    local oldMetadata=''
    test -f "${oldMetadataFile}" && oldMetadata="$(<"${oldMetadataFile}")"
    if [[ ${oldMetadata} != "${newMetadata}" || -n ${REQUIRES_REBUILD} ]]; then
        # prepare build
        download_release || return 1
        pushd "${extractedDir}" >/dev/null || return 1
        # check for any patches
        for patch in "${PATCHES_DIR}/${build}"/*.patch; do
            test -f "${patch}" || continue
            echo_if_fail patch -p1 -i "${patch}" || return 1
        done

        echo_info -n "building ${build} ${ver} "
        # build in background
        local timeBefore=${EPOCHSECONDS}
        spinner start
        LOGNAME="${build}" echo_if_fail "build_${build}"
        local retval=$?
        spinner stop

        popd >/dev/null || return 1
        test ${retval} -eq 0 || return ${retval}
        echo_pass "built ${build} in $((EPOCHSECONDS - timeBefore)) seconds"

        # set new to old for later builds
        cp "${newMetadataFile}" "${oldMetadataFile}"

        # force ffmpeg to rebuild since one of the libraries has changed
        if [[ ${build} != 'ffmpeg' && -f ${ffmpegOldMetadataFile} ]]; then
            rm "${ffmpegOldMetadataFile}"
        fi
        # indicate that build chain will require rebuild
        REQUIRES_REBUILD=1
    else
        echo_info "re-using identical previous build for ${build} ${ver}"
    fi
}

FB_FUNC_NAMES+=('build')
# shellcheck disable=SC2034
FB_FUNC_DESCS['build']='build ffmpeg with the desired configuration'
build() {
    # if PGO is enabled, build will call build
    # only want to recursively build on the first run
    if [[ ${PGO} == 'ON' && ${PGO_RUN} != 'generate' ]]; then
        PGO_RUN='generate' build || return 1
        # will need to reset compile opts
        unset FB_COMPILE_OPTS_SET
    fi

    set_compile_opts || return 1

    do_build encode || return 1

    # early return on PGO generate run
    if [[ ${PGO} == 'ON' && ${PGO_RUN} == 'generate' ]]; then
        PATH="${BINDIR}:${PATH}" gen_profdata
        return $?
    fi

    local ffmpegBin="${BINDIR}/ffmpeg"
    # run ffmpeg to show completion
    "${ffmpegBin}" -version || return 1

    # suggestion for path
    hash -r
    local ffmpeg="$(command -v ffmpeg 2>/dev/null)"
    if [[ ${ffmpeg} != "${ffmpegBin}" ]]; then
        echo
        echo_warn "ffmpeg in PATH (${ffmpeg}) is not the built one (${ffmpegBin})"
        local homeAwareBin="${BINDIR//${HOME}/\$HOME}"
        echo_info "consider adding ${homeAwareBin} to \$PATH"
        echo "echo 'export PATH=\"${homeAwareBin}:\$PATH\"' >> ~/.bashrc"
    fi

    package || return 1

    return 0
}

# make sure the sysroot has the appropriate library type
# darwin will always link dynamically if a dylib is present
# so they must be remove for static builds
sanitize_sysroot_libs() {
    # do nothing for windows
    if is_windows; then return; fi

    local libs=("$@")

    if [[ -z ${USE_LIB_SUFF} || -z ${DEL_LIB_SUFF} ]]; then
        echo_fail "{USE,DEL}_LIB_SUFF not defined"
        return 1
    fi

    for lib in "${libs[@]}"; do
        local libPath="${LIBDIR}/${lib}"
        local foundLib=false

        for useLib in "${libPath}"*"${USE_LIB_SUFF}"; do
            test -f "${useLib}" || continue
            foundLib=true
            # darwin sometimes fails to set rpath correctly
            if is_darwin && [[ ${STATIC} == 'OFF' ]]; then
                install_name_tool \
                    -id "${useLib}" \
                    "${useLib}" || return 1
            fi
        done

        if [[ ${foundLib} == false ]]; then
            echo_fail "could not find ${libPath}*${USE_LIB_SUFF}, something is wrong"
            return 1
        fi

        ${SUDO_MODIFY} rm "${libPath}"*".${DEL_LIB_SUFF}"*
    done

    return 0
}

# cargo cinstall destdir prepends with entire prefix
# this breaks windows with msys path augmentation
# so recurse into directories until PREFIX sysroot
# also windows via msys path resolution breaks sometimes
# for PREFIX installs (C:/ instead of /c/)
install_local_destdir() (
    local destdir="$1"
    test "${destdir}" == '' && return 1
    cd "${destdir}" || return 1
    local sysrootDir="$(bash_basename "${PREFIX}")"
    while ! test -d "${sysrootDir}"; do
        cd ./* || return 1
    done
    # final cd
    cd "${sysrootDir}" || return 1
    ${SUDO_MODIFY} cp -r ./* "${PREFIX}/"
)

del_pkgconfig_gcc_s() {
    # HACK PATCH
    # remove '-lgcc_s' from pkgconfig for static builds
    if [[ ${STATIC} == 'ON' ]]; then
        local fname="$1"
        local cfg="${PKG_CONFIG_PATH}/${fname}"
        local newCfg="${TMP_DIR}/${fname}"
        test -f "${cfg}" || return 1
        local del='-lgcc_s'

        test -f "${newCfg}" && rm "${newCfg}"
        while read -r line; do
            if line_contains "${line}" "${del}"; then
                line="${line//${del} /}"
            fi
            echo "${line}" >>"${newCfg}"
        done <"${cfg}"
        # overwrite the pkgconfig
        ${SUDO_MODIFY} cp "${newCfg}" "${cfg}"
    fi
}

### RUST ###
meta_cargoc_build() {
    local destdir="${PWD}/fb-local-install"
    # let rust handle its own lto/pgo
    local newCflags="${CFLAGS//${LTO_FLAG}/}"
    newCflags="${newCflags//${PGO_FLAG}/}"

    # detect host and set appropriate linker
    read -r _ host <<<"$(rustc -vV | grep 'host: ')"
    host="${host//-/_}"
    eval "export CARGO_TARGET_${host^^}_LINKER=${CC}"

    CFLAGS="${newCflags}" cargo cinstall \
        --destdir "${destdir}" \
        "${CARGO_CINSTALL_FLAGS[@]}" || return 1
    install_local_destdir "${destdir}" || return 1
}

build_hdr10plus_tool() {
    # build libhdr10plus
    cd hdr10plus || return 1
    meta_cargoc_build || return 1
    sanitize_sysroot_libs libhdr10plus-rs || return 1
}

build_dovi_tool() {
    # build libdovi
    cd dolby_vision || return 1
    meta_cargoc_build || return 1
    sanitize_sysroot_libs libdovi || return 1
}

build_librav1e() {
    meta_cargoc_build || return 1
    sanitize_sysroot_libs librav1e || return 1
    del_pkgconfig_gcc_s rav1e.pc || return 1
}

### CMAKE ###
meta_cmake_devtool_build() (
    local addFlags=("$@")

    # clean build environment
    unset "${BUILD_ENV_NAMES[@]}"

    # intentional subshell variable override
    # shellcheck disable=SC2030
    CMAKE_FLAGS=(
        "-DCMAKE_INSTALL_PREFIX=${LOCAL_PREFIX}"
        "-DCMAKE_INSTALL_LIBDIR=lib"
        "-DCMAKE_BUILD_TYPE=Release"
        "-DCMAKE_C_COMPILER_LAUNCHER=ccache"
        "-DCMAKE_CXX_COMPILER_LAUNCHER=ccache"
        "-DCMAKE_VERBOSE_MAKEFILE=ON"
        "-G" "Ninja"
        "-DENABLE_STATIC=ON"
        "-DENABLE_SHARED=OFF"
        "-DBUILD_SHARED_LIBS=OFF"
    )

    meta_cmake_build \
        "${addFlags[@]}" || return 1
)

meta_cmake_build() {
    local addFlags=("$@")
    # configure
    cmake \
        -B fb-build \
        "${CMAKE_FLAGS[@]}" \
        "${addFlags[@]}" || return 1
    # build
    cmake \
        --build fb-build \
        --config Release \
        -j "${JOBS}" || return 1
    # install
    ${SUDO_MODIFY} cmake \
        --install fb-build || return 1
}

build_cpuinfo() {
    meta_cmake_build \
        -DCPUINFO_LIBRARY_TYPE="${BUILD_TYPE}" \
        -DCPUINFO_RUNTIME_TYPE="${BUILD_TYPE}" \
        -DCPUINFO_BUILD_UNIT_TESTS=OFF \
        -DCPUINFO_BUILD_MOCK_TESTS=OFF \
        -DCPUINFO_BUILD_BENCHMARKS=OFF \
        -DCPUINFO_LOG_TO_STDIO=ON \
        -DUSE_SYSTEM_LIBS=ON || return 1
    sanitize_sysroot_libs libcpuinfo || return 1
}

build_libsvtav1_ess() {
    build_libsvtav1_psy
}

build_libsvtav1_hdr() {
    build_libsvtav1_psy
}

build_libsvtav1_psy() {
    build_libsvtav1 \
        -DLIBDOVI_FOUND=1 \
        -DLIBHDR10PLUS_RS_FOUND=1
}

build_libsvtav1() {
    local enable512='OFF'
    [[ ${HOSTTYPE} == 'x86_64' ]] && enable512='ON'

    meta_cmake_build \
        -DSVT_AV1_LTO=OFF \
        -DENABLE_AVX512=${enable512} \
        -DCOVERAGE=OFF "$@" || return 1
    sanitize_sysroot_libs libSvtAv1Enc || return 1
}

build_libaom() {
    meta_cmake_build \
        -DENABLE_TESTS=OFF || return 1
    sanitize_sysroot_libs libaom || return 1
}

build_libopus() {
    meta_cmake_build || return 1
    sanitize_sysroot_libs libopus || return 1
}

build_libvorbis() {
    local modPath
    if ! using_cmake3; then
        modPath="${LOCAL_PREFIX}/bin:"
    fi

    PATH="${modPath}${PATH}" meta_cmake_build || return 1
    sanitize_sysroot_libs \
        libvorbis libvorbisenc libvorbisfile || return 1
}

build_libogg() {
    meta_cmake_build || return 1
    sanitize_sysroot_libs libogg || return 1
}

build_libwebp() {
    if is_android; then
        replace_line CMakeLists.txt \
            "if(ANDROID)" \
            "if(FALSE)\n"
    fi

    meta_cmake_build \
        -DWEBP_BUILD_ANIM_UTILS=OFF \
        -DWEBP_BUILD_CWEBP=OFF \
        -DWEBP_BUILD_DWEBP=OFF \
        -DWEBP_BUILD_VWEBP=OFF \
        -DWEBP_BUILD_GIF2WEBP=OFF \
        -DWEBP_BUILD_IMG2WEBP=OFF \
        -DWEBP_BUILD_WEBPINFO=OFF \
        -DWEBP_BUILD_WEBPMUX=OFF \
        -DWEBP_BUILD_EXTRAS=OFF || return 1
    sanitize_sysroot_libs libwebp libsharpyuv || return 1
}

build_libjpeg() {
    meta_cmake_build || return 1
    sanitize_sysroot_libs libjpeg libturbojpeg || return 1
}

build_libpng() {
    meta_cmake_build \
        -DZLIB_ROOT="${PREFIX}" \
        -DPNG_TESTS=OFF \
        -DPNG_TOOLS=OFF || return 1
    sanitize_sysroot_libs libpng || return 1
}

build_libdeflate() {
    meta_cmake_build \
        -DLIBDEFLATE_BUILD_GZIP=OFF || return 1
    sanitize_sysroot_libs libdeflate || return 1
}

build_zstd() {
    meta_cmake_build \
        -S build/cmake || return 1
    sanitize_sysroot_libs libzstd || return 1
}

build_zlib() {
    meta_cmake_build \
        -DZLIB_BUILD_EXAMPLES=OFF || return 1
    sanitize_sysroot_libs libz || return 1
}

build_glslang() {
    meta_cmake_build \
        -DALLOW_EXTERNAL_SPIRV_TOOLS=ON || return 1
    sanitize_sysroot_libs libglslang || return 1
}

build_spirv_tools() {
    meta_cmake_build \
        -DSPIRV-Headers_SOURCE_DIR="${PREFIX}" \
        -DSPIRV_WERROR=OFF \
        -DSPIRV_SKIP_TESTS=ON || return 1
}

build_spirv_headers() {
    meta_cmake_build || return 1
}

build_libopenjpeg() {
    meta_cmake_build || return 1
    sanitize_sysroot_libs libopenjp2 || return 1
}

build_libyuv() {
    meta_cmake_build \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5 || return 1
    sanitize_sysroot_libs libyuv || return 1
}

build_libavif() {
    local flags=()
    is_linux && flags+=("-DCMAKE_EXE_LINKER_FLAGS=${LDFLAGS_ARR[*]} -static")

    meta_cmake_build \
        -DAVIF_LIBXML2=ON \
        -DAVIF_LIBXML2=SYSTEM \
        -DAVIF_CODEC_SVT=ON \
        -DAVIF_CODEC_SVT=SYSTEM \
        -DAVIF_CODEC_DAV1D=ON \
        -DAVIF_CODEC_DAV1D=SYSTEM \
        -DAVIF_BUILD_APPS=ON \
        "${flags[@]}" || return 1
    sanitize_sysroot_libs libavif || return 1
}

build_libtiff() {
    meta_cmake_build \
        -Dtiff-tools=OFF \
        -Dtiff-tests=OFF \
        -Dtiff-contrib=OFF || return 1
    sanitize_sysroot_libs libtiff || return 1
}

build_supmover() (
    # clean build environment
    unset "${BUILD_ENV_NAMES[@]}"

    # manual install to sysroot
    make || return 1
    cp supmover "${LOCAL_PREFIX}/bin/supmover" || return 1
)

build_xxhash() {
    meta_cmake_build \
        -S build/cmake || return 1
    sanitize_sysroot_libs libxxhash || return 1
}

build_cmake3() (
    # don't need to rebuild if already using cmake3
    if using_cmake3; then
        return 0
    fi

    # don't need to rebuild if already built
    if PATH="${LOCAL_PREFIX}/bin:${PATH}" using_cmake3; then
        return 0
    fi

    local flags=()
    if is_android; then
        flags+=(
            "-DCMAKE_USE_SYSTEM_LIBUV=ON"
            "-DCMAKE_USE_SYSTEM_LIBARCHIVE=ON"
        )
    fi

    meta_cmake_devtool_build \
        "${flags[@]}" || return 1
)

build_mold() {
    # don't need to rebuild if already built
    if PATH="${LOCAL_PREFIX}/bin:${PATH}" has_cmd mold; then
        return 0
    fi

    meta_cmake_devtool_build || return 1
}

build_libx265() {
    local modPath
    if ! using_cmake3; then
        modPath="${LOCAL_PREFIX}/bin:"
    fi

    PATH="${modPath}${PATH}" meta_cmake_build \
        -DHIGH_BIT_DEPTH=ON \
        -DENABLE_HDR10_PLUS=OFF \
        -S source || return 1
    sanitize_sysroot_libs libx265 || return 1
    del_pkgconfig_gcc_s x265.pc || return 1
}

build_brotli() {
    meta_cmake_build || return 1
    sanitize_sysroot_libs \
        libbrotlicommon libbrotlidec libbrotlienc || return 1
}

build_libxml2() {
    meta_cmake_build || return 1
    sanitize_sysroot_libs libxml2 || return 1
}

build_xz() {
    meta_cmake_build || return 1
    sanitize_sysroot_libs liblzma || return 1
}

build_expat() {
    meta_cmake_build \
        -DEXPAT_BUILD_DOCS=OFF || return 1
    sanitize_sysroot_libs libexpat || return 1
}

build_libsnappy() {
    local modCxx
    modCxx="$(get_cmake_flag CMAKE_CXX_FLAGS "${CMAKE_FLAGS[@]}")" || return 1
    if [[ ${PGO} == 'ON' ]]; then
        # libsnappy fails PGO for some reason
        modCxx+=" -Wno-backend-plugin"
    fi

    meta_cmake_build \
        -DCMAKE_CXX_FLAGS="${modCxx}" \
        -DSNAPPY_BUILD_TESTS=OFF \
        -DSNAPPY_BUILD_BENCHMARKS=OFF || return 1
    sanitize_sysroot_libs libsnappy || return 1
}

build_libssh() {
    meta_cmake_build || return 1
    sanitize_sysroot_libs libssh || return 1
}

build_libjxl() {
    # jxl headers interfere with this build
    recreate_dir "${INCDIR}/jxl" || return 1

    meta_cmake_build \
        -DJPEGXL_ENABLE_JNI=OFF \
        -DJPEGXL_FORCE_SYSTEM_BROTLI=ON \
        -DJPEGXL_BUNDLE_LIBPNG=OFF || return 1

    local libs=(
        libjxl
        libjxl_cms
        libjxl_threads
    )
    if [[ ${STATIC} == ON ]]; then
        libs+=(libjxl_extras_codec)
    fi
    sanitize_sysroot_libs "${libs[@]}" || return 1
}

### MESON ###
meta_meson_build() {
    local addFlags=("$@")

    meson setup \
        "${MESON_FLAGS[@]}" \
        "${addFlags[@]}" \
        . fb-build || return 1
    meson compile \
        -C fb-build \
        -j "${JOBS}" || return 1
    ${SUDO_MODIFY} meson install \
        -C fb-build || return 1
}

build_libdav1d() {
    local enableAsm=true
    # arm64 will fail the build at 0 optimization
    if [[ "${HOSTTYPE}:${OPT}" == "aarch64:0" ]]; then
        enableAsm=false
    fi
    meta_meson_build \
        -D enable_asm=${enableAsm} || return 1
    sanitize_sysroot_libs libdav1d || return 1
}

build_libplacebo() {
    # copy downloaded glad release as "submodule"
    (
        installDir="${PWD}/3rdparty/glad"
        get_build_conf glad || exit 1
        CLEAN=OFF download_release || exit 1
        cd "${extractedDir}" || exit 1
        cp -r ./* "${installDir}"
    ) || return 1

    meta_meson_build \
        -D tests=false \
        -D demos=false || return 1
    sanitize_sysroot_libs libplacebo || return 1
}

build_libvmaf() {
    # TODO: https://github.com/Netflix/vmaf/pull/1617
    replace_file_string \
        'libvmaf/src/svm.cpp' \
        'swap(' \
        'svm_swap(' || return 1

    cd libvmaf || return 1
    virtualenv .venv
    (
        source .venv/bin/activate
        meta_meson_build \
            -D enable_float=true || exit 1
    ) || return 1
    sanitize_sysroot_libs libvmaf || return 1

    # HACK PATCH
    # add '-lstdc++' to pkgconfig for static builds
    if [[ ${STATIC} == 'ON' ]]; then
        local fname='libvmaf.pc'
        local cfg="${PKG_CONFIG_PATH}/${fname}"
        local newCfg="${TMP_DIR}/${fname}"
        test -f "${cfg}" || return 1
        local search='Libs: '

        test -f "${newCfg}" && rm "${newCfg}"
        while read -r line; do
            if line_contains "${line}" "${search}"; then
                line+=" -lstdc++"
            fi
            echo "${line}" >>"${newCfg}"
        done <"${cfg}"
        # overwrite the pkgconfig
        ${SUDO_MODIFY} cp "${newCfg}" "${cfg}"
    fi
}

build_libfreetype() {
    meta_meson_build \
        -D tests=disabled || return 1
    sanitize_sysroot_libs libfreetype || return 1
}

build_bzip() {
    meta_meson_build || return 1
    sanitize_sysroot_libs libbz2 || return 1
}

build_libfontconfig() {
    meta_meson_build \
        -D doc=disabled \
        -D cache-build=disabled \
        -D tests-external-fonts=disabled || return 1
    sanitize_sysroot_libs libfontconfig || return 1
}

# harfbuzz No FreeType
build_libharfbuzzNFTP() {
    build_libharfbuzz \
        -D freetype=disabled
}

build_libharfbuzz() {
    local addFlags=("$@")

    meta_meson_build "${addFlags[@]}" \
        -D glib=disabled \
        -D docs=disabled \
        -D tests=disabled \
        -D utilities=disabled \
        -D doc_tests=false || return 1
    sanitize_sysroot_libs libharfbuzz || return 1
}

build_libfribidi() {
    meta_meson_build \
        -D tests=false || return 1
    sanitize_sysroot_libs libfribidi || return 1
}

build_lcms2() {
    meta_meson_build || return 1
    sanitize_sysroot_libs liblcms2 || return 1
}

build_libbluray() {
    meta_meson_build \
        -D enable_tools=false || return 1
    sanitize_sysroot_libs libbluray || return 1
}

### PYTHON ###
meta_python_build() {
    local addFlags=("$@")
    pip3 wheel \
        --wheel-dir dist \
        --no-deps \
        --no-cache-dir \
        --no-build-isolation \
        .

    pip3 install \
        --ignore-installed \
        --prefix "${PREFIX}" \
        --no-deps \
        --no-index \
        --find-links dist \
        "${addFlags[@]}"
}

meta_pipx_inject_build() {
    local environment="$1"
    shift
    local dependencies=("$@")

    local modLDFLAGS=''
    if ! is_darwin; then
        modLDFLAGS='-Wl,--exclude-libs,ALL'
    fi

    local venvBinDir
    venvBinDir="$(get_pipx_venv_path "${environment}")/bin" || return 1

    PATH="${venvBinDir}:${PATH}" \
        CXXFLAGS="${CXXFLAGS} -include exception" \
        LDFLAGS="${LDFLAGS} ${modLDFLAGS}" \
        "${venvBinDir}/python" -m pip install \
        --no-deps \
        --no-binary :all: \
        --no-cache-dir \
        --no-build-isolation \
        "${PWD}"
}

build_glad() {
    true
}

build_vapoursynth() {
    CXXFLAGS="${CXXFLAGS} -include exception" \
        pipx install \
        --force \
        . || return 1

    # add plugin build dependencies
    pipx inject --force vapoursynth \
        meson-python \
        wheel \
        setuptools \
        cython || return 1

    local installDir
    installDir="$(get_pipx_pkg_path vapoursynth)"
    ensure_dir "${INCDIR}/vapoursynth"

    ${SUDO_MODIFY} cp \
        "${installDir}/include/"*.h \
        "${INCDIR}/vapoursynth/" || return 1
}

build_vs_bestsource() {
    meta_pipx_inject_build \
        vapoursynth \
        vapoursynth-bestsource=="${ver}.0"
}

build_vs_mvtools() {
    meta_pipx_inject_build \
        vapoursynth \
        vapoursynth-mvtools=="${ver}"
}

build_vs_mvutensils() {
    meta_pipx_inject_build \
        vapoursynth \
        vapoursynth-mvutensils=="${ver}"
}

### AUTOTOOLS ###
meta_configure_build() {
    local addFlags=("$@")
    local configureFlags=()
    # backup global variable for re-setting
    # after build is complete
    local cflagsBackup="${CFLAGS}"
    local ldflagsBackup="${LDFLAGS}"

    # some builds break with LTO
    if [[ ${LTO} == 'OFF' ]]; then
        for flag in "${CONFIGURE_FLAGS[@]}"; do
            test "${flag}" == '--enable-lto' && continue
            configureFlags+=("${flag}")
        done
        CFLAGS="${CFLAGS//${LTO_FLAG}/}"
        LDFLAGS="${LDFLAGS//${LTO_FLAG}/}"
    else
        configureFlags+=("${CONFIGURE_FLAGS[@]}")
    fi

    # configure
    ./configure \
        "${configureFlags[@]}" \
        "${addFlags[@]}" || return 1
    # build
    for target in ${MAKE_TARGETS}; do
        ccache make -j"${JOBS}" "${target}"
    done
    ccache make -j"${JOBS}" || return 1
    # install
    local destdir="${PWD}/fb-local-install"
    make -j"${JOBS}" DESTDIR="${destdir}" install || return 1
    install_local_destdir "${destdir}" || return 1

    # reset global variables
    CFLAGS="${cflagsBackup}"
    LDFLAGS="${ldflagsBackup}"
}

build_libvpx() {
    # remove preprocessor flags to not break the build
    # when including old pre-built headers
    STRIP=true CFLAGS="${CFLAGS//${CPPFLAGS}/}" meta_configure_build \
        --disable-examples \
        --disable-tools \
        --disable-docs \
        --disable-unit-tests \
        --disable-decode-perf-tests \
        --disable-encode-perf-tests \
        --enable-vp8 \
        --enable-vp9 \
        --enable-vp9-highbitdepth \
        --enable-better-hw-compatibility \
        --enable-runtime-cpu-detect \
        --enable-webm-io \
        --enable-libyuv || return 1
    sanitize_sysroot_libs libvpx || return 1
}

build_libx264() {
    # libx264 breaks with LTO
    LTO=OFF meta_configure_build \
        --disable-cli \
        --disable-avs \
        --disable-swscale \
        --disable-lavf \
        --disable-ffms \
        --disable-gpac || return 1
    sanitize_sysroot_libs libx264 || return 1
}

build_libmp3lame() {
    meta_configure_build \
        --enable-nasm \
        --disable-frontend \
        --disable-decoder || return 1
    sanitize_sysroot_libs libmp3lame || return 1
}

build_libnuma() {
    if ! is_linux; then return 0; fi

    ./autogen.sh || return 1
    meta_configure_build || return 1
    sanitize_sysroot_libs libnuma || return 1
}

build_libunibreak() {
    meta_configure_build || return 1
    sanitize_sysroot_libs libunibreak || return 1
}

build_libass() {
    meta_configure_build || return 1
    sanitize_sysroot_libs libass || return 1
}

build_fftw() {
    meta_configure_build \
        --enable-float \
        --disable-fortran \
        --disable-doc || return 1
    sanitize_sysroot_libs libfftw || return 1
}

build_libcrypto() {
    local cryptoFlags=()
    if [[ ${STATIC} == 'OFF' ]]; then
        cryptoFlags+=(no-shared)
    fi

    cryptoFlags+=(
        enable-{brotli,zlib,zstd}
        --with-{brotli,zlib,zstd}-include="${INCDIR}"
        --with-{brotli,zlib,zstd}-lib="${LIBDIR}"
    )

    cp Configure configure
    (
        unset CONFIGURE_FLAGS
        meta_configure_build \
            --prefix="${PREFIX}" \
            --libdir=lib \
            "${cryptoFlags[@]}"
    ) || return 1
    sanitize_sysroot_libs libcrypto libssl || return 1
}

add_project_versioning_to_ffmpeg() {
    # embed this project's enables/versions
    # into ffmpeg with FFMPEG_BUILDER_INFO
    local FFMPEG_BUILDER_INFO=(
        '' # pad with empty line
        "ffmpeg-builder=$(git -C "${REPO_DIR}" rev-parse HEAD)"
    )
    for build in ${ENABLE} ffmpeg; do
        get_build_conf "${build}" || return 1
        # add build configuration info
        FFMPEG_BUILDER_INFO+=("${build}=${ver}")
    done

    local fname='opt_common.c'
    local optFile="fftools/${fname}"
    if [[ ! -f ${optFile} ]]; then
        echo_fail "could not find ${fname} to add project versioning"
    fi

    local printLibLine='print_all_libs_info(SHOW_VERSION, AV_LOG_INFO);'
    local newPrintLibLine="${printLibLine} "
    newPrintLibLine+="$(printf 'av_log(NULL, AV_LOG_INFO, "%s\\\\n"); ' "${FFMPEG_BUILDER_INFO[@]}")"
    replace_line "${optFile}" "${printLibLine}" "${newPrintLibLine}" || return 1

    return 0
}
build_ffmpeg() {
    add_project_versioning_to_ffmpeg || return 1

    # libsvtav1* name change
    for enable in ${ENABLE}; do
        if line_starts_with "${enable}" libsvtav1; then
            enable=libsvtav1
        fi
        CONFIGURE_FLAGS+=("--enable-${enable}")
    done

    local ffmpegFlags=(
        "--enable-gpl"
        "--enable-version3"
        "--disable-htmlpages"
        "--disable-podpages"
        "--disable-txtpages"
        "--disable-ffplay"
        "--disable-autodetect"
        "--extra-version=${ver}"
        "--enable-runtime-cpudetect"
        "${FFMPEG_EXTRA_FLAGS[@]}"
    )

    # ffmpeg build takes the most ram and can fail
    # on low ram systems. serialize the make targets to
    # avoid OOM/termination
    local MAKE_TARGETS ram
    ram="$(print_total_ram)"
    if [[ ${ram} -le 8 ]]; then
        local JOBS=$((JOBS / 2))
        MAKE_TARGETS='ffprobe_g ffmpeg_g'
    fi

    meta_configure_build \
        "${ffmpegFlags[@]}" || return 1
    ${SUDO_MODIFY} cp ff*_g "${BINDIR}"
    sanitize_sysroot_libs \
        libavcodec libavdevice libavfilter libswscale \
        libavformat libavutil libswresample || return 1
}
