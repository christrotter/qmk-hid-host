// The led animations (the firmware's led-animations.md, R1; firmware 5.30.0, _IDENT layers 9) as layers.bin carries
// them. layers.json has the presets by name at its top (`animations`) and each layer's `ledAnims` and `dpadAnims`, each
// cell `___t___`, a preset's name or `{"preset": NAME, ...fields}` (layer_file.rs). The keyboard holds a table of
// resolved animations (a preset, a cell's tuning over it, the effect's defaults under both) and per led an entry
// number: entry kind 10 is a table entry's field, kind 9 a led's entry. A file with any kind 10 replaces the compiled
// table and every compiled cell, so when this Mac's animations differ from the factory file's at all, every animated
// led goes in; when they're the same, none do and the compiled ones show. gen-layers.py resolves them the same way
// (anim_tables); keep them in step. A layer's own animation (R2, firmware 5.31.0), `layer.animation`, is entry kind
// 11: its table entry and its targets. The encoders' (R4, 5.33.0): `encoderAnims`, kind 9 sub 2, and each one's turn
// style, `encoderTurns`, kind 12.

use std::collections::{BTreeMap, HashMap};

use serde_json::{Map, Value};

use crate::layers::{DPAD_HALF, ENCODERS, LED_ROWS};

pub const KIND_ANIM: u8 = 9;
pub const KIND_ANIM_FIELD: u8 = 10;
pub const KIND_LAYER_ANIM: u8 = 11;
pub const KIND_ENCODER_TURN: u8 = 12;
/// The turn styles of `encoderTurns` cells (R4), as the firmware's LED_ANIM_TURN_*.
const TURN_STYLES: [(&str, u8); 2] = [("sides", 1), ("meter", 2)];

/// A turn style's number (`sides` 1, `meter` 2), as a layer's `encoderTurns` cell or a profile encoder slot's `turn`.
pub fn turn_style(name: &str) -> Option<u8> {
    TURN_STYLES.iter().find(|(n, _)| *n == name).map(|(_, s)| *s)
}
// a layer's own animation's targets (R2; the firmware's LED_ANIM_TARGET_*), and those it has without "targets"
const TARGETS: [(&str, u8); 3] = [("leds", 1), ("fin", 2), ("wled", 4)];
const DEFAULT_TARGETS: u8 = 1 | 2;
pub const TABLE_MAX: usize = 32; // the firmware's LED_ANIMS_MAX
const NONE: &str = "___t___";
// each effect: its number in the firmware's led_anims.h, and its defaults (period ms, depth %, colour)
const EFFECTS: [(&str, u8, u16, u8, Option<&str>); 5] = [
    ("breathe", 1, 3000, 60, None),
    ("pulse", 2, 1500, 60, None),
    ("blink", 3, 1000, 60, None),
    ("construction", 4, 1500, 100, Some("YELLOW")), // 750 ms each colour
    ("rainbow", 5, 4000, 100, None),
];
const PERIOD: (u64, u64) = (200, 20000);
// a table entry's fields as kind 10's sub
const FIELD_EFFECT: u8 = 0;
const FIELD_PERIOD: u8 = 1;
const FIELD_DEPTH: u8 = 2;
const FIELD_COLOUR: u8 = 3;
const FIELD_COLOUR2: u8 = 4;
const FIELD_FLAGS: u8 = 5;
const FLAG_STAGGER: u16 = 1;
const FLAG_COLOUR: u16 = 2;
const FLAG_COLOUR2: u16 = 4;

/// One animation, resolved.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Anim {
    effect: u8,
    period: u16,
    depth: u8,
    colour: Option<(u8, u8)>,
    colour2: Option<(u8, u8)>,
    stagger: bool,
}

/// An animation's bytes on the pedals' layer block (pedal_layers.rs): effect, depth, period (big-endian), colour,
/// colour2, flags.
pub const WIRE_BYTES: usize = 9;

