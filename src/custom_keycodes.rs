// Custom keycodes, made in the menu-bar app's Keycodes tab and kept in layers.json's `keycodes` section (the
// firmware's custom-keycodes.md): `{"NAME": {"kind": ..., ...}}`. Single keycodes (a combination, mod-tap, layer-tap,
// layer key, one-shot or alias) are QMK keycode expressions, so the host expands them like the keymap's #defines and
// the firmware needs nothing new. Behaviours (text, macro, tap / hold) need the keyboard's own code (phase 2);
// `action` and `qmk` entries only carry a led and a description. Pure functions, tested here.

use std::collections::{BTreeMap, HashMap};

use serde_json::Value;

/// The kinds, as layers.json writes them.
pub const KINDS: [&str; 11] = ["combo", "modTap", "layerTap", "layer", "oneShot", "alias", "text", "macro", "tapHold", "action", "qmk"];

/// The layer keys a `layer` entry can be.
pub const LAYER_OPS: [&str; 6] = ["MO", "TG", "TO", "TT", "DF", "OSL"];

// a modifier's name in layers.json, its wrapper function and its MOD_ name
const MODS: [(&str, &str, &str); 8] = [
    ("cmd", "LGUI", "MOD_LGUI"),
    ("shift", "LSFT", "MOD_LSFT"),
    ("ctrl", "LCTL", "MOD_LCTL"),
    ("option", "LALT", "MOD_LALT"),
    ("rcmd", "RGUI", "MOD_RGUI"),
    ("rshift", "RSFT", "MOD_RSFT"),
    ("rctrl", "RCTL", "MOD_RCTL"),
    ("roption", "RALT", "MOD_RALT"),
];

fn text<'a>(entry: &'a Value, field: &str) -> Result<&'a str, String> {
    entry.get(field).and_then(|v| v.as_str()).filter(|s| !s.trim().is_empty()).ok_or_else(|| format!("no {field}"))
}

fn mods(entry: &Value) -> Result<Vec<&'static (&'static str, &'static str, &'static str)>, String> {
    let list = entry.get("mods").and_then(|m| m.as_array()).ok_or("no mods")?;
    list.iter()
        .map(|m| {
            let name = m.as_str().unwrap_or("");
            MODS.iter().find(|(n, _, _)| *n == name).ok_or_else(|| format!("unknown modifier {m}"))
        })
        .collect()
}

// MOD_A | MOD_B, for MT() and OSM(); QMK takes one hand's mods at a time there (the right-hand bit applies to all)
fn mod_mask(entry: &Value) -> Result<String, String> {
    let list = mods(entry)?;
    if list.is_empty() {
        return Err("no mods".to_string());
    }
    if list.iter().any(|m| m.0.starts_with('r')) && list.iter().any(|m| !m.0.starts_with('r')) {
        return Err("left and right modifiers can't be mixed here".to_string());
    }
    Ok(list.iter().map(|m| m.2).collect::<Vec<_>>().join(" | "))
}

/// A custom keycode's QMK expression, for a single keycode (`LSFT(LALT(KC_C))`, `MT(MOD_LCTL, KC_E)`, `TO(_QWERTY)`),
/// with layers by name as layers.json writes them; `None` for a behaviour, an action or a qmk entry, which aren't one.
pub fn expression(entry: &Value) -> Result<Option<String>, String> {
    let kind = entry.get("kind").and_then(|k| k.as_str()).ok_or("no kind")?;
    let out = match kind {
        "combo" => {
            let key = text(entry, "key")?;
            mods(entry)?.iter().rev().fold(key.to_string(), |inner, m| format!("{}({inner})", m.1))
        }
        "modTap" => format!("MT({}, {})", mod_mask(entry)?, text(entry, "tap")?),
        "layerTap" => format!("LT({}, {})", text(entry, "layer")?, text(entry, "tap")?),
        "layer" => {
            let op = text(entry, "op")?;
            if !LAYER_OPS.contains(&op) {
                return Err(format!("unknown layer key {op}"));
            }
            format!("{op}({})", text(entry, "layer")?)
        }
        "oneShot" => match entry.get("layer") {
            Some(_) => format!("OSL({})", text(entry, "layer")?),
            None => format!("OSM({})", mod_mask(entry)?),
        },
        "alias" => text(entry, "keycode")?.to_string(),
        "text" | "macro" | "tapHold" | "action" | "qmk" => return Ok(None),
        other => return Err(format!("unknown kind {other}")),
    };
    Ok(Some(out))
}

