# job = script rerun, -job <function> [args]
$ARGV = @($args | ForEach-Object { $_ -join ',' })
$job = if ($ARGV.Count -ge 2 -and $ARGV[0] -ceq '-job') { $ARGV[1] } else { '' }

# windows has pwsh 5.1; parse there; get 7 and start over
if ($PSVersionTable.PSVersion -lt [version]'7.4') {
    if ($PSVersionTable.PSEdition -eq 'Core') {
        Write-Host 'You need PowerShell 7.4+.'
        exit 1
    }
    # 7 comes as an msix; no fixed folder; its pwsh is an alias next to winget's
    if (!(Get-Command pwsh -ErrorAction Ignore)) { winget install -e --id Microsoft.PowerShell --accept-source-agreements --accept-package-agreements }
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @ARGV
    exit $LASTEXITCODE
}

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-StrictMode -Version Latest

function has_nvidia { [bool](Get-CimInstance Win32_VideoController | Where-Object PNPDeviceID -like 'PCI\VEN_10DE*') }
function main_gpu {
    Get-CimInstance Win32_VideoController | Where-Object PNPDeviceID -like 'PCI\*' | Sort-Object {
        ((Get-PnpDeviceProperty -InstanceId $_.PNPDeviceID -KeyName DEVPKEY_Device_BusNumber).Data - 1) -band 0xFFFF
    } | Select-Object -First 1 -ExpandProperty PNPDeviceID
}

# self-contained; nothing installed, registered or taken from the machine
# name = url ({0}: version; newest that has file), folder of exes, zip entries to take, [version when nothing lists it]
$TOOLS = [ordered]@{
    zstd         = 'https://github.com/facebook/zstd/releases/download/v{0}/zstd-v{0}-win64.zip', '', '^[^/]+/(.+)$'
    llvm         = 'https://github.com/llvm/llvm-project/releases/download/llvmorg-{0}/clang+llvm-{0}-x86_64-pc-windows-msvc.tar.zst', 'bin'
    nasm         = 'https://www.nasm.us/pub/nasm/releasebuilds/{0}/win64/nasm-{0}-win64.zip', '', '^[^/]+/(.+)$'
    cmake        = 'https://github.com/Kitware/CMake/releases/download/v{0}/cmake-{0}-windows-x86_64.zip', 'bin', '^[^/]+/(.+)$'
    ninja        = 'https://github.com/ninja-build/ninja/releases/download/v{0}/ninja-win.zip', '', '(.+)'
    meson        = 'https://github.com/mesonbuild/meson/releases/download/{0}/meson-{0}-64.msi', 'bin'
    make         = 'https://downloads.sourceforge.net/project/ezwinports/make-{0}-without-guile-w32-bin.zip', 'bin', '(.+)', '4.4.1'
    'pkg-config' = 'https://downloads.sourceforge.net/project/pkgconfiglite/{0}/pkg-config-lite-{0}_bin-win32.zip', 'bin', '^[^/]+/(.+)$', '0.28-1'
    rustup       = 'https://static.rust-lang.org/rustup/archive/{0}/x86_64-pc-windows-msvc/rustup-init.exe', ''
}
$UPDATE = $false
$LLVM_EXES = -split 'clang clang++ lld-link llvm-ar llvm-lib llvm-nm llvm-ranlib llvm-strip llvm-rc llvm-mt llvm-profdata llvm-strings llvm-objcopy llvm-objdump llvm-dlltool llvm-readobj llvm-link opt'

# newest version that has its file from project release feed, folder listing or version file (it's rate limited, no api)
function latest($name) {
    $url, $null, $null, $fixed = $TOOLS[$name]
    if ($fixed) { return $fixed }
    $list = switch -Regex ($url) {
        'github\.com/([^/]+/[^/]+)/releases/download/([^/]+)/' {
            $repo = "https://github.com/$($Matches[1])/releases"
            $tag = [regex]::Escape($Matches[2]).Replace('\{0}', '(\d+(?:\.\d+)+)')
            # one marked latest & recent ones; new release can lack its windows file
            [regex]::Matches("$(curl -fsSIL "${repo}/latest") $(curl -fsSL "${repo}.atom")", "/releases/tag/${tag}(?=[`"\s])").ForEach{ $_.Groups[1].Value }
        }
        'nasm\.us' { [regex]::Matches("$(curl -fsSL ($url -replace '\{0}/.*'))", 'href="(\d+(?:\.\d+)+)/"').ForEach{ $_.Groups[1].Value } }
        'rust-lang\.org' { [regex]::Match("$(curl -fsSL https://static.rust-lang.org/rustup/release-stable.toml)", "(?<!-)version = '([\d.]+)'").Groups[1].Value }
    }
    foreach ($v in $list | Sort-Object { [version]$_ } -Descending -Unique) {
        & { $PSNativeCommandUseErrorActionPreference = $false; curl -fsIL ($url -f $v) > $null }
        if (!$LASTEXITCODE) { return $v }
    }
    throw "${name}: no version found"
}

# zip entries matching $re; each to its first capture below $dest
function unzip($zip, $dest, $re) {
    $z = [IO.Compression.ZipFile]::OpenRead($zip)
    foreach ($e in $z.Entries) {
        if ($e.Name -and $e.FullName -match $re) {
            $out = "${dest}/$($Matches[1])"
            $null = [IO.Directory]::CreateDirectory((Split-Path $out))
            [IO.Compression.ZipFileExtensions]::ExtractToFile($e, $out, $true)
        }
    }
    $z.Dispose()
}

# folder existing is complete & filled as .part & renamed. $new (version) is asked when missing or update
function stage($name, $new, $fill) {
    $dir = "${OPT}/${name}"
    if ((Test-Path $dir) -and !$UPDATE) { return }
    $ver = & $new
    if ((Test-Path $dir) -and (Get-Content "${dir}/.version") -eq $ver) { return }
    loginf b "Fetching ${name} ${ver}"
    Remove-Item -Recurse -Force -ErrorAction Ignore "${dir}.part"
    $null = New-Item -ItemType Directory "${dir}.part"
    & $fill "${dir}.part" $ver
    $ver > "${dir}.part/.version"
    Remove-Item -Recurse -Force -ErrorAction Ignore $dir
    Move-Item "${dir}.part" $dir
}

