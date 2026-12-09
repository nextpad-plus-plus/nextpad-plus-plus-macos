"""Builds NppLigatureTest.ttf, a test font for tests/test_platcocoa_text.mm.

Every printable ASCII character has a box glyph whose shape depends on the
character, at a fixed advance of 600 units. A default 'liga' feature replaces
the sequence "abc" with one glyph of advance 1000, a three-character ligature
that no pair of characters shows. Requires fontTools:

    python3 tests/fonts/make_ligature_font.py tests/fonts/NppLigatureTest.ttf
"""
import sys

from fontTools.feaLib.builder import addOpenTypeFeaturesFromString
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen

UNITS_PER_EM = 1000
ADVANCE = 600
LIGATURE_ADVANCE = 1000


def box(width, top, notch):
    pen = TTGlyphPen(None)
    pen.moveTo((50, 0))
    pen.lineTo((50, top))
    pen.lineTo((width - 50, top))
    pen.lineTo((width - 50, 0))
    pen.closePath()
    # A notch whose height depends on the glyph, so each glyph draws differently.
    pen.moveTo((150, 100))
    pen.lineTo((width - 150, 100))
    pen.lineTo((width - 150, 100 + notch))
    pen.lineTo((150, 100 + notch))
    pen.closePath()
    return pen.glyph()


def main(path):
    names = [".notdef", "space"]
    cmap = {0x20: "space"}
    glyphs = {".notdef": box(ADVANCE, 700, 50), "space": TTGlyphPen(None).glyph()}
    metrics = {".notdef": (ADVANCE, 50), "space": (ADVANCE, 0)}
    for code in range(0x21, 0x7F):
        name = "u%04X" % code
        names.append(name)
        cmap[code] = name
        glyphs[name] = box(ADVANCE, 300 + 5 * (code - 0x21), 20 + 4 * (code - 0x21))
        metrics[name] = (ADVANCE, 50)
    names.append("a_b_c")
    glyphs["a_b_c"] = box(LIGATURE_ADVANCE, 750, 400)
    metrics["a_b_c"] = (LIGATURE_ADVANCE, 50)

    builder = FontBuilder(UNITS_PER_EM, isTTF=True)
    builder.setupGlyphOrder(names)
    builder.setupCharacterMap(cmap)
    builder.setupGlyf(glyphs)
    builder.setupHorizontalMetrics(metrics)
    builder.setupHorizontalHeader(ascent=800, descent=-200)
    builder.setupNameTable({"familyName": "NppLigatureTest", "styleName": "Regular",
                            "psName": "NppLigatureTest-Regular", "version": "Version 1.0"})
    builder.setupOS2(sTypoAscender=800, sTypoDescender=-200, usWinAscent=800, usWinDescent=200)
    builder.setupPost()
    addOpenTypeFeaturesFromString(builder.font, "feature liga { sub u0061 u0062 u0063 by a_b_c; } liga;")
    builder.save(path)


if __name__ == "__main__":
    main(sys.argv[1])
