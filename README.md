# MitchAI VSD Layout Manager

Router-style control panel for arranging Elgato Virtual Stream Decks across
multiple monitors on Windows.

Destinations are your monitors, sources are layout templates, and TAKE commits
position, key size, visibility and show/hide shortcuts for every deck in one
verified registry write.

---

## Files

| File | Purpose |
|---|---|
| `SDDeck.ps1` | Engine. All registry reading and writing. Usable on its own from the command line. |
| `SDRouter.ps1` | Router panel GUI. Delegates every registry operation to the engine. |
| `SDLayout.ps1` | Earlier preset-manager GUI. Superseded by the router; kept for the preset save/apply workflow. |
| `MitchAI_OZ_logo_Rectable_Version.png` | Header logo, loaded from the script folder. |

Put all files in one folder. The router finds the engine beside itself.

```powershell
powershell -ExecutionPolicy Bypass -File "C:\MitchAI\VirtualDeck\SDRouter.ps1"
```

---

## The registry format

This is the part that took the longest to work out and is the hardest to
rediscover. Everything below was established empirically against a live
Stream Deck install and verified by round-tripping writes that Stream Deck
then accepted and preserved.

### Where it lives

```
HKEY_CURRENT_USER\Software\Elgato Systems GmbH\StreamDeck
    Devices    (REG_BINARY)
```

One value holds every device: virtual decks, physical decks, and their
profile bindings.

### Outer wrapper

The value is a UTF-16LE `QString` containing:

```
"@Variant(" + QDataStream payload + ")"
```

Each byte of the QDataStream payload is stored as **one UTF-16 character** —
low byte is the data, high byte is always zero. So the registry value is
exactly twice the size of the real payload. Read every other byte to unwrap
it; write each byte followed by `0x00` to rewrap.

A consequence worth remembering: **one character of JSON = 4 registry bytes.**
Changing `keySize` from `104` to `70` drops one character and shrinks the
value by 4 bytes. That single rule predicts every size delta the tools report.

### Inner payload

Standard Qt `QDataStream`, **big-endian**, with **no isNull byte** between a
QVariant's type id and its data.

```
u32 type = 8        (QVariantMap)
u32 count           number of devices
  repeated:
    u32 len         byte length of the key string
    UTF-16BE        device GUID
    QVariant        the device record (another map)
```

Types seen in the wild: `1` Bool, `2` Int, `6` Double, `8` QVariantMap,
`9` QVariantList, `10` QString, `21` QSize.

Strings are a 4-byte big-endian **byte** length followed by UTF-16BE text.

### A device record

```
DeviceName               QString   "Virtual Stream Deck 4"
ESDProfilesInfo          QString   {"ESDProfilesPreferred":"<profile-guid>"}
Keypad                   QString   {"map_dev_crop_layout":[8,4]}
MultiScreenConfiguration QString   [ ... screen geometry ... ]
UiSDConfiguration        QString   { ... per-deck settings ... }
```

### UiSDConfiguration

```json
{"backgroundColor":4288716964,"closeOnClick":false,"closeOnLeave":false,
 "deviceType":0,"dynamic":false,"hideEmptyKeys":true,"keySize":95,
 "opacity":1.0,"pos":{"x":-2048,"y":1082},"posLocked":false,
 "shortcut":{"mod":0,"qtKey":33554431,"vkey":-1},"visible":true}
```

**This is why editing is safe.** Every per-deck setting lives inside one JSON
string. Changing any of them moves exactly one 4-byte length prefix — the one
belonging to that string. QVariantMap carries no aggregate size field, so
nothing cascades.

That also explains the classic failure: patching the JSON text in place
*without* updating its length prefix desynchronises the stream from that point
on, and Stream Deck rejects or repairs the whole blob.

`pos` is the window's top-left corner in virtual-desktop coordinates. No
offset — it matches `GetWindowRect` exactly.

### Shortcuts

`shortcut` is the deck's own show/hide hotkey, handled by Stream Deck itself.
No AutoHotkey required.

- Unassigned sentinel: `{"mod":0,"qtKey":33554431,"vkey":-1}`
- `mod` is a bitmask: **Shift 1, Alt 2, Ctrl 4, Win 8**. Ctrl+Alt = 6 (verified).
- Qt key codes: **F1 = 16777264**, consecutive through F24.
- Windows VK codes: **F1 = 112**, consecutive.

So Ctrl+Alt+F10 is `{"mod":6,"qtKey":16777273,"vkey":121}`.

**The same key can be assigned to several decks**, and they toggle together as
a group. That is what makes per-monitor show/hide possible.

### Window size

A virtual deck's window is larger than its bare key grid — there is per-key
spacing plus a border. Measured against known key sizes:

| keySize | window | ÷ keySize |
|---|---|---|
| 88 | 876 × 453 | 9.95 × 5.15 |
| 95 | 950 × 490 | 10.0 × 5.16 |
| 96 | 958 × 495 | 9.98 × 5.16 |
| 98 | 981 × 506 | 10.0 × 5.16 |

Working model:

```
width  ≈ keySize * 10
height ≈ keySize * 5 + 16
```

About 1.94:1, **not** the 2:1 of the raw 8×4 grid. Assuming 8×4 undersizes
windows by ~25% and causes overlap. This is a four-point empirical fit with
1–2px residuals; calibrate if you need pixel-exact seams.

### Profiles

Profiles live at:

```
C:\Users\<user>\AppData\Roaming\Elgato\StreamDeck\ProfilesV3\<GUID>.sdProfile\manifest.json
```

