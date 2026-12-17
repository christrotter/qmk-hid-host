# Board view overhaul: realistic 8-bit, pedals first class, swappable devices

Status: phases 0-4 built and checked by the user, 2026-12-17 (phase 2b, the pedals' layers, in the pedals' `layers-on-pedals.md`). Phase 5 waits for a device that needs it. Proposed 2026-12-16; the sections below are the design as it was decided, with what was built under each phase.

What this changes: the Keyboard tab's board (`macos/LayerBoardView.swift`, used both for a base layer and as an app profile's Board view) and the pedals under it (`macos/BoardView.swift`).

## Where it stands

I compared a photo of the right half and an annotated photo of an mk2 pedal against today's board, rendered offscreen (8-bit, dark).

### Keyboard: the photo against today's board

| On the real board | Today's board | Gap |
|---|---|---|
| One grey shell, shaped like a guitar body, holding the keywell, screen, fins, top encoders and ring | Only the keywell's outline is drawn. The screen, encoders and ring float in empty space | Big: it doesn't read as the board |
| Four indicator fins, lit in the layer colour, top inner corner | Not drawn | The most visible lit part is missing |
| Screen 182 x 230, between the fins and the dpad | Enlarged to 276 x 322 and moved up over the fins, drawn as the firmware's `ui.c` draws it | You want it blacked out. That frees the space and lets it go back to true size |
| Black caps with white legends. Each key's LED shows as a short coloured bar along the top edge of the cap | The LED colour fills the whole key. A key with no LED is hollow | The look is inverted: the board shows the caps' colour, but on the real board it's the LED bars that are coloured |
| Ring and top encoders: translucent, glowing in their own LED colour (orange ring, green wheels) | Outlines and labels only. `encoderLeds` own colours aren't shown | Not shown, though the data is already there |
| Dpad: one round cap sitting on the trackball, four lit arrows on it | Five separate round buttons in a cross over a dashed circle | Close, but not the real part |
| Thumb keys: mixed sizes and angles | All one size, on purpose (`BoardGeometry` comment) | Small |
| Paddles: three small bars at the keywell's bottom edge, under the palm rest | Three pills | Fine as is |
| Palm rest (large, black) and the side wing box | Not drawn | Draw both in full, cut off by the panel's edges: the panel zooms in on the part of the board that matters |

### Pedals: the photo against today's view

The mk2 pedals (`arcpedals_mk2`) have, per foot:

