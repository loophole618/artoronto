"""The SNAP floor mark: a picture ARKit can find, so every phone knows where it stands relative to the same spot.

    py tools/make_snap_marker.py      -> ios/HelloAR/snap-marker.png (what the app looks for) and tools/snap-marker.pdf (print it)

Print the PDF on Letter at 100 % ("actual size", not "fit"): the square must measure 180 mm, or every distance is wrong.
Seeded: running it again gives the same picture. Change the picture and the app needs a new build.
"""
import math, pathlib, random
from PIL import Image, ImageDraw, ImageFont, JpegImagePlugin  # noqa: F401 (the PDF writer needs JPEG registered)

HERE = pathlib.Path(__file__).resolve().parent
MM, DPI, N = 180, 300, 1024
rng = random.Random(1887)           # Muybridge, Animal Locomotion

big = Image.new("L", (N * 2, N * 2), 235)
d = ImageDraw.Draw(big)
for k in range(230):                # hard corners, every size, nothing repeated: what a feature detector wants
    s = (300 * (1 - k / 230) + 34) * rng.uniform(.7, 1.3)
    x, y = rng.uniform(0, 2 * N), rng.uniform(0, 2 * N)
    n = rng.choice((3, 4, 5)); a0 = rng.uniform(0, 6.283)

    pts = [(x + s * rng.uniform(.5, 1) * math.cos(a0 + 6.283 * i / n), y + s * rng.uniform(.5, 1) * math.sin(a0 + 6.283 * i / n)) for i in range(n)]
    d.polygon(pts, fill=rng.choice((0, 25, 70, 130, 190, 255)))
d.rectangle([0, 0, 2 * N - 1, 2 * N - 1], outline=0, width=16)
mark = big.resize((N, N), Image.LANCZOS)
mark.convert("RGB").save(HERE.parent / "ios" / "HelloAR" / "snap-marker.png")

px = round(MM / 25.4 * DPI)
page = Image.new("L", (round(8.5 * DPI), 11 * DPI), 255)
x0, y0 = (page.width - px) // 2, 420
page.paste(big.resize((px, px), Image.LANCZOS), (x0, y0))
d = ImageDraw.Draw(page)
f = lambda s: ImageFont.load_default(size=s)
d.text((page.width / 2, 250), "SNAP floor mark", font=f(90), fill=0, anchor="mm")
y = y0 + px + 130
d.line([(x0, y), (x0 + px, y)], fill=0, width=6)
for x in (x0, x0 + px):
    d.line([(x, y - 30), (x, y + 30)], fill=0, width=6)
d.text((page.width / 2, y + 80), "This line must measure 180 mm. If not, print again at 100 %.", font=f(48), fill=0, anchor="mm")
d.text((page.width / 2, y + 170), "Lay flat where the person will stand. Show it to each phone, then stand on the spot.", font=f(44), fill=0, anchor="mm")
page.save(HERE / "snap-marker.pdf", resolution=DPI)
print("wrote the mark and the page")