```json
{"AppIdentifier":"*",
 "Device":{"Model":"UI Stream Deck","UUID":"<device-guid>"},
 "Name":"MitchAI OZ V1.2",
 "Pages":{...},"Version":"3.0"}
```

**Each profile is bound to one device** by UUID. Profiles are not a shared
pool — twenty profiles named "ShotBox V1.0" are one per deck, not duplicates.
A profile made for deck A will not appear on deck B. Consequently a layout
moves *decks*, and each deck brings its own profiles with it.

Note the folder is `ProfilesV3` in current Stream Deck versions, not `ProfilesV2`.

---

## Operating rules

**Stream Deck must be closed for any write.** It rewrites `Devices` on exit,
so anything written while it is running is discarded. The engine refuses to
write if the process is alive; the router closes it, writes, and relaunches.

**Stream Deck is the last writer.** Manually dragging or resizing a deck
window makes it save new values on exit. Values written by these tools survive
restarts untouched — but user interaction with a deck overrides them.

**Every write is verified before it happens.** The engine rebuilds the blob,
re-parses it, confirms the deck count is unchanged, confirms each target reads
back the intended value, and diffs every non-target's JSON. Any failure aborts
with nothing written. A `.reg` backup is exported first, to
`C:\MitchAI-Backups`.

**Blast radius.** `Devices` also holds `ESDProfilesPreferred` for every device
— the bindings deciding which profile shows on which deck. A corrupt write
would take those with it, including physical deck assignments. Hence the
verification and the backups.

---

## Engine usage

```powershell
# inspect
.\SDDeck.ps1 -List
.\SDDeck.ps1 -Detail
.\SDDeck.ps1 -Raw -Device "Virtual Stream Deck 4"

# edit  (-WhatIf on any of these previews without writing)
.\SDDeck.ps1 -Device "Virtual Stream Deck 4" -KeySize 95
.\SDDeck.ps1 -Device "Virtual Stream Deck 1[012]" -Shortcut "Ctrl+Alt+F10"
.\SDDeck.ps1 -Device "Virtual Stream Deck [2-6]" -Visible false
.\SDDeck.ps1 -All -Opacity 0.85 -WhatIf

# batch from a JSON plan  (what the router uses)
.\SDDeck.ps1 -ApplyPlan plan.json

# presets
.\SDDeck.ps1 -SavePreset "Game Day"
.\SDDeck.ps1 -ApplyPreset "Game Day" -WhatIf

# recovery
.\SDDeck.ps1 -ListBackups
.\SDDeck.ps1 -Restore "C:\MitchAI-Backups\StreamDeck-Devices-20260913-052732.reg"
```

Editable fields: `keySize`, `posX`, `posY`, `visible`, `opacity`, `posLocked`,
`hideEmptyKeys`, `backgroundColor`, `shortcut`.

`-Device` accepts PowerShell wildcards. Note that `powershell -File` passes
arguments as plain strings, so comma-separated lists do not split — use one
wildcard pattern per run.

Plan file format:

```json
{
  "Virtual Stream Deck 1": { "posX": 448, "posY": 1444, "keySize": 68,
                             "visible": "true", "shortcut": "6,16777273,121" },
  "Virtual Stream Deck 45": { "visible": "false", "shortcut": "0,33554431,-1" }
}
```

---

## Router panel

**Destinations** — monitors from Windows. Each has a fixed **First deck**,
**Slack** side, and **Toggle** key, all saved to `SDRouterConfig.json`.
Allocation comes from each monitor's own start number, so monitors are
independent: changing one monitor's layout never moves another's decks.

**Sources** — layout templates filtered by the destination's resolution:

| Resolution | Templates |
|---|---|
| 2560 × 720 (Corsair Xeneon Edge) | 1 × 3, 2 × 3 |
| 1920 × 1080 | 2 × 2, 3 × 3, 4 × 4 |
| 3840 × 2160 | 2 × 2, 3 × 3, 4 × 4 |
| anything else | 1 × 2, 2 × 2, 3 × 3, 4 × 4 |

**Fill order** is bottom row left to right, then up a row. Slot 1 is
bottom-left.

**Layout rules** — decks butt against each other rather than centring in their
slots; the block sits on the bottom edge; leftover width goes to the side named
by **Slack**. Two panels meeting in the middle use opposite slack sides to form
one continuous band.

Layout happens inside each monitor's `WorkingArea`, so the taskbar is
respected — and only on the monitor that actually has one.

**TAKE** applies every monitor at once: position, key size, visibility and the
monitor's toggle shortcut for decks in use; `visible:false` and a cleared
shortcut for every deck no layout needs. One write, one Stream Deck restart.

**Rescan decks** reloads the deck list if you created decks after launching.
**Hide decks above N** hides everything past a cutoff.

### Deck supply

There is no programmatic way (yet) to create a virtual deck — a new device
record would need a fresh GUID in the registry *and* a matching profile on
disk, consistent with each other. Untested and higher risk than anything else
here.

So decks are created by hand in Stream Deck, once per install. Four monitors
at 4 × 4 needs 64. Name them uniformly (`Virtual Stream Deck 1`, with the
space) — the router sorts by trailing number.

---

## Known limitations

- Window size model is empirical; seams may be off by a pixel or two.
- `map_dev_crop_layout` (the key grid, e.g. `[8,4]`) lives under `Keypad`, not
  `UiSDConfiguration`, so the engine cannot reach it. Decks are locked to
  whatever grid Stream Deck gave them.
- Profile assignment per slot is not implemented, though the field is a single
  GUID in `ESDProfilesInfo` and would be straightforward to add.
- The toggle buttons use `SendKeys`, which relies on Stream Deck's global
  hotkey registration.
- Deck creation is manual.
