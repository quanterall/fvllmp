#!/usr/bin/env python3
"""Render a small synthetic invoice as a PNG on stdout (base64).

A 1x1 pixel proves the request reached a model. It does not prove the
model can READ, which is the whole point of this service — so the smoke
test uses a real document with known values (total 1,284.50 EUR, invoice
FV-2026-0917) that the answer can be checked against automatically.
Generated rather than committed as a binary so it stays diffable, and so
the expected values live next to the thing that draws them.
"""
import base64, io, sys
from PIL import Image, ImageDraw, ImageFont

W, H = 900, 620
SERIF = "/usr/share/fonts/truetype/dejavu/DejaVuSerif-Bold.ttf"
SANS = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"
MONO = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"

def font(path, size):
    try:
        return ImageFont.truetype(path, size)
    except OSError:
        return ImageFont.load_default()

img = Image.new("RGB", (W, H), "white")
d = ImageDraw.Draw(img)

d.text((40, 34), "INVOICE", font=font(SERIF, 34), fill="black")
d.text((40, 84), "Nikola Tesla Instruments OOD", font=font(SANS, 17), fill="black")
d.text((40, 108), "Sofia, Bulgaria  ·  VAT BG203847561", font=font(SANS, 14), fill="#444444")

d.text((600, 40), "Invoice no.", font=font(SANS, 13), fill="#444444")
d.text((600, 58), "FV-2026-0917", font=font(MONO, 17), fill="black")
d.text((600, 90), "Date", font=font(SANS, 13), fill="#444444")
d.text((600, 108), "2026-09-14", font=font(MONO, 17), fill="black")

d.line((40, 150, W - 40, 150), fill="black", width=2)
hdr = font(SANS, 14)
d.text((40, 162), "Description", font=hdr, fill="#444444")
d.text((520, 162), "Qty", font=hdr, fill="#444444")
d.text((600, 162), "Unit", font=hdr, fill="#444444")
d.text((740, 162), "Amount", font=hdr, fill="#444444")
d.line((40, 186, W - 40, 186), fill="#999999", width=1)

rows = [
    ("Pressure transducer PT-400", "4", "112.00", "448.00"),
    ("Thermocouple type K, 2m", "10", "23.50", "235.00"),
    ("Sight glass DN80", "2", "168.75", "337.50"),
    ("Calibration service", "1", "50.00", "50.00"),
]
y = 200
body, num = font(SANS, 15), font(MONO, 15)
for desc, qty, unit, amt in rows:
    d.text((40, y), desc, font=body, fill="black")
    d.text((520, y), qty, font=num, fill="black")
    d.text((600, y), unit, font=num, fill="black")
    d.text((740, y), amt, font=num, fill="black")
    y += 30

d.line((520, y + 10, W - 40, y + 10), fill="#999999", width=1)
d.text((600, y + 24), "Subtotal", font=body, fill="#444444")
d.text((740, y + 24), "1070.50", font=num, fill="black")
d.text((600, y + 52), "VAT 20%", font=body, fill="#444444")
d.text((740, y + 52), "214.00", font=num, fill="black")
d.line((520, y + 82, W - 40, y + 82), fill="black", width=2)
d.text((600, y + 94), "TOTAL EUR", font=font(SANS, 16), fill="black")
d.text((740, y + 94), "1284.50", font=font(MONO, 17), fill="black")

buf = io.BytesIO()
img.save(buf, format="PNG")
sys.stdout.write(base64.b64encode(buf.getvalue()).decode())
