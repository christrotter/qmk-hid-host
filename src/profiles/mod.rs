// App profiles: profiles.json, matched against the focused app or Chrome tab, and encoded as the keyboard's _PROFILE
// packets. The formats are the firmware's app-profiles.md ("Formats (phase 0)"); the receiving side is the firmware's
// keymaps/christrotter/app_profile.c.

mod keycodes;
pub mod pusher;

use std::collections::HashMap;
use std::path::Path;

pub const PROFILE_TYPE: u8 = 0x0A;
pub const SUBTYPE_BEGIN: u8 = 0x01;
pub const SUBTYPE_ENTRIES: u8 = 0x02;
pub const SUBTYPE_COMMIT: u8 = 0x03;
pub const SUBTYPE_ACK: u8 = 0x04;
pub const SUBTYPE_KEYCODE: u8 = 0x06;
const PROTOCOL_VERSION: u8 = 1;
const SOURCE_ID: [u8; 2] = [0xBA, 0xCE]; // the AppSense provider's
const LABEL_LEN: usize = 8;
const ENTRIES_PER_PACKET: usize = 3;
const ENTRY_KEYCODE: u8 = 1;
const KC_TRNS: u16 = 0x0001;
const NO_COLOUR: (u8, u8) = (255, 255);

// slot names, as in app-profiles.md's Formats table: key slots are matrix row * 6 + column, encoders 0x90 + 2 * index
// + direction (0 counter-clockwise, 1 clockwise)
const KEY_SLOTS: &[(&str, u8)] = &[
    ("L_DPAD_UP", 61),
    ("L_DPAD_RIGHT", 63),
    ("L_DPAD_DOWN", 62),
    ("L_DPAD_LEFT", 60),
    ("L_DPAD_PRESS", 64),
    ("R_DPAD_UP", 127),
    ("R_DPAD_RIGHT", 129),
    ("R_DPAD_DOWN", 128),
    ("R_DPAD_LEFT", 126),
    ("R_DPAD_PRESS", 130),
];

/// A key's slot by name: the dpads above, or any other key by its place in the keymap's LAYOUT (keyboard.json), named
/// in the keymap's reading order: `L_R1_C1`..`L_R4_C6` and `R_R1_C1`..`R_R4_C6` (rows top to bottom, columns left to
/// right across the board, so the right half's C1 is its inner column), `L_THUMB_1`..`5` and `R_THUMB_1`..`5` (1 is
/// Backspace / Space, then round the trackball), `L_PADDLE_1`..`3` and `R_PADDLE_1`..`3` (LAYOUT's order). The editor's
/// list (`editorSlots` in macos/Profiles.swift) uses the same names.
fn key_slot(name: &str) -> Option<u8> {
    if let Some((_, slot)) = KEY_SLOTS.iter().find(|(n, _)| *n == name) {
        return Some(*slot);
    }
    let at = |row: u8, col: u8| Some(row * 6 + col);
    let (left, rest) = match name.split_at_checked(2)? {
        ("L_", rest) => (true, rest),
        ("R_", rest) => (false, rest),
        _ => return None,
    };
    let number = |text: &str, max: u8| text.parse::<u8>().ok().filter(|n| (1..=max).contains(n));
    if let Some(n) = rest.strip_prefix("THUMB_").and_then(|t| number(t, 5)) {
        return at(if left { 0 } else { 11 }, n - 1);
    }
    if let Some(n) = rest.strip_prefix("PADDLE_").and_then(|t| number(t, 3)) {
        return if left { at(10 - n, 4) } else { at(17 + n, 3) };
    }
    let (row, col) = rest.strip_prefix('R')?.split_once("_C")?;
    let (row, col) = (number(row, 4)?, number(col, 6)?);
    // LAYOUT's top row is matrix row 4 on the left and 15 on the right; the right half's columns run 5 to 0
    if left { at(5 - row, col - 1) } else { at(16 - row, 6 - col) }
}

const ENCODERS: &[&str] = &["L_TOP_LOWER", "L_TOP_UPPER", "L_RING", "R_TOP_LOWER", "R_TOP_UPPER", "R_RING"];
// an encoder's own colour (its leds while still, firmware 5.9.0) is slot 0xF0 + index; its turn colours ride on the
// direction slots' leds
const ENCODER_LED_FIRST: u8 = 0xF0;
// the wing panel's parts (firmware 5.29.0), 0xF6 + half * 2 + part: only a colour (`led`), the keycode means nothing
// (KC_TRNS). The keyboard draws them as two bars on each wing (the device definition's case.panel)
pub(crate) const PANEL_SLOTS: &[(&str, u8)] =
    &[("L_PANEL_LOGO", 0xF6), ("L_PANEL_SURROUND", 0xF7), ("R_PANEL_LOGO", 0xF8), ("R_PANEL_SURROUND", 0xF9)];
// the foot pedals' (arcpedals_mk2) slots, 0xE0 + row * 4 + column: row 0 the left foot, 1 the right; columns left,
// toe, ball, right. They ride in the same push as the keyboard's, which ignores them. Their keycodes are plain QMK ones:
// the custom keycodes the keyboard lists are its own, with numbers that mean something else on the pedals
const PEDAL_SLOTS: &[(&str, u8)] = &[
    ("PEDAL_L_LEFT", 0xE0),
    ("PEDAL_L_TOE", 0xE1),
    ("PEDAL_L_BALL", 0xE2),
    ("PEDAL_L_RIGHT", 0xE3),
    ("PEDAL_R_LEFT", 0xE4),
    ("PEDAL_R_TOE", 0xE5),
    ("PEDAL_R_BALL", 0xE6),
    ("PEDAL_R_RIGHT", 0xE7),
];

// QMK's colour names (quantum/color.h), as hue and saturation
const COLOURS: &[(&str, (u8, u8))] = &[
    ("RED", (0, 255)),
    ("CORAL", (11, 176)),
    ("ORANGE", (21, 255)),
    ("GOLDENROD", (30, 218)),
    ("GOLD", (36, 255)),
    ("YELLOW", (43, 255)),
    ("CHARTREUSE", (64, 255)),
    ("GREEN", (85, 255)),
    ("SPRINGGREEN", (106, 255)),
    ("TURQUOISE", (123, 90)),
    ("TEAL", (128, 255)),
    ("CYAN", (128, 255)),
    ("AZURE", (132, 102)),
    ("BLUE", (170, 255)),
    ("PURPLE", (191, 255)),
    ("MAGENTA", (213, 255)),
    ("PINK", (234, 128)),
    ("WHITE", (0, 0)),
];

// MARK: file format

