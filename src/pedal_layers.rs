// The foot pedals' layer block (the pedals' layers-on-pedals.md, phase 4): the pedal parts of the keyboard's
// layers.json (pedalKeys, pedalLeds), compiled with the keyboard's layer numbers and layout id and the pedals' own
// keycode numbers, and written to the pedals over _PEDAL_LAYERS (0x13), which keep it in eeprom and read it before
// their compiled layers. The sync worker runs it beside the keyboard's layers.bin (sync/mod.rs, layer_file_step). The
// pedals' side is arcpedals_mk2's keymaps/christrotter/layer_block.c; claude-tools/pedal-layers.swift talks the same
// protocol by hand.

use std::collections::HashMap;
use std::time::Duration;

use serde_json::Value;
use tokio::sync::broadcast;

use crate::keyboard::requests::{self, Matcher, Policy, Source, REPLIES};
use crate::layer_file::{Names, PEDALS_PER_FOOT, PEDAL_FEET};
use crate::layers::KeyboardLayers;
use crate::profiles::CustomKeycodes;

pub const PEDAL_LAYERS_TYPE: u8 = 0x13;

const SOURCE_ID: [u8; 2] = [0xBA, 0xCE];
const SUB_INFO: u8 = 0x01;
const SUB_NAME: u8 = 0x02;
const SUB_BEGIN: u8 = 0x03;
const SUB_CHUNK: u8 = 0x04;
const SUB_COMMIT: u8 = 0x05;
const REPLY_WAIT: Duration = Duration::from_millis(300);
const COMMIT_WAIT: Duration = Duration::from_millis(1000); // the commit writes the eeprom
const ATTEMPTS: usize = 3;

const FORMAT: u8 = 1;
const HEADER: usize = 16;
const CELLS: usize = PEDAL_FEET * PEDALS_PER_FOOT;
const LAYER_BYTES: usize = 1 + CELLS * 2 + CELLS * 2;
const BLOCK_MAX: usize = 256; // the pedals' EECONFIG_USER_DATA_SIZE
const CHUNK_MAX: usize = 20;
const KC_TRNS: u16 = 0x0001;
const LED_TRANSPARENT: (u8, u8) = (255, 255);
const LED_OFF: (u8, u8) = (255, 0);

// the block's status as the pedals report it (layer_block.c's ST_*); 7 and 8 are the host's
pub const STATUS_NAMES: &[&str] = &["none", "applied", "pending", "other-firmware", "damaged", "", "safe-start"];
pub const STATUS_DAMAGED: u8 = 4;
// a request's result (layer_block.c's R_*)
const RESULTS: &[&str] = &["ok", "busy", "too big", "wrong offset", "not begun", "damaged", "other firmware", "incomplete"];
const R_OK: u8 = 0;
const R_OFFSET: u8 = 3;

/// The block for the pedals, and what went into it
pub struct Block {
    pub data: Vec<u8>,
    pub cells: usize,         // pedal cells from layers.json in it
    pub errors: Vec<String>,  // cells put in as transparent, with why
}

impl Block {
    /// bytes 12-15: the crc of the cells, which the pedals' info reports for the block they have
    pub fn crc(&self) -> u32 {
        u32::from_be_bytes([self.data[12], self.data[13], self.data[14], self.data[15]])
    }
}

/// What the pedals say about their block (sub 0x01)
#[derive(Clone, Debug, PartialEq)]
pub struct Info {
    pub status: u8,
    pub layout_id: u32,          // the pedals' numbering, which a block must carry
    pub crc: u32,                // the live block's cells, 0 with none
    pub keyboard_layout_id: u32, // the keyboard's it was built for
    pub other_foot: u8,          // 0 not heard, 1 the same block, 2 different
    pub pending: bool,           // a committed block waiting for no pedal to be down
}