impl Anim {
    /// As the pedals' layer block has it (WIRE_BYTES)
    pub fn wire(&self) -> [u8; WIRE_BYTES] {
        let flags = if self.stagger { FLAG_STAGGER } else { 0 }
            | if self.colour.is_some() { FLAG_COLOUR } else { 0 }
            | if self.colour2.is_some() { FLAG_COLOUR2 } else { 0 };
        let (h, s) = self.colour.unwrap_or((0, 0));
        let (h2, s2) = self.colour2.unwrap_or((0, 0));
        [self.effect, self.depth, (self.period >> 8) as u8, self.period as u8, h, s, h2, s2, flags as u8]
    }

    // its table entry's fields, as kind 10 entries
    fn entries(&self, slot: u8) -> Vec<[u8; 6]> {
        let num = |sub: u8, v: u16| [0, KIND_ANIM_FIELD, slot, sub, (v >> 8) as u8, v as u8];
        let hs = |sub: u8, c: Option<(u8, u8)>| {
            let (h, s) = c.unwrap_or((0, 0));
            [0, KIND_ANIM_FIELD, slot, sub, h, s]
        };
        let flags = if self.stagger { FLAG_STAGGER } else { 0 }
            | if self.colour.is_some() { FLAG_COLOUR } else { 0 }
            | if self.colour2.is_some() { FLAG_COLOUR2 } else { 0 };
        vec![
            num(FIELD_EFFECT, self.effect as u16),
            num(FIELD_PERIOD, self.period),
            num(FIELD_DEPTH, self.depth as u16),
            hs(FIELD_COLOUR, self.colour),
            hs(FIELD_COLOUR2, self.colour2),
            num(FIELD_FLAGS, flags),
        ]
    }
}

/// A cell resolved against the presets: None for `___t___`. `colour` reads a colour as a led takes one.
pub fn resolve(cell: &Value, presets: &Map<String, Value>, colour: &dyn Fn(&Value) -> Result<(u8, u8), String>) -> Result<Option<Anim>, String> {
    let (name, tuning) = match cell {
        Value::String(s) if s == NONE => return Ok(None),
        Value::String(s) => (s.as_str(), None),
        Value::Object(m) => match m.get("preset").and_then(|p| p.as_str()) {
            Some(p) => (p, Some(m)),
            None => return Err("an animation cell is a preset's name or {\"preset\": name, ...}".to_string()),
        },
        _ => return Err("an animation cell is ___t___, a preset's name or {\"preset\": name, ...}".to_string()),
    };
    let preset = presets.get(name).and_then(|p| p.as_object()).ok_or_else(|| format!("no animation {name}"))?;
    if tuning.is_some_and(|t| t.contains_key("effect")) {
        return Err("a cell can't change an animation's effect".to_string());
    }
    let field = |key: &str| tuning.and_then(|t| t.get(key)).or_else(|| preset.get(key));
    let effect = preset.get("effect").and_then(|e| e.as_str()).unwrap_or("");
    let &(_, number, period, depth, default_colour) =
        EFFECTS.iter().find(|(n, ..)| *n == effect).ok_or_else(|| format!("{name}: no effect {effect:?}"))?;
    let period = match field("period") {
        None => period,
        Some(v) => v.as_u64().filter(|p| (PERIOD.0..=PERIOD.1).contains(p)).ok_or(format!("{name}: period is ms, {}-{}", PERIOD.0, PERIOD.1))? as u16,
    };
    let depth = match field("depth") {
        None => depth,
        Some(v) => v.as_u64().filter(|d| *d <= 100).ok_or(format!("{name}: depth is 0-100"))? as u8,
    };
    let colour_of = |key: &str, default: Option<&str>| -> Result<Option<(u8, u8)>, String> {
        match field(key) {
            Some(v) => colour(v).map(Some).map_err(|e| format!("{name}: {key}: {e}")),
            None => default.map(|d| colour(&Value::String(d.to_string()))).transpose().map_err(|e| format!("{name}: {key}: {e}")),
        }
    };
    let stagger = match field("stagger") {
        None => false,
        Some(v) => v.as_bool().ok_or(format!("{name}: stagger is true or false"))?,
    };
    Ok(Some(Anim { effect: number, period, depth, colour: colour_of("colour", default_colour)?, colour2: colour_of("colour2", None)?, stagger }))
}

