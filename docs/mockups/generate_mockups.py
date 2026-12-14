#!/usr/bin/env python3
"""Guardrail-exception mockups (docs/UX-REVIEW.md): speeding numeric swap and
camera-ahead flash, drawn at real Pebble sizes (flint 144x168 B/W light,
emery 200x228 colour light, gabbro 260x260 round colour light) and scaled
3x for legibility. Layout follows design/WATCH_LAYOUT.md; this is a design
sketch (system font substitutes), not a screenshot of the watchapp.

Run: python3 docs/mockups/generate_mockups.py
Output: docs/mockups/guardrail-mockups.png (contact sheet)
"""
from PIL import Image, ImageDraw, ImageFont, ImageOps
import pathlib

OUT = pathlib.Path(__file__).parent / "guardrail-mockups.png"
SCALE = 3
FONT_B = "/System/Library/Fonts/Supplemental/Arial Bold.ttf"
FONT_R = "/System/Library/Fonts/Supplemental/Arial.ttf"
GREEN = (0, 170, 0)
RED = (170, 0, 0)        # GColorDarkCandyAppleRed-ish, as used for speeding/disconnected
AMBER = (255, 170, 0)    # camera-ahead flash (colour platforms)
WHITE = (255, 255, 255)
BLACK = (0, 0, 0)


def font(size, bold=True):
    return ImageFont.truetype(FONT_B if bold else FONT_R, size)


def text_w(draw, s, f):
    return draw.textlength(s, font=f) if hasattr(draw, "textlength") else draw.textsize(s, font=f)[0]


def draw_turn_left_arrow(draw, cx, cy, w, h, colour, lw):
    """Thick left-turn arrow shaped like the watch's turn-left icon."""
    # The icon in screenshots: arrowhead pointing left at top-left, shaft going
    # right from it, then bending down at the right end.
    ay = cy - h * 0.12
    bend_x = cx + w * 0.36
    pts = [(bend_x, cy + h * 0.40), (bend_x, ay), (cx - w * 0.18, ay)]
    draw.line(pts, fill=colour, width=lw, joint="curve")
    ax = cx - w * 0.18
    head = [(ax - w * 0.22, ay), (ax + w * 0.08, ay - h * 0.26), (ax + w * 0.08, ay + h * 0.26)]
    draw.polygon(head, fill=colour)


def fit_font(draw, text, max_w, start, bold=True):
    size = start
    while size > 9 and text_w(draw, text, font(size, bold)) > max_w:
        size -= 1
    return font(size, bold)


