// Custom keycodes, made in the menu-bar app's Keycodes tab and kept in layers.json's `keycodes` section (the
// firmware's custom-keycodes.md): `{"NAME": {"kind": ..., ...}}`. Single keycodes (a combination, mod-tap, layer-tap,
// layer key, one-shot or alias) are QMK keycode expressions, so the host expands them like the keymap's #defines and
// the firmware needs nothing new. Behaviours (text, macro, tap / hold) are run by the keyboard (firmware 5.27.0,
// phase 2): the host numbers them from `CUSTOM_BASE` in name order and sends them in layers.bin's keycode section
// (format 4, phase 3). `action` and `qmk` entries only carry a led and a description. Pure functions, tested here.

use std::collections::{BTreeMap, HashMap};

use serde_json::Value;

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
/// that file are read; with `base` (a keyboard that runs behaviours: `behaviour_base`), its behaviours too, each as
/// its number.
pub fn with_defines(keymap: &BTreeMap<String, String>, doc: &Value, base: Option<u16>) -> BTreeMap<String, String> {
    let mut out = keymap.clone();
    out.extend(defines(doc).0);
    if let Some(base) = base {
        for (i, (name, _)) in behaviours(doc).0.iter().enumerate() {
            out.insert(name.clone(), format!("0x{:04X}", base + i as u16));
        }
    }
    out
}

// the keycode section's limits and layout (the firmware's layers-overlay.md, format 4; config.h's CUSTOM_KEYCODES_*,
// keycode_section.h)
pub const MAX_BEHAVIOURS: usize = 64;
pub const MAX_OVERRIDES: usize = 16;
pub const MAX_POOL: usize = 4096;
const MAX_WAIT_MS: u64 = 10_000;
const MAX_TERM_MS: u64 = 5_000;
const SECTION_FORMAT: u8 = 1;
const ENTRY_TAP_HOLD: u8 = 1;
const ENTRY_MACRO: u8 = 2;
const STEP_TEXT: u8 = 1;
const STEP_WAIT: u8 = 5;
const STEP_KEYS: [(&str, u8); 3] = [("tap", 2), ("down", 3), ("up", 4)];
const TAP_HOLD_ACTIONS: [&str; 4] = ["tap", "hold", "doubleTap", "tapThenHold"];
const BEHAVIOUR_KINDS: [&str; 3] = ["text", "macro", "tapHold"];
// QMK's SAFE_RANGE (QK_USER) and the top of the user range: the keymap's own keycodes start at SAFE_RANGE and the
// behaviours follow them (the keymap's CUSTOM_BASE = CUSTOM_KEYCODE_END)
const SAFE_RANGE: u16 = 0x7E40;
const USER_END: u16 = 0x7FFF;

/// Where the keyboard numbers its behaviours from: the keymap's `CUSTOM_BASE`, one past its own keycodes (the
/// keycode request's, which run from SAFE_RANGE); `None` before the keyboard has listed them.
pub fn behaviour_base(custom: &crate::profiles::CustomKeycodes) -> Option<u16> {
    custom.values().filter(|v| (SAFE_RANGE..=USER_END).contains(*v)).max().map(|v| v + 1)
}

fn hold_mode(entry: &Value) -> Result<u8, String> {
    match entry.get("holdMode") {
        None | Some(Value::Null) => Ok(0),
        Some(v) if v == "vial" => Ok(1),
        Some(v) if v == "permissive" => Ok(2),
        Some(v) => Err(format!("holdMode is vial or permissive, not {v}")),
    }
}

// a text as QMK's send_string types it: printable ASCII, tabs and newlines
fn text_ok(text: &str) -> Result<(), String> {
    if text.is_empty() {
        return Err("no text".to_string());
    }
    if text.chars().any(|c| !((' '..='~').contains(&c) || c == '\n' || c == '\t')) {
        return Err("text is printable ASCII, tabs and newlines (what the keyboard can type)".to_string());
    }
    Ok(())
}

