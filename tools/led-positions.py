#!/usr/bin/env python3
"""The mk22's led positions for QMK's rgb matrix, from the host's device definition (led-animations.md, R0).

QMK places each led at an x, y (0-224, 0-64) in keyboard.json's rgb_matrix.layout, which its positional effects
(bands, waves, pinwheels) and the keymap's own spatial animations read. Every led used to sit at 4, 0. This works the
positions out from devices/arcboard_mk22.json (the board as the app draws it: the right half in its render's pixels,
about 6 to the mm, the left half its mirror, the halves `gap` apart) and the firmware's chain order:

- keys and thumbs: the part's centre; its `led` is its place in LEDMAP's arguments, reordered by LEDMAP's body
  (rgb_ledmaps.h) into the chain
- dpad: the direction's part; its `led` is the chain order (DPADMAP)
- ring: 16 leds on the device's ring arc, 7.7 degrees apart (the ring led pcb, mk22-ring-led-pcb: an arc of 49.6 mm
  radius spanning 115.5 degrees, which is the device's visible arc), chain 0 (U1) at the arc's upper end
- top encoders: the top encoder pcb's 2x2 square (10 mm by 2.5 mm), side A (chain 0 + 3) above the wheel, side B below
  (config.h's RGB_ENC_SIDE_* and *_ENCODER_TOP_A)
- fins: four leds along each fin (the device's `case.fins`, back to front), in rgb_ledmaps.c's indicator_fin order
- panel: the wing's two bars (`case.panel`): the logo's two runs of 10 (config.h's RGB_PANEL_LOGO_*) and the rest along
  the surround

What isn't measured is in ASSUMED below; led-animations.md says how to check it on the board.

Usage:
  tools/led-positions.py            write the positions into the firmware's keyboard.json
  tools/led-positions.py --check    exit 1 if keyboard.json's positions aren't these (prints the first differences)
  tools/led-positions.py --preview  only draw the preview
  tools/led-positions.py --overlay  only draw the overlay: the app's board (tools/render-board, built into
                                    target/led-positions) with each led where this puts it, labelled by segment and its
                                    place in that segment's chain (K keys, T thumbs, R ring, E1/E2 the lower and upper
                                    wheels, D dpad, F fins, P the panel by offset), to target/led-positions/overlay.png
Each run draws target/led-positions/preview.svg (and .png, through macOS's qlmanage): the board in QMK's 224 x 64, every
led numbered by its global index, coloured by segment.
"""

import json
import math
import re
import subprocess
import sys
from pathlib import Path

HOST = Path(__file__).resolve().parent.parent
FIRMWARE = Path.home() / "git/qmk_firmware/keyboards/handwired/arcboard_mk22"
DEVICE = HOST / "devices/arcboard_mk22.json"
KEYBOARD_JSON = FIRMWARE / "keyboard.json"
CONFIG_H = FIRMWARE / "config.h"
LEDMAPS_H = FIRMWARE / "keymaps/christrotter/rgb_ledmaps.h"
OUT = HOST / "target/led-positions"

PX_PER_MM = 6  # the device definition's render pixels ("about 6 to the mm")

# not measured: each is a guess until checked on the board (led-animations.md, "Checking the positions")
ASSUMED = {
    # the ring's chain 0 (U1) at the arc's upper (inner) end on the right half (its 160 degree end in the right half's
    # render); the left's is the same pcb, so its U1 is at the outer end (half_leds)
    "ring_u1_upper": True,
    # along a fin, the indicator pcb's led order runs outward (away from the other half) on the right half; the left
    # half's pcb is rotated 90 degrees and snakes, its columns (i / 4) taken as running outward too
    "fin_outward": True,
    # the panel's chain: the surround's 40 leds top to bottom, the logo's first run top to bottom and its second bottom
    # to top beside it. a placeholder: the panel pcb isn't in ~/git/kicad
    "panel_placeholder": True,
}