// a doc's animations: its presets and every animated cell, `___t___` left out, so a part that's all `___t___` and one
// that isn't there are the same
fn animations(doc: &Value) -> BTreeMap<String, Value> {
    crate::layer_file::cells(doc)
        .into_iter()
        .filter(|(c, v)| crate::layer_file::is_animation_cell(c) || (crate::layer_file::is_anim_cell(c) && v.as_str() != Some(NONE)))
        .collect()
}

// an animation's table entry, added if it's new; None when the table is full
fn slot_of(table: &mut Vec<Anim>, anim: Anim) -> Option<u8> {
    match table.iter().position(|a| *a == anim) {
        Some(i) => Some(i as u8),
        None if table.len() < TABLE_MAX => {
            table.push(anim);
            Some(table.len() as u8 - 1)
        }
        None => None,
    }
}

/// A layer's own animation's targets, as the firmware's bits: `leds` and `fin` without them.
pub fn targets(cell: &Value) -> Result<u8, String> {
    let Some(list) = cell.get("targets") else { return Ok(DEFAULT_TARGETS) };
    let list = list.as_array().filter(|l| !l.is_empty()).ok_or("targets is one or more of leds, fin, wled")?;
    let mut bits = 0;
    for t in list {
        let &(_, bit) = TARGETS.iter().find(|(n, _)| Some(*n) == t.as_str()).ok_or("targets is one or more of leds, fin, wled")?;
        if bits & bit != 0 {
            return Err("a target is listed twice".to_string());
        }
        bits |= bit;
    }
    Ok(bits)
}