/// A layers.json's single custom keycodes as #defines (name to expression), and the entries that are wrong, with why.
pub fn defines(doc: &Value) -> (BTreeMap<String, String>, Vec<String>) {
    let (mut out, mut errors) = (BTreeMap::new(), Vec::new());
    for (name, entry) in doc.get("keycodes").and_then(|k| k.as_object()).into_iter().flatten() {
        match expression(entry) {
            Ok(Some(e)) => {
                out.insert(name.clone(), e);
            }
            Ok(None) => {}
            Err(why) => errors.push(format!("keycodes.{name}: {why}")),
        }
    }
    (out, errors)
}

/// The keymap's #defines (layer-names.json's) with a layers.json's single custom keycodes over them, as the cells of
/// that file are read.
pub fn with_defines(keymap: &BTreeMap<String, String>, doc: &Value) -> BTreeMap<String, String> {
    let mut out = keymap.clone();
    out.extend(defines(doc).0);
    out
}

/// The single custom keycodes as numbers, for the profile pusher: what a profile slot naming one sends. One that
/// doesn't resolve for this keyboard is left out (the cells using it say why).
pub fn numbers(
    doc: &Value,
    keymap: &BTreeMap<String, String>,
    layers: &HashMap<&str, usize>,
    custom: &crate::profiles::CustomKeycodes,
) -> HashMap<String, u16> {
    let all = with_defines(keymap, doc);
    defines(doc)
        .0
        .keys()
        .filter_map(|name| Some((name.clone(), crate::layers::resolve_keycode(name, &all, layers, custom).ok()?)))
        .collect()
}

// what the profile pusher resolves custom keycodes by: a version that counts changes, and the numbers
static PUBLISHED: std::sync::Mutex<(u64, Option<HashMap<String, u16>>)> = std::sync::Mutex::new((0, None));

/// Hands the pusher a layers.json's single custom keycodes as this keyboard numbers them (the sync worker, each time
/// it builds from one). Only a change counts, so the profiles reload only then.
pub fn publish(doc: &Value, names: &crate::layer_file::Names, kb: &crate::layers::KeyboardLayers, custom: &crate::profiles::CustomKeycodes) {
    let layers: HashMap<&str, usize> = kb.names.iter().enumerate().map(|(i, n)| (n.as_str(), i)).collect();
    let n = numbers(doc, &names.defines, &layers, custom);
    let mut p = PUBLISHED.lock().unwrap_or_else(|e| e.into_inner());
    if p.1.as_ref() != Some(&n) {
        tracing::info!("keycodes: {} custom keycodes for profiles", n.len());
        p.0 += 1;
        p.1 = Some(n);
    }
}