// a text's or macro's steps
fn steps(entry: &Value) -> Result<Vec<Value>, String> {
    if entry["kind"] == "text" {
        return Ok(vec![serde_json::json!({"text": entry.get("text").cloned().unwrap_or(Value::Null)})]);
    }
    match entry.get("steps").and_then(|s| s.as_array()) {
        Some(s) if !s.is_empty() => Ok(s.clone()),
        _ => Err("no steps".to_string()),
    }
}

// a behaviour's shape, before anything in it is numbered; for a text or macro, the bytes its steps take in the pool
fn shape(entry: &Value, keycodes: &serde_json::Map<String, Value>) -> Result<usize, String> {
    let names_tap_hold = |v: &str| keycodes.get(v.trim()).is_some_and(|e| e["kind"] == "tapHold");
    if entry["kind"] == "tapHold" {
        for key in TAP_HOLD_ACTIONS {
            match entry.get(key) {
                None | Some(Value::Null) => {}
                Some(Value::String(v)) if names_tap_hold(v) => return Err(format!("{key} is {v}, a tap / hold: they don't nest")),
                Some(Value::String(v)) if !v.trim().is_empty() => {}
                _ => return Err(format!("{key} must be a keycode or null")),
            }
        }
        if [entry.get("tap"), entry.get("hold")].iter().all(|v| v.is_none_or(|v| v.is_null())) {
            return Err("a tap / hold needs a tap or a hold".to_string());
        }
        match entry.get("term") {
            None => {}
            Some(t) if t.as_u64().is_some_and(|t| t <= MAX_TERM_MS) => {}
            _ => return Err(format!("term is milliseconds, 0-{MAX_TERM_MS} (0: the keyboard's)")),
        }
        hold_mode(entry)?;
        return Ok(0);
    }
    if entry.get("holdMode").is_some() {
        return Err("holdMode is for a modTap, layerTap or tapHold".to_string());
    }
    let mut size = 0;
    for step in steps(entry)? {
        let Some((key, value)) = step.as_object().filter(|o| o.len() == 1).and_then(|o| o.iter().next()) else {
            return Err("a step is one of text, tap, down, up, wait".to_string());
        };
        size += match key.as_str() {
            "text" => {
                let t = value.as_str().ok_or("no text")?;
                text_ok(t)?;
                t.len() + 2
            }
            "wait" if value.as_u64().is_some_and(|w| w <= MAX_WAIT_MS) => 3,
            "wait" => return Err(format!("a wait is milliseconds, 0-{MAX_WAIT_MS}")),
            k if STEP_KEYS.iter().any(|(n, _)| *n == k) => match value.as_str() {
                Some(v) if names_tap_hold(v) => return Err(format!("a {k} step is {v}, a tap / hold: they don't nest")),
                Some(v) if !v.trim().is_empty() => 3,
                _ => return Err(format!("a {k} step needs a keycode")),
            },
            other => return Err(format!("a step is one of text, tap, down, up, wait, not {other}")),
        };
    }
    Ok(size)
}

/// A layers.json's behaviours (text, macro, tap / hold) as the keyboard numbers them: the good ones in name order,
/// within the section's limits (`MAX_BEHAVIOURS`, and every text and macro in `MAX_POOL`); the rest are left out, with
/// why, and aren't numbered, so the ones after them still are.
pub fn behaviours(doc: &Value) -> (Vec<(String, Value)>, Vec<String>) {
    let (mut out, mut errors, mut pool) = (Vec::new(), Vec::new(), 0);
    let Some(keycodes) = doc.get("keycodes").and_then(|k| k.as_object()) else { return (out, errors) };
    let mut names: Vec<&String> = keycodes.keys().collect();
    names.sort(); // byte order, as gen-layers.py's sorted()
    for name in names {
        let entry = &keycodes[name];
        if !entry.get("kind").and_then(|k| k.as_str()).is_some_and(|k| BEHAVIOUR_KINDS.contains(&k)) {
            continue;
        }
        match shape(entry, keycodes) {
            Err(why) => errors.push(format!("keycodes.{name}: {why}")),
            Ok(_) if out.len() == MAX_BEHAVIOURS => errors.push(format!("keycodes.{name}: over the keyboard's {MAX_BEHAVIOURS} behaviours")),
            Ok(n) if pool + n > MAX_POOL => errors.push(format!("keycodes.{name}: the texts and macros would take over {MAX_POOL} bytes")),
            Ok(n) => {
                pool += n;
                out.push((name.clone(), entry.clone()));
            }
        }
    }
    (out, errors)
}

