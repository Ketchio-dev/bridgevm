"""Read a whole small file that nobody replaces or changes meanwhile."""
from __future__ import annotations

import os
from pathlib import Path
import stat


def read_bounded_regular(path: Path, limit: int, readonly: bool = False) -> bytes:
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK)
    try:
        before = os.fstat(descriptor)
        if (not stat.S_ISREG(before.st_mode) or not 0 < before.st_size <= limit
                or (readonly and before.st_mode & 0o222)):
            raise ValueError("file is not a bounded regular file")
        chunks: list[bytes] = []
        length = 0
        while length <= limit:
            chunk = os.read(descriptor, min(8192, limit + 1 - length))
            if not chunk:
                break
            chunks.append(chunk)
            length += len(chunk)
        after = os.fstat(descriptor)
    finally:
        os.close(descriptor)
    current = os.stat(path, follow_symlinks=False)
    def identity(value: os.stat_result) -> tuple[int, ...]:
        return (value.st_dev, value.st_ino, value.st_mode, value.st_nlink,
                value.st_size, value.st_mtime_ns, value.st_ctime_ns)
    if length != before.st_size or length > limit or identity(before) != identity(after) or identity(after) != identity(current):
        raise ValueError("file changed while it was read")
    return b"".join(chunks)