def config_defines():
    """config.h's RGB_* chain layout, evaluated."""
    defines = {}
    for line in CONFIG_H.read_text().splitlines():
        m = re.match(r"#define\s+(RGB_[A-Z0-9_]+)\s+(.+?)\s*(//.*)?$", line)
        if m:
            defines[m.group(1)] = m.group(2)

    def value(name):
        expr = defines[name]
        expr = re.sub(r"RGB_[A-Z0-9_]+", lambda t: str(value(t.group(0))), expr)
        return int(eval(expr, {}, {}))  # config.h's own sums and hex masks

    return value


def ledmap_order():
    """LEDMAP's argument index (a part's `led`) to its place in the chain, per half."""
    text = LEDMAPS_H.read_text()
    m = re.search(r"#define LEDMAP\((.*?)\)\s*\{(.*?)\}", text, re.S)
    args = re.findall(r"[LR]_\d\d", m.group(1))
    body = re.findall(r"[LR]_\d\d", m.group(2))
    half = len(body) // 2
    order = {}
    for i, name in enumerate(args):
        at = body.index(name)
        order[i] = at if at < half else at - half
    return order


def rotate(dx, dy, degrees):
    a = math.radians(degrees)
    return dx * math.cos(a) - dy * math.sin(a), dx * math.sin(a) + dy * math.cos(a)


def half_leds(device, rgb, left=False):
    """Each led of one half, in chain order: (x, y) in the right half's render pixels, and its segment. The left half is
    drawn mirrored, but its ring and wheel pcbs are the right's, not mirrored ones (the user, 2026-12-20), so their chains
    are placed here the other way round, so they come out as the pcb has them once mirrored."""
    per_half = rgb("RGB_LEDS_PER_HALF")
    leds = [None] * per_half
    parts = device["parts"]
    case = device["case"]
    order = ledmap_order()

    def put(chain, at, segment):
        assert leds[chain] is None, f"chain {chain} placed twice"
        leds[chain] = (at[0], at[1], segment)

    # keys and thumbs: one side's parts (the other half's are the same places, mirrored)
    for p in parts:
        if p["side"] == "right" and p["kind"] in ("key", "thumb"):
            put(order[p["led"]], p["at"], p["kind"])
    # the dpad's four directions
    for p in parts:
        if p["side"] == "right" and p["kind"] == "dpad" and "led" in p:
            put(rgb("RGB_DPAD_START") + p["led"] % rgb("RGB_DPAD_COUNT"), p["at"], "dpad")

    # the ring: centred in its arc, at the middle of its band
    ring = next(p for p in parts if p["kind"] == "ring")
    count = rgb("RGB_RING_COUNT")
    middle = (ring["arc"][0] + ring["arc"][1]) / 2
    step = 115.5 / (count - 1)
    radius = (ring["radii"][0] + ring["radii"][1]) / 2
    for k in range(count):
        # the left's ring pcb is the right's turned to fit the mirrored arc, which runs its chain the other way
        place = count - 1 - k if left else k
        angle = middle + step * ((count - 1) / 2 - place) if ASSUMED["ring_u1_upper"] else middle - step * ((count - 1) / 2 - place)
        a = math.radians(angle)  # clockwise from 3 o'clock, y down
        put(rgb("RGB_RING_START") + k, (ring["at"][0] + radius * math.cos(a), ring["at"][1] + radius * math.sin(a)), "ring")

    # the top encoders: enc1 is the lower wheel, enc2 the upper. chain 0 + 3 (side A) above, 1 + 2 below; 0 and 1 share
    # one edge of the pcb's square, 2 and 3 the other
    wheels = {p["slot"]: p for p in parts if p["kind"] == "wheel"}
    for start, slot in (("RGB_ENC1_START", "R_TOP_LOWER"), ("RGB_ENC2_START", "R_TOP_UPPER")):
        at = wheels[slot]["at"]
        offsets = [(-1.25, -5), (-1.25, 5), (1.25, 5), (1.25, -5)]  # mm: across the wheel, along it (side A up)
        for k, (dx, dy) in enumerate(offsets):
            dx = -dx if left else dx  # the same pcb the same way up: its columns aren't swapped by the mirror
            put(rgb(start) + k, (at[0] + dx * PX_PER_MM, at[1] + dy * PX_PER_MM), "encoder")

    # the fins: placed per half by fin_position, since the left half's pcb is chained differently
    for i in range(rgb("RGB_INDICATOR_COUNT")):
        put(rgb("RGB_INDICATOR_START") + i, (0, 0), "fin")
    # the panel
    count = rgb("RGB_PANEL_COUNT")
    logo_a, logo_b, run = rgb("RGB_PANEL_LOGO_A_START"), rgb("RGB_PANEL_LOGO_B_START"), rgb("RGB_PANEL_LOGO_RUN_COUNT")
    logo, surround = case["panel"]["logo"], case["panel"]["surround"]
    surround_chain = [i for i in range(count) if not (logo_a <= i < logo_a + run or logo_b <= i < logo_b + run)]
    for n, i in enumerate(surround_chain):
        y = surround["at"][1] - surround["size"][1] / 2 + surround["size"][1] * (n + 0.5) / len(surround_chain)
        put(rgb("RGB_PANEL_START") + i, (surround["at"][0], y), "panel")
    for n in range(run):
        top = logo["at"][1] - logo["size"][1] / 2
        put(rgb("RGB_PANEL_START") + logo_a + n, (logo["at"][0] - 6, top + logo["size"][1] * (n + 0.5) / run), "logo")
        put(rgb("RGB_PANEL_START") + logo_b + n, (logo["at"][0] + 6, top + logo["size"][1] * (run - n - 0.5) / run), "logo")

    missing = [i for i, led in enumerate(leds) if led is None]
    assert not missing, f"leds with no place: {missing}"
    return leds


