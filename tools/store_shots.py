"""Framed and captioned store screenshots, five per store.

Inputs: raw app captures rendered by tools/store_raw_test.dart
(assets/screenshots/raw/play/*.png 1080x1940, raw/ios/*.png 1080x2267, the top
120 px status area blank; no MR on iOS yet), the backgrounds and the large
microphone in assets/screenshots/art. Run with the server-agent venv python:
    python tools/store_shots.py
Writes assets/play/phone_N_v104.png (1080x1920) and
assets/screenshots/ios69_N.png (1320x2868).
"""
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter, ImageFont

ROOT = Path(__file__).resolve().parent.parent
RAW = ROOT / "assets/screenshots/raw"
ART = ROOT / "assets/screenshots/art"
FONT = "C:/Windows/Fonts/NotoSansKR-VF.ttf"

VIOLET_PINK = ((0xA7, 0x8B, 0xFA), (0xF4, 0x72, 0xB6))
RED_PINK = ((0xFF, 0x4D, 0x5E), (0xFF, 0x72, 0xC0))
TEAL = ((0x2E, 0xE6, 0xD6), (0x9B, 0xF6, 0xE4))

# raw capture, background, gradient of line 2, line 1, line 2, sub line
SHOTS = [
    ("idle", "bg_1_echo", VIOLET_PINK,
     "이어폰 끼고 MR 틀고", "노래하면 노래방 에코!", "내 폰이 노래방 마이크로"),
    ("recording", "bg_2_record", RED_PINK,
     "효과 그대로", "내 노래를 녹음", "다시 듣고, 공유하고"),
    ("autotune", "bg_3_autotune", TEAL,
     "누르는 동안만", "오토튠 ON", "손끝으로 켜는 음정 보정"),
    ("styles", "bg_5_styles", VIOLET_PINK,
     "노래방부터 콘서트홀까지", "에코를 골라 부르기", "길이, 반복, 리버브도 내 맘대로"),
    ("recordings", "bg_4_library", VIOLET_PINK,
     "녹음은 내 폰에만", "안전하게 저장", "서버로 보내지 않습니다"),
]
IOS_SHOTS = [
    (*SHOTS[0][:3], "이어폰 끼고 부르면", "여기가 노래방!", SHOTS[0][5]),
    *SHOTS[1:],
]

# Per store, in canvas px. crop: background rows cut off the top after scaling.
# mic_shot: phone width and left edge of shot 1, which leaves room for the mic;
# mic: its width, left edge and top.
PLAY = dict(size=(1080, 1920), crop=128, text_y=(122, 234, 346), phone_top=440,
            bottom=36, mic_shot=(748, 284), mic=(372, -22, 1500))
IOS = dict(size=(1320, 2868), crop=0, text_y=(218, 362, 500), phone_top=622,
           bottom=62, mic_shot=(964, 306), mic=(474, -34, 2236))


def font(size: int, weight: str) -> ImageFont.FreeTypeFont:
    f = ImageFont.truetype(FONT, size)
    f.set_variation_by_name(weight)
    return f


def background(name: str, W: int, H: int, crop: int) -> Image.Image:
    """The art scaled to cover the canvas, the edge of its calm top zone blended."""
    art = Image.open(ART / f"{name}.png").convert("RGB")
    # The glow starts on a near straight line around y 650: fade it in over a
    # longer run, keeping the thin bright lines as they are.
    y0, y1 = 610, 880
    calm = art.crop((0, 540, art.width, y0)).resize((1, 1), Image.BOX).getpixel((0, 0))
    ramp = Image.new("L", (1, art.height), 255)
    for y in range(y1):
        t = max(0.0, (y - y0) / (y1 - y0))
        ramp.putpixel((0, y), int(255 * t * t * (3 - 2 * t)))
    bright = art.convert("L").point(lambda v: max(0, min(255, (v - 45) * 4)))
    mask = ImageChops.lighter(ramp.resize(art.size), bright)
    art = Image.composite(art, Image.new("RGB", art.size, calm), mask)
    k = max(W / art.width, H / art.height)
    art = art.resize((round(art.width * k), round(art.height * k)), Image.LANCZOS)
    x = (art.width - W) // 2
    y = min(crop, art.height - H)
    return art.crop((x, y, x + W, y + H))


def rounded_mask(size: tuple, box: tuple, radius: int) -> Image.Image:
    """An anti-aliased rounded rectangle."""
    big = Image.new("L", (size[0] * 2, size[1] * 2), 0)
    ImageDraw.Draw(big).rounded_rectangle(
        [v * 2 for v in box], radius * 2, fill=255)
    return big.resize(size, Image.LANCZOS)


def gradient(size: tuple, stops: list) -> Image.Image:
    """Left to right through the colours in `stops`."""
    row = Image.new("RGB", (len(stops), 1))
    row.putdata(stops)
    # Resize maps pixel centres: cut the flat half pixel off both ends.
    return row.resize(size, Image.BILINEAR, box=(0.5, 0, len(stops) - 0.5, 1))


