#!/usr/bin/env python3
"""Merge the prebuilt local Titanium patches (AMOLED contrast fix + Save As fix) into an upstream Morphe .mpp bundle."""

import argparse
import os
import sys
import zipfile


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--upstream", required=True, help="Upstream patches-*.mpp file")
    parser.add_argument(
        "--prebuilt",
        default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "prebuilt"),
        help="Directory with compiled patch classes and extensions/saveasfix.mpe",
    )
    parser.add_argument("--output", required=True, help="Output .mpp path")
    args = parser.parse_args()

    if not os.path.isfile(args.upstream):
        print(f"error: upstream bundle not found: {args.upstream}", file=sys.stderr)
        return 1
    if not os.path.isdir(args.prebuilt):
        print(f"error: prebuilt directory not found: {args.prebuilt}", file=sys.stderr)
        return 1

    entries: list[tuple[str, str]] = []
    for root, _, files in os.walk(args.prebuilt):
        for name in sorted(files):
            if name.endswith(".pyc") or "__pycache__" in root:
                continue
            full = os.path.join(root, name)
            arc = os.path.relpath(full, args.prebuilt).replace(os.sep, "/")
            entries.append((full, arc))

    if not entries:
        print(f"error: no prebuilt files found in {args.prebuilt}", file=sys.stderr)
        return 1

    prebuilt_arcs = {arc for _, arc in entries}
    replaced = 0
    os.makedirs(os.path.dirname(os.path.abspath(args.output)), exist_ok=True)
    with zipfile.ZipFile(args.upstream, "r") as src, zipfile.ZipFile(
        args.output, "w", zipfile.ZIP_DEFLATED
    ) as dst:
        for item in src.infolist():
            if item.filename in prebuilt_arcs:
                replaced += 1
                continue
            data = src.read(item.filename)
            dst.writestr(item, data)

        for full, arc in entries:
            dst.write(full, arc)

    print(f"Merged {len(entries)} files into {args.output} ({replaced} upstream entries replaced)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