/// layers.bin's animation entries for `doc` (kind 10, then kind 9; unsorted), and why any cell was left out: none when
/// its animations are the factory file's, or it has none and there's no factory file (the compiled ones show).
pub fn entries(
    doc: &Value,
    factory: Option<&Value>,
    layers: &HashMap<&str, usize>,
    host: &[bool],
    colour: &dyn Fn(&Value) -> Result<(u8, u8), String>,
) -> (Vec<[u8; 6]>, Vec<String>) {
    // no factory file is none: the compiled table then can't be told apart, so a doc with no animations sends none
    let mine = animations(doc);
    if factory.map(animations).unwrap_or_default() == mine {
        return (Vec::new(), Vec::new());
    }
    let presets = doc.get(crate::layer_file::ANIMATIONS).and_then(|a| a.as_object()).cloned().unwrap_or_default();
    let (mut table, mut leds, mut errors) = (Vec::<Anim>::new(), Vec::new(), Vec::new());
    for (cell, value) in mine.iter().filter(|(c, _)| crate::layer_file::is_anim_cell(c)) {
        let bits: Vec<&str> = cell.split('.').collect();
        if let [layer, crate::layer_file::LAYER_ANIMATION] = bits[..] {
            let Some(&l) = layers.get(layer) else {
                errors.push(format!("{cell}: no such layer on the keyboard"));
                continue;
            };
            if host.get(l).copied().unwrap_or(false) {
                errors.push(format!("{cell}: not on a host layer yet"));
                continue;
            }
            let result = targets(value).and_then(|t| Ok((resolve(value, &presets, colour)?, t)));
            match result {
                Ok((Some(anim), targets)) => match slot_of(&mut table, anim) {
                    Some(slot) => leds.push([l as u8, KIND_LAYER_ANIM, 0, 0, slot, targets]),
                    None => errors.push(format!("{cell}: more than {TABLE_MAX} different animations")),
                },
                Ok((None, _)) => {}
                Err(why) => errors.push(format!("{cell}: {why}")),
            }
            continue;
        }
        let [layer, part, row, col] = bits[..] else { continue };
        let (Some(&l), Ok(row), Ok(col)) = (layers.get(layer), row.parse::<usize>(), col.parse::<usize>()) else {
            errors.push(format!("{cell}: no such layer on the keyboard"));
            continue;
        };
        if host.get(l).copied().unwrap_or(false) {
            errors.push(format!("{cell}: the host fills this layer"));
            continue;
        }
        if crate::layer_file::TURN_PARTS.contains(&part) {
            match value.as_str().and_then(turn_style) {
                Some(style) if row == 0 && col < ENCODERS => leds.push([l as u8, KIND_ENCODER_TURN, col as u8, 0, 0, style]),
                Some(_) => errors.push(format!("{cell}: no such encoder")),
                None => errors.push(format!("{cell}: a turn is ___t___, sides or meter")),
            }
            continue;
        }
        let place = match part {
            "ledAnims" if row < LED_ROWS.len() && col < LED_ROWS[row] => ((LED_ROWS[..row].iter().sum::<usize>() + col) as u8, 0),
            "dpadAnims" if row < 2 && col < DPAD_HALF => ((row * DPAD_HALF + col) as u8, 1),
            "encoderAnims" if row == 0 && col < ENCODERS => (col as u8, 2),
            _ => {
                errors.push(format!("{cell}: no such led"));
                continue;
            }
        };
        let anim = match resolve(value, &presets, colour) {
            Ok(Some(a)) => a,
            Ok(None) => continue,
            Err(why) => {
                errors.push(format!("{cell}: {why}"));
                continue;
            }
        };
        let Some(slot) = slot_of(&mut table, anim) else {
            errors.push(format!("{cell}: more than {TABLE_MAX} different animations"));
            continue;
        };
        leds.push([l as u8, KIND_ANIM, place.0, place.1, slot, 0]);
    }
    let mut out: Vec<[u8; 6]> = table.iter().enumerate().flat_map(|(i, a)| a.entries(i as u8)).collect();
    if out.is_empty() {
        // no animation at all, over factory ones: one entry, so the file still replaces the compiled table and cells
        out.push([0, KIND_ANIM_FIELD, 0, FIELD_EFFECT, 0, 1]);
    }
    out.extend(leds);
    (out, errors)
}

// MARK: app profiles (R3, firmware 5.32.0)

pub const PROFILE_TABLE_MAX: usize = 8; // the firmware's APP_ANIMS_MAX
const ENTRY_ANIM: u8 = 2;
const ENTRY_ANIM_COLOURS: u8 = 3;
const ENTRY_ANIM_USE: u8 = 4;
const SLOT_ANIM_TABLE: u8 = 0xFA;
pub const SLOT_PROFILE_ANIM: u8 = 0xFB;
/// An encoder's turn style on its led slot (0xF0 + encoder): `[slot, 5, style, 0...]` (R4, 5.33.0).
pub const ENTRY_ENCODER_TURN: u8 = 5;

// the board's presets (layers.json's `animations`) for the profiles, as the sync worker last read them, and a version
// counting changes, so the pusher reloads the profiles on one
static PRESETS: std::sync::Mutex<(u64, Option<Map<String, Value>>)> = std::sync::Mutex::new((0, None));

/// Hands the pusher a layers.json's presets (the sync worker, each time it builds from one); only a change counts.
pub fn publish(doc: &Value) {
    let presets = doc.get(crate::layer_file::ANIMATIONS).and_then(|a| a.as_object()).cloned().unwrap_or_default();
    let mut p = PRESETS.lock().unwrap_or_else(|e| e.into_inner());
    if p.1.as_ref() != Some(&presets) {
        tracing::info!("animations: {} presets for profiles", presets.len());
        p.0 += 1;
        p.1 = Some(presets);
    }
}

