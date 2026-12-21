// layers.json, the keyboard's layer file, and the two files the keyboard's firmware writes from its own image beside it
// (the firmware's layers-on-keyboard.md; firmware 5.18.0, _IDENT layers byte 3):
//   layers.json          the layer set, every key, led, dpad and encoder by name: the source of truth. Synced like
//                        profiles.json and merged per cell. This Mac's copy is the firmware repo's file at home base,
//                        a cache next to the config away
//   layers-factory.json  the layers.json the flashed firmware was built from. Pull-only, cached next to the config
//   layer-names.json     the names layers.json uses: colours as [h, s], the keymap's #defines. Pull-only, cached
// Pure functions, tested here; the sync worker (sync/mod.rs) moves the files.

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};

use serde_json::{Map, Value};

use crate::layers::{DPAD_HALF, ENCODERS, ENCODER_LEDS, KEY_ROWS, LED_ROWS};

pub const LAYERS_FILE: &str = "layers.json";
pub const FACTORY_FILE: &str = "layers-factory.json";
pub const NAMES_FILE: &str = "layer-names.json";
/// A board's `{"id", "version"}`: the template it came from (the firmware's board-templates.md). The factory file has
/// it from firmware built from a template, and a new factory file's replaces the board's (`factory_merge`).
pub const TEMPLATE: &str = "template";
// next to the config, written by the menu-bar app's Settings (phase 4): {"homeBase": true, "repo": "<qmk_firmware>"}
pub const HOME_BASE_FILE: &str = "home-base.json";
// the layer file's place in the firmware repo
pub const REPO_LAYERS: &str = "keyboards/handwired/arcboard_mk22/keymaps/christrotter/layers.json";
// the board template the firmware is built from (the firmware's board-templates.md): the factory layers as a template
#[cfg(test)]
pub const REPO_TEMPLATE: &str = "keyboards/handwired/arcboard_mk22/board-templates/arcboard-mk22/template.json";
const DEFAULT_REPO: &str = "git/qmk_firmware"; // under the home folder, as the menu-bar app's Settings default it

const TRANSPARENT_KEY: &str = "_______";
const TRANSPARENT_LED: &str = "___t___";
const SPECIAL_LEDS: [&str; 3] = ["___t___", "___o___", "___b___"];

/// The foot pedals' parts of a layer (the pedals' layers-on-pedals.md: their layers are the keyboard's): a row per
/// foot, left then right, each left, toe, ball, right, as the PEDAL_* slots number them. Optional: a layer without
/// one has its pedals transparent, and unlike encoderLeds they aren't filled in, so a merge doesn't spread empty ones
/// onto every layer. The keyboard's own layers.bin leaves them out (layers.rs).
pub const PEDAL_PARTS: [&str; 2] = ["pedalKeys", "pedalLeds"];
pub const PEDAL_FEET: usize = 2;
pub const PEDALS_PER_FOOT: usize = 4;

/// The wing's led panel (the firmware's RGB_PANEL_*): a row per half, left then right, each the logo, then the logo's
/// surround (the rest of the panel). Optional and not filled in when absent, as the pedals' parts. layers.bin has them as
/// entry kind 8 for firmware 5.28.0 (`_IDENT` layers 8; layers.rs).
pub const PANEL_PARTS: [&str; 1] = ["panelLeds"];
pub const PANEL_HALVES: usize = 2;
pub const PANEL_LEDS: usize = 2; // the logo, the surround

/// A layer's led animations (the firmware's led-animations.md, R1, firmware 5.30.0), shaped as `leds` and `dpad`: each
/// cell `___t___` (none), a preset's name, or `{"preset": NAME, ...}` with the fields it tunes. Optional and not filled
/// in when absent, as the panel's. layers.bin has them as entry kinds 9 and 10 (led_anims.rs). `encoderAnims` (R4,
/// 5.33.0) is one row of six, an animation on each encoder's still colour.
pub const ANIM_PARTS: [&str; 3] = ["ledAnims", "dpadAnims", "encoderAnims"];
/// Each encoder's turn style (R4, 5.33.0): one row of six, `___t___`, `sides` or `meter`; layers.bin entry kind 12.
/// Optional, as the animations.
pub const TURN_PARTS: [&str; 1] = ["encoderTurns"];
/// The pedals' led animations (R6, pedals 1.6.0): shaped as `pedalLeds`, cells as `ledAnims`'. The last of a layer's
/// parts; optional. The pedals' layer block carries them (pedal_layers.rs), never the keyboard's layers.bin.
pub const PEDAL_ANIM_PARTS: [&str; 1] = ["pedalAnims"];
/// Each key's and encoder turn's own haptic (the firmware's trackball-and-haptics.md, T2, 5.38.0; haptics.rs):
/// `haptics` shaped as `keys`, `encoderHaptics` as `encoders`. After the pedals' animations; optional, not filled in.
pub const HAPTIC_PARTS: [&str; 2] = crate::haptics::PARTS;

// the parts a layer may leave out, with no cells then
fn optional_part(part: &str) -> bool {
    PEDAL_PARTS.contains(&part)
        || PANEL_PARTS.contains(&part)
        || ANIM_PARTS.contains(&part)
        || TURN_PARTS.contains(&part)
        || PEDAL_ANIM_PARTS.contains(&part)
        || HAPTIC_PARTS.contains(&part)
}

/// A layer's own fields, as an app profile has them (firmware 5.20.0): `label`, its name on the keyboard's screens, and
/// `colour`, a QMK colour name or `[hue, sat]` (the layer fin, WLED's layer segment). Optional, and not filled in when
/// absent; a host layer (`_APP`) has them too. Their cells are `layer.label` and `layer.colour`. And `animation`, the
/// layer's own led animation (the firmware's led-animations.md, R2, 5.31.0: a preset's name or `{"preset", ...tuning,
/// "targets"}`; led_anims.rs), not on a host layer yet: cell `layer.animation`. And `trackball`, the layer's trackball
/// settings (the firmware's trackball-and-haptics.md, T1, 5.36.0; trackball.rs), one cell `layer.trackball`. And
/// `haptic`, the layer's haptics (T2, 5.38.0; haptics.rs), one cell `layer.haptic`.
pub const LAYER_FIELDS: [&str; 5] = ["label", "colour", "animation", "trackball", "haptic"];
/// A layer's own animation's field.
pub const LAYER_ANIMATION: &str = "animation";

/// The custom keycodes (custom_keycodes.rs): `"keycodes": {"NAME": {entry}}`, optional. Each is one cell,
/// `keycodes.NAME`, holding the whole entry, so they merge, sync and take a new factory file one keycode at a time.
pub const KEYCODES: &str = "keycodes";
const KEYCODE_PREFIX: &str = "keycodes.";
/// The led animation presets (led_anims.rs): `"animations": {"NAME": {preset}}`, optional, after `keycodes`. Cells
/// `animations.NAME`, the whole preset, as the keycodes are.
pub const ANIMATIONS: &str = "animations";
const ANIMATION_PREFIX: &str = "animations.";
// the top-level sections whose entries are cells by name, in the file's order
const NAMED: [(&str, &str); 2] = [(KEYCODES, KEYCODE_PREFIX), (ANIMATIONS, ANIMATION_PREFIX)];

