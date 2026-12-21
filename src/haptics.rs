//! A layer's haptics and its keys' and encoder turns' own (the firmware's trackball-and-haptics.md, T2; firmware 5.38.0,
//! `_IDENT` layers 13). In `layers.json`, each optional:
//! - the layer field `haptic`, `{"keys": E, "ring": E, "upper": E, "lower": E, "when": W}`, one cell `layer.haptic`;
//! - the part `haptics`, shaped as `keys` (keys, thumbs, paddles, the dpad's presses), cells `___t___`, `OFF`, an effect
//!   or `{"effect"?: E, "when"?: W}`;
//! - the part `encoderHaptics`, shaped as `encoders` (`[ccw, cw]` × 6), cells `___t___`, `OFF` or an effect.
//!
//! E is an effect's name in drv2605l.h without `DRV2605L_EFFECT_` (haptic_effects.rs) or `OFF`; W is `press`, `both`
//! or `release`. Checked as gen-layers.py's `check_haptic` and `check_haptic_cell` do, and sent as `layers.bin` entry
//! kinds 14 (a layer's field), 15 (a key's effect and when) and 16 (an encoder turn's effect), the value an effect's
//! number (0 off), a when's (0 press, 1 both, 2 release), or 0xFFFF none. A layer without them counts as all none on
//! both sides (layers.rs fills them in), so taking one away is a live edit too.

use serde_json::Value;

use crate::haptic_effects::EFFECTS;

pub const KIND_LAYER_HAPTIC: u8 = 14;
pub const KIND_KEY_HAPTIC: u8 = 15;
pub const KIND_ENCODER_HAPTIC: u8 = 16;
/// The layer field's name, its cell `layer.haptic`.
pub const FIELD: &str = "haptic";
/// The per-key parts: `haptics` shaped as `keys`, `encoderHaptics` as `encoders`.
pub const KEYS_PART: &str = "haptics";
pub const ENCODERS_PART: &str = "encoderHaptics";
pub const PARTS: [&str; 2] = [KEYS_PART, ENCODERS_PART];
/// The layer field's parts, each at its entry index (the firmware's `enum haptic_device`, then when).
pub const LAYER_FIELDS: [&str; 5] = ["ring", "upper", "lower", "keys", "when"];
pub const WHENS: [&str; 3] = ["press", "both", "release"];
pub const OFF: &str = "OFF";
const TRANSPARENT: &str = "___t___";
pub const NONE: u16 = 0xFFFF;

/// Whether a cell is a haptic one: the layer's `layer.haptic`, or a `haptics` or `encoderHaptics` cell.
pub fn is_cell(cell: &str) -> bool {
    let bits: Vec<&str> = cell.split('.').collect();
    match bits[..] {
        [_, field] => field == FIELD,
        [_, part, _, _] => PARTS.contains(&part),
        _ => false,
    }
}

/// Whether a value says nothing: a transparent cell, or a layer's `{}`.
pub fn is_none(value: &Value) -> bool {
    value.as_str() == Some(TRANSPARENT) || value.as_object().is_some_and(|o| o.is_empty())
}

/// What a cell says when a layer leaves it out: a layer field's `{}`, a part's `___t___`.
pub fn none_value(field: bool) -> Value {
    if field {
        Value::Object(Default::default())
    } else {
        Value::String(TRANSPARENT.to_string())
    }
}

/// An effect's number by its name, `OFF` as 0; `CLEAR_SEQUENCE` has one spelling, `OFF`.
pub fn effect_number(name: &str) -> Option<u16> {
    if name == OFF {
        return Some(0);
    }
    EFFECTS.iter().position(|e| *e == name && *e != "CLEAR_SEQUENCE").map(|i| i as u16)
}

fn effect(v: &Value) -> Result<u16, String> {
    v.as_str().and_then(effect_number).ok_or_else(|| format!("{v} isn't OFF or an effect (drv2605l.h's names)"))
}

fn when(v: &Value) -> Result<u16, String> {
    v.as_str().and_then(|w| WHENS.iter().position(|x| *x == w)).map(|i| i as u16).ok_or_else(|| format!("{v} isn't press, both or release"))
}

/// A layer's `haptic` (`{}` for none) as its five values, in the firmware's order.
pub fn layer_values(haptic: &Value) -> Result<[u16; 5], String> {
    let obj = haptic.as_object().ok_or("an object of ring, upper, lower, keys and when")?;
    if let Some(bad) = obj.keys().find(|k| !LAYER_FIELDS.contains(&k.as_str())) {
        return Err(format!("no field {bad} (ring, upper, lower, keys, when)"));
    }
    let mut out = [NONE; 5];
    for (i, name) in LAYER_FIELDS.iter().enumerate() {
        if let Some(v) = obj.get(*name) {
            out[i] = if *name == "when" { when(v) } else { effect(v) }.map_err(|why| format!("{name}: {why}"))?;
        }
    }
    Ok(out)
}