/// The published presets and their version (0 before any).
pub fn published() -> (u64, Map<String, Value>) {
    let p = PRESETS.lock().unwrap_or_else(|e| e.into_inner());
    (p.0, p.1.clone().unwrap_or_default())
}

/// An app profile's animations as its push's entries (app-profiles.md): a table of up to PROFILE_TABLE_MAX, each
/// entry's effect, depth, flags and period (type 2) and colours (type 3) on slot 0xFA; then each slot's (type 4 on the
/// slot) and the profile's own with its targets (type 4 on 0xFB).
#[derive(Default)]
pub struct ProfileAnims {
    table: Vec<Anim>,
    uses: Vec<[u8; 8]>,
}

impl ProfileAnims {
    /// A slot's animation cell (a key or dpad slot's number), or the profile's own (`targets` Some, slot
    /// SLOT_PROFILE_ANIM). `___t___` adds nothing.
    pub fn add(&mut self, slot: u8, cell: &Value, targets: Option<u8>, presets: &Map<String, Value>) -> Result<(), String> {
        let Some(anim) = resolve(cell, presets, &|v| crate::profiles::colour_value(v))? else { return Ok(()) };
        let index = match self.table.iter().position(|a| *a == anim) {
            Some(i) => i,
            None if self.table.len() < PROFILE_TABLE_MAX => {
                self.table.push(anim);
                self.table.len() - 1
            }
            None => return Err(format!("more than {PROFILE_TABLE_MAX} different animations in one profile")),
        };
        self.uses.push([slot, ENTRY_ANIM_USE, index as u8, targets.unwrap_or(0), 0, 0, 0, 0]);
        Ok(())
    }

    pub fn entries(&self) -> Vec<[u8; 8]> {
        let mut out = Vec::new();
        for (i, a) in self.table.iter().enumerate() {
            let flags = if a.stagger { FLAG_STAGGER } else { 0 }
                | if a.colour.is_some() { FLAG_COLOUR } else { 0 }
                | if a.colour2.is_some() { FLAG_COLOUR2 } else { 0 };
            let (h, s) = a.colour.unwrap_or((0, 0));
            let (h2, s2) = a.colour2.unwrap_or((0, 0));
            out.push([SLOT_ANIM_TABLE, ENTRY_ANIM, i as u8, a.effect, a.depth, flags as u8, (a.period >> 8) as u8, a.period as u8]);
            out.push([SLOT_ANIM_TABLE, ENTRY_ANIM_COLOURS, i as u8, h, s, h2, s2, 0]);
        }
        out.extend(&self.uses);
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn colour(v: &Value) -> Result<(u8, u8), String> {
        match v {
            Value::String(s) if s == "YELLOW" => Ok((43, 255)),
            Value::String(s) if s == "RED" => Ok((0, 255)),
            Value::Array(a) => Ok((a[0].as_u64().unwrap() as u8, a[1].as_u64().unwrap() as u8)),
            other => Err(format!("no colour {other}")),
        }
    }

    fn doc() -> Value {
        let mut leds = vec![vec![json!("___t___"); 12]; 4];
        leds.push(vec![json!("___t___"); 10]);
        leds[0][3] = json!("breathe");
        leds[4][9] = json!({"preset": "breathe", "period": 4000});
        leds[1][0] = json!("breathe");
        json!({
            "version": 1,
            "layers": [
                {"name": "_QWERTY", "ledAnims": leds, "dpadAnims": [["construction", "___t___", "___t___", "___t___"], ["___t___", "___t___", "___t___", "rainbow"]]},
                {"name": "_APP", "host": true}
            ],
            "animations": {
                "breathe": {"effect": "breathe"},
                "construction": {"effect": "construction", "colour2": "RED"},
                "rainbow": {"effect": "rainbow", "stagger": true}
            }
        })
    }

    fn layers() -> HashMap<&'static str, usize> {
        HashMap::from([("_QWERTY", 0), ("_APP", 1)])
    }

