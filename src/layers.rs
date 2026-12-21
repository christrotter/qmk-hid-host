// The layers overlay: the user's changes to the keyboard's compiled layers, which take effect without flashing. The
// menu-bar app writes them to layers-overlay.json (next to the config) by layer and keycode name; the sync worker keeps
// that file on the keyboard like profiles.json, and builds it into layers.bin, with the numbers the keyboard reports
// for its layers and custom keycodes, which the keyboard reads over its compiled layers. The design and the file
// formats are in the firmware's layers-overlay.md; the keyboard's side is keymaps/christrotter/layers_overlay.c.

use std::collections::{BTreeMap, HashMap};
use std::time::Duration;

use serde_json::Value;
use tokio::sync::broadcast;

use crate::keyboard::requests::{self, Matcher, Policy, Source, REPLIES};
use crate::profiles::{keycode, CustomKeycodes};

pub const LAYERS_TYPE: u8 = 0x10;
pub const OVERLAY_FILE: &str = "layers-overlay.json";
pub const KEYBOARD_FILE: &str = "layers.bin";
pub const STATUS_FILE: &str = "layers-status.json";

const SOURCE_ID: [u8; 2] = [0xBA, 0xCE];
const SUB_INFO: u8 = 0x01;
const SUB_NAME: u8 = 0x02;
// live edits (firmware 5.21.0, _IDENT layers 5; the firmware's live-layer-edits.md): a save's changed cells, shown on
// both halves at once while layers.json and layers.bin follow
const SUB_LIVE_BEGIN: u8 = 0x03;
const SUB_LIVE_ENTRIES: u8 = 0x04;
const SUB_LIVE_COMMIT: u8 = 0x05;
const LIVE_WAIT: Duration = Duration::from_millis(250);
const LIVE_ATTEMPTS: usize = 3; // the whole batch, each time with new ids
const LIVE_PER_PACKET: usize = 4;
/// the most cells one live edit carries (the firmware's LAYERS_LIVE_MAX_ENTRIES); a bigger save goes by the files alone
pub const LIVE_MAX_CELLS: usize = 64;
/// `_IDENT`'s layers byte from which the keyboard takes live edits
pub const LIVE_FROM_IDENT: u8 = 5;
pub const LIVE_OK: u8 = 0;
const LIVE_BAD: u8 = 2;
pub const LIVE_RESULTS: &[&str] = &["ok", "full", "bad", "refused", "other-firmware"];
const REPLY_WAIT: Duration = Duration::from_millis(300);
const ATTEMPTS: usize = 3;

const MAGIC: &[u8; 4] = b"ALAY";
const FORMAT_VERSION: u8 = 1;
// built from every cell of the keyboard's layers.json, the header followed by that file's crc-32: the keyboard uses it
// only while its layers.json is that file (firmware 5.18.0, layers-on-keyboard.md)
const FORMAT_FROM_LAYERS: u8 = 2;
// format 3 (firmware 5.22.0, _IDENT layers 6; the firmware's live-layer-edits.md, phase 3): format 2's header, then the
// crc-32 of the factory layers.json (layers-factory.json, the one the keyboard's compiled layers are built from), and
// only the cells that differ from it
const FORMAT_SPARSE: u8 = 3;
/// `_IDENT`'s layers byte from which the keyboard reads format 3
pub const SPARSE_FROM_IDENT: u8 = 6;
// format 4 (firmware 5.27.0, _IDENT layers 7; the firmware's custom-keycodes.md, phase 2): format 3's header, then the
// keycode section's size (2 bytes) and two zeros; the section (custom_keycodes::keycode_section) follows the cells, and
// the crc at 12-15 covers both
const FORMAT_KEYCODES: u8 = 4;
const KEYCODES_FROM_IDENT: u8 = 7;
const KIND_KEY: u8 = 1;
const KIND_LED: u8 = 2;
const KIND_DPAD: u8 = 3;
const KIND_ENCODER: u8 = 4;
const KIND_ENCODER_LED: u8 = 5; // firmware 5.17.0, _IDENT layers 2
// firmware 5.20.0, _IDENT layers 4: a layer's colour (index 0, then h and s) and its label (index n: characters 2n and
// 2n + 1, 0 past the end), a host layer's (_APP) too
const KIND_LAYER_COLOUR: u8 = 6;
const KIND_LAYER_LABEL: u8 = 7;
// firmware 5.28.0, _IDENT layers 8: a wing panel part's colour (index half * 2 + part: 0 the logo, 1 its surround)
const KIND_PANEL_LED: u8 = 8;
const PANEL_LEDS_FROM_IDENT: u8 = 8;
const ANIMS_FROM_IDENT: u8 = 9;
const LAYER_ANIMS_FROM_IDENT: u8 = 10;
const ENCODER_ANIMS_FROM_IDENT: u8 = 11;
// a layer's trackball settings, entry kind 13 (the firmware's trackball-and-haptics.md, T1; 5.36.0)
const TRACKBALL_FROM_IDENT: u8 = 12;
// haptics per layer, key and encoder turn, entry kinds 14-16 (the firmware's trackball-and-haptics.md, T2; 5.38.0)
const HAPTICS_FROM_IDENT: u8 = 13;
const LABEL_PAIRS: u8 = 4;
// layers.json's shape (the firmware's gen-layers.py): LAYOUT's rows, LEDMAP's rows, 4 dpad leds per half, 6 encoders
pub(crate) const KEY_ROWS: [usize; 7] = [12, 12, 12, 12, 10, 6, 10];
pub(crate) const LED_ROWS: [usize; 5] = [12, 12, 12, 12, 10];
pub(crate) const DPAD_HALF: usize = 4;
pub(crate) const ENCODERS: usize = 6;
pub(crate) const ENCODER_LEDS: usize = 3; // an encoder's own colour, then its ccw and cw turn colours (encoder_leds.h)

// the keyboard's overlay status (layers_overlay.h), as the menu-bar app reads it in layers-status.json
pub const STATUS_NAMES: &[&str] = &["none", "applied", "pending", "other-firmware", "damaged", "refused", "safe-start", "stale"];
pub const STATUS_NONE: u8 = 0;
pub const STATUS_DAMAGED: u8 = 4;
pub const STATUS_STALE: u8 = 7; // a format 2 file built from another layers.json than the keyboard's

/// What the keyboard says about its layers: the id its numbering hashes to (a built file must carry it), its layer
/// names in enum order, which of them the host fills (`_APP`), which the overlay can't set, whether it takes
/// encoder leds (`_IDENT`'s layers byte 2, firmware 5.17.0; an older one would take the whole file as damaged), and
/// whether it takes each layer's label and colour (layers byte 4, firmware 5.20.0; the same), whether it runs
/// behaviours from a keycode section (layers byte 7, firmware 5.27.0), and whether it takes the wing panel's colours
/// (layers byte 8, firmware 5.28.0; an older one would take the file as damaged).
#[derive(Clone, Debug, PartialEq)]
pub struct KeyboardLayers {
    pub layout_id: u32,
    pub names: Vec<String>,
    pub host: Vec<bool>,
    pub encoder_leds: bool,
    pub layer_fields: bool,
    pub keycode_section: bool,
    pub panel_leds: bool,
    /// the led animations, entry kinds 9 and 10 (layers byte 9, firmware 5.30.0; led_anims.rs)
    pub anims: bool,
    /// a layer's own animation, entry kind 11 (layers byte 10, firmware 5.31.0)
    pub layer_anims: bool,
    /// the encoders' animations (kind 9 sub 2) and turn styles (kind 12) (layers byte 11, firmware 5.33.0)
    pub encoder_anims: bool,
    /// a layer's trackball settings, entry kind 13 (layers byte 12, firmware 5.36.0; trackball.rs)
    pub trackball: bool,
    /// haptics per layer, key and encoder turn, entry kinds 14-16 (layers byte 13, firmware 5.38.0; haptics.rs)
    pub haptics: bool,
}

impl KeyboardLayers {
    /// Where this keyboard numbers behaviours from, if it runs them and has listed its own keycodes
    pub fn behaviour_base(&self, custom: &CustomKeycodes) -> Option<u16> {
        self.keycode_section.then(|| crate::custom_keycodes::behaviour_base(custom)).flatten()
    }
}

#[derive(Clone, Debug)]
pub struct Info {
    pub status: u8,
    pub layout_id: u32,
    pub layers: u8,
    pub entries: u16,
    // firmware 5.21.0 (0 before): live edits held, the newest one's number, and the crc-32 of the layers.json the
    // keyboard's layers.bin in use was built from (0: none, or format 1)
    pub live_batches: u8,
    pub live_newest: u8,
    pub from_crc: u32,
}

/// One live edit: the cells (layers.bin's entries) of the host's layers.json (`target`, its crc-32) that differ from
/// the one it was compared with (`base`), for the keyboard with this layout id
#[derive(Clone, Debug, PartialEq)]
pub struct LiveBatch {
    pub number: u8, // 1-255
    pub target: u32,
    pub base: u32,
    pub layout_id: u32,
    pub cells: Vec<[u8; 6]>,
}

/// layers-overlay.json: `{"version": 1, "defines": {name: expression}, "cells": {"_NAV.keys.3.4": "KC_A", ...}}`.
/// A cell is `layer.part.row.column` in layers.json's terms: keys and leds by row and column, dpad by half (0 left) and
/// led, encoders by encoder and direction (0 counter-clockwise, 1 clockwise), encoderLeds by encoder and colour (0 its
/// own, 1 counter-clockwise, 2 clockwise). A key or encoder holds a keycode as layers.json writes one; a led `[h, s]` or `[h, s, "NAME"]` (the name is for the editor) or `"___t___"`, `"___o___"`,
/// `"___b___"`. `defines` holds the keymap's own names the cells use (KC_TAB_R and the like) as the app read them.
#[derive(serde::Deserialize, Default, Debug)]
pub struct Overlay {
    #[serde(default)]
    pub defines: BTreeMap<String, String>,
    #[serde(default)]
    pub cells: BTreeMap<String, Value>,
}