def fin_position(case, rgb, left, i):
    """An indicator led's place: its fin (rgb_ledmaps.c's indicator_fin) and how far along it."""
    if left:
        fin = ((3 - i % 4) if (i // 4) % 2 else i % 4)  # the rotated pcb's chain snakes: each group of four is a column
        along = i // 4
    else:
        fin = 3 - i // 4
        along = i % 4
    if not ASSUMED["fin_outward"]:
        along = 3 - along
    fins = case["fins"]
    rect = fins[len(fins) - 1 - fin]  # back to front
    length = rect["size"][0]
    dx, dy = rotate((along - 1.5) * length / 4, 0, rect.get("rot", 0))
    return rect["at"][0] + dx, rect["at"][1] + dy


def board_points(device, rgb):
    """Every led, global index order (the left half's chain, then the right's), in the board's render pixels."""
    ext = device["extent"]
    half_width = ext[2] - ext[0]
    gap = device["gap"]
    points = []
    for left in (True, False):
        base = half_leds(device, rgb, left)
        for i, (x, y, segment) in enumerate(base):
            if segment == "fin":
                x, y = fin_position(device["case"], rgb, left, i - rgb("RGB_INDICATOR_START"))
            u = x - ext[0]
            bx = half_width - u if left else half_width + gap + u
            points.append((bx, y - ext[1], segment))
    return points


def segment_label(rgb, i):
    """A led's short name: its segment and its place in that segment's chain (the panel by its offset, as config.h's)."""
    for prefix, start, count in (("K", "RGB_KEYS_START", "RGB_KEYS_COUNT"), ("T", "RGB_THUMBS_START", "RGB_THUMBS_COUNT"),
                                 ("R", "RGB_RING_START", "RGB_RING_COUNT"), ("E1.", "RGB_ENC1_START", "RGB_ENC1_COUNT"),
                                 ("D", "RGB_DPAD_START", "RGB_DPAD_COUNT"), ("E2.", "RGB_ENC2_START", "RGB_ENC2_COUNT"),
                                 ("F", "RGB_INDICATOR_START", "RGB_INDICATOR_COUNT"), ("P", "RGB_PANEL_START", "RGB_PANEL_COUNT")):
        if rgb(start) <= i < rgb(start) + rgb(count):
            return f"{prefix}{i - rgb(start)}"
    raise ValueError(f"led {i} in no segment")


def overlay(device, rgb):
    """The app's own board (tools/render-board's leds mode) with every led where this puts it: target/led-positions/overlay.png."""
    leds = []
    for left in (True, False):
        base = half_leds(device, rgb, left)
        for i, (x, y, segment) in enumerate(base):
            if segment == "fin":
                x, y = fin_position(device["case"], rgb, left, i - rgb("RGB_INDICATOR_START"))
            leds.append({"index": i + (0 if left else len(base)), "left": left, "segment": segment, "label": segment_label(rgb, i),
                         "x": x, "y": y})
    OUT.mkdir(parents=True, exist_ok=True)
    positions = OUT / "leds.json"
    positions.write_text(json.dumps(leds))
    tool = OUT / "render-board"
    sources = [s for s in sorted((HOST / "macos").glob("*.swift")) if s.name != "main.swift"] + [HOST / "tools/render-board/main.swift"]
    if not tool.exists() or max(s.stat().st_mtime for s in sources) > tool.stat().st_mtime:
        print("overlay: building tools/render-board (a minute or two)")
        build = subprocess.run(["swiftc", "-Onone", "-o", str(tool), *map(str, sources)], capture_output=True, text=True)
        if build.returncode:
            (OUT / "render-build.log").write_text(build.stdout + build.stderr)
            sys.exit(f"overlay: the build failed, see {OUT / 'render-build.log'}")
    png = OUT / "overlay.png"
    run = subprocess.run([str(tool), "leds", str(HOST / "tools/render-board/fixtures"), str(positions), str(png)], capture_output=True, text=True)
    if run.returncode:
        sys.exit(f"overlay: {run.stderr.strip()}")
    return png


def to_qmk(points):
    """Scaled evenly (circles stay round) to fit QMK's 224 x 64, centred on its 112, 32."""
    xs = [p[0] for p in points]
    ys = [p[1] for p in points]
    scale = min(224 / (max(xs) - min(xs)), 64 / (max(ys) - min(ys)))
    ox = 112 - (max(xs) + min(xs)) / 2 * scale
    oy = 32 - (max(ys) + min(ys)) / 2 * scale
    return [(min(224, max(0, round(x * scale + ox))), min(64, max(0, round(y * scale + oy))), s) for x, y, s in points], (scale, ox, oy)


COLOURS = {"key": "#4a90d9", "thumb": "#2ecc71", "dpad": "#e67e22", "ring": "#9b59b6", "encoder": "#e84393", "fin": "#f1c40f",
           "panel": "#95a5a6", "logo": "#00bcd4"}


def preview(device, rgb, qmk, transform):
    """The board's outline and every led in QMK's coordinates, numbered."""
    scale, ox, oy = transform
    zoom = 8
    ext = device["extent"]
    half_width = ext[2] - ext[0]
    gap = device["gap"]

    def outline(points, left):
        out = []
        for x, y in points:
            u = x - ext[0]
            bx = half_width - u if left else half_width + gap + u
            out.append(f"{(bx * scale + ox) * zoom:.1f},{((y - ext[1]) * scale + oy) * zoom:.1f}")
        return " ".join(out)

    svg = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{224 * zoom + 40}" height="{64 * zoom + 120}" viewBox="-20 -20 {224 * zoom + 40} {64 * zoom + 120}">',
           f'<rect x="-20" y="-20" width="{224 * zoom + 40}" height="{64 * zoom + 120}" fill="#111"/>',
           f'<rect x="0" y="0" width="{224 * zoom}" height="{64 * zoom}" fill="none" stroke="#444" stroke-dasharray="4 4"/>']
    for left in (True, False):
        svg.append(f'<polygon points="{outline(device["case"]["shell"], left)}" fill="#222" stroke="#555"/>')
        svg.append(f'<polygon points="{outline(device["case"]["wing"], left)}" fill="none" stroke="#555"/>')
    for i, (x, y, segment) in enumerate(qmk):
        cx, cy = x * zoom, y * zoom
        svg.append(f'<circle cx="{cx}" cy="{cy}" r="5" fill="{COLOURS[segment]}"/>')
        svg.append(f'<text x="{cx + 6}" y="{cy - 3}" font-size="9" font-family="Menlo" fill="#ddd">{i}</text>')
    y = 64 * zoom + 30
    for n, (segment, colour) in enumerate(COLOURS.items()):
        svg.append(f'<circle cx="{n * 200 + 10}" cy="{y}" r="6" fill="{colour}"/>')
        svg.append(f'<text x="{n * 200 + 22}" y="{y + 5}" font-size="16" font-family="Menlo" fill="#ddd">{segment}</text>')
    assumed = ", ".join(k for k, v in ASSUMED.items() if v)
    svg.append(f'<text x="0" y="{y + 40}" font-size="14" font-family="Menlo" fill="#aaa">x 0-224, y 0-64 (dashed), y down. assumed: {assumed}</text>')
    svg.append("</svg>")
    OUT.mkdir(parents=True, exist_ok=True)
    path = OUT / "preview.svg"
    path.write_text("\n".join(svg))
    # AppKit draws the svg whole (qlmanage's thumbnails crop it square)
    subprocess.run(["swift", "-", str(path), str(OUT / "preview.png")], input=SVG_TO_PNG, text=True, capture_output=True)
    return path


SVG_TO_PNG = """
import AppKit
let a = CommandLine.arguments
guard let img = NSImage(contentsOfFile: a[1]) else { exit(1) }
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(img.size.width), pixelsHigh: Int(img.size.height), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
img.draw(in: NSRect(origin: .zero, size: img.size))
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[2]))
"""


def write_layout(text, qmk):
    """keyboard.json with rgb_matrix.layout's x and y replaced, everything else byte for byte."""
    start = text.index('"rgb_matrix": {')
    start = text.index('"layout"', start)
    end = text.index("]", start)
    entries = list(re.finditer(r'\{"flags": (\d+), "x": \d+, "y": \d+\}', text[start:end]))
    assert len(entries) == len(qmk), f"keyboard.json has {len(entries)} rgb_matrix leds, the positions {len(qmk)}"
    out, last = [], 0
    for m, (x, y, _) in zip(entries, qmk):
        out.append(text[last:start + m.start()])
        out.append(f'{{"flags": {m.group(1)}, "x": {x}, "y": {y}}}')
        last = start + m.end()
    out.append(text[last:])
    new = "".join(out)
    # nothing but the positions may change: the rest of the file compared as json
    old_json, new_json = json.loads(text), json.loads(new)
    old_json["rgb_matrix"]["layout"] = [{"flags": e["flags"]} for e in old_json["rgb_matrix"]["layout"]]
    positions = new_json["rgb_matrix"]["layout"]
    new_json["rgb_matrix"]["layout"] = [{"flags": e["flags"]} for e in positions]
    assert old_json == new_json, "writing the positions changed more of keyboard.json than its positions"
    assert [(e["x"], e["y"]) for e in positions] == [(x, y) for x, y, _ in qmk], "the positions didn't land"
    return new


def main():
    args = sys.argv[1:]
    rgb = config_defines()
    device = json.loads(DEVICE.read_text())
    points = board_points(device, rgb)
    qmk, transform = to_qmk(points)
    path = preview(device, rgb, qmk, transform)
    print(f"preview: {path.with_suffix('.png') if path.with_suffix('.png').exists() else path}")
    if "--overlay" in args:
        print(f"overlay: {overlay(device, rgb)}")
        return 0
    if "--preview" in args:
        return 0
    text = KEYBOARD_JSON.read_text()
    new = write_layout(text, qmk)
    if "--check" in args:
        if new == text:
            print("keyboard.json: positions current")
            return 0
        old = [tuple(map(int, m.groups())) for m in re.finditer(r'"x": (\d+), "y": (\d+)', text[text.index('"rgb_matrix": {'):])]
        diffs = [(i, o, (x, y)) for i, (o, (x, y, _)) in enumerate(zip(old, qmk)) if o != (x, y)]
        print(f"keyboard.json: {len(diffs)} leds not where the device definition puts them, e.g.")
        for i, o, n in diffs[:5]:
            print(f"  led {i}: {o} -> {n}")
        return 1
    if new != text:
        KEYBOARD_JSON.write_text(new)
        print("keyboard.json: positions written")
    else:
        print("keyboard.json: positions current")
    return 0


if __name__ == "__main__":
    sys.exit(main())