/// Whether a cell is a custom keycode's (`keycodes.NAME`) rather than a layer's.
pub fn is_keycode_cell(cell: &str) -> bool {
    cell.starts_with(KEYCODE_PREFIX)
}

/// Whether a cell is an animation preset's (`animations.NAME`).
pub fn is_animation_cell(cell: &str) -> bool {
    cell.starts_with(ANIMATION_PREFIX)
}

/// Whether a cell is a named entry of a top-level section (a keycode or an animation preset), which are the user's as
/// much as the factory's (factory_merge) and deleted by a null.
pub fn is_named_cell(cell: &str) -> bool {
    is_keycode_cell(cell) || is_animation_cell(cell)
}

/// Whether a cell (`layer.part.row.column`, or a layer's own `layer.animation`) is a led animation's, an encoder's turn
/// style included.
pub fn is_anim_cell(cell: &str) -> bool {
    cell.split('.').nth(1).is_some_and(|part| {
        ANIM_PARTS.contains(&part) || TURN_PARTS.contains(&part) || (part == LAYER_ANIMATION && cell.split('.').count() == 2)
    })
}

/// Whether a cell is one of a layer's own fields (`layer.label`, `layer.colour`) rather than a part's.
pub fn is_layer_field(cell: &str) -> bool {
    let mut bits = cell.split('.');
    bits.next().is_some() && bits.next().is_some_and(|f| LAYER_FIELDS.contains(&f)) && bits.next().is_none()
}

