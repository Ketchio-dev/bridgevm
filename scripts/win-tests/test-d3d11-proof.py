#!/usr/bin/env python3
"""Host checks for bridgevm-d3d11-proof.h: python3 scripts/win-tests/test-d3d11-proof.py"""
from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
SOURCE = r"""
#undef NDEBUG
#include <assert.h>
#include <string.h>
#include "bridgevm-d3d11-proof.h"
enum { N = 64, PITCH = 320 };
static uint8_t image[N * PITCH];
static void fill(uint32_t nonce) {
  memset(image, 0xcc, sizeof(image));
  for (uint32_t y = 0; y < N; ++y)
    for (uint32_t x = 0; x < N; ++x) {
      uint32_t p = bv_expected_pixel(nonce, x, y);
      for (int c = 0; c < 4; ++c) image[y * PITCH + x * 4 + c] = p >> (8 * c);
    }
}
int main(void) {
  /* The adapters a 3D guest listed on 2026-11-28, in that order. */
  assert(bv_adapter_is_software(0x1414, 0x008c, 0));
  assert(!bv_adapter_is_software(0x1af4, 0x1050, 0));
  assert(bv_adapter_is_software(0x1414, 0x008c, 2));
  assert(bv_virtio_hardware(0x1af4, 0x1050, 0));
  assert(!bv_virtio_hardware(0x1af4, 0x1050, 2));
  assert(!bv_virtio_hardware(0x1414, 0x008c, 0));
  assert(!bv_virtio_hardware(0x106b, 0x1234, 0));
  /* Calculated by hand from the formula, not by this header. */
  assert(bv_expected_pixel(0, 0, 0) == 0xff000000u);
  assert(bv_expected_pixel(0x01020304, 0, 0) == 0xff020b14u);
  fill(0x12345678);
  assert(bv_bad_pixels(image, PITCH, N, 0x12345678) == 0);
  for (int bit = 0; bit < 32; ++bit) /* a result from another run */
    assert(bv_bad_pixels(image, PITCH, N, 0x12345678 ^ (1u << bit)) == N * N);
  /* Both flips cancel in the low 24 bits when every pixel uses v ^= v >> 13. */
  assert(bv_bad_pixels(image, PITCH, N, 0x12345678 ^ 0x01000800u) > 0);
  image[63 * PITCH + 63 * 4] ^= 1;
  assert(bv_bad_pixels(image, PITCH, N, 0x12345678) == 1);
  memset(image, 0, sizeof(image)); /* clear only */
  assert(bv_bad_pixels(image, PITCH, N, 0x12345678) == N * N);
  /* Present checks a rectangular backbuffer, including the last pixel but not row padding. */
  enum { W = 320, H = 240, ROW = W * 4 + 64 };
  static uint8_t backbuffer[H * ROW];
  memset(backbuffer, 0xcc, sizeof(backbuffer));
  for (unsigned frame = 0; frame < 3; ++frame) {
    uint32_t seed = bv_frame_seed(0xaabbccddu, frame);
    for (unsigned y = 0; y < H; ++y)
      for (unsigned x = 0; x < W; ++x) {
        uint32_t pixel = bv_expected_pixel(seed, x, y);
        for (int c = 0; c < 4; ++c) backbuffer[y * ROW + x * 4 + c] = pixel >> (8 * c);
      }
    assert(!bv_bad_rect(backbuffer, ROW, W, H, seed));
    for (unsigned prior = 0; prior < frame; ++prior) {
      uint32_t stale = bv_frame_seed(0xaabbccddu, prior);
      assert(bv_bad_rect(backbuffer, ROW, W, H, stale) == W * H);
    }
    backbuffer[(H - 1) * ROW + W * 4 - 1] ^= 1;
    assert(bv_bad_rect(backbuffer, ROW, W, H, seed) == 1);
  }
  return 0;
}
"""

with tempfile.TemporaryDirectory() as tmp:
    source, binary = Path(tmp, "t.c"), Path(tmp, "t")
    source.write_text(SOURCE)
    subprocess.run(["cc", "-Wall", "-Werror", "-I", HERE, "-o", binary, source], check=True)
    subprocess.run([binary], check=True)
print("ok")