def screen(platform, state):
    """One watch screen at native size x SCALE. state: normal|speeding|camera"""
    if platform == "flint":   # 144x168, B/W light
        W, H = 144, 168
        bg_top, fg = WHITE, BLACK
        band_normal = (WHITE, BLACK)
        band_alert = (BLACK, WHITE)      # inverted; colour distinguishes only on colour watches
        top_font, dist_font = 11, 27
        band_y, band_font = 88, 16
    elif platform == "emery":  # 200x228 colour light
        W, H = 200, 228
        bg_top, fg = GREEN, WHITE
        band_normal = (WHITE, BLACK)
        band_alert = (RED, WHITE)  # speeding only; camera recolours the top zone instead
        top_font, dist_font = 13, 38
        band_y, band_font = 128, 19
    else:  # gabbro 260x260 round colour light
        W, H = 260, 260
        bg_top, fg = GREEN, WHITE
        band_normal = (WHITE, BLACK)
        band_alert = (RED, WHITE)
        top_font, dist_font = 16, 38
        band_y, band_font = 142, 21

    # Camera-ahead recolours the TOP zone (the sign): amber + black text on
    # colour watches; inverted (flashes at entry, then steady) on B/W.
    # Speeding never touches the top zone — it flashes the bottom band.
    if state == "camera":
        if platform == "flint":
            bg_top, fg = BLACK, WHITE
        else:
            bg_top, fg = AMBER, BLACK

    img = Image.new("RGB" if platform != "gabbro" else "RGBA", (W * SCALE, H * SCALE),
                    bg_top if platform != "gabbro" else (*bg_top, 255))
    d = ImageDraw.Draw(img)
    s = SCALE

    def txt(x, y, t, f, fill, anchor="la"):
        d.text((x * s, y * s), t, font=ImageFont.truetype(f.path, int(f.size * s)), fill=fill, anchor=anchor)

    # --- band (draw first; gabbro clipped by circle mask below) ---
    # Speeding never recolours the band either (owner's design): the buzz is
    # the alarm, the caption line explains it. Colours only change for camera.
    band_fill, band_fg = band_normal
    d.rectangle([0, band_y * s, W * s, H * s], fill=band_fill)

    # --- top bar ---
    # Camera-ahead swaps the minutes token for [camera icon] + distance
    # (remaining and ETA stay; the swap lasts only inside the alert window).
    remain = "2.9km"
    cam = state == "camera"
    mins = "300m" if cam else "5min"
    eta = "ETA 03:23"
    ICON_W = {"flint": 13, "emery": 16, "gabbro": 17}[platform]
    ICON_H = {"flint": 10, "emery": 12, "gabbro": 13}[platform]
    icon_w = ICON_W if cam else 0
    icon_gap = 3 if cam else 0

    def draw_camera_icon(x, y):
        w_, h_ = ICON_W, ICON_H
        d.rounded_rectangle([x * s, (y + h_ * 0.25) * s, (x + w_) * s, (y + h_) * s],
                            radius=max(1, int(h_ * 0.18 * s)), fill=fg)
        bw = w_ * 0.4
        d.rectangle([ (x + (w_ - bw) / 2) * s, y * s, (x + (w_ - bw) / 2 + bw) * s, (y + h_ * 0.32) * s], fill=fg)
        r = h_ * 0.22
        cx, cy = x + w_ / 2, y + h_ * 0.62
        d.ellipse([(cx - r) * s, (cy - r) * s, (cx + r) * s, (cy + r) * s], fill=bg_top)

    def scaled_w(t, f):
        return text_w(d, t, ImageFont.truetype(f.path, int(f.size * s))) / s

    if platform == "gabbro":
        f = font(top_font)
        txt(W / 2, 6, remain, f, fg, "ma")
        right = f"{mins}  {eta}"
        total_w = icon_w + icon_gap + scaled_w(right, f)
        x0 = (W - total_w) / 2
        if cam:
            draw_camera_icon(x0, 33)
        txt(x0 + icon_w + icon_gap, 30, right, f, fg)
        dist_y, dist_x, icon_cx = 78, 38, 188
        dist_text = "980m"
    elif platform == "emery":
        f = font(top_font)
        txt(4, 3, remain, f, fg)
        right = f"{mins}  {eta}"
        rw = icon_w + icon_gap + scaled_w(right, f)
        x0 = W - 4 - rw
        if cam:
            draw_camera_icon(x0, 4)
        txt(x0 + icon_w + icon_gap, 3, right, f, fg)
        dist_y, dist_x, icon_cx = 52, 8, 148
        dist_text = None
    else:
        f = fit_font(d, remain, 44, top_font)
        txt(4, 3, remain, f, fg)
        right = f"{mins} {eta}"
        remain_w = scaled_w(remain, f)
        rf = fit_font(d, right, max(40, W - 3 - (remain_w + 6) - icon_w - icon_gap), top_font)
        rw = icon_w + icon_gap + scaled_w(right, rf)
        x0 = W - 3 - rw
        if cam:
            draw_camera_icon(x0, 4)
        txt(x0 + icon_w + icon_gap, 3, right, rf, fg)
        dist_y, dist_x, icon_cx = 30, 6, 112
        dist_text = None

    # --- middle: distance + icon ---
    if dist_text:  # gabbro one-line
        f = font(dist_font)
        txt(dist_x, dist_y, dist_text, f, fg)
        draw_turn_left_arrow(d, icon_cx * s, (dist_y + 34) * s, 52 * s, 56 * s, fg, 11 * s)
    else:
        dh = dist_font
        f = font(dh)
        txt(dist_x, dist_y, "980", f, fg)
        uf = font(int(dh * 0.62))
        num_w = text_w(d, "980", ImageFont.truetype(f.path, int(f.size * s))) / s
        txt(dist_x + num_w - 18, dist_y + dh + 2, "m", uf, fg)
        icon_h = 52 if platform == "flint" else 56
        draw_turn_left_arrow(d, icon_cx * s, (dist_y + icon_h // 2) * s,
                             (44 if platform == "flint" else 48) * s, icon_h * s, fg,
                             (8 if platform == "flint" else 11) * s)

    # --- band text (unchanged in every state: the point of the design) ---
    bf = font(band_font)
    # Speeding swaps the whole bottom caption for plain-words current/limit
    # (the middle distance + icon still carry the turn).
    lines = (["54 km/h", "Limit 50"] if state == "speeding"
             else ["Turn left onto", "Kim Ma"])
    total_h = len(lines) * (band_font + 4)
    y = band_y + ((H - band_y) - total_h) // 2
    # Speeding caption is one left-aligned block (triangle + speed, limit under
    # it), centred as a unit — matching the watch's per-line draw.
    block_x = None
    if state == "speeding":
        r_ = max(2, band_font * 2 // 5)
        widths = [text_w(d, ln, ImageFont.truetype(bf.path, int(bf.size * s))) / s for ln in lines]
        block_w = max(3 * r_ + widths[0], widths[1])
        block_x = (W - block_w) / 2
    for i, ln in enumerate(lines):
        w = text_w(d, ln, ImageFont.truetype(bf.path, int(bf.size * s))) / s
        if state == "speeding" and i == 0:
            # filled warning triangle before the speed, drawn as a shape
            # (no ▲ glyph reliance; matches the watch's GPath implementation,
            # cap-centred: dropped by band_font/6 from the line centre)
            r = max(2, band_font * 2 // 5)
            cx, cy = block_x + r, y + band_font / 2 + band_font // 6
            pts = [(cx * s, (cy - r) * s), ((cx - r * 1.2) * s, (cy + r) * s), ((cx + r * 1.2) * s, (cy + r) * s)]
            d.polygon(pts, fill=band_fg)
            txt(block_x + 3 * r, y, ln, bf, band_fg)
        elif state == "speeding" and i == 1:
            txt(block_x, y, ln, bf, band_fg)
        else:
            txt((W - w) / 2, y, ln, bf, band_fg)
        y += band_font + 4

    if platform == "gabbro":
        mask = Image.new("L", img.size, 0)
        ImageDraw.Draw(mask).ellipse([0, 0, W * s - 1, H * s - 1], fill=255)
        out = Image.new("RGBA", img.size, (0, 0, 0, 0))
        out.paste(img, (0, 0), mask)
        img = out
    return img


PLATFORMS = [("flint 144x168 B/W", "flint"), ("emery 200x228 colour", "emery"), ("gabbro 260x260 round", "gabbro")]
STATES = [
    ("normal", "NORMAL — as today"),
    ("speeding", "SPEEDING (10s+ sustained) — colours unchanged; bottom caption swaps to ▲ 54 km/h / Limit 50; buzz: 3 shorts once"),
    ("camera", "CAMERA AHEAD — top zone amber (B/W: flashes inverted on entry, then steady); status bar swaps minutes for [cam] 300m; buzz: 2 shorts"),
]

cols, rows = len(PLATFORMS), len(STATES)
cell_w, cell_h = 260 * SCALE, 260 * SCALE
cap_h = 64
sheet = Image.new("RGB", (cols * cell_w + 40, rows * (cell_h + cap_h) + 40), (34, 34, 34))
d = ImageDraw.Draw(sheet)
cap_f = font(20)
head_f = font(24)

for r, (state, caption) in enumerate(STATES):
    for c, (label, key) in enumerate(PLATFORMS):
        scr = screen(key, state)
        x = 20 + c * cell_w + (cell_w - scr.width) // 2
        y = 20 + r * (cell_h + cap_h)
        if scr.mode == "RGBA":
            sheet.paste(scr, (x, y), scr)
        else:
            sheet.paste(scr, (x, y))
        cap_text = f"{label}: {caption}"
        # wrap caption crudely into two lines, within its own cell
        cell_x = 20 + c * cell_w
        words, lines, cur = cap_text.split(), [], ""
        for w_ in words:
            if text_w(d, cur + " " + w_, cap_f) > cell_w - 16:
                lines.append(cur); cur = w_
            else:
                cur = (cur + " " + w_).strip()
        lines.append(cur)
        d.text((cell_x + 8, y + scr.height + 6), lines[0], font=cap_f, fill=(230, 230, 230))
        if len(lines) > 1:
            d.text((cell_x + 8, y + scr.height + 6 + 26), lines[1], font=cap_f, fill=(230, 230, 230))

sheet.save(OUT)
print("wrote", OUT, sheet.size)
