#!/usr/bin/env python3
"""End-to-end vision probe for the GUFO masquerade stack.

Sends one tiny PNG image request to every surface in the chain and prints
one verdict line per surface. Exit 0 only if every probed surface answers
with a 2xx completion (i.e. vision actually works), non-zero otherwise.

Run on the target host (or anywhere that can reach the surfaces):

    python3 vision_probe.py                 # probes 18080, 8081, 8080
    python3 vision_probe.py --surfaces http://127.0.0.1:18080
    python3 vision_probe.py --model Qwen3.8-Flash-Next-UD-Q4_K_XL

Stdlib only, so it works on a bare host without the shim venv.
"""

import argparse
import base64
import json
import struct
import sys
import time
import urllib.error
import urllib.request
import zlib

DEFAULT_MODEL = "Qwen3.8-Flash-Next-UD-Q4_K_XL"


def tiny_png_b64() -> str:
    """A 64x64 solid-red RGB PNG, generated in-memory (~200 bytes base64).

    64x64 keeps the image comfortably above vision-encoder minimum-size
    requirements while still being tiny. Each scanline is one filter byte
    (0 = None) followed by width*3 colour bytes.
    """

    def chunk(tag: bytes, data: bytes) -> bytes:
        body = tag + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)

    width = height = 64
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    scanline = b"\x00" + b"\xff\x00\x00" * width
    raw = scanline * height
    assert len(raw) == height * (1 + width * 3)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
    return base64.b64encode(png).decode()


def body_for(model: str) -> bytes:
    b64 = tiny_png_b64()
    return json.dumps(
        {
            "model": model,
            # The live GUFO unit runs with --think on, so a too-small budget is
            # consumed entirely by reasoning and `content` comes back empty even
            # though vision worked. 512 leaves room for a visible answer.
            "max_tokens": 512,
            "messages": [
                {
                    "role": "user",
                    "content": [
                        {"type": "text", "text": "What colour is this image?"},
                        {"type": "image_url", "image_url": {"url": f"data:image/png;base64,{b64}"}},
                    ],
                }
            ],
        }
    ).encode()


def props_vision(base: str, timeout: float) -> str:
    """Return 'vision=true|false|?' for a surface, without failing the probe."""
    try:
        with urllib.request.urlopen(base + "/props", timeout=timeout) as resp:
            props = json.loads(resp.read())
        modalities = props.get("modalities") or {}
        vision = modalities.get("vision")
        return "vision=true" if vision else f"vision={vision}"
    except Exception as exc:  # noqa: BLE001 - diagnostics must never crash
        return f"props? ({type(exc).__name__})"


def probe(base: str, model: str, timeout: float) -> bool:
    body = body_for(model)
    req = urllib.request.Request(
        base + "/v1/chat/completions", data=body, headers={"Content-Type": "application/json"}
    )
    t0 = time.time()
    cap = props_vision(base, timeout)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            payload = json.loads(resp.read())
        dt = time.time() - t0
        text = ""
        try:
            text = payload["choices"][0]["message"]["content"] or ""
        except (KeyError, IndexError, TypeError):
            pass
        print(f"[PASS] {base:<32} HTTP 200 in {dt:6.1f}s  {cap}  answer={text[:80]!r}")
        return True
    except urllib.error.HTTPError as exc:
        dt = time.time() - t0
        detail = exc.read(400).decode(errors="replace")
        print(f"[FAIL] {base:<32} HTTP {exc.code} in {dt:6.1f}s  {cap}  {detail}")
        return False
    except Exception as exc:  # noqa: BLE001
        dt = time.time() - t0
        print(f"[FAIL] {base:<32} {type(exc).__name__} after {dt:6.1f}s  {cap}  {exc}")
        return False


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--model", default=DEFAULT_MODEL)
    ap.add_argument("--timeout", type=float, default=120.0)
    ap.add_argument(
        "--surfaces",
        nargs="*",
        default=["http://127.0.0.1:18080", "http://127.0.0.1:8081", "http://127.0.0.1:8080"],
        help="base URLs to probe: GUFO, shim, PAIR facade",
    )
    args = ap.parse_args()

    results = [probe(s.rstrip("/"), args.model, args.timeout) for s in args.surfaces]
    ok = all(results)
    print(f"\n{'ALL SURFACES VISION-CAPABLE' if ok else 'VISION BROKEN on: ' + ', '.join(s for s, r in zip(args.surfaces, results) if not r)}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