#[derive(serde::Deserialize)]
struct File {
    version: u32,
    #[serde(default)]
    profiles: HashMap<String, ProfileSpec>,
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct ProfileSpec {
    #[serde(rename = "match")]
    matches: Vec<MatchSpec>,
    label: Option<String>,
    colour: Option<ColourSpec>,
    #[serde(default)]
    slots: HashMap<String, SlotSpec>,
    // the profile's own led animation, as a layer's (the firmware's led-animations.md, R3, 5.32.0): a preset's name or
    // {"preset", ...tuning, "targets"}; the presets are the board's (layers.json's, led_anims::published)
    animation: Option<serde_json::Value>,
    // the profile's trackball, shaped as a layer's (the firmware's trackball-and-haptics.md, T3, 5.37.0)
    trackball: Option<serde_json::Value>,
    // the profile's own haptics, shaped as a layer's `haptic` (T3, 5.39.0)
    haptic: Option<serde_json::Value>,
    // reserved for later iterations; accepted and ignored
    #[allow(dead_code)]
    actions: Option<serde_json::Value>,
    // the app's keyboard shortcuts page, kept for the editor; the host doesn't use it
    #[allow(dead_code)]
    #[serde(rename = "shortcutsUrl")]
    shortcuts_url: Option<String>,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct MatchSpec {
    bundle_id: Option<String>,
    name: Option<String>,
    domain: Option<String>,
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct SlotSpec {
    keycode: Option<String>,
    ccw: Option<String>,
    cw: Option<String>,
    led: Option<ColourSpec>,
    // an encoder's colour while turning that way (firmware 5.9.0)
    #[serde(rename = "ccwLed")]
    ccw_led: Option<ColourSpec>,
    #[serde(rename = "cwLed")]
    cw_led: Option<ColourSpec>,
    // an encoder's name on the menu-bar app's board ("volume"), kept for the editor; the keyboard isn't sent it
    label: Option<String>,
    // a key or dpad slot's led animation, a cell as a layer's (R3, 5.32.0); an encoder's on its still colour (R4, 5.33.0)
    anim: Option<serde_json::Value>,
    // an encoder's turn style, `sides` or `meter` (R4, 5.33.0)
    turn: Option<String>,
    // a key's haptic, a cell as a layer's `haptics` (T3, 5.39.0); an encoder's per turn, an effect each
    haptic: Option<serde_json::Value>,
    #[serde(rename = "ccwHaptic")]
    ccw_haptic: Option<serde_json::Value>,
    #[serde(rename = "cwHaptic")]
    cw_haptic: Option<serde_json::Value>,
}

#[derive(serde::Deserialize)]
#[serde(untagged)]
enum ColourSpec {
    Name(String),
    HueSat([u8; 2]),
}

// MARK: loaded profiles

pub enum Match {
    BundleId(String),
    Name(String),
    Domain(String),
}

pub struct Profile {
    pub name: String,
    pub matches: Vec<Match>,
    pub label: String,
    pub colour: (u8, u8),
    pub entries: Vec<[u8; 8]>,
}

pub struct Profiles {
    pub profiles: Vec<Profile>,
}

// what's focused: the app, and the active tab's host when the app is a browser
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Focus {
    pub bundle_id: Option<String>,
    pub name: Option<String>,
    pub domain: Option<String>,
}

/// A colour as profiles.json writes one, and layers.json a layer's (a QMK colour name, or [hue, sat]), as hue and
/// saturation.
pub fn colour_value(value: &serde_json::Value) -> Result<(u8, u8), String> {
    let spec: ColourSpec = serde_json::from_value(value.clone()).map_err(|_| "a colour is a QMK colour name or [hue, sat]".to_string())?;
    colour(&spec)
}

fn colour(spec: &ColourSpec) -> Result<(u8, u8), String> {
    match spec {
        ColourSpec::HueSat([h, s]) => Ok((*h, *s)),
        ColourSpec::Name(name) => COLOURS
            .iter()
            .find(|(n, _)| n.eq_ignore_ascii_case(name))
            .map(|(_, c)| *c)
            .ok_or_else(|| format!("unknown colour {name}")),
    }
}

// the keymap's own keycodes (ALT_TAB, KC_FINDER, ...) by name, as the keyboard reported them; their numbers move
// whenever the keymap's enum changes, so they're asked for on every connect
pub type CustomKeycodes = HashMap<String, u16>;

// a QMK keycode name (KC_A, QK_BOOT, OS_LCTL, ...), one of QMK's keycode functions (LGUI(LSFT(KC_P)), MO(3),
// LT(2, KC_SPC), MT(MOD_LCTL | MOD_LSFT, KC_A), OSM(MOD_LGUI), ...), one of the keyboard's custom keycodes, or a number
pub fn keycode(text: &str, custom: &CustomKeycodes) -> Result<u16, String> {
    let s = text.trim();
    if let Ok(n) = number(s) {
        return Ok(n);
    }
    if let (Some(open), true) = (s.find('('), s.ends_with(')')) {
        let name = s[..open].trim();
        let f = keycodes::FUNCTIONS
            .iter()
            .find(|f| f.name == name)
            .ok_or_else(|| format!("unknown keycode function {name} in {s}"))?;
        let args = split_args(&s[open + 1..s.len() - 1]);
        if args.len() != f.args.len() {
            return Err(format!("{name}() takes {} argument(s), not {} in {s}", f.args.len(), args.len()));
        }
        let mut value = f.base;
        for (arg, (kind, mask, shift)) in args.iter().zip(f.args) {
            let v = match kind {
                keycodes::Arg::Keycode => keycode(arg, custom)?,
                keycodes::Arg::Mods => mods(arg)?,
                keycodes::Arg::Layer | keycodes::Arg::Number => number(arg)?,
            };
            // bits the function drops are a mistake (LT(1, KC_TILD) can't shift), unless they're its own already
            // (LSFT(KC_TILD) is shifted anyway)
            let dropped = v & !mask & if *shift == 0 { !f.base } else { 0xFFFF };
            if dropped != 0 {
                return Err(format!("{arg} doesn't fit in {name}() in {s}"));
            }
            value |= (v & mask) << shift;
        }
        return Ok(value);
    }
    keycodes::KEYCODES
        .iter()
        .find(|(n, _)| *n == s)
        .map(|(_, v)| *v)
        .or_else(|| custom.get(s).copied())
        .ok_or_else(|| format!("unknown keycode {s} (not a QMK keycode, and the keyboard didn't list it as one of its own)"))
}

fn number(text: &str) -> Result<u16, String> {
    let s = text.trim();
    if let Some(hex) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
        return u16::from_str_radix(hex, 16).map_err(|_| format!("bad number {s}"));
    }
    s.parse::<u16>().map_err(|_| format!("{s} isn't a number"))
}

// OSM(), MT() and LM()'s mods: MOD_* names or numbers, joined with |
fn mods(text: &str) -> Result<u16, String> {
    text.split('|').try_fold(0, |acc, part| {
        let part = part.trim();
        let m = keycodes::MODS.iter().find(|(n, _)| *n == part).map(|(_, m)| *m as u16);
        Ok(acc | m.map_or_else(|| number(part).map_err(|_| format!("unknown mod {part}")), Ok)?)
    })
}

// a function's arguments, split at the commas that aren't inside another call
fn split_args(text: &str) -> Vec<&str> {
    let (mut args, mut depth, mut start) = (vec![], 0, 0);
    for (i, c) in text.char_indices() {
        match c {
            '(' => depth += 1,
            ')' => depth -= 1,
            ',' if depth == 0 => {
                args.push(text[start..i].trim());
                start = i + 1;
            }
            _ => {}
        }
    }
    args.push(text[start..].trim());
    args
}

fn entry(slot: u8, keycode: u16, led: (u8, u8)) -> [u8; 8] {
    [slot, ENTRY_KEYCODE, (keycode >> 8) as u8, keycode as u8, 0, 0, led.0, led.1]
}

// one slot's entries: a key gives one, an encoder one per direction it sets
fn slot_entries(name: &str, spec: &SlotSpec, custom: &CustomKeycodes) -> Result<Vec<[u8; 8]>, String> {
    let led = spec.led.as_ref().map(colour).transpose()?.unwrap_or(NO_COLOUR);
    let key = key_slot(name).map(|s| (s, custom));
    let no_custom = CustomKeycodes::new();
    let pedal = PEDAL_SLOTS.iter().find(|(n, _)| *n == name).map(|(_, s)| (*s, &no_custom));
    if let Some((slot, custom)) = key.or(pedal) {
        if spec.ccw.is_some() || spec.cw.is_some() || spec.ccw_led.is_some() || spec.cw_led.is_some() || spec.turn.is_some()
            || spec.ccw_haptic.is_some() || spec.cw_haptic.is_some()
        {
            return Err("a key takes keycode and led, not ccw/cw, their leds and haptics or a turn".into());
        }
        if spec.keycode.is_none() && spec.led.is_none() {
            // only an animation or a haptic: its entries are made apart (Profiles::load), this slot keeps its base function
            return if spec.anim.is_some() || spec.haptic.is_some() { Ok(vec![]) } else { Err("needs a keycode or a led".into()) };
        }
        let kc = spec.keycode.as_deref().map(|k| keycode(k, custom)).transpose()?.unwrap_or(KC_TRNS);
        return Ok(vec![entry(slot, kc, led)]);
    }
    if let Some(&(_, slot)) = PANEL_SLOTS.iter().find(|(n, _)| *n == name) {
        if spec.keycode.is_some() || spec.ccw.is_some() || spec.cw.is_some() || spec.ccw_led.is_some() || spec.cw_led.is_some() {
            return Err("a wing panel part takes only a led".into());
        }
        if spec.led.is_none() {
            return Err("needs a led".into());
        }
        return Ok(vec![entry(slot, KC_TRNS, led)]);
    }
    if let Some(index) = ENCODERS.iter().position(|n| *n == name) {
        if spec.keycode.is_some() || spec.haptic.is_some() {
            return Err("an encoder takes ccw and/or cw (and ccwHaptic, cwHaptic), not keycode or haptic".into());
        }
        let base = 0x90 + 2 * index as u8;
        let mut entries = vec![];
        // a direction with only a colour keeps its base function (KC_TRNS)
        for (dir, kc, turn_led) in [(0, &spec.ccw, &spec.ccw_led), (1, &spec.cw, &spec.cw_led)] {
            let turn_led = turn_led.as_ref().map(colour).transpose()?;
            if kc.is_some() || turn_led.is_some() {
                let kc = kc.as_deref().map(|k| keycode(k, custom)).transpose()?.unwrap_or(KC_TRNS);
                entries.push(entry(base + dir, kc, turn_led.unwrap_or(NO_COLOUR)));
            }
        }
        if spec.led.is_some() {
            entries.push(entry(ENCODER_LED_FIRST + index as u8, KC_TRNS, led));
        }
        if entries.is_empty() && spec.label.is_none() && spec.anim.is_none() && spec.turn.is_none() && spec.ccw_haptic.is_none()
            && spec.cw_haptic.is_none()
        {
            return Err("needs ccw, cw, a led, a label, an animation, a turn or a haptic".into());
        }
        return Ok(entries);
    }
    Err("unknown slot".into())
}

/// A label as the keyboard's screens take one: printable ASCII, up to LABEL_LEN characters.
pub(crate) fn label(text: &str) -> String {
    let ascii: String = text.chars().filter(|c| c.is_ascii() && !c.is_ascii_control()).collect();
    if ascii.len() > LABEL_LEN {
        tracing::warn!("profiles: label {:?} is longer than {} characters; cut to fit", text, LABEL_LEN);
    }
    ascii.chars().take(LABEL_LEN).collect()
}

impl Profiles {
    pub fn empty() -> Self {
        Profiles { profiles: vec![] }
    }

    // Loads the file. A profile or slot with a mistake is skipped with a warning, so one typo doesn't drop the rest;
    // a file that isn't valid JSON, or of another version, is an error.
    pub fn load(path: &Path, custom: &CustomKeycodes) -> Result<Self, String> {
        Self::load_with(path, custom, &crate::led_anims::published().1)
    }

    /// Loads the file with the board's animation presets.
    pub fn load_with(path: &Path, custom: &CustomKeycodes, presets: &serde_json::Map<String, serde_json::Value>) -> Result<Self, String> {
        let text = std::fs::read_to_string(path).map_err(|e| format!("can't read {}: {e}", path.display()))?;
        let file: File = serde_json::from_str(&text).map_err(|e| format!("{}: {e}", path.display()))?;
        if file.version != 1 {
            return Err(format!("{}: version {} isn't supported (expected 1)", path.display(), file.version));
        }
        let mut profiles = vec![];
        let mut names: Vec<&String> = file.profiles.keys().collect();
        names.sort();
        for name in names {
            let spec = &file.profiles[name];
            let mut matches = vec![];
            for m in &spec.matches {
                match (&m.bundle_id, &m.name, &m.domain) {
                    (Some(b), None, None) => matches.push(Match::BundleId(b.clone())),
                    (None, Some(n), None) => matches.push(Match::Name(n.clone())),
                    (None, None, Some(d)) => matches.push(Match::Domain(d.to_lowercase())),
                    _ => tracing::warn!("profiles: {name}: each match needs exactly one of bundleId, name or domain"),
                }
            }
            let colour = match spec.colour.as_ref().map(colour).transpose() {
                Ok(c) => c.unwrap_or(NO_COLOUR),
                Err(e) => {
                    tracing::warn!("profiles: {name}: {e}; no colour");
                    NO_COLOUR
                }
            };
            let mut entries = vec![];
            for (slot, slot_spec) in &spec.slots {
                match slot_entries(slot, slot_spec, custom) {
                    Ok(mut e) => entries.append(&mut e),
                    Err(e) => tracing::warn!("profiles: {name}: {slot}: {e}; skipped"),
                }
            }
            // the led animations: each key or dpad slot's, then the profile's own
            let mut anims = crate::led_anims::ProfileAnims::default();
            let mut slots: Vec<&String> = spec.slots.keys().collect();
            slots.sort();
            for slot in slots {
                let Some(cell) = &spec.slots[slot].anim else { continue };
                let encoder = ENCODERS.iter().position(|n| n == slot).map(|i| ENCODER_LED_FIRST + i as u8);
                let pedal = PEDAL_SLOTS.iter().find(|(n, _)| n == slot).map(|(_, s)| *s); // the pedals' (1.6.0)
                let result = match key_slot(slot).or(encoder).or(pedal) {
                    Some(number) => anims.add(number, cell, None, presets),
                    None => Err("only a key, a dpad direction, an encoder or a pedal animates".to_string()),
                };
                if let Err(e) = result {
                    tracing::warn!("profiles: {name}: {slot}: animation: {e}; left out");
                }
            }
            if let Some(cell) = &spec.animation {
                let result = crate::led_anims::targets(cell).and_then(|t| anims.add(crate::led_anims::SLOT_PROFILE_ANIM, cell, Some(t), presets));
                if let Err(e) = result {
                    tracing::warn!("profiles: {name}: animation: {e}; left out");
                }
            }
            entries.extend(anims.entries());
            // each encoder's turn style
            for (slot, slot_spec) in &spec.slots {
                let Some(turn) = &slot_spec.turn else { continue };
                let Some(index) = ENCODERS.iter().position(|n| n == slot) else { continue }; // slot_entries said so
                match crate::led_anims::turn_style(turn) {
                    Some(style) => entries.push([ENCODER_LED_FIRST + index as u8, crate::led_anims::ENTRY_ENCODER_TURN, style, 0, 0, 0, 0, 0]),
                    None => tracing::warn!("profiles: {name}: {slot}: turn: {turn} is sides or meter; left out"),
                }
            }
            // haptics: each key's, each encoder turn's, then the profile's own (T3, 5.39.0)
            for (slot, s) in &spec.slots {
                let result = if let Some(number) = key_slot(slot) {
                    s.haptic.as_ref().map(|c| crate::haptics::profile_key_entry(number, c)).transpose().map(|e| e.flatten().into_iter().collect())
                } else if let Some(index) = ENCODERS.iter().position(|n| n == slot) {
                    let base = 0x90 + 2 * index as u8;
                    [(0, &s.ccw_haptic), (1, &s.cw_haptic)]
                        .into_iter()
                        .filter_map(|(dir, c)| c.as_ref().map(|c| crate::haptics::profile_encoder_entry(base + dir, c)))
                        .collect::<Result<Vec<_>, _>>()
                        .map(|e| e.into_iter().flatten().collect::<Vec<_>>())
                } else if s.haptic.is_some() || s.ccw_haptic.is_some() || s.cw_haptic.is_some() {
                    Err("only a key, a dpad direction or an encoder buzzes".to_string())
                } else {
                    Ok(vec![])
                };
                match result {
                    Ok(mut e) => entries.append(&mut e),
                    Err(e) => tracing::warn!("profiles: {name}: {slot}: haptic: {e}; left out"),
                }
            }
            if let Some(h) = &spec.haptic {
                match crate::haptics::profile_entries(h) {
                    Ok(mut e) => entries.append(&mut e),
                    Err(e) => tracing::warn!("profiles: {name}: haptic: {e}; left out"),
                }
            }
            if let Some(t) = &spec.trackball {
                match crate::trackball::profile_entries(t) {
                    Ok(mut e) => entries.append(&mut e),
                    Err(e) => tracing::warn!("profiles: {name}: trackball: {e}; left out"),
                }
            }
            entries.sort_by_key(|e| e[0]); // HashMap order is random; keep pushes repeatable
            if entries.len() > 255 {
                tracing::warn!("profiles: {name}: more than 255 entries; skipped");
                continue;
            }
            profiles.push(Profile {
                label: label(spec.label.as_deref().unwrap_or(name)),
                name: name.clone(),
                matches,
                colour,
                entries,
            });
        }
        Ok(Profiles { profiles })
    }

    // A domain match beats an app match, so a site gets its own profile inside the browser
    pub fn resolve(&self, focus: &Focus) -> Option<&Profile> {
        let by_domain = focus.domain.as_ref().and_then(|d| {
            let d = d.to_lowercase();
            self.profiles.iter().find(|p| p.matches.iter().any(|m| matches!(m, Match::Domain(x) if *x == d)))
        });
        by_domain.or_else(|| {
            self.profiles.iter().find(|p| {
                p.matches.iter().any(|m| match m {
                    Match::BundleId(b) => focus.bundle_id.as_deref() == Some(b.as_str()),
                    Match::Name(n) => focus.name.as_deref() == Some(n.as_str()),
                    Match::Domain(_) => false,
                })
            })
        })
    }
}

fn packet(subtype: u8, generation: u16, payload: &[u8]) -> Vec<u8> {
    let mut p = vec![0u8; 32];
    p[0..2].copy_from_slice(&SOURCE_ID);
    p[2] = PROFILE_TYPE;
    p[3] = subtype;
    p[4..6].copy_from_slice(&generation.to_be_bytes());
    p[6..6 + payload.len()].copy_from_slice(payload);
    p
}

// begin, entries (3 per packet), commit. No profile is the empty one, which turns the keyboard's _APP layer off
pub fn packets(profile: Option<&Profile>, generation: u16) -> Vec<Vec<u8>> {
    let (label, colour, entries) = match profile {
        Some(p) => (p.label.as_str(), p.colour, p.entries.as_slice()),
        None => ("", NO_COLOUR, &[][..]),
    };
    let count = entries.len() as u8;
    let mut begin = vec![PROTOCOL_VERSION, count, colour.0, colour.1, 0, 0];
    let mut label_bytes = [0u8; LABEL_LEN];
    label_bytes[..label.len()].copy_from_slice(label.as_bytes());
    begin.extend_from_slice(&label_bytes);

    let mut out = vec![packet(SUBTYPE_BEGIN, generation, &begin)];
    for (i, chunk) in entries.chunks(ENTRIES_PER_PACKET).enumerate() {
        let mut payload = vec![(i * ENTRIES_PER_PACKET) as u8, chunk.len() as u8];
        chunk.iter().for_each(|e| payload.extend_from_slice(e));
        out.push(packet(SUBTYPE_ENTRIES, generation, &payload));
    }
    out.push(packet(SUBTYPE_COMMIT, generation, &[count]));
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn load(json: &str) -> Profiles {
        let dir = std::env::temp_dir().join(format!("qmk-hid-host-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(format!("{}.json", json.len()));
        std::fs::write(&path, json).unwrap();
        Profiles::load(&path, &CustomKeycodes::new()).unwrap()
    }

    #[test]
    fn animations_are_a_table_then_each_slots_and_the_profiles_own() {
        let dir = std::env::temp_dir().join(format!("qmk-hid-host-anim-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("profiles.json");
        std::fs::write(&path, r#"{"version": 1, "profiles": {"Code": {"match": [{"bundleId": "x"}],
            "animation": {"preset": "breathe", "targets": ["fin", "wled"]},
            "slots": {"L_DPAD_UP": {"anim": "breathe"}, "R_R1_C1": {"keycode": "KC_A", "anim": {"preset": "breathe", "period": 900}},
                      "L_RING": {"led": "RED", "anim": "breathe", "turn": "meter"}, "R_TOP_UPPER": {"anim": "breathe"},
                      "PEDAL_R_TOE": {"anim": "breathe"}}}}}"#).unwrap();
        let presets = serde_json::json!({"breathe": {"effect": "breathe"}}).as_object().unwrap().clone();
        let p = Profiles::load_with(&path, &CustomKeycodes::new(), &presets).unwrap();
        let e = &p.profiles[0].entries;
        let table: Vec<_> = e.iter().filter(|e| e[0] == 0xFA).collect();
        assert_eq!(table.len(), 4, "two animations, two entries each: {e:?}");
        assert!(table.contains(&&[0xFA, 2, 0, 1, 60, 0, 0x0B, 0xB8]), "breathe: effect 1, depth 60, 3000 ms");
        assert!(table.contains(&&[0xFA, 2, 1, 1, 60, 0, 0x03, 0x84]), "the tuned one, 900 ms");
        assert!(e.contains(&[61, 4, 0, 0, 0, 0, 0, 0]), "L_DPAD_UP, only an animation");
        assert!(!e.iter().any(|e| e[0] == 61 && e[1] == 1), "and no keycode entry for it");
        assert!(e.contains(&[0xFB, 4, 0, 2 | 4, 0, 0, 0, 0]), "the profile's own, fin and wled");
        assert!(e.iter().any(|e| e[1] == 4 && e[2] == 1), "R_R1_C1's tuned one");
        assert!(e.contains(&[0xF2, 4, 0, 0, 0, 0, 0, 0]), "L_RING's still colour breathes");
        assert!(e.contains(&[0xF2, 5, 2, 0, 0, 0, 0, 0]), "L_RING's turn is the meter");
        assert!(e.contains(&[0xF4, 4, 0, 0, 0, 0, 0, 0]), "R_TOP_UPPER, only an animation");
        assert!(e.contains(&[0xE5, 4, 0, 0, 0, 0, 0, 0]), "PEDAL_R_TOE, the pedals' (1.6.0)");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_profiles_trackball_is_type_6_on_slot_0xfc() {
        let p = load(r#"{"version": 1, "profiles": {"Figma": {"match": [{"bundleId": "f"}],
            "trackball": {"right": {"mode": "scroll", "divisor": 4}, "automouse": {"on": false}}}}}"#);
        assert_eq!(
            p.profiles[0].entries,
            vec![[0xFC, 6, 0, 0, 0, 1, 0, 0], [0xFC, 6, 0, 2, 0, 4, 0, 0], [0xFC, 6, 2, 0, 0, 0, 0, 0]]
        );
        // a bad one is left out, the rest of the profile kept
        let p = load(r#"{"version": 1, "profiles": {"Figma": {"match": [{"bundleId": "f"}], "label": "FIG",
            "trackball": {"right": {"cpi": 50}}}}}"#);
        assert!(p.profiles[0].entries.is_empty());
    }

    #[test]
    fn haptics_are_type_7_on_keys_encoder_turns_and_slot_0xfd() {
        let p = load(r#"{"version": 1, "profiles": {"Figma": {"match": [{"bundleId": "f"}],
            "haptic": {"keys": "SOFT_BUMP_60", "when": "release"},
            "slots": {"L_R1_C1": {"haptic": "OFF"}, "R_R1_C1": {"keycode": "KC_A", "haptic": {"when": "both"}},
                      "L_RING": {"cwHaptic": "SHARP_TICK_1_100"}, "R_RING": {"ccw": "KC_VOLD", "ccwHaptic": "___t___"}}}}}"#);
        let e = &p.profiles[0].entries;
        let soft = crate::haptics::effect_number("SOFT_BUMP_60").unwrap() as u8;
        let tick = crate::haptics::effect_number("SHARP_TICK_1_100").unwrap() as u8;
        let l = key_slot("L_R1_C1").unwrap();
        let r = key_slot("R_R1_C1").unwrap();
        assert!(e.contains(&[l, 7, 0, 0xFF, 0, 0, 0, 0]), "a key off: {e:?}");
        assert!(e.contains(&[r, 7, 0xFF, 1, 0, 0, 0, 0]), "only a when");
        assert!(e.contains(&[0x90 + 2 * 2 + 1, 7, tick, 0xFF, 0, 0, 0, 0]), "L_RING's cw turn");
        assert!(!e.iter().any(|x| x[0] == 0x90 + 2 * 5 && x[1] == 7), "a transparent turn sends nothing");
        assert!(e.contains(&[0xFD, 7, 3, soft, 0, 0, 0, 0]) && e.contains(&[0xFD, 7, 4, 2, 0, 0, 0, 0]), "the profile's keys and when");
        assert_eq!(e.iter().filter(|x| x[0] == 0xFD).count(), 2, "only the fields it sets");
        // a key slot with only a haptic keeps its base function: no keycode entry
        assert!(!e.iter().any(|x| x[0] == l && x[1] == 1));
        // a bad one is left out, the rest kept
        let p = load(r#"{"version": 1, "profiles": {"Figma": {"match": [{"bundleId": "f"}],
            "slots": {"L_R1_C1": {"haptic": "NOT_AN_EFFECT"}, "L_R1_C2": {"keycode": "KC_B"}}}}}"#);
        assert_eq!(p.profiles[0].entries.len(), 1);
    }

    #[test]
    fn keycodes() {
        let none = CustomKeycodes::new();
        assert_eq!(keycode("KC_A", &none), Ok(0x0004));
        assert_eq!(keycode("LGUI(LALT(KC_LSFT))", &none), Ok(0x0CE1));
        assert_eq!(keycode("LGUI(KC_TILD)", &none), Ok(0x0A35));
        assert_eq!(keycode("0x0835", &none), Ok(0x0835));
        assert!(keycode("ALT_TAB", &none).is_err());
        assert!(keycode("XYZ(KC_A)", &none).is_err());
        let custom = CustomKeycodes::from([("ALT_TAB".to_string(), 0x7E42)]);
        assert_eq!(keycode("ALT_TAB", &custom), Ok(0x7E42));
        assert_eq!(keycode("LSFT(ALT_TAB)", &custom), Ok(0x7E42 | 0x0200));
    }

    // values from quantum/keycodes.h and quantum_keycodes.h
    #[test]
    fn all_qmk_keycodes() {
        let none = CustomKeycodes::new();
        assert_eq!(keycode("QK_BOOT", &none), Ok(0x7C00));
        assert_eq!(keycode("RM_TOGG", &none), Ok(0x7842));
        assert_eq!(keycode("OS_LCTL", &none), Ok(0x52A1));
        assert_eq!(keycode("MO(3)", &none), Ok(0x5223));
        assert_eq!(keycode("TG(0x1F)", &none), Ok(0x527F));
        assert_eq!(keycode("LT(2, KC_SPC)", &none), Ok(0x422C));
        assert_eq!(keycode("MT(MOD_LCTL | MOD_LSFT, KC_A)", &none), Ok(0x2304));
        assert_eq!(keycode("LCTL_T(KC_ESC)", &none), Ok(0x2129));
        assert_eq!(keycode("OSM(MOD_RGUI)", &none), Ok(0x52B8));
        assert_eq!(keycode("LM(1, MOD_LALT)", &none), Ok(0x5024));
        assert_eq!(keycode("LCS_T(KC_A)", &none), keycode("MT(MOD_LCTL | MOD_LSFT, KC_A)", &none));
        assert!(keycode("LT(1, KC_TILD)", &none).is_err());
        assert!(keycode("LT(16, KC_A)", &none).is_err());
        assert!(keycode("MO(1, 2)", &none).is_err());
        assert!(keycode("OSM(MOD_XYZ)", &none).is_err());
    }

    // the same bytes as claude-tools/app-profile-push.swift --dry-run in the firmware, which the keyboard accepted
    #[test]
    fn packets_match_the_firmware_format() {
        let profiles = load(
            r#"{"version": 1, "profiles": {"VS Code": {"match": [{"bundleId": "com.microsoft.VSCode"}], "label": "VSCODE",
            "colour": "PURPLE", "slots": {"L_DPAD_LEFT": {"keycode": "LGUI(LALT(KC_LSFT))", "led": "PURPLE"},
            "L_DPAD_UP": {"keycode": "KC_TILD"}, "R_TOP_UPPER": {"cw": "KC_VOLU"}, "L_DPAD_DOWN": {"led": "CYAN"}}}}}"#,
        );
        let focus = Focus { bundle_id: Some("com.microsoft.VSCode".into()), ..Default::default() };
        let p = packets(profiles.resolve(&focus), 0xC66A);
        let hex: Vec<String> = p.iter().map(|p| p.iter().map(|b| format!("{b:02x}")).collect::<Vec<_>>().join(" ")).collect();
        assert_eq!(hex.len(), 4);
        assert_eq!(hex[0], "ba ce 0a 01 c6 6a 01 04 bf ff 00 00 56 53 43 4f 44 45 00 00 00 00 00 00 00 00 00 00 00 00 00 00");
        // entries sorted by slot: L_DPAD_LEFT (60), L_DPAD_UP (61), L_DPAD_DOWN (62), R_TOP_UPPER cw (0x99)
        assert_eq!(hex[1], "ba ce 0a 02 c6 6a 00 03 3c 01 0c e1 00 00 bf ff 3d 01 02 35 00 00 ff ff 3e 01 00 01 00 00 80 ff");
        assert_eq!(hex[2], "ba ce 0a 02 c6 6a 03 01 99 01 00 a9 00 00 ff ff 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00");
        assert_eq!(hex[3], "ba ce 0a 03 c6 6a 04 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00");
    }

    // the pedals' firmware (arcpedals_mk2 app_profile.c) reads slots 0xE0-0xE7; their keycodes never come from the
    // keyboard's custom list, whose numbers mean something else on the pedals
    #[test]
    fn pedal_slots() {
        let custom = CustomKeycodes::from([("ALT_TAB".to_string(), 0x7E42)]);
        let spec = |kc: &str| SlotSpec {
            keycode: Some(kc.into()),
            ccw: None,
            cw: None,
            led: Some(ColourSpec::Name("WHITE".into())),
            ccw_led: None,
            cw_led: None,
            label: None,
            anim: None,
            turn: None,
            haptic: None,
            ccw_haptic: None,
            cw_haptic: None,
        };
        assert_eq!(slot_entries("PEDAL_L_TOE", &spec("KC_LGUI"), &custom), Ok(vec![[0xE1, 1, 0x00, 0xE3, 0, 0, 0, 0]]));
        assert_eq!(slot_entries("PEDAL_R_RIGHT", &spec("MS_BTN3"), &custom), Ok(vec![[0xE7, 1, 0x00, 0xD3, 0, 0, 0, 0]]));
        assert!(slot_entries("PEDAL_L_LEFT", &spec("ALT_TAB"), &custom).is_err());
        assert_eq!(slot_entries("L_DPAD_LEFT", &spec("ALT_TAB"), &custom).map(|e| e[0][2..4].to_vec()), Ok(vec![0x7E, 0x42]));
    }

    // an encoder's colours (firmware 5.9.0): each turn's on its direction slot, a turn with only a colour keeping its
    // base function, and the encoder's own on 0xF0 + index
    #[test]
    fn encoder_colours() {
        let none = CustomKeycodes::new();
        let name = |n: &str| Some(ColourSpec::Name(n.into()));
        let spec = SlotSpec { keycode: None, ccw: None, cw: Some("KC_VOLU".into()), led: name("GREEN"), ccw_led: name("RED"), cw_led: name("CYAN"), label: None, anim: None, turn: None, haptic: None, ccw_haptic: None, cw_haptic: None };
        assert_eq!(
            slot_entries("L_RING", &spec, &none),
            Ok(vec![[0x94, 1, 0x00, 0x01, 0, 0, 0, 255], [0x95, 1, 0x00, 0xA9, 0, 0, 128, 255], [0xF2, 1, 0x00, 0x01, 0, 0, 85, 255]])
        );
        let still_only = SlotSpec { keycode: None, ccw: None, cw: None, led: name("WHITE"), ccw_led: None, cw_led: None, label: None, anim: None, turn: None, haptic: None, ccw_haptic: None, cw_haptic: None };
        assert_eq!(slot_entries("R_RING", &still_only, &none), Ok(vec![[0xF5, 1, 0x00, 0x01, 0, 0, 0, 0]]));
        let nothing = SlotSpec { keycode: None, ccw: None, cw: None, led: None, ccw_led: None, cw_led: None, label: None, anim: None, turn: None, haptic: None, ccw_haptic: None, cw_haptic: None };
        assert!(slot_entries("R_RING", &nothing, &none).is_err());
        // a label only names the encoder on the editor's board: nothing to send, and not an error
        let named = SlotSpec { label: Some("volume".into()), ..nothing };
        assert_eq!(slot_entries("R_RING", &named, &none), Ok(vec![]));
        let key_turn = SlotSpec { keycode: Some("KC_A".into()), ccw: None, cw: None, led: None, ccw_led: name("RED"), cw_led: None, label: None, anim: None, turn: None, haptic: None, ccw_haptic: None, cw_haptic: None };
        assert!(slot_entries("L_DPAD_UP", &key_turn, &none).is_err());
    }

    // a wing panel part's colour (firmware 5.29.0): 0xF6 + half * 2 + part, KC_TRNS, only a led
    #[test]
    fn panel_colours() {
        let none = CustomKeycodes::new();
        let name = |n: &str| Some(ColourSpec::Name(n.into()));
        let spec = |keycode: Option<&str>, led| SlotSpec { keycode: keycode.map(|k| k.into()), ccw: None, cw: None, led, ccw_led: None, cw_led: None, label: None, anim: None, turn: None, haptic: None, ccw_haptic: None, cw_haptic: None };
        assert_eq!(slot_entries("L_PANEL_LOGO", &spec(None, name("CYAN")), &none), Ok(vec![[0xF6, 1, 0x00, 0x01, 0, 0, 128, 255]]));
        assert_eq!(slot_entries("R_PANEL_SURROUND", &spec(None, name("CYAN")), &none), Ok(vec![[0xF9, 1, 0x00, 0x01, 0, 0, 128, 255]]));
        assert!(slot_entries("L_PANEL_LOGO", &spec(Some("KC_A"), name("CYAN")), &none).is_err());
        assert!(slot_entries("R_PANEL_LOGO", &spec(None, None), &none).is_err());
    }

    // a key or thumb's colour (firmware 5.10.0) rides on its slot's entry like a dpad's, KC_TRNS when it has no keycode
    #[test]
    fn key_colours() {
        let none = CustomKeycodes::new();
        let colour_only = SlotSpec { keycode: None, ccw: None, cw: None, led: Some(ColourSpec::Name("CYAN".into())), ccw_led: None, cw_led: None, label: None, anim: None, turn: None, haptic: None, ccw_haptic: None, cw_haptic: None };
        // R_R2_C1 is matrix (14, 5), L_THUMB_3 (0, 2)
        assert_eq!(slot_entries("R_R2_C1", &colour_only, &none), Ok(vec![[89, 1, 0x00, 0x01, 0, 0, 128, 255]]));
        assert_eq!(slot_entries("L_THUMB_3", &colour_only, &none), Ok(vec![[2, 1, 0x00, 0x01, 0, 0, 128, 255]]));
        // a custom colour, as the menu-bar app's colour wheel saves it: [hue, sat]
        let custom: SlotSpec = serde_json::from_str(r#"{"led": [21, 200]}"#).unwrap();
        assert_eq!(slot_entries("R_R2_C1", &custom, &none), Ok(vec![[89, 1, 0x00, 0x01, 0, 0, 21, 200]]));
    }

    // every key in keyboard.json's LAYOUT, by name, at its matrix row * 6 + column
    #[test]
    fn key_slot_names() {
        // LAYOUT's matrix positions, in its order (keyboard.json, 2026-12-12)
        let layout: [(u8, u8); 64] = [
            (4, 0), (4, 1), (4, 2), (4, 3), (4, 4), (4, 5), (15, 5), (15, 4), (15, 3), (15, 2), (15, 1), (15, 0),
            (3, 0), (3, 1), (3, 2), (3, 3), (3, 4), (3, 5), (14, 5), (14, 4), (14, 3), (14, 2), (14, 1), (14, 0),
            (2, 0), (2, 1), (2, 2), (2, 3), (2, 4), (2, 5), (13, 5), (13, 4), (13, 3), (13, 2), (13, 1), (13, 0),
            (1, 0), (1, 1), (1, 2), (1, 3), (1, 4), (1, 5), (12, 5), (12, 4), (12, 3), (12, 2), (12, 1), (12, 0),
            (0, 0), (0, 1), (0, 2), (0, 3), (0, 4), (11, 0), (11, 1), (11, 2), (11, 3), (11, 4),
            (9, 4), (8, 4), (7, 4), (18, 3), (19, 3), (20, 3),
        ];
        let mut names = vec![];
        for row in 1..=4 {
            for col in 1..=12 {
                names.push(if col <= 6 { format!("L_R{row}_C{col}") } else { format!("R_R{row}_C{}", col - 6) });
            }
        }
        for side in ["L", "R"] {
            (1..=5).for_each(|n| names.push(format!("{side}_THUMB_{n}")));
        }
        for side in ["L", "R"] {
            (1..=3).for_each(|n| names.push(format!("{side}_PADDLE_{n}")));
        }
        for (name, (row, col)) in names.iter().zip(layout) {
            assert_eq!(key_slot(name), Some(row * 6 + col), "{name}");
        }
        assert_eq!(key_slot("L_DPAD_UP"), Some(61));
        for bad in ["L_R0_C1", "L_R5_C1", "R_R1_C7", "L_THUMB_6", "R_PADDLE_0", "X_R1_C1", "L_R1C1", "L_"] {
            assert_eq!(key_slot(bad), None, "{bad}");
        }
    }

    #[test]
    fn domain_beats_app_and_no_match_is_empty() {
        let profiles = load(
            r#"{"version": 1, "profiles": {
            "Chrome": {"match": [{"bundleId": "com.google.Chrome"}], "colour": "CYAN"},
            "Fusion": {"match": [{"bundleId": "com.autodesk.fusion360"}, {"domain": "cad.onshape.com"}]}}}"#,
        );
        let chrome = Focus { bundle_id: Some("com.google.Chrome".into()), ..Default::default() };
        assert_eq!(profiles.resolve(&chrome).unwrap().name, "Chrome");
        let onshape = Focus { domain: Some("cad.onshape.com".into()), ..chrome.clone() };
        assert_eq!(profiles.resolve(&onshape).unwrap().name, "Fusion");
        assert_eq!(profiles.resolve(&onshape).unwrap().label, "Fusion");
        let other = Focus { bundle_id: Some("com.apple.finder".into()), ..Default::default() };
        assert!(profiles.resolve(&other).is_none());
        let empty = packets(None, 1);
        assert_eq!(empty.len(), 2);
        assert_eq!(&empty[0][6..10], &[1, 0, 255, 255]);
    }
}

