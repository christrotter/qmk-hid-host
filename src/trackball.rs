//! A layer's trackball settings (the firmware's trackball-and-haptics.md, T1; firmware 5.36.0, `_IDENT` layers 12):
//! `layers.json`'s layer `trackball`, `{"right": {ball}, "left": {ball}, "automouse": {"on", "timeout"}}`, a ball
//! `{"mode": "pointer" | "scroll" | "off", "cpi", "divisor", "invertX", "invertY", "swapXY"}`, every part and field
//! optional. Checked as gen-layers.py's `check_trackball` does, and sent as `layers.bin` entry kind 13: all 14 fields
//! of a layer, `0xFFFF` for one it leaves out, so a field taken out doesn't leave the compiled one showing. The field
//! numbers are the firmware's `pointing_layers.h`.

use serde_json::Value;

pub const KIND_TRACKBALL: u8 = 13;
/// The layer field's name, its cell `layer.trackball`.
pub const FIELD: &str = "trackball";
pub const UNSET: u16 = 0xFFFF;
/// Each part (entry kind 13's index: 0 right, 1 left, 2 the automouse) and its fields (the sub), in the firmware's order.
pub const PARTS: [(&str, &[&str]); 3] = [("right", &BALL_FIELDS), ("left", &BALL_FIELDS), ("automouse", &["on", "timeout"])];
pub const BALL_FIELDS: [&str; 6] = ["mode", "cpi", "divisor", "invertX", "invertY", "swapXY"];
pub const MODES: [&str; 3] = ["pointer", "scroll", "off"];
/// Fields per ball (`TB_BALL_FIELDS`): the automouse's sit after both balls'.
const BALL_STRIDE: usize = BALL_FIELDS.len();

/// Whether a cell is a layer's trackball (`_NAV.trackball`).
pub fn is_cell(cell: &str) -> bool {
    let mut bits = cell.split('.');
    bits.next().is_some() && bits.next() == Some(FIELD) && bits.next().is_none()
}

/// A field's value as the keyboard takes it, or why it can't be.
fn value(field: &str, v: &Value) -> Result<u16, String> {
    let int = |lo: u64, hi: u64| v.as_u64().filter(|n| (lo..=hi).contains(n));
    match field {
        "mode" => v.as_str().and_then(|m| MODES.iter().position(|x| *x == m)).map(|i| i as u16).ok_or("pointer, scroll or off"),
        "cpi" => int(100, 12_000).filter(|n| n % 100 == 0).map(|n| (n / 100) as u16).ok_or("100 to 12,000 in steps of 100"),
        "divisor" => int(1, 64).map(|n| n as u16).ok_or("1 to 64"),
        "timeout" => int(100, 10_000).map(|n| n as u16).ok_or("100 to 10,000 ms"),
        _ => v.as_bool().map(u16::from).ok_or("true or false"),
    }
    .map_err(|why| format!("{field}: {v} isn't {why}"))
}

/// A layer's trackball (`{}` for none) as its 14 fields, in the firmware's order.
pub fn fields(trackball: &Value) -> Result<Vec<u16>, String> {
    let obj = trackball.as_object().ok_or("an object of right, left and automouse")?;
    if let Some(bad) = obj.keys().find(|k| !PARTS.iter().any(|(p, _)| p == k)) {
        return Err(format!("no part {bad} (right, left, automouse)"));
    }
    let mut out = Vec::with_capacity(2 * BALL_STRIDE + 2);
    for (part, names) in PARTS {
        let given = match obj.get(part) {
            None => None,
            Some(Value::Object(o)) => Some(o),
            Some(_) => return Err(format!("{part}: an object")),
        };
        if let Some(bad) = given.and_then(|o| o.keys().find(|k| !names.contains(&k.as_str()))) {
            return Err(format!("{part} has no field {bad}"));
        }
        for name in names {
            out.push(match given.and_then(|o| o.get(*name)) {
                None => UNSET,
                Some(v) => value(name, v).map_err(|why| format!("{part}.{why}"))?,
            });
        }
    }
    Ok(out)
}

/// An app profile's trackball entry (firmware 5.37.0, `_IDENT` profiles 7, T3): type 6 on slot `0xFC`.
pub const PROFILE_ENTRY: u8 = 6;
pub const PROFILE_SLOT: u8 = 0xFC;

