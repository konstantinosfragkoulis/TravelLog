#!/usr/bin/env python3
"""Stylized (non-photographic) Earth textures for the Stats globe.

Draws every mip level on its own from Natural Earth vectors (public domain),
so each level gets the border detail and line weight that suit it instead of
a blurred copy of the 8K level:

    8192, 4096  Natural Earth 1:10m
    2048        1:50m
    1024, 512   1:110m
    256 ... 1   box-filtered from 512

Neutral land and sea in two tones and the lakes. With --lines, also the
coastlines and every land border; the app draws those itself as crisp
lines (and the visited countries in its accent colour), so its textures
are the fills alone.

    stylized_textures.py NE_DIR OUT_DIR [--styles a,b] [--levels 8192,...]
                         [--lines] [--previews] [--countries NE_ADMIN0_SHP]
"""
import argparse
import math
import os

import numpy as np
import shapefile
from PIL import Image, ImageDraw, ImageFilter

Image.MAX_IMAGE_PIXELS = None

# name: appearance, colours, coastal halo (ocean darkening near land).
STYLES = {
    "paper": dict(appearance="light", ocean="#D9DDE2", land="#F8F7F4", coast="#AEB5BE", border="#B9B4AC",
                  halo=("#C9CED5", 0.55)),
    "slate": dict(appearance="light", ocean="#C7CCD3", land="#F1F1EF", coast="#9AA1AA", border="#A7A9AD",
                  halo=None),
    "ink": dict(appearance="dark", ocean="#0B0D11", land="#252930", coast="#3C434D", border="#4A515B",
                halo=("#14181E", 0.6)),
    "graphite": dict(appearance="dark", ocean="#15171B", land="#33363C", coast="#4A4E55", border="#5A5F67",
                     halo=None),
}

# level width: (Natural Earth scale, supersampling, border px, coast px)
LEVELS = {
    8192: ("10m", 2, 1.5, 1.0),
    4096: ("10m", 4, 1.3, 1.0),
    2048: ("50m", 4, 1.2, 0.9),
    1024: ("110m", 4, 1.1, 0.8),
    512: ("110m", 4, 1.0, 0.7),
}

ACCENT = {"light": (0x2F, 0x4B, 0xE0), "dark": (0x6E, 0x8B, 0xFF)}


def rgb(hex_colour):
    h = hex_colour.lstrip("#")
    return tuple(int(h[i:i + 2], 16) for i in (0, 2, 4))


def read_parts(path):
    """Every part of every shape as a list of (lon, lat)."""
    reader = shapefile.Reader(path)
    parts = []
    for shape in reader.iterShapes():
        points = shape.points
        starts = list(shape.parts) + [len(points)]
        for a, b in zip(starts, starts[1:]):
            if b - a >= 2:
                parts.append(points[a:b])
    return parts


def signed_area(ring):
    s = 0.0
    for (x1, y1), (x2, y2) in zip(ring, ring[1:] + ring[:1]):
        s += x1 * y2 - x2 * y1
    return s / 2


class Layers:
    def __init__(self, ne_dir, scale):
        def shp(name):
            return os.path.join(ne_dir, f"ne_{scale}_{name}", f"ne_{scale}_{name}.shp")
        self.land = read_parts(shp("land"))
        self.lakes = read_parts(shp("lakes"))
        self.coast = read_parts(shp("coastline"))
        self.borders = read_parts(shp("admin_0_boundary_lines_land"))


def project(part, width, height):
    return [((lon + 180.0) / 360.0 * width, (90.0 - lat) / 180.0 * height) for lon, lat in part]


def draw_rings(draw, rings, width, height, outer, inner, min_px):
    """Shapefile rings: clockwise exteriors in `outer`, holes in `inner`."""
    exteriors, holes = [], []
    for ring in rings:
        xy = project(ring, width, height)
        xs = [p[0] for p in xy]
        ys = [p[1] for p in xy]
        if max(xs) - min(xs) < min_px and max(ys) - min(ys) < min_px:
            continue
        (exteriors if signed_area(ring) < 0 else holes).append(xy)
    for xy in exteriors:
        draw.polygon(xy, fill=outer)
    for xy in holes:
        draw.polygon(xy, fill=inner)