// a pedal led as layers.json writes one: a colour name (layer-names.json's), `[h, s]` (a colour with no name, the
// app's Custom…), `{h, s, v}`, ___t___ or ___o___
fn led(value: &Value, colours: &HashMap<String, (u8, u8)>) -> Result<(u8, u8), String> {
    if let Some(a) = value.as_array() {
        let part = |v: &Value| v.as_u64().filter(|n| *n <= 255).map(|n| n as u8);
        return match a[..] {
            [ref h, ref s] => match (part(h), part(s)) {
                (Some(255), Some(255)) => Err(format!("{value} is the transparent led, not a colour")),
                (Some(255), Some(0)) => Ok((0, 0)),
                (Some(h), Some(s)) => Ok((h, s)),
                _ => Err(format!("{value}: a led's hue and saturation are 0-255")),
            },
            _ => Err(format!("{value} isn't [h, s]")),
        };
    }
    let text = value.as_str().ok_or("a pedal led is a colour name or [h, s]")?.trim();
    match text {
        "___t___" => return Ok(LED_TRANSPARENT),
        "___o___" => return Ok(LED_OFF),
        "___b___" | "___n___" => return Err(format!("the pedals' block has no {text} (the pedals' 1.5.0)")),
        _ => {}
    }
    let (h, s) = if let Some(inner) = text.strip_prefix('{').and_then(|t| t.strip_suffix('}')) {
        let parts: Vec<Option<u8>> = inner.split(',').map(|p| p.trim().parse().ok()).collect();
        match parts[..] {
            [Some(h), Some(s), ..] if parts.len() <= 3 => (h, s),
            _ => return Err(format!("{text} isn't {{h, s, v}}")),
        }
    } else {
        *colours.get(text).ok_or_else(|| format!("no colour {text} in layer-names.json"))?
    };
    match (h, s) {
        (255, 255) => Err(format!("{text} is the transparent led, not a colour")),
        (255, 0) => Ok((0, 0)), // no saturation: the hue doesn't show, and 255 0 means off
        hs => Ok(hs),
    }
}

/// The block from a layers.json's pedal parts (layer_block.c's layout, big-endian): `PL`, the format, the layer count
/// (the keyboard's, so a layer's index is its number there), the keyboard's layout id, the pedals', the crc-32 of the
/// cells; then per keyboard layer a flag (1: it has pedal cells), and if set 8 keycodes and 8 leds (h, s; 255 255
/// transparent, 255 0 off), each foot's left, toe, ball, right. A layer with only one of the two parts has the other
/// transparent; a host layer (`_APP`, the profile's) none. A cell that doesn't resolve goes in as transparent and is
/// reported. Keycodes are QMK's and the pedals' own (`pedal_custom`), never the keyboard's custom ones. None when the
/// keyboard has more layers than the pedals' eeprom holds.
pub fn compile(doc: &Value, names: &Names, kb: &KeyboardLayers, pedal_custom: &CustomKeycodes, pedals_layout_id: u32) -> Result<Block, String> {
    if HEADER + kb.names.len() * LAYER_BYTES > BLOCK_MAX {
        return Err(format!("the keyboard's {} layers don't fit the pedals' {BLOCK_MAX}-byte block", kb.names.len()));
    }
    let layer_numbers: HashMap<&str, usize> = kb.names.iter().enumerate().map(|(i, n)| (n.as_str(), i)).collect();
    let colours = names.colour_map();
    let doc_layers: Vec<&Value> = doc.get("layers").and_then(|l| l.as_array()).map(|a| a.iter().collect()).unwrap_or_default();
    let mut errors = Vec::new();
    let mut count = 0;
    for layer in &doc_layers {
        let name = layer.get("name").and_then(|n| n.as_str()).unwrap_or("");
        let has = crate::layer_file::PEDAL_PARTS.iter().any(|p| layer.get(*p).is_some());
        if has && !layer_numbers.contains_key(name) {
            errors.push(format!("{name}: the keyboard has no layer {name}; its pedal cells are left out"));
        }
    }
    let mut cells = Vec::new();
    for (index, name) in kb.names.iter().enumerate() {
        let layer = doc_layers.iter().find(|l| l.get("name").and_then(|n| n.as_str()) == Some(name.as_str()));
        let keys = layer.and_then(|l| l.get("pedalKeys"));
        let leds = layer.and_then(|l| l.get("pedalLeds"));
        if kb.host.get(index) == Some(&true) || (keys.is_none() && leds.is_none()) {
            cells.push(0);
            continue;
        }
        cells.push(1);
        fn cell(part: Option<&Value>, foot: usize, pedal: usize) -> Option<&Value> {
            part.and_then(|p| p.get(foot)).and_then(|r| r.get(pedal))
        }
        for foot in 0..PEDAL_FEET {
            for pedal in 0..PEDALS_PER_FOOT {
                let k = match cell(keys, foot, pedal) {
                    None => KC_TRNS,
                    Some(v) => {
                        count += 1;
                        let resolved = v.as_str().ok_or_else(|| "a pedal key holds a keycode, as text".to_string()).and_then(|text| {
                            crate::layers::resolve_keycode(text, &names.defines, &layer_numbers, pedal_custom)
                        });
                        resolved.unwrap_or_else(|why| {
                            errors.push(format!("{name}.pedalKeys.{foot}.{pedal}: {why}"));
                            KC_TRNS
                        })
                    }
                };
                cells.extend_from_slice(&k.to_be_bytes());
            }
        }
        for foot in 0..PEDAL_FEET {
            for pedal in 0..PEDALS_PER_FOOT {
                let (h, s) = match cell(leds, foot, pedal) {
                    None => LED_TRANSPARENT,
                    Some(v) => {
                        count += 1;
                        led(v, &colours).unwrap_or_else(|why| {
                            errors.push(format!("{name}.pedalLeds.{foot}.{pedal}: {why}"));
                            LED_TRANSPARENT
                        })
                    }
                };
                cells.extend_from_slice(&[h, s]);
            }
        }
    }
    let mut data = Vec::with_capacity(HEADER + cells.len());
    data.extend_from_slice(b"PL");
    data.push(FORMAT);
    data.push(kb.names.len() as u8);
    data.extend_from_slice(&kb.layout_id.to_be_bytes());
    data.extend_from_slice(&pedals_layout_id.to_be_bytes());
    data.extend_from_slice(&crate::sync::crc32(&cells).to_be_bytes());
    data.extend_from_slice(&cells);
    Ok(Block { data, cells: count, errors })
}