    #[test]
    fn a_cell_takes_its_preset_its_tuning_and_the_effects_defaults() {
        let presets = doc()["animations"].as_object().unwrap().clone();
        let a = resolve(&json!({"preset": "breathe", "period": 4000, "depth": 30}), &presets, &colour).unwrap().unwrap();
        assert_eq!(a, Anim { effect: 1, period: 4000, depth: 30, colour: None, colour2: None, stagger: false });
        let c = resolve(&json!("construction"), &presets, &colour).unwrap().unwrap();
        assert_eq!((c.colour, c.colour2, c.depth, c.period), (Some((43, 255)), Some((0, 255)), 100, 1500), "yellow by default");
        assert_eq!(resolve(&json!("___t___"), &presets, &colour).unwrap(), None);
        assert!(resolve(&json!({"preset": "breathe", "effect": "blink"}), &presets, &colour).is_err(), "a cell can't change the effect");
        assert!(resolve(&json!("sparkle"), &presets, &colour).is_err());
        assert!(resolve(&json!({"preset": "breathe", "period": 50}), &presets, &colour).is_err());
    }

    #[test]
    fn entries_are_the_table_then_each_animated_led() {
        let (e, errors) = entries(&doc(), None, &layers(), &[false, true], &colour);
        assert!(errors.is_empty(), "{errors:?}");
        let leds: Vec<_> = e.iter().filter(|e| e[1] == KIND_ANIM).collect();
        let fields = e.iter().filter(|e| e[1] == KIND_ANIM_FIELD).count();
        assert_eq!(fields, 4 * 6, "breathe, breathe tuned, construction, rainbow");
        // leds by cell name: ledAnims.0.3 (index 3), 1.0 (12), 4.9 (57), the dpad's 0.0 (0) and 1.3 (7)
        let slot = |index: u8, sub: u8| leds.iter().find(|e| e[2] == index && e[3] == sub).map(|e| e[4]);
        assert_eq!(slot(3, 0), slot(12, 0), "the same preset, one entry");
        assert_ne!(slot(3, 0), slot(57, 0), "tuned, another");
        assert!(slot(0, 1).is_some() && slot(7, 1).is_some() && leds.len() == 5);
        let period = |s: u8| e.iter().find(|e| e[1] == KIND_ANIM_FIELD && e[2] == s && e[3] == FIELD_PERIOD).map(|e| u16::from_be_bytes([e[4], e[5]]));
        assert_eq!(period(slot(57, 0).unwrap()), Some(4000));
        let flags = |s: u8| e.iter().find(|e| e[1] == KIND_ANIM_FIELD && e[2] == s && e[3] == FIELD_FLAGS).map(|e| e[5]);
        assert_eq!(flags(slot(7, 1).unwrap()), Some(1), "rainbow staggers");
        assert_eq!(flags(slot(0, 1).unwrap()), Some(6), "construction has both colours");
    }

    #[test]
    fn the_factorys_animations_send_nothing_and_none_over_them_clears_them() {
        let d = doc();
        assert!(entries(&d, Some(&d), &layers(), &[false, true], &colour).0.is_empty());
        let mut bare = d.clone();
        bare["layers"][0].as_object_mut().unwrap().remove("ledAnims");
        bare["layers"][0].as_object_mut().unwrap().remove("dpadAnims");
        let mut all_none = bare.clone();
        all_none["layers"][0]["dpadAnims"] = json!([["___t___", "___t___", "___t___", "___t___"], ["___t___", "___t___", "___t___", "___t___"]]);
        assert!(entries(&all_none, Some(&bare), &layers(), &[false, true], &colour).0.is_empty(), "___t___ is no animation");
        let (e, _) = entries(&bare, Some(&d), &layers(), &[false, true], &colour);
        assert_eq!(e, vec![[0, KIND_ANIM_FIELD, 0, FIELD_EFFECT, 0, 1]], "a table, no leds: the compiled ones go");
    }