/// An app profile's trackball, shaped as a layer's, as its profile entries `[0xFC, 6, part, field, value (big-endian),
/// 0, 0]`: only the fields it sets, since the keyboard clears the profile's to unset on each push.
pub fn profile_entries(trackball: &Value) -> Result<Vec<[u8; 8]>, String> {
    let values = fields(trackball)?;
    Ok(values
        .iter()
        .enumerate()
        .filter(|(_, v)| **v != UNSET)
        .map(|(i, v)| {
            let (index, sub) = place(i);
            [PROFILE_SLOT, PROFILE_ENTRY, index, sub, (v >> 8) as u8, *v as u8, 0, 0]
        })
        .collect())
}

/// A field's number as its part (0 right, 1 left, 2 the automouse) and its field within it.
fn place(i: usize) -> (u8, u8) {
    let (index, sub) = if i < 2 * BALL_STRIDE { (i / BALL_STRIDE, i % BALL_STRIDE) } else { (2, i - 2 * BALL_STRIDE) };
    (index as u8, sub as u8)
}

/// A layer's trackball as its entries, `[layer, 13, part, field, value (big-endian)]`.
pub fn entries(layer: u8, trackball: &Value) -> Result<Vec<[u8; 6]>, String> {
    let values = fields(trackball)?;
    Ok(values
        .iter()
        .enumerate()
        .map(|(i, v)| {
            let (index, sub) = place(i);
            [layer, KIND_TRACKBALL, index, sub, (v >> 8) as u8, *v as u8]
        })
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn none_is_every_field_unset() {
        let e = entries(3, &json!({})).unwrap();
        assert_eq!(e.len(), 14);
        assert!(e.iter().all(|e| e[0] == 3 && e[1] == KIND_TRACKBALL && e[4] == 0xFF && e[5] == 0xFF));
        // the parts and fields in the firmware's order: the right ball's six, the left's six, the automouse's two
        let places: Vec<(u8, u8)> = e.iter().map(|e| (e[2], e[3])).collect();
        let want: Vec<(u8, u8)> = (0..6).map(|s| (0, s)).chain((0..6).map(|s| (1, s))).chain([(2, 0), (2, 1)]).collect();
        assert_eq!(places, want);
    }

    #[test]
    fn fields_take_their_values() {
        let t = json!({
            "right": {"mode": "scroll", "divisor": 4, "invertY": true},
            "left": {"mode": "pointer", "cpi": 400, "swapXY": false},
            "automouse": {"on": false, "timeout": 1200}
        });
        let f = fields(&t).unwrap();
        assert_eq!(f, vec![1, UNSET, 4, UNSET, 1, UNSET, 0, 4, UNSET, UNSET, UNSET, 0, 0, 1200]);
        let e = entries(0, &t).unwrap();
        assert_eq!(e[13], [0, 13, 2, 1, 0x04, 0xB0]); // 1200 ms, big-endian
        assert_eq!(e[7], [0, 13, 1, 1, 0, 4]); // the left ball's cpi, 4 steps of 100
    }

    #[test]
    fn a_profile_sends_only_what_it_sets() {
        let t = json!({"left": {"mode": "pointer", "cpi": 400}, "automouse": {"timeout": 1200}});
        assert_eq!(
            profile_entries(&t).unwrap(),
            vec![[0xFC, 6, 1, 0, 0, 0, 0, 0], [0xFC, 6, 1, 1, 0, 4, 0, 0], [0xFC, 6, 2, 1, 0x04, 0xB0, 0, 0]]
        );
        assert!(profile_entries(&json!({})).unwrap().is_empty());
        assert!(profile_entries(&json!({"left": {"cpi": 450}})).is_err());
    }

    #[test]
    fn bad_values_say_why() {
        for (t, why) in [
            (json!({"right": {"mode": "fast"}}), "right.mode"),
            (json!({"left": {"cpi": 450}}), "left.cpi"),
            (json!({"left": {"cpi": 12_100}}), "left.cpi"),
            (json!({"right": {"divisor": 0}}), "right.divisor"),
            (json!({"automouse": {"timeout": 50}}), "automouse.timeout"),
            (json!({"right": {"invertX": 1}}), "right.invertX"),
            (json!({"middle": {}}), "no part middle"),
            (json!({"right": {"speed": 3}}), "no field speed"),
            (json!("pointer"), "an object"),
        ] {
            let err = fields(&t).unwrap_err();
            assert!(err.contains(why), "{t}: {err}");
        }
    }

    #[test]
    fn cells() {
        assert!(is_cell("_NAV.trackball"));
        assert!(!is_cell("_NAV.trackball.right"));
        assert!(!is_cell("_NAV.colour"));
    }
}
