# GALOSH integration

Vendored from <https://github.com/luxgrain/GALOSH> (Apache-2.0).  The CPU FP32
RAW core (`galosh_cpu.h`, `galosh_raw_cpu.c`) is vendored from an optimized
upstream tree that carries the x86 AVX2/LUT and ARM NEON optimizations plus
the Apple/macOS portability fixes.  The Vulkan host is an optional backend
derived from the same sources.

The denoiser runs on linear Bayer data in `[0,1]` after MLV raw corrections
and before white balance/debayer.  `getMlvRawFrameFloat()` has already called
`applyLLRawProcObject()`, so dual-ISO deinterleaving, pattern-noise and stripe
corrections are applied before GALOSH; the bridge always receives a corrected
Bayer mosaic.

GALOSH is part of RAW Correction: it only runs while **Enable RAW
Correction** is checked (the receipt's `rawFixesEnabled` flag, mirrored into
`llrawproc->fix_raw`).  With raw processing disabled the GALOSH controls are
grayed out and neither preview, DNG export nor thumbnails denoise.

Normalization matches the reference `galosh-dng` tool: the bridge uses the
native black/white levels of the DNG export (not MLV-App's 0.993 highlight
bias) and clips the normalized mosaic to `[0,1]` before denoising.  This keeps
the blind noise estimate, the GAT transform and the luma/chroma response
aligned with the reference implementation.  On the 3x3 test frames the
normalized input matches the DNG input to float precision and the denoised
output differs from the reference DNG by roughly 1e-4 (DNG quantization).

## Noise model

GALOSH is blind, but MLV-App uses one model per clip instead of one per frame.
The model is the two-scalar relation `Var(x) = alpha*x + sigma_sq`:

- `alpha`: shot-noise gain
- `sigma_sq`: Gaussian read-noise variance

The GAT transform and its inverse LUT are derived from these two values, so
exposing and editing them is enough to tune the model.

Filmstrip thumbnails never run GALOSH: they are generated from the corrected
Bayer frame alone, because a thumbnail pass costs a full-resolution denoise per
clip and Dual ISO thumbnails are produced before the exposure match settles.

The model is never estimated on import, clip open, preview, thumbnail or
export.  It is estimated from exactly one frame:

- when the user presses **Estimate noise** (the frame currently shown in the
  viewer is used), or
- when GALOSH luma > 0 and no valid model exists yet, including a recipe paste
  with luma > 0 and no model payload.

`alpha` and `sigma_sq` are shown as values that can be edited by double-clicking
them.  Editing re-renders but keeps the model valid.

A valid model is **not** invalidated by raw black/white levels, raw fixes,
dual-ISO settings or the 1x3 anamorphic factor.  It survives clip reloads and
export, and is only replaced by a new estimate or when another clip is loaded.
`alpha`/`sigma_sq` are stored per clip in the session and copied by recipes with
the **GALOSH** checkbox in the RAW Correction group.

For Dual ISO clips the estimate decodes the frame before reading the DNG
black/white levels, so it always sees the same normalized data as the render
path (the first decode resolves the automatic exposure match).

Estimation runs on the CPU even when the Vulkan backend is selected, so both
backends consume exactly the same model.  The Vulkan host skips its own
alpha/sigma fit when the bridge supplies one.

## DNG export

Raw DNG export (current frame and clip) also runs GALOSH.  `dng_get_frame()`
denoises the unpacked 16-bit Bayer buffer right after `applyLLRawProcObject()`,
before the frame is compressed or packed, using the same clip model as the
preview.  Non-DNG (rendered) exports go through the normal frame cache and were
already covered.

Because the CPU pipeline holds a full float frame plus scratch buffers and the
bridge serializes denoises, the CinemaDNG exporter adds GALOSH's memory to its
per-frame budget and keeps a single frame in flight with the CPU backend (four
with Vulkan).  One frame is enough: the CPU pipeline already parallelizes across
all cores, and the exporter temporarily allows two active OpenMP levels so that
inner denoise regions are not serialized.

## Full-resolution chroma

The RAW path now uses full-resolution chroma only.  Phase 3 runs the stride-1
4-plane WHT (`L, C1, C2, C3` at W x H), demodulates the CFA sign flips, and the
chroma ladder operates on the full-res lattice:

- A1 = full-res LOESS R=11
- A2 = half-res LOESS R=11 -> K16
- A3 = half-res LOESS R=22 -> K16
- `c < 1`: raw <-> A1; `1 < c < 2`: A1 <-> A2; `2 < c < 3`: A2 <-> A3;
  `c >= 3`: saturate at A3.
- Reconstruction uses the exact 4-block overlap-add inverse; there is no K16
  final upsample and no `L_pixel` tent.

The UI maps:

