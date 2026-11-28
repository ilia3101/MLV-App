/* galosh_loess_r11_fast_body.glsl — opt-in fast R=11 chroma LOESS body
 * (GALOSH_VK_A1_FAST=1).  Same algorithm as
 * o32_loess_chroma_3p_tiled_r11[.comp|_f16den.comp], with a parameterized
 * tile LDS layout so occupancy / LDS traffic can be tuned per GPU.
 *
 * Parameters supplied by the including .comp wrapper:
 *   LOESS_TD      tile dimension == local size (20 / 24 / 28 / 32)
 *   LOESS_F16DEN  1 = f16 contract inputs + den outputs (10 binds, 5 push)
 *                 0 = f32 pyramid inputs (7 binds, 4 push)
 *   LOESS_LDS     0 = four f32 arrays (= baseline layout, larger TD only)
 *                 1 = one packed f16vec4 per pixel (8 B/tap LDS load)
 *                 2 = four f16 arrays (16 B/tap LDS load, no vector unpack)
 *                 3 = f32 Y array + three f16 chroma arrays (10 B/pixel)
 * Arithmetic remains FP32; for f16den inputs the LDS conversion is lossless.
 */
#ifndef LOESS_UNROLL
#define LOESS_UNROLL 0
#endif
#define GALOSH_O_LOESS_R 11
#define GALOSH_O_LOESS_TILE_W   (LOESS_TD + 2 * GALOSH_O_LOESS_R)
#define GALOSH_O_LOESS_TILE_PIX (GALOSH_O_LOESS_TILE_W * GALOSH_O_LOESS_TILE_W)

layout(local_size_x = LOESS_TD, local_size_y = LOESS_TD) in;

#if LOESS_F16DEN
layout(std430, binding = 0) readonly  buffer Buf0 { float16_t y_guide[]; };
layout(std430, binding = 1) readonly  buffer Buf1 { float16_t c1_in[];   };
layout(std430, binding = 2) readonly  buffer Buf2 { float16_t c2_in[];   };
layout(std430, binding = 3) readonly  buffer Buf3 { float16_t c3_in[];   };
layout(std430, binding = 4) writeonly buffer Buf4 { float c1_out[];  };
layout(std430, binding = 5) writeonly buffer Buf5 { float c2_out[];  };
layout(std430, binding = 6) writeonly buffer Buf6 { float c3_out[];  };
layout(std430, binding = 7) writeonly buffer Buf7 { float16_t den1[]; };
layout(std430, binding = 8) writeonly buffer Buf8 { float16_t den2[]; };
layout(std430, binding = 9) writeonly buffer Buf9 { float16_t den3[]; };
layout(push_constant) uniform PC {
  int width; int height; float strength_c; float bw; int emit_den;
} pc;
#else
layout(std430, binding = 0) readonly  buffer Buf0 { float y_guide[]; };
layout(std430, binding = 1) readonly  buffer Buf1 { float c1_in[];   };
layout(std430, binding = 2) readonly  buffer Buf2 { float c2_in[];   };
layout(std430, binding = 3) readonly  buffer Buf3 { float c3_in[];   };
layout(std430, binding = 4) writeonly buffer Buf4 { float c1_out[];  };
layout(std430, binding = 5) writeonly buffer Buf5 { float c2_out[];  };
layout(std430, binding = 6) writeonly buffer Buf6 { float c3_out[];  };
layout(push_constant) uniform PC {
  int width; int height; float strength_c; float bw;
} pc;
#endif

#if LOESS_LDS == 1
shared f16vec4 t_tile[GALOSH_O_LOESS_TILE_PIX];
#elif LOESS_LDS == 3
shared float t_Y [GALOSH_O_LOESS_TILE_PIX];
shared float16_t t_C1[GALOSH_O_LOESS_TILE_PIX];
shared float16_t t_C2[GALOSH_O_LOESS_TILE_PIX];
shared float16_t t_C3[GALOSH_O_LOESS_TILE_PIX];
#else
shared float t_Y [GALOSH_O_LOESS_TILE_PIX];
shared float t_C1[GALOSH_O_LOESS_TILE_PIX];
shared float t_C2[GALOSH_O_LOESS_TILE_PIX];
shared float t_C3[GALOSH_O_LOESS_TILE_PIX];
#endif