/// The published numbers and their version (0 before any).
pub fn published() -> (u64, HashMap<String, u16>) {
    let p = PUBLISHED.lock().unwrap_or_else(|e| e.into_inner());
    (p.0, p.1.clone().unwrap_or_default())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn expressions() {
        let e = |v: Value| expression(&v);
        assert_eq!(e(json!({"kind": "combo", "mods": ["shift", "option"], "key": "KC_C"})), Ok(Some("LSFT(LALT(KC_C))".into())));
        assert_eq!(e(json!({"kind": "combo", "mods": [], "key": "KC_C"})), Ok(Some("KC_C".into())));
        assert_eq!(e(json!({"kind": "modTap", "mods": ["ctrl"], "tap": "KC_E"})), Ok(Some("MT(MOD_LCTL, KC_E)".into())));
        assert_eq!(e(json!({"kind": "modTap", "mods": ["rshift", "rcmd"], "tap": "KC_J"})), Ok(Some("MT(MOD_RSFT | MOD_RGUI, KC_J)".into())));
        assert!(e(json!({"kind": "modTap", "mods": ["shift", "rcmd"], "tap": "KC_J"})).is_err(), "one hand only");
        assert_eq!(e(json!({"kind": "layerTap", "layer": "_NAV", "tap": "KC_SPC"})), Ok(Some("LT(_NAV, KC_SPC)".into())));
        assert_eq!(e(json!({"kind": "layer", "op": "TO", "layer": "_QWERTY"})), Ok(Some("TO(_QWERTY)".into())));
        assert!(e(json!({"kind": "layer", "op": "XX", "layer": "_QWERTY"})).is_err());
        assert_eq!(e(json!({"kind": "oneShot", "mods": ["cmd"]})), Ok(Some("OSM(MOD_LGUI)".into())));
        assert_eq!(e(json!({"kind": "oneShot", "layer": "_RECT"})), Ok(Some("OSL(_RECT)".into())));
        assert_eq!(e(json!({"kind": "alias", "keycode": "KC_NO"})), Ok(Some("KC_NO".into())));
        for kind in ["text", "macro", "tapHold", "action", "qmk"] {
            assert_eq!(e(json!({"kind": kind})), Ok(None));
        }
        assert!(e(json!({"kind": "combo", "mods": ["hyper"], "key": "KC_C"})).is_err());
        assert!(e(json!({"kind": "nope"})).is_err());
    }

    // the firmware repo's factory keycodes mean what keymap.h's #defines mean (layer-names.json's), number for number,
    // so moving them into layers.json changed no key (skipped on a Mac without the repo)
    #[test]
    fn repo_keycodes_match_the_keymap() {
        let dir = std::env::var_os("HOME").map(std::path::PathBuf::from).unwrap_or_default()
            .join("git/qmk_firmware/keyboards/handwired/arcboard_mk22/keymaps/christrotter");
        let (Ok(doc), Ok(names)) = (std::fs::read(dir.join("layers.json")), std::fs::read(dir.join("layer-names.json"))) else { return };
        let doc: Value = serde_json::from_slice(&doc).unwrap();
        let names = crate::layer_file::Names::parse(&serde_json::from_slice(&names).unwrap());
        let layer_names: Vec<String> = doc["layers"].as_array().unwrap().iter().map(|l| l["name"].as_str().unwrap().to_string()).collect();
        let layers: HashMap<&str, usize> = layer_names.iter().enumerate().map(|(i, n)| (n.as_str(), i)).collect();
        let (mine, errors) = defines(&doc);
        assert!(errors.is_empty(), "{errors:?}");
        let custom = Default::default();
        let mut checked = 0;
        for (name, expr) in &mine {
            let Some(old) = names.defines.get(name) else { continue };
            let was = crate::layers::resolve_keycode(old, &names.defines, &layers, &custom);
            if was.is_err() {
                continue; // DRG_TOG: the keyboard's own, which the host can't number either way
            }
            assert_eq!(crate::layers::resolve_keycode(expr, &names.defines, &layers, &custom), was, "{name}: {expr} vs {old}");
            checked += 1;
        }
        assert!(checked > 50, "only {checked} checked");
    }

    #[test]
    fn as_numbers() {
        let doc = json!({"keycodes": {
            "COPY_PATH": {"kind": "combo", "mods": ["shift", "option"], "key": "KC_C"},
            "HOME_E": {"kind": "modTap", "mods": ["ctrl"], "tap": "KC_E"},
            "BACK": {"kind": "layer", "op": "TO", "layer": "_QWERTY"},
            "TWICE": {"kind": "alias", "keycode": "COPY_PATH"},
            "YAY": {"kind": "text", "text": "\\o/"},
            "BAD": {"kind": "combo", "mods": ["shift"]},
        }});
        let (_, errors) = defines(&doc);
        assert_eq!(errors, vec!["keycodes.BAD: no key".to_string()]);
        let layers = HashMap::from([("_QWERTY", 0), ("_NAV", 1)]);
        let n = numbers(&doc, &BTreeMap::new(), &layers, &Default::default());
        assert_eq!(n["COPY_PATH"], 0x0200 | 0x0400 | 0x06); // LSFT, LALT, KC_C
        assert_eq!(n["TWICE"], n["COPY_PATH"], "one custom keycode naming another");
        assert_eq!(n["HOME_E"], 0x2000 | (0x01 << 8) | 0x08); // QK_MOD_TAP, MOD_LCTL, KC_E
        assert_eq!(n["BACK"], 0x5200); // QK_TO, layer 0
        assert!(!n.contains_key("YAY") && !n.contains_key("BAD"));
    }
}
