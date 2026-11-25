#!/usr/bin/env python3
"""Generate the approved Ledge v2 icons (concentric cream rail / charcoal plate).

Source: user-supplied icon-source.png. Only the cream rail is reshaped. The fox
retains its source colors/position. Menu template derives from the same source.
Requires Pillow and macOS iconutil (for macOS exports only).
Usage: python3 macOS/scripts/make-icons.py [--only macos|windows]
Frozen review reference: design/icon-20260911/kit-v2 (not a runtime dependency).
"""
import argparse
import io
import math
import shutil
import struct
import subprocess
import tempfile
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter

REPO = Path(__file__).resolve().parents[2]
SOURCE = Path(__file__).resolve().with_name('icon-source.png')
MACOS_RESOURCES = REPO / 'macOS/Resources'
WINDOWS_ASSETS = REPO / 'Windows/Assets'
SIZE = 1024
PLATE = (100, 100, 924, 924)
RADIUS = 185.4
RAIL_INSET = 40
RAIL = (140, 140, 320, 884)
RAIL_LEFT_RADIUS = RADIUS - RAIL_INSET
RAIL_RIGHT_RADIUS = 24
PLATE_COLOR = '#25282E'
RESAMPLE = Image.Resampling.LANCZOS
ICO_SIZES = (16, 20, 24, 32, 40, 48, 64, 96, 128, 256)
ICONSET = [(16, 'icon_16x16.png'), (32, 'icon_16x16@2x.png'),
           (32, 'icon_32x32.png'), (64, 'icon_32x32@2x.png'),
           (128, 'icon_128x128.png'), (256, 'icon_128x128@2x.png'),
           (256, 'icon_256x256.png'), (512, 'icon_256x256@2x.png'),
           (512, 'icon_512x512.png'), (1024, 'icon_512x512@2x.png')]


def scaled(image, size):
    # Premultiplied alpha avoids dark/color halos when resizing transparent art.
    return image.convert('RGBa').resize(size, RESAMPLE).convert('RGBA')


def load_art():
    image = Image.open(SOURCE).convert('RGBA')
    # Ignore near-transparent stray pixels for bounds only. Preserve source RGBA.
    bounds = image.getchannel('A').point(lambda a: 255 if a >= 40 else 0).getbbox()
    if bounds is None:
        raise ValueError('Source artwork is empty')
    return image.crop(bounds), bounds


def plate_mask():
    scale = 4
    mask = Image.new('L', (SIZE * scale, SIZE * scale))
    draw = ImageDraw.Draw(mask)
    x0, y0, x1, y1 = PLATE
    draw.rounded_rectangle((x0 * scale, y0 * scale, x1 * scale - 1, y1 * scale - 1),
                           radius=RADIUS * scale, fill=255)
    return mask.resize((SIZE, SIZE), RESAMPLE)


def rail_mask():
    """The two outer-facing corners share centers with the plate corners."""
    x0, y0, x1, y1 = RAIL
    left, right = RAIL_LEFT_RADIUS, RAIL_RIGHT_RADIUS
    arcs = ((x1 - right, y0 + right, right, -90, 0),
            (x1 - right, y1 - right, right, 0, 90),
            (x0 + left, y1 - left, left, 90, 180),
            (x0 + left, y0 + left, left, 180, 270))
    points = []
    for cx, cy, radius, begin, end in arcs:
        for step in range(97):
            angle = math.radians(begin + (end - begin) * step / 96)
            points.append(((cx + radius * math.cos(angle)) * 4,
                           (cy + radius * math.sin(angle)) * 4))
    mask = Image.new('L', (SIZE * 4, SIZE * 4))
    ImageDraw.Draw(mask).polygon(points, fill=255)
    return mask.resize((SIZE, SIZE), RESAMPLE)


def fox_without_bar(art, bounds):
    """Remove only the old rail, preserving source fox/paws including shadows.

    Coordinates are specific to the supplied original. The two local rectangles
    retain the paw overhang and its source shading, not a redrawn approximation.
    """
    x0, y0, _, _ = bounds
    keep = Image.new('L', art.size)
    draw = ImageDraw.Draw(keep)
    for top, bottom in ((322, 551), (780, 1028)):
        draw.rectangle((295 - x0, top - y0, art.width, bottom - y0), fill=255)
    # Feather only the cream-to-cream overlap outside the paws; a hard rectangular
    # cut would expose the small color difference between old and extended rail.
    keep = keep.filter(ImageFilter.GaussianBlur(6))
    ImageDraw.Draw(keep).rectangle((369 - x0, 0, art.width, art.height), fill=255)
    result = art.copy()
    result.putalpha(ImageChops.multiply(art.getchannel('A'), keep))
    return result


