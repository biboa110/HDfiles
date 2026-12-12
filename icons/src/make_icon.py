# Draws the HD Files icon: a teal folder with an HD monogram on charcoal.
# Run with any Python that has Pillow:
#   python3 icons/src/make_icon.py
import os
from PIL import Image, ImageDraw, ImageFont, ImageFilter

HERE = os.path.dirname(os.path.abspath(__file__))
ICONS = os.path.dirname(HERE)
S = 4096                      # supersampled canvas
OUT = 1024

def lerp(a, b, t):
    return tuple(int(round(a[i] + (b[i] - a[i]) * t)) for i in range(3))

def background(size, top, bottom):
    img = Image.new("RGB", (size, size), bottom)
    d = ImageDraw.Draw(img)
    for y in range(size):
        d.line([(0, y), (size, y)], fill=lerp(top, bottom, y / (size - 1)))
    return img

def vertical_gradient(size, top, bottom):
    g = Image.new("RGB", (1, size))
    d = ImageDraw.Draw(g)
    for y in range(size):
        d.point((0, y), fill=lerp(top, bottom, y / (size - 1)))
    return g.resize((size, size))

def folder_gradient(size, top, bottom):
    g = vertical_gradient(size, top, bottom)
    mask = Image.new("L", (size, size), 0)
    d = ImageDraw.Draw(mask)
    s = size / 1024.0
    d.rounded_rectangle([150 * s, 296 * s, 610 * s, 440 * s], radius=48 * s, fill=255)   # tab
    d.rounded_rectangle([150 * s, 372 * s, 874 * s, 806 * s], radius=96 * s, fill=255)   # body
    out = Image.new("RGB", (size, size))
    out.paste(g, (0, 0), mask)
    return out, mask

def draw(size, bg_top, bg_bottom, teal_top, teal_bottom, glyph, rule):
    s = size / 1024.0
    img = background(size, bg_top, bg_bottom)
    grad, mask = folder_gradient(size, teal_top, teal_bottom)

    # Soft shadow under the folder.
    shadow = Image.new("L", (size, size), 0)
    ImageDraw.Draw(shadow).rounded_rectangle(
        [150 * s, 380 * s, 874 * s, 830 * s], radius=100 * s, fill=90)
    shadow = shadow.filter(ImageFilter.GaussianBlur(28 * s))
    img.paste((0, 0, 0), (0, 0), shadow)

    img.paste(grad, (0, 0), mask)

    d = ImageDraw.Draw(img)
    # Monogram.
    font_path = "/System/Library/Fonts/Supplemental/Arial Bold.ttf"
    font = ImageFont.truetype(font_path, int(300 * s))
    text = "HD"
    box = d.textbbox((0, 0), text, font=font)
    tw, th = box[2] - box[0], box[3] - box[1]
    d.text(((size - tw) / 2 - box[0], 566 * s - th / 2 - box[1]), text, font=font, fill=glyph)

    # Amber rule under the monogram.
    d.rounded_rectangle([(size - 260 * s) / 2, 742 * s, (size + 260 * s) / 2, 766 * s],
                        radius=12 * s, fill=rule)
    return img

img = draw(S, (22, 25, 30), (8, 9, 11), (63, 201, 164), (12, 96, 82), (244, 246, 243), (232, 160, 92))
img.resize((OUT, OUT), Image.LANCZOS).save(os.path.join(ICONS, "AppIcon1024.png"))

dark = draw(S, (10, 11, 13), (2, 3, 4), (86, 226, 188), (14, 110, 94), (248, 250, 247), (240, 176, 112))
dark.resize((OUT, OUT), Image.LANCZOS).save(os.path.join(ICONS, "AppIcon1024-dark.png"))

tinted = draw(S, (0, 0, 0), (0, 0, 0), (150, 150, 150), (80, 80, 80), (255, 255, 255), (190, 190, 190))
tinted.resize((OUT, OUT), Image.LANCZOS).convert("L").save(os.path.join(ICONS, "AppIcon1024-tinted.png"))
print("wrote icons/AppIcon1024{,-dark,-tinted}.png")