/// Talks _PEDAL_LAYERS to the pedals, one request at a time, through the request layer (keyboard/requests.rs), to the
/// device that reports the pedal layers feature. None or an error when they don't answer; why is logged.
pub struct PedalLayersClient {
    host_to_device: broadcast::Sender<Vec<u8>>,
    id: u16,
}

impl PedalLayersClient {
    pub fn new(host_to_device: broadcast::Sender<Vec<u8>>) -> Self {
        let seed = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.subsec_nanos()).unwrap_or(0);
        PedalLayersClient { host_to_device, id: (seed >> 4) as u16 }
    }

    fn request(&mut self, sub: u8, args: &[u8], wait: Duration, attempts: usize) -> Option<Vec<u8>> {
        let id = &mut self.id;
        let source = Source::Feature(crate::ident::PEDAL_LAYERS);
        let result = requests::request(&self.host_to_device, &REPLIES, Policy { wait, attempts }, source, || {
            *id = id.wrapping_add(1);
            let mut p = vec![0u8; 32];
            p[0..2].copy_from_slice(&SOURCE_ID);
            p[2] = PEDAL_LAYERS_TYPE;
            p[3] = sub;
            p[4..6].copy_from_slice(&id.to_be_bytes());
            p[6..6 + args.len()].copy_from_slice(args);
            let want = *id;
            let matches: Matcher =
                Box::new(move |d| d.len() >= 32 && d[2] == PEDAL_LAYERS_TYPE && d[3] == sub && u16::from_be_bytes([d[4], d[5]]) == want);
            (vec![p], matches)
        });
        match result {
            Ok(reply) => Some(reply.data),
            Err(e) => {
                tracing::info!("pedal layers: asked for {}: {e}", ["", "info", "a keycode name", "begin", "a chunk", "commit"][sub as usize]);
                None
            }
        }
    }

    pub fn info(&mut self) -> Option<Info> {
        let r = self.request(SUB_INFO, &[], REPLY_WAIT, ATTEMPTS)?;
        if r[6] != FORMAT {
            tracing::warn!("pedal layers: the pedals' block format is {}, this host's {FORMAT}", r[6]);
            return None;
        }
        let u32_at = |i: usize| u32::from_be_bytes([r[i], r[i + 1], r[i + 2], r[i + 3]]);
        Some(Info { status: r[7], layout_id: u32_at(8), crc: u32_at(12), keyboard_layout_id: u32_at(16), other_foot: r[20], pending: r[25] != 0 })
    }

    /// The pedals' own keycodes (KC_KB_RECT and the like), by name
    pub fn keycodes(&mut self) -> Option<CustomKeycodes> {
        let mut out = CustomKeycodes::new();
        let (mut index, mut count) = (0u8, 1u8);
        while index < count {
            let r = self.request(SUB_NAME, &[index], REPLY_WAIT, ATTEMPTS)?;
            count = r[7];
            if index < count {
                let name: String = r[10..].iter().take_while(|b| **b != 0).map(|b| *b as char).collect();
                out.insert(name, u16::from_be_bytes([r[8], r[9]]));
            }
            index += 1;
        }
        Some(out)
    }

    /// Writes a block: begin, chunks, commit. The pedals swap it in once no pedal is down, and copy it to the other foot
    pub fn write(&mut self, block: &[u8]) -> Result<(), String> {
        let crc = crate::sync::crc32(block);
        let mut args = (block.len() as u16).to_be_bytes().to_vec();
        args.extend_from_slice(&crc.to_be_bytes());
        let r = self.request(SUB_BEGIN, &args, REPLY_WAIT, ATTEMPTS).ok_or("no reply to begin")?;
        if r[6] != R_OK {
            return Err(format!("begin: {}", result_name(r[6])));
        }
        let mut offset = 0;
        while offset < block.len() {
            let n = CHUNK_MAX.min(block.len() - offset);
            let mut args = (offset as u16).to_be_bytes().to_vec();
            args.push(n as u8);
            args.extend_from_slice(&block[offset..offset + n]);
            let r = self.request(SUB_CHUNK, &args, REPLY_WAIT, ATTEMPTS).ok_or_else(|| format!("no reply to the chunk at {offset}"))?;
            match r[6] {
                R_OK => offset += n,
                // a resend of a chunk that had landed, its reply lost: the pedals are already past it
                R_OFFSET if (offset + n..=block.len()).contains(&(u16::from_be_bytes([r[7], r[8]]) as usize)) => {
                    offset = u16::from_be_bytes([r[7], r[8]]) as usize
                }
                other => return Err(format!("the chunk at {offset}: {}", result_name(other))),
            }
        }
        // once: a resent commit after one that landed would read "not begun"; the next info shows how it went
        let r = self.request(SUB_COMMIT, &[], COMMIT_WAIT, 1).ok_or("no reply to commit")?;
        if r[6] != R_OK {
            return Err(format!("commit: {}", result_name(r[6])));
        }
        Ok(())
    }
}

