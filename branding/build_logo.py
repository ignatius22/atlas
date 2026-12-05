import sys, os
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont
from fontTools.pens.svgPathPen import SVGPathPen
from fontTools.pens.transformPen import TransformPen
from fontTools.pens.boundsPen import BoundsPen

FONT, OUT = sys.argv[1], sys.argv[2]
INK, SEAL = "#101a2b", "#2438c7"
INK_D, SEAL_D = "#e8edf4", "#93a4ff"

f = TTFont(FONT)
inst = instantiateVariableFont(f, {"wdth": 80, "wght": 800}, inplace=False)
gs = inst.getGlyphSet(); cmap = inst.getBestCmap()
cap = inst["OS/2"].sCapHeight
TRACK = 0.055  # of cap height, between letters of the wordmark

def glyph(ch):
    return cmap[ord(ch)]

def bounds(ch):
    bp = BoundsPen(gs); gs[glyph(ch)].draw(bp); return bp.bounds  # xMin, yMin, xMax, yMax in font units

def draw(ch, scale, x, baseline):
    pen = SVGPathPen(gs)
    gs[glyph(ch)].draw(TransformPen(pen, (scale, 0, 0, -scale, x, baseline)))
    return pen.getCommands()

H = 100.0                 # cap height in SVG units
S = H / cap               # font units -> svg units
CELL = round(0.25 * H, 1) # the register cell, a square: the full stop after the name
DOTGAP = round(0.065 * H, 1)

def text_run(text, x0):
    """Outlines of text starting at x0 (the first glyph's ink starts exactly at x0). Returns path, ink right edge."""
    paths, x = [], x0
    for i, ch in enumerate(text):
        xmin, _, xmax, _ = bounds(ch)
        # Place by ink, not by advance, so spacing is optical and the edges are exact.
        gx = x - xmin * S
        paths.append(draw(ch, S, gx, H))
        x = gx + xmax * S + (TRACK * H if i < len(text) - 1 else 0)
    return " ".join(paths), x

def svg(w, h, body, name="Shaida", bg=None):
    back = f'<rect width="{w:.1f}" height="{h:.1f}" fill="{bg}"/>' if bg else ""
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w:.1f} {h:.1f}" role="img" aria-label="{name}">'
            f'<title>{name}</title>{back}{body}</svg>\n')

def cell(x, color):
    return f'<rect x="{x:.1f}" y="{H - CELL:.1f}" width="{CELL:g}" height="{CELL:g}" fill="{color}"/>'

def mark(ink, seal):
    d, right = text_run("S", 0)
    w = right + DOTGAP + CELL
    return w, f'<path d="{d}" fill="{ink}"/>' + cell(right + DOTGAP, seal)

def logo(ink, seal):
    d, right = text_run("SHAIDA", 0)
    w = right + DOTGAP + CELL
    return w, f'<path d="{d}" fill="{ink}"/>' + cell(right + DOTGAP, seal)

def icon(ink, seal, bg, pad_ratio):
    w, body = mark(ink, seal)
    side = max(w, H) * (1 + 2 * pad_ratio)
    dx, dy = (side - w) / 2, (side - H) / 2
    return side, f'<rect width="{side:.1f}" height="{side:.1f}" fill="{bg}"/><g transform="translate({dx:.1f} {dy:.1f})">{body}</g>'

out = {}
w, b = mark(INK, SEAL); out["shaida-mark.svg"] = svg(w, H, b)
w, b = mark(INK_D, SEAL_D); out["shaida-mark-on-dark.svg"] = svg(w, H, b)
w, b = mark("currentColor", "currentColor"); out["shaida-mark-mono.svg"] = svg(w, H, b)
w, b = logo(INK, SEAL); out["shaida-logo.svg"] = svg(w, H, b)
w, b = logo(INK_D, SEAL_D); out["shaida-logo-on-dark.svg"] = svg(w, H, b)
w, b = logo("currentColor", "currentColor"); out["shaida-logo-mono.svg"] = svg(w, H, b)
s, b = icon(INK_D, SEAL_D, INK, 0.36); out["shaida-icon.svg"] = svg(s, s, b)
s, b = icon(INK_D, SEAL_D, INK, 0.16); out["favicon.svg"] = svg(s, s, b)
os.makedirs(OUT, exist_ok=True)
for k in list(os.listdir(OUT)):
    if k.endswith(".svg"): os.remove(os.path.join(OUT, k))
for name, s_ in out.items():
    open(os.path.join(OUT, name), "w").write(s_); print(name, len(s_))
