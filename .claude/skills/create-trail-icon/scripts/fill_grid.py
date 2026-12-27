#!/usr/bin/env python3
"""Enlarges a drawing until it fills the 20 x 20 grid (19.2 wide by 18.35 tall, stroke included) without changing the stroke.

fill_grid.py a.svg b.svg ...    icons joined with "+" (a.svg+b.svg) share one scale, for a body that must stay the same.
"""
import pathlib
import re
import sys

NUMBER = re.compile(r"-?\d+(?:\.\d+)?")
WIDTH, HEIGHT, LINE = 19.2, 18.35, 1.55


def box(svg):
    """Left, top, right and bottom of everything painted. A cut paints nothing."""
    xs, ys = [], []
    for path in re.findall(r"<path[^>]*/>", svg):
        if 'data-role="cut"' in path:
            continue
        stroke = re.search(r'stroke-width="([\d.]+)"', path)
        half = float(stroke[1]) / 2 if stroke else 0
        at = None
        for command, rest in re.findall(r"([MLC])([^MLCZ]*)", re.search(r' d="([^"]*)"', path)[1]):
            values = [float(value) for value in NUMBER.findall(rest)]
            points = list(zip(values[::2], values[1::2]))
            if command == "C":
                painted = []
                for index in range(0, len(points), 3):
                    curve = [at, *points[index:index + 3]]
                    for step in range(21):
                        t, u = step / 20, 1 - step / 20
                        weights = (u**3, 3 * u * u * t, 3 * u * t * t, t**3)
                        painted.append(tuple(sum(w * p[axis] for w, p in zip(weights, curve)) for axis in (0, 1)))
                    at = curve[3]
            else:
                painted, at = points, points[-1]
            for x, y in painted:
                xs += [x - half, x + half]
                ys += [y - half, y + half]
    return min(xs), min(ys), max(xs), max(ys)


def scaled(svg, scale, center):
    def path(match):
        axis = 1

        def value(number):
            nonlocal axis
            axis = 1 - axis
            return format(10 + (float(number[0]) - center[axis]) * scale, ".3f").rstrip("0").rstrip(".")

        return ' d="' + NUMBER.sub(value, match[1]) + '"'

    return re.sub(r' d="([^"]*)"', path, svg)


def fill(files):
    drawings = [pathlib.Path(file).read_text() for file in files]
    # A few passes: strokes of other widths make the first scale only close.
    for _ in range(4):
        boxes = [box(svg) for svg in drawings]
        left, top = min(b[0] for b in boxes), min(b[1] for b in boxes)
        right, bottom = max(b[2] for b in boxes), max(b[3] for b in boxes)
        # A flat line has no extent on one axis, so only the other one says how much it can grow.
        extents = ((WIDTH, right - left - LINE), (HEIGHT, bottom - top - LINE))
        scale = min(((limit - LINE) / extent for limit, extent in extents if extent > 0.01), default=1)
        drawings = [scaled(svg, scale, ((left + right) / 2, (top + bottom) / 2)) for svg in drawings]
    for file, svg in zip(files, drawings):
        pathlib.Path(file).write_text(svg)


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    for group in sys.argv[1:]:
        fill(group.split("+"))
