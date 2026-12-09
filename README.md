## Desc
- Brutally hardcore; obsessive; excessively-optimized
- A complete framework
- Lowest (V)RAM
- Auto & Biased
- **NO** crates/(std)libs
- **NO** system-side deps
- **NO** `VapourSynth`/`FFmpeg`/CLI call
- **NO** source plugin

## Feats
- Zones
- Trim/splice
- Scene-detect
- Stop/Resume
- Chunk encode
- Custom muxer
- Parse input data
- CPU/GPU decode
- `AV*` - `H26*` codec
- Multi-AR-safe autocrop
- Perfect/true area scale in linear light
- **Pipe**: `cmd - | xav i.mkv`: **Slower** than native
- Target quality: [CVVDP](https://achapiro.github.io/Man24/man24.pdf) & [Butteraugli](https://github.com/google/butteraugli) & [SSIMU2](https://github.com/cloudinary/ssimulacra2)
- Opus w/ auto rate calc & downmix & loud-norm ([AC-4 std](https://www.etsi.org/deliver/etsi_ts/103100_103199/10319001/01.03.01_60/ts_10319001v010301p.pdf))

## How
```
# Linux; much better
./build.sh
```

## Windows [more info](https://github.com/emrakyz/xav/issues/32#issuecomment-7566157829)
```
.\build.ps1
```
