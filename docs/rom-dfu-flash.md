# Flashing the USB half through the STM32's ROM DFU bootloader

Notes for future work (2026-12-21), not started. The fix for issue 31 in `issues.md` (macOS's removable-volumes prompt
when the app first reads the tinyuf2 drive, at a moment the keyboard can't click Allow); the idea is in the firmware's
`improvements.md`.

**The idea:** the USB half's flash goes through the STM32F407's ROM DFU bootloader with `dfu-util` at `0x08010000`
instead of tinyuf2's drive. That avoids the file system, the permission prompt and the "disk not ejected" notice. tinyuf2
stays for the by-hand way (double-tap reset) and the "a drive appeared, Flash It?" offer. The other half still goes over
the split link (`rom_link.c`, `flash-other.swift`), unchanged.

## What's involved

**Firmware (arcboard_mk22)**
- A request to enter the ROM bootloader. Today `FW_BOOTLOADER` calls `reset_keyboard()` and lands in tinyuf2. The jump
  to system memory already exists for the other half: `rom_link.c` leaves a marker in ccm ram and resets, and early in
  the next boot (`early_hardware_init_pre`) the marker sends it to `0x1FFF0000` (the firmware's `build-and-flash.md`,
  "Flashing the other half over the split link"). The new request sets the same marker on the USB half itself: a
  variant of `FW_BOOTLOADER` with its own key, or a new `_FIRMWARE` subtype.
- An `_IDENT` feature bump so the host and app know it's there.

**Host (`src/firmware.rs`)**
- `firmware-request.json` gains an action (`rom-dfu`, say) that sends it. Small.

**App (`macos/Flash.swift`, `FlashPage.swift`)**
- `FlashRun`: in place of "wait for the tinyuf2 drive, copy with `uf2conv.py --deploy`", wait for USB `0483:df11` and
  run `dfu-util -a 0 -s 0x08010000:leave -D image.bin`.
- A `.bin`: from `build.sh`, or cut from the `.uf2` using the sidecar's length.
- `dfu-util`'s output to `qmk-hid-host-flash.log`, its progress parsed for the band.
- The preflight drops the removable-volumes warning (`bootloaderDriveRead`) and checks that `dfu-util` is installed
  (`brew install dfu-util`; not on this Mac as of 2026-12-21), or the app bundles it.

## Risks a spike answers first

1. **Which interface the ROM bootloader picks.** It listens on USART1, USART3, CAN2 and USB at once and takes the first
   that's active. USART1 is the split link (A9/A10), so a byte from the other half during its start could make it pick
   serial over USB. The split-link spike saw a stray byte the other way.
2. **The clock.** The F407 ROM's USB DFU uses the HSE crystal, 12 MHz on this board (`board.h`). From memory, AN2606
   says it's detected automatically and 12 MHz is supported; not checked against the document.
3. **VBUS sensing.** The F4 ROM may sense VBUS on PA9, which is also the split link's TX. Check AN2606 or try it on the
   board.
4. **A write cut off part way.** The split-link flash writes the vector table last, so tinyuf2 never runs half a
   program. `dfu-util` writes in order, the vector table first, so a cut-off image could boot broken. Recovery still
   works (the ROM and tinyuf2 can't be overwritten; double-tap reset), but to keep the guarantee, write in two passes
   (everything but the first chunk, then the first) or use a custom DfuSe sequence.
5. **A stuck half.** The ROM bootloader never times out. After a failed `dfu-util` the half stays in DFU until a
   replug; the ccm marker doesn't survive the power cut, so it comes back to tinyuf2 or its firmware, as the other half
   does today.

## Order

1. Spike: a firmware request that jumps the USB half to system memory, then check that macOS sees `0483:df11`
   (`system_profiler SPUSBDataType`, `dfu-util -l`) with the other half connected, and that a `dfu-util` write and
   `:leave` work. Risks 1-3 could rule it out here.
2. The host's action and the `_IDENT` bump.
3. The app's `FlashRun` path and preflight, the drive path kept as the fallback.

**The alternative with no code:** grant the app Full Disk Access by hand on each Mac before its first flash.