/// A `haptics` cell as its effect and when, each NONE where it has none.
pub fn key_values(cell: &Value) -> Result<(u16, u16), String> {
    match cell {
        Value::String(s) if s == TRANSPARENT => Ok((NONE, NONE)),
        Value::String(_) => Ok((effect(cell)?, NONE)),
        Value::Object(o) if !o.is_empty() => {
            if let Some(bad) = o.keys().find(|k| k.as_str() != "effect" && k.as_str() != "when") {
                return Err(format!("no field {bad} (effect, when)"));
            }
            let e = o.get("effect").map(effect).transpose()?.unwrap_or(NONE);
            let w = o.get("when").map(when).transpose()?.unwrap_or(NONE);
            Ok((e, w))
        }
        _ => Err(format!("{cell} isn't ___t___, OFF, an effect or {{\"effect\", \"when\"}}")),
    }
}

/// An `encoderHaptics` cell's effect, NONE for `___t___`.
pub fn encoder_value(cell: &Value) -> Result<u16, String> {
    if cell.as_str() == Some(TRANSPARENT) {
        return Ok(NONE);
    }
    effect(cell)
}

fn entry(layer: u8, kind: u8, index: u8, sub: u8, v: u16) -> [u8; 6] {
    [layer, kind, index, sub, (v >> 8) as u8, v as u8]
}

/// A haptic cell's entries on a layer: a layer's five (kind 14), a key's effect and when (kind 15, index its place in
/// LAYOUT, `key_rows` the `keys` part's rows), or an encoder turn's effect (kind 16).
pub fn entries(layer: u8, cell: &str, value: &Value, key_rows: &[usize]) -> Result<Vec<[u8; 6]>, String> {
    let bits: Vec<&str> = cell.split('.').collect();
    match bits[..] {
        [_, FIELD] => {
            let v = layer_values(value)?;
            Ok(v.iter().enumerate().map(|(i, v)| entry(layer, KIND_LAYER_HAPTIC, i as u8, 0, *v)).collect())
        }
        [_, part, row, col] => {
            let (Ok(row), Ok(col)) = (row.parse::<usize>(), col.parse::<usize>()) else {
                return Err("row and column are numbers".to_string());
            };
            if part == KEYS_PART {
                if row >= key_rows.len() || col >= key_rows[row] {
                    return Err(format!("{part} has no row {row} column {col}"));
                }
                let index = (key_rows[..row].iter().sum::<usize>() + col) as u8;
                let (e, w) = key_values(value)?;
                Ok(vec![entry(layer, KIND_KEY_HAPTIC, index, 0, e), entry(layer, KIND_KEY_HAPTIC, index, 1, w)])
            } else if part == ENCODERS_PART {
                if row >= crate::layers::ENCODERS || col >= 2 {
                    return Err(format!("{part} has no row {row} column {col}"));
                }
                Ok(vec![entry(layer, KIND_ENCODER_HAPTIC, row as u8, col as u8, encoder_value(value)?)])
            } else {
                Err(format!("unknown part {part}"))
            }
        }
        _ => Err("not a haptic cell".to_string()),
    }
}

/// An app profile's haptics (the firmware's trackball-and-haptics.md, T3; firmware 5.39.0, `_IDENT` profiles 8): entry
/// type 7, on a key slot its effect and when, on an encoder direction slot that turn's effect, on `PROFILE_SLOT` a field
/// of the profile's own (`LAYER_FIELDS`' order) and its value; `0xFF` for one left to the layers below.
pub const PROFILE_ENTRY: u8 = 7;
pub const PROFILE_SLOT: u8 = 0xFD;

fn byte(v: u16) -> u8 {
    if v == NONE { 0xFF } else { v as u8 }
}

/// A key slot's `haptic` cell as its entry; none for `___t___`.
pub fn profile_key_entry(slot: u8, cell: &Value) -> Result<Option<[u8; 8]>, String> {
    let (e, w) = key_values(cell)?;
    Ok((e != NONE || w != NONE).then_some([slot, PROFILE_ENTRY, byte(e), byte(w), 0, 0, 0, 0]))
}

/// An encoder direction slot's effect (`ccwHaptic`, `cwHaptic`) as its entry; none for `___t___`.
pub fn profile_encoder_entry(slot: u8, cell: &Value) -> Result<Option<[u8; 8]>, String> {
    let e = encoder_value(cell)?;
    Ok((e != NONE).then_some([slot, PROFILE_ENTRY, byte(e), 0xFF, 0, 0, 0, 0]))
}

/// The profile's own `haptic`, shaped as a layer's, as its entries: only the fields it sets.
pub fn profile_entries(haptic: &Value) -> Result<Vec<[u8; 8]>, String> {
    let values = layer_values(haptic)?;
    Ok(values
        .iter()
        .enumerate()
        .filter(|(_, v)| **v != NONE)
        .map(|(i, v)| [PROFILE_SLOT, PROFILE_ENTRY, i as u8, byte(*v), 0, 0, 0, 0])
        .collect())
}

/// The app's preview (firmware 5.38.0, `_IDENT` byte 18): `_HAPTIC` `[BA CE][17][01][effect][half]`, half 0 left,
/// 1 right, 2 both; providers/haptic.rs sends it.
pub const HAPTIC_TYPE: u8 = 0x17;
pub const SUB_PLAY: u8 = 0x01;