- 4 pedals. The matrix order is left, toe, ball, right, slots `PEDAL_L_*` / `PEDAL_R_*`, `0xE0`-`0xE7`.
- 8 LEDs: one under each pedal, then 4 indicators (the layer LEDs on the rails' corner posts).
- The photo is the right foot. The main button is TOE, the secondary BALL, and the side buttons are LEFT and RIGHT.
- The right foot's trackball and 24-LED ring were an early prototype and are no longer used, so they aren't drawn. The firmware and readme still describe them.

Today they're two little four-square crosses (TOE / L / R / BALL) tucked under the keyboard. They show no indicators, the shape is nothing like the real pedal, and they appear only in an app profile.

## Goals

1. Realistic and accurate, still 8-bit: the true geometry, drawn on a pixel grid in the look's palette.
2. Black out the screens.
3. The pedals become a panel of their own, drawn as faithfully as the keyboard.
4. Two panels: the keyboard on top and the pedals underneath, each a separate device.
5. Devices can be swapped: mk22 now, mk23 later, and mk2, mk3 or mk4 pedals, picked from a list in config. Picking is the later phase.

## Design decisions to make

### A. How "8-bit" is drawn

**Recommendation: real geometry on a pixel grid.** Draw each part's true shape into a low-resolution bitmap, about 1 art pixel per 2 mm. The bitmap gets the look's palette plus the LED colours, with antialiasing off. It is then scaled up nearest-neighbour. Labels are drawn on top at full resolution in VT323, so they stay legible. The look comes from the pixels, not from simplified shapes, which keeps it accurate. In the System look the same paths are drawn smooth.

The alternative is hand-drawn sprites per part. That's more charm and much more work per device, and it fights the "swap the board" goal.

### B. Keycaps

Draw the caps dark, with the key's LED colour as a bar along the top edge, as on the real board. The legend goes in the look's text colour. An unlit key gets no bar.

A profile's "set by this profile" state needs its own mark, since a full colour fill would now mean nothing. Options:

- a corner notch in the accent colour;
- the legend in the accent colour (and faint when the key isn't set, as today).

**Decided (2026-12-17): A**, dark caps with an LED bar. B, today's full fill, was the alternative in the mockups.

### C. The screens

The screens go to their true size and position, as black glass with the bezel outline and nothing on them. The layer's or profile's name moves to the keyboard panel's title bar ("mk22 · QWERTY" / "mk22 · APP: Chrome"). That's where the name of whatever is being edited belongs anyway.

`drawScreen` stays in git history if we ever want the live screen back.

### D. Device definitions (the "swappable" part)

Each device gets a definition file holding everything the board view and the slot tables need. Today that information is spread over four places:

- `BoardGeometry` (geometry);
- `buildParts` (index maths);
- `editorSlots` in `macos/Profiles.swift` (slot names);
- `key_slot`, `ENCODERS` and `PEDAL_SLOTS` in `src/profiles/mod.rs` (slot ids).

```jsonc
// devices/arcboard_mk22.json (sketch)
{
  "id": "arcboard_mk22", "name": "ArcBoard mk22", "kind": "keyboard",
  "units": "render-px", "mirror": "left",          // define the right half, the left is its mirror
  "halves": [{ "side": "right", "outline": [[560,150], ...] }],
  "parts": [
    { "kind": "key", "layout": 6, "led": 6, "slot": "R_R1_C1", "at": [577,262], "size": [98,98] },
    { "kind": "thumb", "layout": 53, "led": 53, "slot": "R_THUMB_1", "at": [700,768], "size": [82,128], "rot": -12 },
    { "kind": "paddle", "layout": 61, "slot": "R_PADDLE_1", ... },
    { "kind": "dpad", "layout": [69,73], "leds": [4,7,6,5], ... },
    { "kind": "wheel", "encoder": 3, "slot": "R_TOP_LOWER", ... },
    { "kind": "ring", "encoder": 5, "slot": "R_RING", "arc": [36,228], "radii": [267,325] },
    { "kind": "screen", "rect": [303,350,182,230] },          // decoration: drawn, not clickable
    { "kind": "fins", "count": 4, "led": "layer", ... },       // lit in the layer colour
    { "kind": "trackball", ... }, { "kind": "shell", ... }
  ]
}
```

```jsonc
// devices/arcpedals_mk2.json (sketch)
{
  "id": "arcpedals_mk2", "name": "ArcPedals mk2", "kind": "pedals",
  "halves": [{ "side": "left" }, { "side": "right", "extra": ["trackball", "ring24"] }],
  "parts": [
    { "kind": "pedal", "role": "main",      "slot": "PEDAL_R_TOE",   "led": 1, ... },
    { "kind": "pedal", "role": "secondary", "slot": "PEDAL_R_BALL",  "led": 2, ... },
    { "kind": "side",  "slot": "PEDAL_R_LEFT",  "led": 0, ... },
    { "kind": "side",  "slot": "PEDAL_R_RIGHT", "led": 3, ... },
    { "kind": "indicator", "leds": [4,5,6,7], "colour": "layer-or-profile" }, ...
  ]
}
```

- **Where they live:** a `devices/` folder in this repo, copied into the app bundle by `install.sh`. A copy in the config folder overrides the bundled one, so a new board can be tried without a rebuild. A test checks each file's `layout` and `led` indexes against that board's `keyboard.json` in the firmware repo, as `key_slot` is tested today.
- **Later, optional:** the keyboard carries its own definition on its SPI flash, pulled like `layers-factory.json`, so plugging in an mk23 brings its drawing with it. The pedals have no file system, so they'd stay bundled.
- **One renderer:** `DeviceBoardView` draws any definition and replaces both `LayerBoardView`'s drawing and `BoardView`. Hit testing, focus (`BoardFocus.swift`), popovers and accessibility move over unchanged, keyed by `slot` / `BoardTarget` as now.

### E. Picking the devices

- **Settings:** "Keyboard: ArcBoard mk22 ▾" and "Pedals: ArcPedals mk2 ▾ / None", listing the definitions found.
- **Detection:** the default comes from what's plugged in. Each device answers `_IDENT`. Adding a model id to the reply, or matching on the USB product string the host already logs as `<name>: connected`, picks the definition automatically. The setting then only overrides it. I recommend the USB product string first: no firmware change.
- **Profiles across a swap:** a profile keeps slots its device doesn't have. The editor lists them as "not on this device" instead of dropping them, so moving back to mk2 pedals loses nothing.

## Mockups (2026-12-16)

These are offscreen renders made with the app's own `BoardGeometry`, the real QWERTY layer from `layers.json` and the firmware's colour names. Everything except the labels is drawn on a pixel grid (1 art pixel = 6 render pixels, about 1 mm) and scaled up 3x without smoothing.

The pedal panel uses the pedals' `_SCROLL` layer from their readme, in made-up LED colours, since the app has no pedal keymap yet.

Style A is kept as the reference for phases 1 and 2: `docs/board/mockups/style-a-8bit-dark.png` and `style-a-8bit-light.png`. The B mockups weren't kept.

What the mockups already show:

- **Ring LEDs:** the ring and wheels show a layer's own encoder LED. A ring left `___t___` falls back to `config.h`'s colour. Orange is assumed here, so this needs reading from `config.h`.
- **Fins:** they take `LAYER_QWERTY_COLOUR`, which is `BACKGROUND_SILVER`, so they come out near-white on QWERTY, as on the board.
- **Dpad:** there's no room for its direction labels on the round cap. They'd go in the tooltip and popover, with the lit arrows on the cap.
- **Top encoder labels:** they sit over the blacked-out screen, the one free dark area next to the encoders.

## Phases

Each phase ends in a working app, checked by an offscreen render (below) and by you on screen.

### Phase 0: groundwork (app only, no visible change)

**Status: done 2026-12-17.** `./pipeline.sh render [baseline]` builds `tools/render-board`, renders 16 images (base QWERTY, base NAV over QWERTY, an app profile, and the pedals; System and 8-bit, light and dark) from fixtures in `tools/render-board/fixtures` and a fixed clock, and compares them with the baseline pixel for pixel. Two renders of the same code match. A changed image is reported with its pixel count and a diff image.

It's a separate tool built from `macos/*.swift`, not a `--render-board` flag in the app as planned below: it renders the working tree without a deploy. The app's one change is `LayerBoardView.now`, the slave screen's clock, which the tool fixes. The plan is also in the firmware's `menu-bar-app-redesign.md`.

What was planned:


- An offscreen render check, `--render-board <out-dir>` in `macos/main.swift`. It draws the board (a base layer, an app profile, each look, light and dark) to PNGs. Add `pipeline.sh render`, so every later phase can be compared before and after without taking your screen. I've already prototyped this outside the repo to get today's render.
- Write this plan into the firmware's `menu-bar-app-redesign.md` as its next step, and add the ideas to `improvements.md`.

### Phase 1: the keyboard, realistic 8-bit (app only)

Each item is a separate change, rendered and checked in turn:

1. Black out the screens at true size. The layer or profile name goes to the panel's title bar. **Done 2026-12-17:** black glass at 182 x 230, (303, 350), and a title bar in `LayerBoardView` ("ARCBOARD MK22 · QWERTY", "· APP: CHROME"), 64 render px tall, so the board is 6% taller. The `ui.c` screen drawing and the `LayerBoardView.now` clock hook are gone. The lower top encoder overlaps the glass by about 16 render px. `BoardGeometry`'s top encoders sit left of the render, to be fixed with the shell (step 2).
2. The shell outline: one body per half, taken from the render, around the keywell, fins, encoders, screen and ring. **Done 2026-12-17:** neck, surround and housing drawn as one body, with the keywell and the ring's bowl darker, and the palm rest and wing under it. Each half is clipped to its own extent, which grew to x 92-1380, y 32-1172. The photo can't be used as a ruler for the left side: the keywell is tented, so its scale in the photo doesn't carry over to the flat parts (the fins come out about 100 px off). The shell's shape follows the photo round the render's parts. The top encoders stay where they were: at their true x (+25) they cover the inner key column, which they stand above on the board.
3. The fins, lit in the layer colour (the APP layer: the profile's colour). **Done 2026-12-17:** the front fin, nearest the screen, is the layer fin. The other three light only for a held shift, cmd or the automouse (`set_indicator_fins`), so they're drawn unlit. App mode takes the profile's colour (`layerColour`), white without one. Away from home base, `layer-names.json` has no layer colours yet (an idea in the shared list), so the fin is white there.
4. Keycaps: dark caps, LED bars and the profile mark (decision B), compared side by side before it's settled. **Done 2026-12-17 (style A):** keys, thumbs and paddles are dark caps with a top face. The LED shows as a bar along the top edge with a glow (the paddles have no LED), and the legend sits under the bar. An app profile's slot that it sets gets an accent notch in the top corner and a bright legend. The rest have faint legends, as do base-layer transparent keys. A light look's accent and highlight are near-black, so on caps the notch, the hover outline and the changed dot use the accent in dark appearances and `Theme.overridden` in light ones. The dpad and the encoders keep their fills until steps 5 and 6.
5. The encoders lit in their own colour: the ring as a glowing arc, the wheels as lit cylinders. **Done 2026-12-17:** each encoder's still colour is found as `encoder_leds.c` finds it: the layer's own, `___t___` on down to the bottom layer, `___b___` or nothing set on any layer gives the keymap `config.h`'s `LEFT_RING_COLOUR` and so on, and `___o___` is off (drawn as a dark cap). In app mode it's the profile's colour if it sets one, else the bottom layer's. `LedColours(repo:)` now reads the keymap's `config.h` for these defines (only defines, never editor colour names; no name clashes with the other headers). Away from home base `layer-names.json` lacks them, so an encoder with nothing set shows unlit there. The wheels have darker knurling bands. An app profile's set encoder is outlined in the cap accent.
6. The dpad as one cap on the trackball, with its four LED arrows. **Done 2026-12-17:** a dark round cap (radius 76 render px) on a silver trackball. Each direction is a quarter wedge of the cap, so the five parts, their clicks, keyboard focus and popovers stay. Each direction shows its DPADMAP LED as an arrow pointing its way, faint without one. The press is a raised centre button. There's no room for labels, so what each direction does is in the tooltip. An app profile's set direction is outlined in the cap accent. The old filled-part drawing is gone, now every kind has its own.
7. True thumb sizes. **Done 2026-12-17:** every thumb cap is 1.5U (the firmware readme: FKcaps XDA, thumbs 1.5U), so 98 x 153 render px, the keys' width by one and a half of their length (was 82 x 128). At that size thumb 1 overlaps thumb 2 by about 30 px, as on the board, where it's tiered in front. So the thumbs are added last-first, which draws thumb 1 on top and finds it first on a click. Keyboard focus order follows `editorSlots`, so it doesn't change.
8. The pixel grid (decision A). It's last, so items 1-7 can be judged without it. **Done 2026-12-17:** in an 8-bit look `LayerBoardView.draw` draws everything but the text into a bitmap of one pixel per 6 render px (about 1 mm), without antialiasing. Its cell is rounded to whole screen pixels so every block is the same size. The bitmap is scaled up without smoothing. The text (`drawText`, the title bar, the ring labels) is recorded with its transform as it's drawn and replayed sharp over the bitmap. The System look draws smooth, unchanged pixel for pixel. The pedals (`BoardView`) are phase 2's.

**Phase 1 done 2026-12-17** (commits `8cff2c9` to the pixel grid's).

Geometry stays in `BoardGeometry` for now. Re-measure against the render (`docs/board/mk22-right-top-view.png`) for the shell and the fins.

### Phase 2: pedals first class (app only)

- Two panels: the keyboard on top, the pedals underneath. Each has a title bar (device name and what's shown) and sizes to its own aspect ratio, and the window splits the height between them.
- The mk2 pedals drawn from the photo, per foot:
  - the base plate and heel cup;
  - the main and secondary buttons;
  - the two side buttons on the rails;
  - the four indicator LEDs on the rail corners;
  - on the right foot, the trackball and its 24-LED ring.
- The pedals use the same pixel renderer, so they match the keyboard.
- In an app profile: every pedal clickable as today, with its LED bar, the indicators and the ring in the profile's colour.
- In a base layer: shown read-only until phase 2b (now editable, below).
- Add a top-down render or photo of each foot to `docs/board/` to measure from. The annotated right-foot photo is the start.

**Step 1 done 2026-12-17:** the shared parts moved out of `LayerBoardView` into `PixelBoardView` (the pixel grid, the text over it, the caps, led bars, notches, legends, the title bar, the shell colours); the keyboard's render is pixel for pixel the same.

**Step 2 done 2026-12-17:** `PedalBoardView` replaces `BoardView`: the mk2 from `PedalGeometry` (the annotated photo's pixels, as measured for the mockups), each foot cut off below the posts, under the keyboard at 0.6 of its width in the profile editor and on the base layer page. App mode: the profile's slots, its leds, the indicators in its colour, the title bar as the keyboard's. Base layer: the pedals' `_SCROLL` (labels from `editorSlots`, leds from `keymap.c`'s ledmap, indicators SPRINGGREEN), read only, whatever keyboard layer is shown; selectable as in app mode (hover, Tab, arrows), a click or Return opens a popover with what it does and its led (the user's fix, 2026-12-17). The renders add `pedals-base-*`. The trackball and ring are left out (retired). Not done: the photo isn't in `docs/board/` (it was pasted into the conversation, never saved); save it there for re-measuring.

**Step 3 done 2026-12-17:** the same grid on both panels: `PixelBoardView.artPixel` is per view, and the pedals' is the photo's pixels that make the keyboard's grid on screen (7.4, from `widthShare` and the two render widths). The render tool draws at 1x, where both already rounded to 3 points, so its images don't change; on a 2x screen the pedals' grid went from 3 to 4 screen pixels, the keyboard's.

### Phase 2b: pedal base layers (pedal firmware, host, app)

Base layers edit the pedals too, which needs the pedals to run their layers from a JSON file instead of `keymap.c`, as the mk22 did in 5.18.0 (`layers-on-keyboard.md`).

The pedals have no host-visible file storage today: `_IDENT` lists no `files` feature. So the first question is how a layer file reaches them. There are two ways:

- (a) A small `_LAYERS`-style packet set that writes a compiled `layers.bin` into the RP2040's flash.
- (b) The keyboard, which already syncs files, forwards them. That would tie the pedals to the mk22.

**Decided (2026-12-17): (a)**, the pedals' own way. The steps:

1. A `layers.json` for the pedals in their keymap folder, generated from `keymap.c` the way `gen-layers.py` does it for the mk22.
2. The pedals take a compiled layer file over raw HID, check it and keep it in flash, with the compiled layers as the fallback.
3. The host builds and sends it, as `layers_task` does for the keyboard, and reports it in `layers-status.json` per device.
4. The app edits pedal cells in the pedal panel, through the same popovers as the keyboard's.

This is a firmware design first: it gets its own doc in the pedals' folder before any code.

**Design written 2026-12-17:** the pedals' `layers-on-pedals.md`. The user's answers: the pedals' layers become the keyboard's (as app profiles are shared), a `pedals` part on each layer of the keyboard's `layers.json`, the pedals following the keyboard's layer state (a new `_LAYER_STATE` from the mk22, relayed); the host compiles the pedal cells into an EEPROM block (QMK's user datablock) sent over a new `_PEDAL_LAYERS` (`0x13`), `_IDENT` byte 14; the indicators the layer's colour; home base writes the repo's file (the same file); safe start the USB foot's right pedal. Then: layer keys on a pedal change the keyboard's layer (the cycle goes), the automouse stays keyboard-only (the pedals' `_MOUSE` dropped), one generator. No open questions.

**Phase 1 of the design built 2026-12-17:** the pedal parts (`pedalKeys`, `pedalLeds`) in the mk22's `layers.json`, read, written, merged and kept out of `layers.bin` by the host and kept by the app's formatter (deployed); the pedals' layers generated from them (pedals 1.3.0, the keyboard's seven layers on their own layer state until phase 2); mk22 5.18.2 for the factory file it carries. Neither firmware flashed yet.

**Phase 2b done 2026-12-17,** all six phases of `layers-on-pedals.md`, checked on the board and both feet: the pedals follow the keyboard's layer state (pedals 1.4.0, mk22 5.19.0), take a layer block in eeprom over `_PEDAL_LAYERS` (pedals 1.5.0), the host builds and writes it from `layers.json` (`src/pedal_layers.rs`), and the base layer page edits the pedals through the key popover (`BoardTarget.pedal`), saved with the keyboard's cells. The user's guide is the mk22's `configuring-the-keyboard.md`.

### Phase 3: device definitions (app, then host)

- **3a:** move the mk22's `BoardGeometry` and index maths, and the mk2's pedal geometry, into `devices/*.json`. `DeviceBoardView` draws from them. The check: the phase 2 render, pixel for pixel.

  **Step 1 done 2026-12-17:** `devices/arcboard_mk22.json` (80 parts, one per line: kind, side, slot, name, LAYOUT, led and encoder indexes, centre, size, rotation; a ring's radii and arc; then the case: frame, neck, surround, housing, palm rest, wing, fins, fin tray, display, trackball, dpad cap) and `devices/arcpedals_mk2.json` (8 pedals: kind main / secondary / side, cell, led, button and hit rects; the plate, rails, indicator posts and their leds), generated once from the code they replace. `macos/Devices.swift` reads them (the config folder's `devices/` first, then the bundle's, which `install.sh` fills; a definition that can't be read draws as a title bar saying so). `BoardGeometry` and `PedalGeometry` are now views of them, and `buildParts` and the pedals' controls are the definitions' parts, so `slotForLayoutIndex` went. The render tool reads the repo's `devices/`. All 28 renders the same pixel for pixel. Step 2 is the one view.

  **Step 2 done 2026-12-17:** `DeviceBoardView` replaces `LayerBoardView` and `PedalBoardView`: one view for any definition, its modes (a base layer, an app profile, the pedals' fixture), parts, layout (the left half mirrored), pointing, tooltips, focus and accessibility shared; the drawing per part kind and the case per device (`DeviceBoardView+Keyboard.swift`'s `KeyboardCase`, `DeviceBoardView+Pedals.swift`'s `PedalCase`), picked by the definition's `kind`. `BoardGeometry` and `PedalGeometry` went. The pedals now take the keyboard's way of pointing (a tooltip that follows the pointer, the cursor set as it moves) and of marking an open base-layer pedal (`openPart`). All 28 renders the same pixel for pixel. Next: 3b.
- **3b done 2026-12-17:** `editorSlots` is built from the definitions (keys by LAYOUT, the encoders, the pedals by cell; each part's `base` where the board can't say what it does, and the rings named as the editor names them), the same 88 slots as before, field for field. `device_tests` in `src/profiles/mod.rs` checks each definition against `key_slot`, `ENCODERS` and `PEDAL_SLOTS` (every slot the host knows is on the board, names by LAYOUT index, leds by LEDMAP / DPADMAP), and on a Mac with the firmware repo against each `keyboard.json` (LAYOUT's matrix, the pedals' leds); a broken led and a swapped pedal slot were both caught. The host still has its own tables, read from no file.
- **3b:** derive `editorSlots`' device part from the definitions. Keep the Rust tables as they are, but test them against the definitions, so the three can't drift. Making the host read the definitions at runtime waits for a device that needs it.

### Phase 4: choosing devices (app, host, maybe firmware)

- The Settings pickers, detection by USB product string, and "not on this device" slots in the editor.
**Built 2026-12-17** (not yet seen with the devices plugged in: they were unplugged at the deploy): Settings has Keyboard and Pedals popups (Automatic: the last device connected whose host name is a definition's id, remembered; each definition found, the config folder's `devices/` included; None for the pedals). A change lays the layer page's boards out again (their shapes too) and makes the profile editors again, except one with unsaved edits. Pedals None hides their panel, and their slots drop out of `editorSlots`. A profile's slots on no device shown are kept (a form now replaces only the slots it shows, so a device change can't drop any) and listed under the boards as "not on this device". Detection is by the host's device name, not the USB product string: the config's names (`arcboard_mk22`, `arcpedals_mk2`) are the definitions' ids, so no firmware or host change. Still assuming four pedals a foot: the layer file's pedal parts (`gen-layers.py`, `layer_file.rs`, `LayerFile.swift`), the pedals' block (`pedal_layers.rs`, 8 cells) and `BaseLayers.pedalCount`; the definitions, the board and `editorSlots` don't.
- Other pedal versions exist (mk1, mk3), and the definition format must not assume four pedals a foot. Future pedals will have fewer buttons, so the 16-slot pedal range (`0xE0`-`0xEF`) is enough. No mk3 definition is planned.

### Phase 5 (future)

- An mk4 pedals definition, and mk23 when it exists.
- The keyboard ships its own definition on its flash.

## Answers (2026-12-16 and 2026-12-17)

1. **Pedal mapping:** main is TOE, secondary is BALL, and the photo is the right foot. The trackball and its ring are retired.
2. **Keycaps:** style A, dark caps with an LED bar (2026-12-17).
3. **Base layers:** they include the pedals, which needs pedal firmware that runs its layers from JSON (phase 2b).
4. **Palm rest and wing:** drawn in full and cut off by the panel's edges.
5. **mk3 pedals:** won't be used again. More pedal versions exist, and future ones will have fewer buttons.

6. **Pedal layer file:** the pedals get their own way, a raw HID transfer (phase 2b, option a) (2026-12-17).
7. **The retired trackball:** marked retired in the pedals' `CLAUDE.md`, `readme.md`, `improvements.md` (moved to Tried and removed) and `wont-do.md` (the flick-up idea) (2026-12-17). Its firmware code (`pointing.c`, the ring's LEDs) is still there.

## Open questions

None yet. Phase 0 is next.
