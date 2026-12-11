#!/usr/bin/env python3
# Generates the keycode tables profiles.json is read with:
# - src/profiles/keycodes.rs, for the host: every keycode name QMK defines and its 16-bit value, the mod names
#   (MOD_LCTL, ...) that OSM(), MT() and LM() take, and QMK's keycode functions (LGUI(kc), MO(layer), LT(layer, kc),
#   LCTL_T(kc), ...) as a base value plus where each argument goes.
# - macos/Keycodes.swift, for the editor: the same tables, plus docs/keycodes.md's sections (the list at
#   docs.qmk.fm/keycodes), keeping only the entries the tables can turn into a number.
# Reads a qmk_firmware checkout (default ~/git/qmk_firmware): quantum/keycodes.h, quantum/keymap_extras/keymap_us.h,
# quantum/quantum_keycodes.h, quantum/modifiers.h and docs/keycodes.md. Rerun after updating QMK.
#   python3 tools/gen-keycodes.py [path to qmk_firmware]

import random
import re
import sys
from pathlib import Path

qmk = Path(sys.argv[1] if len(sys.argv) > 1 else Path.home() / "git/qmk_firmware")
repo = Path(__file__).resolve().parent.parent
rust_out = repo / "src/profiles/keycodes.rs"
swift_out = repo / "macos/Keycodes.swift"

objects = {}  # name -> expression
functions = {}  # name -> (params, body)


def read_defines(path):
    for line in (qmk / path).read_text().splitlines():
        line = re.sub(r"//.*", "", line)
        m = re.match(r"#define\s+(\w+)\(([\w\s,]*)\)\s+(.+?)\s*$", line)
        if m:
            functions[m.group(1)] = ([p.strip() for p in m.group(2).split(",")], m.group(3))
            continue
        m = re.match(r"#define\s+(\w+)\s+(.+?)\s*$", line)
        if m:
            objects[m.group(1)] = m.group(2)


def read_enum(path):
    for line in (qmk / path).read_text().splitlines():
        m = re.match(r"\s*(\w+)\s*=\s*([^,/]+?)\s*,", line)
        if m:
            objects[m.group(1)] = m.group(2)


read_enum("quantum/keycodes.h")
read_enum("quantum/modifiers.h")
read_defines("quantum/modifiers.h")
read_defines("quantum/keymap_extras/keymap_us.h")
read_defines("quantum/quantum_keycodes.h")

TOKEN = re.compile(r"\s*(0[xX][0-9A-Fa-f]+|0[bB][01]+|\d+|\w+|<<|>>|.)")


def tokens(expr):
    return [t for t in TOKEN.findall(expr) if t.strip()]


def expand(toks, depth=0):
    """Expands macros until only numbers and operators are left, or None."""
    if depth > 20:
        return None
    out, i = [], 0
    while i < len(toks):
        t = toks[i]
        if re.fullmatch(r"[A-Za-z_]\w*", t):
            if t in functions and i + 1 < len(toks) and toks[i + 1] == "(":
                params, body = functions[t]
                args, level, cur, j = [], 0, [], i + 2
                while j < len(toks):
                    if toks[j] == "(":
                        level += 1
                    elif toks[j] == ")":
                        if level == 0:
                            break
                        level -= 1
                    elif toks[j] == "," and level == 0:
                        args.append(cur)
                        cur = []
                        j += 1
                        continue
                    cur.append(toks[j])
                    j += 1
                args.append(cur)
                if len(args) != len(params):
                    return None
                body_toks = []
                for bt in tokens(body):
                    if bt in params:
                        body_toks += ["("] + args[params.index(bt)] + [")"]
                    else:
                        body_toks.append(bt)
                inner = expand(body_toks, depth + 1)
                if inner is None:
                    return None
                out += ["("] + inner + [")"]
                i = j + 1
                continue
            if t in objects:
                inner = expand(tokens(objects[t]), depth + 1)
                if inner is None:
                    return None
                out += ["("] + inner + [")"]
                i += 1
                continue
            return None
        if not re.fullmatch(r"0[xX][0-9A-Fa-f]+|0[bB][01]+|\d+|<<|>>|[|&~()+\-]", t):
            return None
        out.append(t)
        i += 1
    return out


def value(expr):
    toks = expand(tokens(expr))
    if toks is None:
        return None
    try:
        v = eval(" ".join(toks), {"__builtins__": {}})
    except Exception:
        return None
    return v if isinstance(v, int) and 0 <= v <= 0xFFFF else None


# every keycode name: QMK's enum and aliases, the US shifted symbols and quantum_keycodes.h's names (OS_LCTL, ...)
keycodes = {}
for name in objects:
    if name.startswith(("MOD_", "QMK_")) or name.endswith(("_MAX", "_MIN")):
        continue
    v = value(name)
    if v is not None:
        keycodes[name] = v
mods = {n: value(n) for n in objects if re.fullmatch(r"MOD_(L|R)(CTL|SFT|ALT|GUI)|MOD_HYPR|MOD_MEH", n)}

