#!/usr/bin/env python3
"""Build assets/fonts/EdgeIcons.ttf from the drawings in assets/fonts/edge_icons/.

Each drawing is a Lucide-style stroke SVG (24 grid, 2px round strokes). A font
glyph can only be filled, so the strokes are expanded to outlines and merged,
then laid on the em exactly as lucide.ttf lays its own glyphs: 1000 units per
em, the 24 grid filling the whole em (baseline at the bottom, ascent 1000,
descent 0), advance 1000. Same metrics, so an Icon draws one at the same size
and in the same place as a Lucide glyph.

Usage:  pip install fonttools picosvg && python3 tool/gen_edge_icons.py
"""

from pathlib import Path

import pathops
from fontTools.fontBuilder import FontBuilder
from fontTools.misc.timeTools import timestampFromString
from fontTools.pens.cu2quPen import Cu2QuPen
from fontTools.pens.transformPen import TransformPen
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.svgLib.path import parse_path
from picosvg.svg import SVG

# Codepoint -> drawing name. Keep in step with the IconData constants in lib/.
GLYPHS = {0xE900: 'rucking'}

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / 'assets/fonts/edge_icons'
OUT = ROOT / 'assets/fonts/EdgeIcons.ttf'
UPEM = 1000
SCALE = UPEM / 24


def glyph(svg_path):
    merged = pathops.Path()
    # topicosvg turns rects into paths and strokes into filled outlines.
    for shape in SVG.parse(str(svg_path)).topicosvg().shapes():
        part = pathops.Path()
        # SVG is y-down from the top-left; the font is y-up from the baseline.
        parse_path(shape.d, TransformPen(part.getPen(), (SCALE, 0, 0, -SCALE, 0, UPEM)))
        merged = pathops.op(merged, part, pathops.PathOp.UNION)
    # TrueType wants outer contours clockwise; union leaves no overlaps.
    merged = pathops.simplify(merged, clockwise=True)
    pen = TTGlyphPen(None)
    merged.draw(Cu2QuPen(pen, max_err=1))
    return pen.glyph()


def main():
    names = ['.notdef'] + list(GLYPHS.values())
    glyphs = {'.notdef': TTGlyphPen(None).glyph()}
    glyphs.update({n: glyph(SRC / f'{n}.svg') for n in GLYPHS.values()})

    fb = FontBuilder(UPEM, isTTF=True)
    fb.font.recalcTimestamp = False  # reproducible bytes
    fb.setupGlyphOrder(names)
    fb.setupCharacterMap(GLYPHS)
    fb.setupGlyf(glyphs)
    glyf = fb.font['glyf']
    fb.setupHorizontalMetrics({n: (UPEM, getattr(glyf[n], 'xMin', 0)) for n in names})
    fb.setupHorizontalHeader(ascent=UPEM, descent=0)
    fb.setupNameTable({'familyName': 'EdgeIcons', 'styleName': 'Regular'})
    # lucide.ttf's OS/2 metrics, so line height and placement match.
    fb.setupOS2(version=4, sTypoAscender=UPEM, sTypoDescender=0, sTypoLineGap=90,
                usWinAscent=1090, usWinDescent=0, fsSelection=0xC0)
    fb.setupPost()
    stamp = timestampFromString('Wed Dec  2 00:00:00 2026')
    fb.updateHead(created=stamp, modified=stamp)
    fb.save(str(OUT))
    print(f'{OUT.relative_to(ROOT)}: {len(GLYPHS)} glyph(s), {OUT.stat().st_size} bytes')


if __name__ == '__main__':
    main()
