/* Host-testable D3D11 draw and present checks: which adapters are
 * software, and what every pixel of a draw seeded with `nonce` must be. */
#ifndef BRIDGEVM_D3D11_PROOF_H
#define BRIDGEVM_D3D11_PROOF_H

#include <stddef.h>
#include <stdint.h>

#define BV_VENDOR_VIRTIO 0x1af4

/* Windows can list the Basic Render Driver first and with flags=0, so the
 * software flag alone does not identify it. */
static int bv_adapter_is_software(uint32_t vendor, uint32_t device,
                                  uint32_t flags) {
  return (flags & 2u /* DXGI_ADAPTER_FLAG_SOFTWARE */) != 0 ||
         (vendor == 0x1414 && device == 0x008c);
}

static inline int bv_virtio_hardware(uint32_t vendor, uint32_t device, uint32_t flags) {
  return vendor == BV_VENDOR_VIRTIO && !bv_adapter_is_software(vendor, device, flags);
}

static inline uint32_t bv_frame_seed(uint32_t nonce, unsigned frame) {
  /* Change RGB on both row parities. A repeating byte cancels in v ^ (v >> 8). */
  return nonce ^ (frame * 0x0055aa33u);
}

/* Same integer arithmetic as the pixel shader; R is the low byte, A is 255. */
static uint32_t bv_expected_pixel(uint32_t nonce, uint32_t x, uint32_t y) {
  uint32_t v = (x * 73856093u) ^ (y * 19349663u) ^ nonce;
  /* Alternate rows expose different nonce bits in RGB. */
  v ^= v >> ((y & 1) ? 8 : 13);
  return (v & 0x00ffffffu) | 0xff000000u;
}

static uint32_t bv_bad_rect(const void *data, size_t pitch, uint32_t width,
                            uint32_t height, uint32_t nonce) {
  uint32_t bad = 0;
  for (uint32_t y = 0; y < height; ++y) {
    const uint8_t *row = (const uint8_t *)data + y * pitch;
    for (uint32_t x = 0; x < width; ++x) {
      const uint32_t want = bv_expected_pixel(nonce, x, y);
      const uint8_t *p = row + x * 4;
      const uint32_t got = (uint32_t)p[0] | (uint32_t)p[1] << 8 |
                           (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
      bad += got != want;
    }
  }
  return bad;
}

static inline uint32_t bv_bad_pixels(const void *data, size_t pitch, uint32_t size,
                                     uint32_t nonce) {
  return bv_bad_rect(data, pitch, size, size, nonce);
}

#endif