pub fn play_packet(effect: u8, half: u8) -> Vec<u8> {
    let mut data = vec![0u8; 32];
    data[..6].copy_from_slice(&[0xBA, 0xCE, HAPTIC_TYPE, SUB_PLAY, effect, half]);
    data
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const KEY_ROWS: [usize; 7] = [12, 12, 12, 12, 10, 6, 10];

    #[test]
    fn effects_by_name() {
        assert_eq!(effect_number("OFF"), Some(0));
        assert_eq!(effect_number("STRONG_CLICK_100"), Some(1));
        assert_eq!(effect_number("SHARP_CLICK_100"), Some(4));
        assert_eq!(effect_number("CLEAR_SEQUENCE"), None, "OFF is its one spelling");
        assert_eq!(effect_number("sharp_click_100"), None);
    }

    #[test]
    fn a_layer_is_five_entries_in_the_firmware_order() {
        let e = entries(4, "_NAV.haptic", &json!({"keys": "SOFT_BUMP_60", "when": "both", "ring": "OFF"}), &KEY_ROWS).unwrap();
        assert_eq!(
            e,
            vec![[4, 14, 0, 0, 0, 0], [4, 14, 1, 0, 0xFF, 0xFF], [4, 14, 2, 0, 0xFF, 0xFF], [4, 14, 3, 0, 0, 8], [4, 14, 4, 0, 0, 1]]
        );
        // none is every field none
        assert!(entries(4, "_NAV.haptic", &json!({}), &KEY_ROWS).unwrap().iter().all(|e| e[4..] == [0xFF, 0xFF]));
    }

    #[test]
    fn a_key_is_its_effect_and_when_at_its_layout_place() {
        // row 6 column 0: past 12 * 4 + 10 + 6 = 64 keys
        let e = entries(2, "_X.haptics.6.0", &json!({"effect": "STRONG_CLICK_100", "when": "release"}), &KEY_ROWS).unwrap();
        assert_eq!(e, vec![[2, 15, 64, 0, 0, 1], [2, 15, 64, 1, 0, 2]]);
        assert_eq!(entries(0, "_X.haptics.1.2", &json!("OFF"), &KEY_ROWS).unwrap(), vec![[0, 15, 14, 0, 0, 0], [0, 15, 14, 1, 0xFF, 0xFF]]);
        assert_eq!(
            entries(0, "_X.haptics.0.0", &json!("___t___"), &KEY_ROWS).unwrap(),
            vec![[0, 15, 0, 0, 0xFF, 0xFF], [0, 15, 0, 1, 0xFF, 0xFF]]
        );
        assert_eq!(
            entries(0, "_X.haptics.5.1", &json!({"when": "press"}), &KEY_ROWS).unwrap(),
            vec![[0, 15, 59, 0, 0xFF, 0xFF], [0, 15, 59, 1, 0, 0]]
        );
    }

    #[test]
    fn an_encoder_turn_is_kind_16() {
        assert_eq!(entries(1, "_X.encoderHaptics.2.0", &json!("SHARP_CLICK_30"), &KEY_ROWS).unwrap(), vec![[1, 16, 2, 0, 0, 6]]);
        assert_eq!(entries(1, "_X.encoderHaptics.5.1", &json!("___t___"), &KEY_ROWS).unwrap(), vec![[1, 16, 5, 1, 0xFF, 0xFF]]);
    }

    #[test]
    fn bad_values_say_why() {
        for (cell, v, why) in [
            ("_X.haptic", json!({"keys": "NOPE"}), "keys:"),
            ("_X.haptic", json!({"when": "later"}), "when:"),
            ("_X.haptic", json!({"middle": "OFF"}), "no field middle"),
            ("_X.haptic", json!("OFF"), "an object"),
            ("_X.haptics.0.0", json!({}), "isn't ___t___"),
            ("_X.haptics.0.0", json!({"effect": "X"}), "isn't OFF"),
            ("_X.haptics.0.0", json!({"speed": 1}), "no field speed"),
            ("_X.haptics.0.12", json!("OFF"), "no row 0 column 12"),
            ("_X.encoderHaptics.0.0", json!({"effect": "OFF"}), "isn't OFF"),
            ("_X.encoderHaptics.6.0", json!("OFF"), "no row 6"),
        ] {
            let err = entries(0, cell, &v, &KEY_ROWS).unwrap_err();
            assert!(err.contains(why), "{cell} {v}: {err}");
        }
    }

    #[test]
    fn cells() {
        assert!(is_cell("_NAV.haptic"));
        assert!(is_cell("_NAV.haptics.0.3"));
        assert!(is_cell("_NAV.encoderHaptics.2.1"));
        assert!(!is_cell("_NAV.haptic.keys"));
        assert!(!is_cell("_NAV.keys.0.3"));
    }

    #[test]
    fn the_preview_packet() {
        let p = play_packet(4, 1);
        assert_eq!(p.len(), 32);
        assert_eq!(p[..6], [0xBA, 0xCE, 0x17, 1, 4, 1]);
        assert!(p[6..].iter().all(|b| *b == 0));
    }
}
