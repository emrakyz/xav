param([string]$preset = '', [string]$svt_fork = '', [string[]]$encoders = @(), [string]$job = '')

# windows has pwsh 5.1; parse there; get 7 and start over
if ($PSVersionTable.PSVersion -lt [version]'7.4') {
    if ($PSVersionTable.PSEdition -eq 'Core') {
        Write-Host 'You need PowerShell 7.4+.'
        exit 1
    }
    # 7 comes as an msix; no fixed folder; its pwsh is an alias next to winget's
    if (!(Get-Command pwsh -ErrorAction Ignore)) { winget install -e --id Microsoft.PowerShell --accept-source-agreements --accept-package-agreements }
    $argv = foreach ($i in $PSBoundParameters.GetEnumerator()) { if ($i.Value) { "-$($i.Key)"; $i.Value -join ',' } }
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @argv
    exit $LASTEXITCODE
}

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-StrictMode -Version Latest

function has_nvidia { [bool](Get-CimInstance Win32_VideoController | Where-Object PNPDeviceID -like 'PCI\VEN_10DE*') }
# cards b4 turing: device id below 1E00
function old_nvidia { [bool](Get-CimInstance Win32_VideoController | Where-Object PNPDeviceID -match '^PCI\\VEN_10DE&DEV_(0|1[0-9A-D])') }

