<p align="center">
    <img src="docs/sbar-blood-banner.png" alt="sbar-blood" width="600">
</p>

# sbar-blood

Experimental [Blood](https://blood-lang.org) port of [sbar](https://github.com/starkwm/sbar), the status bar for macOS. For everyday use, install sbar.

It reads sbar's configuration format and has every type of item that sbar has.

## Requirements

- Apple silicon Mac with macOS 26 or later
- Blood 0.0.22

## Usage

```sh
blood pkg fetch
make build
./sbar --config example/config.json
```

`example/side.json` shows a side bar with styled sections, `example/plugin.json` a plugin, `example/agenda.json` the calendar, reminders and mail, `example/workspaces.json` yabai and AeroSpace, and `example/agents.json` agent activity.

In another terminal:

```sh
./sbar query --diagnostics --socket example/control.sock
./sbar set title popup "Hello" --socket example/control.sock
./sbar subscribe --socket example/control.sock
./sbar stop --socket example/control.sock
```

Without `--config`, it reads `~/.config/sbar/config.jsonc` or `config.json`, as sbar does. The control socket sits beside the configuration, so sbar and sbar-blood cannot both use the same one. Changes to the file reload automatically.

## What works

- **Bar:** top, bottom, left or right, size, margins, window level, shadow, mouse pass-through, and all, main or selected displays. It stays put during desktop transitions and hides on displays showing a full-screen app.
- **Items:** `text`, `datetime`, `frontApplication`, `divider`, `spacer`, `popup`, `command`, `battery`, `volume`, `network`, `cpu`, `memory`, `disk`, `throughput`, `media`, `countdown`, `weather`, `pomodoro`, `spaces`, `bluetooth`, `audioDevice`, `microphone`, `keepAwake`, `privacy`, `inputSource`, `vpn`, `thermal`, `calendar`, `reminders`, `mail`, `yabai`, `aerospace`, `agentActivity`, `plugin` and nested `group`
- **Text templates:** values, conditional sections and state comparisons in an item's `text`
- **Spaces:** focused or per-display scope, names and icons, and `{{#workspaces}}` lists
- **yabai and AeroSpace:** the workspaces of either, asked for every two seconds and on `trigger`, with the same lists as Spaces
- **Throughput:** chosen interfaces, bytes or bits, smoothing, and `{{#transfers}}` lists
- **Media:** Music and Spotify, from their playback notifications. As in sbar, a track that is already playing appears at its next change.
- **Weather:** current conditions from [Open-Meteo](https://open-meteo.com/) for the coordinates you set, shared between items
- **Pomodoro:** one timer shared by every item, run by clicks, `pomodoro` actions and `sbar pomodoro`
- **Bluetooth:** power, connected devices, battery levels where macOS or the device reports them, and `{{#devices}}` lists. macOS asks for access the first time.
- **Audio:** the default output and input, and a microphone item that mutes with a click, `microphone` actions or `sbar microphone`
- **Keep awake:** one session shared by every item, timed or not, run by clicks, `keepAwake` actions and `sbar keep-awake`
- **Privacy:** whether anything records from a microphone or uses a camera, without needing access to either
- **Input source:** the keyboard's language or layout. A click or an `inputSource` action selects the next one.
- **VPN:** services registered with macOS, and `{{#services}}` lists
- **Thermal:** thermal pressure and Low Power Mode, hidden while neither applies
- **Calendar:** the current or next event. macOS asks for access the first time.
- **Reminders:** how many tasks are due, overdue and upcoming, and the next one, from every list or chosen ones. `sbar reminders lists` prints the list IDs. macOS asks for access the first time.
- **Mail:** the unread count of Mail's inboxes, without opening Mail. macOS asks for permission to control Mail the first time.
- **Agent activity:** what Codex, Claude Code, pi and others report through `sbar agents report`, with a popover that lists each session. `sbar agents setup` installs their hooks. [sbar's guide](https://github.com/starkwm/sbar/blob/main/docs/providers/agent-activity.md) covers the reports and writing an adapter.
- **Overflow:** items that do not fit move into a popover behind a `…` button, lowest priority first
- **Plugins:** programs that keep running, read a JSON line for each `trigger` and write a JSON line for each change to what they show. One that exits starts again after a growing delay.
- **Refresh:** `event`, `interval` and `manual` policies, named events and `trigger`
- **Runtime changes:** `sbar set` changes an item until the configuration is next read
- **Events:** `sbar subscribe` streams configuration changes, triggers and provider values, and `query --diagnostics` lists the last 100
- **Popovers:** `popup` text and `children`, including popovers inside popovers
- **Side bars:** items, groups and lists run from top to bottom, and `extendToTopEdge` reaches into the menu bar's area
- **Styling:** theme, section and item styles, hover colors, SF Symbols and font glyphs
- **Clicks:** `primaryAction`, and `secondaryAction` in the right-click menu, with `command`, `url`, `application`, `pomodoro`, `keepAwake`, `microphone` or `inputSource`
- **Menus:** `pomodoro`, `keepAwake`, `microphone` and `inputSource` items list their controls on a right-click
- **Front application:** its name, and its icon with `showIcon`
- **Commands:** `start`, `validate`, `query`, `set`, `trigger`, `subscribe`, `pomodoro`, `keep-awake`, `microphone`, `reminders lists`, `agents`, `reload` and `stop`

## Differences from sbar

- The overflow button uses the theme's item colors.
- In a side bar, an item wider than its section is narrowed to fit instead of being cut off at both sides.
- `query` also returns settings that sbar does not know, which sbar leaves out.
- A `cpu`, `throughput`, `calendar`, `reminders` or `mail` item with a `manual` or `interval` refresh takes its first reading once one is available, instead of staying unavailable.
- A `calendar` item changes as soon as an event starts or ends, instead of within a minute.
- `agents report` and `agents dismiss` answer without the list of sessions, which `agents list` gives. At most 1024 sessions are kept, instead of 4096.
- The text of an agent activity popover cannot be selected, and an item's `popup` text comes before the sessions.
- A failed weather request is tried again after a minute, instead of after `pollInterval`. Requests go through `curl`, which does not use the proxy from System Settings.
- While a right-click menu is open, a changed configuration file or front application waits until it closes. The rest of the bar keeps updating.
- A `spacer` inside a `group` keeps its minimum width.

## Development

```sh
make check
make lint
make test
```

`src/shim.m` holds the AppKit code, behind the `Bar` service in `src/bar.blood`. macOS runs a loop of its own while a menu is open, so a timer in it calls back into `src/daemon.blood` to keep the bar going. `src/shell.c` runs commands and plugins, behind the `Shell` service. `src/sensors.c` and the files declared in `src/sensors.h` read everything else the items show, behind the `Sensors` service. The scripts that `sbar agents setup` installs are in `src/adapters`, and are the same as sbar's. Tests use the in-memory fakes in `src/fake.blood`. The run loop, application changes, Space queries, file watching and control socket come from [stark-blood](https://github.com/starkwm/stark-blood).

Weather data comes from [Open-Meteo](https://open-meteo.com/) under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), through its free API for non-commercial use.

## License

BSD 3-Clause. See [LICENSE](LICENSE).