void main()
{
  const int tile_x = int(gl_WorkGroupID.x) * LOESS_TD;
  const int tile_y = int(gl_WorkGroupID.y) * LOESS_TD;
  const int lx = int(gl_LocalInvocationID.x);
  const int ly = int(gl_LocalInvocationID.y);
  const int lid = ly * LOESS_TD + lx;
  const int wg_size = LOESS_TD * LOESS_TD;

  /* Cooperative tile load with R-halo + reflective boundary (same as base). */
  for(int i = lid; i < GALOSH_O_LOESS_TILE_PIX; i += wg_size)
  {
    const int tx = i % GALOSH_O_LOESS_TILE_W;
    const int ty = i / GALOSH_O_LOESS_TILE_W;
    int gx = tile_x - GALOSH_O_LOESS_R + tx;
    int gy = tile_y - GALOSH_O_LOESS_R + ty;
    if(gx < 0)           gx = -gx;
    if(gx >= pc.width)   gx = 2 * pc.width - gx - 2;
    if(gx < 0)           gx = 0;
    if(gx >= pc.width)   gx = pc.width - 1;
    if(gy < 0)           gy = -gy;
    if(gy >= pc.height)  gy = 2 * pc.height - gy - 2;
    if(gy < 0)           gy = 0;
    if(gy >= pc.height)  gy = pc.height - 1;
    const uint gp = uint(gy) * uint(pc.width) + uint(gx);
#if LOESS_LDS == 1
#if LOESS_F16DEN
    t_tile[i] = f16vec4(y_guide[gp], c1_in[gp], c2_in[gp], c3_in[gp]);
#else
    t_tile[i] = f16vec4(float16_t(y_guide[gp]), float16_t(c1_in[gp]),
                        float16_t(c2_in[gp]), float16_t(c3_in[gp]));
#endif
#elif LOESS_LDS == 2 || LOESS_LDS == 3
#if LOESS_F16DEN
    t_Y[i] = float(y_guide[gp]); t_C1[i] = float16_t(c1_in[gp]);
    t_C2[i] = float16_t(c2_in[gp]);  t_C3[i] = float16_t(c3_in[gp]);
#else
#if LOESS_LDS == 3
    t_Y[i] = y_guide[gp];
#else
    t_Y[i] = float16_t(y_guide[gp]);
#endif
    t_C1[i] = float16_t(c1_in[gp]);
    t_C2[i] = float16_t(c2_in[gp]);  t_C3[i] = float16_t(c3_in[gp]);
#endif
#else
#if LOESS_F16DEN
    t_Y[i] = float(y_guide[gp]); t_C1[i] = float(c1_in[gp]);
    t_C2[i] = float(c2_in[gp]);  t_C3[i] = float(c3_in[gp]);
#else
    t_Y[i] = y_guide[gp]; t_C1[i] = c1_in[gp];
    t_C2[i] = c2_in[gp];  t_C3[i] = c3_in[gp];
#endif
#endif
  }
  memoryBarrierShared(); barrier();

  const int ox = tile_x + lx;
  const int oy = tile_y + ly;
  if(ox >= pc.width || oy >= pc.height) return;

  const int cx_lds = GALOSH_O_LOESS_R + lx;
  const int cy_lds = GALOSH_O_LOESS_R + ly;
#if LOESS_LDS == 1
  const f16vec4 center = t_tile[cy_lds * GALOSH_O_LOESS_TILE_W + cx_lds];
  const float Y_c = float(center.x);
#else
  const float Y_c = t_Y[cy_lds * GALOSH_O_LOESS_TILE_W + cx_lds];
#endif
  const float inv_2sigma_sq = 1.0f / (2.0f * pc.bw * pc.bw);

  float sumW = 0.0f, sumY = 0.0f, sumYY = 0.0f;
  float sumC1 = 0.0f, sumC2 = 0.0f, sumC3 = 0.0f;
  float sumYC1 = 0.0f, sumYC2 = 0.0f, sumYC3 = 0.0f;
  float cmin1= 1e30f, cmin2= 1e30f, cmin3= 1e30f;
  float cmax1=-1e30f, cmax2=-1e30f, cmax3=-1e30f;

  for(int dy = -GALOSH_O_LOESS_R; dy <= GALOSH_O_LOESS_R; dy++)
  {
    int p = (cy_lds + dy) * GALOSH_O_LOESS_TILE_W + cx_lds - GALOSH_O_LOESS_R;
#if LOESS_UNROLL
#pragma unroll 4
#endif
    for(int dx = -GALOSH_O_LOESS_R; dx <= GALOSH_O_LOESS_R; dx++, p++)
    {
#if LOESS_LDS == 1
      const f16vec4 v = t_tile[p];
      const float Yi  = float(v.x);
      const float C1i = float(v.y);
      const float C2i = float(v.z);
      const float C3i = float(v.w);
#else
      const float Yi  = t_Y [p];
      const float C1i = float(t_C1[p]);
      const float C2i = float(t_C2[p]);
      const float C3i = float(t_C3[p]);
#endif
      cmin1=min(cmin1,C1i); cmax1=max(cmax1,C1i);
      cmin2=min(cmin2,C2i); cmax2=max(cmax2,C2i);
      cmin3=min(cmin3,C3i); cmax3=max(cmax3,C3i);
      const float dY  = Yi - Y_c;
      const float w = exp(-dY * dY * inv_2sigma_sq);
      sumW   += w;
      sumY   += w * Yi;
      sumYY  += w * Yi * Yi;
      sumC1  += w * C1i;
      sumC2  += w * C2i;
      sumC3  += w * C3i;
      sumYC1 += w * Yi * C1i;
      sumYC2 += w * Yi * C2i;
      sumYC3 += w * Yi * C3i;
    }
  }

  const float invW = 1.0f / max(sumW, 1e-10f);
  const float mean_Y   = sumY  * invW;
  const float mean_YY  = sumYY * invW;
  const float mean_C1  = sumC1 * invW;
  const float mean_C2  = sumC2 * invW;
  const float mean_C3  = sumC3 * invW;
  const float mean_YC1 = sumYC1 * invW;
  const float mean_YC2 = sumYC2 * invW;
  const float mean_YC3 = sumYC3 * invW;

  const float var_Y = max(mean_YY - mean_Y * mean_Y, 0.0f);
  const float eps   = pc.strength_c * pc.strength_c;
  const float denom = max(var_Y + eps, 1e-6f);
  const float inv_denom = 1.0f / denom;

  const float a_c1 = (mean_YC1 - mean_Y * mean_C1) * inv_denom;
  const float a_c2 = (mean_YC2 - mean_Y * mean_C2) * inv_denom;
  const float a_c3 = (mean_YC3 - mean_Y * mean_C3) * inv_denom;
  const float b_c1 = mean_C1 - a_c1 * mean_Y;
  const float b_c2 = mean_C2 - a_c2 * mean_Y;
  const float b_c3 = mean_C3 - a_c3 * mean_Y;

  float oc1 = a_c1 * Y_c + b_c1;
  float oc2 = a_c2 * Y_c + b_c2;
  float oc3 = a_c3 * Y_c + b_c3;
  if(cmax1>=cmin1) oc1 = clamp(oc1, cmin1, cmax1);
  if(cmax2>=cmin2) oc2 = clamp(oc2, cmin2, cmax2);
  if(cmax3>=cmin3) oc3 = clamp(oc3, cmin3, cmax3);
  const uint op = uint(oy) * uint(pc.width) + uint(ox);
  c1_out[op] = oc1;
  c2_out[op] = oc2;
  c3_out[op] = oc3;

#if LOESS_F16DEN
  if(pc.emit_den != 0)
  {
    den1[op] = float16_t(galosh_f16_rne(((oy & 1) != 0) ? -oc1 : oc1));
    den2[op] = float16_t(galosh_f16_rne(((ox & 1) != 0) ? -oc2 : oc2));
    den3[op] = float16_t(galosh_f16_rne((((ox + oy) & 1) != 0) ? -oc3 : oc3));
  }
#endif
}