fn result_name(r: u8) -> String {
    RESULTS.get(r as usize).map_or_else(|| format!("result {r}"), |s| s.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn keyboard(layout_id: u32) -> KeyboardLayers {
        let names = ["_QWERTY", "_APP", "_MOUSE", "_SYMBOLS", "_NAV", "_RECT", "_MGMT"].map(String::from).to_vec();
        let host = names.iter().map(|n| n == "_APP").collect();
        KeyboardLayers { layout_id, names, host, encoder_leds: true, layer_fields: true, keycode_section: false, panel_leds: false, anims: false, layer_anims: false, encoder_anims: false }
    }

    // the pedals' six, numbered as the pedals 1.5.0 report them (pedal-layers.swift names)
    fn pedal_custom() -> CustomKeycodes {
        ["KC_CYCLE_LAYERS", "KC_PD_LAYER", "KC_TEST", "KC_KB_DRAGSCROLL", "KC_KB_ONESHOT_GUI", "KC_KB_RECT"]
            .iter()
            .enumerate()
            .map(|(i, n)| (n.to_string(), 0x7E40 + i as u16))
            .collect()
    }

    // pedal-layers.swift's test block, which the pedals 1.5.0 took on both feet and reported as crc 314bc9f9
    // (2026-12-17): the same cells from a layers.json must give the same bytes
    #[test]
    fn matches_the_block_the_pedals_took() {
        let (g, b, t) = ("{85, 255, 255}", "{170, 255, 255}", "___t___");
        let doc = json!({"layers": [
            {"name": "_QWERTY", "pedalKeys": [["KC_A", "KC_B", "_______", "KC_D"], ["KC_E", "KC_F", "_______", "KC_H"]],
             "pedalLeds": [[g, g, t, g], [g, g, t, g]]},
            {"name": "_APP", "host": true},
            {"name": "_MGMT", "pedalKeys": [["_______", "KC_M", "_______", "_______"], ["_______", "_______", "_______", "_______"]],
             "pedalLeds": [[t, b, t, t], [t, t, t, t]]},
        ]});
        let block = compile(&doc, &Names::default(), &keyboard(0), &pedal_custom(), 0x2AE2_0187).unwrap();
        assert!(block.errors.is_empty(), "{:?}", block.errors);
        assert_eq!(block.data.len(), 87, "the test tool wrote 87 bytes");
        assert_eq!(block.crc(), 0x314B_C9F9);
        assert_eq!(&block.data[0..4], &[b'P', b'L', 1, 7]);
        assert_eq!(&block.data[8..12], &[0x2A, 0xE2, 0x01, 0x87]);
        assert_eq!(block.data[16], 1, "_QWERTY has cells");
        assert_eq!(&block.data[17..19], &[0, 0x04], "the left foot's left pedal, KC_A");
        assert_eq!(block.data[16 + LAYER_BYTES], 0, "_APP is the profile's");
        assert_eq!(block.cells, 32);
    }

    // the firmware repo's board template: every pedal cell resolves with the pedals' own keycodes (skipped without the repo)
    #[test]
    fn the_repo_layers_compile() {
        let dir = std::env::var_os("HOME").map(std::path::PathBuf::from).unwrap_or_default().join("git/qmk_firmware/keyboards/handwired/arcboard_mk22/keymaps/christrotter");
        let (Ok(doc), Ok(names)) = (crate::custom_keycodes::repo_template(&dir), std::fs::read(dir.join("layer-names.json"))) else { return };
        let doc: Value = serde_json::from_slice(&doc).unwrap();
        let names = Names::parse(&serde_json::from_slice(&names).unwrap());
        let block = compile(&doc, &names, &keyboard(1), &pedal_custom(), 2).unwrap();
        assert!(block.errors.is_empty(), "{:?}", block.errors);
        assert!(block.data.len() <= BLOCK_MAX);
    }

    // a led with no colour name, as the app's Custom… writes it
    #[test]
    fn hue_sat_leds() {
        let none = HashMap::new();
        assert_eq!(led(&json!([30, 200]), &none), Ok((30, 200)));
        assert_eq!(led(&json!([255, 0]), &none), Ok((0, 0)), "no saturation: 255 0 would be off");
        assert!(led(&json!([255, 255]), &none).is_err(), "the transparent led's value");
        assert!(led(&json!([1, 256]), &none).is_err());
        assert!(led(&json!([1, 2, 3]), &none).is_err());
    }

    #[test]
    fn bad_cells_go_in_transparent() {
        let doc = json!({"layers": [
            {"name": "_QWERTY", "pedalKeys": [["DRG_TOG", "KC_A", "MO(_NAV)", "KC_KB_RECT"]],
             "pedalLeds": [["___b___", "NOPE", "___o___", "{255, 0, 255}"], ["{1, 2}"]]},
            {"name": "_GONE", "pedalKeys": []},
        ]});
        let block = compile(&doc, &Names::default(), &keyboard(0), &pedal_custom(), 0).unwrap();
        let cells = &block.data[17..17 + 32];
        assert_eq!(&cells[0..8], &[0, 1, 0, 0x04, 0x52, 0x24, 0x7E, 0x45], "DRG_TOG (the keyboard's) transparent, MO(4), the pedals' own");
        assert_eq!(&cells[8..10], &[0, 1], "a missing foot is transparent");
        assert_eq!(&cells[16..26], &[255, 255, 255, 255, 255, 0, 0, 0, 1, 2], "___b___ and an unknown name transparent, off, white, {{1, 2}}");
        assert_eq!(block.errors.len(), 4, "{:?}", block.errors);
        assert!(block.errors.iter().any(|e| e.contains("_GONE")));
    }

    #[test]
    fn too_many_layers_is_refused() {
        let mut kb = keyboard(0);
        kb.names.push("_EIGHTH".into());
        kb.host.push(false);
        assert!(compile(&json!({"layers": []}), &Names::default(), &kb, &pedal_custom(), 0).is_err());
    }
}