# each function as base | ((arg & mask) << shift) per argument, worked out by setting one bit at a time and then
# checked against random arguments; one that doesn't fit that shape is left out
ARG_KINDS = {"kc": "keycode", "layer": "layer", "mod": "mods"}
funcs = {}
for name, (params, _) in functions.items():
    if name.startswith("QK_") or not all(re.fullmatch(r"\w+", p) for p in params):
        continue

    def call(args):
        return value(f"{name}({', '.join(str(a) for a in args)})")

    base = call([0] * len(params))
    if base is None:
        continue
    model = []
    for k in range(len(params)):
        mask, shift = 0, None
        for b in range(16):
            args = [0] * len(params)
            args[k] = 1 << b
            d = call(args) & ~base
            if d == 0:
                continue
            s = d.bit_length() - 1 - b
            if d & (d - 1) or (shift is not None and s != shift) or s < 0:
                mask = None
                break
            mask, shift = mask | 1 << b, s
        if mask is None or shift is None:
            model = None
            break
        model.append((ARG_KINDS.get(params[k], "number"), mask, shift))
    if not model:
        continue
    rng = random.Random(name)
    ok = True
    for _ in range(64):
        args = [rng.randrange(0x10000) for _ in params]
        predicted = base
        for a, (_, mask, shift) in zip(args, model):
            predicted |= (a & mask) << shift
        if predicted != call(args):
            ok = False
            break
    if ok:
        funcs[name] = (base, model)

# docs/keycodes.md's sections, keeping entries the tables can turn into a number
sections = []
for line in (qmk / "docs/keycodes.md").read_text().splitlines():
    m = re.match(r"##\s+(.+?)\s*(\{#.*\})?\s*$", line)
    if m:
        sections.append((m.group(1), []))
        continue
    if not sections or not line.startswith("|"):
        continue
    cells = [c.strip() for c in re.split(r"(?<!\\)\|", line)[1:-1]]
    if len(cells) < 2:
        continue
    names = re.findall(r"`([^`]+)`", cells[0] + " " + (cells[1] if len(cells) > 2 else ""))
    description = cells[2] if len(cells) > 2 else cells[1]
    description = re.sub(r"<code>&#96;</code>", "`", description)
    description = re.sub(r"<[^>]+>", "", description).replace("\\|", "|").replace("`", "").replace("&#96;", "`")
    for n in names:
        fm = re.fullmatch(r"(\w+)\((.*)\)", n)
        if (fm and fm.group(1) in funcs) or n in keycodes:
            sections[-1][1].append((n, description.strip()))
            break
sections = [(s, entries) for s, entries in sections if entries]


def rust_str(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


rust = [
    "// generated by tools/gen-keycodes.py from qmk_firmware's quantum/keycodes.h, keymap_extras/keymap_us.h,",
    "// quantum_keycodes.h and modifiers.h; don't edit",
    "",
    "#[derive(Clone, Copy, Debug, PartialEq)]",
    "pub enum Arg {",
    "    Keycode,",
    "    Layer,",
    "    Mods,",
    "    Number,",
    "}",
    "",
    "// a keycode function's value: base | ((arg & mask) << shift) for each argument",
    "pub struct Function {",
    "    pub name: &'static str,",
    "    pub base: u16,",
    "    pub args: &'static [(Arg, u16, u8)],",
    "}",
    "",
    "pub const KEYCODES: &[(&str, u16)] = &[",
] + [f"    ({rust_str(n)}, 0x{v:04X})," for n, v in sorted(keycodes.items())] + [
    "];",
    "",
    "pub const MODS: &[(&str, u8)] = &[",
] + [f"    ({rust_str(n)}, 0x{v:02X})," for n, v in sorted(mods.items())] + [
    "];",
    "",
    "pub const FUNCTIONS: &[Function] = &[",
]
RUST_ARG = {"keycode": "Arg::Keycode", "layer": "Arg::Layer", "mods": "Arg::Mods", "number": "Arg::Number"}
for n, (base, model) in sorted(funcs.items()):
    args = ", ".join(f"({RUST_ARG[k]}, 0x{m:04X}, {s})" for k, m, s in model)
    rust.append(f"    Function {{ name: {rust_str(n)}, base: 0x{base:04X}, args: &[{args}] }},")
rust += ["];", ""]
rust_out.write_text("\n".join(rust))

swift = [
    "// generated by tools/gen-keycodes.py from qmk_firmware's quantum/keycodes.h, keymap_extras/keymap_us.h,",
    "// quantum_keycodes.h, modifiers.h and docs/keycodes.md; don't edit",
    "",
    "struct QMKFunction {",
    "    let base: Int",
    '    let args: [(kind: String, mask: Int, shift: Int)] // kind: "keycode", "layer", "mods" or "number"',
    "}",
    "",
    "let qmkKeycodes: [String: Int] = [",
] + [f"    {rust_str(n)}: 0x{v:04X}," for n, v in sorted(keycodes.items())] + [
    "]",
    "",
    "let qmkMods: [String: Int] = [",
] + [f"    {rust_str(n)}: 0x{v:02X}," for n, v in sorted(mods.items())] + [
    "]",
    "",
    "let qmkFunctions: [String: QMKFunction] = [",
]
for n, (base, model) in sorted(funcs.items()):
    args = ", ".join(f'(kind: "{k}", mask: 0x{m:04X}, shift: {s})' for k, m, s in model)
    swift.append(f"    {rust_str(n)}: QMKFunction(base: 0x{base:04X}, args: [{args}]),")
swift += [
    "]",
    "",
    "/// docs.qmk.fm/keycodes' sections: each entry's keycode (or function, e.g. MO(layer)) and description.",
    "let qmkKeycodeSections: [(title: String, entries: [(keycode: String, description: String)])] = [",
]
for s, entries in sections:
    swift.append(f"    (title: {rust_str(s)}, entries: [")
    swift += [f"        (keycode: {rust_str(k)}, description: {rust_str(d)})," for k, d in entries]
    swift.append("    ]),")
swift += ["]", ""]
swift_out.write_text("\n".join(swift))

listed = sum(len(e) for _, e in sections)
print(f"wrote {len(keycodes)} keycodes, {len(mods)} mods and {len(funcs)} functions to {rust_out}")
print(f"wrote the same plus {listed} docs entries in {len(sections)} sections to {swift_out}")