// a layer's parts in layers.json's order (gen-layers.py's canonical_json), each with its rows' lengths
fn parts() -> [(&'static str, Vec<usize>); 15] {
    [
        ("keys", KEY_ROWS.to_vec()),
        ("leds", LED_ROWS.to_vec()),
        ("dpad", vec![DPAD_HALF; 2]),
        ("encoders", vec![2; ENCODERS]),
        ("encoderLeds", vec![ENCODER_LEDS; ENCODERS]),
        ("pedalKeys", vec![PEDALS_PER_FOOT; PEDAL_FEET]),
        ("pedalLeds", vec![PEDALS_PER_FOOT; PEDAL_FEET]),
        ("panelLeds", vec![PANEL_LEDS; PANEL_HALVES]),
        ("ledAnims", LED_ROWS.to_vec()),
        ("dpadAnims", vec![DPAD_HALF; 2]),
        ("encoderAnims", vec![ENCODERS]),
        ("encoderTurns", vec![ENCODERS]),
        ("pedalAnims", vec![PEDALS_PER_FOOT; PEDAL_FEET]),
        ("haptics", KEY_ROWS.to_vec()),
        ("encoderHaptics", vec![2; ENCODERS]),
    ]
}

/// Whether a cell (`layer.part.row.column`) is one of the pedals'.
pub fn is_pedal_cell(cell: &str) -> bool {
    cell.split('.').nth(1).is_some_and(|part| PEDAL_PARTS.contains(&part) || PEDAL_ANIM_PARTS.contains(&part))
}

/// Whether a cell (`layer.part.row.column`) is the wing panel's.
pub fn is_panel_cell(cell: &str) -> bool {
    cell.split('.').nth(1).is_some_and(|part| PANEL_PARTS.contains(&part))
}

fn is_host(layer: &Value) -> bool {
    layer.get("host").and_then(|h| h.as_bool()) == Some(true)
}

fn layer_list(doc: &Value) -> &[Value] {
    doc.get("layers").and_then(|l| l.as_array()).map(|a| a.as_slice()).unwrap_or(&[])
}

fn layer_name(layer: &Value) -> &str {
    layer.get("name").and_then(|n| n.as_str()).unwrap_or("")
}

/// Every cell of every layer the keyboard fills itself (not a host layer like `_APP`), as `layer.part.row.column`,
/// the overlay's names for them, and every layer's own fields it has (`layer.label`, `layer.colour`, a host layer's
/// too). A layer without `encoderLeds` has them all `___t___`, as gen-layers.py fills them; a layer without a pedal
/// or panel part, animations or a field has no cells for it. Then each custom keycode, `keycodes.NAME`, and each
/// animation preset, `animations.NAME`.
pub fn cells(doc: &Value) -> BTreeMap<String, Value> {
    let mut out = BTreeMap::new();
    for (section, prefix) in NAMED {
        for (name, entry) in doc.get(section).and_then(|k| k.as_object()).into_iter().flatten() {
            out.insert(format!("{prefix}{name}"), entry.clone());
        }
    }
    for layer in layer_list(doc) {
        let name = layer_name(layer);
        for field in LAYER_FIELDS {
            if let Some(v) = layer.get(field) {
                out.insert(format!("{name}.{field}"), v.clone());
            }
        }
        if is_host(layer) {
            continue;
        }
        for (part, rows) in parts() {
            let have = layer.get(part).and_then(|p| p.as_array());
            if have.is_none() && optional_part(part) {
                continue;
            }
            for (r, n) in rows.iter().enumerate() {
                for c in 0..*n {
                    let value = have.and_then(|p| p.get(r)).and_then(|row| row.get(c)).cloned();
                    let value = match value {
                        Some(v) => v,
                        None if part == "encoderLeds" => Value::String(TRANSPARENT_LED.to_string()),
                        None => continue, // a short or missing row: gen-layers.py refuses the file, so leave the cell out
                    };
                    out.insert(format!("{name}.{part}.{r}.{c}"), value);
                }
            }
        }
    }
    out
}

fn empty_part(part: &str, rows: &[usize]) -> Value {
    let fill = if part == "keys" || part == "encoders" || part == "pedalKeys" { TRANSPARENT_KEY } else { TRANSPARENT_LED };
    Value::Array(rows.iter().map(|n| Value::Array(vec![Value::String(fill.to_string()); *n])).collect())
}

/// `doc` with `cells` set in it. A cell names its layer, part and place as `cells` gives them; one on a layer `doc`
/// doesn't have, a host layer, or a place the part doesn't have is left out and returned. A custom keycode's or
/// animation preset's cell set to null removes it.
pub fn with_cells(doc: &Value, cells: &BTreeMap<String, Value>) -> (Value, Vec<String>) {
    let mut doc = doc.clone();
    let mut left_out = Vec::new();
    let (named, cells): (BTreeMap<&String, &Value>, BTreeMap<&String, &Value>) = cells.iter().partition(|(c, _)| is_named_cell(c));
    for (section, prefix) in NAMED {
        let mine: Vec<(&&String, &&Value)> = named.iter().filter(|(c, _)| c.starts_with(prefix)).collect();
        let Some(obj) = doc.as_object_mut().filter(|_| !mine.is_empty()) else { continue };
        let map = obj.entry(section).or_insert_with(|| Value::Object(Map::new()));
        if let Some(map) = map.as_object_mut() {
            for (cell, value) in mine {
                let name = &cell[prefix.len()..];
                if value.is_null() {
                    map.remove(name);
                } else {
                    map.insert(name.to_string(), (**value).clone());
                }
            }
        }
    }
    let parts = parts();
    let Some(layers) = doc.get_mut("layers").and_then(|l| l.as_array_mut()) else {
        return (doc, cells.keys().map(|c| c.to_string()).collect());
    };
    for (cell, value) in cells {
        let (cell, value) = (cell.to_string(), value.clone());
        let bits: Vec<&str> = cell.split('.').collect();
        if let [layer, field] = bits[..] {
            match layers.iter_mut().find(|l| layer_name(l) == layer).and_then(|l| l.as_object_mut()) {
                Some(obj) if LAYER_FIELDS.contains(&field) => {
                    obj.insert(field.to_string(), value.clone());
                }
                _ => left_out.push(cell.clone()),
            }
            continue;
        }
        let [layer, part, row, col] = bits[..] else {
            left_out.push(cell.clone());
            continue;
        };
        let (Ok(row), Ok(col)) = (row.parse::<usize>(), col.parse::<usize>()) else {
            left_out.push(cell.clone());
            continue;
        };
        let Some(rows) = parts.iter().find(|(p, _)| *p == part).map(|(_, r)| r) else {
            left_out.push(cell.clone());
            continue;
        };
        let Some(l) = layers.iter_mut().find(|l| layer_name(l) == layer && !is_host(l)) else {
            left_out.push(cell.clone());
            continue;
        };
        if row >= rows.len() || col >= rows[row] {
            left_out.push(cell.clone());
            continue;
        }
        let Some(obj) = l.as_object_mut() else {
            left_out.push(cell.clone());
            continue;
        };
        let p = obj.entry(part.to_string()).or_insert_with(|| empty_part(part, rows));
        match p.get_mut(row).and_then(|r| r.get_mut(col)) {
            Some(slot) => *slot = value.clone(),
            None => left_out.push(cell.clone()),
        }
    }
    (doc, left_out)
}

// a string as Python's json.dumps writes it (ensure_ascii), so a file the host writes is byte for byte gen-layers.py's
fn py_string(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{08}' => out.push_str("\\b"),
            '\u{0c}' => out.push_str("\\f"),
            c if (c as u32) < 0x20 || (c as u32) > 0x7e => {
                let mut buf = [0u16; 2];
                for unit in c.encode_utf16(&mut buf) {
                    out.push_str(&format!("\\u{unit:04x}"));
                }
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

// any json value as json.dumps writes it with its default separators; objects in the order given
fn py_value(v: &Value) -> String {
    match v {
        Value::String(s) => py_string(s),
        Value::Array(a) => format!("[{}]", a.iter().map(py_value).collect::<Vec<_>>().join(", ")),
        Value::Object(m) => format!("{{{}}}", m.iter().map(|(k, v)| format!("{}: {}", py_string(k), py_value(v))).collect::<Vec<_>>().join(", ")),
        other => other.to_string(),
    }
}

// homeBase as gen-layers.py writes it: name, then id; template: id, then version
fn fields_line(v: &Value, keys: &[&str]) -> String {
    let mut fields = Vec::new();
    for key in keys {
        if let Some(v) = v.get(key) {
            fields.push(format!("{}: {}", py_string(key), py_value(v)));
        }
    }
    format!("{{{}}}", fields.join(", "))
}

/// layers.json as gen-layers.py's `--format` writes it (canonical_json): one row per line, so a change to a key is a
/// one-line diff in the repo. Keep them in step.
pub fn format(doc: &Value) -> Vec<u8> {
    let mut lines = vec!["{".to_string(), format!("  \"version\": {},", doc.get("version").map(|v| v.to_string()).unwrap_or("1".into()))];
    // the template and version the board came from (the firmware's board-templates.md)
    if let Some(t) = doc.get(TEMPLATE).filter(|v| v.is_object()) {
        lines.push(format!("  \"{TEMPLATE}\": {},", fields_line(t, &["id", "version"])));
    }
    if let Some(hb) = doc.get("homeBase").filter(|v| v.is_object()) {
        lines.push(format!("  \"homeBase\": {},", fields_line(hb, &["name", "id"])));
    }
    lines.push("  \"layers\": [".to_string());
    let layers = layer_list(doc);
    for (i, layer) in layers.iter().enumerate() {
        let mut fields = vec![format!("\"name\": {}", py_string(layer_name(layer)))];
        if is_host(layer) {
            fields.push("\"host\": true".to_string());
        }
        for field in LAYER_FIELDS {
            if let Some(v) = layer.get(field) {
                fields.push(format!("\"{field}\": {}", py_value(v)));
            }
        }
        if !is_host(layer) {
            for (part, _) in parts() {
                let Some(rows) = layer.get(part).and_then(|p| p.as_array()) else { continue };
                let inner: Vec<String> = rows.iter().map(|r| format!("        {}", py_value(r))).collect();
                fields.push(format!("\"{part}\": [\n{}\n      ]", inner.join(",\n")));
            }
        }
        let comma = if i + 1 < layers.len() { "," } else { "" };
        lines.push(format!("    {{\n      {}\n    }}{comma}", fields.join(",\n      ")));
    }
    // the custom keycodes, then the animation presets: one a line by name, each entry's fields sorted
    // (json.dumps(sort_keys=True))
    lines.push("  ]".to_string());
    for (section, _) in NAMED {
        let Some(map) = doc.get(section).and_then(|k| k.as_object()) else { continue };
        if let Some(last) = lines.last_mut() {
            last.push(',');
        }
        if map.is_empty() {
            lines.push(format!("  \"{section}\": {{}}"));
            continue;
        }
        lines.push(format!("  \"{section}\": {{"));
        let inner: Vec<String> = map.iter().map(|(k, v)| format!("    {}: {}", py_string(k), py_value(v))).collect();
        lines.push(inner.join(",\n"));
        lines.push("  }".to_string());
    }
    lines.extend(["}".to_string(), String::new()]);
    lines.join("\n").into_bytes()
}

/// layer-names.json: each colour name's `[h, s]`, in the file's order, and the keymap's `#define`s.
#[derive(Default, Debug)]
pub struct Names {
    pub colours: Vec<(String, (u8, u8))>,
    pub defines: BTreeMap<String, String>,
}

impl Names {
    pub fn parse(v: &Value) -> Names {
        let colours = v
            .get("colours")
            .and_then(|c| c.as_array())
            .map(|a| {
                a.iter()
                    .filter_map(|c| {
                        let name = c.get("name")?.as_str()?.to_string();
                        let vals = c.get("values")?.as_array()?;
                        let part = |i: usize| vals.get(i).and_then(|x| x.as_u64()).filter(|n| *n <= 255).map(|n| n as u8);
                        Some((name, (part(0)?, part(1)?)))
                    })
                    .collect()
            })
            .unwrap_or_default();
        let defines = v
            .get("defines")
            .and_then(|d| d.as_object())
            .map(|m| m.iter().filter_map(|(k, v)| Some((k.clone(), v.as_str()?.to_string()))).collect())
            .unwrap_or_default();
        Names { colours, defines }
    }

    // a colour's name from its value: the first name the file gives it that isn't one of the special leds
    fn name_of(&self, hs: (u8, u8)) -> Option<&str> {
        self.colours.iter().find(|(n, v)| *v == hs && !SPECIAL_LEDS.contains(&n.as_str())).map(|(n, _)| n.as_str())
    }

    pub fn colour_map(&self) -> HashMap<String, (u8, u8)> {
        self.colours.iter().cloned().collect()
    }
}

pub struct FactoryMerge {
    pub doc: Value,
    pub not_taken: Vec<String>, // factory changes not taken, because the current file had changed those cells
    pub left_out: Vec<String>,  // the current file's cells on layers the new firmware doesn't have
}

/// A new factory file, merged into the keyboard's layers.json, the current file winning (layers-on-keyboard.md, "A new
/// factory file"): a cell unchanged since the old factory file takes the new one's; a cell changed in the current file
/// keeps it, and is listed in `not_taken` if the factory changed it too, differently. The layers are the new file's,
/// since they're the firmware's, and so is its template (the template and version it was built from); the current
/// file's other fields (homeBase, and its template when the new file names none) are kept. With no old factory file to
/// tell an edited cell from an untouched one, every cell the current file has is kept.
///
/// Custom keycodes are the user's as much as the factory's: one only the current file has is kept (one the old
/// factory file had too, unchanged, was taken out of the firmware, and goes), and a factory keycode the user deleted
/// stays deleted unless the new factory file changed it.
pub fn factory_merge(old: Option<&Value>, current: &Value, new: &Value) -> FactoryMerge {
    let (cur, fresh) = (cells(current), cells(new));
    let before = old.map(cells);
    let mut out = BTreeMap::new();
    let mut not_taken = Vec::new();
    for (cell, value) in cur.iter().filter(|(c, _)| is_named_cell(c) && !fresh.contains_key(*c)) {
        let dropped = before.as_ref().and_then(|b| b.get(cell)) == Some(value);
        if !dropped {
            out.insert(cell.clone(), value.clone());
        }
    }
    for (cell, n) in &fresh {
        if is_named_cell(cell) && !cur.contains_key(cell) {
            match before.as_ref().map(|b| b.get(cell)) {
                Some(Some(o)) if o == n => continue, // deleted by the user, and the factory's is the same
                _ => {}
            }
        }
        let value = match (cur.get(cell), before.as_ref().map(|b| b.get(cell))) {
            (None, _) => n,                      // a cell the current file doesn't have: a new layer or part
            (Some(c), None) => c,                // no old factory file: keep what's there
            (Some(c), Some(o)) if Some(c) == o => n, // untouched: the new default
            (Some(c), Some(o)) => {
                if o != Some(n) && c != n {
                    not_taken.push(cell.clone());
                }
                c
            }
        };
        out.insert(cell.clone(), value.clone());
    }
    let left_out: Vec<String> = cur.keys().filter(|c| !fresh.contains_key(*c) && !is_named_cell(c)).cloned().collect();
    let mut shape = new.clone();
    if let Some(doc) = shape.as_object_mut() {
        doc.remove(KEYCODES); // the cells above say which there are
        doc.remove(ANIMATIONS);
    }
    if let (Some(doc), Some(cur)) = (shape.as_object_mut(), current.as_object()) {
        let new_template = new.get(TEMPLATE).is_some();
        for (k, v) in cur {
            if k != "layers" && k != "version" && k != KEYCODES && k != ANIMATIONS && !(k == TEMPLATE && new_template) {
                doc.insert(k.clone(), v.clone());
            }
        }
    }
    let (doc, _) = with_cells(&shape, &out);
    FactoryMerge { doc, not_taken, left_out }
}

/// Whether a new factory file is merged into the board on its own (the firmware's board-templates.md, phase 4): from
/// firmware built from a template, a flash changes only the firmware, and Settings' Upgrade is how the board takes a
/// new version; except when the layers differ (a major version, which the firmware's layers have to match), or the
/// file names no template (firmware from before templates), when it's merged as before.
pub fn factory_merges(current: &Value, new: &Value) -> bool {
    let names = |d: &Value| layer_list(d).iter().map(|l| layer_name(l).to_string()).collect::<Vec<_>>();
    new.get(TEMPLATE).is_none() || names(current) != names(new)
}

/// The old layers overlay (layers-overlay.json) applied to a layers.json, for the migration: its cells set in it, a
/// led `[h, s, "NAME"]` by its name, `[h, s]` by the colour name with that value, or as `[h, s]` when no name has it
/// (gen-layers.py takes a led `[h, s]`). A cell that can't be written in layers.json's terms (a layer it doesn't
/// have) is left out and returned, with why.
pub fn apply_overlay(doc: &Value, overlay: &Value, names: &Names) -> (Value, Vec<String>) {
    let mut set = BTreeMap::new();
    let mut left_out = Vec::new();
    let empty = Map::new();
    for (cell, value) in overlay.get("cells").and_then(|c| c.as_object()).unwrap_or(&empty) {
        let named = match value {
            Value::String(_) => Some(value.clone()),
            Value::Array(a) if a.len() == 3 && a[2].is_string() => Some(a[2].clone()),
            Value::Array(a) if a.len() == 2 => {
                let part = |v: &Value| v.as_u64().filter(|n| *n <= 255).map(|n| n as u8);
                match (part(&a[0]), part(&a[1])) {
                    (Some(h), Some(s)) if (h, s) == (255, 255) || (h, s) == (254, 255) => None,
                    (Some(h), Some(s)) => Some(names.name_of((h, s)).map(|n| Value::String(n.to_string())).unwrap_or(serde_json::json!([h, s]))),
                    _ => None,
                }
            }
            _ => None,
        };
        match named {
            Some(v) => {
                set.insert(cell.clone(), v);
            }
            None => left_out.push(format!("{cell}: {value} isn't a layers.json value")),
        }
    }
    let (doc, missed) = with_cells(doc, &set);
    left_out.extend(missed.into_iter().map(|c| format!("{c}: layers.json has no such cell")));
    (doc, left_out)
}

/// The cells two layer files differ in, and the layers they're on, for "changed 7 cells on _NAV and _MOUSE".
pub fn changed_cells(from: &Value, to: &Value) -> (Vec<String>, Vec<String>) {
    let (a, b) = (cells(from), cells(to));
    let mut changed: Vec<String> = b.iter().filter(|(k, v)| a.get(*k) != Some(*v)).map(|(k, _)| k.clone()).collect();
    changed.extend(a.keys().filter(|k| !b.contains_key(*k)).cloned());
    changed.sort();
    changed.dedup();
    let mut layers: Vec<String> = changed.iter().filter_map(|c| c.split('.').next()).map(str::to_string).collect();
    layers.dedup();
    (changed, layers)
}

/// The home base switch (layers-on-keyboard.md, "Home base and away"): at home base this Mac's layers.json is the
/// firmware repo's; away it's a cache next to the config. From home-base.json, which the menu-bar app writes; without
/// one, this Mac is the home base if the repo is in its default place.
#[derive(Debug, Clone, PartialEq)]
pub struct HomeBase {
    pub home: bool,
    pub repo: PathBuf,
}

impl HomeBase {
    pub fn read(config_dir: &Path) -> HomeBase {
        let default_repo = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default().join(DEFAULT_REPO);
        let file: Option<Value> = std::fs::read(config_dir.join(HOME_BASE_FILE)).ok().and_then(|d| serde_json::from_slice(&d).ok());
        let repo = file.as_ref().and_then(|f| f.get("repo")).and_then(|r| r.as_str()).map(PathBuf::from).unwrap_or(default_repo);
        let home = match file.as_ref().and_then(|f| f.get("homeBase")).and_then(|h| h.as_bool()) {
            Some(h) => h,
            None => repo.join(REPO_LAYERS).exists(),
        };
        HomeBase { home, repo }
    }

    /// This Mac's copy of layers.json: the repo's at home base, the cache next to the config away.
    pub fn layers_path(&self, config_dir: &Path) -> PathBuf {
        if self.home {
            self.repo.join(REPO_LAYERS)
        } else {
            config_dir.join(LAYERS_FILE)
        }
    }

    /// Turns the switch off: another Mac became the home base (`by`, its homeBase), so this one is away now. The repo
    /// is left as it is.
    pub fn hand_over(&mut self, config_dir: &Path, by: &Value) {
        self.home = false;
        let file = serde_json::json!({
            "homeBase": false,
            "repo": self.repo.to_string_lossy(),
            "handedOverTo": by,
            "handedOverAt": crate::sync::now(),
        });
        if let Err(e) = crate::sync::write_file(&config_dir.join(HOME_BASE_FILE), &serde_json::to_vec_pretty(&file).unwrap_or_default()) {
            tracing::warn!("layers: couldn't write {HOME_BASE_FILE}: {e}");
        }
    }
}

/// The homeBase a layers.json names, if it names one with an id.
pub fn home_base_of(doc: &Value) -> Option<&Value> {
    doc.get("homeBase").filter(|h| h.get("id").and_then(|i| i.as_str()).is_some_and(|i| !i.is_empty()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn layer(name: &str, key: &str, led: &str) -> Value {
        json!({
            "name": name,
            "keys": KEY_ROWS.iter().map(|n| vec![key; *n]).collect::<Vec<_>>(),
            "leds": LED_ROWS.iter().map(|n| vec![led; *n]).collect::<Vec<_>>(),
            "dpad": vec![vec![led; 4]; 2],
            "encoders": vec![vec![key; 2]; ENCODERS],
        })
    }

    fn doc() -> Value {
        json!({ "version": 1, "layers": [layer("_QWERTY", "KC_A", "CYAN"), { "name": "_APP", "host": true }, layer("_NAV", "_______", "___t___")] })
    }

    fn set(doc: &Value, pairs: &[(&str, &str)]) -> Value {
        let cells = pairs.iter().map(|(k, v)| (k.to_string(), json!(v))).collect();
        let (out, missed) = with_cells(doc, &cells);
        assert!(missed.is_empty(), "{missed:?}");
        out
    }

    #[test]
    fn cells_round_trip() {
        let d = doc();
        let c = cells(&d);
        // two layers of 74 keys, 58 leds, 8 dpad leds, 12 encoder turns, 18 encoder leds; none for _APP
        assert_eq!(c.len(), 2 * (74 + 58 + 8 + 12 + 18));
        assert_eq!(c["_QWERTY.keys.6.9"], json!("KC_A"));
        assert_eq!(c["_NAV.encoderLeds.5.2"], json!("___t___"), "no encoderLeds: all transparent");
        assert!(!c.keys().any(|k| k.starts_with("_APP.")));
        let changed = set(&d, &[("_NAV.keys.0.1", "KC_B"), ("_NAV.encoderLeds.2.0", "GREEN")]);
        assert_eq!(cells(&changed)["_NAV.keys.0.1"], json!("KC_B"));
        assert_eq!(changed["layers"][2]["encoderLeds"][2][0], json!("GREEN"), "encoderLeds made, then set");
        assert_eq!(changed["layers"][2]["encoderLeds"][2][1], json!("___t___"));
        let (_, missed) = with_cells(&d, &BTreeMap::from([("_APP.keys.0.0".to_string(), json!("KC_A")), ("_GONE.keys.0.0".to_string(), json!("KC_A")), ("_NAV.keys.4.10".to_string(), json!("KC_A"))]));
        assert_eq!(missed.len(), 3);
    }

    // the pedals' parts: none without them, made by a set, kept by format, after encoderLeds
    #[test]
    fn pedal_parts() {
        let d = doc();
        assert!(!cells(&d).keys().any(|k| is_pedal_cell(k)), "no pedal part, no pedal cells");
        let changed = set(&d, &[("_QWERTY.pedalKeys.1.2", "MO(_MGMT)"), ("_QWERTY.pedalLeds.0.0", "ORANGE")]);
        let q = &changed["layers"][0];
        assert_eq!(q["pedalKeys"], json!([["_______", "_______", "_______", "_______"], ["_______", "_______", "MO(_MGMT)", "_______"]]));
        assert_eq!(q["pedalLeds"][0][0], json!("ORANGE"));
        assert_eq!(q["pedalLeds"][1][3], json!("___t___"));
        assert!(changed["layers"][2].get("pedalKeys").is_none(), "only the layer set gets one");
        let c = cells(&changed);
        assert_eq!(c.keys().filter(|k| is_pedal_cell(k)).count(), 16);
        assert!(is_pedal_cell("_QWERTY.pedalLeds.0.0") && !is_pedal_cell("_QWERTY.leds.0.0"));
        let (_, missed) = with_cells(&d, &BTreeMap::from([("_QWERTY.pedalKeys.2.0".to_string(), json!("KC_A")), ("_QWERTY.pedalKeys.0.4".to_string(), json!("KC_A"))]));
        assert_eq!(missed.len(), 2, "a third foot, a fifth pedal");
        let text = String::from_utf8(format(&changed)).unwrap();
        let (e, k) = (text.find("\"encoders\"").unwrap(), text.find("\"pedalKeys\"").unwrap());
        assert!(e < k && k < text.find("\"pedalLeds\"").unwrap(), "after the keyboard's parts");
        let back: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(cells(&back), c, "format keeps them");
    }

    // the wing panel's leds: none without them, made by a set, kept by format, after the pedals' parts
    #[test]
    fn panel_parts() {
        let d = doc();
        assert!(!cells(&d).keys().any(|k| is_panel_cell(k)), "no panel part, no panel cells");
        let changed = set(&d, &[("_QWERTY.panelLeds.1.0", "PURPLE"), ("_QWERTY.pedalLeds.0.0", "ORANGE")]);
        let q = &changed["layers"][0];
        assert_eq!(q["panelLeds"], json!([["___t___", "___t___"], ["PURPLE", "___t___"]]));
        assert!(changed["layers"][2].get("panelLeds").is_none(), "only the layer set gets one");
        let c = cells(&changed);
        assert_eq!(c.keys().filter(|k| is_panel_cell(k)).count(), 4);
        assert!(is_panel_cell("_QWERTY.panelLeds.0.1") && !is_panel_cell("_QWERTY.pedalLeds.0.1"));
        let (_, missed) = with_cells(&d, &BTreeMap::from([("_QWERTY.panelLeds.2.0".to_string(), json!("RED")), ("_QWERTY.panelLeds.0.2".to_string(), json!("RED"))]));
        assert_eq!(missed.len(), 2, "a third half, a third led");
        let text = String::from_utf8(format(&changed)).unwrap();
        assert!(text.find("\"pedalLeds\"").unwrap() < text.find("\"panelLeds\"").unwrap(), "after the pedals' parts");
        let back: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(cells(&back), c, "format keeps them");
    }

    // a layer's label and colour: cells of their own on any layer, the host's too; set, formatted and merged like the rest
    #[test]
    fn label_and_colour() {
        let mut d = doc();
        d["layers"][0]["label"] = json!("QWERTY");
        d["layers"][0]["colour"] = json!([25, 25]);
        d["layers"][1]["colour"] = json!("WHITE");
        let c = cells(&d);
        assert_eq!(c["_QWERTY.label"], json!("QWERTY"));
        assert_eq!(c["_QWERTY.colour"], json!([25, 25]));
        assert_eq!(c["_APP.colour"], json!("WHITE"), "the host layer's own fields");
        assert!(!c.contains_key("_NAV.label"), "not filled in when absent");
        assert!(is_layer_field("_APP.colour") && !is_layer_field("_APP.keys.0.0") && !is_layer_field("_APP.name"));
        let (changed, missed) = with_cells(&d, &BTreeMap::from([
            ("_NAV.label".to_string(), json!("ARROWS")),
            ("_APP.label".to_string(), json!("APPS")),
            ("_NAV.name".to_string(), json!("_X")),
            ("_GONE.label".to_string(), json!("X")),
        ]));
        assert_eq!(missed, vec!["_GONE.label".to_string(), "_NAV.name".to_string()]);
        assert_eq!(changed["layers"][2]["label"], json!("ARROWS"));
        assert_eq!(changed["layers"][1]["label"], json!("APPS"));
        let text = String::from_utf8(format(&changed)).unwrap();
        assert!(text.contains("      \"name\": \"_APP\",\n      \"host\": true,\n      \"label\": \"APPS\",\n      \"colour\": \"WHITE\"\n"), "{text}");
        assert!(text.contains("      \"name\": \"_QWERTY\",\n      \"label\": \"QWERTY\",\n      \"colour\": [25, 25],\n      \"keys\""), "{text}");
        let back: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(cells(&back), cells(&changed));
        // a new factory label is taken on an untouched layer, an edited one kept
        let new = with_cells(&d, &BTreeMap::from([("_QWERTY.label".to_string(), json!("BASE")), ("_NAV.label".to_string(), json!("NAV"))])).0;
        let m = factory_merge(Some(&d), &changed, &new);
        assert_eq!(cells(&m.doc)["_QWERTY.label"], json!("BASE"));
        assert_eq!(cells(&m.doc)["_NAV.label"], json!("ARROWS"));
    }

    // gen-layers.py's canonical_json, on a small file
    #[test]
    fn format_is_gen_layers() {
        let d = json!({
            "version": 1,
            "homeBase": { "id": "a1b2", "name": "ChrisPro" },
            "template": { "version": "1.0.0", "id": "arcboard-mk22" },
            "layers": [ { "name": "_APP", "host": true }, { "name": "_X", "keys": [["KC_A", "LT(0,KC_N)"], ["KC_\"Q"]], "dpad": [["CYAN", [20, 200]]] } ]
        });
        let want = "{\n  \"version\": 1,\n  \"template\": {\"id\": \"arcboard-mk22\", \"version\": \"1.0.0\"},\n  \"homeBase\": {\"name\": \"ChrisPro\", \"id\": \"a1b2\"},\n  \"layers\": [\n    {\n      \"name\": \"_APP\",\n      \"host\": true\n    },\n    {\n      \"name\": \"_X\",\n      \"keys\": [\n        [\"KC_A\", \"LT(0,KC_N)\"],\n        [\"KC_\\\"Q\"]\n      ],\n      \"dpad\": [\n        [\"CYAN\", [20, 200]]\n      ]\n    }\n  ]\n}\n";
        assert_eq!(String::from_utf8(format(&d)).unwrap(), want);
        assert_eq!(py_string("é"), "\"\\u00e9\"");
    }

    // the firmware repo's own layers.json comes back byte for byte (skipped on a Mac without the repo)
    #[test]
    fn format_matches_the_repo_file() {
        let path = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default().join(DEFAULT_REPO).join(REPO_LAYERS);
        let Ok(bytes) = std::fs::read(&path) else { return };
        let v: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(String::from_utf8(format(&v)).unwrap(), String::from_utf8(bytes).unwrap());
    }

    // the led animations: a layer's parts after the panel's, a tuned cell's fields sorted, the presets after the
    // keycodes; as gen-layers.py's --format-board writes them (skipped on a Mac without the repo)
    #[test]
    fn animations_format_as_gen_layers() {
        let mut d: Value = {
            let path = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default().join(DEFAULT_REPO).join(REPO_LAYERS);
            let Ok(bytes) = std::fs::read(&path) else { return };
            serde_json::from_slice(&bytes).unwrap()
        };
        // the board's own animations out first, so the test sets every one there is
        for layer in d["layers"].as_array_mut().unwrap() {
            for part in ANIM_PARTS.iter().chain(&TURN_PARTS).chain([&LAYER_ANIMATION]) {
                layer.as_object_mut().unwrap().remove(*part);
            }
        }
        d[ANIMATIONS] = json!({"slow": {"stagger": true, "effect": "breathe", "period": 5000}, "blink": {"effect": "blink"}});
        let cells_set = BTreeMap::from([
            ("_QWERTY.ledAnims.0.3".to_string(), json!("blink")),
            ("_QWERTY.ledAnims.4.0".to_string(), json!({"preset": "slow", "depth": 40})),
            ("_NAV.dpadAnims.1.2".to_string(), json!("slow")),
            ("_NAV.animation".to_string(), json!({"preset": "blink", "targets": ["fin", "wled"], "period": 800})),
            ("_SYMBOLS.animation".to_string(), json!("slow")),
            ("_NAV.encoderAnims.0.4".to_string(), json!({"preset": "slow", "depth": 60})),
            ("_NAV.encoderTurns.0.0".to_string(), json!("meter")),
            ("animations.gone".to_string(), Value::Null),
        ]);
        let (d, missed) = with_cells(&d, &cells_set);
        assert!(missed.is_empty(), "{missed:?}");
        assert!(cells(&d).keys().any(|k| is_anim_cell(k)) && cells(&d).contains_key("animations.slow"));
        assert!(d["layers"][0]["dpadAnims"].is_null(), "only the parts set");
        let text = String::from_utf8(format(&d)).unwrap();
        assert!(text.contains("[{\"depth\": 40, \"preset\": \"slow\"}, \"___t___\""), "a tuned cell's fields sorted");
        assert!(text.contains("\"animation\": {\"period\": 800, \"preset\": \"blink\", \"targets\": [\"fin\", \"wled\"]}"), "a layer's own");
        let tmp = std::env::temp_dir().join(format!("qmk-anim-format-{}.json", std::process::id()));
        std::fs::write(&tmp, &text).unwrap();
        let gen = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default().join(DEFAULT_REPO).join(REPO_LAYERS).with_file_name("gen-layers.py");
        let ran = std::process::Command::new("python3").arg(&gen).arg("--format-board").arg(&tmp).output();
        let after = std::fs::read_to_string(&tmp).unwrap();
        let _ = std::fs::remove_file(&tmp);
        let Ok(ran) = ran else { return };
        assert!(ran.status.success(), "{}", String::from_utf8_lossy(&ran.stderr));
        assert_eq!(after, text);
    }

    // a layer's trackball (the firmware's trackball-and-haptics.md, T1): one line after animation, its keys sorted, as
    // gen-layers.py's --format-board writes it, and gen-layers.py's check takes it (skipped on a Mac without the repo)
    #[test]
    fn trackball_formats_as_gen_layers() {
        let path = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default().join(DEFAULT_REPO).join(REPO_LAYERS);
        let Ok(bytes) = std::fs::read(&path) else { return };
        let d: Value = serde_json::from_slice(&bytes).unwrap();
        let set = BTreeMap::from([
            ("_NAV.trackball".to_string(), json!({"right": {"mode": "scroll", "invertY": true, "divisor": 4}, "automouse": {"on": false}})),
            ("_QWERTY.trackball".to_string(), json!({"left": {"cpi": 400, "mode": "pointer"}})),
        ]);
        let (d, missed) = with_cells(&d, &set);
        assert!(missed.is_empty(), "{missed:?}");
        let text = String::from_utf8(format(&d)).unwrap();
        assert!(
            text.contains("\"trackball\": {\"automouse\": {\"on\": false}, \"right\": {\"divisor\": 4, \"invertY\": true, \"mode\": \"scroll\"}}"),
            "one line, keys sorted"
        );
        let tmp = std::env::temp_dir().join(format!("qmk-trackball-format-{}.json", std::process::id()));
        std::fs::write(&tmp, &text).unwrap();
        let gen = path.with_file_name("gen-layers.py");
        let ran = std::process::Command::new("python3").arg(&gen).arg("--format-board").arg(&tmp).output();
        let after = std::fs::read_to_string(&tmp).unwrap();
        let _ = std::fs::remove_file(&tmp);
        let Ok(ran) = ran else { return };
        assert!(ran.status.success(), "{}", String::from_utf8_lossy(&ran.stderr));
        assert_eq!(after, text);
    }

    // a layer's haptics (the firmware's trackball-and-haptics.md, T2): the field one line after trackball, the parts
    // after the pedals' animations, a cell's object on its row with its keys sorted, as gen-layers.py's --format-board
    // writes them, and gen-layers.py's checks take them (skipped on a Mac without the repo)
    #[test]
    fn haptics_format_as_gen_layers() {
        let path = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default().join(DEFAULT_REPO).join(REPO_LAYERS);
        let Ok(bytes) = std::fs::read(&path) else { return };
        let mut d: Value = serde_json::from_slice(&bytes).unwrap();
        // from a board with none (the repo's is a working copy, which may have some)
        for layer in d["layers"].as_array_mut().unwrap() {
            let layer = layer.as_object_mut().unwrap();
            for key in ["haptic", "haptics", "encoderHaptics"] {
                layer.remove(key);
            }
        }
        let set = BTreeMap::from([
            ("_NAV.haptic".to_string(), json!({"when": "both", "keys": "SOFT_BUMP_60"})),
            ("_NAV.haptics.1.2".to_string(), json!("OFF")),
            ("_NAV.haptics.6.0".to_string(), json!({"when": "release", "effect": "STRONG_CLICK_100"})),
            ("_NAV.encoderHaptics.2.0".to_string(), json!("SHARP_CLICK_30")),
        ]);
        let (d, missed) = with_cells(&d, &set);
        assert!(missed.is_empty(), "{missed:?}");
        let text = String::from_utf8(format(&d)).unwrap();
        assert!(text.contains("\"haptic\": {\"keys\": \"SOFT_BUMP_60\", \"when\": \"both\"}"), "one line, keys sorted");
        assert!(text.contains("[{\"effect\": \"STRONG_CLICK_100\", \"when\": \"release\"}, \"___t___\""), "a cell's object on its row");
        // a part filled in is all ___t___ where nothing was set
        let cells = cells(&d);
        assert_eq!(cells.get("_NAV.haptics.0.0"), Some(&json!("___t___")));
        assert_eq!(cells.get("_NAV.encoderHaptics.2.1"), Some(&json!("___t___")));
        assert!(!cells.contains_key("_QWERTY.haptics.0.0"), "not filled in where a layer has none");
        let tmp = std::env::temp_dir().join(format!("qmk-haptics-format-{}.json", std::process::id()));
        std::fs::write(&tmp, &text).unwrap();
        let gen = path.with_file_name("gen-layers.py");
        let ran = std::process::Command::new("python3").arg(&gen).arg("--format-board").arg(&tmp).output();
        let after = std::fs::read_to_string(&tmp).unwrap();
        let _ = std::fs::remove_file(&tmp);
        let Ok(ran) = ran else { return };
        assert!(ran.status.success(), "{}", String::from_utf8_lossy(&ran.stderr));
        assert_eq!(after, text);
    }

    // and the image's factory file, which gen-layers.py writes from the template (its --factory), and the menu-bar
    // app's LayerFile.swift the same (skipped on a Mac without the repo)
    #[test]
    fn format_matches_the_factory_file() {
        let path = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default().join(DEFAULT_REPO).join(REPO_TEMPLATE);
        let Ok(gen) = std::process::Command::new("python3").arg(path.parent().unwrap().join("../../keymaps/christrotter/gen-layers.py")).arg("--factory").output() else { return };
        if !gen.status.success() {
            return;
        }
        let v: Value = serde_json::from_slice(&gen.stdout).unwrap();
        assert_eq!(v[TEMPLATE]["id"], json!("arcboard-mk22"));
        assert_eq!(String::from_utf8(format(&v)).unwrap(), String::from_utf8(gen.stdout).unwrap());
    }

    // layers-on-keyboard.md's table: untouched takes the new default; changed here and not in the factory keeps it;
    // changed in both keeps the current and lists it; a layer the new firmware doesn't have is left out
    #[test]
    fn factory_merge_table() {
        let old = doc();
        let new = set(&old, &[("_QWERTY.keys.0.0", "KC_1"), ("_QWERTY.keys.0.2", "KC_3"), ("_QWERTY.keys.0.3", "KC_4")]);
        let mut current = set(&old, &[("_QWERTY.keys.0.1", "KC_X"), ("_QWERTY.keys.0.2", "KC_Y"), ("_QWERTY.keys.0.3", "KC_4")]);
        current["homeBase"] = json!({ "name": "ChrisPro", "id": "a1" });
        current["layers"].as_array_mut().unwrap().push(layer("_GONE", "KC_Z", "RED"));
        let m = factory_merge(Some(&old), &current, &new);
        let c = cells(&m.doc);
        assert_eq!(c["_QWERTY.keys.0.0"], json!("KC_1"), "untouched: the new default");
        assert_eq!(c["_QWERTY.keys.0.1"], json!("KC_X"), "changed here only: kept");
        assert_eq!(c["_QWERTY.keys.0.2"], json!("KC_Y"), "changed in both: the current file wins");
        assert_eq!(c["_QWERTY.keys.0.3"], json!("KC_4"), "changed the same way in both");
        assert_eq!(m.not_taken, vec!["_QWERTY.keys.0.2".to_string()]);
        assert_eq!(m.left_out.len(), 74 + 58 + 8 + 12 + 18, "every _GONE cell");
        assert!(!c.keys().any(|k| k.starts_with("_GONE.")));
        assert_eq!(m.doc["homeBase"]["name"], json!("ChrisPro"), "the current file's homeBase is kept");
        // the template: the new factory file's, the firmware's; the current one's when the new file has none
        current["template"] = json!({ "id": "arcboard-mk22", "version": "1.0.0" });
        let mut newer = new.clone();
        newer["template"] = json!({ "id": "arcboard-mk22", "version": "1.1.0" });
        assert_eq!(factory_merge(Some(&old), &current, &newer).doc["template"]["version"], json!("1.1.0"));
        assert_eq!(factory_merge(Some(&old), &current, &new).doc["template"]["version"], json!("1.0.0"));
        // the firmware reseeded an untouched file: nothing changes, nothing listed
        let m = factory_merge(Some(&old), &new, &new);
        assert_eq!((cells(&m.doc), m.not_taken.len()), (cells(&new), 0));
        // no old factory file: every current cell kept
        let m = factory_merge(None, &current, &new);
        assert_eq!(cells(&m.doc)["_QWERTY.keys.0.0"], json!("KC_A"));
    }

    #[test]
    fn a_template_factory_file_merges_only_for_new_layers() {
        let old = doc();
        let mut new = set(&old, &[("_QWERTY.keys.0.0", "KC_1")]);
        assert!(factory_merges(&old, &new), "no template: merged as before");
        new["template"] = json!({ "id": "arcboard-mk22", "version": "1.1.0" });
        assert!(!factory_merges(&old, &new), "a template's, the same layers: the board stays on its version");
        new["layers"].as_array_mut().unwrap().push(layer("_NEW", "KC_Z", "RED"));
        assert!(factory_merges(&old, &new), "other layers: merged, the firmware's layers are these");
    }

    #[test]
    fn overlay_applied_keeps_the_effective_layers() {
        let names = Names::parse(&json!({ "colours": [ { "name": "___t___", "values": [255, 255] }, { "name": "GREEN", "values": [85, 255] }, { "name": "CYAN", "values": [128, 255] } ] }));
        let overlay = json!({
            "version": 1,
            "defines": { "KC_TAB_R": "LGUI(LALT(KC_RIGHT))" },
            "cells": {
                "_QWERTY.encoders.0.0": "KC_TAB_R",
                "_QWERTY.encoderLeds.0.0": [128, 255, "CYAN"],
                "_QWERTY.encoderLeds.0.1": [85, 255],
                "_QWERTY.leds.0.0": [1, 2],
                "_QWERTY.leds.0.1": [255, 255],
                "_APP.keys.0.0": "KC_A",
            }
        });
        let (out, left_out) = apply_overlay(&doc(), &overlay, &names);
        let c = cells(&out);
        assert_eq!(c["_QWERTY.encoders.0.0"], json!("KC_TAB_R"));
        assert_eq!(c["_QWERTY.encoderLeds.0.0"], json!("CYAN"));
        assert_eq!(c["_QWERTY.encoderLeds.0.1"], json!("GREEN"), "[h, s] by the colour with that value");
        assert_eq!(c["_QWERTY.leds.0.0"], json!([1, 2]), "a colour with no name as [h, s], as gen-layers.py takes it");
        assert_eq!(c["_QWERTY.leds.0.1"], json!("CYAN"), "[255, 255] is ___t___'s value, not a colour: left out");
        assert_eq!(left_out.len(), 2, "{left_out:?}");
        let (changed, layers) = changed_cells(&doc(), &out);
        assert_eq!(changed.len(), 4);
        assert_eq!(layers, vec!["_QWERTY".to_string()]);
    }

    fn kc(v: Value) -> BTreeMap<String, Value> {
        v.as_object().unwrap().iter().map(|(k, v)| (format!("keycodes.{k}"), v.clone())).collect()
    }

    #[test]
    fn keycodes_are_cells() {
        let mut d = doc();
        d["keycodes"] = json!({"HOME_E": {"kind": "modTap", "mods": ["ctrl"], "tap": "KC_E"}, "OLD": {"kind": "alias", "keycode": "KC_A"}});
        assert_eq!(cells(&d)["keycodes.HOME_E"]["tap"], json!("KC_E"));
        // null deletes; a new one is added
        let (out, missed) = with_cells(&d, &kc(json!({"OLD": null, "NEW": {"kind": "alias", "keycode": "KC_B"}})));
        assert!(missed.is_empty(), "{missed:?}");
        assert_eq!(out["keycodes"].as_object().unwrap().keys().collect::<Vec<_>>(), vec!["HOME_E", "NEW"]);
        // one a line by name, each entry's fields sorted, after the layers
        let text = String::from_utf8(format(&out)).unwrap();
        assert!(text.ends_with("  ],\n  \"keycodes\": {\n    \"HOME_E\": {\"kind\": \"modTap\", \"mods\": [\"ctrl\"], \"tap\": \"KC_E\"},\n    \"NEW\": {\"keycode\": \"KC_B\", \"kind\": \"alias\"}\n  }\n}\n"), "{text}");
        let back: Value = serde_json::from_slice(text.as_bytes()).unwrap();
        assert_eq!(cells(&back), cells(&out));
        // without any: no section
        assert!(!String::from_utf8(format(&doc())).unwrap().contains("keycodes"));
    }

    #[test]
    fn a_new_factory_file_keeps_the_users_keycodes() {
        let with = |k: Value| {
            let mut d = doc();
            d["keycodes"] = k;
            d
        };
        let a = |key: &str| json!({"kind": "alias", "keycode": key});
        let old = with(json!({"A": a("KC_1"), "B": a("KC_1"), "C": a("KC_1"), "D": a("KC_1")}));
        // the user changed nothing on A, deleted B and D, left C, and made MINE
        let current = with(json!({"A": a("KC_1"), "C": a("KC_1"), "MINE": a("KC_9")}));
        // the new firmware changed A and D, kept B, and dropped C
        let new = with(json!({"A": a("KC_2"), "B": a("KC_1"), "D": a("KC_3")}));
        let m = factory_merge(Some(&old), &current, &new);
        let k = &m.doc["keycodes"];
        assert_eq!(k["A"], a("KC_2"), "untouched: the new default");
        assert!(k.get("B").is_none(), "deleted, and the factory's is the same: stays deleted");
        assert!(k.get("C").is_none(), "taken out of the firmware, untouched here: goes");
        assert_eq!(k["D"], a("KC_3"), "deleted, but the factory changed it: back");
        assert_eq!(k["MINE"], a("KC_9"), "the user's own");
        assert!(m.left_out.is_empty() && m.not_taken.is_empty(), "{:?} {:?}", m.left_out, m.not_taken);
    }
}
