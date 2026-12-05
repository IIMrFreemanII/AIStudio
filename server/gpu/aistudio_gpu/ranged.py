"""A file as an HTTP response with Range support (ETag, ``Accept-Ranges``, ``bytes=a-b`` and suffix ranges,
``If-Range``, 206 / 416, streamed in 1 MiB blocks). Used by the job results and the GGUF copies."""

from __future__ import annotations

import re
from pathlib import Path

from fastapi import HTTPException, Request
from fastapi.responses import Response, StreamingResponse

RANGE = re.compile(r"bytes=(\d*)-(\d*)$")


def ranged_file_response(request: Request, path: Path, etag: str | None = None,
                         media_type: str = "application/octet-stream", size: int | None = None) -> Response:
    size = path.stat().st_size if size is None else size
    if etag is None:
        etag = f"{size}-{path.stat().st_mtime_ns}"
    headers = {"ETag": f'"{etag}"', "Accept-Ranges": "bytes", "Cache-Control": "private, max-age=3600"}
    start, end = 0, size - 1
    status = 200
    range_header = request.headers.get("range")
    if_range = request.headers.get("if-range")
    if range_header and (if_range is None or if_range.strip('"') == etag):
        m = RANGE.match(range_header.strip())
        if not m or (m.group(1) == "" and m.group(2) == ""):
            raise HTTPException(416, "bad range", headers={"Content-Range": f"bytes */{size}"})
        if m.group(1) == "":  # suffix: last N bytes
            start = max(0, size - int(m.group(2)))
        else:
            start = int(m.group(1))
            end = min(int(m.group(2)), size - 1) if m.group(2) else size - 1
        if start > end or start >= size:
            raise HTTPException(416, "range not satisfiable", headers={"Content-Range": f"bytes */{size}"})
        status = 206
        headers["Content-Range"] = f"bytes {start}-{end}/{size}"
    headers["Content-Length"] = str(end - start + 1)

    def chunks():
        with open(path, "rb") as f:
            f.seek(start)
            left = end - start + 1
            while left > 0:
                block = f.read(min(1 << 20, left))
                if not block:
                    break
                left -= len(block)
                yield block

    return StreamingResponse(chunks(), status_code=status, media_type=media_type, headers=headers)
