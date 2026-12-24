"""Read a stable published 2D BVFB frame and encode an RGB PNG."""
import hashlib
import re
import struct
import time
import zlib


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


class CropError(ValueError):
    """Safe CLI diagnostic for an unavailable screenshot or region."""


class NoChange(CropError):
    """The wait expired after observing only matching stable RGB samples."""


def _pause(deadline):
    remaining = deadline - time.monotonic()
    if remaining > 0:
        time.sleep(min(0.01, remaining))


def _headers(source, deadline, check=None):
    """Yield validated headers at the pixel offset. Recheck the sequence after using each one."""
    next_check = time.monotonic() + 0.5 if check is not None else None
    while (now := time.monotonic()) < deadline:
        if check is not None and now >= next_check:
            check()
            now = time.monotonic()
            if now >= deadline:
                break
            next_check = now + 0.5
        source.seek(24)
        sequence_bytes = source.read(8)
        if len(sequence_bytes) != 8:
            raise ValueError("Incomplete framebuffer header.")
        sequence = struct.unpack("<Q", sequence_bytes)[0]
        if sequence & 1:
            _pause(deadline)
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


def _complete(source, length, sequence_bytes):
    size = source.seek(0, 2)
    source.seek(24)
    if source.read(8) != sequence_bytes:
        return False
    if size < 64 + length:
        raise ValueError("Incomplete framebuffer pixels.")
    return True


def dimensions(source, timeout=5, *, require_published=False):
    """Check a full publication without reading its pixels. A stable size doesn't imply freshness."""
    for width, height, stride, sequence, sequence_bytes in _headers(source, time.monotonic() + timeout):
        if _complete(source, stride * height, sequence_bytes):
            if require_published and not sequence:
                raise ValueError("No frame published yet.")
            return width, height
    raise ValueError("Framebuffer stayed busy; could not check dimensions.")


def _check_deadline(deadline):
    if deadline is not None and time.monotonic() >= deadline:
        raise CropError("Timed out reading the frame. Take a new screenshot.")


def _rgb_rows(pixels, width, height, stride, digest, deadline):
    rows = bytearray()
    for y in range(height):
        _check_deadline(deadline)
        row = pixels[y * stride:y * stride + width * 4]
        rgb = bytearray(width * 3)
        rgb[0::3], rgb[1::3], rgb[2::3] = row[2::4], row[1::4], row[0::4]
        if digest is not None:
            digest.update(rgb)
        rows.append(0)  # PNG filter byte, not part of the visible RGB digest.
        rows.extend(rgb)
    return rows


def capture(source, timeout=5, *, crop=None, include_digest=False, after_digest=None, expected_size=None,
            check=None, digest_prefix=b""):
    """Return a stable PNG and metadata, optionally waiting for a different visible RGB digest.

    SHA-256 covers digest_prefix then packed RGB rows of the region, top to bottom.
    expected_size is the full source size. During waits check() may raise to abort;
    the caller still owns initial and final source identity checks.
    """
    waiting = after_digest is not None
    if waiting and (not isinstance(after_digest, str) or not re.fullmatch(r"[0-9a-f]{64}", after_digest)):
        raise CropError("Invalid RGB digest. Take a new screenshot.")
    deadline = time.monotonic() + timeout
    read_deadline = deadline if waiting else None
    previous = None  # Only a stable, matching sample can suppress another pixel read.
    for width, height, stride, sequence, sequence_bytes in _headers(source, deadline, check):
        resized = expected_size is not None and (width, height) != expected_size
        if resized or sequence == previous:
            if not _complete(source, stride * height, sequence_bytes):
                continue
            if resized:
                raise CropError("Framebuffer size changed. Take a new screenshot.")
            _pause(deadline)
            continue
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
                    _check_deadline(read_deadline)
                    source.seek(64 + row * stride + x * 4)
                    pixels.extend(source.read(w * 4))
            width, height, stride = w, h, w * 4
        source.seek(24)
        if source.read(8) != sequence_bytes:
            del pixels
            continue
        if len(pixels) != stride * height:
            raise ValueError("Incomplete framebuffer pixels.")
        digest = hashlib.sha256(digest_prefix) if include_digest or waiting else None
        rows = _rgb_rows(pixels, width, height, stride, digest, read_deadline)
        del pixels
        if digest is not None:
            value = digest.hexdigest()
            if value == after_digest:
                previous = sequence
                del rows
                _pause(deadline)
                continue
            if include_digest:
                metadata["rgbDigest"] = value
        _check_deadline(read_deadline)
        png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">2I5B", width, height, 8, 2, 0, 0, 0))
        png += chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")
        _check_deadline(read_deadline)
        return png, {"width": width, "height": height, **metadata}
    if previous is not None:
        source.seek(24)
        if source.read(8) == struct.pack("<Q", previous):
            raise NoChange("Timed out waiting for visible pixels to change. Check Windows before trying again.")
    if waiting:
        raise CropError("Framebuffer stayed busy. Take a new screenshot.")
    raise ValueError("Framebuffer stayed busy; no capture was saved.")
