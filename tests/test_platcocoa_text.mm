// Text measuring and drawing of the Cocoa platform layer (scintilla/cocoa/PlatCocoa.mm)
// checked against CoreText line layout, the way upstream Scintilla measures and draws
// every run. PlatCocoa draws and measures runs of printable ASCII from a per-font glyph
// table when the font qualifies; this test requires the results to be identical to the
// CTLine results: the same positions and widths to the last bit, and the same pixels in
// bitmap contexts at 1x and 2x, for fonts that qualify and fonts that do not. Runs in
// Unicode mode and in single-byte and DBCS code pages, including the encodings that
// decode some printable ASCII bytes to other characters (Shift-JIS, MacSymbol).
//
// Draws only into memory: no window, no app launch, no defaults. The test font in
// tests/fonts is registered for this process only.

#include <cstdio>
#include <cstring>
#include <cmath>
#include <string>
#include <string_view>
#include <vector>
#include <map>
#include <set>
#include <forward_list>
#include <optional>
#include <memory>
#include <numeric>

#import <Cocoa/Cocoa.h>

#import "ScintillaTypes.h"
#import "ScintillaMessages.h"
#import "ScintillaStructures.h"
#import "Debugging.h"
#import "Geometry.h"
#import "Platform.h"
#import "Scintilla.h"
#import "ScintillaView.h"
#import "ScintillaCocoa.h"
#import "PlatCocoa.h"

using namespace Scintilla;
using namespace Scintilla::Internal;

