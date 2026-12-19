"""Shared definitions for the neural swipe encoder. Geometry and resampling
must match the Swift side (KeyboardLayout.russian, Polyline.resample)."""
import math

ROWS = ["йцукенгшщзх", "фывапролджэ", "ячсмитьбю"]
ALPHABET = "абвгдежзийклмнопрстуфхцчшщъыьэюяё"   # MorphModel codes 0..32
BLANK = len(ALPHABET)                            # CTC blank = 33
OUTPUTS = BLANK + 1
SPACING = 0.2       # resampling step, key widths
MAX_FRAMES = 160    # fixed model input length (padded by repeating the last point)
MIN_FRAMES = 4

# Our layout: letter key centres in layout units (key width = 1, row pitch 1.5).
CENTERS = {}
for r, row in enumerate(ROWS):
    x0 = (11 - len(row)) / 2
    for i, c in enumerate(row):
        CENTERS[c] = (x0 + i + 0.5, r * 1.5 + 0.75)
CENTERS["ё"] = CENTERS["е"]
CENTERS["ъ"] = CENTERS["х"]
KEY_ORDER = [c for c in ALPHABET]          # proximity features in code order


def length(pts):
    return sum(math.dist(pts[i - 1], pts[i]) for i in range(1, len(pts)))


def resample(pts, n):
    """Port of Polyline.resample (Geometry.swift): n points evenly spaced by arc length."""
    first = pts[0]
    total = length(pts)
    if len(pts) == 1 or total <= 1e-6:
        return [first] * n
    step = total / (n - 1)
    out = [first]
    prev = first
    acc = 0.0
    i = 1
    while i < len(pts) and len(out) < n - 1:
        cur = pts[i]
        d = math.dist(prev, cur)
        if d > 0 and acc + d >= step:
            t = (step - acc) / d
            q = (prev[0] + (cur[0] - prev[0]) * t, prev[1] + (cur[1] - prev[1]) * t)
            out.append(q)
            prev = q
            acc = 0.0
        else:
            acc += d
            prev = cur
            i += 1
    while len(out) < n:
        out.append(pts[-1])
    return out


def frames_for(pts):
    """Same rule as SwipeEncoderModel.swift."""
    return max(MIN_FRAMES, min(MAX_FRAMES, int(length(pts) / SPACING) + 1))


def grid_mapper(grid):
    """Maps a Yandex Cup keyboard grid to our layout units: per-row linear fit of
    letter centres in x, piecewise-linear in y, blended between rows (exact at
    key centres)."""
    labels = {k["label"]: k["hitbox"] for k in grid["keys"] if "label" in k}
    cy, xmaps = [], []
    for row in ROWS:
        xs = [labels[c]["x"] + labels[c]["w"] / 2 for c in row]
        ys = [labels[c]["y"] + labels[c]["h"] / 2 for c in row]
        X = [CENTERS[c][0] for c in row]
        n = len(xs); mx = sum(xs) / n; mX = sum(X) / n
        a = sum((x - mx) * (y - mX) for x, y in zip(xs, X)) / sum((x - mx) ** 2 for x in xs)
        xmaps.append((a, mX - a * mx))
        cy.append(sum(ys) / n)
    oy = [0.75, 2.25, 3.75]

    def f(x, y):
        if y <= cy[1]:
            t = (y - cy[0]) / (cy[1] - cy[0]); yy = oy[0] + t * (oy[1] - oy[0])
        else:
            t = 1 + (y - cy[1]) / (cy[2] - cy[1]); yy = oy[1] + (t - 1) * (oy[2] - oy[1])
        tc = min(2.0, max(0.0, t))
        r = min(int(tc), 1); w = tc - r
        xa = xmaps[r][0] * x + xmaps[r][1]; xb = xmaps[r + 1][0] * x + xmaps[r + 1][1]
        return ((1 - w) * xa + w * xb, yy)
    return f