# self-contained; nothing installed, registered or taken from the machine
# name = url ({0}: version; newest that has file), folder of exes, zip entries to take, [version when nothing lists it]
$TOOLS = [ordered]@{
    zstd         = 'https://github.com/facebook/zstd/releases/download/v{0}/zstd-v{0}-win64.zip', '', '^[^/]+/(.+)$'
    llvm         = 'https://github.com/llvm/llvm-project/releases/download/llvmorg-{0}/clang+llvm-{0}-x86_64-pc-windows-msvc.tar.zst', 'bin'
    nasm         = 'https://www.nasm.us/pub/nasm/releasebuilds/{0}/win64/nasm-{0}-win64.zip', '', '^[^/]+/(.+)$'
    cmake        = 'https://github.com/Kitware/CMake/releases/download/v{0}/cmake-{0}-windows-x86_64.zip', 'bin', '^[^/]+/(.+)$'
    ninja        = 'https://github.com/ninja-build/ninja/releases/download/v{0}/ninja-win.zip', '', '(.+)'
    meson        = 'https://github.com/mesonbuild/meson/releases/download/{0}/meson-{0}-64.msi', 'bin'
    ffmpeg       = 'https://github.com/GyanD/codexffmpeg/releases/download/{0}/ffmpeg-{0}-essentials_build.zip', '', '^[^/]+/bin/(ffmpeg\.exe)$'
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

    # msvc crt, stl & cl (nvcc host compiler), windows sdk; microsoft own archives, what its installer would unpack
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
$TMP = "${env:TEMP}".Replace('\', '/')
# "$$" a build func is other process; logs of run carry id of first
if (!$job) { $env:XAV_PID = $PID }

$env:RUSTUP_HOME = "${OPT}/rust/rustup".Replace('/', '\')
$env:CARGO_HOME = "${OPT}/rust/cargo".Replace('/', '\')
# clang, lld-link, cargo & cl take crt and sdk from here; VCINSTALLDIR set, no look for visualstudio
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
        "${OPT}/rust/rustup/toolchains/nightly-x86_64-pc-windows-msvc/bin", "${BUILD_DIR}/cuda/bin", "${env:SystemRoot}/System32", "${env:SystemRoot}",
        "${env:SystemRoot}/System32/WindowsPowerShell/v1.0", (Split-Path (Get-Command pwsh).Source) -join ';').Replace('/', '\')
}
set_path

$R = "`e[1;91m"; $B = "`e[1;94m"; $P = "`e[1;95m"; $Y = "`e[1;93m"
$N = "`e[0m"; $C = "`e[1;96m"; $G = "`e[1;92m"; $W = "`e[1;97m"

$logfile = ''
$mode_choice = 0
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
    $opts = @(); $scripts = @(); $files = @()
    for ($i = 0; $i -lt $args.Count; $i++) {
        $a = [string]$args[$i]
        if ($a -ceq '-e') { $scripts += [string]$args[++$i] }
        elseif ($a.StartsWith('-')) { $opts += $a }
        else { $files += $a }
    }
    if (!$scripts) { $scripts = @($files[0]); $files = @($files | Select-Object -Skip 1) }
    $f = "${TMP}/xav_sed_${PID}.sed"
    [IO.File]::WriteAllText($f, ($scripts -join "`n").Replace("`r", '') + "`n")
    sed.exe @opts -f $f @files
    Remove-Item $f
}

# grep -q; literal / regex
function has($text, $file) { [bool](Select-String -Quiet -CaseSensitive -SimpleMatch $text $file) }
function has_re($re, $file) { [bool](Select-String -Quiet -CaseSensitive $re $file) }

function find_bin($name) { Get-Command $name -CommandType Application -ErrorAction Ignore | Select-Object -First 1 -ExpandProperty Path }

# fn &; powershell has no fork; build func runs in its own proc
function bg($fn) {
    $proc = Start-Process pwsh "-NoProfile -File `"${PSCommandPath}`" -job ${fn}" -NoNewWindow -PassThru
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
    $env:HW = if (has_nvidia) { 'cuda' } else { 'vulkan' }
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

    foreach ($i in 'cargo', 'ffmpeg', 'clang', 'pkg-config', 'ninja', 'meson', 'cmake', 'sh', 'make') {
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

function cleanup_existing {
    $artifacts = @{
        'dav1d'            = 'install/lib/pkgconfig/dav1d.pc'
        'FFmpeg'           = 'install/lib/avcodec.lib'
        'opus'             = 'install/lib/opus.lib'
        'SVT-AV1'          = 'Bin/Release/SvtAv1Enc.lib'
        'SVT-AV2'          = 'Bin/Release/svtav2.lib'
        'dav2d'            = 'install/lib/pkgconfig/dav2d.pc'
        'vulkan'           = 'install/lib/pkgconfig/vulkan.pc'
        'nv-codec-headers' = 'install/lib/pkgconfig/ffnvcodec.pc'
        'cuda'             = 'bin/nvcc.exe'
        'Vship'            = 'libvship.a'
        'avm'              = 'build/libavm_full.a'
        'vvenc'            = 'lib/release-static/vvenc.lib'
        'vvdec'            = 'lib/release-static/vvdec.lib'
        'x265_git'         = 'source/build-xav/x265.lib'
        'x264'             = 'libx264.a'
    }

    # tree of another svt fork or hw back; not requested
    $url = & { $PSNativeCommandUseErrorActionPreference = $false; git -C "${BUILD_DIR}/SVT-AV1" config remote.origin.url 2> $null }
    if ("${url}" -ne $svt_fork_url) { $artifacts['SVT-AV1'] = '' }
    $cfg = "${BUILD_DIR}/FFmpeg/config.h"
    if (!((Test-Path $cfg) -and (has_re "^#define CONFIG_$(${env:HW}.ToUpper()) 1$" $cfg))) { $artifacts['FFmpeg'] = '' }
    $vship_hw = if (Test-Path "${BUILD_DIR}/Vship/include/libvshipSpvShaders.hpp") { 'vulkan' } else { 'cuda' }
    if ($vship_hw -ne ${env:HW}) { $artifacts['Vship'] = '' }

    $successful = @(); $incomplete = @()
    $dirs = @('dav1d', 'FFmpeg', 'opus', 'SVT-AV1')

    $dirs += if (${env:HW} -eq 'cuda') { 'nv-codec-headers' } else { 'vulkan' }
    if ($mode_choice -eq 1) { $dirs += 'Vship' }
    if ($mode_choice -eq 1 -and ${env:HW} -eq 'cuda') { $dirs += 'cuda' }
    if ($ENC_ON['svtav2']) { $dirs += 'SVT-AV2' }
    if ($mode_choice -eq 1 -and ($ENC_ON['svtav2'] -or $ENC_ON['avm'])) { $dirs += 'dav2d' }
    if ($ENC_ON['avm']) { $dirs += 'avm' }
    if ($ENC_ON['vvenc']) { $dirs += 'vvenc' }
    if ($ENC_ON['vvenc'] -and $mode_choice -eq 1) { $dirs += 'vvdec' }
    if ($ENC_ON['x265']) { $dirs += 'x265_git' }
    if ($ENC_ON['x264']) { $dirs += 'x264' }

    foreach ($dir in $dirs) {
        if (!(Test-Path "${BUILD_DIR}/${dir}")) { continue }
        if (Test-Path -PathType Leaf "${BUILD_DIR}/${dir}/$($artifacts[$dir])") { $successful += $dir } else { $incomplete += $dir }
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

    if (!$preset -and $successful) {
        Write-Host -NoNewline "`n${C}Update them too (re-clone latest from git)? (y/N): ${N}"
        if ((Read-Host) -match '^[Yy]$') {
            $incomplete += $successful
            $successful = @()
            $script:UPDATE = $true
            install_deps
            rustup toolchain install nightly --no-self-update --profile minimal --component rust-src
        }
    }

    foreach ($dir in $incomplete) {
        Remove-Item -Recurse -Force "${BUILD_DIR}/${dir}"
    }

    Write-Host
}

function clone_async($target, $url, $extra = '') {
    if (Test-Path "${target}") { return }
    $proc = Start-Process git "clone -c core.autocrlf=false ${extra} ${url} `"${target}`"" -NoNewWindow -PassThru `
        -RedirectStandardError "${TMP}/clone_$(Split-Path -Leaf $target)_${env:XAV_PID}.log"
    $null = $proc.Handle
    $script:JOBS += $proc
}

function fetch_cuda {
    $url = 'https://developer.download.nvidia.com/compute/cuda/redist'

    if (old_nvidia) {
        $ver = '12.9.2'
        $parts = 'cuda_nvcc', 'cuda_cudart', 'cuda_cccl'
    } else {
        $ver = [regex]::Matches("$(curl -fsSL "${url}/")", 'redistrib_([\d.]+)\.json').ForEach{ [version]$_.Groups[1].Value } | Sort-Object | Select-Object -Last 1
        $parts = 'cuda_nvcc', 'libnvvm', 'cuda_crt', 'cuda_cudart', 'cccl'
    }
    $redist = curl -fsSL "${url}/redistrib_${ver}.json" | ConvertFrom-Json
    Remove-Item -Recurse -Force -ErrorAction Ignore "${TMP}/cuda", "${BUILD_DIR}/cuda.part"
    foreach ($i in $parts) {
        curl -fsSL "${url}/$($redist.$i.'windows-x86_64'.relative_path)" -o "${TMP}/cuda.zip"
        Expand-Archive "${TMP}/cuda.zip" "${TMP}/cuda"
    }
    $null = New-Item -ItemType Directory "${BUILD_DIR}/cuda.part"
    Copy-Item -Recurse -Force "${TMP}/cuda/*/*" "${BUILD_DIR}/cuda.part"
    Move-Item "${BUILD_DIR}/cuda.part" "${BUILD_DIR}/cuda"
    Remove-Item -Recurse "${TMP}/cuda", "${TMP}/cuda.zip"
}

function clone_phase {
    loginf b "Cloning repositories in parallel"

    clone_async "${BUILD_DIR}/opus" "https://github.com/xiph/opus" "--filter=blob:none"
    clone_async "${BUILD_DIR}/SVT-AV1" "${svt_fork_url}" "--filter=blob:none"
    clone_async "${BUILD_DIR}/dav1d" "https://code.videolan.org/videolan/dav1d.git" "--filter=blob:none"
    clone_async "${BUILD_DIR}/FFmpeg" "https://github.com/FFmpeg/FFmpeg" "--filter=blob:none"

    if (${env:HW} -eq 'cuda') {
        clone_async "${BUILD_DIR}/nv-codec-headers" "https://github.com/FFmpeg/nv-codec-headers" "--depth 1"
    } else {
        $null = New-Item -ItemType Directory -Force "${BUILD_DIR}/vulkan"
        clone_async "${BUILD_DIR}/vulkan/Vulkan-Headers" "https://github.com/KhronosGroup/Vulkan-Headers.git" "--depth 1"
        clone_async "${BUILD_DIR}/vulkan/Vulkan-Loader" "https://github.com/KhronosGroup/Vulkan-Loader.git" "--depth 1"
    }

    if ($mode_choice -eq 1) { clone_async "${BUILD_DIR}/Vship" "https://codeberg.org/Line-fr/Vship" "--depth 1" }
    if ($mode_choice -eq 1 -and ${env:HW} -eq 'cuda' -and !(Test-Path "${BUILD_DIR}/cuda")) { bg fetch_cuda }
    if ($ENC_ON['svtav2']) { clone_async "${BUILD_DIR}/SVT-AV2" "https://github.com/AOMediaCodec/SVT-AV2" "--filter=blob:none" }
    if ($mode_choice -eq 1 -and ($ENC_ON['svtav2'] -or $ENC_ON['avm'])) { clone_async "${BUILD_DIR}/dav2d" "https://code.videolan.org/videolan/dav2d.git" "--filter=blob:none" }
    if ($ENC_ON['avm']) { clone_async "${BUILD_DIR}/avm" "https://github.com/AOMediaCodec/avm" "--filter=blob:none --branch av2-enc" }
    if ($ENC_ON['vvenc']) { clone_async "${BUILD_DIR}/vvenc" "https://github.com/fraunhoferhhi/vvenc" "--depth 1" }
    if ($ENC_ON['vvenc'] -and $mode_choice -eq 1) { clone_async "${BUILD_DIR}/vvdec" "https://github.com/fraunhoferhhi/vvdec" "--depth 1" }
    if ($ENC_ON['x265']) { clone_async "${BUILD_DIR}/x265_git" "https://bitbucket.org/multicoreware/x265_git" "--depth 1" }
    if ($ENC_ON['x264']) { clone_async "${BUILD_DIR}/x264" "https://code.videolan.org/videolan/x264.git" "--depth 1" }

    while ($proc = wait_n) {
        if ($proc.ExitCode) {
            Get-Content -ErrorAction Ignore "${TMP}/clone_*_${env:XAV_PID}.log" | Write-Host
            exit 1
        }
    }
    Remove-Item "${TMP}/clone_*_${env:XAV_PID}.log"

    loginf g "Clones complete"
}

function build_dav1d {
    if (Test-Path "${BUILD_DIR}/dav1d/install/lib/pkgconfig/dav1d.pc") { return }

    loginf b "Building dav1d"

    $script:logfile = "${TMP}/build_dav1d_${env:XAV_PID}.log"
    $null > "${logfile}"

    cd "${BUILD_DIR}/dav1d"

    # release trim_dsp forces march tiers on & mask ones above
    # slow gather is uarch trait MUST stay runtime
    sed -i 's|^    unsigned flags = dav1d_cpu_flags \& dav1d_cpu_flags_mask;$|&\
    flags \&= dav1d_get_default_cpu_flags() \| DAV1D_X86_CPU_FLAG_SLOW_GATHER; /* xav: -march tier */|' src/cpu.h
    if (!(has 'xav: -march tier' src/cpu.h)) {
        loginf r "dav1d cpu.h anchor moved"
        exit 1
    }

    # b_vscrt; meson adds dll runtime of release build next to fms-runtime-lib=static
    meson setup build --default-library=static `
        --buildtype=release `
        "--prefix=${BUILD_DIR}/dav1d/install" `
        --libdir=lib `
        -Denable_tools=false `
        -Denable_examples=false `
        '-Dbitdepths=8,16' `
        -Db_vscrt=mt `
        -Denable_asm=true >> "${logfile}" 2>&1
    # meson names it libdav1d.a; -ldav1d is dav1d.lib for lld-link
    sed -i 's|^Libs:.*|Libs: ${libdir}/libdav1d.a|' build/meson-private/dav1d.pc
    ninja -C build install >> "${logfile}" 2>&1

    Remove-Item "${logfile}"
    loginf g "dav1d built successfully"
}

function build_dav2d {
    if (Test-Path "${BUILD_DIR}/dav2d/install/lib/pkgconfig/dav2d.pc") { return }

    loginf b "Building dav2d"

    $script:logfile = "${TMP}/build_dav2d_${env:XAV_PID}.log"
    $null > "${logfile}"

    cd "${BUILD_DIR}/dav2d"

    # release trim_dsp forces march tiers on & mask ones above
    # slow gather is uarch trait MUST stay runtime
    sed -i 's|^    unsigned flags = dav2d_cpu_flags \& dav2d_cpu_flags_mask;$|&\
    flags \&= dav2d_get_default_cpu_flags() \| DAV2D_X86_CPU_FLAG_SLOW_GATHER; /* xav: -march tier */|' src/cpu.h
    if (!(has 'xav: -march tier' src/cpu.h)) {
        loginf r "dav2d cpu.h anchor moved"
        exit 1
    }

    meson setup build --default-library=static `
        --buildtype=release `
        "--prefix=${BUILD_DIR}/dav2d/install" `
        --libdir=lib `
        -Denable_tools=false `
        -Denable_examples=false `
        -Denable_tests=false `
        -Dbitdepths=16 `
        -Db_vscrt=mt `
        -Denable_asm=true >> "${logfile}" 2>&1
    ninja -C build install >> "${logfile}" 2>&1

    Remove-Item "${logfile}"
    loginf g "dav2d built successfully"
}

function build_vulkan {
    if (Test-Path "${BUILD_DIR}/vulkan/install/lib/pkgconfig/vulkan.pc") { return }

    loginf b "Building Vulkan (headers + loader)"

    $script:logfile = "${TMP}/build_vulkan_${env:XAV_PID}.log"
    $install_dir = "${BUILD_DIR}/vulkan/install"
    $null > "${logfile}"

    cmake -S "${BUILD_DIR}/vulkan/Vulkan-Headers" -B "${BUILD_DIR}/vulkan/Vulkan-Headers/build" `
        -G Ninja `
        -DVULKAN_HEADERS_ENABLE_MODULE=OFF `
        "-DCMAKE_INSTALL_PREFIX=${install_dir}" >> "${logfile}" 2>&1
    ninja -C "${BUILD_DIR}/vulkan/Vulkan-Headers/build" install >> "${logfile}" 2>&1

    # loader is driver's vulkan-1.dll (sets itself in DllMain w/ no static one); this is import lib
    $null = New-Item -ItemType Directory -Force "${install_dir}/lib/pkgconfig"
    llvm-dlltool -m i386:x86-64 -d "${BUILD_DIR}/vulkan/Vulkan-Loader/loader/vulkan-1.def" -l "${install_dir}/lib/vulkan.lib" >> "${logfile}" 2>&1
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

    Remove-Item "${logfile}"
    loginf g "Vulkan built successfully"
}

function build_nvheaders {
    if (Test-Path "${BUILD_DIR}/nv-codec-headers/install/lib/pkgconfig/ffnvcodec.pc") { return }

    loginf b "Installing nv-codec-headers"

    $script:logfile = "${TMP}/build_nvheaders_${env:XAV_PID}.log"
    $null > "${logfile}"

    make -C "${BUILD_DIR}/nv-codec-headers" "PREFIX=${BUILD_DIR}/nv-codec-headers/install" install >> "${logfile}" 2>&1

    Remove-Item "${logfile}"
    loginf g "nv-codec-headers installed"
}

function build_vship {
    if (Test-Path "${BUILD_DIR}/Vship/libvship.a") { return }

    loginf b "Building Vship (${env:HW})"

    $script:logfile = "${TMP}/build_vship_${env:XAV_PID}.log"
    $null > "${logfile}"

    cd "${BUILD_DIR}/Vship"

    # vship.mk 4 linux; export is a link root
    sed -i 's/__declspec(dllexport)//' src/VshipAPI.h include/VapourSynth4.h
    $flags = '-std=c++17', '-DNDEBUG', '-O3', '-I', 'include', '-DVSHIP_VERSION_MAJOR=5', '-DVSHIP_VERSION_MINOR=1', '-DVSHIP_VERSION_MINORMINOR=0'

    if (${env:HW} -eq 'cuda') {
        # nvcc takes cl only on win; cl on PATH & VSCMD_VER set, it runs no vcvars
        $env:VSCMD_VER = Get-Content "${OPT}/msvc/.version"
        $env:PATH = "${env:VCToolsInstallDir}bin\Hostx64\x64;${env:PATH}"
        # nvcc tells a visual studio by this file above cl; none: "Host compiler targets unsupported OS"
        $null = New-Item -Force "${OPT}/msvc/VC/Auxiliary/Build/vcvarsall.bat"
        nvcc -x cu src/VshipLib.cpp -allow-unsupported-compiler @flags -arch=native --use_fast_math --extra-device-vectorization -Xcompiler /MT -lib -o libvship.a >> "${logfile}" 2>&1
    } else {
        $host_flags = -split ${env:CXXFLAGS}.Replace('-flto=full', '-flto=thin')
        $vk_flags = '-Wno-ignored-attributes', '-Wno-unused-variable', '-Wno-nullability-completeness', '-Wno-unused-private-field', '-I', "${env:VULKAN_SDK}/include"
        clang++ src/Vulkan/spvFileToCppHeader.cpp @flags @host_flags (-split ${env:LDFLAGS}) -o shaderEmbedder.exe >> "${logfile}" 2>&1
        ./shaderEmbedder libvshipSpvShaders include/libvshipSpvShaders.hpp >> "${logfile}" 2>&1
        Remove-Item shaderEmbedder.exe
        clang++ -c src/VshipLib.cpp -DVULKANBUILD @flags @host_flags @vk_flags -o vship.o >> "${logfile}" 2>&1
        llvm-ar rcs libvship.a vship.o >> "${logfile}" 2>&1
        Remove-Item vship.o
    }

    Remove-Item "${logfile}"
    loginf g "Vship built successfully"
}

function build_ffmpeg {
    if (Test-Path "${BUILD_DIR}/FFmpeg/install/lib/avcodec.lib") { return }

    loginf b "Building FFmpeg"

    $env:PKG_CONFIG_PATH = "${BUILD_DIR}/dav1d/install/lib/pkgconfig;${BUILD_DIR}/FFmpeg/install/lib/pkgconfig"

    $script:logfile = "${TMP}/build_ffmpeg_${env:XAV_PID}.log"
    $null > "${logfile}"

    cd "${BUILD_DIR}/FFmpeg"

    # vulkan-headers removed VK_KHR_portability_subset; ffmpeg still references that
    sed -i '/^static const VulkanOptExtension optional_device_exts\[\] = {$/i\
#ifndef VK_KHR_PORTABILITY_SUBSET_EXTENSION_NAME\
#define VK_KHR_PORTABILITY_SUBSET_EXTENSION_NAME "VK_KHR_portability_subset"\
#endif\
' libavutil/hwcontext_vulkan.c

    # av_get_cpu_flags() as consts; init code folds
    # untaken tiers lose their ref. slow gather stays runtime in
    # out of line probe; const wrapper inlines in every init
    sed -i '/^int av_get_cpu_flags(void)$/,/^}$/{
s/^int av_get_cpu_flags(void)$/static __attribute__((noinline)) int xav_ff_cpu_runtime(void)/
/^}$/a\
\
__attribute__((always_inline)) int av_get_cpu_flags(void)\
{\
    return XAV_FF_CPU | (xav_ff_cpu_runtime() \& AV_CPU_FLAG_SLOW_GATHER);\
}
}' libavutil/cpu.c
    if (!(has xav_ff_cpu_runtime libavutil/cpu.c)) {
        loginf r "FFmpeg cpu.c anchor moved"
        exit 1
    }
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
        $hw_args = @(
            '--enable-ffnvcodec'
            '--enable-nvdec'
            '--enable-cuvid'
            '--enable-decoder=h264_cuvid'
            '--enable-decoder=hevc_cuvid'
            '--enable-decoder=av1_cuvid'
            '--enable-decoder=vp9_cuvid'
            '--enable-decoder=vc1_cuvid'
        )
    } else {
        $env:PKG_CONFIG_PATH += ";${BUILD_DIR}/vulkan/install/lib/pkgconfig"
        $hw_cflags = " -I${BUILD_DIR}/vulkan/install/include"
        $hw_ldflags = " -L${BUILD_DIR}/vulkan/install/lib"
        $hw_args = @(
            '--enable-vulkan'
            '--enable-vulkan-static'
            '--enable-hwaccel=h264_vulkan'
            '--enable-hwaccel=hevc_vulkan'
            '--enable-hwaccel=av1_vulkan'
            '--enable-hwaccel=vp9_vulkan'
        )
    }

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
        --enable-demuxer=matroska `
        --enable-demuxer=mov `
        --enable-demuxer=mpegts `
        --enable-demuxer=mpegps `
        --enable-demuxer=flv `
        --enable-demuxer=avi `
        --enable-demuxer=ivf `
        --enable-demuxer=yuv4mpegpipe `
        --enable-demuxer=h264 `
        --enable-demuxer=hevc `
        --enable-demuxer=vvc `
        --enable-decoder=ffv1 `
        --enable-decoder=rawvideo `
        --enable-decoder=h264 `
        --enable-decoder=hevc `
        --enable-decoder=mpeg2video `
        --enable-decoder=mpeg1video `
        --enable-decoder=mpeg4 `
        --enable-decoder=av1 `
        --enable-decoder=libdav1d `
        --enable-decoder=vp9 `
        --enable-decoder=vc1 `
        --enable-decoder=vvc `
        --enable-decoder=aac `
        --enable-decoder=aac_latm `
        --enable-decoder=ac3 `
        --enable-decoder=eac3 `
        --enable-decoder=dca `
        --enable-decoder=truehd `
        --enable-decoder=mlp `
        --enable-decoder=mp1 `
        --enable-decoder=mp1float `
        --enable-decoder=mp2 `
        --enable-decoder=mp2float `
        --enable-decoder=mp3 `
        --enable-decoder=mp3float `
        --enable-decoder=opus `
        --enable-decoder=vorbis `
        --enable-decoder=flac `
        --enable-decoder=alac `
        --enable-decoder=ape `
        --enable-decoder=tak `
        --enable-decoder=tta `
        --enable-decoder=wavpack `
        --enable-decoder=wmalossless `
        --enable-decoder=wmapro `
        --enable-decoder=wmav1 `
        --enable-decoder=wmav2 `
        --enable-decoder=mpc7 `
        --enable-decoder=mpc8 `
        --enable-decoder=dsd_lsbf `
        --enable-decoder=dsd_lsbf_planar `
        --enable-decoder=dsd_msbf `
        --enable-decoder=dsd_msbf_planar `
        --enable-decoder=pcm_s16le `
        --enable-decoder=pcm_s16be `
        --enable-decoder=pcm_s24le `
        --enable-decoder=pcm_s24be `
        --enable-decoder=pcm_s32le `
        --enable-decoder=pcm_s32be `
        --enable-decoder=pcm_f32le `
        --enable-decoder=pcm_f32be `
        --enable-decoder=pcm_f64le `
        --enable-decoder=pcm_f64be `
        --enable-decoder=pcm_bluray `
        --enable-decoder=pcm_dvd `
        --enable-libdav1d `
        --enable-parser=h264 `
        --enable-parser=hevc `
        --enable-parser=mpeg4video `
        --enable-parser=mpegvideo `
        --enable-parser=av1 `
        --enable-parser=vp9 `
        --enable-parser=vvc `
        --enable-parser=vc1 `
        --enable-parser=aac `
        --enable-parser=ac3 `
        --enable-parser=dca `
        --enable-parser=mpegaudio `
        --enable-parser=opus `
        --enable-parser=vorbis `
        --enable-parser=flac `
        --enable-bsf=extract_extradata `
        --enable-demuxer=ogg `
        @isa_args `
        @hw_args >> "${logfile}" 2>&1

    make "-j${env:NUMBER_OF_PROCESSORS}" >> "${logfile}" 2>&1
    # help the miserable windows here with V1:
    make install V=1 "DESTDIR=${BUILD_DIR}/FFmpeg/install" 'prefix=' >> "${logfile}" 2>&1

    Remove-Item "${logfile}"
    loginf g "FFmpeg built successfully"
}

function build_opus {
    if (Test-Path "${BUILD_DIR}/opus/install/lib/opus.lib") { return }

    loginf b "Building opus"

    $script:logfile = "${TMP}/build_opus_${env:XAV_PID}.log"
    $null > "${logfile}"

    cd "${BUILD_DIR}/opus"
    cmake -B build -G Ninja `
        -DCMAKE_BUILD_TYPE=Release `
        "-DCMAKE_INSTALL_PREFIX=${BUILD_DIR}/opus/install" `
        "-DCMAKE_C_COMPILER=${env:CC}" `
        "-DCMAKE_C_FLAGS=$(${env:CFLAGS}.Replace(' -ffast-math', ''))" `
        -DCMAKE_INSTALL_LIBDIR=lib `
        -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY `
        -DOPUS_BUILD_TESTING=OFF `
        -DOPUS_BUILD_SHARED_LIBRARY=OFF `
        -DOPUS_BUILD_PROGRAMS=OFF `
        -DOPUS_X86_PRESUME_SSE4_1=ON `
        -DOPUS_X86_PRESUME_AVX2=ON `
        -DOPUS_ENABLE_FLOAT_API=ON >> "${logfile}" 2>&1
    ninja -C build >> "${logfile}" 2>&1
    ninja -C build install >> "${logfile}" 2>&1

    Remove-Item "${logfile}"
    loginf g "opus built successfully"
}

function build_svtav1 {
    if (Test-Path "${BUILD_DIR}/SVT-AV1/Bin/Release/SvtAv1Enc.lib") { return }

    loginf b "Building SVT-AV1 (${env:svt_fork_name})"

    $script:logfile = "${TMP}/build_svtav1_${env:XAV_PID}.log"
    $pgo_dir = "${BUILD_DIR}/SVT-AV1/pgo"
    $null > "${logfile}"

    $pgo_params = -split @'
        --preset 1 --tune 0 --keyint 0 --scd 0 --scm 0 --tile-rows 0 --tile-columns 0 --rc 0
        --width 1024 --height 576 --frames 300 --fps-num 60 --fps-denom 1 --input-depth 10 --profile 0
        --color-format 1 --color-range 0 --color-primaries 1 --transfer-characteristics 1
        --matrix-coefficients 1 --chroma-sample-position 1 --progress 0 --lp 6 --enable-qm 1
        --enable-variance-boost 1 --luminance-qp-bias 0 --sharpness 1
'@

    cd "${BUILD_DIR}/SVT-AV1"

    sed -i 's/set(CMAKE_POSITION_INDEPENDENT_CODE ON)/set(CMAKE_POSITION_INDEPENDENT_CODE OFF)/' CMakeLists.txt
    sed -i 's/set(CMAKE_C_STANDARD 99)/set(CMAKE_C_STANDARD 23)/' CMakeLists.txt
    sed -i 's/set(CMAKE_CXX_STANDARD 11)/set(CMAKE_CXX_STANDARD 23)/' CMakeLists.txt
    sed -i '/relro/s/^/#/' CMakeLists.txt
    sed -i '/mno-avx/s/^/#/' CMakeLists.txt
    sed -i '/fstack-protector-strong/s/^/#/' CMakeLists.txt
    sed -i '/FORTIFY_SOURCE/s/^/#/' CMakeLists.txt
    sed -i '/gdwarf/s/^/#/' CMakeLists.txt
    sed -i '/gnull/s/^/#/' CMakeLists.txt
    sed -i 's|"${LLVM_PROFDATA} merge --sparse=true \*.profraw -o default.profdata"|"cd ${SVT_AV1_PGO_DIR} \&\& ${LLVM_PROFDATA} merge --sparse=true *.profraw -o default.profdata"|' CMakeLists.txt
    if (!(has 'cd ${SVT_AV1_PGO_DIR}' CMakeLists.txt)) {
        loginf r "SVT-AV1 pgo merge anchor moved"
        exit 1
    }

    # 8 MB thread stacks (default 1 MiB overflows with PGO)
    sed -i 's|0, // default stack size|8 * 1024 * 1024, // default stack size|' Source/Lib/Codec/svt_threads.c
    sed -i 's|0, // thread active when created|STACK_SIZE_PARAM_IS_A_RESERVATION, // thread active when created|' Source/Lib/Codec/svt_threads.c
    sed -i 's|const size_t min_stack_size = 1024 \* 1024;|const size_t min_stack_size = 8 * 1024 * 1024;|' Source/Lib/Codec/svt_threads.c
    if (!(has 'min_stack_size = 8 * 1024 * 1024;' Source/Lib/Codec/svt_threads.c)) {
        loginf r "SVT-AV1 thread stack anchor moved"
        exit 1
    }

    sed -i '/^    svt_aom_setup_common_rtcd_internal(scs->static_config.use_cpu_flags);$/,/^    svt_aom_build_blk_geom(scs->svt_aom_geom_idx, scs->blk_geom_mds);$/c\
    return_error = svt_shared_setup(scs);\
    if (return_error != EB_ErrorNone)\
        return return_error;' Source/Lib/Globals/enc_handle.c
    sed -i '/^DEFINE_ONCE(global_tables_once);$/a\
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
    sed -i 's|handle->scs_instance->scs->blk_geom_mds != NULL) {|handle->scs_instance->scs->blk_geom_mds != NULL \&\& handle->scs_instance->scs->blk_geom_mds != shared_blk_geom) {|' Source/Lib/Globals/enc_handle.c
    sed -i 's/^    if (p_handle == NULL || config_ptr == NULL) {$/    if (p_handle == NULL) {/' Source/Lib/Globals/enc_handle.c
    sed -i 's|^        return_error = svt_av1_set_default_params(config_ptr);$|        return_error = config_ptr ? svt_av1_set_default_params(config_ptr) : EB_ErrorNone;|' Source/Lib/Globals/enc_handle.c
    if (!((has 'return_error = svt_shared_setup(scs);' Source/Lib/Globals/enc_handle.c) -and
            (has 'blk_geom_mds != shared_blk_geom' Source/Lib/Globals/enc_handle.c) -and
            (has_re '^    if \(p_handle == NULL\) \{$' Source/Lib/Globals/enc_handle.c) -and
            (has 'config_ptr ? svt_av1_set_default_params' Source/Lib/Globals/enc_handle.c))) {
        loginf r "SVT-AV1 enc_handle setup anchors moved"
        exit 1
    }
    sed -i '/^#ifndef CONFIG_X86_AVX2_IS_GUARANTEED$/,/^#endif$/s/       0$/       1/' Source/API/EbConfigMacros.h

    # rtcd flags = march const: every SET_FUNCTIONS chain folds to
    # 1 tier it lands on & lto drops rest; same for direct avx512 calls
    sed -i 's|^    flags \&= svt_aom_get_cpu_flags_to_use();$|    flags = XAV_SVT_CPU; /* xav: -march tier */|' Source/Lib/Codec/aom_dsp_rtcd.c Source/Lib/Codec/common_dsp_rtcd.c
    sed -i '/^    svt_aom_use_avx512 = (flags \& EB_CPU_FLAGS_AVX512F) != 0;$/d' Source/Lib/Codec/aom_dsp_rtcd.c
    sed -i 's|^RTCD_EXTERN bool svt_aom_use_avx512;$|&\
#define svt_aom_use_avx512 XAV_AVX512 /* xav: -march tier */|' Source/Lib/Codec/aom_dsp_rtcd.h
    if (!((has 'xav: -march tier' Source/Lib/Codec/aom_dsp_rtcd.c) -and (has 'xav: -march tier' Source/Lib/Codec/common_dsp_rtcd.c) -and
            (has 'xav: -march tier' Source/Lib/Codec/aom_dsp_rtcd.h) -and !(has_re '^    svt_aom_use_avx512 = ' Source/Lib/Codec/aom_dsp_rtcd.c))) {
        loginf r "SVT-AV1 rtcd anchors moved"
        exit 1
    }
    use_isa_header Source/Lib/Codec/aom_dsp_rtcd.h Source/Lib/Codec/aom_dsp_rtcd.c Source/Lib/Codec/common_dsp_rtcd.c

    # fix SB-size
    sed -i -e '/^    \/\/ when resize mode is used, use sb 64 because of a r2r when 128 is used$/,/^    if (scs->super_block_size == 128) {$/d' `
        -e '/^        scs->seq_header.sb_size      = BLOCK_128X128;$/,/^    } else {$/d' `
        -e '/^        scs->seq_header.sb_size      = BLOCK_64X64;$/,/^    }$/c\
    scs->super_block_size        = 64;\
    scs->seq_header.sb_size      = BLOCK_64X64;\
    scs->sb_size                 = 64;\
    scs->seq_header.sb_mi_size   = 16; // Size of the superblock in units of MI blocks\
    scs->seq_header.sb_size_log2 = 4;' Source/Lib/Globals/enc_handle.c
    if (!((has_re '^    scs->super_block_size        = 64;$' Source/Lib/Globals/enc_handle.c) -and
            !(has_re 'BLOCK_128X128;$|super_block_size = 128;$' Source/Lib/Globals/enc_handle.c))) {
        loginf r "SVT-AV1 superblock anchors moved"
        exit 1
    }

    # init & teardown parks
    # 10-bit, 4:2:0 &  64x64 sb; no lock & no clearing must be true
    sed -i '/^typedef struct EncDecSet {$/,/^} EncDecSet;$/s|^    uint16_t                        init_b64_total_count;$|&\
    struct EncDecSet*               xav_next;|' Source/Lib/Codec/pcs.h
    sed -i 's|^EbErrorType svt_aom_recon_coef_creator(EbPtr\* object_dbl_ptr, EbPtr object_init_data_ptr);$|&\
void        svt_aom_recon_coef_park(EbPtr p);|' Source/Lib/Codec/pcs.h
    sed -i '/^EbErrorType svt_aom_recon_coef_creator(EbPtr\* object_dbl_ptr, EbPtr object_init_data_ptr) {$/,/^}$/c\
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
    sed -i '/^ *svt_aom_recon_coef_creator,$/,/^ *NULL,$/s|NULL,$|svt_aom_recon_coef_park,|' Source/Lib/Globals/enc_handle.c
    if (!((has xav_next Source/Lib/Codec/pcs.h) -and (has svt_aom_recon_coef_park Source/Lib/Codec/pcs.h) -and
            (has xav_recon_coef_parked Source/Lib/Codec/pcs.c) -and
            (has_re 'svt_aom_recon_coef_park,$' Source/Lib/Globals/enc_handle.c))) {
        loginf r "SVT-AV1 recon/coeff park anchors moved"
        exit 1
    }

    sed -i 's|^    if (SVT_EFFECTIVE_BIT_DEPTH(scs->static_config.encoder_bit_depth) == EB_EIGHT_BIT) {$|    if (0) {|' Source/Lib/Globals/enc_handle.c
    sed -i 's|^    if (validate_on_the_fly_settings(p_buffer, scs, enc_handle_ptr->scs_instance->config_mutex, &has_protected_event)) {$|    if (0) {|' Source/Lib/Globals/enc_handle.c
    sed -i 's|^    EbErrorType return_error = svt_av1_verify_settings(scs);$|    EbErrorType return_error = EB_ErrorNone;|' Source/Lib/Globals/enc_handle.c
    sed -i 's|^            if (svt_aom_copy_metadata_buffer(dst, src->metadata) != EB_ErrorNone) {$|            if (1) {|' Source/Lib/Globals/enc_handle.c
    if (!((@(Select-String -CaseSensitive '^    if \(0\) \{$' Source/Lib/Globals/enc_handle.c).Count -eq 3) -and
            (@(Select-String -CaseSensitive '^            if \(1\) \{$' Source/Lib/Globals/enc_handle.c).Count -eq 2) -and
            !(has 'svt_av1_verify_settings(scs)' Source/Lib/Globals/enc_handle.c))) {
        loginf r "SVT-AV1 input path anchors moved"
        exit 1
    }
    # frame skip is rtc cbr only; xav never skips; no per-frame reserve, branch, drain or stores
    sed -i '/^    bool has_protected_event = false;$/d; /^    const bool protected_input = (p_buffer->flags & EB_BUFFERFLAG_EOS) || p_buffer->pic_type == EB_AV1_KEY_PICTURE ||$/,/^        p_buffer->pic_type == EB_AV1_SWITCH_PICTURE || has_protected_event;$/d; /^    input_cmd_obj->skip_frame           = skip_frame;$/d; s|^    const bool    skip_frame    = svt_av1_rc_try_reserve_frame_skip(scs, protected_input);$|    const bool    skip_frame    = false;|' Source/Lib/Globals/enc_handle.c
    sed -i 's|^    if (input_cmd_obj->skip_frame) {$|    if (0) {|; /^    const int64_t  frame_skip_drain_bits       = context_ptr->pending_frame_skip_drain_bits;$/,/^    context_ptr->pending_frame_skip_count      = 0;$/d; /^        pcs->frame_skip_drain_bits  = loop_index == 0 ? frame_skip_drain_bits : 0;$/,/^        pcs->frame_skip_count       = loop_index == 0 ? frame_skip_count : 0;$/d' Source/Lib/Codec/resource_coordination_process.c
    if (!((has_re '^    const bool    skip_frame    = false;$' Source/Lib/Globals/enc_handle.c) -and
            !(has_re 'protected_input|input_cmd_obj->skip_frame|bool has_protected_event = false;' Source/Lib/Globals/enc_handle.c) -and
            (@(Select-String -CaseSensitive '^    if \(0\) \{$' Source/Lib/Codec/resource_coordination_process.c).Count -eq 1) -and
            !(has_re '= context_ptr->pending_frame_skip|pcs->frame_skip_' Source/Lib/Codec/resource_coordination_process.c))) {
        loginf r "SVT-AV1 frame skip anchors moved"
        exit 1
    }

    $null = New-Item -ItemType Directory -Force "${pgo_dir}"
    loginf b "Downloading PGO training video"
    curl -fL "https://media.xiph.org/video/derf/webm/Netflix_FoodMarket2_4096x2160_60fps_10bit_420.webm" -o "${pgo_dir}/i.webm" >> "${logfile}" 2>&1
    ffmpeg -hide_banner -v error -stats -y -nostdin -i "${pgo_dir}/i.webm" -frames:v 300 -vf "scale=1024:576:flags=lanczos+accurate_rnd+full_chroma_int:param0=4,setsar=1,setdar=16/9" -pix_fmt yuv420p10le -strict -1 -f rawvideo "${pgo_dir}/i.yuv" >> "${logfile}" 2>&1
    Remove-Item "${pgo_dir}/i.webm"

    cd Build/linux
    $HAS_512 = if (target_avx512) { 'enable-avx512' } else { 'disable-avx512' }
    $env:LLVM_PROFILE_FILE = "${pgo_dir}/%p.profraw"
    # ModeDecisionContext is alignof 32 from plain calloc 16B; ucrt has no aligned block free() takes
    # assumed alignment is capped instead; llvm-profdata by name; path has a space, sh -c merges
    # nasm.exe by its full name; svt's script tests -x dir/nasm (true in msys for nasm.exe) & hands cmake that path, no such file
    $svt_args = "asm=nasm.exe", "static", "disable-lto", "${HAS_512}", "native", "jobs=${env:NUMBER_OF_PROCESSORS}", "release", "verbose", "log-quiet", "enable-pgo", "pgo-dir=${pgo_dir}"
    $svt_cmake = "-DCMAKE_C_FLAGS=${env:CFLAGS} -fmax-type-align=16", "-DCMAKE_C_FLAGS_RELEASE=-DNDEBUG ${env:CFLAGS}", "-DLLVM_PROFDATA=llvm-profdata"
    # instrumented build goes to pgo; Bin/Release holds the final lib
    loginf b "SVT-AV1 PGO generate"
    sh ./build.sh @svt_args pgo-compile-gen -- @svt_cmake "-DCMAKE_OUTPUT_DIRECTORY=${pgo_dir}" >> "${logfile}" 2>&1
    loginf b "Running PGO training encode"
    & "${pgo_dir}/SvtAv1EncApp.exe" -i "${pgo_dir}/i.yuv" -b NUL @pgo_params >> "${logfile}" 2>&1
    loginf b "SVT-AV1 PGO use"
    sh ./build.sh @svt_args pgo-compile-use -- @svt_cmake "-DCMAKE_OUTPUT_DIRECTORY=${BUILD_DIR}/SVT-AV1/Bin/Release" >> "${logfile}" 2>&1

    Remove-Item -Recurse -Force "${pgo_dir}"
    Remove-Item "${logfile}"
    loginf g "SVT-AV1 built successfully"
}

function build_svtav2 {
    if (Test-Path "${BUILD_DIR}/SVT-AV2/Bin/Release/svtav2.lib") { return }

    loginf b "Building SVT-AV2"

    $script:logfile = "${TMP}/build_svtav2_${env:XAV_PID}.log"
    $pgo_dir = "${BUILD_DIR}/SVT-AV2/pgo"
    $null > "${logfile}"

    $pgo_params = -split @'
        --preset 2 --keyint -1 --scd 0 --scm 0 --tile-rows 0 --tile-columns 0 --rc 0
        --width 1024 --height 576 --frames 65 --fps-num 60 --fps-denom 1 --input-depth 10 --profile 0
        --color-format 1 --progress 0 --lp 5
'@

    cd "${BUILD_DIR}/SVT-AV2"

    sed -i 's/set(CMAKE_POSITION_INDEPENDENT_CODE ON)/set(CMAKE_POSITION_INDEPENDENT_CODE OFF)/' CMakeLists.txt
    sed -i 's/set(CMAKE_C_STANDARD 99)/set(CMAKE_C_STANDARD 23)/' CMakeLists.txt
    sed -i 's/set(CMAKE_CXX_STANDARD 11)/set(CMAKE_CXX_STANDARD 23)/' CMakeLists.txt
    sed -i '/relro/s/^/#/' CMakeLists.txt
    sed -i '/mno-avx/s/^/#/' CMakeLists.txt
    sed -i '/fstack-protector-strong/s/^/#/' CMakeLists.txt
    sed -i '/FORTIFY_SOURCE/s/^/#/' CMakeLists.txt
    sed -i '/gdwarf/s/^/#/' CMakeLists.txt
    sed -i '/gnull/s/^/#/' CMakeLists.txt
    sed -i 's|"${LLVM_PROFDATA} merge --sparse=true \*.profraw -o default.profdata"|"cd ${SVT_AV2_PGO_DIR} \&\& ${LLVM_PROFDATA} merge --sparse=true *.profraw -o default.profdata"|' CMakeLists.txt
    if (!(has 'cd ${SVT_AV2_PGO_DIR}' CMakeLists.txt)) {
        loginf r "SVT-AV2 pgo merge anchor moved"
        exit 1
    }

    # 8 MB thread stacks (as svt-av1; pgo grows frames)
    sed -i 's|0, // default stack size|8 * 1024 * 1024, // default stack size|' Source/Lib/Codec/svt_threads.c
    sed -i 's|0, // thread active when created|STACK_SIZE_PARAM_IS_A_RESERVATION, // thread active when created|' Source/Lib/Codec/svt_threads.c
    sed -i 's|^    size_t stack_size = 2 \* 1024 \* 1024;$|    size_t stack_size = 8 * 1024 * 1024;|' Source/Lib/Codec/svt_threads.c
    if (!(has_re '^    size_t stack_size = 8 \* 1024 \* 1024;$' Source/Lib/Codec/svt_threads.c)) {
        loginf r "SVT-AV2 thread stack anchor moved"
        exit 1
    }

    # rtcd, tables & block geometry once per process; geometry is one fixed table
    sed -i '/^    svt_aom_setup_common_rtcd_internal(scs->static_config.use_cpu_flags);$/,/^    svt_aom_build_blk_geom(scs->blk_geom_mds);$/c\
    svt_run_once(\&shared_once, init_shared);\
    scs->blk_geom_mds = shared_blk_geom;' Source/Lib/Globals/enc_handle.c
    sed -i '/^DEFINE_ONCE(global_tables_once);$/a\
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
    sed -i '/^    \/\/ Free per-instance block geometry table$/,/^    }$/d' Source/Lib/Globals/enc_handle.c
    sed -i 's|^        return_error = svt_av2_set_default_params(config_ptr);$|        return_error = config_ptr ? svt_av2_set_default_params(config_ptr) : SVT_ErrorNone;|' Source/Lib/Globals/enc_handle.c
    # shared table assignment is the only blk_geom_mds left; nothing frees it
    if (!((has 'svt_run_once(&shared_once, init_shared);' Source/Lib/Globals/enc_handle.c) -and
            (@(Select-String -CaseSensitive -SimpleMatch blk_geom_mds Source/Lib/Globals/enc_handle.c).Count -eq 1) -and
            (has 'config_ptr ? svt_av2_set_default_params' Source/Lib/Globals/enc_handle.c))) {
        loginf r "SVT-AV2 enc_handle setup anchors moved"
        exit 1
    }
    sed -i '/^#ifndef CONFIG_X86_AVX2_IS_GUARANTEED$/,/^#endif$/s/       0$/       1/' Source/API/svt_av2_config_macros.h

    # rtcd flags = march const: every SET_FUNCTIONS chain folds to
    # 1 tier it lands on & lto drops rest; cpuid per chunk goes too
    sed -i 's|^    flags \&= svt_aom_get_cpu_flags_to_use();$|    flags = XAV_SVT2_CPU; /* xav: -march tier */|' Source/Lib/Codec/aom_dsp_rtcd.c Source/Lib/Codec/common_dsp_rtcd.c
    sed -i 's|^        const SvtCpuFlags cpu_flags        = svt_aom_get_cpu_flags();$|        const SvtCpuFlags cpu_flags        = XAV_SVT2_CPU; /* xav: -march tier */|; s|^        const SvtCpuFlags cpu_flags_to_use = svt_aom_get_cpu_flags_to_use();$|        const SvtCpuFlags cpu_flags_to_use = XAV_SVT2_CPU;|' Source/Lib/Globals/enc_handle.c
    if (!((has 'xav: -march tier' Source/Lib/Codec/aom_dsp_rtcd.c) -and (has 'xav: -march tier' Source/Lib/Codec/common_dsp_rtcd.c) -and
            (has_re 'cpu_flags_to_use = XAV_SVT2_CPU;$' Source/Lib/Globals/enc_handle.c))) {
        loginf r "SVT-AV2 rtcd anchors moved"
        exit 1
    }
    use_isa_header Source/Lib/Codec/aom_dsp_rtcd.c Source/Lib/Codec/common_dsp_rtcd.c Source/Lib/Globals/enc_handle.c

    # init & teardown parks per thread; 10-bit 4:2:0 & 1 size per run
    # border follows sb (64/128/256 by preset); 1 list per sb
    sed -i '/^typedef struct EncDecSet {$/,/^} EncDecSet;$/s|^    uint16_t                        init_b64_total_count;$|&\
    struct EncDecSet*               xav_next;\
    uint16_t                        xav_sb;|' Source/Lib/Codec/pcs.h
    sed -i 's|^SvtErrorType svt_aom_recon_coef_creator(Ptr\* object_dbl_ptr, Ptr object_init_data_ptr);$|&\
void         svt_aom_recon_coef_park(Ptr p);|' Source/Lib/Codec/pcs.h
    sed -i '/^SvtErrorType svt_aom_recon_coef_creator(Ptr\* object_dbl_ptr, Ptr object_init_data_ptr) {$/,/^}$/c\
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
    sed -i '/^ *svt_aom_recon_coef_creator,$/,/^ *NULL,$/s|NULL,$|svt_aom_recon_coef_park,|' Source/Lib/Globals/enc_handle.c
    if (!((has xav_next Source/Lib/Codec/pcs.h) -and (has svt_aom_recon_coef_park Source/Lib/Codec/pcs.h) -and
            (has xav_recon_coef_parked Source/Lib/Codec/pcs.c) -and
            (has_re 'svt_aom_recon_coef_park,$' Source/Lib/Globals/enc_handle.c))) {
        loginf r "SVT-AV2 recon/coeff park anchors moved"
        exit 1
    }

    sed -i 's|^    if (scs->static_config.encoder_bit_depth == SVT_EIGHT_BIT) {$|    if (0) {|' Source/Lib/Globals/enc_handle.c
    sed -i 's|^    if (validate_on_the_fly_settings(p_buffer, scs, enc_handle_ptr->scs_instance->config_mutex)) {$|    if (0) {|' Source/Lib/Globals/enc_handle.c
    sed -i 's|^    SvtErrorType return_error = svt_av2_verify_settings(scs);$|    SvtErrorType return_error = SVT_ErrorNone;|' Source/Lib/Globals/enc_handle.c
    sed -i 's|^            if (svt_aom_copy_metadata_buffer(dst, src->metadata) != SVT_ErrorNone) {$|            if (1) {|' Source/Lib/Globals/enc_handle.c
    if (!((@(Select-String -CaseSensitive '^    if \(0\) \{$' Source/Lib/Globals/enc_handle.c).Count -eq 3) -and
            (@(Select-String -CaseSensitive '^            if \(1\) \{$' Source/Lib/Globals/enc_handle.c).Count -eq 2) -and
            !(has 'svt_av2_verify_settings(scs)' Source/Lib/Globals/enc_handle.c))) {
        loginf r "SVT-AV2 input path anchors moved"
        exit 1
    }
    # lp 1: send runs the kernels to the end; get only pops (no 2nd, empty run per frame)
    if (!(has '    if (enc_handle->single_thread && !svt_fifo_has_items_st(enc_handle->output_stream_buffer_consumer_fifo_ptr)) {' Source/Lib/Globals/enc_handle.c)) {
        loginf r "SVT-AV2 get_packet anchor moved"
        exit 1
    }
    sed -i '/^    if (enc_handle->single_thread && !svt_fifo_has_items_st(enc_handle->output_stream_buffer_consumer_fifo_ptr)) {$/,/^    }$/d' Source/Lib/Globals/enc_handle.c

    $null = New-Item -ItemType Directory -Force "${pgo_dir}"
    loginf b "Downloading PGO training video"
    curl -fL "https://media.xiph.org/video/derf/webm/Netflix_FoodMarket2_4096x2160_60fps_10bit_420.webm" -o "${pgo_dir}/i.webm" >> "${logfile}" 2>&1
    ffmpeg -hide_banner -v error -stats -y -nostdin -i "${pgo_dir}/i.webm" -frames:v 65 -vf "scale=1024:576:flags=lanczos+accurate_rnd+full_chroma_int:param0=4,setsar=1,setdar=16/9" -pix_fmt yuv420p10le -strict -1 -f rawvideo "${pgo_dir}/i.yuv" >> "${logfile}" 2>&1
    Remove-Item "${pgo_dir}/i.webm"

    cd Build/linux
    $HAS_512 = if (target_avx512) { 'enable-avx512' } else { 'disable-avx512' }
    $env:LLVM_PROFILE_FILE = "${pgo_dir}/%p.profraw"
    # as svt-av1: no aligned alloc (ucrt), types capped at 16; llvm-profdata by name; nasm.exe by full name
    # own symbol hiding is ld -r & objcopy on non-bitcode; xav's own is below
    $svt_args = "asm=nasm.exe", "static", "disable-lto", "${HAS_512}", "native", "jobs=${env:NUMBER_OF_PROCESSORS}", "release", "verbose", "log-quiet", "enable-pgo", "pgo-dir=${pgo_dir}"
    $svt_cmake = "-DCMAKE_C_FLAGS=${env:CFLAGS} -fmax-type-align=16", "-DLLVM_PROFDATA=llvm-profdata", "-DCMAKE_OUTPUT_DIRECTORY=${pgo_dir}", "-DSVT_AV2_LOCALIZE_SYMBOLS=OFF"
    loginf b "SVT-AV2 PGO generate"
    sh ./build.sh @svt_args pgo-compile-gen -- @svt_cmake "-DCMAKE_C_FLAGS_RELEASE=-DNDEBUG ${env:CFLAGS}" >> "${logfile}" 2>&1
    loginf b "Running PGO training encode"
    & "${pgo_dir}/svtav2.exe" -i "${pgo_dir}/i.yuv" -b NUL @pgo_params >> "${logfile}" 2>&1

    # svt-av1 (& avm) define many same names; asm takes xav2_ and
    # c reaches it through these; c names stay so the profile still matches
    & ${env:NM} -g --defined-only --format=just-symbols (Get-ChildItem -Recurse -File Release -Filter '*.asm.obj').FullName |
        Where-Object { $_ -cmatch '^[A-Za-z_][A-Za-z0-9_]*$' } | Sort-Object -CaseSensitive -Unique | ForEach-Object { "#define ${_} xav2_${_}" } > "${pgo_dir}/xav.h"
    loginf b "SVT-AV2 PGO use"
    sh ./build.sh @svt_args pgo-compile-use -- @svt_cmake "-DCMAKE_C_FLAGS_RELEASE=-DNDEBUG ${env:CFLAGS} -include ${pgo_dir}/xav.h" "-DCMAKE_ASM_NASM_FLAGS=--gprefix xav2_" >> "${logfile}" 2>&1

    # 1 module, all internal but what xav calls; own lto (xav) & codegen:
    # an lto link holds 1 prof summary, svt-av1's; only api calls cross
    # paths pass the command line limit; llvm-link reads them from a file
    (Get-ChildItem -Recurse -File Release/Source/Lib, Release/third_party/fastfeat -Filter '*.c.obj').FullName.ForEach{ "`"$($_.Replace('\', '/'))`"" } > "${pgo_dir}/objs.rsp"
    llvm-link "@${pgo_dir}/objs.rsp" -o "${pgo_dir}/a.bc" >> "${logfile}" 2>&1
    opt '-passes=internalize,lto<O3>' '-internalize-public-api-list=svt_av2_enc_init_handle,svt_av2_enc_set_parameter,svt_av2_enc_parse_parameter,svt_av2_enc_init,svt_av2_enc_send_picture,svt_av2_enc_get_packet,svt_av2_enc_release_out_buffer,svt_av2_enc_deinit,svt_av2_enc_deinit_handle' -inline-threshold=1000 -extra-vectorizer-passes "${pgo_dir}/a.bc" -o "${pgo_dir}/b.bc" >> "${logfile}" 2>&1
    & ${env:CC} (-split ${env:CFLAGS}.Replace('-flto=full', '').Replace('-fwhole-program-vtables', '')) -c -Xclang -disable-llvm-passes -ffunction-sections -fdata-sections -mllvm -enable-ext-tsp-block-placement "${pgo_dir}/b.bc" -o "${pgo_dir}/svtav2.obj" >> "${logfile}" 2>&1
    & ${env:AR} rcs "${pgo_dir}/xav.lib" "${pgo_dir}/svtav2.obj" (Get-ChildItem -Recurse -File Release/Source/Lib -Filter '*.asm.obj').FullName >> "${logfile}" 2>&1
    $null = New-Item -ItemType Directory -Force "${BUILD_DIR}/SVT-AV2/Bin/Release"
    Move-Item "${pgo_dir}/xav.lib" "${BUILD_DIR}/SVT-AV2/Bin/Release/svtav2.lib"

    Remove-Item -Recurse -Force "${pgo_dir}"
    Remove-Item "${logfile}"
    loginf g "SVT-AV2 built successfully"
}

