// What to do with each synced file, and how to merge one that changed on both sides. Pure functions, so they're tested
// here without a keyboard. The design is in the firmware's keyboard-files.md ("Host").

use serde_json::{Map, Value};

// what syncing one file should do, from the checksums of this Mac's copy, the keyboard's copy, and the copy both had
// at this Mac's last sync (the base)
#[derive(Debug, PartialEq, Eq)]
pub enum Action {
    Nothing, // neither side has it
    InSync,  // both sides have the same bytes
    Push,    // only this Mac's copy changed (or the keyboard has none)
    Pull,    // only the keyboard's copy changed (or this Mac has none)
    Merge,   // both changed since the base, or there's no base to tell
}

pub fn decide(local: Option<u32>, keyboard: Option<u32>, base: Option<u32>) -> Action {
    match (local, keyboard) {
        (None, None) => Action::Nothing,
        (Some(_), None) => Action::Push,
        (None, Some(_)) => Action::Pull,
        (Some(l), Some(k)) if l == k => Action::InSync,
        (Some(l), Some(_)) if base == Some(l) => Action::Pull,
        (Some(_), Some(k)) if base == Some(k) => Action::Push,
        _ => Action::Merge,
    }
}

// one profile (or top-level key) that changed differently on both sides; the user picks which to keep
#[derive(Debug, Clone, PartialEq)]
pub struct Conflict {
    pub name: String,
    pub local: Option<Value>,    // None: deleted on this Mac
    pub keyboard: Option<Value>, // None: deleted on the other Mac
}

pub struct Merged {
    pub value: Value,
    pub conflicts: Vec<Conflict>, // the merged value holds this Mac's side for these until the user decides
}

// three-way merge of one json object's keys: a key changed on one side takes that side; changed the same way on both is
// fine; changed differently on both is a conflict
pub(crate) fn merge_keys(base: &Map<String, Value>, local: &Map<String, Value>, keyboard: &Map<String, Value>, out: &mut Map<String, Value>, conflicts: &mut Vec<Conflict>) {
    let mut names: Vec<&String> = local.keys().chain(keyboard.keys()).chain(base.keys()).collect();
    names.sort();
    names.dedup();
    for name in names {
        let (b, l, k) = (base.get(name), local.get(name), keyboard.get(name));
        let take = if l == k {
            l
        } else if l == b {
            k
        } else if k == b {
            l
        } else {
            conflicts.push(Conflict { name: name.clone(), local: l.cloned(), keyboard: k.cloned() });
            l
        };
        if let Some(v) = take {
            out.insert(name.clone(), v.clone());
        }
    }
}

fn object(v: &Value) -> Map<String, Value> {
    v.as_object().cloned().unwrap_or_default()
}

// profiles.json: { "version": 1, "profiles": { name: profile } }. Merged per profile; the other top-level keys are
// merged as wholes. A missing base (first sync on this Mac) counts as empty, so profiles only one side has are kept
pub fn merge_profiles(base: Option<&Value>, local: &Value, keyboard: &Value) -> Merged {
    let empty = Value::Object(Map::new());
    let base = base.unwrap_or(&empty);
    let mut conflicts = Vec::new();

    let mut top = Map::new();
    let strip = |v: &Value| {
        let mut m = object(v);
        m.remove("profiles");
        m
    };
    merge_keys(&strip(base), &strip(local), &strip(keyboard), &mut top, &mut conflicts);
    for c in conflicts.iter_mut() {
        c.name = format!("({})", c.name); // a top-level setting, not a profile
    }

    let mut profiles = Map::new();
    let section = |v: &Value| v.get("profiles").map(object).unwrap_or_default();
    merge_keys(&section(base), &section(local), &section(keyboard), &mut profiles, &mut conflicts);
    top.insert("profiles".to_string(), Value::Object(profiles));
    Merged { value: Value::Object(top), conflicts }
}

