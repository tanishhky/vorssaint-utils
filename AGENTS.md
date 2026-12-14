# AGENTS.md

Guide for coding agents (Claude Code, Antigravity, Codex and the like) that
either **drive the running Marvin app** or **change this codebase**.

## Part 1: driving Marvin

Marvin is built to be controlled from a terminal. There are four ways in, and
they all edit the same preferences, so use whichever fits:

| Way in | Use it for | Needs the app running |
| --- | --- | --- |
| `config.json` | Declarative, reviewable changes; bulk edits | No (applied at next launch) |
| `marvin` CLI | One change at a time, reading state, scripting | No for settings, yes for actions |
| `marvin://` links | Opening things from Shortcuts, Raycast, a browser | Yes (launches it) |
| Distributed notifications | Talking to the app from your own program | Yes |

### Install the CLI

The command ships inside the app at `Marvin.app/Contents/Resources/bin/marvin`.
Link it onto the PATH once (this only makes a symlink):

```sh
/Applications/Marvin.app/Contents/Resources/bin/marvin install-cli   # links ~/.local/bin/marvin
```

`MARVIN_APP=/path/to/Marvin.app` picks a specific copy; `MARVIN_DEV=1` prefers
`Marvin (Developer).app`. Every command takes `--json` for machine output,
and exits non-zero on failure.

### Read before you write

```sh
marvin status --json          # everything the app reports: features, island, grid, config health
marvin describe --json        # every settable key: type, default, current value
marvin describe notch         # filter by substring
marvin get island.overview.columns
marvin grid show              # the island overview grid drawn as text
```

`status` also lands in `state.json` next to the config file, rewritten whenever
something changes, so you can read it without asking the app.

### The config file

`marvin config path` prints it. By default:

- `~/.config/marvin/config.json` (release) or `~/.config/marvin-dev/config.json` (Developer build)
- `$XDG_CONFIG_HOME/marvin/` if XDG_CONFIG_HOME is set
- `$MARVIN_CONFIG_DIR/` overrides both

The app writes the whole file on first launch and keeps it in step when
settings change in its own UI. **Save the file and the running app applies it
within about a second.** Shape:

```json
{
  "marvin": 1,
  "features": { "commandBar": true, "clipboardHistory": true, "notch": true },
  "island": {
    "overview": {
      "grid": true,
      "columns": 4,
      "rowHeight": 64,
      "spacing": 8,
      "dense": false,
      "levelsInTopRow": true,
      "maxRows": 0,
      "tiles": [
        { "id": "music", "hidden": false, "span": "4x2" },
        { "id": "timer", "hidden": false, "span": "2x1" },
        { "id": "keepAwake", "hidden": false }
      ]
    }
  },
  "settings": { "keepAwakeAutoStart": true, "liquidGlassEnabled": false }
}
```

Rules:

- `features` turns whole features on or off (`marvin feature list` names them).
  Values must be real `true`/`false`.
- `island.overview` is the island's home page grid. `tiles` sets order (listed
  tiles first, in that order; unlisted ones keep their order after them),
  `hidden`, and `span` (`"COLSxROWS"`, `"auto"` or `null` for the default size).
- `settings` holds every other preference by its key. `null` resets one to its
  default. A value shown as `{"$omitted": N}` is large binary data kept on the
  Mac; leave it as is. `{"$json": ...}`, `{"$data": "base64"}` and
  `{"$date": "ISO8601"}` wrap values that are not plain JSON.
- Keys you leave out are not touched. Unknown keys and values of the wrong
  type are reported and skipped, never written. A file that does not parse is
  never overwritten; the error shows in `marvin status` and `state.json`.
- Add `"partial": true` to keep a short file of only your overrides: the app
  applies it but does not rewrite it with every setting.
- Comments are allowed (JSON5 reading), but the app's rewrite drops them; use
  a partial file if you want comments to survive.

Validate before you save: `marvin config validate path/to/file.json`.
Apply a patch without editing the main file: `marvin apply patch.json`.

### CLI reference