#[derive(Clone)]
pub struct Compiled {
    pub data: Vec<u8>,
    pub entries: usize,
    pub errors: Vec<String>, // cells left out, with why
}

// each identifier in text that `with` names, replaced
fn substitute(text: &str, with: &dyn Fn(&str) -> Option<String>) -> String {
    let mut out = String::with_capacity(text.len());
    let mut word = String::new();
    let flush = |word: &mut String, out: &mut String| {
        if !word.is_empty() {
            out.push_str(&with(word).unwrap_or_else(|| word.clone()));
            word.clear();
        }
    };
    for c in text.chars() {
        if c.is_ascii_alphanumeric() || c == '_' {
            word.push(c);
        } else {
            flush(&mut word, &mut out);
            out.push(c);
        }
    }
    flush(&mut word, &mut out);
    out
}

// a keycode as layers.json writes it: the keymap's defines expanded, layer names made numbers, then as profiles read one
pub(crate) fn resolve_keycode(text: &str, defines: &BTreeMap<String, String>, layers: &HashMap<&str, usize>, custom: &CustomKeycodes) -> Result<u16, String> {
    let mut s = text.to_string();
    for _ in 0..8 {
        let next = substitute(&s, &|w| defines.get(w).cloned());
        if next == s {
            break;
        }
        s = next;
    }
    let s = substitute(&s, &|w| layers.get(w).map(|n| n.to_string()));
    keycode(&s, custom)
}

fn led(value: &Value) -> Result<(u8, u8), String> {
    match value {
        Value::String(s) if s == "___t___" => Ok((255, 255)),
        Value::String(s) if s == "___o___" => Ok((254, 255)),
        Value::String(s) if s == "___b___" => Ok((0, 0)),
        Value::Array(a) if a.len() == 2 || a.len() == 3 => {
            let part = |v: &Value| v.as_u64().filter(|n| *n <= 255).map(|n| n as u8);
            match (part(&a[0]), part(&a[1])) {
                (Some(h), Some(s)) => Ok((h, s)),
                _ => Err("a led's hue and saturation are 0-255".to_string()),
            }
        }
        _ => Err("a led is [h, s], [h, s, \"NAME\"], \"___t___\", \"___o___\" or \"___b___\"".to_string()),
    }
}

// a layer's own field (`_NAV.label`, `_NAV.colour`) as its entries: a colour's one, a label's four, always all four so
// a shorter label leaves nothing of a longer one behind
fn layer_field_entries(cell: &str, value: &Value, layers: &HashMap<&str, usize>) -> Result<Vec<[u8; 6]>, String> {
    let (name, field) = cell.split_once('.').ok_or("not layer.field")?;
    let layer = *layers.get(name).ok_or_else(|| format!("the keyboard has no layer {name}"))? as u8;
    match field {
        "colour" => {
            let (h, s) = crate::profiles::colour_value(value)?;
            Ok(vec![[layer, KIND_LAYER_COLOUR, 0, 0, h, s]])
        }
        "label" => {
            let text = crate::profiles::label(value.as_str().ok_or("a label is text")?);
            let mut bytes = [0u8; 2 * LABEL_PAIRS as usize];
            bytes[..text.len()].copy_from_slice(text.as_bytes());
            Ok((0..LABEL_PAIRS).map(|i| [layer, KIND_LAYER_LABEL, i, 0, bytes[2 * i as usize], bytes[2 * i as usize + 1]]).collect())
        }
        _ => Err(format!("unknown field {field}")),
    }
}

// a wing panel cell (`_NAV.panelLeds.half.part`) as its entry
fn panel_entry(cell: &str, value: &Value, layers: &HashMap<&str, usize>, host: &[bool], led: &dyn Fn(&Value) -> Result<(u8, u8), String>) -> Result<[u8; 6], String> {
    let bits: Vec<&str> = cell.split('.').collect();
    let [layer, _, row, col] = bits[..] else {
        return Err("not layer.panelLeds.half.part".to_string());
    };
    let &layer = layers.get(layer).ok_or_else(|| format!("the keyboard has no layer {layer}"))?;
    if host.get(layer) == Some(&true) {
        return Err("the host fills this layer; app profiles set it".to_string());
    }
    let (Ok(row), Ok(col)) = (row.parse::<u8>(), col.parse::<u8>()) else {
        return Err("half and part are numbers".to_string());
    };
    if row >= 2 || col >= 2 {
        return Err(format!("panelLeds has no row {row} column {col}"));
    }
    let (h, s) = led(value)?;
    Ok([layer as u8, KIND_PANEL_LED, row * 2 + col, 0, h, s])
}

// a cell's place: layer, then its part's entry kind, index and direction
fn place(cell: &str, layers: &HashMap<&str, usize>, host: &[bool], encoder_leds: bool) -> Result<(u8, u8, u8, u8), String> {
    let parts: Vec<&str> = cell.split('.').collect();
    let [layer, part, row, col] = parts[..] else {
        return Err("not layer.part.row.column".to_string());
    };
    let &layer = layers.get(layer).ok_or_else(|| format!("the keyboard has no layer {layer}"))?;
    if host.get(layer) == Some(&true) {
        return Err("the host fills this layer; app profiles set it".to_string());
    }
    let (row, col): (usize, usize) = match (row.parse(), col.parse()) {
        (Ok(r), Ok(c)) => (r, c),
        _ => return Err("row and column are numbers".to_string()),
    };
    let flat = |rows: &[usize]| -> Result<u8, String> {
        if row >= rows.len() || col >= rows[row] {
            return Err(format!("{part} has no row {row} column {col}"));
        }
        Ok((rows[..row].iter().sum::<usize>() + col) as u8)
    };
    let layer = layer as u8;
    match part {
        "keys" => Ok((layer, KIND_KEY, flat(&KEY_ROWS)?, 0)),
        "leds" => Ok((layer, KIND_LED, flat(&LED_ROWS)?, 0)),
        "dpad" if row < 2 && col < DPAD_HALF => Ok((layer, KIND_DPAD, (row * DPAD_HALF + col) as u8, 0)),
        "encoders" if row < ENCODERS && col < 2 => Ok((layer, KIND_ENCODER, row as u8, col as u8)),
        "encoderLeds" if !encoder_leds => Err("encoder leds need keyboard firmware 5.17.0 or later".to_string()),
        "encoderLeds" if row < ENCODERS && col < ENCODER_LEDS => Ok((layer, KIND_ENCODER_LED, row as u8, col as u8)),
        "dpad" | "encoders" | "encoderLeds" => Err(format!("{part} has no row {row} column {col}")),
        _ => Err(format!("unknown part {part}")),
    }
}

/// layers.bin for this keyboard: a 16-byte header (`ALAY`, the format, the layer count, the entry count, the
/// keyboard's layout id, the entries' crc-32), then 6 bytes per cell (layer, kind, index, direction or which encoder
/// colour, then a keycode or h and s). A cell that doesn't resolve is left out and reported, so one bad cell doesn't take the rest down.
pub fn compile(overlay: &Overlay, kb: &KeyboardLayers, custom: &CustomKeycodes) -> Compiled {
    build(overlay.cells.iter(), &overlay.defines, &|v| led(v), &|_, _| false, kb, custom, None, Vec::new())
}

