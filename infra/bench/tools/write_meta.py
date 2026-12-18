#!/usr/bin/env python3
"""Write a run meta.json from the harness key=value file.

The entry scripts append KEY=value lines to <run>/meta.env; this tool turns
them into one JSON object so the summarizer and humans see the same facts.
"""

from __future__ import annotations

import json
import sys


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: write_meta.py OUT.json META.env", file=sys.stderr)
        return 2
    out_path, env_path = sys.argv[1], sys.argv[2]
    data: dict[str, str] = {}
    with open(env_path, encoding="utf-8") as handle:
        for line in handle:
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            key, separator, value = line.partition("=")
            key = key.strip()
            if not separator or not key:
                continue
            data[key] = value.strip()
    with open(out_path, "w", encoding="utf-8") as handle:
        json.dump(data, handle, indent=2, sort_keys=True, ensure_ascii=False)
        handle.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
