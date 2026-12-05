#!/usr/bin/env python3
"""Re-cut the Brood wordmark from the source font.

The wordmark ships as outlines, not text, so the font is not a runtime
dependency — it is only needed here, to redraw the paths. The .woff2 sits
next to this script so a re-cut never depends on node_modules.

    pip install fonttools brotli skia-pathops && python cut.py
"""
import pathops
from fontTools.misc.transform import Transform
from fontTools.pens.boundsPen import BoundsPen
from fontTools.pens.recordingPen import RecordingPen
from fontTools.pens.svgPathPen import SVGPathPen
from fontTools.pens.transformPen import TransformPen
from fontTools.svgLib import SVGPath
from fontTools.ttLib import TTFont
from pathlib import Path

HERE = Path(__file__).parent
FONT = HERE / "antic-didone-latin-400-normal.woff2"
UPEM_TARGET = 1000

# Antic Didone ships one weight and it is very light, so the mark is thickened
# by stroking the outlines and merging the stroke back into the fill. The result
# is still a single filled path — no stroke attribute to misbehave when scaled.
WEIGHT = 22  # units per 1000em added to every stem

# Antic Didone, caps, set solid. Tracking is in em; negative closes the gaps
# tighter than the font's own sidebearings.
MARKS = {
    "brood-wordmark.svg": ("BROOD", -0.01),
}


def thicken(path_data, weight):
    outline = pathops.Path()
    SVGPath.fromstring(f'<svg><path d="{path_data}"/></svg>'.encode()).draw(outline.getPen())
    stroked = pathops.Path(outline)
    stroked.stroke(weight, pathops.LineCap.ROUND_CAP, pathops.LineJoin.ROUND_JOIN, 4)
    # Skia's stroker emits conics, which SVG has no verb for.
    stroked.convertConicsToQuads()
    merged = pathops.op(outline, stroked, pathops.PathOp.UNION)
    merged.simplify()
    pen = SVGPathPen(None, ntos=lambda v: f"{v:.1f}")
    merged.draw(pen)
    return pen.getCommands(), merged.bounds


def draw(text, tracking):
    font = TTFont(FONT)
    glyphs, cmap, hmtx = font.getGlyphSet(), font.getBestCmap(), font["hmtx"]
    scale = UPEM_TARGET / font["head"].unitsPerEm
    track = tracking * font["head"].unitsPerEm
    bounds = BoundsPen(glyphs)
    commands, x = [], 0.0

    for char in text:
        name = cmap[ord(char)]
        recording = RecordingPen()
        glyphs[name].draw(recording)
        svg_pen = SVGPathPen(glyphs, ntos=lambda v: f"{v:.1f}")
        transform = Transform(scale, 0, 0, -scale, x * scale, 0)
        recording.replay(TransformPen(svg_pen, transform))
        recording.replay(TransformPen(bounds, transform))
        if d := svg_pen.getCommands():
            commands.append(d)
        x += hmtx[name][0] + track

    path_data = " ".join(commands)
    box = bounds.bounds
    if WEIGHT:
        path_data, box = thicken(path_data, WEIGHT)

    x0, y0, x1, y1 = box
    view_box = f"{x0:.2f} {y0:.2f} {x1 - x0:.2f} {y1 - y0:.2f}"
    return path_data, view_box


if __name__ == "__main__":
    for filename, (text, tracking) in MARKS.items():
        path, view_box = draw(text, tracking)
        (HERE / filename).write_text(
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{view_box}" '
            f'role="img" aria-label="Brood"><title>Brood</title>'
            f'<path fill="currentColor" d="{path}"/></svg>\n'
        )
        print(f"{filename}  viewBox={view_box}")