- Luma `0..800` -> `luma = value/100`; 0 disables GALOSH, 100 = reference l=1.
- Chroma `0..300` -> `chroma = value/100`; 100 = c=1, 300 = c=3.
- Chroma preserve `0..100` -> `bw = 1.0 - 0.99*(value/100)`; 1.0 gives maximum
  detail (`chroma-bw=0.01`), 0.0 gives minimum (`chroma-bw=1.0`).

The GPU backend is a global setting (**Edit > GALOSH GPU Acceleration**), not a
per-clip one: it is on by default in builds with a usable Vulkan device and
grayed out otherwise.

The CPU and Vulkan implementations use the same ladder and parameters.  The
bridge always selects the full-resolution ladder in both backends; upstream's
half-res chroma mode stays available to the reference CLI but is not used by
the app.

## 1x3 anamorphic clips

For 1x3 MLV footage one raw pixel is three display pixels wide.  Running GALOSH
on the raw grid would make its square WHT blocks and chroma windows three times
wider after the display stretch, producing heavy horizontal smearing and
coloured stepping on high-contrast edges.

The bridge therefore denoises 1x3 footage on a horizontally upsampled Bayer
grid:

- the mosaic is upsampled by 3 along x with a CFA-aware 1D interpolation;
- only odd factors are accepted, because `parity(3*x) == parity(x)` preserves
  the 2x2 CFA pattern and its phase;
- the existing CPU/Vulkan backend runs unchanged on the larger grid;
- the result is sampled back at the original pixel positions.

The noise model is estimated **after** the 3x horizontal Bayer upsample, so it
matches the grid the denoiser actually processes.  Changing the 1x3 factor
re-renders but keeps the current model; it is only replaced by **Estimate
noise** or by loading another clip.

Some Magic Lantern builds occasionally do not write the crop/skipping metadata needed to
auto-detect 1x3.  In the Qt UI the factor is therefore driven by the manual
`0.33x` height-stretch selection (which makes the viewer stretch horizontally
by 3x); `getMlvAspectRatio()` remains a fallback for files that do carry the
metadata.  The 3x path is slower and is not used for filmstrip thumbnails.

The Vulkan host splits the long luma pass into at least eight queue
submissions.  The adaptive probe can underestimate the per-row rate on slow
integrated GPUs, and a single oversized submission trips the GPU watchdog; the
minimum band count keeps every submission bounded without a resolution-based
backend switch.  CPU is used only when the Vulkan backend is not compiled in or
no usable Vulkan device is available; a GPU call that reports an error leaves
the frame untouched rather than silently switching backends.

## Performance gates

Upstream keeps every optimization behind an opt-in environment switch.  The app
enables the platform's best set from `galosh_bridge.c`
(`setenv(..., overwrite=0)`), so an explicit `GALOSH_*` value still wins for
A/B testing.

| Platform | Default gates |
|---|---|
| x86 CPU (GCC: Linux, Windows/MinGW) | `GALOSH_P0_FAST=1`, `GALOSH_FULL_K16_FAST=1`, `GALOSH_FULL_LOESS_SIMD=1`, `GALOSH_FULL_LOESS_VLUT=1` |
| x86 CPU (clang, macOS Intel) | same; the AVX2 kernel is compiled in with `-mavx2` |
| ARM64 CPU | `GALOSH_ARM_LOESS_NEON=1` (poly `exp` default) |
| Vulkan | `GALOSH_VK_LUMA_SG=1`, `GALOSH_VK_LUMA_CLASSIC_FAST=1`, `GALOSH_VK_A1_FAST=1`, `GALOSH_VK_P0A_FAST=1`, `GALOSH_VK_FUSE=0` |

- AVX2 is compiled with per-function `target("avx2,fma")` attributes on GCC
  and runtime-gated by `__builtin_cpu_supports("avx2")`, so no `-mavx2` is
  needed and pre-Haswell CPUs fall back to the scalar kernel.  Clang needs
  `-mavx2` because of the 256-bit vector ABI, which the macOS x86_64 build
  passes.
- Vulkan luma priority is native wave64 (`GALOSH_VK_LUMA_SG=1`, requires
  `subgroupSize == 64`) > `GALOSH_VK_LUMA_CLASSIC_FAST=1` > subgroup-32
  cooperative > canonical.  The host falls back automatically.
- Fusion (`GALOSH_VK_FUSE`) is byte-identical to the unfused ladder but
  measured slower on unified-memory iGPUs, so the app defaults it off; set
  `GALOSH_VK_FUSE=1` to enable it, `GALOSH_VK_FUSE_WIDEN=0` to force the
  widening pass.
- `GALOSH_VK_P0A_FAST` is inert here: the app supplies the noise model, so
  the host never runs its own block statistics.

Measured on this integration: CPU full-res 1736x1158 at alpha=4.2e-5 goes from
3.72 s (gates off / previous build) to 0.94 s with all gates, and the output
matches the previous integration at 126 dB.  Vulkan denoise at 2880x2160
(luma=chroma=1) goes from 2.66 s to 0.70 s, with pass12 dropping from 1815 ms
to 161 ms; GPU vs CPU output is 56 dB (86 % pixels identical, 13 % +/-1 LSB).