def phone(raw: Path, ios: bool) -> Image.Image:
    """The capture in a slim dark frame, at the capture's own resolution."""
    screen = Image.open(raw).convert("RGB")
    w, h = screen.size
    side, edge, bezel = 8, 7, 22  # button overhang, metal rim, black border
    pad = side + edge + bezel
    size = (w + 2 * pad, h + 2 * pad)
    r = 132 if ios else 88  # screen corner radius
    out = Image.new("RGBA", size, (0, 0, 0, 0))

    def layer(fill, box, radius):
        im = fill if isinstance(fill, Image.Image) else Image.new("RGB", size, fill)
        out.paste(im, (0, 0), rounded_mask(size, box, radius))

    metal = gradient(size, [(178, 168, 205), (82, 74, 104), (60, 54, 78),
                            (82, 74, 104), (164, 150, 196)])
    W, H = size
    for box in ([0, 430, side + 12, 560], [0, 600, side + 12, 730],
                [W - side - 12, 520, W, 750]):  # side buttons
        layer((108, 98, 136), box, 6)
    layer(metal, (side, side, W - side, H - side), r + bezel + edge)
    layer((24, 20, 34), (side + 3, side + 3, W - side - 3, H - side - 3),
          r + bezel + edge - 3)
    layer((4, 3, 8), (side + edge, side + edge, W - side - edge, H - side - edge),
          r + bezel)
    glass = Image.new("RGB", size)
    glass.paste(screen, (pad, pad))
    layer(glass, (pad, pad, pad + w, pad + h), r)
    cx = W // 2
    if ios:  # dynamic island, in the blank status area
        layer((0, 0, 0), (cx - 164, pad + 26, cx + 164, pad + 120), 47)
        layer((16, 16, 30), (cx + 96, pad + 55, cx + 132, pad + 91), 18)
    else:  # punch-hole camera
        layer((0, 0, 0), (cx - 25, pad + 35, cx + 25, pad + 85), 25)
        layer((22, 24, 44), (cx - 9, pad + 51, cx + 9, pad + 69), 9)
    return out


def place_phone(canvas: Image.Image, device: Image.Image, x: int, y: int,
                width: int, glow: tuple) -> None:
    height = round(device.height * width / device.width)
    device = device.resize((width, height), Image.LANCZOS)
    W, H = canvas.size
    k = W / 1080
    body = Image.new("L", (W, H), 0)
    body.paste(device.getchannel("A"), (x, y))
    for colour, blur, strength, dy in (
            (glow, 70 * k, 0.75, 0),        # wide coloured halo
            (glow, 20 * k, 0.45, 0),        # tight rim light
            ((0, 0, 0), 26 * k, 0.55, 22)):  # drop shadow
        soft = body.filter(ImageFilter.GaussianBlur(blur))
        soft = soft.point(lambda a: int(a * strength))
        canvas.paste(colour, (0, int(dy * k)), soft)
    canvas.paste(device, (x, y), device)


def place_mic(canvas: Image.Image, width: int, x: int, y: int) -> None:
    mic = Image.open(ART / "mic_large.png").convert("RGBA")
    mic = mic.crop(mic.getchannel("A").getbbox())
    mic = mic.resize((width, round(mic.height * width / mic.width)), Image.LANCZOS)
    shadow = Image.new("L", canvas.size, 0)
    shadow.paste(mic.getchannel("A"), (x + 14, y + 10))
    shadow = shadow.filter(ImageFilter.GaussianBlur(24))
    canvas.paste((0, 0, 0), (0, 0), shadow.point(lambda a: int(a * 0.7)))
    canvas.paste(mic, (x, y), mic)


def caption(canvas: Image.Image, text_y: tuple, colours: tuple,
            l1: str, l2: str, sub: str) -> None:
    W = canvas.width
    k = W / 1080
    d = ImageDraw.Draw(canvas)

    def fit(text: str, size: float, weight: str) -> ImageFont.FreeTypeFont:
        f = font(int(size * k), weight)
        room = W - 112 * k
        width = d.textlength(text, font=f)
        return f if width <= room else font(int(f.size * room / width), weight)

    d.text((W / 2, text_y[0]), l1, font=fit(l1, 80, "Bold"), fill="white",
           anchor="mm")
    big = fit(l2, 118, "Black")
    mask = Image.new("L", canvas.size, 0)
    ImageDraw.Draw(mask).text((W / 2, text_y[1]), l2, font=big, fill=255,
                              anchor="mm")
    box = mask.getbbox()
    assert box[0] > 0 and box[2] < W, f"{l2} is clipped"
    fill = gradient((box[2] - box[0], box[3] - box[1]), list(colours))
    canvas.paste(fill, box[:2], mask.crop(box))
    d.text((W / 2, text_y[2]), sub, font=fit(sub, 42, "Medium"),
           fill=(214, 207, 232), anchor="mm")


def render(n: int, shot: tuple, store: str, cfg: dict) -> Image.Image:
    raw, bg, colours, l1, l2, sub = shot
    W, H = cfg["size"]
    canvas = background(bg, W, H, cfg["crop"])
    device = phone(RAW / store / f"{raw}.png", store == "ios")
    # The whole phone shows: the record, start and autotune buttons stay visible.
    top = cfg["phone_top"]
    height = H - top - cfg["bottom"]
    width = round(device.width * height / device.height)
    x = (W - width) // 2
    if n == 1:
        width, x = cfg["mic_shot"]
        height = round(device.height * width / device.width)
        top += (H - top - cfg["bottom"] - height) // 2
    assert x >= 0 and x + width <= W and top + height <= H, f"{store} {n}: phone cut"
    place_phone(canvas, device, x, top, width, colours[0])
    if n == 1:
        place_mic(canvas, *cfg["mic"])
    caption(canvas, cfg["text_y"], colours, l1, l2, sub)
    return canvas


def main() -> None:
    for n, shot in enumerate(SHOTS, 1):
        render(n, shot, "play", PLAY).save(ROOT / f"assets/play/phone_{n}_v104.png")
    for n, shot in enumerate(IOS_SHOTS, 1):
        render(n, shot, "ios", IOS).save(ROOT / f"assets/screenshots/ios69_{n}.png")
    print("ok")


if __name__ == "__main__":
    main()