```
marvin status | ping | version
marvin describe [filter] [--json]
marvin get <path>                 features.<id> | island.overview.<name> | <settingKey> | settings.<key>
marvin set <path> <value>         value is JSON (true, 4, "text", [..], {..}) or a bare word (on/off/yes/no/text)
marvin unset <key>                back to the default
marvin feature list [on|off|text]
marvin feature on|off <id> [id ...]
marvin island open [section] | close | toggle | sections | edit
marvin grid show [--json]
marvin grid on | off
marvin grid columns N | row-height N | spacing N | max-rows N
marvin grid dense on|off | levels-in-row on|off
marvin grid span <tile> COLSxROWS|auto
marvin grid hide <tile> | show-tile <tile>
marvin grid move <tile> --before <tile> | --after <tile> | --first | --last
marvin grid order <tile> [tile ...]
marvin grid reset                 sizes back to defaults; order and visibility stay
marvin grid edit                  opens the island in drag-to-arrange mode
marvin config path | show | validate [file] | reload | write
marvin apply <file.json>
marvin profile apply              re-apply Marvin's feature allow-list
marvin settings [page] | commandbar | restart
```

Ranges: columns 1 to 8, row height 28 to 160 pt, spacing 0 to 24 pt, max rows
0 to 12 (0 shows every row), span rows 1 to 6. Out-of-range values are clamped
when the island draws.

Tiles: `volume brightness keyboardLight music mixer keepAwake timer calendar
microphone screenshot recording speedTest panel commandBar scratchpad`.
Island sections for `marvin island open`: `marvin island open nope` lists them.

When the app is not running, `set`, `feature`, `grid` and `apply` write the
preferences directly and keep `config.json` in step; commands that act
(`island`, `settings`, `commandbar`, `restart`, `status`) need the app.

### URL scheme

`marvin://` (release) and `marvin-dev://` (Developer build). Links only open
things; they cannot change settings, so a web page cannot reconfigure the app.

```
marvin://island/open[/<section>]   marvin://island/close   marvin://island/toggle
marvin://grid                      (edit mode)
marvin://settings                  marvin://commandbar     marvin://config/reload
```

### IPC for your own programs

Post a distributed notification named `com.vorssaint.marvin.request`
(`.dev` suffix for the Developer build) with `userInfo["json"]` holding:

```json
{ "id": "any-unique-id", "protocol": 1, "command": "status", "args": {} }
```

The app answers on `com.vorssaint.marvin.response` with the same `id` and an
`ok` field. Commands: `ping status apply island grid settings commandbar
config.reload config.write restart`. `apply` takes `{"document": {...}}` in the
config file's shape. Easiest is to shell out to `marvin ... --json`.

### Safety

- The notification channel and the config file are open to any process running
  as this user, like the rest of the user's preferences. Turn the channel off
  with `marvin set marvinControlEnabled false` and file sync with
  `marvin set marvinConfigSyncEnabled false`.
- Features that need permissions (Accessibility, Screen Recording, and so on)
  still ask macOS the first time; turning them on through the CLI does not
  grant anything.
- Do not turn on features the user did not ask for. `marvin profile apply`
  replaces the whole feature set, so only run it when asked.

## Part 2: working on the code

- macOS app in Swift/SwiftUI, Swift 5 language mode. No Xcode project:
  `./build.sh` builds (`--dev` for the Developer build, `--install` to copy to
  /Applications, `--test` to run the test suite, `--test-suite=<name>` for
  one suite, `--list-tests` to list them).
- Sources live under `Sources/Vorssaint/` (the folder keeps its upstream name).
  The app is named Marvin; internal identifiers such as the bundle ID
  `com.vorssaint.utils`, autosave names, preference keys and helper names keep
  their Vorssaint spelling on purpose so existing installs keep their settings.
  Do not rename them.
- Tests are plain Swift in `Tests/`, compiled with the files listed in
  `TEST_SOURCES` in build.sh. A new pure source file the tests use must be
  added there. Register a new suite in `Tests/MetricsTests.swift`.
- Every source file starts with the SPDX line and the copyright line. Keep
  `LICENSE`, `TRADEMARKS.md` and the upstream credits.
- New preferences: add a `DefaultsKey`, register its default in
  `Defaults.registeredDefaults`, and it shows up in `marvin describe`, the
  config file and backups automatically.
- Control surface code: `Sources/Vorssaint/Core/MarvinConfigSupport.swift`
  (file format), `Core/MarvinControlSupport.swift` (CLI parsing, pure),
  `Services/Control/MarvinControl.swift` (in-app side),
  `Services/Control/MarvinCLI.swift` (the `ctl` entry point), `Tools/marvin`.
- Island grid: `Services/Notch/NotchOverviewGrid.swift` (layout, pure) and
  `UI/Notch/NotchOverviewGridView.swift` (view and edit mode).