/// layers.bin from every cell of a layers.json (format 2): its leds by name, through layer-names.json's colours, its
/// keycodes through that file's defines; the header is followed by `source_crc`, the crc-32 of the keyboard's
/// layers.json this was built from. A host layer (`_APP`) isn't in it, and a cell on a layer the keyboard doesn't have
/// is left out and reported. A cell that doesn't resolve but is the factory file's (`factory`) is left out without a
/// word: the compiled layers are made from that file, so the keyboard has it anyway. That's how a keycode the host
/// can't number (DRG_TOG: the keyboard's own, which the keycode request doesn't list) stays where the factory put it.
/// With `sparse`, the crc-32 of the factory file's bytes, it's format 3: every cell the same as the factory file's is
/// left out too, since the compiled layers have it (a factory file is needed). To a keyboard that runs behaviours
/// (`KeyboardLayers::keycode_section`) format 3 is format 4: the behaviours are numbered (cells and the section
/// alike) and the keycode section follows the cells
pub fn compile_layers(
    doc: &Value,
    factory: Option<&Value>,
    names: &crate::layer_file::Names,
    kb: &KeyboardLayers,
    custom: &CustomKeycodes,
    source_crc: u32,
    sparse: Option<u32>,
) -> Compiled {
    // the pedals' cells are for the pedals' own block (the pedals' layers-on-pedals.md), never the keyboard's file;
    // the custom keycodes are read as defines, not sent as cells (custom_keycodes.rs)
    // the led animations go in whole or not at all (led_anims.rs)
    let mut cells = crate::layer_file::cells(doc);
    cells.retain(|cell, _| {
        !crate::layer_file::is_pedal_cell(cell) && !crate::layer_file::is_named_cell(cell) && !crate::layer_file::is_anim_cell(cell)
    });
    // a layer with no trackball is one with every field unset, on this side and the factory's alike: its 14 entries say
    // so (a live edit that takes one away, a factory one a layer leaves out), and the sparse format drops it when both
    // have none (trackball.rs)
    let no_trackball = |cells: &mut BTreeMap<String, Value>| {
        for (i, name) in kb.names.iter().enumerate() {
            if !kb.host.get(i).copied().unwrap_or(false) {
                cells.entry(format!("{name}.{}", crate::trackball::FIELD)).or_insert_with(|| Value::Object(Default::default()));
            }
        }
    };
    // a layer's haptics the same way (haptics.rs): with a keyboard that takes them, a layer without its field or parts
    // has them all none, so taking one away is a live edit and the sparse format drops what both sides leave out
    let no_haptics = |cells: &mut BTreeMap<String, Value>| {
        if !kb.haptics {
            return;
        }
        for (i, name) in kb.names.iter().enumerate() {
            if kb.host.get(i).copied().unwrap_or(false) {
                continue;
            }
            cells.entry(format!("{name}.{}", crate::haptics::FIELD)).or_insert_with(|| crate::haptics::none_value(true));
            for (part, rows) in [(crate::haptics::KEYS_PART, KEY_ROWS.to_vec()), (crate::haptics::ENCODERS_PART, vec![2; ENCODERS])] {
                for (r, n) in rows.iter().enumerate() {
                    for c in 0..*n {
                        cells.entry(format!("{name}.{part}.{r}.{c}")).or_insert_with(|| crate::haptics::none_value(false));
                    }
                }
            }
        }
    };
    no_trackball(&mut cells);
    no_haptics(&mut cells);
    let base = kb.behaviour_base(custom);
    let defines = crate::custom_keycodes::with_defines(&names.defines, doc, base);
    let mut errors: Vec<String> = crate::custom_keycodes::defines(doc).1;
    if base.is_some() {
        errors.extend(crate::custom_keycodes::behaviours(doc).1);
    }
    let factory_doc = factory;
    let factory = factory
        .map(|f| {
            let mut cells = crate::layer_file::cells(f);
            no_trackball(&mut cells);
            no_haptics(&mut cells);
            cells
        })
        .unwrap_or_default();
    let sparse = sparse.filter(|_| !factory.is_empty());
    if sparse.is_some() {
        // a cell the same as the factory's is in the compiled layers, unless a custom keycode it names now means
        // something else than the factory file's (or the keymap's #define) did
        let layers: HashMap<&str, usize> = kb.names.iter().enumerate().map(|(i, n)| (n.as_str(), i)).collect();
        let before = crate::custom_keycodes::with_defines(&names.defines, factory_doc.unwrap_or(&Value::Null), base);
        let means = |text: &str, defines: &BTreeMap<String, String>| resolve_keycode(text, defines, &layers, custom).ok();
        cells.retain(|cell, value| {
            factory.get(cell) != Some(value)
                || value.as_str().is_some_and(|t| t != "_______" && means(t, &defines) != means(t, &before))
        });
    }
    let quiet = |cell: &str, value: &Value| factory.get(cell) == Some(value);
    let colours = names.colour_map();
    let named = |v: &Value| match v {
        Value::String(name) => colours.get(name).copied().ok_or_else(|| format!("no colour {name} in layer-names.json")),
        other => led(other),
    };
    let layer_numbers: HashMap<&str, usize> = kb.names.iter().enumerate().map(|(i, n)| (n.as_str(), i)).collect();
    let (anims, mut why) = crate::led_anims::entries(doc, factory_doc, &layer_numbers, &kb.host, &named);
    let anims = if kb.anims {
        errors.append(&mut why);
        let layers = anims.iter().filter(|e| e[1] == crate::led_anims::KIND_LAYER_ANIM).count();
        if !kb.layer_anims && layers > 0 {
            errors.push(format!("{layers} layer animations: need keyboard firmware 5.31.0 or later"));
        }
        let is_encoder = |e: &[u8; 6]| e[1] == crate::led_anims::KIND_ENCODER_TURN || (e[1] == crate::led_anims::KIND_ANIM && e[3] == 2);
        let encoders = anims.iter().filter(|e| is_encoder(e)).count();
        if !kb.encoder_anims && encoders > 0 {
            errors.push(format!("{encoders} encoder animations and turns: need keyboard firmware 5.33.0 or later"));
        }
        anims
            .into_iter()
            .filter(|e| kb.layer_anims || e[1] != crate::led_anims::KIND_LAYER_ANIM)
            .filter(|e| kb.encoder_anims || !is_encoder(e))
            .collect()
    } else {
        // an older keyboard would take the whole file as damaged: one line for them all
        let leds = anims.iter().filter(|e| e[1] != crate::led_anims::KIND_ANIM_FIELD).count();
        if leds > 0 {
            errors.push(format!("{leds} led animations: need keyboard firmware 5.30.0 or later"));
        }
        Vec::new()
    };
    let mut built = build(cells.iter(), &defines, &named, &quiet, kb, custom, Some(source_crc), anims);
    errors.append(&mut built.errors);
    built.errors = errors;
    if let Some(factory_crc) = sparse {
        built.data[4] = FORMAT_SPARSE;
        built.data.splice(20..20, factory_crc.to_be_bytes());
        if base.is_some() {
            let layers: HashMap<&str, usize> = kb.names.iter().enumerate().map(|(i, n)| (n.as_str(), i)).collect();
            let before = crate::custom_keycodes::with_defines(&names.defines, factory_doc.unwrap_or(&Value::Null), base);
            let mine = |t: &str| resolve_keycode(t, &defines, &layers, custom);
            let theirs = |t: &str| resolve_keycode(t, &before, &layers, custom);
            let (section, mut why) = crate::custom_keycodes::keycode_section(doc, &mine, factory_doc.map(|f| (f, &theirs as &dyn Fn(&str) -> _)));
            built.errors.append(&mut why);
            built.data[4] = FORMAT_KEYCODES;
            built.data.splice(24..24, [(section.len() >> 8) as u8, section.len() as u8, 0, 0]);
            built.data.extend(&section);
            let crc = crate::sync::crc32(&built.data[28..]);
            built.data[12..16].copy_from_slice(&crc.to_be_bytes());
        }
    }
    built
}

fn build<'a>(
    cells: impl Iterator<Item = (&'a String, &'a Value)>,
    defines: &BTreeMap<String, String>,
    led: &dyn Fn(&Value) -> Result<(u8, u8), String>,
    quiet: &dyn Fn(&str, &Value) -> bool, // a cell that doesn't resolve is left out unreported
    kb: &KeyboardLayers,
    custom: &CustomKeycodes,
    source_crc: Option<u32>,
    extra: Vec<[u8; 6]>, // entries already built (the led animations)
) -> Compiled {
    let layers: HashMap<&str, usize> = kb.names.iter().enumerate().map(|(i, n)| (n.as_str(), i)).collect();
    let mut entries: Vec<[u8; 6]> = extra;
    let mut errors = Vec::new();
    let mut fields_not_taken = 0;
    let mut panel_not_taken = 0;
    let mut trackball_not_taken = 0;
    let mut haptics_not_taken = 0;
    for (cell, value) in cells {
        if crate::haptics::is_cell(cell) {
            let layer = cell.split('.').next().and_then(|l| layers.get(l)).copied();
            let entry = match layer {
                None => Err("the keyboard has no such layer".to_string()),
                Some(l) if kb.host.get(l) == Some(&true) => Err("the host fills this layer; app profiles set it".to_string()),
                Some(l) => crate::haptics::entries(l as u8, cell, value, &KEY_ROWS),
            };
            let none = crate::haptics::is_none(value);
            match entry {
                // an older keyboard would take the whole file as damaged: one line for them all
                Ok(_) if !kb.haptics => haptics_not_taken += usize::from(!none && !quiet(cell, value)),
                Ok(e) => entries.extend(e),
                Err(_) if none || quiet(cell, value) => {}
                Err(why) => errors.push(format!("{cell}: {why}")),
            }
            continue;
        }
        if crate::trackball::is_cell(cell) {
            let layer = cell.split('.').next().and_then(|l| layers.get(l)).copied();
            let entry = match layer {
                None => Err("the keyboard has no such layer".to_string()),
                Some(l) if kb.host.get(l) == Some(&true) => Err("the host fills this layer; app profiles set it".to_string()),
                Some(l) => crate::trackball::entries(l as u8, value),
            };
            let none = value.as_object().is_some_and(|o| o.is_empty());
            match entry {
                // an older keyboard would take the whole file as damaged: one line for them all
                Ok(_) if !kb.trackball => trackball_not_taken += usize::from(!none && !quiet(cell, value)),
                Ok(e) => entries.extend(e),
                Err(_) if none || quiet(cell, value) => {}
                Err(why) => errors.push(format!("{cell}: {why}")),
            }
            continue;
        }
        if crate::layer_file::is_panel_cell(cell) {
            match panel_entry(cell, value, &layers, &kb.host, led) {
                // an older keyboard would take the whole file as damaged: one line for them all
                Ok(_) if !kb.panel_leds => panel_not_taken += usize::from(!quiet(cell, value)),
                Ok(e) => entries.push(e),
                Err(_) if quiet(cell, value) => {}
                Err(why) => errors.push(format!("{cell}: {why}")),
            }
            continue;
        }
        if crate::layer_file::is_layer_field(cell) {
            match layer_field_entries(cell, value, &layers) {
                // an older keyboard would take the whole file as damaged: one line for them all, not one per layer
                Ok(_) if !kb.layer_fields => fields_not_taken += usize::from(!quiet(cell, value)),
                Ok(e) => entries.extend(e),
                Err(_) if quiet(cell, value) => {}
                Err(why) => errors.push(format!("{cell}: {why}")),
            }
            continue;
        }
        let entry = place(cell, &layers, &kb.host, kb.encoder_leds).and_then(|(layer, kind, index, sub)| {
            let (a, b) = if kind == KIND_LED || kind == KIND_DPAD || kind == KIND_ENCODER_LED {
                led(value)?
            } else {
                let text = value.as_str().ok_or("a key or encoder holds a keycode, as text")?;
                let k = resolve_keycode(text, defines, &layers, custom)?;
                ((k >> 8) as u8, k as u8)
            };
            Ok([layer, kind, index, sub, a, b])
        });
        match entry {
            Ok(e) => entries.push(e),
            Err(_) if quiet(cell, value) => {}
            Err(why) => errors.push(format!("{cell}: {why}")),
        }
    }
    if fields_not_taken > 0 {
        errors.push(format!("{fields_not_taken} layer labels and colours: need keyboard firmware 5.20.0 or later"));
    }
    if trackball_not_taken > 0 {
        errors.push(format!("{trackball_not_taken} layer trackball settings: need keyboard firmware 5.36.0 or later"));
    }
    if haptics_not_taken > 0 {
        errors.push(format!("{haptics_not_taken} haptic settings: need keyboard firmware 5.38.0 or later"));
    }
    if panel_not_taken > 0 {
        errors.push(format!("{panel_not_taken} wing panel colours: need keyboard firmware 5.28.0 or later"));
    }
    entries.sort();
    let body: Vec<u8> = entries.iter().flatten().copied().collect();
    let mut data = Vec::with_capacity(20 + body.len());
    data.extend_from_slice(MAGIC);
    data.push(if source_crc.is_some() { FORMAT_FROM_LAYERS } else { FORMAT_VERSION });
    data.push(kb.names.len() as u8);
    data.extend_from_slice(&(entries.len() as u16).to_be_bytes());
    data.extend_from_slice(&kb.layout_id.to_be_bytes());
    data.extend_from_slice(&crate::sync::crc32(&body).to_be_bytes());
    if let Some(crc) = source_crc {
        data.extend_from_slice(&crc.to_be_bytes());
    }
    data.extend_from_slice(&body);
    Compiled { data, entries: entries.len(), errors }
}

