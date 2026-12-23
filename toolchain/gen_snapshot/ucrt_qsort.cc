// qsort with the element order of the Universal CRT, linked into the macOS gen_snapshot.
//
// qsort may leave equal elements in any order, and gen_snapshot sorts classes and functions
// with keys that are often equal. macOS and Windows then lay out the same app differently.
// This follows the UCRT step by step (cutoff 8, median of three, larger part later), so both
// produce the same bytes. tests/gen_snapshot.test.sh compares it with the UCRT itself.

#include <stddef.h>
#include <stdlib.h>

namespace {

typedef int (*Compare)(const void*, const void*);

void Swap(char* a, char* b, size_t width) {
  if (a == b) return;
  while (width-- > 0) {
    char byte = *a;
    *a++ = *b;
    *b++ = byte;
  }
}

// Selection sort from the end, for short ranges. <hi> is the last element.
void ShortSort(char* lo, char* hi, size_t width, Compare compare) {
  for (; hi > lo; hi -= width) {
    char* max = lo;
    for (char* p = lo + width; p <= hi; p += width) {
      if (compare(p, max) > 0) max = p;
    }
    Swap(max, hi, width);
  }
}

}  // namespace

#if !defined(UCRT_QSORT_NAME)
#define UCRT_QSORT_NAME qsort
#endif

extern "C" void UCRT_QSORT_NAME(void* base, size_t count, size_t width, Compare compare) {
  const size_t kCutoff = 8;
  char* lo_stack[8 * sizeof(void*)];
  char* hi_stack[8 * sizeof(void*)];
  int depth = 0;
  if (count < 2 || width == 0) return;

  char* lo = static_cast<char*>(base);
  char* hi = lo + width * (count - 1);
  for (;;) {
    size_t size = (hi - lo) / width + 1;
    if (size <= kCutoff) {
      ShortSort(lo, hi, width, compare);
    } else {
      char* mid = lo + (size / 2) * width;
      if (compare(lo, mid) > 0) Swap(lo, mid, width);
      if (compare(lo, hi) > 0) Swap(lo, hi, width);
      if (compare(mid, hi) > 0) Swap(mid, hi, width);

      char* left = lo;
      char* right = hi;
      for (;;) {
        if (mid > left) {
          do {
            left += width;
          } while (left < mid && compare(left, mid) <= 0);
        }
        if (mid <= left) {
          do {
            left += width;
          } while (left <= hi && compare(left, mid) <= 0);
        }
        do {
          right -= width;
        } while (right > mid && compare(right, mid) > 0);
        if (right < left) break;
        Swap(left, right, width);
        if (mid == right) mid = left;
      }

      // Skip elements equal to the pivot.
      right += width;
      if (mid < right) {
        do {
          right -= width;
        } while (right > mid && compare(right, mid) == 0);
      }
      if (mid >= right) {
        do {
          right -= width;
        } while (right > lo && compare(right, mid) == 0);
      }

      // Continue with the smaller part, which bounds the stack.
      if (right - lo >= hi - left) {
        if (lo < right) {
          lo_stack[depth] = lo;
          hi_stack[depth++] = right;
        }
        if (left < hi) {
          lo = left;
          continue;
        }
      } else {
        if (left < hi) {
          lo_stack[depth] = left;
          hi_stack[depth++] = hi;
        }
        if (lo < right) {
          hi = right;
          continue;
        }
      }
    }
    if (depth == 0) return;
    lo = lo_stack[--depth];
    hi = hi_stack[depth];
  }
}