    #[test]
    fn a_layers_own_animation_is_kind_11_with_its_targets() {
        let mut d = doc();
        d["layers"][0]["animation"] = json!({"preset": "construction", "targets": ["leds", "wled"]});
        let (e, errors) = entries(&d, None, &layers(), &[false, true], &colour);
        assert!(errors.is_empty(), "{errors:?}");
        let own: Vec<_> = e.iter().filter(|e| e[1] == KIND_LAYER_ANIM).collect();
        let construction = e.iter().find(|e| e[0] == 0 && e[1] == KIND_ANIM && e[2] == 0 && e[3] == 1).unwrap()[4];
        assert_eq!(own, vec![&[0, KIND_LAYER_ANIM, 0, 0, construction, 1 | 4]], "the dpad's construction's entry, leds and wled");
        d["layers"][0]["animation"] = json!("rainbow");
        let (e, _) = entries(&d, None, &layers(), &[false, true], &colour);
        assert_eq!(e.iter().find(|e| e[1] == KIND_LAYER_ANIM).unwrap()[5], 1 | 2, "leds and fin without targets");
        for bad in [json!({"preset": "rainbow", "targets": []}), json!({"preset": "rainbow", "targets": ["fin", "fin"]}), json!({"preset": "rainbow", "targets": ["x"]})] {
            d["layers"][0]["animation"] = bad;
            assert!(!entries(&d, None, &layers(), &[false, true], &colour).1.is_empty());
        }
        d["layers"][0]["animation"] = json!("___t___");
        d["layers"][1]["animation"] = json!("rainbow");
        let (e, errors) = entries(&d, None, &layers(), &[false, true], &colour);
        assert!(errors.iter().any(|e| e.starts_with("_APP.animation")) && !e.iter().any(|e| e[1] == KIND_LAYER_ANIM));
    }

    #[test]
    fn an_encoders_animation_is_kind_9_sub_2_and_its_turn_kind_12() {
        let mut d = doc();
        d["layers"][0]["encoderAnims"] = json!([["___t___", "rainbow", "___t___", "___t___", "___t___", "___t___"]]);
        d["layers"][0]["encoderTurns"] = json!([["___t___", "___t___", "meter", "___t___", "___t___", "sides"]]);
        let (e, errors) = entries(&d, None, &layers(), &[false, true], &colour);
        assert!(errors.is_empty(), "{errors:?}");
        let rainbow = e.iter().find(|e| e[1] == KIND_ANIM && e[3] == 2).unwrap();
        assert_eq!(&rainbow[..4], &[0, KIND_ANIM, 1, 2], "encoder 1");
        let turns: Vec<_> = e.iter().filter(|e| e[1] == KIND_ENCODER_TURN).collect();
        assert_eq!(turns, vec![&[0, KIND_ENCODER_TURN, 2, 0, 0, 2], &[0, KIND_ENCODER_TURN, 5, 0, 0, 1]]);
        d["layers"][0]["encoderTurns"][0][0] = json!("spin");
        let (_, errors) = entries(&d, None, &layers(), &[false, true], &colour);
        assert!(errors.iter().any(|e| e.starts_with("_QWERTY.encoderTurns.0.0")), "{errors:?}");
    }

    #[test]
    fn an_unknown_preset_is_reported() {
        let mut d = doc();
        d["layers"][0]["ledAnims"][2][2] = json!("sparkle");
        let (_, errors) = entries(&d, None, &layers(), &[false, true], &colour);
        assert!(errors.iter().any(|e| e.starts_with("_QWERTY.ledAnims.2.2: no animation sparkle")), "{errors:?}");
    }
}