/// A built layers.bin's cells
pub fn entries(compiled: &Compiled) -> Vec<[u8; 6]> {
    let header = match compiled.data.get(4) {
        Some(&FORMAT_KEYCODES) => 28,
        Some(&FORMAT_SPARSE) => 24,
        Some(&FORMAT_FROM_LAYERS) => 20,
        _ => 16,
    };
    let count = compiled.data.get(6..8).map_or(0, |c| u16::from_be_bytes([c[0], c[1]]) as usize);
    compiled.data.get(header..).unwrap_or_default().chunks_exact(6).take(count).map(|e| e.try_into().unwrap()).collect()
}

/// A live edit's cells: those of `new` that `old` hasn't got, or has with another value. A cell `new` lacks (one that
/// no longer resolves) isn't sent: a live edit only sets cells, and the files bring the rest
pub fn live_cells(old: &[[u8; 6]], new: &[[u8; 6]]) -> Vec<[u8; 6]> {
    let had: HashMap<[u8; 4], [u8; 2]> = old.iter().map(|e| ([e[0], e[1], e[2], e[3]], [e[4], e[5]])).collect();
    new.iter().filter(|e| had.get(&[e[0], e[1], e[2], e[3]]) != Some(&[e[4], e[5]])).copied().collect()
}

fn live_packet(sub: u8, id: u16, payload: &[u8]) -> Vec<u8> {
    let mut p = vec![0u8; 32];
    p[0..2].copy_from_slice(&SOURCE_ID);
    p[2] = LAYERS_TYPE;
    p[3] = sub;
    p[4..6].copy_from_slice(&id.to_be_bytes());
    p[6..6 + payload.len()].copy_from_slice(payload);
    p
}

fn live_begin_packet(id: u16, b: &LiveBatch) -> Vec<u8> {
    let mut payload = vec![b.number];
    for v in [b.target, b.base, b.layout_id] {
        payload.extend_from_slice(&v.to_be_bytes());
    }
    payload.push(b.cells.len() as u8);
    live_packet(SUB_LIVE_BEGIN, id, &payload)
}

// the cells, then the commit, whose reply the batch waits for
fn live_cell_packets(id: u16, b: &LiveBatch) -> Vec<Vec<u8>> {
    let mut packets: Vec<Vec<u8>> = b
        .cells
        .chunks(LIVE_PER_PACKET)
        .enumerate()
        .map(|(i, chunk)| {
            let mut payload = vec![b.number, (i * LIVE_PER_PACKET) as u8];
            payload.extend(chunk.iter().flatten());
            live_packet(SUB_LIVE_ENTRIES, id, &payload)
        })
        .collect();
    packets.push(live_packet(SUB_LIVE_COMMIT, id, &[b.number]));
    packets
}

/// Asks the keyboard about its layers (`_LAYERS`, 0x10, firmware 5.11.0). One request at a time, through the request
/// layer (keyboard/requests.rs); each is sent up to ATTEMPTS times, with a new id. None when the keyboard doesn't
/// answer: older firmware, or none connected; why is logged.
pub struct LayersClient {
    host_to_device: broadcast::Sender<Vec<u8>>,
    id: u16,
}

