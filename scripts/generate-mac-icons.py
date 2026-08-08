from pathlib import Path
import shutil
import subprocess
import sys

from PIL import Image, ImageDraw, ImageFilter


root = Path(__file__).resolve().parent.parent
source = Path(sys.argv[1])
assets = root / "app" / "assets"
assets.mkdir(parents=True, exist_ok=True)

image = Image.open(source).convert("RGB")
side = min(image.size)
left = (image.width - side) // 2
top = (image.height - side) // 2
square = image.crop((left, top, left + side, top + side))

# Rebuild the supplied artwork as a real macOS icon: crop tightly to the main
# tile, remove the outer white canvas, and provide transparent rounded corners.
tile_size = int(side * 0.77)
tile_left = int(side * 0.115)
tile_top = int(side * 0.105)
tile = square.crop((tile_left, tile_top, tile_left + tile_size, tile_top + tile_size)).resize((1024, 1024), Image.Resampling.LANCZOS).convert("RGBA")
mask = Image.new("L", (1024, 1024), 0)
ImageDraw.Draw(mask).rounded_rectangle((1, 1, 1022, 1022), radius=218, fill=255)
mask = mask.filter(ImageFilter.GaussianBlur(0.65))
app_icon = Image.new("RGBA", (1024, 1024), (0, 0, 0, 0))
app_icon.paste(tile, (0, 0), mask)
app_icon.save(assets / "mac-mcp-app.png")

# Extract only the center mark. AppKit treats this monochrome alpha image as a menu-bar template.
glyph = square.crop((int(side * 0.22), int(side * 0.20), int(side * 0.78), int(side * 0.76))).resize((512, 512), Image.Resampling.LANCZOS)
pixels = glyph.load()
mask = Image.new("L", glyph.size, 0)
mask_pixels = mask.load()
for y in range(glyph.height):
    for x in range(glyph.width):
        r, g, b = pixels[x, y]
        luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        saturation = max(r, g, b) - min(r, g, b)
        dark_alpha = max(0, min(255, int((215 - luminance) * 4.2)))
        blue_alpha = max(0, min(255, int((b - min(r, g)) * 5.2))) if saturation > 18 else 0
        mask_pixels[x, y] = max(dark_alpha, blue_alpha)
mask = mask.filter(ImageFilter.GaussianBlur(0.55))
template = Image.new("RGBA", glyph.size, (0, 0, 0, 0))
template.putalpha(mask)
bbox = template.getbbox()
if bbox:
    template = template.crop(bbox)

# Keep a full-color transparent variant for the in-app brand mark.
brand = glyph.copy().convert("RGBA")
brand.putalpha(mask)
brand_bbox = brand.getbbox()
if brand_bbox:
    brand = brand.crop(brand_bbox)
brand_canvas = Image.new("RGBA", (512, 512), (0, 0, 0, 0))
brand.thumbnail((430, 430), Image.Resampling.LANCZOS)
brand_canvas.alpha_composite(brand, ((512 - brand.width) // 2, (512 - brand.height) // 2))
brand_canvas.save(assets / "brand-mark.png")

canvas = Image.new("RGBA", (72, 72), (0, 0, 0, 0))
template.thumbnail((58, 58), Image.Resampling.LANCZOS)
canvas.alpha_composite(template, ((72 - template.width) // 2, (72 - template.height) // 2))
canvas.save(assets / "menubar-template.png")

iconset = assets / "mac-mcp.iconset"
if iconset.exists():
    shutil.rmtree(iconset)
iconset.mkdir()
for points in (16, 32, 128, 256, 512):
    for scale in (1, 2):
        pixels = points * scale
        name = f"icon_{points}x{points}{'@2x' if scale == 2 else ''}.png"
        app_icon.resize((pixels, pixels), Image.Resampling.LANCZOS).save(iconset / name)
subprocess.run(["iconutil", "-c", "icns", str(iconset), "-o", str(assets / "mac-mcp.icns")], check=True)
print(assets / "mac-mcp.icns")
print(assets / "brand-mark.png")
print(assets / "menubar-template.png")