namespace {

int failures = 0;
int checks = 0;

void Fail(const std::string &what) {
	failures++;
	if (failures <= 40) {
		fprintf(stderr, "FAIL: %s\n", what.c_str());
	}
}

void Check(bool ok, const std::string &what) {
	checks++;
	if (!ok) {
		Fail(what);
	}
}

struct TestFont {
	const char *name;
	float size;
	FontWeight weight;
	bool italic;
};

// text decoded as QuartzTextLayout decodes it: with encoding, or as MacRoman when
// that fails. Sets fellBack in the second case.
CFStringRef DecodeText(std::string_view text, CFStringEncoding encoding, bool *fellBack = nullptr) {
	const UInt8 *bytes = reinterpret_cast<const UInt8 *>(text.data());
	CFStringRef str = CFStringCreateWithBytes(kCFAllocatorDefault, bytes, text.length(), encoding, false);
	if (fellBack) {
		*fellBack = !str;
	}
	if (!str) {
		str = CFStringCreateWithBytes(kCFAllocatorDefault, bytes, text.length(), kCFStringEncodingMacRoman, false);
	}
	return str;
}

// The reference CTLine for text, built as QuartzTextLayout builds it.
CTLineRef ReferenceLine(CTFontRef font, std::string_view text, CGColorRef colour,
			CFStringEncoding encoding = kCFStringEncodingUTF8) {
	CFStringRef str = DecodeText(text, encoding);
	if (!str) {
		return nullptr;
	}
	CFMutableDictionaryRef attributes = CFDictionaryCreateMutable(kCFAllocatorDefault, 2,
								      &kCFTypeDictionaryKeyCallBacks,
								      &kCFTypeDictionaryValueCallBacks);
	CFDictionarySetValue(attributes, kCTFontAttributeName, font);
	if (colour) {
		CFDictionarySetValue(attributes, kCTForegroundColorAttributeName, colour);
	}
	CFAttributedStringRef as = CFAttributedStringCreate(kCFAllocatorDefault, str, attributes);
	CTLineRef line = CTLineCreateWithAttributedString(as);
	CFRelease(as);
	CFRelease(attributes);
	CFRelease(str);
	return line;
}

// Upstream SurfaceImpl::MeasureWidthsUTF8: summed advances per UTF-16 unit, mapped to bytes.
std::vector<XYPOSITION> ReferencePositions(CTFontRef font, std::string_view text) {
	std::vector<XYPOSITION> positions(text.length());
	CTLineRef line = ReferenceLine(font, text, nullptr);
	const CFIndex fit = CTLineGetStringRange(line).length;
	std::vector<CGFloat> lineAdvances(fit);
	CFArrayRef runs = CTLineGetGlyphRuns(line);
	for (CFIndex run = 0; run < CFArrayGetCount(runs); run++) {
		CTRunRef aRun = static_cast<CTRunRef>(CFArrayGetValueAtIndex(runs, run));
		const CFIndex glyphCount = CTRunGetGlyphCount(aRun);
		std::vector<CFIndex> indices(glyphCount);
		CTRunGetStringIndices(aRun, CFRangeMake(0, glyphCount), indices.data());
		std::vector<CGSize> advances(glyphCount);
		CTRunGetAdvances(aRun, CFRangeMake(0, glyphCount), advances.data());
		for (CFIndex glyph = 0; glyph < glyphCount; glyph++) {
			if (indices[glyph] < fit) {
				lineAdvances[indices[glyph]] = advances[glyph].width;
			}
		}
	}
	std::vector<CGFloat> linePositions(fit);
	std::partial_sum(lineAdvances.begin(), lineAdvances.end(), linePositions.begin());
	size_t i = 0;
	CFIndex ui = 0;
	while (ui < fit && i < text.length()) {
		const unsigned char uch = text[i];
		const unsigned int byteCount = uch < 0x80 ? 1 : (uch < 0xE0 ? 2 : (uch < 0xF0 ? 3 : 4));
		const CGFloat xPosition = linePositions[ui];
		for (unsigned int b = 0; b < byteCount && i < text.length(); b++) {
			positions[i++] = xPosition;
		}
		ui += byteCount == 4 ? 2 : 1;
	}
	const XYPOSITION lastPos = i > 0 ? positions[i - 1] : 0.0;
	while (i < text.length()) {
		positions[i++] = lastPos;
	}
	CFRelease(line);
	return positions;
}

// Upstream SurfaceImpl::MeasureWidths outside Unicode mode: the caret offset after
// each character, given to every byte of the character. A DBCS lead byte starts a
// two-byte character; a single-byte code page, or text that did not decode and fell
// back to MacRoman, has one character per byte.
std::vector<XYPOSITION> ReferencePositionsEncoded(CTFontRef font, std::string_view text, CFStringEncoding encoding,
						  int codePage) {
	std::vector<XYPOSITION> positions(text.length());
	bool fellBack = false;
	CFStringRef str = DecodeText(text, encoding, &fellBack);
	if (str) {
		CFRelease(str);
	}
	CTLineRef line = ReferenceLine(font, text, nullptr, encoding);
	auto isLeadByte = [codePage](unsigned char ch) {
		switch (codePage) {
		case 932:	// Shift-JIS
			return (ch >= 0x81 && ch <= 0x9F) || (ch >= 0xE0 && ch <= 0xFC);
		case 949:	// Korean (EUC-KR)
			return ch >= 0x81 && ch <= 0xFE;
		default:
			return false;
		}
	};
	CFIndex ui = 0;
	for (size_t i = 0; i < text.length();) {
		const size_t lenChar = (!fellBack && isLeadByte(text[i])) ? 2 : 1;
		const CGFloat xPosition = CTLineGetOffsetForStringIndex(line, ui + 1, nullptr);
		for (size_t b = 0; b < lenChar && i < text.length(); b++) {
			positions[i++] = xPosition;
		}
		ui++;
	}
	CFRelease(line);
	return positions;
}

CGContextRef MakeContext(int width, int height, double scale) {
	CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
	CGContextRef gc = CGBitmapContextCreate(nullptr, width * scale, height * scale, 8, 0, colorSpace,
						kCGImageAlphaPremultipliedLast);
	CGColorSpaceRelease(colorSpace);
	// Flipped, like the NSView Scintilla draws into.
	CGContextTranslateCTM(gc, 0, height * scale);
	CGContextScaleCTM(gc, scale, -scale);
	CGContextSetRGBFillColor(gc, 1.0, 1.0, 1.0, 1.0);
	CGContextFillRect(gc, CGRectMake(0, 0, width, height));
	return gc;
}

bool SamePixels(CGContextRef a, CGContextRef b) {
	const size_t bytes = CGBitmapContextGetBytesPerRow(a) * CGBitmapContextGetHeight(a);
	return bytes == CGBitmapContextGetBytesPerRow(b) * CGBitmapContextGetHeight(b) &&
		memcmp(CGBitmapContextGetData(a), CGBitmapContextGetData(b), bytes) == 0;
}

const ColourRGBA colours[] = {
	ColourRGBA(0x20, 0x20, 0x20),
	ColourRGBA(0x00, 0x00, 0xC0),
	ColourRGBA(0x80, 0x80, 0x80, 0xC0),
};

// Draws text with SurfaceImpl::DrawTextTransparent (in mode) and with CTLineDraw of
// the reference line decoded with encoding, at 1x and 2x, three x offsets and the
// three colours, and checks the pixels are the same.
void CheckDrawing(const Font *font, CTFontRef ctFont, std::string_view text, SurfaceMode mode,
		  CFStringEncoding encoding, XYPOSITION expectedWidth, const std::string &label) {
	for (const double scale : {1.0, 2.0}) {
		for (const XYPOSITION x : {0.0, 3.25, 7.224609375}) {
			for (const ColourRGBA &colour : colours) {
				const int width = static_cast<int>(std::ceil(expectedWidth + x)) + 8;
				CGContextRef actual = MakeContext(width, 24, scale);
				CGContextRef wanted = MakeContext(width, 24, scale);

				SurfaceImpl drawSurface;
				drawSurface.Init(actual, nullptr);
				drawSurface.SetMode(mode);
				drawSurface.DrawTextTransparent(PRectangle(x, 0, x + expectedWidth, 24), font, 17.0,
								text, colour);
				// The fill colour drawing leaves set, used by a fill with no colour of its own.
				CGContextFillRect(actual, CGRectMake(0, 20, 4, 4));

				CGColorRef cgColour = CGColorCreateGenericRGB(colour.GetRedComponent(),
									  colour.GetGreenComponent(),
									  colour.GetBlueComponent(),
									  colour.GetAlphaComponent());
				CTLineRef drawLine = ReferenceLine(ctFont, text, cgColour, encoding);
				CGContextSetTextMatrix(wanted, CGAffineTransformMakeScale(1.0, -1.0));
				CGContextSetTextPosition(wanted, x, 17.0);
				CTLineDraw(drawLine, wanted);
				CGContextFillRect(wanted, CGRectMake(0, 20, 4, 4));
				CFRelease(drawLine);
				CGColorRelease(cgColour);

				Check(SamePixels(actual, wanted), "DrawTextTransparent " + label + " scale " +
				      std::to_string(scale) + " x " + std::to_string(x));
				CGContextRelease(actual);
				CGContextRelease(wanted);
			}
		}
	}
}

// A code page and font character set, with the encoding PlatCocoa decodes text with.
struct EncodingCase {
	const char *label;
	int codePage;
	CharacterSet characterSet;
	CFStringEncoding encoding;
	std::vector<std::string> texts;
	std::string_view changedASCII;	// Printable ASCII this encoding decodes to other characters.
};

// The test font in tests/fonts, registered for this process only: printable ASCII
// as boxes at one advance and a default 'liga' ligature for "abc", which no pair
// of characters shows.
bool RegisterTestFont() {
	NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:NPP_TEST_FONTS_DIR "/NppLigatureTest.ttf"]];
	CFErrorRef error = nullptr;
	if (!CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &error)) {
		if (error) {
			CFRelease(error);
		}
		return false;
	}
	return true;
}

}