impl LayersClient {
    pub fn new(host_to_device: broadcast::Sender<Vec<u8>>) -> Self {
        let seed = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.subsec_nanos()).unwrap_or(0);
        LayersClient { host_to_device, id: seed as u16 }
    }

    // packets made for a fresh id each attempt, the reply the one to the last packet's request
    fn exchange(&mut self, policy: Policy, packets: impl Fn(u16) -> Vec<Vec<u8>>) -> Result<Vec<u8>, requests::RequestError> {
        let id = &mut self.id;
        let reply = requests::request(&self.host_to_device, &REPLIES, policy, Source::Feature(crate::ident::LAYERS), || {
            *id = id.wrapping_add(1);
            let packets = packets(*id);
            let (sub, want) = (packets.last().unwrap()[3], *id);
            let matches: Matcher = Box::new(move |d| d.len() >= 32 && d[2] == LAYERS_TYPE && d[3] == sub && u16::from_be_bytes([d[4], d[5]]) == want);
            (packets, matches)
        })?;
        Ok(reply.data)
    }

    /// Sends a live edit (firmware 5.21.0): begin, the cells and commit, the whole batch again up to LIVE_ATTEMPTS
    /// times while the keyboard doesn't answer or says cells are missing. The keyboard's result (LIVE_RESULTS), or
    /// why there was none
    pub fn live(&mut self, batch: &LiveBatch) -> Result<u8, String> {
        let policy = Policy { wait: LIVE_WAIT, attempts: 1 };
        let mut last = String::new();
        for _ in 0..LIVE_ATTEMPTS {
            match self.exchange(policy, |id| vec![live_begin_packet(id, batch)]) {
                Ok(r) if r[6] != LIVE_OK => return Ok(r[6]),
                Ok(_) => {}
                Err(e) => {
                    last = format!("begin: {e}");
                    continue;
                }
            }
            match self.exchange(policy, |id| live_cell_packets(id, batch)) {
                Ok(r) if r[6] == LIVE_BAD => last = "the keyboard said cells were missing or unknown".to_string(),
                Ok(r) => return Ok(r[6]),
                Err(e) => last = format!("commit: {e}"),
            }
        }
        Err(last)
    }

    fn request(&mut self, sub: u8, arg: u8) -> Option<Vec<u8>> {
        let policy = Policy { wait: REPLY_WAIT, attempts: ATTEMPTS };
        let id = &mut self.id;
        let result = requests::request(&self.host_to_device, &REPLIES, policy, Source::Feature(crate::ident::LAYERS), || {
            *id = id.wrapping_add(1);
            let mut p = vec![0u8; 32];
            p[0..2].copy_from_slice(&SOURCE_ID);
            p[2] = LAYERS_TYPE;
            p[3] = sub;
            p[4..6].copy_from_slice(&id.to_be_bytes());
            p[6] = arg;
            let want = *id;
            let matches: Matcher = Box::new(move |d| d.len() >= 32 && d[2] == LAYERS_TYPE && d[3] == sub && u16::from_be_bytes([d[4], d[5]]) == want);
            (vec![p], matches)
        });
        match result {
            Ok(reply) => Some(reply.data),
            Err(e) => {
                let what = if sub == SUB_INFO { "info".to_string() } else { format!("layer {arg}'s name") };
                tracing::info!("layers: asked for {what}: {e}");
                None
            }
        }
    }

    pub fn info(&mut self) -> Option<Info> {
        let r = self.request(SUB_INFO, 0)?;
        if r[6] != FORMAT_VERSION {
            tracing::warn!("layers: the keyboard's overlay format is {}, this host's {FORMAT_VERSION}", r[6]);
            return None;
        }
        Some(Info {
            status: r[7],
            layout_id: u32::from_be_bytes([r[8], r[9], r[10], r[11]]),
            layers: r[12],
            entries: u16::from_be_bytes([r[13], r[14]]),
            live_batches: r[15],
            live_newest: r[16],
            from_crc: u32::from_be_bytes([r[17], r[18], r[19], r[20]]),
        })
    }

    pub fn layers(&mut self, info: &Info) -> Option<KeyboardLayers> {
        let (mut names, mut host) = (Vec::new(), Vec::new());
        for index in 0..info.layers {
            let r = self.request(SUB_NAME, index)?;
            names.push(r[10..].iter().take_while(|b| **b != 0).map(|b| *b as char).collect());
            host.push(r[8] != 0);
        }
        let support = crate::ident::IDENTS.support(crate::ident::LAYERS);
        let encoder_leds = matches!(support, crate::ident::Support::Has(v) if v >= 2);
        let layer_fields = matches!(support, crate::ident::Support::Has(v) if v >= 4);
        let keycode_section = matches!(support, crate::ident::Support::Has(v) if v >= KEYCODES_FROM_IDENT);
        let panel_leds = matches!(support, crate::ident::Support::Has(v) if v >= PANEL_LEDS_FROM_IDENT);
        let anims = matches!(support, crate::ident::Support::Has(v) if v >= ANIMS_FROM_IDENT);
        let layer_anims = matches!(support, crate::ident::Support::Has(v) if v >= LAYER_ANIMS_FROM_IDENT);
        let encoder_anims = matches!(support, crate::ident::Support::Has(v) if v >= ENCODER_ANIMS_FROM_IDENT);
        let trackball = matches!(support, crate::ident::Support::Has(v) if v >= TRACKBALL_FROM_IDENT);
        let haptics = matches!(support, crate::ident::Support::Has(v) if v >= HAPTICS_FROM_IDENT);
        Some(KeyboardLayers {
            layout_id: info.layout_id,
            names,
            host,
            encoder_leds,
            layer_fields,
            keycode_section,
            panel_leds,
            anims,
            layer_anims,
            encoder_anims,
            trackball,
            haptics,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn keyboard() -> KeyboardLayers {
        let names = ["_QWERTY", "_APP", "_MOUSE", "_SYMBOLS", "_NAV", "_RECT", "_MGMT"];
        KeyboardLayers {
            layout_id: 0x1234_5678,
            names: names.iter().map(|n| n.to_string()).collect(),
            host: names.iter().map(|n| *n == "_APP").collect(),
            encoder_leds: true,
            layer_fields: true,
            keycode_section: false,
            panel_leds: true,
            anims: true,
            layer_anims: true,
            encoder_anims: true,
            // the trackball's 14 entries a layer would be in every full build: its own tests turn it on
            trackball: false,
            // and the haptics' 165 a layer: their own tests turn them on
            haptics: false,
        }
    }

    fn overlay(v: Value) -> Overlay {
        serde_json::from_value(v).unwrap()
    }

    #[test]
    fn header_and_entries() {
        let custom = CustomKeycodes::from([("ALT_TAB".to_string(), 0x7E01)]);
        let o = overlay(json!({
            "version": 1,
            "defines": { "KC_TAB_R": "LCTL(KC_TAB)" },
            "cells": {
                "_NAV.keys.0.1": "KC_A",              // LAYOUT position 1
                "_NAV.keys.1.0": "MO(_MGMT)",         // position 12; _MGMT is layer 6
                "_QWERTY.keys.6.9": "ALT_TAB",        // the last key, position 73
                "_NAV.leds.4.9": [128, 255, "CYAN"],  // the last key led, position 57
                "_NAV.dpad.1.3": "___o___",           // the right dpad's last led, 7
                "_MOUSE.encoders.5.1": "KC_TAB_R",    // the right ring, clockwise
                "_NAV.encoderLeds.2.0": [85, 255, "GREEN"], // the left ring's own colour
                "_NAV.encoderLeds.5.2": "___o___",    // the right ring's clockwise turn, off
            }
        }));
        let c = compile(&o, &keyboard(), &custom);
        assert!(c.errors.is_empty(), "{:?}", c.errors);
        assert_eq!(c.entries, 8);
        assert_eq!(&c.data[0..4], b"ALAY");
        assert_eq!(c.data[4], 1);
        assert_eq!(c.data[5], 7);
        assert_eq!(&c.data[6..8], &[0, 8]);
        assert_eq!(&c.data[8..12], &[0x12, 0x34, 0x56, 0x78]);
        assert_eq!(c.data[12..16], crate::sync::crc32(&c.data[16..]).to_be_bytes());
        let entries: Vec<&[u8]> = c.data[16..].chunks(6).collect();
        assert_eq!(
            entries,
            vec![
                &[0, KIND_KEY, 73, 0, 0x7E, 0x01][..],
                &[2, KIND_ENCODER, 5, 1, 0x01, 0x2B], // LCTL(KC_TAB)
                &[4, KIND_KEY, 1, 0, 0x00, 0x04],     // KC_A
                &[4, KIND_KEY, 12, 0, 0x52, 0x26],    // MO(6)
                &[4, KIND_LED, 57, 0, 128, 255],
                &[4, KIND_DPAD, 7, 0, 254, 255],
                &[4, KIND_ENCODER_LED, 2, 0, 85, 255],
                &[4, KIND_ENCODER_LED, 5, 2, 254, 255],
            ]
        );
    }

    // a layer's label and colour (firmware 5.20.0): _APP's too; the label always as four pairs; an older keyboard gets
    // none of them, with one line saying so unless they're the factory's
    #[test]
    fn layer_labels_and_colours() {
        // the layers' encoder leds, filled in as ___t___, are left out of what's compared
        let names = crate::layer_file::Names::parse(&json!({ "colours": [ { "name": "___t___", "values": [255, 255] } ] }));
        let doc = json!({ "version": 1, "layers": [
            { "name": "_QWERTY", "label": "QWERTY", "colour": [25, 25] },
            { "name": "_APP", "host": true, "label": "APPS", "colour": "WHITE" },
            { "name": "_MOUSE", "label": "A LONGER ONE", "colour": "GREY" },
        ]});
        let c = compile_layers(&doc, None, &names, &keyboard(), &CustomKeycodes::new(), 0, None);
        assert_eq!(c.errors, vec!["_MOUSE.colour: unknown colour GREY".to_string()]);
        let body: Vec<&[u8]> = c.data[20..].chunks(6).filter(|e| e[1] >= KIND_LAYER_COLOUR).collect();
        assert_eq!(body, vec![
            &[0, KIND_LAYER_COLOUR, 0, 0, 25, 25][..],
            &[0, KIND_LAYER_LABEL, 0, 0, b'Q', b'W'],
            &[0, KIND_LAYER_LABEL, 1, 0, b'E', b'R'],
            &[0, KIND_LAYER_LABEL, 2, 0, b'T', b'Y'],
            &[0, KIND_LAYER_LABEL, 3, 0, 0, 0],
            &[1, KIND_LAYER_COLOUR, 0, 0, 0, 0],
            &[1, KIND_LAYER_LABEL, 0, 0, b'A', b'P'],
            &[1, KIND_LAYER_LABEL, 1, 0, b'P', b'S'],
            &[1, KIND_LAYER_LABEL, 2, 0, 0, 0],
            &[1, KIND_LAYER_LABEL, 3, 0, 0, 0],
            &[2, KIND_LAYER_LABEL, 0, 0, b'A', b' '],
            &[2, KIND_LAYER_LABEL, 1, 0, b'L', b'O'],
            &[2, KIND_LAYER_LABEL, 2, 0, b'N', b'G'],
            &[2, KIND_LAYER_LABEL, 3, 0, b'E', b'R'],
        ]);
        let old = KeyboardLayers { layer_fields: false, ..keyboard() };
        let c = compile_layers(&doc, None, &names, &old, &CustomKeycodes::new(), 0, None);
        assert_eq!((c.entries, c.errors.len()), (2 * 18, 2), "only the encoder leds: {:?}", c.errors);
        assert!(c.errors.contains(&"5 layer labels and colours: need keyboard firmware 5.20.0 or later".to_string()));
        let c = compile_layers(&doc, Some(&doc), &names, &old, &CustomKeycodes::new(), 0, None);
        assert!(c.errors.is_empty(), "the factory's: the keyboard has them compiled in: {:?}", c.errors);
    }

    // the wing panel's colours (firmware 5.28.0): kind 8, index half * 2 + part; only to a keyboard that takes them
    #[test]
    fn panel_leds_are_kind_8() {
        let names = crate::layer_file::Names::parse(&json!({ "colours": [ { "name": "___t___", "values": [255, 255] }, { "name": "CYAN", "values": [128, 255] } ] }));
        let layer = |name: &str| json!({ "name": name, "keys": [], "leds": [], "dpad": [], "encoders": [] });
        let mut nav = layer("_NAV");
        nav["panelLeds"] = json!([["CYAN", "___t___"], [[10, 200], "NOPE"]]);
        let mut app = json!({ "name": "_APP", "host": true });
        app["panelLeds"] = json!([["CYAN", "CYAN"], ["CYAN", "CYAN"]]); // a host layer's are never cells
        let doc = json!({ "version": 1, "layers": [layer("_QWERTY"), app, nav] });
        let c = compile_layers(&doc, None, &names, &keyboard(), &CustomKeycodes::new(), 0, None);
        let body: Vec<&[u8]> = c.data[20..].chunks(6).filter(|e| e[1] == KIND_PANEL_LED).collect();
        assert_eq!(body, vec![&[4, KIND_PANEL_LED, 0, 0, 128, 255][..], &[4, KIND_PANEL_LED, 1, 0, 255, 255], &[4, KIND_PANEL_LED, 2, 0, 10, 200]]);
        assert_eq!(c.errors, vec!["_NAV.panelLeds.1.1: no colour NOPE in layer-names.json".to_string()]);
        let old = KeyboardLayers { panel_leds: false, ..keyboard() };
        let c = compile_layers(&doc, None, &names, &old, &CustomKeycodes::new(), 0, None);
        assert!(c.data[20..].chunks(6).all(|e| e[1] != KIND_PANEL_LED));
        assert!(c.errors.contains(&"3 wing panel colours: need keyboard firmware 5.28.0 or later".to_string()), "{:?}", c.errors);
        let c = compile_layers(&doc, Some(&doc), &names, &old, &CustomKeycodes::new(), 0, None);
        assert!(c.errors.is_empty(), "the factory's: the keyboard has them compiled in: {:?}", c.errors);
    }

    // the led animations (firmware 5.30.0): the table (kind 10) and each animated led (kind 9), in the file's crc; an
    // older keyboard gets none and one line
    #[test]
    fn animations_are_kinds_9_and_10() {
        let names = crate::layer_file::Names::parse(&json!({ "colours": [ { "name": "___t___", "values": [255, 255] }, { "name": "YELLOW", "values": [43, 255] } ] }));
        let layer = |name: &str| json!({ "name": name, "keys": [], "leds": [], "dpad": [], "encoders": [] });
        let mut nav = layer("_NAV");
        nav["dpadAnims"] = json!([["blink", "___t___", "___t___", "___t___"], ["___t___", "___t___", "___t___", "blink"]]);
        let doc = json!({ "version": 1, "layers": [layer("_QWERTY"), { "name": "_APP", "host": true }, nav], "animations": { "blink": { "effect": "blink" } } });
        let c = compile_layers(&doc, None, &names, &keyboard(), &CustomKeycodes::new(), 0, None);
        assert!(c.errors.is_empty(), "{:?}", c.errors);
        let kinds = |k: u8| c.data[20..].chunks(6).filter(|e| e[1] == k).count();
        assert_eq!((kinds(crate::led_anims::KIND_ANIM_FIELD), kinds(crate::led_anims::KIND_ANIM)), (6, 2));
        assert!(c.data[20..].chunks(6).any(|e| e == [4, crate::led_anims::KIND_ANIM, 7, 1, 0, 0]), "the right dpad's last led, entry 0");
        let c2 = compile_layers(&doc, Some(&doc), &names, &keyboard(), &CustomKeycodes::new(), 0, None);
        assert_eq!(c2.data[20..].chunks(6).filter(|e| e[1] >= crate::led_anims::KIND_ANIM).count(), 0, "the factory's: compiled in");
        let old = KeyboardLayers { anims: false, ..keyboard() };
        let c = compile_layers(&doc, None, &names, &old, &CustomKeycodes::new(), 0, None);
        assert!(c.data[20..].chunks(6).all(|e| e[1] < crate::led_anims::KIND_ANIM));
        assert_eq!(c.errors, vec!["2 led animations: need keyboard firmware 5.30.0 or later".to_string()]);
    }

    #[test]
    fn encoder_leds_only_for_firmware_that_takes_them() {
        let o = overlay(json!({ "cells": { "_NAV.encoderLeds.0.1": [0, 255], "_NAV.encoderLeds.6.0": [0, 255], "_NAV.keys.0.0": "KC_A" } }));
        let c = compile(&o, &keyboard(), &CustomKeycodes::new());
        assert_eq!((c.entries, c.errors.len()), (2, 1), "{:?}", c.errors);
        assert!(c.errors[0].starts_with("_NAV.encoderLeds.6.0: encoderLeds has no row 6"));
        let old = KeyboardLayers { encoder_leds: false, layer_fields: false, ..keyboard() };
        let c = compile(&o, &old, &CustomKeycodes::new());
        assert_eq!(c.entries, 1, "an older keyboard would take the whole file as damaged");
        assert_eq!(c.errors.len(), 2);
        assert!(c.errors.iter().any(|e| e == "_NAV.encoderLeds.0.1: encoder leds need keyboard firmware 5.17.0 or later"));
    }

    #[test]
    fn bad_cells_are_left_out() {
        let o = overlay(json!({
            "cells": {
                "_NAV.keys.0.1": "KC_NOPE",
                "_APP.keys.0.0": "KC_A",
                "_GONE.keys.0.0": "KC_A",
                "_NAV.keys.4.10": "KC_A",
                "_NAV.leds.0.0": "CYAN",
                "_NAV.keys.0.2": "KC_B",
            }
        }));
        let c = compile(&o, &keyboard(), &CustomKeycodes::new());
        assert_eq!(c.entries, 1);
        assert_eq!(c.errors.len(), 5, "{:?}", c.errors);
        assert!(c.errors.iter().any(|e| e.starts_with("_APP.keys.0.0: the host fills")));
    }

    #[test]
    fn layer_file_is_format_2_with_every_cell() {
        let names = crate::layer_file::Names::parse(&json!({ "colours": [ { "name": "___t___", "values": [255, 255] }, { "name": "CYAN", "values": [128, 255] } ], "defines": { "KC_TAB_R": "LCTL(KC_TAB)" } }));
        let row = |n: usize, v: &'static str| vec![v; n];
        let layer = |name: &str| json!({
            "name": name,
            "keys": KEY_ROWS.iter().map(|n| row(*n, "KC_TAB_R")).collect::<Vec<_>>(),
            "leds": LED_ROWS.iter().map(|n| row(*n, "CYAN")).collect::<Vec<_>>(),
            "dpad": [row(4, "___t___"), row(4, "CYAN")],
            "encoders": vec![row(2, "_______"); ENCODERS],
        });
        let mut qwerty = layer("_QWERTY");
        // the pedals' cells are the pedals' (layers-on-pedals.md): left out of the keyboard's file, unreported
        qwerty["pedalKeys"] = json!([row(4, "MS_BTN1"), row(4, "MS_BTN2")]);
        qwerty["pedalLeds"] = json!([row(4, "CYAN"), row(4, "CYAN")]);
        let doc = json!({ "version": 1, "layers": [qwerty, { "name": "_APP", "host": true }, layer("_NAV"), layer("_GONE")] });
        let c = compile_layers(&doc, None, &names, &keyboard(), &CustomKeycodes::new(), 0xA1B2_C3D4, None);
        let per_layer = 74 + 58 + 8 + 12 + 18;
        assert_eq!(c.entries, 2 * per_layer);
        assert_eq!(c.errors.len(), per_layer, "every _GONE cell left out");
        assert_eq!(c.data[4], 2);
        assert_eq!(&c.data[6..8], &((2 * per_layer) as u16).to_be_bytes());
        assert_eq!(&c.data[16..20], &[0xA1, 0xB2, 0xC3, 0xD4]);
        assert_eq!(c.data[12..16], crate::sync::crc32(&c.data[20..]).to_be_bytes(), "the crc covers the entries only");
        assert_eq!(c.data.len(), 20 + 6 * 2 * per_layer);
        assert_eq!(&c.data[20..26], &[0, KIND_KEY, 0, 0, 0x01, 0x2B], "_QWERTY's first key, LCTL(KC_TAB)");
    }

    // the firmware repo's board template and layer-names.json, every cell resolved (skipped on a Mac without the repo)
    #[test]
    fn the_repo_layers_compile() {
        let dir = std::env::var_os("HOME").map(std::path::PathBuf::from).unwrap_or_default().join("git/qmk_firmware/keyboards/handwired/arcboard_mk22/keymaps/christrotter");
        // the template, the factory layers: the keymap's layers.json is a board, which the user edits at home base
        let (Ok(doc), Ok(names)) = (crate::custom_keycodes::repo_template(&dir), std::fs::read(dir.join("layer-names.json"))) else { return };
        let doc: Value = serde_json::from_slice(&doc).unwrap();
        let names: Value = serde_json::from_slice(&names).unwrap();
        // the keyboard's own keycodes, numbered as the keyboard would tell the host
        let custom: CustomKeycodes = names["keycodes"].as_array().unwrap().iter().filter(|k| k["detail"] == "the keymap's own keycode").enumerate()
            .map(|(i, k)| (k["name"].as_str().unwrap().to_string(), 0x7E00 + i as u16)).collect();
        let layer_names: Vec<String> = names["layers"].as_array().unwrap().iter().map(|l| l["name"].as_str().unwrap().to_string()).collect();
        let host = names["layers"].as_array().unwrap().iter().map(|l| l["host"] == true).collect();
        let kb = KeyboardLayers { layout_id: 1, names: layer_names, host, encoder_leds: true, layer_fields: true, keycode_section: false, panel_leds: true, anims: true, layer_anims: true, encoder_anims: true, trackball: false, haptics: false };
        let names = crate::layer_file::Names::parse(&names);
        let c = compile_layers(&doc, Some(&doc), &names, &kb, &custom, 0, None);
        assert!(c.errors.is_empty(), "{:?}", c.errors);
        // the cells the host can't number for a keyboard that doesn't run behaviours are the factory's: left out,
        // unreported. DRG_TOG, and the behaviours (HOLD_N, KC_FINDER, KC_YAY, MAGIPLAY), wherever the template has them;
        // and every layer's label (4 entries) and colour (1), _APP's too
        let unnumbered = ["DRG_TOG", "HOLD_N", "KC_FINDER", "KC_YAY", "MAGIPLAY"];
        let left_out = doc["layers"].as_array().unwrap().iter()
            .flat_map(|l| ["keys", "encoders"].into_iter().filter_map(move |p| l.get(p)).flat_map(|rows| rows.as_array().unwrap().iter()))
            .flat_map(|row| row.as_array().unwrap().iter())
            .filter(|c| unnumbered.contains(&c.as_str().unwrap_or(""))).count();
        assert!(left_out >= 5, "{left_out}");
        assert_eq!(c.entries, 6 * (74 + 58 + 8 + 12 + 18) - left_out + 7 * 5);
        // the same cells edited are reported
        let edited = crate::layer_file::with_cells(&doc, &BTreeMap::from([("_NAV.keys.0.0".to_string(), json!("DRG_TOG"))])).0;
        let c = compile_layers(&edited, Some(&doc), &names, &kb, &custom, 0, None);
        assert_eq!(c.errors.len(), 1, "{:?}", c.errors);
        // a keyboard that runs behaviours (5.27.0) numbers them: only DRG_TOG is left out
        let kb = KeyboardLayers { keycode_section: true, ..kb };
        let custom: CustomKeycodes = custom.into_iter().map(|(n, v)| (n, v + 0x40)).collect(); // from SAFE_RANGE, as the keyboard lists them
        let c = compile_layers(&doc, Some(&doc), &names, &kb, &custom, 0, None);
        assert!(c.errors.is_empty(), "{:?}", c.errors);
        assert_eq!(c.entries, 6 * (74 + 58 + 8 + 12 + 18) - 1 + 7 * 5);
        // format 4 against itself: no cells, a section giving no behaviours
        let c = compile_layers(&doc, Some(&doc), &names, &kb, &custom, 0, Some(1));
        assert_eq!((c.data[4], c.entries), (FORMAT_KEYCODES, 0));
        assert_eq!(&c.data[28..31], &[1, 4, 0], "the section: format, 4 behaviours, none given");
    }

    #[test]
    fn format_4_has_the_keycode_section_after_the_cells() {
        let names = crate::layer_file::Names::parse(&json!({ "colours": [ { "name": "RED", "values": [0, 255] } ] }));
        let doc = |extra: Option<(&str, Value)>| {
            let mut d = json!({"layers": [{"name": "_QWERTY", "keys": [["YAY", "KC_B"]], "leds": [["RED", "RED"]]}],
                               "keycodes": {"YAY": {"kind": "text", "text": "\\o/"}}});
            if let Some((name, entry)) = extra {
                d["keycodes"][name] = entry;
            }
            d
        };
        let kb = KeyboardLayers { keycode_section: true, ..keyboard() };
        let custom = CustomKeycodes::from([("ALT_TAB".to_string(), 0x7E40)]); // behaviours from 0x7E41
        let factory = doc(None);
        // the factory file: no cells, a section giving nothing
        let c = compile_layers(&factory, Some(&factory), &names, &kb, &custom, 0x0102_0304, Some(0xF0F1_F2F3));
        assert_eq!(c.data[4], FORMAT_KEYCODES);
        assert_eq!(&c.data[16..28], &[1, 2, 3, 4, 0xF0, 0xF1, 0xF2, 0xF3, 0, 6, 0, 0], "the crcs, then the section's size and two zeros");
        assert_eq!(&c.data[28..], &[1, 1, 0, 0, 0, 0]);
        assert_eq!(c.data[12..16], crate::sync::crc32(&c.data[28..]).to_be_bytes());
        // a new text before YAY: YAY moves to 0x7E42, so its cell is sent, and both behaviours are given
        let c = compile_layers(&doc(Some(("AAA", json!({"kind": "text", "text": "a"})))), Some(&factory), &names, &kb, &custom, 0, Some(1));
        assert!(c.errors.is_empty(), "{:?}", c.errors);
        assert_eq!(entries(&c), vec![[0, KIND_KEY, 0, 0, 0x7E, 0x42]]);
        let section = &c.data[28 + 6..];
        assert_eq!(&c.data[24..26], &(section.len() as u16).to_be_bytes());
        assert_eq!(&section[..4], &[1, 2, 2, 0]);
        assert_eq!(c.data[12..16], crate::sync::crc32(&c.data[28..]).to_be_bytes(), "the crc covers the cells and the section");
        // a keyboard that doesn't run them: format 3, and the cell can't be numbered
        let old = KeyboardLayers { keycode_section: false, ..kb };
        let c = compile_layers(&doc(Some(("AAA", json!({"kind": "text", "text": "a"})))), Some(&factory), &names, &old, &custom, 0, Some(1));
        assert_eq!(c.data[4], FORMAT_SPARSE);
        assert_eq!(c.entries, 0, "YAY's cell is the factory's, which the keyboard has");
    }

    #[test]
    fn trackball_is_kind_13_with_every_field() {
        let names = crate::layer_file::Names::parse(&json!({ "colours": [ { "name": "___t___", "values": [255, 255] } ] }));
        let layer = |name: &str| json!({ "name": name, "keys": [], "leds": [], "dpad": [], "encoders": [] });
        let mut nav = layer("_NAV");
        nav["trackball"] = json!({"right": {"mode": "scroll", "divisor": 4}});
        let doc = json!({"layers": [layer("_QWERTY"), nav]});
        let kb = KeyboardLayers { trackball: true, ..keyboard() };
        let custom = CustomKeycodes::new();
        let c = compile_layers(&doc, None, &names, &kb, &custom, 0, None);
        assert!(c.errors.is_empty(), "{:?}", c.errors);
        let tb: Vec<[u8; 6]> = entries(&c).into_iter().filter(|e| e[1] == crate::trackball::KIND_TRACKBALL).collect();
        assert_eq!(tb.len(), 6 * 14, "every non-host layer, its fields unset when it has no trackball");
        assert!(tb.iter().all(|e| e[0] != 1), "not _APP, the host's");
        assert!(tb.contains(&[4, 13, 0, 0, 0, 1]), "_NAV's right ball scrolls");
        assert!(tb.contains(&[4, 13, 0, 2, 0, 4]), "with a divisor of 4");
        assert!(tb.contains(&[0, 13, 0, 0, 0xFF, 0xFF]), "_QWERTY sets nothing");
        // against a factory file: only the layer that differs, all 14 of its fields
        let factory = json!({"layers": [layer("_QWERTY"), layer("_NAV")]});
        let c = compile_layers(&doc, Some(&factory), &names, &kb, &custom, 0, Some(1));
        let tb: Vec<[u8; 6]> = entries(&c).into_iter().filter(|e| e[1] == 13).collect();
        assert_eq!(tb.len(), 14);
        assert!(tb.iter().all(|e| e[0] == 4));
        // the factory has one this file took out: the layer's fields go as unset, so the compiled ones don't show
        let c = compile_layers(&factory, Some(&doc), &names, &kb, &custom, 0, Some(1));
        let tb: Vec<[u8; 6]> = entries(&c).into_iter().filter(|e| e[1] == 13).collect();
        assert_eq!(tb.len(), 14);
        assert!(tb.iter().all(|e| e[0] == 4 && e[4..] == [0xFF, 0xFF]));
        // a live edit of one field sends that field
        let mut changed = doc.clone();
        changed["layers"][1]["trackball"]["right"]["divisor"] = json!(6);
        let new = compile_layers(&changed, None, &names, &kb, &custom, 0, None);
        let old = compile_layers(&doc, None, &names, &kb, &custom, 0, None);
        assert_eq!(live_cells(&entries(&old), &entries(&new)), vec![[4, 13, 0, 2, 0, 6]]);
        // and taking the trackball away sends its set fields back to unset
        let new = compile_layers(&factory, None, &names, &kb, &custom, 0, None);
        assert_eq!(live_cells(&entries(&old), &entries(&new)), vec![[4, 13, 0, 0, 0xFF, 0xFF], [4, 13, 0, 2, 0xFF, 0xFF]]);
        // an older keyboard: one line, none sent
        let c = compile_layers(&doc, None, &names, &keyboard(), &custom, 0, None);
        assert!(entries(&c).iter().all(|e| e[1] != 13));
        assert_eq!(c.errors, vec!["1 layer trackball settings: need keyboard firmware 5.36.0 or later".to_string()]);
        // a bad one says why, and the rest still go
        let mut bad = doc.clone();
        bad["layers"][1]["trackball"] = json!({"right": {"cpi": 150}});
        let c = compile_layers(&bad, None, &names, &kb, &custom, 0, None);
        assert_eq!(c.errors.len(), 1);
        assert!(c.errors[0].starts_with("_NAV.trackball: right.cpi"), "{:?}", c.errors);
    }

    #[test]
    fn haptics_are_kinds_14_to_16() {
        use crate::haptics::{KIND_ENCODER_HAPTIC as ENC, KIND_KEY_HAPTIC as KEY, KIND_LAYER_HAPTIC as LAYER};
        let names = crate::layer_file::Names::parse(&json!({ "colours": [ { "name": "___t___", "values": [255, 255] } ] }));
        let layer = |name: &str| json!({ "name": name, "keys": [], "leds": [], "dpad": [], "encoders": [] });
        let mut nav = layer("_NAV");
        nav["haptic"] = json!({"keys": "SOFT_BUMP_60", "when": "both"});
        let mut keys: Vec<Vec<Value>> = KEY_ROWS.iter().map(|n| vec![json!("___t___"); *n]).collect();
        keys[1][2] = json!("OFF");
        nav["haptics"] = json!(keys);
        let mut turns = vec![json!(["___t___", "___t___"]); ENCODERS];
        turns[2] = json!(["SHARP_CLICK_30", "___t___"]);
        nav["encoderHaptics"] = json!(turns);
        let doc = json!({"layers": [layer("_QWERTY"), nav]});
        let kb = KeyboardLayers { haptics: true, ..keyboard() };
        let custom = CustomKeycodes::new();
        let haptic = |c: &Compiled| -> Vec<[u8; 6]> { entries(c).into_iter().filter(|e| (LAYER..=ENC).contains(&e[1])).collect() };
        let c = compile_layers(&doc, None, &names, &kb, &custom, 0, None);
        assert!(c.errors.is_empty(), "{:?}", c.errors);
        let h = haptic(&c);
        assert_eq!(h.len(), 6 * (5 + 74 * 2 + 12), "every non-host layer, all none where it sets nothing");
        assert!(h.iter().all(|e| e[0] != 1), "not _APP, the host's");
        assert!(h.contains(&[4, LAYER, 3, 0, 0, 8]), "_NAV's keys soft bump 60");
        assert!(h.contains(&[4, LAYER, 4, 0, 0, 1]), "on both");
        assert!(h.contains(&[4, KEY, 14, 0, 0, 0]), "a key off");
        assert!(h.contains(&[4, ENC, 2, 0, 0, 6]), "the left ring's ccw turn");
        assert!(h.contains(&[0, KEY, 0, 0, 0xFF, 0xFF]), "_QWERTY sets nothing");
        // against a factory file with none: only what differs
        let factory = json!({"layers": [layer("_QWERTY"), layer("_NAV")]});
        let c = compile_layers(&doc, Some(&factory), &names, &kb, &custom, 0, Some(1));
        let mut h = haptic(&c);
        h.sort();
        assert_eq!(
            h,
            vec![
                [4, LAYER, 0, 0, 0xFF, 0xFF],
                [4, LAYER, 1, 0, 0xFF, 0xFF],
                [4, LAYER, 2, 0, 0xFF, 0xFF],
                [4, LAYER, 3, 0, 0, 8],
                [4, LAYER, 4, 0, 0, 1],
                [4, KEY, 14, 0, 0, 0],
                [4, KEY, 14, 1, 0xFF, 0xFF],
                [4, ENC, 2, 0, 0, 6],
            ]
        );
        // the factory has them and this file took them out: they go as none, so the compiled ones don't show
        let c = compile_layers(&factory, Some(&doc), &names, &kb, &custom, 0, Some(1));
        let h = haptic(&c);
        assert_eq!(h.len(), 8);
        assert!(h.iter().all(|e| e[0] == 4 && e[4..] == [0xFF, 0xFF]));
        // a live edit of one key sends that key; taking the part away sends its cells back to none
        let mut changed = doc.clone();
        changed["layers"][1]["haptics"][1][2] = json!({"effect": "OFF", "when": "release"});
        let old = compile_layers(&doc, None, &names, &kb, &custom, 0, None);
        let new = compile_layers(&changed, None, &names, &kb, &custom, 0, None);
        assert_eq!(live_cells(&entries(&old), &entries(&new)), vec![[4, KEY, 14, 1, 0, 2]]);
        let new = compile_layers(&factory, None, &names, &kb, &custom, 0, None);
        let mut gone = live_cells(&entries(&old), &entries(&new));
        gone.sort();
        assert_eq!(gone.len(), 4);
        assert!(gone.iter().all(|e| e[0] == 4 && e[4..] == [0xFF, 0xFF]));
        // an older keyboard: one line, none sent
        let c = compile_layers(&doc, None, &names, &keyboard(), &custom, 0, None);
        assert!(haptic(&c).is_empty());
        assert_eq!(c.errors, vec!["3 haptic settings: need keyboard firmware 5.38.0 or later".to_string()]);
        // a bad one says why, and the rest still go
        let mut bad = doc.clone();
        bad["layers"][1]["haptics"][0][0] = json!("LOUD");
        let c = compile_layers(&bad, None, &names, &kb, &custom, 0, None);
        assert_eq!(c.errors.len(), 1);
        assert!(c.errors[0].starts_with("_NAV.haptics.0.0: "), "{:?}", c.errors);
    }

    #[test]
    fn live_cells_are_the_changed_and_new_ones() {
        let old = [[0, KIND_LED, 1, 0, 0, 255], [0, KIND_KEY, 2, 0, 0, 4], [1, KIND_LED, 1, 0, 85, 255]];
        let new = [[0, KIND_LED, 1, 0, 0, 255], [0, KIND_KEY, 2, 0, 0, 5], [1, KIND_LED, 1, 0, 85, 255], [2, KIND_DPAD, 0, 0, 1, 2]];
        assert_eq!(live_cells(&old, &new), vec![[0, KIND_KEY, 2, 0, 0, 5], [2, KIND_DPAD, 0, 0, 1, 2]]);
        // a cell gone from new isn't sent
        assert!(live_cells(&new, &old[..2]).iter().all(|e| e[1] == KIND_KEY));
    }

    #[test]
    fn live_cells_from_two_layer_files() {
        let names = crate::layer_file::Names::parse(&json!({ "colours": [ { "name": "RED", "values": [0, 255] }, { "name": "GREEN", "values": [85, 255] } ] }));
        let doc = |led: &str| json!({"layers": [{"name": "_QWERTY", "keys": [["KC_A"]], "leds": [[led]]}]});
        let kb = keyboard();
        let custom = CustomKeycodes::new();
        let old = compile_layers(&doc("RED"), None, &names, &kb, &custom, 1, None);
        let new = compile_layers(&doc("GREEN"), None, &names, &kb, &custom, 2, None);
        assert_eq!(entries(&old).len(), 2);
        assert_eq!(live_cells(&entries(&old), &entries(&new)), vec![[0, KIND_LED, 0, 0, 85, 255]]);
    }

    #[test]
    fn format_3_has_only_the_cells_that_differ_from_the_factory_file() {
        let names = crate::layer_file::Names::parse(&json!({ "colours": [ { "name": "RED", "values": [0, 255] }, { "name": "GREEN", "values": [85, 255] } ] }));
        let doc = |led: &str| json!({"layers": [{"name": "_QWERTY", "keys": [["KC_A", "KC_B"]], "leds": [["RED", led]]}]});
        let (kb, custom) = (keyboard(), CustomKeycodes::new());
        let factory = doc("RED");
        let c = compile_layers(&doc("GREEN"), Some(&factory), &names, &kb, &custom, 0x0102_0304, Some(0xF0F1_F2F3));
        assert_eq!(c.data[4], FORMAT_SPARSE);
        assert_eq!(&c.data[16..24], &[1, 2, 3, 4, 0xF0, 0xF1, 0xF2, 0xF3], "the layers.json's crc, then the factory file's");
        assert_eq!(c.entries, 1);
        assert_eq!(&c.data[6..8], &[0, 1]);
        assert_eq!(c.data[12..16], crate::sync::crc32(&c.data[24..]).to_be_bytes(), "the crc covers the entries only");
        assert_eq!(entries(&c), vec![[0, KIND_LED, 1, 0, 85, 255]]);
        // the factory file itself: no cells
        assert_eq!(compile_layers(&factory, Some(&factory), &names, &kb, &custom, 0, Some(1)).entries, 0);
        // no factory file to leave cells out against: format 2, every cell
        let full = compile_layers(&doc("GREEN"), None, &names, &kb, &custom, 0, Some(1));
        assert_eq!((full.data[4], full.entries), (FORMAT_FROM_LAYERS, 4));
    }

    #[test]
    fn custom_keycodes_in_the_cells() {
        let names = crate::layer_file::Names::parse(&json!({ "colours": [ { "name": "RED", "values": [0, 255] }, { "name": "___t___", "values": [255, 255] } ] }));
        let doc = |mods: Value| json!({"layers": [{"name": "_QWERTY", "keys": [["COPY", "KC_B"]], "leds": [["RED", "RED"]]}],
                                       "keycodes": {"COPY": {"kind": "combo", "mods": mods, "key": "KC_C"}, "BAD": {"kind": "combo"}}});
        let (kb, custom) = (keyboard(), CustomKeycodes::new());
        let factory = doc(json!(["cmd"]));
        let c = compile_layers(&factory, None, &names, &kb, &custom, 0, None);
        let keys: Vec<[u8; 6]> = entries(&c).into_iter().filter(|e| e[1] == KIND_KEY).collect();
        assert_eq!(keys, vec![[0, KIND_KEY, 0, 0, 0x08, 0x06], [0, KIND_KEY, 1, 0, 0, 0x05]], "COPY is LGUI(KC_C); the keycodes aren't cells");
        assert_eq!(c.errors, vec!["keycodes.BAD: no key".to_string()]);
        // format 3: the same file sends nothing, but a cell whose custom keycode now means something else is sent
        assert_eq!(compile_layers(&factory, Some(&factory), &names, &kb, &custom, 0, Some(1)).entries, 0);
        let c = compile_layers(&doc(json!(["shift"])), Some(&factory), &names, &kb, &custom, 0, Some(1));
        assert_eq!(entries(&c), vec![[0, KIND_KEY, 0, 0, 0x02, 0x06]], "LSFT(KC_C)");
    }

    #[test]
    fn live_packets() {
        let cells: Vec<[u8; 6]> = (0..5).map(|i| [0, KIND_LED, i, 0, 85, 255]).collect();
        let b = LiveBatch { number: 7, target: 0x11223344, base: 0x55667788, layout_id: 0xAABBCCDD, cells };
        let begin = live_begin_packet(0x0102, &b);
        assert_eq!(&begin[..6], &[0xBA, 0xCE, LAYERS_TYPE, SUB_LIVE_BEGIN, 1, 2]);
        assert_eq!(&begin[6..20], &[7, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0xAA, 0xBB, 0xCC, 0xDD, 5]);
        let rest = live_cell_packets(0x0102, &b);
        assert_eq!(rest.len(), 3, "two packets of cells (4, then 1), then the commit");
        assert_eq!(&rest[0][3..8], &[SUB_LIVE_ENTRIES, 1, 2, 7, 0]);
        assert_eq!(&rest[0][8..14], &[0, KIND_LED, 0, 0, 85, 255]);
        assert_eq!(&rest[0][26..32], &[0, KIND_LED, 3, 0, 85, 255]);
        assert_eq!(&rest[1][6..8], &[7, 4]);
        assert_eq!(&rest[1][8..14], &[0, KIND_LED, 4, 0, 85, 255]);
        assert!(rest[1][14..].iter().all(|b| *b == 0));
        assert_eq!(&rest[2][3..7], &[SUB_LIVE_COMMIT, 1, 2, 7]);
        assert!(rest.iter().all(|p| p.len() == 32));
    }

    #[test]
    fn empty_overlay_is_a_header() {
        let c = compile(&Overlay::default(), &keyboard(), &CustomKeycodes::new());
        assert_eq!(c.data.len(), 16);
        assert_eq!(&c.data[6..8], &[0, 0]);
    }

    #[test]
    fn defines_and_layer_names_inside_functions() {
        let defines = BTreeMap::from([("KC_LAYRST".to_string(), "TO(_QWERTY)".to_string()), ("HYPR_A".to_string(), "HYPR(KC_A)".to_string())]);
        let layers = HashMap::from([("_QWERTY", 0), ("_NAV", 4)]);
        let custom = CustomKeycodes::new();
        assert_eq!(resolve_keycode("KC_LAYRST", &defines, &layers, &custom), keycode("TO(0)", &custom));
        assert_eq!(resolve_keycode("LT(_NAV, KC_SPC)", &defines, &layers, &custom), keycode("LT(4, KC_SPC)", &custom));
        assert_eq!(resolve_keycode("LSFT(HYPR_A)", &defines, &layers, &custom), keycode("LSFT(HYPR(KC_A))", &custom));
    }
}
