#include <stdint.h>

/// How much one luma plane differs from another of the same size, in one pass (see `LumaChange` in Swift).
/// `moved`: pixels that differ by 8 codes or more. `clusters`: runs of 16 pixels in which 4 or more differ by
/// 48 codes or more. `sum`: all the differences added up. `compared`: the pixels looked at (every `rowStep`th
/// row, whole runs of 16 only).
void IGLLumaChange(const uint8_t *a, const uint8_t *b, long width, long height, long bytesPerRow, long rowStep,
                   long *moved, long *clusters, long *sum, long *compared);
