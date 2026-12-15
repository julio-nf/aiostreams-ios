"""Pictures the demo server draws itself: titles' logos and users' avatars, set in Inter (SIL OFL).
The rest of its artwork is real, from artwork/ (fetch-artwork.py)."""

import io
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

FONTS = Path(__file__).resolve().parents[2] / "TV" / "Fonts"


def font(size, weight="ExtraBold"):
    return ImageFont.truetype(str(FONTS / f"Inter-{weight}.ttf"), size)


def _wrap(text, fnt, width, draw):
    words, lines, line = text.split(), [], ""
    for word in words:
        trial = f"{line} {word}".strip()
        if draw.textlength(trial, font=fnt) <= width or not line:
            line = trial
        else:
            lines.append(line)
            line = word
    lines.append(line)
    return lines


def logo(title):
    """The title on its own, white on clear, as a title's logo artwork is."""
    fnt = font(150)
    probe = ImageDraw.Draw(Image.new("RGBA", (10, 10)))
    lines = _wrap(title.upper(), fnt, 1100, probe)
    width = int(max(probe.textlength(l, font=fnt) for l in lines)) + 20
    img = Image.new("RGBA", (width, len(lines) * 160 + 20), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)
    for i, line in enumerate(lines):
        draw.text((10, 10 + i * 160), line, font=fnt, fill=(255, 255, 255, 255))
    return img


def avatar(name, colour):
    img = Image.new("RGB", (256, 256), colour)
    draw = ImageDraw.Draw(img)
    fnt = font(120, "Bold")
    letter = name[:1].upper()
    tw = draw.textlength(letter, font=fnt)
    draw.text(((256 - tw) / 2, 52), letter, font=fnt, fill=(30, 30, 40))
    return img


def png(img):
    out = io.BytesIO()
    img.save(out, "PNG")
    return out.getvalue()


def jpeg(img):
    out = io.BytesIO()
    img.convert("RGB").save(out, "JPEG", quality=88)
    return out.getvalue()