// applies the user's choices to a merge: for each conflict name, true keeps the keyboard's side
pub fn resolve_profiles(merged: &mut Value, conflicts: &[Conflict], keep_keyboard: &dyn Fn(&str) -> bool) {
    for c in conflicts {
        if !keep_keyboard(&c.name) {
            continue; // the merge already holds this Mac's side
        }
        let (map, key) = match c.name.strip_prefix('(').and_then(|n| n.strip_suffix(')')) {
            Some(top) => (merged.as_object_mut(), top.to_string()),
            None => (merged.get_mut("profiles").and_then(|p| p.as_object_mut()), c.name.clone()),
        };
        if let Some(map) = map {
            match &c.keyboard {
                Some(v) => {
                    map.insert(key, v.clone());
                }
                None => {
                    map.remove(&key);
                }
            }
        }
    }
}

// layers-overlay.json: { "version": 1, "defines": { name: expression }, "cells": { cell: value } }. Merged per cell and
// per define; the other top-level keys as wholes. A conflict is named by its cell ("_NAV.keys.3.4"), "define NAME", or
// "(key)" for a top-level one
pub fn merge_overlay(base: Option<&Value>, local: &Value, keyboard: &Value) -> Merged {
    let empty = Value::Object(Map::new());
    let base = base.unwrap_or(&empty);
    let mut conflicts = Vec::new();
    let strip = |v: &Value| {
        let mut m = object(v);
        m.remove("cells");
        m.remove("defines");
        m
    };
    let mut top = Map::new();
    merge_keys(&strip(base), &strip(local), &strip(keyboard), &mut top, &mut conflicts);
    for c in conflicts.iter_mut() {
        c.name = format!("({})", c.name);
    }
    for (section, prefix) in [("defines", "define "), ("cells", "")] {
        let part = |v: &Value| v.get(section).map(object).unwrap_or_default();
        let (mut out, mut found) = (Map::new(), Vec::new());
        merge_keys(&part(base), &part(local), &part(keyboard), &mut out, &mut found);
        conflicts.extend(found.into_iter().map(|c| Conflict { name: format!("{prefix}{}", c.name), ..c }));
        top.insert(section.to_string(), Value::Object(out));
    }
    Merged { value: Value::Object(top), conflicts }
}

// applies the user's choices to an overlay merge, as resolve_profiles does for profiles
pub fn resolve_overlay(merged: &mut Value, conflicts: &[Conflict], keep_keyboard: &dyn Fn(&str) -> bool) {
    for c in conflicts.iter().filter(|c| keep_keyboard(&c.name)) {
        let (map, key) = if let Some(top) = c.name.strip_prefix('(').and_then(|n| n.strip_suffix(')')) {
            (merged.as_object_mut(), top.to_string())
        } else if let Some(name) = c.name.strip_prefix("define ") {
            (merged.get_mut("defines").and_then(|p| p.as_object_mut()), name.to_string())
        } else {
            (merged.get_mut("cells").and_then(|p| p.as_object_mut()), c.name.clone())
        };
        if let Some(map) = map {
            match &c.keyboard {
                Some(v) => {
                    map.insert(key, v.clone());
                }
                None => {
                    map.remove(&key);
                }
            }
        }
    }
}