function install_deps {
    if ((Test-Path "${OPT}/llvm") -and ($LLVM_EXES | Where-Object { !(Test-Path "${OPT}/llvm/bin/${_}.exe") })) { Remove-Item -Recurse -Force "${OPT}/llvm" }
    foreach ($i in $TOOLS.Keys) {
        stage $i { latest $i } {
            param($d, $ver)
            $url, $null, $re, $null = $TOOLS[$i]
            $url = $url -f $ver
            $file = "${d}/$(Split-Path -Leaf $url)"
            curl -fsSL $url -o $file
            switch -Regex ($url) {
                '\.zip$' { unzip $file $d $re }
                # only what the build runs; windows' tar, msys' globs its arguments
                '\.zst$' {
                    $top = (Split-Path -Leaf $url) -replace '\.tar\.zst$'
                    $take = $LLVM_EXES.ForEach{ "${top}/bin/${_}.exe" }
                    zstd -dc --long=30 $file | & "${env:SystemRoot}\System32\tar.exe" -xf - -C $d --strip-components 1 @take "${top}/lib/clang"
                }
                # administrative install; unpacks, installs nothing
                '\.msi$' {
                    $msi = Start-Process msiexec "/a `"$($file.Replace('/', '\'))`" /qn TARGETDIR=`"$("${d}/msi".Replace('/', '\'))`"" -Wait -PassThru
                    if ($msi.ExitCode) { throw "msiexec: $($msi.ExitCode)" }
                    Move-Item (Split-Path (Get-ChildItem -Recurse "${d}/msi" -Filter "${i}.exe")[0].FullName) "${d}/bin"
                    Remove-Item -Recurse -Force -ErrorAction Ignore "${d}/msi"
                }
                '\.exe$' { Move-Item $file "${d}/${i}.exe" }
            }
            Remove-Item -ErrorAction Ignore $file
        }
    }

    # msvc crt & stl, windows sdk; microsoft own archives, what its installer would unpack
    stage msvc {
        curl -fsSL https://aka.ms/vs/18/stable/channel -o "${TMP}/xav_vs"
        $url = ((Get-Content -Raw "${TMP}/xav_vs" | ConvertFrom-Json -AsHashtable).channelItems | Where-Object id -EQ 'Microsoft.VisualStudio.Manifests.VisualStudio').payloads[0].url
        curl -fsSL $url -o "${TMP}/xav_vs"
        $script:VSPKGS = (Get-Content -Raw "${TMP}/xav_vs" | ConvertFrom-Json -AsHashtable).packages
        Remove-Item "${TMP}/xav_vs"
        # the toolset its installer takes as latest; the highest id is a preview
        @(($VSPKGS | Where-Object id -EQ 'Microsoft.VisualCpp.CRT.Headers').dependencies.Keys)[0] -replace '^Microsoft\.VC\.|\.CRT.*'
    } {
        param($d, $ver)
        # store has what names say is uwp only; oldnames, legacy_stdio_definitions
        foreach ($i in 'CRT.Headers.base', 'CRT.x64.Desktop.base', 'CRT.x64.Store.base', 'Tools.HostX64.TargetX64.base', 'Tools.HostX64.TargetX64.Res.base') {
            $id = "Microsoft.VC.${ver}.${i}"
            $url = @(($VSPKGS | Where-Object id -EQ $id).payloads | Where-Object fileName -In "${id}.vsix", "${id}.enu.vsix")[0].url
            curl -fsSL $url -o "${d}/vsix"
            unzip "${d}/vsix" $d '^Contents/VC/Tools/MSVC/[^/]+/(.+)$'
        }
        Remove-Item "${d}/vsix"
    }
    $nuget = 'https://api.nuget.org/v3-flatcontainer/microsoft.windows.sdk.cpp'
    stage winsdk {
        (curl -fsSL "${nuget}/index.json" | ConvertFrom-Json).versions -notmatch '-' | Sort-Object { [version]$_ } | Select-Object -Last 1
    } {
        param($d, $ver)
        curl -fsSL "${nuget}/${ver}/microsoft.windows.sdk.cpp.${ver}.nupkg" -o "${d}/nupkg"
        unzip "${d}/nupkg" "${d}/include" '^c/Include/[^/]+/(.+)$'
        curl -fsSL "${nuget}.x64/${ver}/microsoft.windows.sdk.cpp.x64.${ver}.nupkg" -o "${d}/nupkg"
        unzip "${d}/nupkg" "${d}/lib" '^c/((?:ucrt|um)/x64/.+)$'
        Remove-Item "${d}/nupkg"
    }
}

$BUILD_DIR = "${HOME}/.local/src".Replace('\', '/')
$OPT = "${HOME}/.local/opt".Replace('\', '/')
$null = New-Item -ItemType Directory -Force "${BUILD_DIR}", "${OPT}"
$XAV_DIR = (Split-Path $PSScriptRoot).Replace('\', '/')
$XAV_BIN = "${XAV_DIR}/target/x86_64-pc-windows-msvc/release/xav.exe"
$TMP = "${env:TEMP}".Replace('\', '/')
# "$$" a build func is other process; logs of run carry id of first
if (!$job) { $env:XAV_PID = $PID }

$env:RUSTUP_HOME = "${OPT}/rust/rustup".Replace('/', '\')
$env:CARGO_HOME = "${OPT}/rust/cargo".Replace('/', '\')
# clang, lld-link & cargo take crt and sdk from here; VCINSTALLDIR set, no look for visualstudio
$env:VCINSTALLDIR = $env:VCToolsInstallDir = "${OPT}/msvc/".Replace('/', '\')
$env:INCLUDE = "${OPT}/msvc/include;${OPT}/winsdk/include/ucrt;${OPT}/winsdk/include/um;${OPT}/winsdk/include/shared;${OPT}/winsdk/include/winrt;${OPT}/winsdk/include/cppwinrt".Replace('/', '\')
$env:LIB = "${OPT}/msvc/lib/x64;${OPT}/winsdk/lib/ucrt/x64;${OPT}/winsdk/lib/um/x64".Replace('/', '\')
$env:EXTERNAL_INCLUDE = $env:CL = $env:_CL_ = $env:LINK = $env:_LINK_ = $null
# one locale for sed, sh & perl
$env:LC_ALL = 'C.UTF-8'

# git & pwsh are what the machine must have; git brings msys (sh, sed, grep, perl)
if (!(Get-Command git -ErrorAction Ignore)) {
    & { $PSNativeCommandUseErrorActionPreference = $false; winget install -e --id Git.Git --accept-source-agreements --accept-package-agreements }
    $env:PATH += ';' + [Environment]::GetEnvironmentVariable('PATH', 'Machine')
}

# only own tools, msys (sh/sed/grep must win over system32). nothing else from machine PATH
function set_path {
    $git = (Resolve-Path "$(git --exec-path)/../../..").Path
    $env:PATH = (@("${git}/usr/bin", "${git}/cmd") + $TOOLS.Keys.ForEach{ "${OPT}/${_}/$($TOOLS[$_][1])" } +
        "${OPT}/rust/rustup/toolchains/nightly-x86_64-pc-windows-msvc/bin", "${env:SystemRoot}/System32", "${env:SystemRoot}",
        "${env:SystemRoot}/System32/WindowsPowerShell/v1.0", (Split-Path (Get-Command pwsh).Source) -join ';').Replace('/', '\')
}
set_path

$R = "`e[1;91m"; $B = "`e[1;94m"; $P = "`e[1;95m"; $Y = "`e[1;93m"
$N = "`e[0m"; $C = "`e[1;96m"; $G = "`e[1;92m"; $W = "`e[1;97m"

$logfile = ''
$TARGET_MACROS = $null
$JOBS = @()

function loginf($t, $RAWMSG) {
    Start-Sleep -Milliseconds 100

    switch ($t) {
        g { $COL = $G; $MSG = 'DONE!' }
        r { $COL = $R; $MSG = 'ERROR!' }
        b { $COL = $B; $MSG = 'STARTING.' }
    }

    $DATE = "$(Get-Date -Format 'yyyy-MM-dd') ${C}/${P} $(Get-Date -Format 'HH:mm:ss')"
    $LOG = "${C}[${P}${DATE}${C}] ${Y}>>>${COL}${MSG}${Y}<<< - ${COL}${RAWMSG}${N}"

    # 1 write per line; build funcs are separate procs on 1 console
    Write-Host -NoNewline "${LOG}`n"
}

function die($msg) {
    loginf r $msg
    exit 1
}

function handle_err($e) {
    loginf r "Line ${B}$($e.InvocationInfo.ScriptLineNumber)${R}: cmd ${B}'$($e.InvocationInfo.Line.Trim())'${R}: ${B}$($e.Exception.Message)"

    if ($logfile -and (Test-Path "${logfile}")) {
        Write-Host "`n${R}Output:${N}`n"
        Get-Content "${logfile}" | Write-Host
    }

    exit 1
}

# msys tools reparse native cmdline (globs, quotes, \\); script goes through a file
function sed {
    $opts = @(); $scripts = @(); $files = @(); $check = $false
    for ($i = 0; $i -lt $args.Count; $i++) {
        $a = [string]$args[$i]
        if ($a -ceq '-x') { $check = $true }
        elseif ($a -ceq '-e') { $scripts += [string]$args[++$i] }
        elseif ($a.StartsWith('-')) { $opts += $a }
        else { $files += $a }
    }
    if (!$scripts) { $scripts = @($files[0]); $files = @($files | Select-Object -Skip 1) }
    $f = "${TMP}/xav_sed_${PID}.sed"
    [IO.File]::WriteAllText($f, ($scripts -join "`n").Replace("`r", '') + "`n")
    $sums = if ($check) { $files.ForEach{ (Get-FileHash $_).Hash } }
    sed.exe @opts -f $f @files
    Remove-Item $f
    for ($i = 0; $check -and $i -lt $files.Count; $i++) {
        if ((Get-FileHash $files[$i]).Hash -ne $sums[$i]) { continue }
        die "$((Get-Location).Path.Replace('\', '/').Replace("${BUILD_DIR}/", '')): anchor moved in $($files[$i])"
    }
}

function sedx { sed -i -x @args }

# grep -q; literal / regex
function has($text, $file) { [bool](Select-String -Quiet -CaseSensitive -SimpleMatch $text $file) }
function has_re($re, $file) { [bool](Select-String -Quiet -CaseSensitive $re $file) }

function find_bin($name) { Get-Command $name -CommandType Application -ErrorAction Ignore | Select-Object -First 1 -ExpandProperty Path }

# fn &; powershell has no fork; build func runs in its own proc
function bg {
    $proc = Start-Process pwsh "-NoProfile -File `"${PSCommandPath}`" -job $($args -join ' ')" -NoNewWindow -PassThru
    $null = $proc.Handle
    $script:JOBS += $proc
}

# wait -n -p; next job to end, nothing af none is left
function wait_n {
    while ($JOBS) {
        $proc = $JOBS | Where-Object HasExited | Select-Object -First 1
        if ($proc) {
            $script:JOBS = @($JOBS | Where-Object Id -ne $proc.Id)
            return $proc
        }
        Start-Sleep -Milliseconds 50
    }
}

function detect_deps {
    $env:HW = if (has_nvidia) { 'cuda' } elseif ((main_gpu) -like 'PCI\VEN_8086*') { 'd3d11va' } else { 'vulkan' }
}

function ensure_rustup_nightly {
    if (!(find_bin rustup)) { return }

    # pin nightly for script regardless of user machine
    $env:RUSTUP_TOOLCHAIN = 'nightly'

    if (!((rustup toolchain list) -match '^nightly')) {
        loginf b "Installing Rust ${W}nightly${B} toolchain"
        rustup toolchain install nightly --no-self-update --profile minimal --component rust-src
        loginf g "Rust ${W}nightly${G} installed"
    }

    $sysroot = "$(rustc --print sysroot)"
    $rust_src = "${sysroot}/lib/rustlib/src/rust/library/Cargo.lock"
    if (Test-Path "${rust_src}") { return }

    loginf b "Installing ${W}rust-src${B} for nightly"
    rustup component add rust-src

    if (!(Test-Path "${rust_src}")) {
        loginf r "${B}rust-src${R} is still missing: ${B}${rust_src}"
        Write-Host "${C}Try: ${W}rustup toolchain uninstall nightly && rustup toolchain install nightly --component rust-src${N}"
        exit 1
    }
    loginf g "${W}rust-src${G} installed"
}

function show_build_menu {
    install_deps
    ensure_rustup_nightly
    detect_deps

    foreach ($i in 'cargo', 'clang', 'pkg-config', 'ninja', 'meson', 'cmake', 'sh', 'make') {
        if (!(find_bin $i)) {
            Write-Host "Missing from PATH: ${i}"
            exit 1
        }
    }

    & { $PSNativeCommandUseErrorActionPreference = $false; cargo clean *> $null }
    Remove-Item -Force -ErrorAction Ignore Cargo.lock

    for ($i = 0; $i -lt $BUILD_MODES.Count; $i++) {
        Write-Host "  ${Y}$($i + 1)) ${P}$($BUILD_MODES[$i])${N}"
    }
    Write-Host
}

function select_encoders {
    $cnt = $ENCODER_NAMES.Count

    Write-Host "`n${C}Enabled Encoders ${W}(number toggles, enter confirms)${N}"
    Write-Host "  ${G}[X] ${P}SVT-AV1${N}"

    while ($true) {
        for ($i = 0; $i -lt $cnt; $i++) {
            $mark = if ($ENC_ON[$ENCODER_FEATS[$i]]) { "${G}[X]" } else { "${R}[ ]" }
            Write-Host "  ${mark} ${P}$($ENCODER_NAMES[$i]) ${Y}($($i + 1))${N}"
        }

        $key = [Console]::ReadKey($true)
        if ($key.Key -eq 'Enter') { break }
        $k = [int]$key.KeyChar - 48
        if ($k -ge 1 -and $k -le $cnt) {
            $e = $ENCODER_FEATS[$k - 1]
            $ENC_ON[$e] = 1 - $ENC_ON[$e]
        }
        Write-Host -NoNewline "`e[${cnt}A"
    }
}

$ARTIFACT = @{
    'dav1d'                   = 'install/lib/libdav1d.a'
    'FFmpeg'                  = 'install/lib/avcodec.lib'
    'opus'                    = 'install/lib/opus.lib'
    'SVT-AV1'                 = 'Bin/Release/SvtAv1Enc.lib'
    'SVT-AV2'                 = 'Bin/Release/svtav2.lib'
    'dav2d'                   = 'install/lib/libdav2d.a'
    'vulkan'                  = 'install/lib/pkgconfig/vulkan.pc'
    'nv-codec-headers'        = 'install/lib/pkgconfig/ffnvcodec.pc'
    'Vship'                   = 'libvship.a'
    'avm'                     = 'build/libavm_full.a'
    'vvenc'                   = 'lib/release-static/vvenc.lib'
    'vvdec'                   = 'lib/release-static/vvdec.lib'
    'x265_git'                = 'source/build-xav/x265.lib'
    'x264'                    = 'libx264.a'
    'Digital-Subband-Video-2' = 'lib/dsv2.lib'
}
$TREES = -split ('dav1d FFmpeg opus SVT-AV1 nv-codec-headers vulkan Vship SVT-AV2 dav2d avm vvenc vvdec x265_git x264 ' +
    'Digital-Subband-Video-2')
$ENC_OF = @{
    'SVT-AV1' = 'svt-av1'; 'SVT-AV2' = 'svt-av2'; 'x264' = 'x264'; 'x265_git' = 'x265'; 'vvenc' = 'vvenc'
    'Digital-Subband-Video-2' = 'dsv2'
}
$FFI_OF = @{
    'SVT-AV1' = 'svt svt_av1_enc_'; 'SVT-AV2' = 'svt2 svt_av2_enc_'; 'x264' = 'x264 x264_'; 'x265_git' = 'x265 x265_'
    'vvenc' = 'vvenc vvenc_'; 'opus' = 'opus opus_'; 'dav1d' = 'dav1d dav1d_'; 'dav2d' = 'dav2d dav2d_'
    'vvdec' = 'vvdec vvdec_'; 'Digital-Subband-Video-2' = 'dsv2 dsv_'
    'FFmpeg' = 'annexb,source,lavf (av|avcodec|avformat|swr)_'
}
$XT_API = @('av_buffer_create', 'av_channel_layout_channel_from_index', 'av_channel_layout_describe',
    'av_channel_name', 'av_display_rotation_get', 'av_frame_clone', 'av_get_sample_fmt_name', 'av_opt_set',
    'av_pix_fmt_desc_get', 'avcodec_descriptor_get', 'avcodec_find_decoder', 'avcodec_profile_name',
    'avformat_index_get_entries_count', 'avformat_index_get_entry', 'ff_decode_frame_props', 'ff_decode_get_packet',
    'dav2d_parse_sequence_header')
# tq decoder -> encoder; trained only by encoder probes
$PROBE_OF = @{ 'dav1d' = 'SVT-AV1'; 'dav2d' = 'SVT-AV2'; 'vvdec' = 'vvenc' }
# lib archive if not artifact
$LIB_OUT = @{ 'dav1d' = 'build/src/libdav1d.a'; 'dav2d' = 'build/src/libdav2d.a' }
# training crf/qp if none in -p; tq moves to -f c-c, 1 probe/chunk
$PGO_CRF = @{
    'svt-av1' = '--crf 25'; 'svt-av2' = '--crf 110'; 'x264' = '--crf 23'; 'x265' = '--crf 28'; 'vvenc' = '--qp 32'
    'dsv2' = '--crf 15'
}
# peak in 1/10 raw 10bit frames, /frame & fixed; x26* lookahead holds whole chunk
$PGO_MEM = @{
    'SVT-AV1' = 29, 2200; 'SVT-AV2' = 32, 3000; 'x264' = 41, 180; 'x265_git' = 34, 260; 'vvenc' = 10, 760
    'Digital-Subband-Video-2' = 10, 100
}
# value profile nodes/site = runtime cap (24), never short
$VP_NODES = '-vp-counters-per-site=24'

function on($f) { [bool]$ENC_ON[$f] }
function tq { $mode_choice -eq 1 }
function built($t) { Test-Path -PathType Leaf "${BUILD_DIR}/${t}/$($ARTIFACT[$t])" }
function trained($t) {
    if ($t -ceq 'Digital-Subband-Video-2') { return $false } # block dsv2 pgo for now
    $env:pgo -ceq 'on' -and $FFI_OF.ContainsKey($t) -and
        (!$PROBE_OF.ContainsKey($t) -or ((tq) -and (want $PROBE_OF[$t])))
}
# jobs see env only
function in_pgo($t) { (-split $env:pgo_trees) -ccontains $t }
function run_of($t) { if ($PROBE_OF.ContainsKey($t)) { $PROBE_OF[$t] } else { $t } }

function want($t) {
    switch -CaseSensitive ($t) {
        'nv-codec-headers' { return ${env:HW} -eq 'cuda' }
        'vulkan' { return (tq) -or ${env:HW} -ne 'cuda' }
        'Vship' { return tq }
        'SVT-AV2' { return on svtav2 }
        'dav2d' { return (tq) -and ((on svtav2) -or (on avm)) }
        { $_ -cin 'avm', 'vvenc', 'x264' } { return on $t }
        'vvdec' { return (tq) -and (on vvenc) }
        'x265_git' { return on x265 }
        'Digital-Subband-Video-2' { return on dsv2 }
    }
    $true
}

function cleanup_existing {
    $successful = @(); $incomplete = @()

    foreach ($dir in $TREES) {
        if (!(want $dir) -or !(Test-Path "${BUILD_DIR}/${dir}")) { continue }
        $art = $ARTIFACT[$dir]
        # tree of another svt fork, vship or hw back; not requested
        switch -CaseSensitive ($dir) {
            'SVT-AV1' {
                $url = & { $PSNativeCommandUseErrorActionPreference = $false; git -C "${BUILD_DIR}/SVT-AV1" config remote.origin.url 2> $null }
                if ("${url}" -ne $svt_fork_url) { $art = '' }
            }
            'FFmpeg' {
                $cfg = "${BUILD_DIR}/FFmpeg/config.h"
                if (!((Test-Path $cfg) -and (has_re "^#define CONFIG_$(${env:HW}.ToUpper()) 1$" $cfg))) { $art = '' }
            }
            'Vship' {
                $doc = "${BUILD_DIR}/Vship/src/VshipColor.h"
                if (!((Test-Path $doc) -and (has 'Vship_SampleUINT10P = 2' $doc))) { $art = '' }
            }
        }
        if ($FFI_OF.ContainsKey($dir)) {
            $tag = tag_file $dir
            if (!(Test-Path $tag) -or [IO.File]::ReadAllText($tag) -cne (pgo_tag $dir)) { $art = '' }
        }
        if (Test-Path -PathType Leaf "${BUILD_DIR}/${dir}/${art}") { $successful += $dir } else { $incomplete += $dir }
    }

    if (!$successful -and !$incomplete) { return }

    if ($successful) {
        Write-Host "`n${G}Successful builds:${N}"
        $successful | ForEach-Object { Write-Host "  ${G}$([char]0x2713) ${_}${N}" }
    }

    if ($incomplete) {
        Write-Host "`n${Y}Incomplete builds (will be deleted and rebuilt):${N}"
        $incomplete | ForEach-Object { Write-Host "  ${Y}$([char]0x2717) ${_}${N}" }
    }

    if ($interactive -and $successful) {
        Write-Host -NoNewline "`n${C}Update them too (re-clone latest from git)? (y/N): ${N}"
        if ((Read-Host) -match '^[Yy]$') {
            $script:UPDATE = $true
            install_deps
        }
    }
    # y or --update-deps; newest toolchain already from main install_deps
    if ($UPDATE) {
        $incomplete += $successful
        $successful = @()
        rustup toolchain install nightly --no-self-update --profile minimal --component rust-src
    }

    foreach ($dir in $incomplete) {
        Remove-Item -Recurse -Force "${BUILD_DIR}/${dir}"
    }

    Write-Host
}

# default clone keeps history (version tags), not old blobs
function clone($tree, $url, $extra = '--filter=blob:none') {
    if (Test-Path "${BUILD_DIR}/${tree}") { return }
    $proc = Start-Process git "clone -c core.autocrlf=false ${extra} ${url} `"${BUILD_DIR}/${tree}`"" -NoNewWindow -PassThru `
        -RedirectStandardError "${TMP}/clone_$(Split-Path -Leaf $tree)_${env:XAV_PID}.log"
    $null = $proc.Handle
    $script:JOBS += $proc
}

function clone_phase {
    loginf b "Cloning repositories in parallel"

    clone opus https://github.com/xiph/opus
    clone SVT-AV1 $svt_fork_url
    clone dav1d https://code.videolan.org/videolan/dav1d.git
    clone FFmpeg https://github.com/FFmpeg/FFmpeg
    if (want nv-codec-headers) { clone nv-codec-headers https://github.com/FFmpeg/nv-codec-headers '--depth 1' }
    if (want vulkan) {
        $null = New-Item -ItemType Directory -Force "${BUILD_DIR}/vulkan"
        clone vulkan/Vulkan-Headers https://github.com/KhronosGroup/Vulkan-Headers.git '--depth 1'
        clone vulkan/Vulkan-Loader https://github.com/KhronosGroup/Vulkan-Loader.git '--depth 1'
    }
    if (want Vship) { clone Vship https://gitlab.com/emrakyz/turbo-vship '--depth 1' }
    if (want SVT-AV2) { clone SVT-AV2 https://github.com/AOMediaCodec/SVT-AV2 }
    if (want dav2d) { clone dav2d https://code.videolan.org/videolan/dav2d.git }
    if (want avm) { clone avm https://github.com/AOMediaCodec/avm }
    if (want vvenc) { clone vvenc https://github.com/fraunhoferhhi/vvenc '--depth 1' }
    if (want vvdec) { clone vvdec https://github.com/fraunhoferhhi/vvdec '--depth 1' }
    if (want x265_git) { clone x265_git https://bitbucket.org/multicoreware/x265_git '--depth 1' }
    if (want x264) { clone x264 https://code.videolan.org/videolan/x264.git '--depth 1' }
    if (want Digital-Subband-Video-2) { clone Digital-Subband-Video-2 https://github.com/emrakyz/Digital-Subband-Video-2 '--depth 1' }

    while ($proc = wait_n) {
        if ($proc.ExitCode) {
            Get-Content -ErrorAction Ignore "${TMP}/clone_*_${env:XAV_PID}.log" | Write-Host
            exit 1
        }
    }
    Remove-Item "${TMP}/clone_*_${env:XAV_PID}.log"

    loginf g "Clones complete"
}

function enter($tree, $label = $tree) {
    if (built $tree) { return $false }
    loginf b "Building ${label}"
    cd "${BUILD_DIR}/${tree}"
    $true
}

# later -D wins
function cm {
    cmake -G Ninja -DCMAKE_BUILD_TYPE=Release "-DCMAKE_C_COMPILER=${env:CC}" "-DCMAKE_CXX_COMPILER=${env:CXX}" `
        "-DCMAKE_C_FLAGS=${env:CFLAGS}" "-DCMAKE_CXX_FLAGS=${env:CXXFLAGS}" @args
}

function build_dav($name) {
    if (!(enter $name)) { return }

    # release trim_dsp forces march tiers on & mask ones above
    # slow gather is uarch trait MUST stay runtime
    sedx "s|^    unsigned flags = ${name}_cpu_flags \& ${name}_cpu_flags_mask;$|&\
    flags \&= ${name}_get_default_cpu_flags() \| $($name.ToUpper())_X86_CPU_FLAG_SLOW_GATHER; /* xav: -march tier */|" src/cpu.h

    # b_vscrt; meson adds dll runtime of release build next to fms-runtime-lib=static
    meson setup build --default-library=static `
        --buildtype=release `
        "--prefix=${BUILD_DIR}/${name}/install" `
        --libdir=lib `
        -Denable_tools=false `
        -Denable_examples=false `
        @args `
        -Db_vscrt=mt `
        -Denable_asm=true
    # meson outputs libdav1d.a; lld-link reads -ldav1d as dav1d.lib (ffmpeg)
    if ($name -eq 'dav1d') { sedx 's|^Libs:.*|Libs: ${libdir}/libdav1d.a|' build/meson-private/dav1d.pc }
    # pgo builds stay in build/; plain install first for ffmpeg configure link test
    if (in_pgo $name) { ninja -C build install }
    finish_lib $name $name
}

function dav_lib($name, $flag) {
    cd "${BUILD_DIR}/${name}"
    if ($flag) {
        meson configure build "-Dc_args=${env:CFLAGS} ${flag}"
        ninja -C build ($LIB_OUT[$name] -replace '^build/')
    } else {
        ninja -C build install
    }
}
function build_dav1d { build_dav dav1d '-Dbitdepths=8,16' }
function build_dav2d { build_dav dav2d -Denable_tests=false -Dbitdepths=16 }

function build_vulkan {
    if (!(enter vulkan 'Vulkan (headers + loader)')) { return }

    $install_dir = "${BUILD_DIR}/vulkan/install"

    cm -S Vulkan-Headers -B Vulkan-Headers/build -DVULKAN_HEADERS_ENABLE_MODULE=OFF "-DCMAKE_INSTALL_PREFIX=${install_dir}"
    ninja -C Vulkan-Headers/build install

    # loader is driver's vulkan-1.dll (sets itself in DllMain w/ no static one); this is import lib
    $null = New-Item -ItemType Directory -Force "${install_dir}/lib/pkgconfig"
    llvm-dlltool -m i386:x86-64 -d Vulkan-Loader/loader/vulkan-1.def -l "${install_dir}/lib/vulkan.lib"
    @"
prefix=${install_dir}
includedir=`${prefix}/include
libdir=`${prefix}/lib

Name: Vulkan-Loader
Description: Vulkan Loader
Version: 1.4
Libs: -L`${libdir} -lvulkan
Cflags: -I`${includedir}
"@ > "${install_dir}/lib/pkgconfig/vulkan.pc"

    loginf g "Vulkan built successfully"
}

function build_nvheaders {
    if (!(enter nv-codec-headers)) { return }

    make "PREFIX=${BUILD_DIR}/nv-codec-headers/install" install

    loginf g "nv-codec-headers installed"
}

function build_vship {
    # with cuda hwdec only vship needs it
    build_vulkan
    if (!(enter Vship)) { return }

    # Makefile 4 linux; export is a link root
    sedx 's/__declspec(dllexport)//' src/VshipAPI.h
    $flags = -split '-std=c++17 -DNDEBUG -O3 -I include -DVSHIP_VERSION_MAJOR=5 -DVSHIP_VERSION_MINOR=1 -DVSHIP_VERSION_MINORMINOR=2'

    $flags += -split ${env:CXXFLAGS}
    $vk_flags = (-split '-Wno-ignored-attributes -Wno-unused-variable -Wno-nullability-completeness -Wno-unused-private-field -I') +
        "${env:VULKAN_SDK}/include"
    clang++ src/Vulkan/spvFileToCppHeader.cpp @flags (-split ${env:LDFLAGS}) -o shaderEmbedder.exe
    ./shaderEmbedder libvshipSpvShaders include/libvshipSpvShaders.hpp
    Remove-Item shaderEmbedder.exe
    clang++ -c src/VshipLib.cpp @flags @vk_flags -o vship.o
    llvm-ar rcs libvship.a vship.o
    Remove-Item vship.o

    loginf g "Vship built successfully"
}

function build_ffmpeg {
    if (!(enter FFmpeg)) { return }

    $env:PKG_CONFIG_PATH = "${BUILD_DIR}/dav1d/install/lib/pkgconfig;${BUILD_DIR}/FFmpeg/install/lib/pkgconfig"

    # vulkan-headers removed VK_KHR_portability_subset; ffmpeg still references that
    sedx '/^static const VulkanOptExtension optional_device_exts\[\] = {$/i\
#ifndef VK_KHR_PORTABILITY_SUBSET_EXTENSION_NAME\
#define VK_KHR_PORTABILITY_SUBSET_EXTENSION_NAME "VK_KHR_portability_subset"\
#endif\
' libavutil/hwcontext_vulkan.c
    sedx 's/^            choice = select->index;$/&\
            for (int i = num; i--;)\
                if (prop[i].properties.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU)\
                    choice = i;/' libavutil/hwcontext_vulkan.c

    # cuvid needs to use bypass 2 for lossless x264 (nvidia driver bug)
    sedx '/^    int progressive_sequence;$/a\
    int bypass;' libavcodec/cuviddec.c
    sedx '/^static int cuvid_decode_packet/,/^}/s/^        cupkt\.payload = avpkt->data;$/&\
\
        if ((avctx->profile \& 0xff) == AV_PROFILE_H264_HIGH_444_PREDICTIVE \&\& !ctx->bypass) {\
            ctx->bypass = 1;\
            for (int i = 0; i < FFMIN(avpkt->size, 1024); i++)\
                if (!memcmp(avpkt->data + i, "x264 - core ", 12))\
                    ctx->bypass += atoi(avpkt->data + i + 12) < 151;\
        }/' libavcodec/cuviddec.c
    sedx '/^static int CUDAAPI cuvid_handle_picture_decode/,/^}/s/^    if(picparams->intra_pic_flag)$/    if (ctx->bypass \&\& picparams->CodecSpecific.h264.qpprime_y_zero_transform_bypass_flag)\
        picparams->CodecSpecific.h264.qpprime_y_zero_transform_bypass_flag = ctx->bypass;\
\
&/' libavcodec/cuviddec.c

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

    # tiers above march are not assembled
    $isa_args = @()
    if (!(target_avx512)) { $isa_args += '--disable-avx512' }
    if (!(target_avx512icl)) { $isa_args += '--disable-avx512icl' }
    if (!(target_has AES)) { $isa_args += '--disable-aesni' }
    if (!(target_has XOP)) { $isa_args += '--disable-xop' }
    if (!(target_has FMA4)) { $isa_args += '--disable-fma4' }

    $hw_cflags = ''; $hw_ldflags = ''

    if (${env:HW} -eq 'cuda') {
        $env:PKG_CONFIG_PATH += ";${BUILD_DIR}/nv-codec-headers/install/lib/pkgconfig"
        $hw_args = (-split '--enable-ffnvcodec --enable-nvdec --enable-cuvid') +
            (-split 'h264 hevc av1 vp9 vc1').ForEach{ "--enable-decoder=${_}_cuvid" }
    } elseif (${env:HW} -eq 'd3d11va') {
        $hw_args = @('--enable-d3d11va') +
            (-split 'h264 hevc av1 vp9').ForEach{ "--enable-hwaccel=${_}_d3d11va", "--enable-hwaccel=${_}_d3d11va2" }
    } else {
        $env:PKG_CONFIG_PATH += ";${BUILD_DIR}/vulkan/install/lib/pkgconfig"
        $hw_cflags = " -I${BUILD_DIR}/vulkan/install/include"
        $hw_ldflags = " -L${BUILD_DIR}/vulkan/install/lib"
        $hw_args = (-split '--enable-vulkan --enable-vulkan-static') +
            (-split 'h264 hevc av1 vp9').ForEach{ "--enable-hwaccel=${_}_vulkan" }
    }

    $demuxers = -split 'matroska mov mpegts mpegps flv avi ivf yuv4mpegpipe h264 hevc vvc ogg'
    $decoders = -split 'ffv1 rawvideo h264 hevc mpeg2video mpeg1video mpeg4 av1 libdav1d vp9 vc1 vvc
        aac aac_latm ac3 eac3 dca truehd mlp mp1 mp1float mp2 mp2float mp3 mp3float opus vorbis flac alac ape
        tak tta wavpack wmalossless wmapro wmav1 wmav2 mpc7 mpc8 dsd_lsbf dsd_lsbf_planar dsd_msbf dsd_msbf_planar
        pcm_s16le pcm_s16be pcm_s24le pcm_s24be pcm_s32le pcm_s32be pcm_f32le pcm_f32be pcm_f64le pcm_f64be
        pcm_bluray pcm_dvd'
    $parsers = -split 'h264 hevc mpeg4video mpegvideo av1 vp9 vvc vc1 aac ac3 dca mpegaudio opus vorbis flac'
    $comps = $demuxers.ForEach{ "--enable-demuxer=${_}" } + $decoders.ForEach{ "--enable-decoder=${_}" } +
        $parsers.ForEach{ "--enable-parser=${_}" }

    # win32; msvc abi; lto; clang's lto on coff needs configure's inline asm FBs
    sh ./configure `
        --target-os=win32 `
        --enable-lto=full `
        "--cc=${env:CC}" `
        "--cxx=${env:CXX}" `
        "--ar=${env:AR}" `
        "--nm=${env:NM}" `
        "--ranlib=${env:RANLIB}" `
        "--strip=${env:STRIP}" `
        "--extra-cflags=${env:CFLAGS}${hw_cflags}" `
        "--extra-cxxflags=${env:CXXFLAGS}${hw_cflags}" `
        "--extra-ldflags=-fuse-ld=lld -flto=full${hw_ldflags}" `
        --disable-shared `
        --enable-static `
        --disable-debug `
        --pkg-config-flags="--static" `
        --disable-network `
        --disable-autodetect `
        --disable-all `
        --enable-avcodec `
        --enable-avformat `
        --enable-avutil `
        --enable-swresample `
        --enable-protocol=file `
        @comps `
        --enable-libdav1d `
        --enable-bsf=extract_extradata `
        @isa_args `
        @hw_args

    finish_lib FFmpeg FFmpeg
}

# flag after configure, kept out of probes; with flag, libs merge into 1 archive for own lto
function ffmpeg_lib($flag) {
    $l = "${BUILD_DIR}/FFmpeg/install/lib"
    cd "${BUILD_DIR}/FFmpeg"
    if ($flag) {
        if (!(Test-Path ffbuild/config.mak.xav)) { Copy-Item ffbuild/config.mak ffbuild/config.mak.xav }
        Copy-Item -Force ffbuild/config.mak.xav ffbuild/config.mak
        sedx "s|^CFLAGS=|CFLAGS=${flag} |" ffbuild/config.mak
        make clean
    }
    make "-j${env:NUMBER_OF_PROCESSORS}"
    # help the miserable windows here with V1:
    make install V=1 "DESTDIR=${BUILD_DIR}/FFmpeg/install" 'prefix='
    if ($flag) {
        foreach ($f in 'avformat', 'avutil', 'swresample') {
            llvm-ar qL "${l}/avcodec.lib" "${l}/${f}.lib"
            Remove-Item "${l}/${f}.lib"
            llvm-ar rcs "${l}/${f}.lib"
        }
    }
}

function opus_lib($flag) {
    cd "${BUILD_DIR}/opus"
    cm -B build `
        "-DCMAKE_INSTALL_PREFIX=${BUILD_DIR}/opus/install" `
        "-DCMAKE_C_FLAGS=$(${env:CFLAGS}.Replace(' -ffast-math', ''))$(if ($flag) { " ${flag}" })" `
        -DCMAKE_INSTALL_LIBDIR=lib `
        -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY `
        -DOPUS_BUILD_TESTING=OFF `
        -DOPUS_BUILD_SHARED_LIBRARY=OFF `
        -DOPUS_BUILD_PROGRAMS=OFF `
        -DOPUS_X86_PRESUME_SSE4_1=ON `
        -DOPUS_X86_PRESUME_AVX2=ON `
        -DOPUS_ENABLE_FLOAT_API=ON
    ninja -C build
    ninja -C build install
}

function build_opus {
    if (!(enter opus)) { return }
    finish_lib opus opus
}

# ModeDecisionContext alignof 32 from plain 16B calloc; ucrt has no free()-compatible aligned alloc,
# assumed alignment capped instead. nasm.exe by full name; svt script tests -x dir/nasm
# (true in msys for nasm.exe), hands cmake nonexistent path
function svt_lib($flag, $out) {
    $isa = if (target_avx512) { 'enable-avx512' } else { 'disable-avx512' }
    sh ./build.sh asm=nasm.exe static disable-lto $isa native "jobs=${env:NUMBER_OF_PROCESSORS}" release verbose log-quiet -- `
        "-DCMAKE_C_FLAGS=${env:CFLAGS} -fmax-type-align=16 ${flag}" "-DCMAKE_C_FLAGS_RELEASE=-DNDEBUG ${env:CFLAGS}" `
        -DBUILD_APPS=OFF "-DCMAKE_OUTPUT_DIRECTORY=${out}" @args
}

# flag after configure, kept out of probes
function x264_lib($flag) {
    cd "${BUILD_DIR}/x264"
    Get-ChildItem -Recurse -File -Filter *.o | Remove-Item
    # c++ flags break -fno-lto probes; -fwhole-program-vtables gives c++ libs split units
    $cf = $env:CFLAGS
    $env:CFLAGS = $cf.Replace('-fwhole-program-vtables', '').Replace('-fvisibility-inlines-hidden', '') + ' -fsplit-lto-unit'
    bash ./configure `
        --disable-cli `
        --enable-static `
        --disable-opencl `
        --disable-thread `
        --disable-interlaced `
        --disable-avs `
        --disable-swscale `
        --disable-lavf `
        --disable-ffms `
        --disable-gpac `
        --disable-lsmash `
        --disable-bashcompletion `
        --bit-depth=10 `
        --chroma-format=420
    $env:CFLAGS = $cf
    if ($flag) { sedx "s|^CFLAGS=|CFLAGS=${flag} |" config.mak }
    make "-j${env:NUMBER_OF_PROCESSORS}" libx264.a
}

function cm_flag($flag) {
    if ($flag) { "-DCMAKE_C_FLAGS=${env:CFLAGS} ${flag}", "-DCMAKE_CXX_FLAGS=${env:CXXFLAGS} ${flag}" }
}

function x265_lib($flag) {
    cd "${BUILD_DIR}/x265_git/source"
    $fl = @(cm_flag $flag)
    # CMP0091 policy range predates runtime lib switch (dll crt would be picked)
    cm -S . -B build-xav `
        -DCMAKE_POLICY_DEFAULT_CMP0091=NEW `
        -DHIGH_BIT_DEPTH=ON `
        -DMAIN12=OFF `
        -DEXPORT_C_API=ON `
        -DENABLE_SHARED=OFF `
        -DENABLE_CLI=OFF `
        -DENABLE_PIC=OFF `
        -DENABLE_ASSEMBLY=ON `
        -DENABLE_LIBNUMA=OFF `
        -DENABLE_HDR10_PLUS=OFF `
        -DENABLE_SVT_HEVC=OFF `
        -DENABLE_LIBVMAF=OFF `
        -DENABLE_ALPHA=OFF `
        -DENABLE_MULTIVIEW=OFF `
        -DENABLE_SCC_EXT=OFF `
        -DENABLE_TESTS=OFF `
        -DDETAILED_CU_STATS=OFF `
        -DCHECKED_BUILD=OFF `
        -DWARNINGS_AS_ERRORS=OFF `
        @fl
    ninja -C build-xav x265-static
}

function vvenc_lib($flag) {
    cd "${BUILD_DIR}/vvenc"
    $fl = @(cm_flag $flag)
    cm -B build `
        -DBUILD_SHARED_LIBS=OFF `
        -DVVENC_ENABLE_WERROR=OFF `
        -DVVENC_ENABLE_INSTALL=OFF `
        -DVVENC_ENABLE_LINK_TIME_OPT=OFF `
        -DVVENC_ENABLE_UNSTABLE_API=OFF `
        -DVVENC_ENABLE_TRACING=OFF `
        @fl
    ninja -C build vvenc
}

function vvdec_lib($flag) {
    cd "${BUILD_DIR}/vvdec"
    $fl = @(cm_flag $flag)
    cm -B build `
        -DBUILD_SHARED_LIBS=OFF `
        -DVVDEC_LIBRARY_ONLY=ON `
        -DVVDEC_ENABLE_WERROR=OFF `
        -DVVDEC_ENABLE_LINK_TIME_OPT=OFF `
        -DVVDEC_ENABLE_UNSTABLE_API=OFF `
        -DVVDEC_ENABLE_TRACING=OFF `
        @fl
    ninja -C build vvdec
}

function dsv2_lib($flag) {
    $t = "${BUILD_DIR}/Digital-Subband-Video-2"
    $null = New-Item -ItemType Directory -Force "${t}/lib", "${t}/obj"
    cd "${t}/obj"
    & ${env:CC} (-split "${env:CFLAGS} ${flag}") -DDSV_MEMORY_STATS=0 -c `
        (-split 'bmc bs dsv dsv_decoder dsv_encoder frame hme hzcc sbt').ForEach{ "../src/${_}.c" }
    & ${env:AR} rcs ../lib/dsv2.lib (Get-ChildItem -Name *.o)
}

function lib($tree, $flag) {
    switch -CaseSensitive ($tree) {
        'SVT-AV1' {
            cd "${BUILD_DIR}/SVT-AV1/Build/linux"
            svt_lib $flag "${BUILD_DIR}/SVT-AV1/Bin/Release"
        }
        'SVT-AV2' {
            cd "${BUILD_DIR}/SVT-AV2/Build/linux"
            svt_lib $flag "${BUILD_DIR}/SVT-AV2/Bin/Release" -DSVT_AV2_LOCALIZE_SYMBOLS=OFF
        }
        'x264' { x264_lib $flag }
        'x265_git' { x265_lib $flag }
        'Digital-Subband-Video-2' { dsv2_lib $flag }
        'vvenc' { vvenc_lib $flag }
        'vvdec' { vvdec_lib $flag }
        { $_ -cin 'dav1d', 'dav2d' } { dav_lib $tree $flag }
        'opus' { opus_lib $flag }
        'FFmpeg' { ffmpeg_lib $flag }
    }
}

# own lto, 1 profile summary/lto link
function lto_lib($tree, $a, $out) {
    $d = $a.Substring(0, $a.LastIndexOf('/')) + '/lto'
    $ffi, $pre = -split $FFI_OF[$tree]
    $cg = -split ${env:CFLAGS}.Replace('-flto=full', '').Replace('-fwhole-program-vtables', '')
    Remove-Item -Recurse -Force -ErrorAction Ignore $d
    $null = New-Item -ItemType Directory "${d}/m"
    $bc = @(); $nat = @(); $k = 0
    $seen = [Collections.Generic.Dictionary[string, int]]::new()
    # member names repeat (x264), nth each time
    foreach ($m in (& ${env:AR} t $a)) {
        if ($seen.ContainsKey($m)) { $seen[$m]++ } else { $seen[$m] = 1 }
        & ${env:AR} xN $seen[$m] "--output=${d}/m" $a $m
        $f = "${d}/$(($k++))-${m}"
        Move-Item -LiteralPath "${d}/m/${m}" $f
        $h = Get-Content -AsByteStream -TotalCount 2 -LiteralPath $f
        if ($h[0] -eq 66 -and $h[1] -eq 67) { $bc += $f } else { $nat += $f }
    }
    # paths exceed command line limit; tools read response files
    $bc.ForEach{ "`"${_}`"" } > "${d}/bc.rsp"
    $nat.ForEach{ "`"${_}`"" } > "${d}/nat.rsp"
    $src = @($ffi.Split(',').ForEach{ "${XAV_DIR}/src/${_}.rs" }) +
        (Get-ChildItem -Recurse -File "${XAV_DIR}/asm").FullName
    # ffmpeg calls dav1d too, whole public api
    if ($tree -ceq 'dav1d') { $src += (Get-ChildItem -File "${BUILD_DIR}/dav1d/include/dav1d").FullName }
    # global, symbols xav calls & native objects use
    @(
        (Select-String -CaseSensitive -AllMatches "\b(xav_)?${pre}[A-Za-z0-9_]+" $src).Matches.Value
        if ($nat) { & ${env:NM} -u --format=just-symbols "@${d}/nat.rsp" }
        $XT_API
    ) | Where-Object { $_ -and !$_.EndsWith(':') } | Sort-Object -CaseSensitive -Unique > "${d}/api"
    llvm-link "@${d}/bc.rsp" -o "${d}/a.bc"
    opt '-passes=internalize,lto<O3>' "-internalize-public-api-file=${d}/api" -inline-threshold=1000 -extra-vectorizer-passes `
        @args "${d}/a.bc" -o "${d}/b.bc"
    & ${env:CC} @cg -c -Xclang -disable-llvm-passes -ffunction-sections -fdata-sections -mllvm -enable-ext-tsp-block-placement `
        "${d}/b.bc" -o "${d}/lto.obj"
    # svt-av2 asm names clash with svt-av1, prefix xav2_
    if ($tree -ceq 'SVT-AV2') {
        & ${env:NM} -g --defined-only --format=just-symbols "@${d}/nat.rsp" | Where-Object { $_ -cmatch '^[A-Za-z_][A-Za-z0-9_]*$' } |
            Sort-Object -CaseSensitive -Unique | ForEach-Object { "${_} xav2_${_}" } > "${d}/xav2.map"
        foreach ($f in @("${d}/lto.obj") + $nat) { llvm-objcopy "--redefine-syms=${d}/xav2.map" $f }
    }
    & ${env:AR} rcs "${d}/l.lib" "${d}/lto.obj" "@${d}/nat.rsp"
    Move-Item -Force "${d}/l.lib" $out
    Remove-Item -Recurse -Force $d
}

function own($tree, $flag, $out) {
    $t = "${BUILD_DIR}/${tree}"
    lib $tree $flag
    $null = New-Item -ItemType Directory -Force "${t}/pgo"
    $ar = if ($LIB_OUT.ContainsKey($tree)) { $LIB_OUT[$tree] } else { $ARTIFACT[$tree] }
    Move-Item -Force "${t}/${ar}" "${t}/pgo/bc.a"
    lto_lib $tree "${t}/pgo/bc.a" $out @args
}

function finish_lib($tree, $label) {
    $t = "${BUILD_DIR}/${tree}"
    $a = $ARTIFACT[$tree]
    if (in_pgo $tree) {
        own $tree "-fprofile-generate -mllvm ${VP_NODES}" "${t}/pgo/$(Split-Path -Leaf $a)"
        loginf g "${label} instrumented"
        return
    }
    stamp $tree off
    # svt-av2 asm (xav2_) needs own lto anyway
    if ($tree -ceq 'SVT-AV2') {
        own $tree '' "${t}/${a}"
        Remove-Item -Recurse -Force "${t}/pgo"
    } else {
        lib $tree ''
    }
    loginf g "${label} built successfully"
}

function svt_common($macros) {
    sed -i -e 's/set(CMAKE_POSITION_INDEPENDENT_CODE ON)/set(CMAKE_POSITION_INDEPENDENT_CODE OFF)/' `
        -e 's/set(CMAKE_C_STANDARD 99)/set(CMAKE_C_STANDARD 23)/' -e 's/set(CMAKE_CXX_STANDARD 11)/set(CMAKE_CXX_STANDARD 23)/' `
        -e '/relro/s/^/#/' -e '/mno-avx/s/^/#/' -e '/fstack-protector-strong/s/^/#/' -e '/FORTIFY_SOURCE/s/^/#/' `
        -e '/gdwarf/s/^/#/' -e '/gnull/s/^/#/' CMakeLists.txt

    # 8 MB thread stacks (default 1 MiB overflows with PGO)
    sedx 's|0, // default stack size|8 * 1024 * 1024, // default stack size|' Source/Lib/Codec/svt_threads.c
    sedx 's|0, // thread active when created|STACK_SIZE_PARAM_IS_A_RESERVATION, // thread active when created|' Source/Lib/Codec/svt_threads.c

    sedx '/^#ifndef CONFIG_X86_AVX2_IS_GUARANTEED$/,/^#endif$/s/       0$/       1/' "Source/API/${macros}"
}

function build_svtav1 {
    if (!(enter SVT-AV1 "SVT-AV1 (${env:svt_fork_name})")) { return }

    svt_common EbConfigMacros.h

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
    sedx -e '/^    \/\/ when resize mode is used, use sb 64 because of a r2r when 128 is used$/,/^    if (scs->super_block_size == 128) {$/d' `
        -e '/^        scs->seq_header.sb_size      = BLOCK_128X128;$/,/^    } else {$/d' `
        -e '/^        scs->seq_header.sb_size      = BLOCK_64X64;$/,/^    }$/c\
    scs->super_block_size        = 64;\
    scs->seq_header.sb_size      = BLOCK_64X64;\
    scs->sb_size                 = 64;\
    scs->seq_header.sb_mi_size   = 16; // Size of the superblock in units of MI blocks\
    scs->seq_header.sb_size_log2 = 4;' Source/Lib/Globals/enc_handle.c
    if (!((has_re '^    scs->super_block_size        = 64;$' Source/Lib/Globals/enc_handle.c) -and
            !(has_re 'BLOCK_128X128;$|super_block_size = 128;$' Source/Lib/Globals/enc_handle.c))) {
        die "SVT-AV1 superblock anchors moved"
    }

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
    if (!((@(Select-String -CaseSensitive '^    if \(0\) \{$' Source/Lib/Globals/enc_handle.c).Count -eq 3) -and
            (@(Select-String -CaseSensitive '^            if \(1\) \{$' Source/Lib/Globals/enc_handle.c).Count -eq 2) -and
            !(has 'svt_av1_verify_settings(scs)' Source/Lib/Globals/enc_handle.c))) {
        die "SVT-AV1 input path anchors moved"
    }
    # frame skip is rtc cbr only; xav never skips; no per-frame reserve, branch, drain or stores
    sedx '/^    bool has_protected_event = false;$/d; /^    const bool protected_input = (p_buffer->flags & EB_BUFFERFLAG_EOS) || p_buffer->pic_type == EB_AV1_KEY_PICTURE ||$/,/^        p_buffer->pic_type == EB_AV1_SWITCH_PICTURE || has_protected_event;$/d; /^    input_cmd_obj->skip_frame           = skip_frame;$/d; s|^    const bool    skip_frame    = svt_av1_rc_try_reserve_frame_skip(scs, protected_input);$|    const bool    skip_frame    = false;|' Source/Lib/Globals/enc_handle.c
    sedx 's|^    if (input_cmd_obj->skip_frame) {$|    if (0) {|; /^    const int64_t  frame_skip_drain_bits       = context_ptr->pending_frame_skip_drain_bits;$/,/^    context_ptr->pending_frame_skip_count      = 0;$/d; /^        pcs->frame_skip_drain_bits  = loop_index == 0 ? frame_skip_drain_bits : 0;$/,/^        pcs->frame_skip_count       = loop_index == 0 ? frame_skip_count : 0;$/d' Source/Lib/Codec/resource_coordination_process.c
    if (!((has_re '^    const bool    skip_frame    = false;$' Source/Lib/Globals/enc_handle.c) -and
            !(has_re 'protected_input|input_cmd_obj->skip_frame|bool has_protected_event = false;' Source/Lib/Globals/enc_handle.c) -and
            (@(Select-String -CaseSensitive '^    if \(0\) \{$' Source/Lib/Codec/resource_coordination_process.c).Count -eq 1) -and
            !(has_re '= context_ptr->pending_frame_skip|pcs->frame_skip_' Source/Lib/Codec/resource_coordination_process.c))) {
        die "SVT-AV1 frame skip anchors moved"
    }

    finish_lib SVT-AV1 SVT-AV1
}

function build_svtav2 {
    if (!(enter SVT-AV2)) { return }

    svt_common svt_av2_config_macros.h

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
    if (!((@(Select-String -CaseSensitive '^    if \(0\) \{$' Source/Lib/Globals/enc_handle.c).Count -eq 3) -and
            (@(Select-String -CaseSensitive '^            if \(1\) \{$' Source/Lib/Globals/enc_handle.c).Count -eq 2) -and
            !(has 'svt_av2_verify_settings(scs)' Source/Lib/Globals/enc_handle.c))) {
        die "SVT-AV2 input path anchors moved"
    }
    # lp 1: send runs the kernels to the end; get only pops (no 2nd, empty run per frame)
    sedx '/^    if (enc_handle->single_thread && !svt_fifo_has_items_st(enc_handle->output_stream_buffer_consumer_fifo_ptr)) {$/,/^    }$/d' Source/Lib/Globals/enc_handle.c

    finish_lib SVT-AV2 SVT-AV2
}

function pgo_tag($tree) {
    if ($env:pgo -ceq 'off' -or ($tree -and !(trained $tree))) { return 'off' }
    $clips = if ($pgo_clips) { $pgo_clips -join ' ' } else { 'sintel clip' }
    $au = if ($pgo_audio) { $pgo_audio -join ' ' } else { 'sintel audio' }
    $v = "${pgo_frames} frames, ${pgo_res}, ${clips}"
    if (!$tree) { "cs-pgo ${env:cs_pgo}, ${v}, ${au}" }
    elseif ($tree -ceq 'opus') { "cs-pgo ${env:cs_pgo}, ${au}" }
    elseif ($tree -ceq 'FFmpeg') { "cs-pgo ${env:cs_pgo}, sintel avc & hevc" }
    else { "cs-pgo ${env:cs_pgo}, ${v}, -p $($pgo_params[$ENC_OF[(run_of $tree)]])" }
}

function tag_file($tree) {
    $a = $ARTIFACT[$tree]
    "${BUILD_DIR}/${tree}/$($a.Substring(0, $a.LastIndexOf('/') + 1))pgo.txt"
}

function stamp($tree, $tag) {
    $f = tag_file $tree
    $null = New-Item -ItemType Directory -Force $f.Substring(0, $f.LastIndexOf('/'))
    [IO.File]::WriteAllText($f, $tag)
}

function pgo_bd {
    $u = 'https://github.com/emrakyz/xav-test-files/releases/download/sintelv1'
    $sums = @{
        'a.mp4' = '82172ed14d0177bd9b7ee9faad5f7f988abbafa700d1a51bd54451450cfc9e96'
        'a.mkv' = 'ff39b9be1083731ad5e633defe36b308a489d8679767bd0b1005ddf568fcf816'
    }
    loginf b "Downloading PGO training Blu-ray"
    curl -fL --output-dir "${BUILD_DIR}/pgo" --remote-name-all "${u}/a.mp4" "${u}/a.mkv"
    foreach ($f in $sums.Keys) {
        if ((Get-FileHash -Algorithm SHA256 "${BUILD_DIR}/pgo/${f}").Hash -ne $sums[$f]) {
            die 'PGO Blu-ray download corrupt'
        }
    }
}

# memory of next encoder to end
function pgo_next($jobs) {
    $job = Wait-Job -Any -Id @($jobs.Keys)
    if ($job.State -cne 'Completed' -or (Receive-Job $job)) { exit 1 }
    $jobs[$job.Id]
    $jobs.Remove($job.Id)
}

# 1 profile/pass for all runs; libs cut own functions
function pgo_run($stage, $clips) {
    $pd = "${BUILD_DIR}/pgo"
    $env:LLVM_PROFILE_FILE = "${pd}/${stage}-%p.profraw"
    $free = (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory * 1KB - 1GB
    $w, $h = $pgo_res -split 'x'
    $used = 0
    $jobs = @{}
    foreach ($t in $pgo_runs) {
        if ($t -ceq 'FFmpeg') {
            foreach ($v in 'a.mp4', 'a.mkv') {
                & $XAV_BIN --sc-only -s "${pd}/FFmpeg-${stage}-${v}_scd.txt" "${pd}/${v}" `
                    "${pd}/FFmpeg-${stage}.mkv" > $null
            }
            continue
        }
        if ($t -ceq 'opus') {
            $au = @(if ($pgo_audio) { $pgo_audio } else { "${pd}/a.mp4" })
            for ($i = 0; $i -lt $au.Count; $i++) {
                foreach ($m in 'auto', 'norm') {
                    & $XAV_BIN -a "${m} all" $au[$i] "${pd}/opus-${stage}-${i}-${m}.mkv" > $null
                }
            }
            continue
        }
        $e = $ENC_OF[$t]
        $par = $pgo_params[$e]
        $k, $q = -split $PGO_CRF[$e]
        if (" ${par} " -cmatch "^(.*) ${k} ([^ ]+)( .*)$") { $par = $Matches[1] + $Matches[3]; $q = $Matches[2] }
        $tqa = @()
        if (tq) { $tqa = '-t', '78-82', '-f', "${q}-${q}" } else { $par += " ${k} ${q}" }
        $null = New-Item -ItemType Directory -Force "${pd}/${e}-${stage}"
        $runs = @(for ($i = 0; $i -lt $clips.Count; $i++) {
            , (@('-e', $e, '-p', $par) + $tqa + @('-s', "${pd}/scd.txt", $clips[$i], "${pd}/${e}-${stage}/${i}.mkv"))
        })
        # side by side while free memory lasts
        $need = ($PGO_MEM[$t][0] * $pgo_frames + $PGO_MEM[$t][1]) * 3 * [double]$w * $h / 10
        while ($jobs.Count -and $used + $need -gt $free) { $used -= pgo_next $jobs }
        $job = Start-ThreadJob -ThrottleLimit 6 -ArgumentList $XAV_BIN, $runs {
            param($bin, $runs)
            foreach ($r in $runs) {
                & $bin @r > $null
                if ($LASTEXITCODE) { return $LASTEXITCODE }
            }
        }
        $jobs[$job.Id] = $need
        $used += $need
    }
    while ($jobs.Count) { $used -= pgo_next $jobs }
    $env:LLVM_PROFILE_FILE = $null
}

function pgo_use($tree) {
    $t = "${BUILD_DIR}/${tree}"
    $prof = "${BUILD_DIR}/pgo/${tree}.profdata"
    $cs = @()
    if ($env:cs_pgo -ceq 'on') {
        $cs = '-cspgo-kind=cspgo-instr-gen-pipeline', '-cs-profilegen-file=default_%m.profraw', $VP_NODES
    }
    own $tree "-fprofile-use=${prof}" "${t}/pgo/$(Split-Path -Leaf $ARTIFACT[$tree])" -pgo-kind=pgo-instr-use-pipeline `
        "-profile-file=${prof}" @cs
}

# lib last, cleanup_existing done mark
function pgo_final($tree) {
    $t = "${BUILD_DIR}/${tree}"
    $a = $ARTIFACT[$tree]
    $prof = "${BUILD_DIR}/pgo/${tree}.cs.profdata"
    stamp $tree (pgo_tag $tree)
    if ($env:cs_pgo -ceq 'on') {
        lto_lib $tree "${t}/pgo/bc.a" "${t}/${a}" -pgo-kind=pgo-instr-use-pipeline "-profile-file=${prof}" `
            -cspgo-kind=cspgo-instr-use-pipeline
    } else {
        Move-Item -Force "${t}/pgo/$(Split-Path -Leaf $a)" "${t}/${a}"
    }
    Remove-Item -Recurse -Force "${t}/pgo"
}

# <tree> <out> <profiles>; own functions only, named by instrumented lib counters (static -;<>/"' & colons as _)
function cut_prof($tree, $f) {
    $names = "${BUILD_DIR}/pgo/${tree}.names"
    (& ${env:NM} --format=just-symbols "${BUILD_DIR}/${tree}/pgo/$(Split-Path -Leaf $ARTIFACT[$tree])").Where{
        $_.StartsWith('__profc_') }.ForEach{ $_.Substring(8) } | Add-Content $names
    $k = [Collections.Generic.HashSet[string]]::new([string[]](Get-Content $names))
    $recs = ((llvm-profdata merge --text @args -o -) -join "`n") -split "`n`n"
    $first = [Collections.Generic.List[string]]($recs[0] -split "`n")
    $head = @(while ($first.Count -and $first[0] -match '^[#:]') { $first[0]; $first.RemoveAt(0) })
    $recs[0] = $first -join "`n"
    $keep = $recs.Where{
        $t = ($_ -split "`n", 2)[0]
        if ($t.Contains(';')) { $t = $t -replace '[-:;<>/"'']', '_' }
        $k.Contains($t)
    }
    [IO.File]::WriteAllText("${f}.cut", ((@($head) + ($keep -join "`n`n")) -join "`n") + "`n")
    llvm-profdata merge "${f}.cut" -o $f
}

function pgo_train {
    if (!$pgo_trees) { return }
    $pd = "${BUILD_DIR}/pgo"
    $clips = @(if ($pgo_clips) { $pgo_clips } else { "${pd}/a.mp4" })
    [IO.File]::WriteAllText("${pd}/scd.txt", "0`n${pgo_frames}`n")
    # training builds, running encoders only; libs hold every counter
    $light = $base_features + @($pgo_runs.Where{ $ENC_OF.ContainsKey($_) -and $_ -cne 'SVT-AV1' }.ForEach{
            '--features', $ENC_OF[$_].Replace('-', '')
        })
    if (tq) { $light += '--features', 'vship' }
    loginf b "Running PGO training"
    $script:logfile = "${TMP}/build_pgo_${env:XAV_PID}.log"
    & {
        $env:XAV_PGO_FRAMES = $pgo_frames
        $env:XAV_PGO_RES = $pgo_res
        $env:XAV_PGO = 'gen'
        cargo build --release @light
        pgo_run ir $clips
        llvm-profdata merge --sparse=true (Get-ChildItem "${pd}/ir-*.profraw").FullName -o "${pd}/ir.profdata"
        foreach ($t in $pgo_trees) {
            cut_prof $t "${pd}/${t}.profdata" "${pd}/ir.profdata"
            bg pgo_use $t
        }
        while ($proc = wait_n) {
            if ($proc.ExitCode) { exit 1 }
        }

        if ($env:cs_pgo -ceq 'on') {
            $env:XAV_PGO = 'cs'
            cargo build --release @light
            pgo_run cs $clips
            llvm-profdata merge --sparse=true (Get-ChildItem "${pd}/cs-*.profraw").FullName -o "${pd}/cs.profdata"
            foreach ($t in $pgo_trees) {
                cut_prof $t "${pd}/${t}.cs.profdata" "${pd}/${t}.profdata" "${pd}/cs.profdata"
            }
        }
        $env:XAV_PGO = $env:XAV_PGO_FRAMES = $env:XAV_PGO_RES = $null
        # stamps need main settings, no jobs
        foreach ($t in $pgo_trees) { pgo_final $t }
    } >> $logfile 2>&1
    Remove-Item -Recurse -Force $pd
    Remove-Item $logfile
    loginf g "PGO training complete"
}

function build_avm {
    if (!(enter avm 'AVM (AV2 + TFLite)')) { return }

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
    sedx 's/if (!ctx || (img \&\& !duration))/if (0)/' avm/src/avm_encoder.c
    sedx 's/if (!ctx->iface || !ctx->priv)/if (0)/g' avm/src/avm_encoder.c
    sedx 's/if (!(ctx->iface->caps \& AVM_CODEC_CAP_ENCODER))/if (0)/g' avm/src/avm_encoder.c
    sedx 's/if (!iter)/if (0)/' avm/src/avm_encoder.c
    sedx 's|^                                    const avm_image_t \*img) {$|                                    const avm_image_t *img) { return AVM_CODEC_OK;|' av2/av2_cx_iface.c
    sedx 's|^                                       const struct av2_extracfg \*extra_cfg) {$|                                       const struct av2_extracfg *extra_cfg) { return AVM_CODEC_OK;|' av2/av2_cx_iface.c
    sedx '/^static avm_codec_err_t encoder_encode(/,/^    if (res == AVM_CODEC_OK) {$/s|^    if (res == AVM_CODEC_OK) {$|    if (ctx->cx_data == NULL) {|' av2/av2_cx_iface.c

    # gemmlowp hands cl switches to win compilers; avm unpacks on every configure
    sedx 's|^    execute_process(COMMAND bash -c "${EXTRACT_DEPS_TO_BUILD}")$|&\n    execute_process(COMMAND sed -i "/add_definitions(.bigobj/d" ${CMAKE_BINARY_DIR}/gemmlowp/contrib/CMakeLists.txt)|' CMakeLists.txt

    # FLATBUFFERS_LOCALE_INDEPENDENT; posix strtof_l for a gnu-style driver; headers key on _MSC_VER
    # tflite bounds are infinite, fast math makes checks random
    cm -B build `
        "-DCMAKE_C_FLAGS=${env:CFLAGS} -fno-finite-math-only" `
        "-DCMAKE_CXX_FLAGS=${env:CXXFLAGS} -fno-finite-math-only" `
        -DBUILD_SHARED_LIBS=OFF `
        -DENABLE_APPS=0 `
        -DENABLE_EXAMPLES=0 `
        -DENABLE_TOOLS=0 `
        -DENABLE_TESTS=0 `
        -DENABLE_DOCS=0 `
        -DENABLE_NASM=1 `
        -DCONFIG_AV2_ENCODER=1 `
        -DCONFIG_AV2_DECODER=0 `
        -DCONFIG_WEBM_IO=0 `
        -DCONFIG_RUNTIME_CPU_DETECT=0 `
        -DCONFIG_MULTITHREAD=0 `
        -DCONFIG_LIBYUV=0 `
        -DCONFIG_LANCZOS_RESAMPLE=0 `
        -DCONFIG_SPATIAL_RESAMPLING=0 `
        -DCONFIG_12BIT_PROFILE=0 `
        -DCONFIG_DENOISE=0 `
        "-DENABLE_AVX512=$([int](target_avx512))" `
        -DFLATBUFFERS_LOCALE_INDEPENDENT=1 `
        -DCONFIG_TENSORFLOW_LITE=1

    # tflite deps unpacked by conf above
    # isa tests read -march const; lto keeps 1 kernel tier
    foreach ($xnn in (Get-ChildItem build/XNNPACK/src/configs/*.c).FullName.Replace('\', '/')) {
        if (!(has 'hardware_config->use_x86_' $xnn)) { continue }
        sedx -E 's/hardware_config->use_x86_([a-z0-9_]+)/XAV_XNN_\U\1/g' $xnn
        use_isa_header $xnn
    }
    # ruy compile only one x86 march path
    sedx 's@^constexpr Path kDefaultArchPaths = Path::kAvx | Path::kAvx2Fma | Path::kAvx512;$@constexpr Path kDefaultArchPaths = XAV_AVX512 ? Path::kAvx512 : Path::kAvx2Fma; /* xav: -march tier */@' build/ruy/ruy/path.h
    if (!((has 'xav: -march tier' build/ruy/ruy/path.h) -and !(has 'hardware_config->use_x86_' build/XNNPACK/src/configs/*.c))) {
        die "AVM tflite (xnnpack/ruy) anchors moved"
    }
    use_isa_header build/ruy/ruy/path.h

    ninja -C build avm

    $mri = @('create build/libavm_full.a', 'addlib build/avm.lib')
    $mri += (Get-ChildItem build -Recurse -Filter *.lib | Where-Object Name -ne avm.lib).ForEach{ "addlib $($_.FullName.Replace('\', '/'))" }
    $mri + 'save' + 'end' | & ${env:AR} -M

    loginf g "AVM built successfully"
}

function build_vvenc {
    if (!(enter vvenc 'VVenC')) { return }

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
    sedx -e '/^  accessUnit->cts             = 0;$/d' -e '/^  accessUnit->dts             = 0;$/d' `
        -e '/^  accessUnit->ctsValid        = false;$/d' -e '/^  accessUnit->dtsValid        = false;$/d' `
        -e '/^  accessUnit->sliceType       = VVENC_NUMBER_OF_SLICE_TYPES;$/d' `
        -e '/^  accessUnit->refPic          = false;$/d' -e '/^  accessUnit->temporalLayer   = 0;$/d' `
        -e '/^  accessUnit->poc             = 0;$/d' -e '/^  accessUnit->status          = 0;$/d' `
        -e '/accessUnit->infoString\[0\]/d' source/Lib/vvenc/vvenc.cpp
    sedx '/^VVENC_DECL void vvenc_accessUnit_reset/,/^}/s|^  if( nullptr == accessUnit )$|  if( false )|' source/Lib/vvenc/vvenc.cpp
    sedx 's|^  if ( ! bflag )$|  if ( true )|' source/Lib/vvenc/vvencCfg.cpp
    sedx 's/m_nalUnitData\.str()\.c_str()/m_nalUnitData.view().data()/g' source/Lib/vvenc/vvencimpl.cpp
    sedx 's/m_nalUnitData\.str()\.size()/m_nalUnitData.view().size()/g' source/Lib/vvenc/vvencimpl.cpp source/Lib/EncoderLib/EncGOP.cpp
    sedx '/xPrintPictureInfo ( pic, au, digestStr, m_pcEncCfg->m_printFrameMSE, isEncodeLtRef );/d' source/Lib/EncoderLib/EncGOP.cpp
    sedx '/xCalcDistortion( pic, \*slice->sps );/d' source/Lib/EncoderLib/EncPicture.cpp
    sedx 's|^#define CHECK(c,x)          if(c){ THROW(x); }$|#define CHECK(c,x)|' source/Lib/CommonLib/TypeDef.h
    # EncSlice calls xDeblockArea<>, implicitly instantiated in LoopFilter.cpp only; pgo inlining there drops symbol
    [IO.File]::AppendAllText("${BUILD_DIR}/vvenc/source/Lib/CommonLib/LoopFilter.cpp", @'
template void vvenc::LoopFilter::xDeblockArea<vvenc::EDGE_VER>(const vvenc::CodingStructure&, const vvenc::UnitArea&,
    const vvenc::ChannelType, vvenc::PelUnitBuf&) const;
template void vvenc::LoopFilter::xDeblockArea<vvenc::EDGE_HOR>(const vvenc::CodingStructure&, const vvenc::UnitArea&,
    const vvenc::ChannelType, vvenc::PelUnitBuf&) const;
'@.Replace("`r", '') + "`n")

    # init x86 switches read march const; lto keeps 1 tier
    sedx '/^X86_VEXT read_x86_extension_flags( X86_VEXT request )$/{n;s|^{$|{\
  return XAV_VVENC_VEXT; /* xav: -march tier */|}' source/Lib/CommonLib/x86/CommonDefX86.cpp
    use_isa_header source/Lib/CommonLib/x86/CommonDefX86.cpp

    finish_lib vvenc VVenC
}

function build_x265 {
    if (!(enter x265_git 'x265')) { return }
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
    @'

extern "C" void xav_x265_setup(x265_param *param) { X265_NS::x265_setup_primitives(param); }
'@ >> common/primitives.cpp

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
    sedx '/^class FrameEncoder : public WaveFront, public Thread$/,/^public:$/s|^public:$|public:\n\n    /* xav: nothing here is threaded; threadMain is only this encoder''s setup now */\n    void setupInPlace() { threadMain(); }\n|' encoder/frameencoder.h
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
    @'

# xav: dse
set_source_files_properties(x86/asm-primitives.cpp PROPERTIES COMPILE_OPTIONS
    "-fno-lto;-fno-whole-program-vtables;-mllvm;-dse-memoryssa-scanlimit=100000;-mllvm;-dse-memoryssa-walklimit=100000;-mllvm;-dse-memoryssa-defs-per-block-limit=100000;-mllvm;-dse-memoryssa-path-check-limit=100000")
'@ >> common/CMakeLists.txt

    # msvc stl is c++14 at least; .rc is dll's & cli's & version wants tag (clone is shallow)
    sedx 's/-std=gnu++98/-std=gnu++14/; s/^if(CMAKE_RC_COMPILER)$/if(0)/' CMakeLists.txt

    finish_lib x265_git x265
}

function build_x264 {
    if (!(enter x264)) { return }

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

    # its windows link flags are gnu ld's; lld-link takes --image-base's value for input file
    # binutils no exist; strings is llvm's
    sedx '/-Wl,--high-entropy-va\|-Wl,--dynamicbase\|-Wl,--image-base/d; s/\${cross_prefix}strings/llvm-strings/g' configure

    finish_lib x264 x264
}

function build_dsv2 {
    if (!(enter Digital-Subband-Video-2 DSV2)) { return }

    # asserts & logs out
    sedx -e 's/^#if 1$/#if 0/' -e 's/if (level <= dsv_get_log_level())/if (0)/' src/dsv.h
    # probe memory is ours
    sedx '/dsv_buf_free(buffer);/d' src/dsv_decoder.c

    finish_lib Digital-Subband-Video-2 DSV2
}

function build_vvdec {
    if (!(enter vvdec 'VVdeC')) { return }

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

    finish_lib vvdec 'VVdeC'
}

function setup_toolchain {
    $env:CC = 'clang'
    $env:CXX = 'clang++'
    $env:AR = 'llvm-ar'
    $env:NM = 'llvm-nm'
    $env:RANLIB = 'llvm-ranlib'
    $env:STRIP = 'llvm-strip'
    $env:VULKAN_SDK = "${BUILD_DIR}/vulkan/install"

    # build.sh's set minus what clang reports unused for a coff target + static crt
    $env:COMMON_FLAGS = '-O3 -ffast-math -march=native -mtune=native ' +
        '-flto=full -fms-runtime-lib=static ' +
        '-fno-stack-protector -fno-sanitize=all ' +
        '-fno-dwarf2-cfi-asm -fno-pic -fno-pie -fno-unwind-tables ' +
        '-fno-asynchronous-unwind-tables -fno-stack-check ' +
        '-fno-threadsafe-statics -mno-retpoline -mno-lvi-cfi ' +
        '-mharden-sls=none -mno-lvi-hardening -ftls-model=local-exec ' +
        '-fno-use-cxa-atexit -D_FORTIFY_SOURCE=0 -fvisibility=hidden -fvisibility-inlines-hidden -fwhole-program-vtables'
    $env:CFLAGS = "${env:COMMON_FLAGS}"
    $env:CXXFLAGS = "${env:COMMON_FLAGS}"
    # include:_tls_used; local-exec drops _tls_index ref that makes crt bring tls dir
    # xav lto link options too, cfgs must match
    $env:LDFLAGS = '-fuse-ld=lld -Wl,-opt:ref,-opt:icf,-opt:lldlto=3,-include:_tls_used' +
        ' -Wl,-mllvm:-inline-threshold=1000,-mllvm:-enable-ext-tsp-block-placement,-mllvm:-extra-vectorizer-passes'

    # cmake defaults to msbuild & dll crt; sdk rc is not on PATH, llvm's is
    $env:CMAKE_GENERATOR = 'Ninja'
    $env:CMAKE_TOOLCHAIN_FILE = "${BUILD_DIR}/xav.cmake"
    'set(CMAKE_MSVC_RUNTIME_LIBRARY MultiThreaded)', 'set(CMAKE_RC_COMPILER llvm-rc)', 'set(CMAKE_CXX_SCAN_FOR_MODULES OFF)' > "${env:CMAKE_TOOLCHAIN_FILE}"

    write_isa_header
}

# march decides asm tiers not host; dump once
function target_has($f) {
    if (!$TARGET_MACROS) { $script:TARGET_MACROS = '' | & ${env:CC} (-split ${env:COMMON_FLAGS}) -dM -E -x c - }
    $TARGET_MACROS -ccontains "#define __${f}__ 1"
}
function target_all {
    foreach ($f in $args) { if (!(target_has $f)) { return $false } }
    $true
}
function target_avx512 { target_all AVX512F AVX512CD AVX512BW AVX512DQ AVX512VL }
function target_avx512icl {
    (target_avx512) -and (target_all AVX512VBMI AVX512VBMI2 AVX512VNNI AVX512BITALG AVX512VPOPCNTDQ GFNI VAES VPCLMULQDQ AVX512IFMA)
}

# const cpu dispatch; march allows/drops below/above; no runtime cpuid
function write_isa_header {
    $h = @('#ifndef XAV_ISA_H', '#define XAV_ISA_H')
    foreach ($f in -split 'AES PCLMUL XOP FMA4 bdver4 AVXVNNI GFNI VAES VPCLMULQDQ AVX512F AVX512CD AVX512BW AVX512DQ AVX512VL AVX512IFMA AVX512VBMI AVX512VBMI2 AVX512VNNI AVX512BITALG AVX512VPOPCNTDQ AVX512FP16 AMX_TILE AMX_INT8') {
        $h += "#define XAV_$($f.ToUpper()) $([int](target_has $f))"
    }
    $h += @'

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
'@
    $h + '#endif' > "${BUILD_DIR}/xav_isa.h"
}

#  xav_isa.h into given sources (abspath)
function use_isa_header { sed -i "1i #include `"${BUILD_DIR}/xav_isa.h`"" @args }

$ENCODER_NAMES = @('SVT-AV2', 'AVM', 'VVenC', 'x265', 'x264', 'DSV2', 'FFV1')
$ENCODER_FEATS = @('svtav2', 'avm', 'vvenc', 'x265', 'x264', 'dsv2', 'ffv1')
$ENC_ON = @{}
foreach ($i in $ENCODER_FEATS) { $ENC_ON[$i] = 0 }

$SVT_FORK_NAMES = @('hdr', 'essential', 'mainline')
$SVT_FORK_URLS = @(
    'https://github.com/juliobbv-p/svt-av1-hdr'
    'https://github.com/nekotrix/SVT-AV1-Essential'
    'https://github.com/AOMediaCodec/SVT-AV1'
)

# pgo & cs_pgo in env, read by jobs
$mode_choice = 1
$fork_idx = 0
$pgo_frames = '129'
$pgo_res = '1024x576'
$pgo_clips = @()
$pgo_audio = @()
$pgo_params = @{
    'svt-av1' = '--preset 1'; 'svt-av2' = '--preset 2'; 'x264' = '--preset medium'; 'x265' = '--preset medium'
    'vvenc' = '--preset medium'; 'dsv2' = ''
}

function check_cpu {
    if ([Runtime.Intrinsics.X86.Avx2]::IsSupported) { return }
    loginf r "xav needs an x86-64 CPU with ${B}AVX2${R} (Intel Haswell (2013) / AMD Excavator (2015) or newer)"
    Write-Host "${C}Your CPU:${W} $((Get-CimInstance Win32_Processor).Name)${N}"
    exit 1
}

function usage {
    Write-Host @"
Usage: build\build.ps1 [options]        none: interactive

  --tq on|off                 Target Quality Feature (on)
  --encoders LIST             besides svt-av1, comma separated: svt-av2,avm,vvenc,x265,x264,dsv2,ffv1 or all (none)
  --svt-av1-fork NAME         ${SVT_FORK_NAMES} ($($SVT_FORK_NAMES[$fork_idx]))
  --update-deps               re-clone the built trees & newest toolchain too (the update prompt's Y)

  --pgo on|off                PGO of svt-av1, svt-av2, x264, x265, vvenc, dsv2, opus & H.264 Decoder (${env:pgo})
                              tq: their probes' decoders too: dav1d, dav2d, vvdec & H.264/HEVC
  --cs-pgo on|off             context-sensitive 2nd PGO pass (slower to compile) (${env:cs_pgo})
  --pgo-content PATH          y4m/mkv/mp4 clip or a folder of them (sintel blu-ray)
  --pgo-audio PATH            mkv/mka/mp4/m4a/m2ts/ts file or a folder of them, first 60 s (sintel blu-ray)
  --pgo-frames N              frames per clip, 17-300, TQ needs 17+ (${pgo_frames})
  --pgo-res WxH               black bars off, then crop/downscale to it, never up (${pgo_res})
  --pgo-params-svt-av1 "..."  ($($pgo_params['svt-av1']))
  --pgo-params-svt-av2 "..."  ($($pgo_params['svt-av2']))
  --pgo-params-x264 "..."     ($($pgo_params['x264']))
  --pgo-params-x265 "..."     ($($pgo_params['x265']))
  --pgo-params-vvenc "..."    ($($pgo_params['vvenc']))
  --pgo-params-dsv2 "..."     ($($PGO_CRF['dsv2']))
"@
}

function opts {
    # help before options apply, shows defaults
    if ($ARGV -ccontains '-h' -or $ARGV -ccontains '--help') {
        usage
        exit 0
    }
    for ($i = 0; $i -lt $ARGV.Count; $i++) {
        $o = $ARGV[$i]
        if (!$o.StartsWith('--')) { die "unknown argument: ${o}" }
        $o, $v = $o.Substring(2) -split '=', 2
        if ($o -ceq 'update-deps') {
            $script:UPDATE = $true
            continue
        }
        if ($null -eq $v) {
            if (++$i -ge $ARGV.Count) { die "--${o} needs a value" }
            $v = $ARGV[$i]
        }
        switch -CaseSensitive ($o) {
            { $_ -cin 'tq', 'pgo', 'cs-pgo' -and $v -cnotin 'on', 'off' } { die "--${o}: on or off" }
            'tq' { $script:mode_choice = if ($v -ceq 'on') { 1 } else { 2 } }
            'pgo' { $env:pgo = $v }
            'cs-pgo' { $env:cs_pgo = $v }
            'encoders' {
                foreach ($e in $v -split ',' -ne '' -cne 'svt-av1') {
                    $f = $e.Replace('-', '')
                    if ($e -ceq 'all') { $ENCODER_FEATS.ForEach{ $ENC_ON[$_] = 1 } }
                    elseif ($ENC_ON.ContainsKey($f)) { $ENC_ON[$f] = 1 }
                    else { die "--encoders: ${e} is not svt-av2, avm, vvenc, x265, x264, dsv2, ffv1 or all" }
                }
            }
            'svt-av1-fork' {
                $script:fork_idx = [array]::IndexOf($SVT_FORK_NAMES, $v)
                if ($fork_idx -lt 0) { die "--svt-av1-fork: ${SVT_FORK_NAMES}" }
            }
            'pgo-content' {
                $script:pgo_clips = @(Get-ChildItem -File -LiteralPath $v -ErrorAction Ignore |
                    Where-Object Extension -in '.y4m', '.mkv', '.mp4' | Sort-Object Name |
                    ForEach-Object { $_.FullName.Replace('\', '/') })
                if (!$pgo_clips) { die "--pgo-content: no y4m/mkv/mp4 clip: ${v}" }
            }
            'pgo-audio' {
                $script:pgo_audio = @(Get-ChildItem -File -LiteralPath $v -ErrorAction Ignore |
                    Where-Object Extension -in '.mkv', '.mka', '.mp4', '.m4a', '.m2ts', '.ts' | Sort-Object Name |
                    ForEach-Object { $_.FullName.Replace('\', '/') })
                if (!$pgo_audio) { die "--pgo-audio: no mkv/mka/mp4/m4a/m2ts/ts file: ${v}" }
            }
            'pgo-frames' {
                if ($v -cnotmatch '^(1[7-9]|[2-9][0-9]|[12][0-9]{2}|300)$') { die '--pgo-frames: 17-300' }
                $script:pgo_frames = $v
            }
            'pgo-res' {
                if ($v -cnotmatch '^([1-9][0-9]{1,2}[02468])x([1-9][0-9]{1,2}[02468])$' -or [int]$Matches[1] -lt 256 -or
                    [int]$Matches[1] -gt 7680 -or [int]$Matches[2] -lt 144 -or [int]$Matches[2] -gt 4320) {
                    die '--pgo-res: even WxH within 256x144-7680x4320'
                }
                $script:pgo_res = $v
            }
            { $_.StartsWith('pgo-params-') } {
                if (!$pgo_params.ContainsKey($_.Substring(11))) { die "unknown option: --${o}" }
                $pgo_params[$_.Substring(11)] = $v
            }
            default { die "unknown option: --${o}" }
        }
    }
}

function main {
    $env:pgo = $env:cs_pgo = 'on'
    opts
    check_cpu
    $script:interactive = !$ARGV.Count

    $script:BUILD_MODES = @(
        'With TQ'
        'Without TQ'
    )

    if ($interactive) {
        show_build_menu

        while ($true) {
            Write-Host -NoNewline "${C}Build Mode: ${N}"
            $script:mode_choice = Read-Host
            if ($mode_choice -match '^[1-2]$') { break }
        }
        $script:mode_choice = [int]$mode_choice
    } else {
        install_deps
        ensure_rustup_nightly
        detect_deps
    }
    loginf g "Mode: $($BUILD_MODES[$mode_choice - 1])"

    if ($interactive) { select_encoders }

    $base_features = @('--no-default-features')
    if (${env:HW} -eq 'cuda') { $base_features += '--features', 'cuda' }
    if (${env:HW} -eq 'd3d11va') { $base_features += '--features', 'intel' }
    $cargo_features = @()
    if (tq) { $cargo_features += '--features', 'vship' }

    $enc_list = 'SVT-AV1'
    for ($i = 0; $i -lt $ENCODER_FEATS.Count; $i++) {
        if (on $ENCODER_FEATS[$i]) {
            $enc_list += ", $($ENCODER_NAMES[$i])"
            $cargo_features += '--features', $ENCODER_FEATS[$i]
        }
    }
    loginf g "Encoders: ${enc_list}"

    loginf g "Hwdec backend: ${env:HW}"

    if ($interactive) {
        Write-Host "`n${C}Select SVT-AV1 fork:${N}"
        for ($i = 0; $i -lt $SVT_FORK_NAMES.Count; $i++) {
            Write-Host "  ${Y}$($i + 1)) ${P}$($SVT_FORK_NAMES[$i])${N}"
        }
        Write-Host
        while ($true) {
            Write-Host -NoNewline "${C}Fork: ${N}"
            $fork_choice = Read-Host
            if ($fork_choice -match '^[1-3]$') { break }
        }
        $script:fork_idx = [int]$fork_choice - 1
    }
    $env:svt_fork_name = $SVT_FORK_NAMES[$fork_idx]
    if (${env:svt_fork_name} -eq 'essential') { $base_features += '--features', 'svt-essential' }
    $cargo_features = $base_features + $cargo_features
    $script:svt_fork_url = $SVT_FORK_URLS[$fork_idx]
    loginf g "SVT-AV1 fork: ${env:svt_fork_name}"

    loginf g "PGO: $(pgo_tag)"

    cleanup_existing

    setup_toolchain

    clone_phase

    $script:pgo_trees = @($TREES.Where{ (trained $_) -and (want $_) -and !(built $_) })
    # tq decoders train on encoder runs
    $script:pgo_runs = @($pgo_trees.ForEach{ run_of $_ } | Select-Object -Unique)
    $env:pgo_trees = $pgo_trees -join ' '
    if ($pgo_trees) {
        Remove-Item -Recurse -Force -ErrorAction Ignore "${BUILD_DIR}/pgo"
        $null = New-Item -ItemType Directory "${BUILD_DIR}/pgo"
        if (($pgo_runs -ceq 'FFmpeg') -or (!$pgo_clips -and $pgo_runs.Where{ $ENC_OF.ContainsKey($_) }) -or
            (!$pgo_audio -and ($pgo_runs -ceq 'opus'))) { bg pgo_bd }
    }

    if (want SVT-AV2) { bg build_svtav2 }
    if (want dav2d) { bg build_dav2d }
    if (want avm) { bg build_avm }
    if (want vvenc) { bg build_vvenc }
    if (want vvdec) { bg build_vvdec }
    if (want x265_git) { bg build_x265 }
    if (want x264) { bg build_x264 }
    if (want Digital-Subband-Video-2) { bg build_dsv2 }

    bg build_opus
    bg build_svtav1
    bg build_dav1d
    $PID_DAV1D = $JOBS[-1]
    if (${env:HW} -eq 'cuda') { bg build_nvheaders } else { bg build_vulkan }
    $PID_HW = $JOBS[-1]

    # reaped as they end; one fail ends run; ffmpeg & vship start after dav1d & hw headers in
    $deps = 2
    while ($proc = wait_n) {
        if ($proc.ExitCode) { exit 1 }
        if (($proc -eq $PID_DAV1D -or $proc -eq $PID_HW) -and --$deps -eq 0) {
            bg build_ffmpeg
            if (want Vship) { bg build_vship }
        }
    }

    cd "${XAV_DIR}"

    loginf b "Configuring cargo"
    Copy-Item ".cargo/win.toml" ".cargo/config.toml"
    # rust and build.rs asm pick must target native cpu
    $march = (-split ${env:COMMON_FLAGS} -like '-march=*')[0].Substring(7)
    sed -i "s/target-cpu=[A-Za-z0-9_.-]*/target-cpu=${march}/g" ".cargo/config.toml"
    # rustflags from the caller's environment would replace (or add to) the config's
    $env:RUSTFLAGS = $env:CARGO_ENCODED_RUSTFLAGS = $env:CARGO_BUILD_RUSTFLAGS = $env:CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_RUSTFLAGS = $null

    # build scripts are dll crt; vcruntime140.dll comes with vs studio, not windows
    $env:PATH += ";${env:VCToolsInstallDir}bin\Hostx64\x64"

    pgo_train

    loginf b "Building XAV"

    $script:logfile = "${TMP}/build_cargo_${env:XAV_PID}.log"

    # final link only, rust bitcode in one lto with c libs; split lto units, clang full lto default
    cargo build --release --config 'build.rustflags=["-C", "linker-plugin-lto", "-Z", "split-lto-unit"]' @cargo_features `
        > "${logfile}" 2>&1

    Remove-Item "${logfile}"
    loginf g "Build complete: ${XAV_BIN}"
    Get-Item $XAV_BIN | Out-Host

    $bin = "${HOME}\.local\bin"
    $null = New-Item -ItemType Directory -Force $bin
    Copy-Item $XAV_BIN $bin
    loginf g "Copied to: ${bin}\xav.exe"
    # no user dir on PATH by default; add one for next terminals
    $dirs = @([Environment]::GetEnvironmentVariable('PATH', 'User') -split ';' | Where-Object { $_ })
    if ($dirs -notcontains $bin) {
        [Environment]::SetEnvironmentVariable('PATH', ($dirs + $bin) -join ';', 'User')
        loginf g "Added to PATH: ${bin}; open a new powershell to call xav natively with xav -h"
    }
}

# trap ERR (trap statement would also cover the lines above; handle_err does not exist yet)
if ($job) {
    $jargs = @($ARGV | Select-Object -Skip 2)
    $logfile = "${TMP}/build_$((@($job -replace '^build_') + $jargs) -join '_')_${env:XAV_PID}.log"
    try { & $job @jargs >> $logfile 2>&1 } catch { handle_err $_ }
    Remove-Item -ErrorAction Ignore $logfile
    exit
}

# jobs still running end with all they started; no log stays
try { main } catch { handle_err $_ } finally {
    $JOBS | Where-Object { !$_.HasExited } | ForEach-Object { $_.Kill($true); $_.WaitForExit() }
    Remove-Item -ErrorAction Ignore "${TMP}/clone_*_${env:XAV_PID}.log", "${TMP}/build_*_${env:XAV_PID}.log"
}
