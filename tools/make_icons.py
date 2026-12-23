"""App icons and the Play feature graphic from the delivered artwork (candidate A).

Sources: assets/icon/src/icon_a_{full,fg,bg}.png (1024x1024) and
assets/play/feature_bg.png. Run with the server-agent venv python:
    python tools/make_icons.py
Writes the store icons (assets/icon), the iOS AppIcon, the Android launcher icons
(legacy, adaptive and monochrome) and assets/play/feature_1024x500.png.
"""
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "assets/icon/src"
RES = ROOT / "android/app/src/main/res"
FONT = "C:/Windows/Fonts/NotoSansKR-VF.ttf"
DENSITIES = {"mdpi": 1, "hdpi": 1.5, "xhdpi": 2, "xxhdpi": 3, "xxxhdpi": 4}
ADAPTIVE_XML = """<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@mipmap/ic_launcher_background" />
    <foreground android:drawable="@mipmap/ic_launcher_foreground" />
    <monochrome android:drawable="@mipmap/ic_launcher_monochrome" />
</adaptive-icon>
"""


def resize(im: Image.Image, size: int) -> Image.Image:
    return im.resize((size, size), Image.LANCZOS)


def rounded(im: Image.Image, size: int, radius: float = 0.2) -> Image.Image:
    """The icon at `size` px with rounded-square, anti-aliased transparent corners."""
    big = Image.new("L", (size * 4, size * 4), 0)
    ImageDraw.Draw(big).rounded_rectangle(
        (0, 0, size * 4 - 1, size * 4 - 1), size * 4 * radius, fill=255)
    out = resize(im, size).convert("RGBA")
    out.putalpha(resize(big, size))
    return out


def silhouette(fg: Image.Image) -> Image.Image:
    """White shape of the foreground for themed icons; the soft glow is cut off and a
    gap along the collar of icon_a parts the head from the handle."""
    alpha = fg.getchannel("A").point(lambda a: max(0, min(255, (a - 128) * 4 + 128)))
    ImageDraw.Draw(alpha).line([(420, 505), (596, 641)], fill=0, width=18)
    out = Image.new("RGBA", fg.size, (255, 255, 255, 0))
    out.putalpha(alpha)
    return out


def icons() -> None:
    full = Image.open(SRC / "icon_a_full.png").convert("RGB")
    fg = Image.open(SRC / "icon_a_fg.png").convert("RGBA")
    bg = Image.open(SRC / "icon_a_bg.png").convert("RGB")
    assert full.size == fg.size == bg.size == (1024, 1024)

    full.save(ROOT / "assets/icon/icon_1024.png")
    resize(full, 512).save(ROOT / "assets/icon/play_icon_512.png")
    full.save(ROOT / "ios/Runner/Assets.xcassets/AppIcon.appiconset/icon-1024.png")

    layers = {"foreground": fg, "background": bg, "monochrome": silhouette(fg)}
    for name, k in DENSITIES.items():
        out = RES / f"mipmap-{name}"
        rounded(full, int(48 * k)).save(out / "ic_launcher.png")
        for layer, im in layers.items():
            resize(im, int(108 * k)).save(out / f"ic_launcher_{layer}.png")
    anydpi = RES / "mipmap-anydpi-v26"
    anydpi.mkdir(exist_ok=True)
    (anydpi / "ic_launcher.xml").write_text(ADAPTIVE_XML, encoding="utf-8", newline="\n")


def feature() -> None:
    bg = Image.open(ROOT / "assets/play/feature_bg.png").convert("RGB")
    assert bg.size == (1024, 500)
    d = ImageDraw.Draw(bg)
    name = ImageFont.truetype(FONT, 100)
    name.set_variation_by_name("Black")
    sub = ImageFont.truetype(FONT, 37)
    sub.set_variation_by_name("Medium")
    lines = [("에코마이크", name, "white"), ("내 폰이 노래방 에코 마이크로", sub, (221, 214, 254))]
    boxes = [d.textbbox((0, 0), t, font=f) for t, f, _ in lines]
    icon, gap_icon, gap_text, x = 104, 34, 30, 70
    heights = [b[3] - b[1] for b in boxes]
    y = (500 - (icon + gap_icon + heights[0] + gap_text + heights[1])) // 2
    mark = rounded(Image.open(SRC / "icon_a_full.png"), icon, 0.23)
    bg.paste(mark, (x, y), mark)
    # A hairline keeps the dark icon apart from the dark ground.
    ring = Image.new("L", (icon * 4, icon * 4), 0)
    ImageDraw.Draw(ring).rounded_rectangle(
        (0, 0, icon * 4 - 1, icon * 4 - 1), icon * 4 * 0.23, outline=90, width=6)
    bg.paste((200, 170, 255), (x, y), ImageChops.multiply(resize(ring, icon), mark.getchannel("A")))
    y += icon + gap_icon
    for (text, font, fill), box, h in zip(lines, boxes, heights):
        assert x + box[2] < 614, f"{text} leaves the left 60%"
        d.text((x - box[0], y - box[1]), text, font=font, fill=fill)
        y += h + gap_text
    bg.save(ROOT / "assets/play/feature_1024x500.png")


if __name__ == "__main__":
    icons()
    feature()
    print("ok")