def render_master(art, color):
    plate = Image.new('RGBA', (SIZE, SIZE), color)
    plate.putalpha(plate_mask())
    factor = min(730 / art.width, 744 / art.height)
    fitted_size = (round(art.width * factor), round(art.height * factor))
    position = ((SIZE - fitted_size[0]) // 2, (SIZE - fitted_size[1]) // 2)
    _, bounds = load_art()
    original = Image.open(SOURCE).convert('RGBA')
    rail = Image.new('RGBA', (SIZE, SIZE))
    draw = ImageDraw.Draw(rail)
    # Sample an unobstructed central column of the original cream bar. This
    # preserves its warm color while avoiding its previous capsule border.
    for y in range(SIZE):
        source_y = max(125, min(1140, round(bounds[1] + (y - position[1]) / factor)))
        draw.line((0, y, SIZE - 1, y), fill=original.getpixel((230, source_y))[:3] + (255,))
    rail.putalpha(rail_mask())
    plate.alpha_composite(rail)
    fox = scaled(fox_without_bar(art, bounds), fitted_size)
    plate.alpha_composite(fox, position)
    return plate, position, fitted_size


def dib_payload(image):
    """ICO 32-bit bottom-up BGRA DIB, followed by DWORD-padded AND rows."""
    w, h = image.size
    xor = image.tobytes('raw', 'BGRA', 0, -1)
    stride = ((w + 31) // 32) * 4
    mask = bytearray(stride * h)
    alpha = image.getchannel('A')
    for y in range(h):
        for x in range(w):
            if alpha.getpixel((x, h - 1 - y)) == 0:
                mask[y * stride + x // 8] |= 0x80 >> (x % 8)
    header = struct.pack('<IiiHHIIiiII', 40, w, h * 2, 1, 32, 0,
                         len(xor) + len(mask), 0, 0, 0, 0)
    return header + xor + mask


def write_ico(path):
    master = render_icon(SIZE)
    payloads = []
    for size in ICO_SIZES:
        image = scaled(master, (size, size))
        if size <= 64:
            data = dib_payload(image)
        else:
            buf = io.BytesIO()
            image.save(buf, format='PNG')
            data = buf.getvalue()
        payloads.append((size, data))
    offset = 6 + 16 * len(payloads)
    directory = bytearray(struct.pack('<HHH', 0, 1, len(payloads)))
    for size, data in payloads:
        directory.extend(struct.pack('<BBBBHHII', size % 256, size % 256,
                                     0, 0, 1, 32, len(data), offset))
        offset += len(data)
    path.write_bytes(directory + b''.join(data for _, data in payloads))


def _render_menu(art, size):
    """Derive the template from the actual fox silhouette and cream negative space.

    The pale vertical bar becomes solid. Orange/brown become solid; cream face
    and ear interiors become negative space. No unrelated geometric fox redraw.
    """
    mask = Image.new('L', art.size)
    pixels = art.load()
    target = mask.load()
    # Source bar occupies the left ~22% of the tight artwork bounding box.
    for y in range(art.height):
        for x in range(art.width):
            r, g, b, a = pixels[x, y]
            is_cream = r > 170 and g > 145 and b > 100 and r - g < 75
            target[x, y] = a if x < art.width * .22 or not is_cream else 0
    factor = (size - 2 * size / 18) / max(art.size)
    fitted = mask.resize((round(art.width * factor), round(art.height * factor)), RESAMPLE)
    alpha = Image.new('L', (size, size))
    alpha.paste(fitted, ((size - fitted.width) // 2, (size - fitted.height) // 2))
    icon = Image.new('RGBA', (size, size), (0, 0, 0, 0))
    icon.putalpha(alpha)
    return icon


def render_icon(px):
    art, _ = load_art()
    master, _, _ = render_master(art, PLATE_COLOR)
    return master if px == SIZE else scaled(master, (px, px))


def render_menu(px):
    art, _ = load_art()
    return _render_menu(art, px)


def write_icns(path):
    master = render_icon(SIZE)
    with tempfile.TemporaryDirectory(prefix='ledge-iconset-') as temporary:
        iconset = Path(temporary) / 'AppIcon.iconset'
        iconset.mkdir()
        for px, name in ICONSET:
            scaled(master, (px, px)).save(iconset / name)
        subprocess.run(['iconutil', '-c', 'icns', str(iconset), '-o', str(path)], check=True)


def install_asset(source, destination):
    """Replace one asset atomically; failure leaves the previous file intact."""
    mode = destination.stat().st_mode & 0o777 if destination.exists() else 0o644
    with tempfile.NamedTemporaryFile(dir=destination.parent,
                                     prefix=f'.{destination.name}-', delete=False) as handle:
        pending = Path(handle.name)
    try:
        shutil.copyfile(source, pending)
        pending.chmod(mode)
        pending.replace(destination)
    finally:
        pending.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--only', choices=('macos', 'windows'))
    args = parser.parse_args()
    # Finish generation before replacing any checked-in output. No builds,
    # signing, app restarts, or changes to source art happen in this script.
    with tempfile.TemporaryDirectory(prefix='ledge-icons-') as temporary:
        staging = Path(temporary)
        outputs = []
        if args.only != 'windows':
            write_icns(staging / 'AppIcon.icns')
            outputs.append((staging / 'AppIcon.icns', MACOS_RESOURCES / 'AppIcon.icns'))
            for px, name in ((18, 'menu.png'), (36, 'menu@2x.png')):
                render_menu(px).save(staging / name)
                outputs.append((staging / name, MACOS_RESOURCES / name))
        if args.only != 'macos':
            write_ico(staging / 'Ledge.ico')
            outputs.append((staging / 'Ledge.ico', WINDOWS_ASSETS / 'Ledge.ico'))
        for source, destination in outputs:
            destination.parent.mkdir(parents=True, exist_ok=True)
            install_asset(source, destination)
            print(destination.relative_to(REPO))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