#[cfg(test)]
mod dist_tests {
    use super::*;

    // the profiles install.sh copies for a new install: today's four app layers, every slot valid
    #[test]
    fn dist_profiles_load() {
        let p = Profiles::load(Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/dist/profiles.json")), &CustomKeycodes::new()).unwrap();
        assert_eq!(p.profiles.len(), 4);
        // every slot loaded, none skipped: one each, and Fusion's dpad plus the foot pedals' 8
        assert!(p.profiles.iter().all(|p| p.entries.len() == if p.name == "Fusion" { 9 } else { 1 }));
    }
}

// The device definitions (devices/*.json, the menu-bar app's board and its slot list, `editorSlots`) against this
// file's slot tables, so the three can't drift; and, on a Mac with the firmware repo, against each board's keyboard.json
// (ui-change-proposal.md phase 3b)
#[cfg(test)]
mod device_tests {
    use super::*;
    use serde_json::Value;

    fn definition(text: &str) -> Vec<Value> {
        let doc: Value = serde_json::from_str(text).unwrap();
        assert_eq!(doc["format"], 1);
        doc["parts"].as_array().unwrap().clone()
    }

    fn keyboard_json(board: &str) -> Option<Value> {
        let path = std::env::var_os("HOME").map(std::path::PathBuf::from)?.join(format!("git/qmk_firmware/keyboards/handwired/{board}/keyboard.json"));
        serde_json::from_slice(&std::fs::read(path).ok()?).ok()
    }