// a behaviour as the section has it: kind, hold mode, a tap / hold's 10 bytes (zeros for a macro), a macro's steps
#[derive(Clone, PartialEq, Debug)]
struct Behaviour {
    kind: u8,
    mode: u8,
    fixed: [u8; 10],
    steps: Vec<u8>,
}

fn behaviour(name: &str, entry: &Value, resolve: &dyn Fn(&str) -> Result<u16, String>, errors: &mut Vec<String>) -> Behaviour {
    let mut key = |what: &str, text: &str| match resolve(text.trim()) {
        Ok(k) => k,
        Err(why) => {
            errors.push(format!("keycodes.{name}: {what}: {why}"));
            0 // KC_NO
        }
    };
    if entry["kind"] == "tapHold" {
        let mut fixed = [0u8; 10];
        for (i, a) in TAP_HOLD_ACTIONS.iter().enumerate() {
            if let Some(text) = entry.get(*a).and_then(|v| v.as_str()) {
                fixed[i * 2..i * 2 + 2].copy_from_slice(&key(a, text).to_be_bytes());
            }
        }
        let term = entry.get("term").and_then(|t| t.as_u64()).unwrap_or(0) as u16;
        fixed[8..].copy_from_slice(&term.to_be_bytes());
        return Behaviour { kind: ENTRY_TAP_HOLD, mode: hold_mode(entry).unwrap_or(0), fixed, steps: Vec::new() };
    }
    let mut out = Vec::new();
    for step in steps(entry).unwrap_or_default() {
        let Some((k, v)) = step.as_object().and_then(|o| o.iter().next()) else { continue };
        match k.as_str() {
            "text" => {
                out.push(STEP_TEXT);
                out.extend(v.as_str().unwrap_or("").bytes());
                out.push(0);
            }
            "wait" => {
                out.push(STEP_WAIT);
                out.extend((v.as_u64().unwrap_or(0) as u16).to_be_bytes());
            }
            k => {
                let tag = STEP_KEYS.iter().find(|(n, _)| *n == k).map_or(0, |(_, t)| *t);
                out.push(tag);
                out.extend(key(k, v.as_str().unwrap_or("")).to_be_bytes());
            }
        }
    }
    Behaviour { kind: ENTRY_MACRO, mode: 0, fixed: [0; 10], steps: out }
}

// a file's behaviours, in their numbering, each resolved with `resolve`
fn built(doc: &Value, resolve: &dyn Fn(&str) -> Result<u16, String>, errors: &mut Vec<String>) -> Vec<Behaviour> {
    behaviours(doc).0.iter().map(|(name, entry)| behaviour(name, entry, resolve, errors)).collect()
}

