"""Read a stable published 2D BVFB frame and encode an RGB PNG."""
import struct
import time
import zlib


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


class CropError(ValueError):
    """Safe CLI diagnostic for a rectangle outside the published frame."""


def _headers(source, timeout):
    """Yield validated headers at the pixel offset. Recheck the sequence after using each one."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        source.seek(24)
        sequence_bytes = source.read(8)
        if len(sequence_bytes) != 8:
            raise ValueError("Incomplete framebuffer header.")
        sequence = struct.unpack("<Q", sequence_bytes)[0]
        if sequence & 1:
            time.sleep(0.01)
            continue
        source.seek(0)
        header = source.read(64)
        if len(header) != 64:
            raise ValueError("Incomplete framebuffer header.")
        # A resize can start after the first sequence read. Recheck before
        # interpreting geometry, then again after reading the pixels.
        if header[24:32] != sequence_bytes:
            continue
        magic, version, width, height, stride, fourcc = struct.unpack_from("<6I", header)
        if (magic, version, fourcc) != (0x42564642, 1, 0x34325258):
            raise ValueError("Expected a version-1 XRGB8888 2D framebuffer.")
        if not (0 < width <= 16384 and 0 < height <= 16384 and width * 4 <= stride <= 65536 and stride * height <= 256 * 1024 * 1024):
            raise ValueError("Invalid framebuffer geometry.")
        yield width, height, stride, sequence, sequence_bytes


def dimensions(source, timeout=5):
    """Check a full publication without reading its pixels. A stable size doesn't imply freshness."""
    for width, height, stride, _, sequence_bytes in _headers(source, timeout):
        size = source.seek(0, 2)
        source.seek(24)
        if source.read(8) != sequence_bytes:
            continue
        if size < 64 + stride * height:
            raise ValueError("Incomplete framebuffer pixels.")
        return width, height
    raise ValueError("Framebuffer stayed busy; could not check dimensions.")


def capture(source, timeout=5, *, crop=None):
    """Return PNG and metadata for a full frame or (x, y, width, height) from its top left."""
    for width, height, stride, sequence, sequence_bytes in _headers(source, timeout):
        metadata = {"sequence": sequence, "scope": "last-published-2d-frame"}
        if crop is None:
            pixels = source.read(stride * height)
        else:
            x, y, w, h = crop
            if not (0 <= x < x + w <= width and 0 <= y < y + h <= height):
                source.seek(24)
                if source.read(8) != sequence_bytes:
                    continue
                raise CropError(f"Crop is empty or outside the {width}x{height} framebuffer.")
            metadata.update(sourceWidth=width, sourceHeight=height, cropX=x, cropY=y)
            pixels = bytearray()
            # Don't accept a truncated publication just because the crop lies near the top.
            if source.seek(0, 2) >= 64 + stride * height:
                for row in range(y, y + h):
                    source.seek(64 + row * stride + x * 4)
                    pixels.extend(source.read(w * 4))
            width, height, stride = w, h, w * 4
        source.seek(24)
        if source.read(8) != sequence_bytes:
            continue
        if len(pixels) != stride * height:
            raise ValueError("Incomplete framebuffer pixels.")
        rows = bytearray()
        for y in range(height):
            row = pixels[y * stride:y * stride + width * 4]
            rgb = bytearray(width * 3)
            rgb[0::3], rgb[1::3], rgb[2::3] = row[2::4], row[1::4], row[0::4]
            rows += b"\0" + rgb
        png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">2I5B", width, height, 8, 2, 0, 0, 0))
        png += chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")
        return png, {"width": width, "height": height, **metadata}
    raise ValueError("Framebuffer stayed busy; no capture was saved.")