    fn int(part: &Value, key: &str) -> Option<usize> { part[key].as_u64().map(|n| n as usize) }

    /// A LAYOUT index's slot name, as key_slot's doc gives the reading order.
    fn layout_name(index: usize) -> String {
        let side = |left: bool| if left { "L" } else { "R" };
        match index {
            0..=47 => {
                let (row, col) = (index / 12 + 1, index % 12 + 1);
                if col <= 6 { format!("L_R{row}_C{col}") } else { format!("R_R{row}_C{}", col - 6) }
            }
            48..=57 => format!("{}_THUMB_{}", side(index < 53), (index - 48) % 5 + 1),
            58..=63 => format!("{}_PADDLE_{}", side(index < 61), (index - 58) % 3 + 1),
            64..=73 => format!("{}_DPAD_{}", side(index < 69), ["UP", "RIGHT", "DOWN", "LEFT", "PRESS"][(index - 64) % 5]),
            _ => panic!("no LAYOUT index {index}"),
        }
    }

    #[test]
    fn keyboard_definition_matches_the_slot_tables() {
        let parts = definition(include_str!("../../devices/arcboard_mk22.json"));
        let layout = keyboard_json("arcboard_mk22").map(|kb| kb["layouts"]["LAYOUT"]["layout"].as_array().unwrap().clone());
        let mut seen = std::collections::BTreeSet::new();
        for part in &parts {
            let slot = part["slot"].as_str().unwrap();
            assert!(seen.insert(slot.to_string()), "{slot} twice");
            let left = part["side"] == "left";
            match part["kind"].as_str().unwrap() {
                kind @ ("key" | "thumb" | "paddle" | "dpad") => {
                    let index = int(part, "layout").unwrap();
                    assert_eq!(slot, layout_name(index), "LAYOUT {index}");
                    assert_eq!(slot.starts_with("L_"), left, "{slot}'s side");
                    let at = key_slot(slot).unwrap_or_else(|| panic!("{slot}: not a host slot"));
                    if let Some(layout) = &layout {
                        let m = &layout[index]["matrix"];
                        assert_eq!(at as u64, m[0].as_u64().unwrap() * 6 + m[1].as_u64().unwrap(), "{slot}: keyboard.json's matrix");
                    }
                    // the keys and thumbs are LEDMAP's first 58, in LAYOUT's order; the paddles have none; the dpads'
                    // are DPADMAP's, counter-clockwise from 12 o'clock, left half first, the press without one
                    let led = int(part, "led");
                    let want = match kind {
                        "key" | "thumb" => Some(index),
                        "paddle" => None,
                        _ => [Some(0), Some(3), Some(2), Some(1), None][(index - 64) % 5].map(|l| l + if left { 0 } else { 4 }),
                    };
                    assert_eq!(led, want, "{slot}'s led");
                    if kind == "dpad" {
                        assert_eq!(part["direction"].as_str().unwrap().to_uppercase(), slot.rsplit('_').next().unwrap(), "{slot}");
                    }
                }
                "wheel" | "ring" => {
                    let encoder = int(part, "encoder").unwrap();
                    assert_eq!(ENCODERS.get(encoder), Some(&slot), "encoder {encoder}");
                    assert_eq!(slot.ends_with("_RING"), part["kind"] == "ring", "{slot}");
                }
                other => panic!("{slot}: kind {other}"),
            }
        }
        // every slot the host knows for the keyboard is on the board
        let host: std::collections::BTreeSet<String> = (0..74).map(layout_name).chain(ENCODERS.iter().map(|e| e.to_string())).collect();
        assert_eq!(seen, host);
        if let Some(layout) = &layout {
            assert_eq!(layout.len(), 74, "keyboard.json's LAYOUT");
        }
    }