function build_avm {
    if (Test-Path "${BUILD_DIR}/avm/build/libavm_full.a") { return }

    loginf b "Building AVM (AV2 + TFLite)"

    $script:logfile = "${TMP}/build_avm_${env:XAV_PID}.log"
    $null > "${logfile}"

    cd "${BUILD_DIR}/avm"

    sed -i '/^static void ensure_tflite_init(void \*\*context, MODEL_TYPE model_type) {$/i\
static thread_local PartSplitContext *tls_part_split;' av2/encoder/part_split_prune_tflite.cc
    sed -i 's|^  if (\*context == nullptr) \*context = new PartSplitContext();$|  if (*context == nullptr) {\n    if (tls_part_split == nullptr) tls_part_split = new PartSplitContext();\n    *context = tls_part_split;\n  }|' av2/encoder/part_split_prune_tflite.cc
    sed -i '/^extern "C" void av2_part_prune_tflite_close(void \*\*context) {$/,/^}$/c\
extern "C" void av2_part_prune_tflite_close(void **context) { *context = nullptr; }' av2/encoder/part_split_prune_tflite.cc
    sed -i '/^static void ensure_tflite_init(void \*\*context, int model_index) {$/i\
static thread_local DipContext *tls_dip;' av2/encoder/intra_dip_mode_prune_tflite.cc
    sed -i 's|^    \*context = new DipContext();$|    if (tls_dip == nullptr) tls_dip = new DipContext();\n    *context = tls_dip;|' av2/encoder/intra_dip_mode_prune_tflite.cc
    sed -i '/^extern "C" void intra_dip_mode_prune_close(void \*\*context) {$/,/^}$/c\
extern "C" void intra_dip_mode_prune_close(void **context) { *context = nullptr; }' av2/encoder/intra_dip_mode_prune_tflite.cc

    # avm uses MAX_RATIONAL_FACTOR w/ lanczos off too; its header comes only w/ lanczos on
    sed -i '0,/^#if CONFIG_LANCZOS_RESAMPLE$/s//#include "common\/lanczos_resample.h"\n&/' av2/encoder/scale.c
    # avm turns fma contraction off for arm64 & x86 determinism
    sed -i '/ffp-contract=off/d' cmake/avm_configure.cmake

    sed -i 's|^    \*kf_group_err +=$|    if (kf_group_err != NULL) *kf_group_err +=|' av2/encoder/pass2_strategy.c

    sed -i '\|generic/avm_scale.c"$|d;\|generic/gen_scalers.c"$|d' avm_scale/avm_scale.cmake

    sed -i 's/^#if ARCH_X86 || ARCH_X86_64$/#if 0/' avm/src/avm_encoder.c
    sed -i 's/if (!ctx || (img \&\& !duration))/if (0)/' avm/src/avm_encoder.c
    sed -i 's/if (!ctx->iface || !ctx->priv)/if (0)/g' avm/src/avm_encoder.c
    sed -i 's/if (!(ctx->iface->caps \& AVM_CODEC_CAP_ENCODER))/if (0)/g' avm/src/avm_encoder.c
    sed -i 's/if (!iter)/if (0)/' avm/src/avm_encoder.c
    sed -i 's|^                                    const avm_image_t \*img) {$|                                    const avm_image_t *img) { return AVM_CODEC_OK;|' av2/av2_cx_iface.c
    sed -i 's|^                                       const struct av2_extracfg \*extra_cfg) {$|                                       const struct av2_extracfg *extra_cfg) { return AVM_CODEC_OK;|' av2/av2_cx_iface.c
    sed -i '/^static avm_codec_err_t encoder_encode(/,/^    if (res == AVM_CODEC_OK) {$/s|^    if (res == AVM_CODEC_OK) {$|    if (ctx->cx_data == NULL) {|' av2/av2_cx_iface.c

    # gemmlowp hands cl switches to win compilers; avm unpacks on every configure
    sed -i 's|^    execute_process(COMMAND bash -c "${EXTRACT_DEPS_TO_BUILD}")$|&\n    execute_process(COMMAND sed -i "/add_definitions(.bigobj/d" ${CMAKE_BINARY_DIR}/gemmlowp/contrib/CMakeLists.txt)|' CMakeLists.txt
    if (!(has 'add_definitions(.bigobj' CMakeLists.txt)) {
        loginf r "AVM tflite unpack anchor moved"
        exit 1
    }

    # FLATBUFFERS_LOCALE_INDEPENDENT; posix strtof_l for a gnu-style driver; headers key on _MSC_VER
    cmake -B build -G Ninja `
        -DCMAKE_BUILD_TYPE=Release `
        "-DCMAKE_C_COMPILER=${env:CC}" `
        "-DCMAKE_CXX_COMPILER=${env:CXX}" `
        "-DCMAKE_C_FLAGS=${env:CFLAGS}" `
        "-DCMAKE_CXX_FLAGS=${env:CXXFLAGS}" `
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
        -DCONFIG_TENSORFLOW_LITE=1 >> "${logfile}" 2>&1

    # tflite deps unpacked by conf above
    # isa tests read -march const; lto keeps 1 kernel tier
    foreach ($xnn in (Get-ChildItem build/XNNPACK/src/configs/*.c).FullName.Replace('\', '/')) {
        if (!(has 'hardware_config->use_x86_' $xnn)) { continue }
        sed -i -E 's/hardware_config->use_x86_([a-z0-9_]+)/XAV_XNN_\U\1/g' $xnn
        use_isa_header $xnn
    }
    # ruy compile only one x86 march path
    sed -i 's@^constexpr Path kDefaultArchPaths = Path::kAvx | Path::kAvx2Fma | Path::kAvx512;$@constexpr Path kDefaultArchPaths = XAV_AVX512 ? Path::kAvx512 : Path::kAvx2Fma; /* xav: -march tier */@' build/ruy/ruy/path.h
    if (!((has 'xav: -march tier' build/ruy/ruy/path.h) -and !(has 'hardware_config->use_x86_' build/XNNPACK/src/configs/*.c))) {
        loginf r "AVM tflite (xnnpack/ruy) anchors moved"
        exit 1
    }
    use_isa_header build/ruy/ruy/path.h

    ninja -C build avm >> "${logfile}" 2>&1

    $mri = @('create build/libavm_full.a', 'addlib build/avm.lib')
    $mri += Get-ChildItem build -Recurse -Filter *.lib | Where-Object Name -ne avm.lib | ForEach-Object { "addlib $($_.FullName.Replace('\', '/'))" }
    $mri + 'save' + 'end' | & ${env:AR} -M >> "${logfile}" 2>&1

    Remove-Item "${logfile}"
    loginf g "AVM built successfully"
}

function build_vvenc {
    if (Test-Path "${BUILD_DIR}/vvenc/lib/release-static/vvenc.lib") { return }

    loginf b "Building VVenC"

    $script:logfile = "${TMP}/build_vvenc_${env:XAV_PID}.log"
    $null > "${logfile}"

    cd "${BUILD_DIR}/vvenc"

    sed -i 's/set( CMAKE_POSITION_INDEPENDENT_CODE TRUE )/set( CMAKE_POSITION_INDEPENDENT_CODE FALSE )/' CMakeLists.txt
    sed -i 's/set( CMAKE_CXX_STANDARD 14 )/set( CMAKE_CXX_STANDARD 20 )/' CMakeLists.txt

    sed -i '/setSIMDExtension( nullptr );/d' source/Lib/vvenc/vvencimpl.cpp
    sed -i '/m_cEncoderInfo = createEncoderInfoStr();/d' source/Lib/vvenc/vvencimpl.cpp
    sed -i '/m_cVVEncCfgExt = \*config;/d' source/Lib/vvenc/vvencimpl.cpp
    sed -i '/vvenc_config           m_cVVEncCfgExt;/d' source/Lib/vvenc/vvencimpl.h
    sed -i 's/if ( vvenc_init_config_parameter(&m_cVVEncCfg) )/if ( !m_cVVEncCfg.m_configDone \&\& vvenc_init_config_parameter(\&m_cVVEncCfg) )/' source/Lib/vvenc/vvencimpl.cpp
    sed -i '/malloc_trim(0);/d' source/Lib/vvenc/vvencimpl.cpp
    sed -i 's/! xConvertVerifyYUVBuffer( pcYUVBuffer )/false/' source/Lib/vvenc/vvencimpl.cpp
    sed -i '/^int VVEncImpl::encode(/,/^  int iRet= VVENC_OK;$/s|^  if(|  if( false \&\& |' source/Lib/vvenc/vvencimpl.cpp
    sed -i '/^    if( m_eState == INTERNAL_STATE_FLUSHING ) { m_cErrorString = "encoder already received flush indication/,/^    if ( false )$/s|^    if(|    if( false \&\& |' source/Lib/vvenc/vvencimpl.cpp
    sed -i '/memset( accessUnit->infoString, 0, sizeof( accessUnit->infoString ) );/d' source/Lib/vvenc/vvenc.cpp
    sed -i -e '/^  accessUnit->cts             = 0;$/d' -e '/^  accessUnit->dts             = 0;$/d' `
        -e '/^  accessUnit->ctsValid        = false;$/d' -e '/^  accessUnit->dtsValid        = false;$/d' `
        -e '/^  accessUnit->sliceType       = VVENC_NUMBER_OF_SLICE_TYPES;$/d' `
        -e '/^  accessUnit->refPic          = false;$/d' -e '/^  accessUnit->temporalLayer   = 0;$/d' `
        -e '/^  accessUnit->poc             = 0;$/d' -e '/^  accessUnit->status          = 0;$/d' `
        -e '/accessUnit->infoString\[0\]/d' source/Lib/vvenc/vvenc.cpp
    sed -i '/^VVENC_DECL void vvenc_accessUnit_reset/,/^}/s|^  if( nullptr == accessUnit )$|  if( false )|' source/Lib/vvenc/vvenc.cpp
    sed -i 's|^  if ( ! bflag )$|  if ( true )|' source/Lib/vvenc/vvencCfg.cpp
    sed -i 's/m_nalUnitData\.str()\.c_str()/m_nalUnitData.view().data()/g' source/Lib/vvenc/vvencimpl.cpp source/Lib/EncoderLib/EncGOP.cpp
    sed -i 's/m_nalUnitData\.str()\.size()/m_nalUnitData.view().size()/g' source/Lib/vvenc/vvencimpl.cpp source/Lib/EncoderLib/EncGOP.cpp
    sed -i '/xPrintPictureInfo ( pic, au, digestStr, m_pcEncCfg->m_printFrameMSE, isEncodeLtRef );/d' source/Lib/EncoderLib/EncGOP.cpp
    sed -i '/xCalcDistortion( pic, \*slice->sps );/d' source/Lib/EncoderLib/EncPicture.cpp
    sed -i 's|^#define CHECK(c,x)          if(c){ THROW(x); }$|#define CHECK(c,x)|' source/Lib/CommonLib/TypeDef.h

    # init x86 switches read march const; lto keeps 1 tier
    sed -i '/^X86_VEXT read_x86_extension_flags( X86_VEXT request )$/{n;s|^{$|{\
  return XAV_VVENC_VEXT; /* xav: -march tier */|}' source/Lib/CommonLib/x86/CommonDefX86.cpp
    if (!(has 'xav: -march tier' source/Lib/CommonLib/x86/CommonDefX86.cpp)) {
        loginf r "VVenC CommonDefX86.cpp anchor moved"
        exit 1
    }
    use_isa_header source/Lib/CommonLib/x86/CommonDefX86.cpp

    cmake -B build -G Ninja `
        -DCMAKE_BUILD_TYPE=Release `
        "-DCMAKE_C_COMPILER=${env:CC}" `
        "-DCMAKE_CXX_COMPILER=${env:CXX}" `
        "-DCMAKE_C_FLAGS=${env:CFLAGS}" `
        "-DCMAKE_CXX_FLAGS=${env:CXXFLAGS}" `
        -DBUILD_SHARED_LIBS=OFF `
        -DVVENC_ENABLE_WERROR=OFF `
        -DVVENC_ENABLE_INSTALL=OFF `
        -DVVENC_ENABLE_LINK_TIME_OPT=OFF `
        -DVVENC_ENABLE_UNSTABLE_API=OFF `
        -DVVENC_ENABLE_TRACING=OFF >> "${logfile}" 2>&1
    ninja -C build vvenc >> "${logfile}" 2>&1

    Remove-Item "${logfile}"
    loginf g "VVenC built successfully"
}

function build_x265 {
    if (Test-Path "${BUILD_DIR}/x265_git/source/build-xav/x265.lib") { return }

    loginf b "Building x265"

    $script:logfile = "${TMP}/build_x265_${env:XAV_PID}.log"
    $null > "${logfile}"

    cd "${BUILD_DIR}/x265_git/source"

    # 1 memcpy per param clone; no cpu_detect, default fill, field walk
    sed -i '/^    if(param) PARAM_NS::x265_param_default(param);$/,/^    x265_copy_params(zoneParam, p);$/c\
    if (!param || !latestParam || !zoneParam)\
        goto fail;\
    memcpy(param, p, sizeof(x265_param));\
    memcpy(latestParam, p, sizeof(x265_param));\
    memcpy(zoneParam, p, sizeof(x265_param));' encoder/api.cpp
    sed -i '/x265_log(param, X265_LOG_INFO, "HEVC encoder version/d' encoder/api.cpp
    sed -i '/x265_log(param, X265_LOG_INFO, "build info/d' encoder/api.cpp
    sed -i '/^    x265_print_params(param);$/d' encoder/api.cpp
    sed -i '/^    x265_setup_primitives(param);$/d' encoder/api.cpp

    # asm tables become process wide
    sed -i '/^    x265_report_simd(param);$/d' common/primitives.cpp
    @'

extern "C" void xav_x265_setup(x265_param *param) { X265_NS::x265_setup_primitives(param); }
'@ >> common/primitives.cpp

    # these land in xav's sink; no buffer built
    sed -i 's|^void general_log(const x265_param\* param, const char\* caller, int level, const char\* fmt, ...)$|extern "C" void xav_x265_log(const char *msg, int len);\nvoid general_log(const x265_param* param, const char* caller, int level, const char* fmt, ...)|' common/common.cpp
    sed -i 's|^    if (param \&\& level > param->logLevel)$|    if (level > X265_LOG_WARNING)|' common/common.cpp
    sed -i 's|^    vsnprintf(buffer + p, bufferSize - p, fmt, arg);$|    p += vsnprintf(buffer + p, bufferSize - p, fmt, arg);\n    if (p >= bufferSize) p = bufferSize - 1;|' common/common.cpp
    sed -i 's|^    fputs(buffer, stderr);$|    xav_x265_log(buffer, p);|' common/common.cpp
    sed -i 's|^        fputs(buffer, stderr);$|        xav_x265_log(buffer, p);|' common/common.cpp

    # scalar per-pix luma/chroma histog per frame; remove
    sed -i 's@^    if (param.csvLogLevel >= 2 || param.maxCLL || param.maxFALL)$@    if (0)@' common/picyuv.cpp
    sed -i 's@^    if (param.csvLogLevel >= 2)$@    if (0)@' common/picyuv.cpp

    # remove per frame free, re-malloc
    sed -i '/^void NALList::takeContents(NALList& other)$/,/^}$/c\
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

    sed -i 's|^%if FORMAT_ELF$|%if 0 ; xav: non-PIC build has no GOT; the lea is a plain abs32|' common/x86/pixel-util8.asm

    # frame enc; runs on caller; worker is one thread; encode order fixed
    sed -i '/^class FrameEncoder : public WaveFront, public Thread$/,/^public:$/s|^public:$|public:\n\n    /* xav: nothing here is threaded; threadMain is only this encoder''s setup now */\n    void setupInPlace() { threadMain(); }\n|' encoder/frameencoder.h
    sed -i 's|^    m_enable.trigger();$|    /* xav: compress in place. the bCTUInfo and AVC_INFO waits that guarded this\n     * in threadMain only ever complete from another thread, and there is none */\n    for (int layer = 0; layer < m_param->numLayers; layer++)\n        compressFrame(layer);|' encoder/frameencoder.cpp
    sed -i '/^    m_done.trigger();     \/\* signal that thread is initialized \*\/$/,/^}$/c\
}' encoder/frameencoder.cpp
    sed -i '/^        \/\* block here until worker thread completes \*\/$/d' encoder/frameencoder.cpp
    sed -i '/^        m_done.wait();$/d' encoder/frameencoder.cpp
    sed -i '/^        m_frameEncoder\[i\]->start();$/,/^        m_frameEncoder\[i\]->m_done.wait(); \/\* wait for thread to initialize \*\/$/c\
        m_frameEncoder[i]->setupInPlace();' encoder/encoder.cpp
    sed -i '/^            m_frameEncoder\[i\]->m_enable.trigger();$/d' encoder/encoder.cpp

    # with no pool, numaPools strlen+strcmp per encoder goes
    sed -i 's|^    bool allowPools = !strlen(p->numaPools) \|\| strcmp(p->numaPools, "none");$|    bool allowPools = false; /* xav: this build has no worker pool to allocate */|' encoder/encoder.cpp
    sed -i 's|^    if (m_param->lookaheadThreads > 0)$|    if (0) /* xav: the lookahead runs on the caller, like everything else */|' encoder/encoder.cpp

    # match lookahead with xav cap
    sed -i 's|^#define X265_LOOKAHEAD_MAX 250$|#define X265_LOOKAHEAD_MAX 300|' x265.h

    sed -i 's@^    pps->numRefIdxDefault\[0\] = 1 + !!m_param->bEnableSCC;;$@    /* xav: the qp a frame of base complexity gets, which is the anchor the\n     * rate factor is built on in RateControl::init and getQScale */\n    double anchor = m_param->rc.rfConstant;\n    if (m_param->rc.cuTree \&\& !m_param->rc.hevcAq)\n        anchor += (1.0 - m_param->rc.qCompress) * (13.5 + 6.0 * X265_LOG2(BASE_FRAME_DURATION /\n                  CLIP_DURATION((double)m_param->fpsDenom / m_param->fpsNum)));\n    m_iPPSQpMinus26 = x265_clip3(-(26 + QP_BD_OFFSET), 25, (int)(anchor + 0.5) - 26);\n\n    pps->numRefIdxDefault[0] = X265_MIN(m_param->maxNumReferences, MAX_NUM_REF - 1);@' encoder/encoder.cpp
    sed -i 's@^    pps->numRefIdxDefault\[1\] = 1;$@    pps->numRefIdxDefault[1] = 1 + !!m_param->bBPyramid;@' encoder/encoder.cpp

    # primitive setup & cpuid read march
    # asm tiers nothing selects removed at link
    sed -i '0,/^void setupAssemblyPrimitives(EncoderPrimitives &p, int cpuMask) \/\/ Main10$/{//{n;s|^{$|{\
    cpuMask = XAV_X265_CPU; /* xav: -march tier */|}}' common/x86/asm-primitives.cpp
    sed -i '/^void setupIntrinsicPrimitives(EncoderPrimitives &p, int cpuMask)$/{n;s|^{$|{\
    cpuMask = XAV_X265_CPU; /* xav: -march tier */|}' common/vec/vec-primitives.cpp
    sed -i '0,/^uint32_t cpu_detect(bool benableavx512 )$/{//{n;s|^{$|{\
    return XAV_X265_CPU; /* xav: -march tier */|}}' common/cpu.cpp
    if (!((has 'xav: -march tier' common/x86/asm-primitives.cpp) -and
            (has 'xav: -march tier' common/vec/vec-primitives.cpp) -and (has 'xav: -march tier' common/cpu.cpp))) {
        loginf r "x265 primitive/cpu anchors moved"
        exit 1
    }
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
    sed -i 's/-std=gnu++98/-std=gnu++14/; s/^if(CMAKE_RC_COMPILER)$/if(0)/' CMakeLists.txt

    # CMP0091 policy range predates runtime lib switch (dll crt would be picked)
    cmake -S . -B build-xav -G Ninja `
        -DCMAKE_POLICY_DEFAULT_CMP0091=NEW `
        -DCMAKE_BUILD_TYPE=Release `
        "-DCMAKE_C_COMPILER=${env:CC}" `
        "-DCMAKE_CXX_COMPILER=${env:CXX}" `
        "-DCMAKE_C_FLAGS=${env:CFLAGS}" `
        "-DCMAKE_CXX_FLAGS=${env:CXXFLAGS}" `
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
        -DWARNINGS_AS_ERRORS=OFF >> "${logfile}" 2>&1
    ninja -C build-xav x265-static >> "${logfile}" 2>&1

    Remove-Item "${logfile}"
    loginf g "x265 built successfully"
}

function build_x264 {
    if (Test-Path "${BUILD_DIR}/x264/libx264.a") { return }

    loginf b "Building x264"

    $script:logfile = "${TMP}/build_x264_${env:XAV_PID}.log"
    $null > "${logfile}"

    cd "${BUILD_DIR}/x264"

    # match lookahead with xav cap
    sed -i 's|^#define X264_LOOKAHEAD_MAX 250$|#define X264_LOOKAHEAD_MAX 300|' common/base.h

    # these land in xav's sink; stderr holds progs frame
    sed -i '/^    fprintf( stderr, "x264 \[%s\]: ", psz_prefix );$/,/^    x264_vfprintf( stderr, psz_fmt, arg );$/c\
    extern void xav_x264_log( const char *msg, int len );\
    char buf[4096];\
    int n = snprintf( buf, sizeof(buf), "x264 [%s]: ", psz_prefix );\
    n += vsnprintf( buf + n, sizeof(buf) - n, psz_fmt, arg );\
    if( n >= (int)sizeof(buf) ) n = (int)sizeof(buf) - 1;\
    xav_x264_log( buf, n );' common/base.c

    # c++ flags break its -fno-lto probes
    # c++ libs get split units from -fwhole-program-vtables
    $env:CFLAGS = ${env:CFLAGS}.Replace('-fwhole-program-vtables', '').Replace('-fvisibility-inlines-hidden', '') + ' -fsplit-lto-unit'

    # cpu flags march const (detect, validate & all *_init)
    # asm tiers nothing selects removed
    sed -i 's|^        uint32_t cpuflags = x264_cpu_detect();$|        uint32_t cpuflags = XAV_X264_CPU; /* xav: -march tier */|' encoder/encoder.c
    sed -i '0,/^uint32_t x264_cpu_detect( void )$/{//{n;s|^{$|{\
    return XAV_X264_CPU; /* xav: -march tier */|}}' common/cpu.c
    if (!((has 'xav: -march tier' encoder/encoder.c) -and (has 'xav: -march tier' common/cpu.c))) {
        loginf r "x264 cpu anchors moved"
        exit 1
    }
    use_isa_header encoder/encoder.c common/cpu.c

    # we only want highest simd target has
    sed -i '/^#if (ARCH_X86 || ARCH_X86_64) \&\& HIGH_BIT_DEPTH$/,/^#endif$/c\
    /* xav: keep avx512; upstream drops it here for hbd */' encoder/encoder.c

    # process wide cpu-dispatch; build tables once
    sed -i '/^\/\/#define DEBUG_MB_TYPE$/i\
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

    sed -i '/^    x264_predict_16x16_init( h->param.cpu, h->predict_16x16 );$/,/^    x264_bitstream_init( h->param.cpu, \&h->bsf );$/c\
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
    sed -i "s/cc_check '' -mpreferred-stack-boundary=6 ;/false ;/; s/cc_check '' -mstack-alignment=64 ;/false ;/" configure

    # its windows link flags are gnu ld's; lld-link takes --image-base's value for input file
    # binutils no exist; strings is llvm's
    sed -i '/-Wl,--high-entropy-va\|-Wl,--dynamicbase\|-Wl,--image-base/d; s/\${cross_prefix}strings/llvm-strings/g' configure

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
        --chroma-format=420 >> "${logfile}" 2>&1
    make "-j${env:NUMBER_OF_PROCESSORS}" libx264.a >> "${logfile}" 2>&1

    Remove-Item "${logfile}"
    loginf g "x264 built successfully"
}

function build_vvdec {
    if (Test-Path "${BUILD_DIR}/vvdec/lib/release-static/vvdec.lib") { return }

    loginf b "Building VVdeC"

    $script:logfile = "${TMP}/build_vvdec_${env:XAV_PID}.log"
    $null > "${logfile}"

    cd "${BUILD_DIR}/vvdec"

    sed -i 's/set( CMAKE_POSITION_INDEPENDENT_CODE TRUE )/set( CMAKE_POSITION_INDEPENDENT_CODE FALSE )/' CMakeLists.txt
    sed -i 's/set( CMAKE_CXX_STANDARD 14 )/set( CMAKE_CXX_STANDARD 20 )/' CMakeLists.txt

    sed -i '/^int VVDecImpl::decode(/,/not supported feature detected/s|^  if(|  if( false \&\& |' source/Lib/vvdec/vvdecimpl.cpp
    sed -i '/^  if( !rcAccessUnit.payload )$/,/^  int iRet = VVDEC_OK;$/s|^  if(|  if( false \&\& |' source/Lib/vvdec/vvdecimpl.cpp
    sed -i '/^      bool bStartCodeFound = false;$/,/^      pushNalEndPos( rcAccessUnit.payloadUsedSize );$/c\
      const size_t iStartCodeSizeVec[1] = { rcAccessUnit.payload[2] == 1 ? (size_t)3 : (size_t)4 };\
      const size_t iStartCodePosVec[1] = { iStartCodeSizeVec[0] };\
      int iLastPos = rcAccessUnit.payloadUsedSize;\
      while( iLastPos > 0 \&\& rcAccessUnit.payload[iLastPos-1] == 0 )\
      {\
        iLastPos--;\
      }\
      const size_t iAUEndPosVec[1] = { (size_t)iLastPos };' source/Lib/vvdec/vvdecimpl.cpp
    sed -i 's/!iStartCodePosVec.empty() && iStartCodePosVec\[0\] != iStartCodeSizeVec\[0\]/false/' source/Lib/vvdec/vvdecimpl.cpp
    sed -i 's/iAU < iStartCodePosVec.size()/iAU < 1/' source/Lib/vvdec/vvdecimpl.cpp
    sed -i 's|parserFrameDelay = std::min<int>( ( numDecThreads \* DEFAULT_PARSE_DELAY_FACTOR ) >> 4, DEFAULT_PARSE_DELAY_MAX );|parserFrameDelay = (int) m_decLibRecon.size();|' source/Lib/DecoderLib/DecLib.cpp

    cmake -B build -G Ninja `
        -DCMAKE_BUILD_TYPE=Release `
        "-DCMAKE_C_COMPILER=${env:CC}" `
        "-DCMAKE_CXX_COMPILER=${env:CXX}" `
        "-DCMAKE_C_FLAGS=${env:CFLAGS}" `
        "-DCMAKE_CXX_FLAGS=${env:CXXFLAGS}" `
        -DBUILD_SHARED_LIBS=OFF `
        -DVVDEC_LIBRARY_ONLY=ON `
        -DVVDEC_ENABLE_WERROR=OFF `
        -DVVDEC_ENABLE_LINK_TIME_OPT=OFF `
        -DVVDEC_ENABLE_UNSTABLE_API=OFF `
        -DVVDEC_ENABLE_TRACING=OFF >> "${logfile}" 2>&1
    ninja -C build vvdec >> "${logfile}" 2>&1

    Remove-Item "${logfile}"
    loginf g "VVdeC built successfully"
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
    $env:LDFLAGS = '-fuse-ld=lld -Wl,-opt:ref -Wl,-opt:icf -Wl,-opt:lldlto=3 -Wl,-include:_tls_used'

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

$ENCODER_NAMES = @('SVT-AV2', 'AVM', 'VVenC', 'x265', 'x264')
$ENCODER_FEATS = @('svtav2', 'avm', 'vvenc', 'x265', 'x264')
$ENC_ON = @{}
foreach ($i in $ENCODER_FEATS) { $ENC_ON[$i] = 0 }

$SVT_FORK_NAMES = @('hdr', 'essential', 'mainline')
$SVT_FORK_URLS = @(
    'https://github.com/juliobbv-p/svt-av1-hdr'
    'https://github.com/nekotrix/SVT-AV1-Essential'
    'https://github.com/AOMediaCodec/SVT-AV1'
)

function check_cpu {
    if ([Runtime.Intrinsics.X86.Avx2]::IsSupported) { return }
    loginf r "xav needs an x86-64 CPU with ${B}AVX2${R} (Intel Haswell (2013) / AMD Excavator (2015) or newer)"
    Write-Host "${C}Your CPU:${W} $((Get-CimInstance Win32_Processor).Name)${N}"
    exit 1
}

function main {
    check_cpu

    switch ($preset) {
        'static_tq' { $script:mode_choice = 1 }
        'static_notq' { $script:mode_choice = 2 }
        '' { }
        default {
            Write-Host "Unknown preset: ${preset}"
            Write-Host "Valid presets:"
            Write-Host "  static_tq"
            Write-Host "  static_notq"
            exit 1
        }
    }

    $script:BUILD_MODES = @(
        'With TQ'
        'Without TQ'
    )

    if ($preset) {
        install_deps
        ensure_rustup_nightly
        detect_deps
    } else {
        show_build_menu

        while ($true) {
            Write-Host -NoNewline "${C}Build Mode: ${N}"
            $script:mode_choice = Read-Host
            if ($mode_choice -match '^[1-2]$') {
                $script:mode_choice = [int]$mode_choice
                loginf g "Mode: $($BUILD_MODES[$mode_choice - 1])"
                break
            }
        }
    }

    if ($preset) {
        foreach ($e in $encoders -split ',' -ne '') {
            if (!$ENC_ON.ContainsKey($e)) {
                Write-Host "${R}Unknown encoder: ${e}${N}"
                Write-Host "Valid encoders: ${ENCODER_FEATS}"
                exit 1
            }
            $ENC_ON[$e] = 1
        }
    } else {
        select_encoders
    }

    $feats = @()
    if ($mode_choice -eq 1) { $feats += 'vship' }
    if (${env:HW} -eq 'cuda') { $feats += 'cuda' }
    $cargo_features = @('--no-default-features')
    if ($feats) { $cargo_features += '--features', ($feats -join ',') }

    $enc_list = 'SVT-AV1'
    for ($i = 0; $i -lt $ENCODER_FEATS.Count; $i++) {
        if ($ENC_ON[$ENCODER_FEATS[$i]]) {
            $enc_list += ", $($ENCODER_NAMES[$i])"
            $cargo_features += '--features', $ENCODER_FEATS[$i]
        }
    }
    loginf g "Encoders: ${enc_list}"

    loginf g "Hardware backend: ${env:HW}"

    if ($svt_fork) {
        $fork_idx = [array]::IndexOf($SVT_FORK_NAMES, $svt_fork)
        if ($fork_idx -eq -1) {
            Write-Host "${R}Unknown SVT-AV1 fork: ${svt_fork}${N}"
            Write-Host "Valid forks: ${SVT_FORK_NAMES}"
            exit 1
        }
    } else {
        Write-Host "`n${C}Select SVT-AV1 fork:${N}"
        for ($i = 0; $i -lt $SVT_FORK_NAMES.Count; $i++) {
            Write-Host "  ${Y}$($i + 1)) ${P}$($SVT_FORK_NAMES[$i])${N}"
        }
        Write-Host
        while ($true) {
            Write-Host -NoNewline "${C}Fork: ${N}"
            $fork_choice = Read-Host
            if ($fork_choice -match '^[1-3]$') {
                $fork_idx = [int]$fork_choice - 1
                break
            }
        }
    }
    $env:svt_fork_name = $SVT_FORK_NAMES[$fork_idx]
    if (${env:svt_fork_name} -eq 'essential') { $cargo_features += '--features', 'svt-essential' }
    $script:svt_fork_url = $SVT_FORK_URLS[$fork_idx]
    loginf g "SVT-AV1 fork: ${env:svt_fork_name}"

    cleanup_existing

    setup_toolchain

    clone_phase

    if ($ENC_ON['svtav2']) { bg build_svtav2 }
    if ($mode_choice -eq 1 -and ($ENC_ON['svtav2'] -or $ENC_ON['avm'])) { bg build_dav2d }
    if ($ENC_ON['avm']) { bg build_avm }
    if ($ENC_ON['vvenc']) { bg build_vvenc }
    if ($ENC_ON['vvenc'] -and $mode_choice -eq 1) { bg build_vvdec }
    if ($ENC_ON['x265']) { bg build_x265 }
    if ($ENC_ON['x264']) { bg build_x264 }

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
            if ($mode_choice -eq 1) { bg build_vship }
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

    loginf b "Building XAV"

    $script:logfile = "${TMP}/build_cargo_${env:XAV_PID}.log"

    # build scripts are dll crt; vcruntime140.dll comes with vs studio, not windows
    $env:PATH += ";${env:VCToolsInstallDir}bin\Hostx64\x64"
    cargo build --release @cargo_features > "${logfile}" 2>&1

    Remove-Item "${logfile}"
    loginf g "Build complete: ${XAV_DIR}/target/x86_64-pc-windows-msvc/release/xav.exe"
    Get-Item "${XAV_DIR}/target/x86_64-pc-windows-msvc/release/xav.exe" | Out-Host

    $bin = "${HOME}\.local\bin"
    $null = New-Item -ItemType Directory -Force $bin
    Copy-Item "${XAV_DIR}/target/x86_64-pc-windows-msvc/release/xav.exe" $bin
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
    try { & $job } catch { handle_err $_ }
    exit
}

# jobs still running end with all they started; no log stays
try { main } catch { handle_err $_ } finally {
    $JOBS | Where-Object { !$_.HasExited } | ForEach-Object { $_.Kill($true); $_.WaitForExit() }
    Remove-Item -ErrorAction Ignore "${TMP}/clone_*_${env:XAV_PID}.log", "${TMP}/build_*_${env:XAV_PID}.log"
}