int main() {
	@autoreleasepool {
		Check(RegisterTestFont(), "register NppLigatureTest.ttf");
		const TestFont fonts[] = {
			{"Menlo", 12.0f, FontWeight::Normal, false},
			{"Menlo", 12.0f, FontWeight::Bold, false},
			{"Menlo", 12.0f, FontWeight::Normal, true},
			{"Menlo", 17.5f, FontWeight::Normal, false},
			{"Monaco", 11.0f, FontWeight::Normal, false},
			{"Courier New", 12.0f, FontWeight::Normal, false},
			{"Georgia", 13.0f, FontWeight::Normal, false},
			{"Helvetica", 12.0f, FontWeight::Normal, false},	// fi ligature: keeps the CTLine path
			{"Times New Roman", 14.0f, FontWeight::Normal, false},
			{"NppLigatureTest", 12.0f, FontWeight::Normal, false},	// "abc" ligature: keeps the CTLine path
		};
		const std::string texts[] = {
			"0.00123456",
			"-12.345678",
			"x",
			" ",
			"    ",
			"Hello, World! {}[]()<>=-+*/\\|~`'\"",
			"AVAVAV To Ta fi ffi ffl www === !== -> => <= :: ...",
			"abc xabcx abcabc",
			"!\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~",
			std::string(300, 'x'),
			std::string(1500, '7'),
			std::string(299, 'y') + "\xc3\xa9",	// Long run that falls back to CTLine at its end.
			"caf\xc3\xa9 na\xc3\xafve",
			"tab\there",
			"ctrl\x01x\x7f",
			"\xe4\xb8\xad\xe6\x96\x87 mixed",
			"emoji \xf0\x9f\x98\x80 end",
		};
		for (const TestFont &tf : fonts) {
			FontParameters fp(tf.name, tf.size, tf.weight, tf.italic);
			std::shared_ptr<Font> font = Font::Allocate(fp);
			// The CTFont PlatCocoa uses: rebuilt from the same parameters.
			QuartzFont reference(tf.name, strlen(tf.name), tf.size, tf.weight, FontStretch::Normal, tf.italic);
			CTFontRef ctFont = reference.getFontID();
			const std::string fontLabel = std::string(tf.name) + " " + std::to_string(tf.size) +
				(tf.weight == FontWeight::Bold ? " bold" : "") + (tf.italic ? " italic" : "");

			CGContextRef measureContext = MakeContext(10, 10, 1.0);
			SurfaceImpl surface;
			surface.Init(measureContext, nullptr);
			surface.SetMode(SurfaceMode(SC_CP_UTF8, false));

			for (const std::string &text : texts) {
				const std::string label = fontLabel + " '" + text.substr(0, 40) + "'";
				const std::vector<XYPOSITION> expected = ReferencePositions(ctFont, text);

				std::vector<XYPOSITION> positions(text.length(), -1.0);
				surface.MeasureWidthsUTF8(font.get(), text, positions.data());
				Check(positions == expected, "MeasureWidthsUTF8 " + label);

				std::fill(positions.begin(), positions.end(), -1.0);
				surface.MeasureWidths(font.get(), text, positions.data());
				Check(positions == expected, "MeasureWidths " + label);

				CTLineRef line = ReferenceLine(ctFont, text, nullptr);
				const XYPOSITION expectedWidth = static_cast<XYPOSITION>(
					static_cast<float>(CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr)));
				CFRelease(line);
				Check(surface.WidthTextUTF8(font.get(), text) == expectedWidth, "WidthTextUTF8 " + label);
				Check(surface.WidthText(font.get(), text) == expectedWidth, "WidthText " + label);

				CheckDrawing(font.get(), ctFont, text, SurfaceMode(SC_CP_UTF8, false), kCFStringEncodingUTF8,
					     expectedWidth, label);
			}
			CGContextRelease(measureContext);
		}

		// Outside Unicode mode SurfaceImpl decodes text with the encoding of the font's
		// character set. The ASCII fast path is used only for encodings that decode
		// every printable ASCII byte to the same character, so a single-byte and a
		// DBCS encoding must match CoreText, and Shift-JIS ('\\' and '~') and
		// MacSymbol (letters) must draw the characters they decode to.
		const std::vector<std::string> asciiTexts = {
			"0.00123456",
			"Hello, World! {}[]()<>=-+*/\\|~`'\"",
			"!\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~",
			"C:\\path\\to ~/home",
			std::string(300, 'x'),
		};
		const EncodingCase encodings[] = {
			{"Windows-1250", 0, CharacterSet::EastEurope, kCFStringEncodingWindowsLatin2,
			 {"\x8a\x9a \xe8\xf8 mixed", "tab\there"}, ""},
			{"EUC-KR", 949, CharacterSet::Hangul, kCFStringEncodingEUC_KR,
			 {"\xb0\xa1\xb3\xaa mixed", "x\xc7\xd1y"}, ""},
			{"Shift-JIS", 932, CharacterSet::ShiftJis, kCFStringEncodingShiftJIS,
			 {"\x82\xa0\x82\xa2 mixed", "\\", "~"}, "\\~"},
			{"MacSymbol", 0, CharacterSet::Symbol, kCFStringEncodingMacSymbol,
			 {"abc", "Greek"}, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"},
		};
		const TestFont encodingFonts[] = {
			{"Menlo", 12.0f, FontWeight::Normal, false},
			{"Courier New", 12.0f, FontWeight::Normal, false},
		};
		for (const EncodingCase &ec : encodings) {
			// The excluded encodings must decode those characters to something else, or
			// the cases below would not test the exclusion.
			for (const char ch : ec.changedASCII) {
				CFStringRef decoded = DecodeText(std::string_view(&ch, 1), ec.encoding);
				Check(decoded && CFStringGetLength(decoded) == 1 && CFStringGetCharacterAtIndex(decoded, 0) != static_cast<UniChar>(ch),
				      std::string(ec.label) + " decodes '" + ch + "' to another character");
				if (decoded) {
					CFRelease(decoded);
				}
			}
			std::vector<std::string> texts = asciiTexts;
			texts.insert(texts.end(), ec.texts.begin(), ec.texts.end());
			const SurfaceMode mode(ec.codePage, false);
			for (const TestFont &tf : encodingFonts) {
				FontParameters fp(tf.name, tf.size, tf.weight, tf.italic, FontQuality::QualityDefault,
						  Technology::Default, ec.characterSet);
				std::shared_ptr<Font> font = Font::Allocate(fp);
				QuartzFont reference(tf.name, strlen(tf.name), tf.size, tf.weight, FontStretch::Normal, tf.italic);
				CTFontRef ctFont = reference.getFontID();

				CGContextRef measureContext = MakeContext(10, 10, 1.0);
				SurfaceImpl surface;
				surface.Init(measureContext, nullptr);
				surface.SetMode(mode);
				for (const std::string &text : texts) {
					const std::string label = std::string(tf.name) + " " + ec.label + " '" + text.substr(0, 40) + "'";
					std::vector<XYPOSITION> positions(text.length(), -1.0);
					surface.MeasureWidths(font.get(), text, positions.data());
					Check(positions == ReferencePositionsEncoded(ctFont, text, ec.encoding, ec.codePage),
					      "MeasureWidths " + label);

					CTLineRef line = ReferenceLine(ctFont, text, nullptr, ec.encoding);
					const XYPOSITION expectedWidth = static_cast<XYPOSITION>(
						static_cast<float>(CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr)));
					CFRelease(line);
					Check(surface.WidthText(font.get(), text) == expectedWidth, "WidthText " + label);

					CheckDrawing(font.get(), ctFont, text, mode, ec.encoding, expectedWidth, label);
				}
				CGContextRelease(measureContext);
			}
		}
	}
	printf("%d checks, %d failures\n", checks, failures);
	return failures == 0 ? 0 : 1;
}