// layers.json: merged per cell (layer_file::cells), its other top-level fields (version, homeBase) as wholes. The
// layers are this Mac's list, with any the keyboard's copy has and this Mac's doesn't added after them. A conflict is
// named by its cell ("_NAV.keys.3.4"), or "(key)" for a top-level one. The caller passes the factory file as the base
// when there's none yet, so a first sync only asks about cells both sides changed from the defaults
pub fn merge_layers(base: Option<&Value>, local: &Value, keyboard: &Value) -> Merged {
    use crate::layer_file::{cells, with_cells};
    let empty = Value::Object(Map::new());
    let base = base.unwrap_or(&empty);
    let mut conflicts = Vec::new();
    // the layers and the custom keycodes go by cell (layer_file::cells), the rest as wholes
    let strip = |v: &Value| {
        let mut m = object(v);
        m.remove("layers");
        m.remove(crate::layer_file::KEYCODES);
        m.remove(crate::layer_file::ANIMATIONS);
        m
    };
    let mut top = Map::new();
    merge_keys(&strip(base), &strip(local), &strip(keyboard), &mut top, &mut conflicts);
    for c in conflicts.iter_mut() {
        c.name = format!("({})", c.name);
    }
    let mut layers: Vec<Value> = local.get("layers").and_then(|l| l.as_array()).cloned().unwrap_or_default();
    let name = |l: &Value| l.get("name").and_then(|n| n.as_str()).map(str::to_string);
    for l in keyboard.get("layers").and_then(|l| l.as_array()).into_iter().flatten() {
        if !layers.iter().any(|m| name(m) == name(l)) {
            layers.push(l.clone());
        }
    }
    top.insert("layers".to_string(), Value::Array(layers));
    let as_map = |v: &Value| cells(v).into_iter().collect::<Map<String, Value>>();
    let (mut out, mut found) = (Map::new(), Vec::new());
    merge_keys(&as_map(base), &as_map(local), &as_map(keyboard), &mut out, &mut found);
    conflicts.extend(found);
    let (value, _) = with_cells(&Value::Object(top), &out.into_iter().collect());
    Merged { value, conflicts }
}

// applies the user's choices to a layers.json merge, as resolve_overlay does for the overlay
pub fn resolve_layers(merged: &mut Value, conflicts: &[Conflict], keep_keyboard: &dyn Fn(&str) -> bool) {
    let mut cells = std::collections::BTreeMap::new();
    for c in conflicts.iter().filter(|c| keep_keyboard(&c.name)) {
        if let Some(top) = c.name.strip_prefix('(').and_then(|n| n.strip_suffix(')')) {
            if let Some(map) = merged.as_object_mut() {
                match &c.keyboard {
                    Some(v) => map.insert(top.to_string(), v.clone()),
                    None => map.remove(top),
                };
            }
        } else if let Some(v) = &c.keyboard {
            cells.insert(c.name.clone(), v.clone());
        } else if crate::layer_file::is_named_cell(&c.name) {
            cells.insert(c.name.clone(), Value::Null); // the keyboard's side deleted it
        }
    }
    *merged = crate::layer_file::with_cells(merged, &cells).0;
}

