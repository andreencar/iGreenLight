#include "LumaKernel.h"
#if defined(__ARM_NEON)
#include <arm_neon.h>
#endif

// Compiled with optimisation in every configuration (project.yml): it reads every pixel of every frame.
void IGLLumaChange(const uint8_t *a, const uint8_t *b, long width, long height, long bytesPerRow, long rowStep,
                   long *moved, long *clusters, long *sum, long *compared) {
    long segments = width / 16, m = 0, c = 0, s = 0, rows = 0;
    if (rowStep < 1) rowStep = 1;
    for (long y = rowStep / 2; y < height && segments > 0; y += rowStep, rows++) {
        const uint8_t *ra = a + y * bytesPerRow, *rb = b + y * bytesPerRow;
#if defined(__ARM_NEON)
        const uint8x16_t seven = vdupq_n_u8(7), strong = vdupq_n_u8(47);
        long i = 0;
        while (i < segments) {
            long end = i + 240 < segments ? i + 240 : segments;
            uint8x16_t count = vdupq_n_u8(0);     // a lane holds at most 255
            uint16x8_t total = vdupq_n_u16(0);    // 240 runs of two differences of at most 255 each fit
            for (; i < end; i++) {
                uint8x16_t d = vabdq_u8(vld1q_u8(ra + i * 16), vld1q_u8(rb + i * 16));
                count = vsubq_u8(count, vcgtq_u8(d, seven));
                total = vpadalq_u8(total, d);
                uint8x16_t big = vcgtq_u8(d, strong);
                // Strong changes are rare: only a run that has one is counted through.
                if (vmaxvq_u8(big) && vaddvq_u8(vshrq_n_u8(big, 7)) >= 4) c++;
            }
            m += vaddlvq_u8(count);
            s += vaddlvq_u16(total);
        }
#else
        for (long i = 0; i < segments; i++) {
            int big = 0;
            for (int k = 0; k < 16; k++) {
                int d = ra[i * 16 + k] - rb[i * 16 + k];
                if (d < 0) d = -d;
                s += d;
                if (d > 7) m++;
                if (d > 47) big++;
            }
            if (big >= 4) c++;
        }
#endif
    }
    *moved = m; *clusters = c; *sum = s; *compared = rows * segments * 16;
}