/// layers.bin's keycode section (format 4; the firmware's layers-overlay.md) for a layers.json: its behaviours,
/// numbered as `behaviours` numbers them (from the keyboard's `CUSTOM_BASE`), and its hold mode overrides, each keycode
/// through `resolve` (the file's names, its behaviours as numbers). With the factory file (`factory`, resolved by
/// `factory_resolve`, its behaviours numbered among its own, as the compiled table is) only the behaviours that differ
/// from the factory's at the same index are given: the keyboard takes the rest from its compiled table. A file's
/// overrides are always all of them, since they replace the factory's. A keycode that doesn't resolve is sent as
/// KC_NO and listed.
pub fn keycode_section(
    doc: &Value,
    resolve: &dyn Fn(&str) -> Result<u16, String>,
    factory: Option<(&Value, &dyn Fn(&str) -> Result<u16, String>)>,
) -> (Vec<u8>, Vec<String>) {
    let mut errors = Vec::new();
    let mine = built(doc, resolve, &mut errors);
    let theirs = factory.map(|(f, r)| built(f, r, &mut Vec::new()));
    let given: Vec<(usize, &Behaviour)> =
        mine.iter().enumerate().filter(|(i, b)| theirs.as_ref().is_none_or(|t| t.get(*i) != Some(*b))).collect();

    let mut overrides = Vec::new();
    for (name, entry) in doc.get("keycodes").and_then(|k| k.as_object()).into_iter().flatten() {
        if !matches!(entry["kind"].as_str(), Some("modTap" | "layerTap")) {
            continue;
        }
        let mode = match hold_mode(entry) {
            Ok(0) => continue,
            Ok(m) => m,
            Err(why) => {
                errors.push(format!("keycodes.{name}: {why}"));
                continue;
            }
        };
        if overrides.len() == MAX_OVERRIDES {
            errors.push(format!("keycodes.{name}: its hold mode: over the keyboard's {MAX_OVERRIDES} mod-taps and layer-taps with their own"));
            continue;
        }
        match resolve(name) {
            Ok(k) => overrides.push((k, mode)),
            Err(why) => errors.push(format!("keycodes.{name}: {why}")),
        }
    }

    let mut data = vec![SECTION_FORMAT, mine.len() as u8, given.len() as u8, overrides.len() as u8];
    let mut pool: Vec<u8> = Vec::new();
    for (i, b) in &given {
        data.extend([*i as u8, b.kind, b.mode, 0]);
        if b.kind == ENTRY_MACRO {
            data.extend((pool.len() as u16).to_be_bytes());
            data.extend((b.steps.len() as u16).to_be_bytes());
            data.extend([0; 6]);
            pool.extend(&b.steps);
        } else {
            data.extend(b.fixed);
        }
    }
    for (k, mode) in overrides {
        data.extend(k.to_be_bytes());
        data.extend([mode, 0]);
    }
    data.extend((pool.len() as u16).to_be_bytes());
    data.extend(pool);
    (data, errors)
}

/// The custom keycodes as numbers, for the profile pusher: what a profile slot naming one sends; the behaviours too
/// with `base` (a keyboard that runs them). One that doesn't resolve for this keyboard is left out (the cells using it
/// say why).
pub fn numbers(
    doc: &Value,
    keymap: &BTreeMap<String, String>,
    layers: &HashMap<&str, usize>,
    custom: &crate::profiles::CustomKeycodes,
    base: Option<u16>,
) -> HashMap<String, u16> {
    let all = with_defines(keymap, doc, base);
    let behaviours = base.map(|_| behaviours(doc).0).unwrap_or_default();
    defines(doc)
        .0
        .into_keys()
        .chain(behaviours.into_iter().map(|(name, _)| name))
        .filter_map(|name| Some((name.clone(), crate::layers::resolve_keycode(&name, &all, layers, custom).ok()?)))
        .collect()
}

// what the profile pusher resolves custom keycodes by: a version that counts changes, and the numbers
static PUBLISHED: std::sync::Mutex<(u64, Option<HashMap<String, u16>>)> = std::sync::Mutex::new((0, None));

/// A file in the firmware repo as committed (`git show HEAD:`), else as it is on disk: the tests that compare the
/// repo's layers.json with the firmware built from it (layers.c, the #defines) read this, so a keycode or key the user
/// made at home base, which the app writes into the repo's file, doesn't fail them before it's committed.
#[cfg(test)]
pub(crate) fn committed(dir: &std::path::Path, name: &str) -> std::io::Result<Vec<u8>> {
    let shown = std::process::Command::new("git").arg("-C").arg(dir).arg("show").arg(format!("HEAD:./{name}")).output();
    match shown {
        Ok(out) if out.status.success() => Ok(out.stdout),
        _ => std::fs::read(dir.join(name)),
    }
}