// profiles-history.json: { name: [ { "savedAt": ..., "profile": {...} }, ... ] }, oldest first. Each entry is kept if
// both sides have it, or if it's new on one side; one that the other side removed (Revert to Previous pops it) stays
// gone. Never a conflict. Each list is then sorted by savedAt and cut to the newest `limit`
pub fn merge_history(base: Option<&Value>, local: &Value, keyboard: &Value, limit: usize) -> Value {
    let empty = Value::Object(Map::new());
    let (base, local, keyboard) = (object(base.unwrap_or(&empty)), object(local), object(keyboard));
    let list = |m: &Map<String, Value>, name: &str| -> Vec<Value> { m.get(name).and_then(|v| v.as_array()).cloned().unwrap_or_default() };

    let mut names: Vec<&String> = local.keys().chain(keyboard.keys()).collect();
    names.sort();
    names.dedup();
    let mut out = Map::new();
    for name in names {
        let (b, l, k) = (list(&base, name), list(&local, name), list(&keyboard, name));
        let mut entries: Vec<Value> = Vec::new();
        for e in l.iter().chain(k.iter()) {
            if entries.contains(e) {
                continue;
            }
            let in_both = l.contains(e) && k.contains(e);
            if in_both || !b.contains(e) {
                entries.push(e.clone());
            }
        }
        entries.sort_by(|a, b| a.get("savedAt").and_then(|v| v.as_str()).cmp(&b.get("savedAt").and_then(|v| v.as_str())));
        let start = entries.len().saturating_sub(limit);
        let entries = entries.split_off(start);
        if !entries.is_empty() {
            out.insert(name.clone(), Value::Array(entries));
        }
    }
    Value::Object(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn decisions() {
        assert_eq!(decide(None, None, None), Action::Nothing);
        assert_eq!(decide(Some(1), None, Some(1)), Action::Push);
        assert_eq!(decide(None, Some(1), None), Action::Pull);
        assert_eq!(decide(Some(1), Some(1), Some(0)), Action::InSync);
        assert_eq!(decide(Some(1), Some(2), Some(1)), Action::Pull); // only the keyboard changed
        assert_eq!(decide(Some(2), Some(1), Some(1)), Action::Push); // only this Mac changed
        assert_eq!(decide(Some(2), Some(3), Some(1)), Action::Merge); // both changed
        assert_eq!(decide(Some(2), Some(3), None), Action::Merge); // first sync on this Mac
    }

    fn profiles(pairs: &[(&str, i64)]) -> Value {
        let mut m = Map::new();
        for (n, v) in pairs {
            m.insert(n.to_string(), json!({ "label": v }));
        }
        json!({ "version": 1, "profiles": Value::Object(m) })
    }

    #[test]
    fn profiles_merge_without_conflict() {
        let base = profiles(&[("A", 1), ("B", 1), ("C", 1)]);
        let local = profiles(&[("A", 2), ("B", 1), ("C", 1), ("D", 1)]); // edited A, added D
        let keyboard = profiles(&[("A", 1), ("B", 3)]); // edited B, deleted C
        let m = merge_profiles(Some(&base), &local, &keyboard);
        assert!(m.conflicts.is_empty());
        assert_eq!(m.value, profiles(&[("A", 2), ("B", 3), ("D", 1)]));
    }

    #[test]
    fn profiles_conflict_and_resolve() {
        let base = profiles(&[("A", 1), ("B", 1)]);
        let local = profiles(&[("A", 2), ("B", 1)]);
        let keyboard = profiles(&[("A", 3)]); // A edited differently, B deleted on the other Mac
        let mut m = merge_profiles(Some(&base), &local, &keyboard);
        assert_eq!(m.conflicts.len(), 1);
        assert_eq!(m.conflicts[0].name, "A");
        assert_eq!(m.value, profiles(&[("A", 2)])); // this Mac's side until decided; B's deletion merges cleanly
        resolve_profiles(&mut m.value, &m.conflicts, &|name| name == "A");
        assert_eq!(m.value, profiles(&[("A", 3)]));
    }

    #[test]
    fn profiles_first_sync_keeps_both_sides() {
        let local = profiles(&[("A", 1), ("B", 1)]);
        let keyboard = profiles(&[("B", 2), ("C", 1)]);
        let m = merge_profiles(None, &local, &keyboard);
        assert_eq!(m.conflicts.iter().map(|c| c.name.as_str()).collect::<Vec<_>>(), vec!["B"]);
        assert_eq!(m.value, profiles(&[("A", 1), ("B", 1), ("C", 1)]));
    }

    #[test]
    fn layers_merge_per_cell() {
        // a tiny layer: cells() reads only the cells it has, which is all this needs
        let doc = |a: &str, b: &str, hb: Option<&str>| {
            let mut d = json!({ "version": 1, "layers": [ { "name": "_NAV", "keys": [[a, b]] } ] });
            if let Some(id) = hb {
                d["homeBase"] = json!({ "name": "X", "id": id });
            }
            d
        };
        let base = doc("KC_A", "KC_B", None);
        // each side changed a different cell, and only the keyboard's copy names a home base
        let m = merge_layers(Some(&base), &doc("KC_1", "KC_B", None), &doc("KC_A", "KC_2", Some("k")));
        assert!(m.conflicts.is_empty(), "{:?}", m.conflicts);
        assert_eq!(m.value["layers"][0]["keys"][0], json!(["KC_1", "KC_2"]));
        assert_eq!(m.value["homeBase"]["id"], json!("k"));
        // the same cell changed differently: this Mac's side until the user decides
        let mut m = merge_layers(Some(&base), &doc("KC_1", "KC_B", None), &doc("KC_9", "KC_B", None));
        assert_eq!(m.conflicts.len(), 1);
        assert_eq!(m.conflicts[0].name, "_NAV.keys.0.0");
        assert_eq!(m.value["layers"][0]["keys"][0][0], json!("KC_1"));
        let conflicts = m.conflicts.clone();
        resolve_layers(&mut m.value, &conflicts, &|n| n == "_NAV.keys.0.0");
        assert_eq!(m.value["layers"][0]["keys"][0][0], json!("KC_9"));
    }

    #[test]
    fn layers_merge_per_keycode() {
        let doc = |k: Value| json!({ "version": 1, "layers": [ { "name": "_NAV", "keys": [["KC_A"]] } ], "keycodes": k });
        let a = |key: &str| json!({"kind": "alias", "keycode": key});
        let base = doc(json!({"A": a("KC_1"), "B": a("KC_1")}));
        // this Mac changed A and deleted B; the keyboard added C
        let m = merge_layers(Some(&base), &doc(json!({"A": a("KC_2")})), &doc(json!({"A": a("KC_1"), "B": a("KC_1"), "C": a("KC_3")})));
        assert!(m.conflicts.is_empty(), "{:?}", m.conflicts);
        assert_eq!(m.value["keycodes"], json!({"A": a("KC_2"), "C": a("KC_3")}));
        // this Mac changed A, the keyboard deleted it: a conflict, and keeping the keyboard's side deletes it
        let mut m = merge_layers(Some(&base), &doc(json!({"A": a("KC_2"), "B": a("KC_1")})), &doc(json!({"B": a("KC_1")})));
        assert_eq!(m.conflicts.iter().map(|c| c.name.as_str()).collect::<Vec<_>>(), vec!["keycodes.A"]);
        let conflicts = m.conflicts.clone();
        resolve_layers(&mut m.value, &conflicts, &|_| true);
        assert_eq!(m.value["keycodes"], json!({"B": a("KC_1")}));
    }

    #[test]
    fn overlay_merge_per_cell() {
        let base = json!({ "version": 1, "cells": { "_NAV.keys.0.0": "KC_A", "_NAV.keys.0.1": "KC_B" } });
        let local = json!({ "version": 1, "cells": { "_NAV.keys.0.0": "KC_X", "_NAV.keys.0.1": "KC_B", "_NAV.keys.0.2": "KC_C" } });
        let keyboard = json!({ "version": 1, "cells": { "_NAV.keys.0.0": "KC_Y" }, "defines": { "KC_TAB_R": "LCTL(KC_TAB)" } });
        let mut m = merge_overlay(Some(&base), &local, &keyboard);
        assert_eq!(m.conflicts.iter().map(|c| c.name.as_str()).collect::<Vec<_>>(), vec!["_NAV.keys.0.0"]);
        // 0.1 was removed on the keyboard, 0.2 added here, the define added there
        assert_eq!(m.value, json!({ "version": 1, "defines": { "KC_TAB_R": "LCTL(KC_TAB)" }, "cells": { "_NAV.keys.0.0": "KC_X", "_NAV.keys.0.2": "KC_C" } }));
        resolve_overlay(&mut m.value, &m.conflicts, &|_| true);
        assert_eq!(m.value["cells"]["_NAV.keys.0.0"], json!("KC_Y"));
    }

    fn entry(at: &str) -> Value {
        json!({ "savedAt": at, "profile": { "label": at } })
    }

    #[test]
    fn history_merge() {
        let base = json!({ "A": [entry("1"), entry("2")] });
        let local = json!({ "A": [entry("1")] }); // reverted: popped 2
        let keyboard = json!({ "A": [entry("1"), entry("2"), entry("3")], "B": [entry("4")] }); // added 3, and B
        let m = merge_history(Some(&base), &local, &keyboard, 5);
        assert_eq!(m, json!({ "A": [entry("1"), entry("3")], "B": [entry("4")] }));
    }

    #[test]
    fn history_limit() {
        let local = json!({ "A": [entry("1"), entry("2"), entry("3")] });
        let keyboard = json!({ "A": [entry("4"), entry("5"), entry("6")] });
        let m = merge_history(None, &local, &keyboard, 5);
        assert_eq!(m, json!({ "A": [entry("2"), entry("3"), entry("4"), entry("5"), entry("6")] }));
    }
}