    #[test]
    fn pedal_definition_matches_the_slot_tables() {
        let parts = definition(include_str!("../../devices/arcpedals_mk2.json"));
        let kb = keyboard_json("arcpedals_mk2");
        assert_eq!(parts.len(), PEDAL_SLOTS.len());
        for part in &parts {
            let slot = part["slot"].as_str().unwrap();
            let cell = int(part, "cell").unwrap();
            assert_eq!(PEDAL_SLOTS.iter().find(|(n, _)| *n == slot).map(|(_, s)| *s), Some(0xE0 + cell as u8), "{slot}");
            let (foot, pedal) = (cell / 4, cell % 4);
            assert_eq!(part["side"] == "left", foot == 0, "{slot}'s side");
            assert_eq!(int(part, "led"), Some(pedal), "{slot}'s led");
            let kind = ["side", "main", "secondary", "side"][pedal];
            assert_eq!(part["kind"], kind, "{slot}'s kind");
            if let Some(kb) = &kb {
                // LAYOUT is matrix row (the foot) by column (left, toe, ball, right); each half's leds start with its pedals'
                assert_eq!(kb["layouts"]["LAYOUT"]["layout"][cell]["matrix"], serde_json::json!([foot, pedal]), "{slot}");
                let first = if foot == 0 { 0 } else { kb["rgb_matrix"]["split_count"][0].as_u64().unwrap() as usize };
                assert_eq!(kb["rgb_matrix"]["layout"][first + pedal]["matrix"], serde_json::json!([foot, pedal]), "{slot}'s led");
            }
        }
    }
}