## Local changes to upstream sources

Vendored files come from the optimized upstream tree.  The
integration patches that remain:

- `galosh_raw_cpu.c`: `main()` is wrapped in `#ifndef GALOSH_RAW_NOMAIN`.
- `galosh_raw_cpu.c`: `galosh_raw_denoise()` and `galosh_raw_denoise_smallinput()`
  accept a CFA phase so RGGB, GRBG, GBRG and BGGR MLV files are handled
  without resampling.
- `galosh_raw_cpu.c`: the CLI default remains the canonical half-res chroma
  mode; the bridge sets `g_galosh_chroma_res = GALOSH_CHROMA_FULL` because the
  app's contract is the full-resolution ladder.
- `galosh_cpu.h`: `_Float16` storage is behind `GALOSH_NO_F16_STORAGE`
  (MinGW/strict C99 lack it); allocator stubs use `posix_memalign` /
  `_aligned_malloc`.
- `galosh_cpu.h`: MinGW under strict C99 gets the CRT `_j1` instead of the
  POSIX `j1` prototype.
- `galosh_cpu.h`: per-call stderr diagnostics are gated behind `GALOSH_DIAG`
  so the app's console stays clean.
- `galosh_cpu.h`: `gat_build_inverse_table()` returns early when the clip
  model `(alpha, sigma_sq)` is unchanged.  The model is constant per clip, so
  the table is built once instead of on every frame; upstream's `P0_FAST`
  gate provides the fast build itself.
- `galosh_cpu.h`: the AVX2 full-res LOESS block compiles on any x86 GCC via
  scoped function target attributes plus the runtime AVX2 check; glibc's
  libmvec vector `expf` is used when available and the scalar fallback
  otherwise (so Windows/MinGW and macOS get the vectorized tap loop too).
- `galosh_bridge.c`: platform gate defaults (above), the forced full-res
  chroma mode, and the env-override policy.
- `galosh_bridge.c` / `video_mlv.c`: the single-frame per-clip noise-model
  estimator used by the UI button and by the first enable.  Render, thumbnail
  and export paths never estimate.  For Dual ISO the estimator decodes the
  frame before reading the DNG levels, so it sees the same normalization as
  the render path.
- `galosh_bridge.c`: expose `chroma_bw` from the UI's inverse "Chroma
  preserve" slider; estimation always runs on the CPU for both backends.
- `galosh_vk_host.c` (Vulkan branch): library entry points, shader-directory
  plumbing, MoltenVK ICD probing, portability enumeration/subset support,
  graceful failure instead of `exit(1)`, the at-least-8-submission pass12
  floor, and the bridge-supplied noise model (the host skips its own
  alpha/sigma fit and dark-Laplacian pass but keeps the per-frame dark
  threshold).
- `galosh_vk_host.c` (Vulkan branch): luma SG64 / classic-fast, A1-fast and
  fuse gates ported from upstream with the same kernel-selection priority.
- `vulkan/shaders/`: shader set extended with the gate kernels
  (`o32_pass12_sg64`, `o32_pass12_fast`, the R11 fast tiles, and the fused
  inverse / box2 / f16den kernels).

## Vulkan backend

The Vulkan host is in `galosh_vk_host.c`, with shader sources and precompiled
SPIR-V in `vulkan/shaders/`.  The backend is off by default.  Enable it with:

```sh
qmake CONFIG+=galosh_vulkan path/to/MLVApp.pro
```

Requirements: Vulkan headers and a loader (`-lvulkan` on Linux, `vulkan-1` on
Windows, MoltenVK on macOS).  Vulkan headers are not vendored; use the system
headers or the LunarG SDK (`VULKAN_SDK`).  On macOS, Homebrew provides:

```sh
brew install molten-vk vulkan-headers vulkan-loader
export VK_ICD_FILENAMES=/opt/homebrew/etc/vulkan/icd.d/MoltenVK_icd.json
```

The build copies the `.spv` files to `<build>/galosh_shaders`; on macOS they
are copied into `MLV App.app/Contents/MacOS/galosh_shaders`.  The host uses the
subgroup-32 `pass12_sg` kernel when the device advertises
`VK_EXT_subgroup_size_control`; otherwise it uses the classic pass12 kernel.
Set `GALOSH_VK_FORCE_CLASSIC=1` to force the classic path for troubleshooting.
Timestamp profiling runs only with `GALOSH_VERBOSE=1`.

Regenerate SPIR-V with:

```sh
cd src/processing/galosh/vulkan
for k in shaders/*.comp; do
  glslc -O --target-env=vulkan1.2 "$k" -o "${k%.comp}.spv"
done
```
