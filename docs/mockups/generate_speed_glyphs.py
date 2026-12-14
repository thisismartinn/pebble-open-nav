#!/usr/bin/env python3
"""Speeding-caption glyph candidates, drawn at native flint (16px) and emery
(21px) band sizes, then upscaled 3x (nearest) for legibility. Each row shows
the caption two-liner the glyph would sit in:
  [glyph] 54 km/h
  Limit 50
Run: uv run --with pillow python3 docs/mockups/generate_speed_glyphs.py
"""
from PIL import Image, ImageDraw, ImageFont
import pathlib

OUT = pathlib.Path(__file__).parent / "speed-glyph-candidates.png"
FONT_B = "/System/Library/Fonts/Supplemental/Arial Bold.ttf"
BLACK, WHITE = (0, 0, 0), (255, 255, 255)
UP = 3  # upscale factor for display


def font(size):
    return ImageFont.truetype(FONT_B, size)


def glyph_width(kind, bsize):
    r = bsize * 0.36
    return {
        "circle": 2 * r,
        "triangle": 2.4 * r,
        "triangle_bang": 2.4 * r,
        "diamond": 2.4 * r,
        "bars": bsize * 1.05,
        "bang": bsize * 0.45,
        "middot": bsize * 0.45,
        "chevrons": bsize * 1.1,
    }[kind]


def draw_glyph(d, kind, cx, cy, bsize):
    r = bsize * 0.36
    if kind == "circle":
        d.ellipse([cx - r, cy - r, cx + r, cy + r], fill=BLACK)
    elif kind == "triangle":
        d.polygon([(cx, cy - r), (cx - r * 1.2, cy + r), (cx + r * 1.2, cy + r)], fill=BLACK)
    elif kind == "triangle_bang":
        pts = [(cx, cy - r), (cx - r * 1.2, cy + r), (cx + r * 1.2, cy + r)]
        d.polygon(pts, outline=BLACK, width=2)
        d.text((cx, cy + bsize * 0.08), "!", font=font(max(8, int(bsize * 0.75))), fill=BLACK, anchor="mm")
    elif kind == "diamond":
        d.polygon([(cx, cy - r), (cx + r * 1.2, cy), (cx, cy + r), (cx - r * 1.2, cy)], fill=BLACK)
    elif kind == "bars":
        w = bsize * 0.26
        for i, hf in enumerate([0.45, 0.75, 1.0]):
            x = cx - bsize * 0.52 + i * (w + bsize * 0.09)
            h = bsize * hf
            d.rectangle([x, cy + bsize * 0.5 - h, x + w, cy + bsize * 0.5], fill=BLACK)
    elif kind == "bang":
        d.text((cx, cy), "!", font=font(bsize + 2), fill=BLACK, anchor="mm")
    elif kind == "middot":
        d.text((cx, cy), "•", font=font(bsize + 2), fill=BLACK, anchor="mm")
    elif kind == "chevrons":
        w_ = bsize * 0.55
        for off in (-bsize * 0.26, bsize * 0.14):
            yy = cy + off
            d.line([(cx - w_, yy - bsize * 0.22), (cx, yy + bsize * 0.22), (cx + w_, yy - bsize * 0.22)],
                   fill=BLACK, width=max(2, int(bsize * 0.16)), joint="curve")


CANDIDATES = [
    ("circle", "filled circle (current)"),
    ("triangle", "filled warning triangle"),
    ("triangle_bang", "triangle outline + !"),
    ("diamond", "filled diamond"),
    ("bars", "ascending bars"),
    ("bang", "! text glyph"),
    ("middot", "• middle-dot text glyph"),
    ("chevrons", "double down-chevron (slow down)"),
]

BOX_H = 64
ROW_H = BOX_H * UP + 24
LABEL_W = 430
COLS = [(16, 144, "flint band (16px)"), (21, 200, "emery band (21px)")]
sheet_w = LABEL_W + sum(bw * UP + 30 for _, bw, _ in COLS) + 20
sheet = Image.new("RGB", (sheet_w, len(CANDIDATES) * ROW_H + 70), (34, 34, 34))
d = ImageDraw.Draw(sheet)
label_f = ImageFont.truetype(FONT_B, 25)
head_f = ImageFont.truetype(FONT_B, 28)

x = LABEL_W
for bsize, bw, title in COLS:
    d.text((x + 10, 10), title, font=head_f, fill=(255, 255, 120))
    x += bw * UP + 30

for i, (kind, label) in enumerate(CANDIDATES):
    y0 = 60 + i * ROW_H
    d.text((16, y0 + ROW_H // 2 - 13), label, font=label_f, fill=(230, 230, 230))
    x = LABEL_W
    for bsize, bw, _ in COLS:
        box = Image.new("RGB", (bw, BOX_H), WHITE)
        bd = ImageDraw.Draw(box)
        f = font(bsize)
        line1, line2 = "54 km/h", "Limit 50"
        w1 = bd.textlength(line1, font=f)
        gw = glyph_width(kind, bsize)
        gap = 5
        total = gw + gap + w1
        x0 = (bw - total) / 2
        line1_y = 6
        draw_glyph(bd, kind, x0 + gw / 2, line1_y + bsize / 2, bsize)
        bd.text((x0 + gw + gap, line1_y), line1, font=f, fill=BLACK)
        w2 = bd.textlength(line2, font=f)
        bd.text(((bw - w2) / 2, line1_y + bsize + 4), line2, font=f, fill=BLACK)
        sheet.paste(box.resize((bw * UP, BOX_H * UP), Image.NEAREST), (x, y0))
        x += bw * UP + 30

sheet.save(OUT)
print("wrote", OUT, sheet.size)