def draw_lines(draw, parts, width, height, colour, line_width):
    for part in parts:
        draw.line(project(part, width, height), fill=colour, width=line_width, joint="curve")


def render_level(layers, style, level, lines):
    scale, ss, border_px, coast_px = LEVELS[level]
    w, h = level * ss, level // 2 * ss
    ocean, land = rgb(style["ocean"]), rgb(style["land"])

    # Land mask first (for the halo), then colour.
    mask = Image.new("L", (w, h), 0)
    md = ImageDraw.Draw(mask)
    draw_rings(md, layers.land, w, h, 255, 0, min_px=1.5 * ss)
    draw_rings(md, layers.lakes, w, h, 0, 255, min_px=2.0 * ss)

    if style["halo"]:
        halo_colour, strength = style["halo"]
        radius = max(level / 700.0, 1.0) * ss
        # Blur a smaller copy: same look, far faster.
        small = mask.resize((w // ss // 2, h // ss // 2), Image.BOX)
        near = small.filter(ImageFilter.GaussianBlur(radius / ss / 2)).resize((w, h), Image.BILINEAR)
        t = np.asarray(near, dtype=np.float32)[..., None] / 255.0 * strength
        base = (np.array(ocean, np.float32) * (1 - t) + np.array(rgb(halo_colour), np.float32) * t)
        image = Image.fromarray(base.astype(np.uint8), "RGB")
    else:
        image = Image.new("RGB", (w, h), ocean)

    image.paste(Image.new("RGB", (w, h), land), (0, 0), mask)
    if lines:
        draw = ImageDraw.Draw(image)
        draw_lines(draw, layers.coast, w, h, rgb(style["coast"]), max(1, round(coast_px * ss)))
        draw_lines(draw, layers.borders, w, h, rgb(style["border"]), max(1, round(border_px * ss)))
    return image.resize((level, level // 2), Image.BOX) if ss > 1 else image


# --- previews ---------------------------------------------------------------

def orthographic(texture, lon0, lat0, size, zoom=1.0, background=(0, 0, 0)):
    """The texture on a sphere seen from (lon0, lat0); zoom > 1 magnifies."""
    tex = np.asarray(texture)
    th, tw = tex.shape[:2]
    r = size / 2 * 0.94 * zoom
    yy, xx = np.mgrid[0:size, 0:size].astype(np.float64)
    x = (xx - size / 2) / r
    y = -(yy - size / 2) / r
    rho2 = x * x + y * y
    inside = rho2 <= 1
    z = np.sqrt(np.clip(1 - rho2, 0, 1))
    phi0, lam0 = math.radians(lat0), math.radians(lon0)
    lat = np.arcsin(np.clip(z * math.sin(phi0) + y * math.cos(phi0), -1, 1))
    lon = lam0 + np.arctan2(x, z * math.cos(phi0) - y * math.sin(phi0))
    u = ((np.degrees(lon) + 180) % 360) / 360 * (tw - 1)
    v = (90 - np.degrees(lat)) / 180 * (th - 1)
    sample = tex[v.astype(int).clip(0, th - 1), u.astype(int).clip(0, tw - 1)].astype(np.float32)
    shade = (0.82 + 0.18 * z)[..., None]  # the app's limb darkening, roughly
    out = np.where(inside[..., None], sample * shade, np.array(background, np.float32))
    return Image.fromarray(out.clip(0, 255).astype(np.uint8))


def visited_overlay(texture, countries_shp, codes, accent, level):
    """Tint and outline the sample visited countries the way the app does."""
    w, h = texture.size
    ss = 2
    mask = Image.new("L", (w * ss, h * ss), 0)
    md = ImageDraw.Draw(mask)
    reader = shapefile.Reader(countries_shp)
    fields = [f[0] for f in reader.fields[1:]]
    key = "ISO_A2_EH" if "ISO_A2_EH" in fields else "ISO_A2"
    outlines = []
    for rec, shape in zip(reader.iterRecords(), reader.iterShapes()):
        if rec[key] not in codes:
            continue
        points = shape.points
        starts = list(shape.parts) + [len(points)]
        for a, b in zip(starts, starts[1:]):
            xy = project(points[a:b], w * ss, h * ss)
            md.polygon(xy, fill=255)
            outlines.append(xy)
    mask = mask.resize((w, h), Image.BOX)
    tint = Image.new("RGB", (w, h), accent)
    out = Image.composite(tint, texture, mask.point(lambda m: int(m * 0.45)))
    line = Image.new("L", (w * ss, h * ss), 0)
    ld = ImageDraw.Draw(line)
    for xy in outlines:
        ld.line(xy + xy[:1], fill=255, width=max(2, round(level / 4096 * 2 * ss)), joint="curve")
    line = line.resize((w, h), Image.BOX)
    return Image.composite(Image.new("RGB", (w, h), accent), out, line)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("ne_dir")
    ap.add_argument("out_dir")
    ap.add_argument("--styles", default=",".join(STYLES))
    ap.add_argument("--levels", default=",".join(str(l) for l in LEVELS))
    ap.add_argument("--lines", action="store_true", help="bake coastlines and borders into the texture")
    ap.add_argument("--previews", action="store_true")
    ap.add_argument("--countries", help="Natural Earth admin-0 countries .shp for preview tinting")
    args = ap.parse_args()

    levels = [int(l) for l in args.levels.split(",")]
    cache = {}
    for name in args.styles.split(","):
        style = STYLES[name]
        out = os.path.join(args.out_dir, name)
        os.makedirs(out, exist_ok=True)
        rendered = {}
        for level in levels:
            scale = LEVELS[level][0]
            if scale not in cache:
                cache[scale] = Layers(args.ne_dir, scale)
            image = render_level(cache[scale], style, level, args.lines)
            image.save(os.path.join(out, f"L{level}.png"), optimize=False, compress_level=3)
            rendered[level] = image
            print(name, level, "done", flush=True)

        if not args.previews:
            continue
        pv = os.path.join(args.out_dir, "previews")
        os.makedirs(pv, exist_ok=True)
        bg = (242, 242, 247) if style["appearance"] == "light" else (0, 0, 0)
        accent = ACCENT[style["appearance"]]
        codes = {"GR", "IT", "US", "JP", "PT", "NO"}

        def tinted(level):
            img = rendered[level]
            if args.countries:
                img = visited_overlay(img, args.countries, codes, accent, level)
            return img

        if 4096 in rendered:
            t = tinted(4096)
            orthographic(t, 20, 30, 1100, background=bg).save(os.path.join(pv, f"{name}-globe-east.png"))
            orthographic(t, -100, 30, 1100, background=bg).save(os.path.join(pv, f"{name}-globe-west.png"))
            t.resize((2048, 1024), Image.BOX).save(os.path.join(pv, f"{name}-flat.png"))
        if 8192 in rendered:
            t = tinted(8192)
            # A coast-heavy crop at the 8K level, 1:1 texels.
            x0, y0 = int((10 + 180) / 360 * 8192), int((90 - 47) / 180 * 4096)
            t.crop((x0, y0, x0 + 700, y0 + 380)).save(os.path.join(pv, f"{name}-8k-detail.png"))
            orthographic(t, 135, 36, 1100, zoom=4.0, background=bg).save(os.path.join(pv, f"{name}-zoom.png"))
        if 2048 in rendered:
            orthographic(tinted(2048), 20, 30, 560, background=bg).save(os.path.join(pv, f"{name}-card-2048.png"))


if __name__ == "__main__":
    main()