/// Hands the pusher a layers.json's single custom keycodes as this keyboard numbers them (the sync worker, each time
/// it builds from one). Only a change counts, so the profiles reload only then.
pub fn publish(doc: &Value, names: &crate::layer_file::Names, kb: &crate::layers::KeyboardLayers, custom: &crate::profiles::CustomKeycodes) {
    let layers: HashMap<&str, usize> = kb.names.iter().enumerate().map(|(i, n)| (n.as_str(), i)).collect();
    let n = numbers(doc, &names.defines, &layers, custom, kb.behaviour_base(custom));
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

    // the firmware repo's factory keycodes mean what its #defines mean (layer-names.json's), number for number, so
    // moving them into layers.json changed no key. from firmware 5.27.0 those #defines are gen-layers.py's
    // factory_keycodes.h, written from the same section, so this checks its expressions number as this file's do
    // (skipped on a Mac without the repo)
    #[test]
    fn repo_keycodes_match_the_keymap() {
        let dir = std::env::var_os("HOME").map(std::path::PathBuf::from).unwrap_or_default()
            .join("git/qmk_firmware/keyboards/handwired/arcboard_mk22/keymaps/christrotter");
        let (Ok(doc), Ok(names)) = (committed(&dir, "layers.json"), std::fs::read(dir.join("layer-names.json"))) else { return };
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
        let n = numbers(&doc, &BTreeMap::new(), &layers, &Default::default(), None);
        assert_eq!(n["COPY_PATH"], 0x0200 | 0x0400 | 0x06); // LSFT, LALT, KC_C
        assert_eq!(n["TWICE"], n["COPY_PATH"], "one custom keycode naming another");
        assert_eq!(n["HOME_E"], 0x2000 | (0x01 << 8) | 0x08); // QK_MOD_TAP, MOD_LCTL, KC_E
        assert_eq!(n["BACK"], 0x5200); // QK_TO, layer 0
        assert!(!n.contains_key("YAY") && !n.contains_key("BAD"));
    }

    fn repo_dir() -> std::path::PathBuf {
        std::env::var_os("HOME").map(std::path::PathBuf::from).unwrap_or_default()
            .join("git/qmk_firmware/keyboards/handwired/arcboard_mk22/keymaps/christrotter")
    }

    // layers.c's factory_keycodes as bytes: its numbers, and KEYCODE_HI(x) / KEYCODE_LO(x) through the host's keycode()
    fn compiled_factory_table(c: &str, custom: &crate::profiles::CustomKeycodes) -> Vec<u8> {
        let start = c.find("factory_keycodes[] = {").expect("no factory_keycodes in layers.c");
        let body = &c[start + "factory_keycodes[] = {".len()..];
        let body = &body[..body.find("};").unwrap()];
        let body: String = body.lines().map(|l| l.split("//").next().unwrap()).collect::<Vec<_>>().join("\n");
        let (mut tokens, mut depth, mut word) = (Vec::new(), 0, String::new());
        for ch in body.chars() {
            match ch {
                '(' => depth += 1,
                ')' => depth -= 1,
                ',' if depth == 0 => {
                    tokens.push(std::mem::take(&mut word));
                    continue;
                }
                _ => {}
            }
            word.push(ch);
        }
        tokens.push(word);
        tokens.iter().map(|t| t.trim()).filter(|t| !t.is_empty()).map(|t| {
            let inner = |f: &str| t.strip_prefix(f).and_then(|r| r.strip_suffix(')'));
            if let Some(x) = inner("KEYCODE_HI(") {
                (crate::profiles::keycode(x, custom).unwrap() >> 8) as u8
            } else if let Some(x) = inner("KEYCODE_LO(") {
                crate::profiles::keycode(x, custom).unwrap() as u8
            } else {
                t.parse::<u8>().unwrap_or_else(|_| panic!("{t}"))
            }
        }).collect()
    }

    // the host builds the factory's section byte for byte as gen-layers.py compiled it into the firmware (layers.c's
    // factory_keycodes): the same numbering, entries, overrides and pool (skipped on a Mac without the repo)
    #[test]
    fn repo_section_matches_the_compiled_table() {
        let dir = repo_dir();
        let (Ok(doc), Ok(names), Ok(c)) =
            (committed(&dir, "layers.json"), std::fs::read(dir.join("layer-names.json")), std::fs::read_to_string(dir.join("layers.c")))
        else {
            return;
        };
        let doc: Value = serde_json::from_slice(&doc).unwrap();
        let names = crate::layer_file::Names::parse(&serde_json::from_slice(&names).unwrap());
        let layer_names: Vec<String> = doc["layers"].as_array().unwrap().iter().map(|l| l["name"].as_str().unwrap().to_string()).collect();
        let layers: HashMap<&str, usize> = layer_names.iter().enumerate().map(|(i, n)| (n.as_str(), i)).collect();
        let custom = crate::profiles::CustomKeycodes::new();
        let defines = with_defines(&names.defines, &doc, Some(0x7E50));
        let resolve = |t: &str| crate::layers::resolve_keycode(t, &defines, &layers, &custom);
        let (section, errors) = keycode_section(&doc, &resolve, None);
        assert!(errors.is_empty(), "{errors:?}");
        assert_eq!(section, compiled_factory_table(&c, &custom));
        assert!(section[1] >= 4, "HOLD_N, KC_FINDER, KC_YAY, MAGIPLAY at least");
        // against itself as the factory: no behaviour given, the numbering kept
        let (sparse, _) = keycode_section(&doc, &resolve, Some((&doc, &resolve)));
        assert_eq!(&sparse[..4], &[1, section[1], 0, section[3]]);
    }

    fn resolver(doc: &Value, base: u16) -> impl Fn(&str) -> Result<u16, String> {
        let defines = with_defines(&BTreeMap::new(), doc, Some(base));
        move |t: &str| crate::layers::resolve_keycode(t, &defines, &HashMap::from([("_NAV", 4)]), &Default::default())
    }

    #[test]
    fn behaviours_are_numbered_in_name_order() {
        let doc = json!({"keycodes": {
            "YAY": {"kind": "text", "text": "\\o/"},
            "HOLD": {"kind": "tapHold", "tap": "KC_N", "hold": "MO(_NAV)", "doubleTap": "YAY", "term": 300, "holdMode": "permissive"},
            "COPY": {"kind": "combo", "mods": ["cmd"], "key": "KC_C"},
            "MAC": {"kind": "macro", "steps": [{"down": "KC_LSFT"}, {"tap": "COPY"}, {"wait": 2000}, {"up": "KC_LSFT"}, {"text": "hi\n"}]},
            "BAD": {"kind": "text", "text": "é"},
            "NEST": {"kind": "tapHold", "tap": "HOLD"},
            "HOME_E": {"kind": "modTap", "mods": ["ctrl"], "tap": "KC_E", "holdMode": "vial"},
        }});
        let (list, errors) = behaviours(&doc);
        let names: Vec<&str> = list.iter().map(|(n, _)| n.as_str()).collect();
        assert_eq!(names, ["HOLD", "MAC", "YAY"], "the bad ones aren't numbered");
        assert_eq!(errors.len(), 2, "{errors:?}");
        let defines = with_defines(&BTreeMap::new(), &doc, Some(0x7E50));
        assert_eq!((defines["HOLD"].as_str(), defines["MAC"].as_str(), defines["YAY"].as_str()), ("0x7E50", "0x7E51", "0x7E52"));
        assert!(!with_defines(&BTreeMap::new(), &doc, None).contains_key("YAY"), "not for a keyboard that doesn't run them");

        let (s, errors) = keycode_section(&doc, &resolver(&doc, 0x7E50), None);
        assert!(errors.is_empty(), "{errors:?}");
        assert_eq!(&s[..4], &[1, 3, 3, 1], "format, behaviours, given, overrides");
        // HOLD: tap KC_N, hold MO(4), double tap YAY (0x7E52), no tap-then-hold, 300 ms; permissive
        assert_eq!(&s[4..18], &[0, 1, 2, 0, 0x00, 0x11, 0x52, 0x24, 0x7E, 0x52, 0, 0, 0x01, 0x2C]);
        // MAC: 17 bytes at 0; YAY: 5 bytes at 17
        assert_eq!(&s[18..32], &[1, 2, 0, 0, 0, 0, 0, 17, 0, 0, 0, 0, 0, 0]);
        assert_eq!(&s[32..46], &[2, 2, 0, 0, 0, 17, 0, 5, 0, 0, 0, 0, 0, 0]);
        // HOME_E's override: MT(MOD_LCTL, KC_E), vial
        assert_eq!(&s[46..50], &[0x21, 0x08, 1, 0]);
        assert_eq!(&s[50..52], &[0, 22], "the pool's size");
        assert_eq!(&s[52..], &[3, 0x00, 0xE1, 2, 0x08, 0x06, 5, 0x07, 0xD0, 4, 0x00, 0xE1, 1, b'h', b'i', b'\n', 0, 1, b'\\', b'o', b'/', 0]);
    }

    #[test]
    fn only_the_behaviours_that_differ_from_the_factory_are_given() {
        let factory = json!({"keycodes": {
            "HOLD": {"kind": "tapHold", "tap": "KC_N", "hold": "KC_M"},
            "YAY": {"kind": "text", "text": "\\o/"},
        }});
        let f = resolver(&factory, 0x7E50);
        let with = |doc: &Value| keycode_section(doc, &resolver(doc, 0x7E50), Some((&factory, &f))).0;
        assert_eq!(with(&factory), vec![1, 2, 0, 0, 0, 0], "nothing given, no pool");
        // YAY changed: only index 1, its text alone in the pool
        let mut doc = factory.clone();
        doc["keycodes"]["YAY"]["text"] = json!("yay");
        let s = with(&doc);
        assert_eq!(&s[..4], &[1, 2, 1, 0]);
        assert_eq!(&s[4..12], &[1, 2, 0, 0, 0, 0, 0, 5]);
        assert_eq!(&s[18..], &[0, 5, 1, b'y', b'a', b'y', 0]);
        // a new one after them: index 2 given, the factory's kept
        let mut doc = factory.clone();
        doc["keycodes"]["ZED"] = json!({"kind": "text", "text": "z"});
        assert_eq!(&with(&doc)[..5], &[1, 3, 1, 0, 2]);
        // a new one before them renumbers both: all three given
        let mut doc = factory.clone();
        doc["keycodes"]["AAA"] = json!({"kind": "text", "text": "a"});
        let s = with(&doc);
        assert_eq!(&s[..4], &[1, 3, 3, 0]);
        assert_eq!([s[4], s[18], s[32]], [0, 1, 2]);
    }

    #[test]
    fn the_limits() {
        let mut keycodes = serde_json::Map::new();
        for i in 0..70 {
            keycodes.insert(format!("T{i:02}"), json!({"kind": "text", "text": "x"}));
        }
        let (list, errors) = behaviours(&json!({"keycodes": keycodes}));
        assert_eq!((list.len(), errors.len()), (MAX_BEHAVIOURS, 6));
        assert_eq!(list.last().unwrap().0, "T63");
        let big = "x".repeat(2000);
        let doc = json!({"keycodes": {"A": {"kind": "text", "text": big}, "B": {"kind": "text", "text": big}, "C": {"kind": "text", "text": big}, "D": {"kind": "text", "text": "d"}}});
        let (list, errors) = behaviours(&doc);
        assert_eq!(list.iter().map(|(n, _)| n.as_str()).collect::<Vec<_>>(), ["A", "B", "D"], "C doesn't fit; D after it still does");
        assert_eq!(errors.len(), 1);
    }

    #[test]
    fn behaviour_base_is_one_past_the_keymaps_own() {
        let mut custom = crate::profiles::CustomKeycodes::from([("ALT_TAB".to_string(), 0x7E40), ("LAYERS_RESET".to_string(), 0x7E4F)]);
        custom.insert("DRG_TOG".to_string(), 0xFFF1); // the keyboard's own, not in the keymap's range
        assert_eq!(behaviour_base(&custom), Some(0x7E50));
        assert_eq!(behaviour_base(&Default::default()), None);
    }
}
