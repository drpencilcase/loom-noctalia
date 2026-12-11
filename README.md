# Loom

A [Noctalia](https://docs.noctalia.dev/noctalia/plugins/development/) plugin for controlling [Roon](https://roon.app) zones through
[Loom](https://github.com/noas-slopware/loom)'s daemon, `loomd`. It provides a now-playing bar widget, a player panel (Playing,
Lyrics, Queue, Browse, Zones), a `/loom` launcher provider, a desktop card and a play/pause shortcut. The look follows the
[DMS Roon plugin](https://github.com/NoaHimesaka1873/dms-plugin-roon).

## Plugin

| Field | Value |
| --- | --- |
| ID | `barbo/loom` |
| Entries | Service: `bridge`; bar widget: `nowplaying`; panel: `player`; launcher provider: `search`; desktop widget: `card`; shortcut: `playpause` |
| Launcher Prefix | `/loom` |

## Requirements

- A running `loomd` (from [Loom](https://github.com/noas-slopware/loom)) that is paired with your Roon Core. The plugin does not talk
  to Roon itself: it reads `loomd`'s socket (`$LOOM_DAEMON_SOCKET`, else `/tmp/codes.noa.Loomd-<uid>`).
- `python3` (standard library only) for the bridge, plus `mkfifo` and `setsid` (coreutils, util-linux) on `PATH`.
- Noctalia 5.6 or newer (plugin API 52).

## Install

### As a plugin source

```sh
noctalia msg plugins source add loom git https://github.com/drpencilcase/loom-noctalia
noctalia msg plugins enable barbo/loom
```

Then add the **Loom** widget to a bar and, if you like, the **Loom** card to the desktop and the play/pause shortcut in Settings.

### Nix / home-manager

```nix
inputs.loom-noctalia.url = "github:drpencilcase/loom-noctalia";

# home-manager
xdg.dataFile."noctalia/plugins/loom".source =
  "${inputs.loom-noctalia.packages.${pkgs.stdenv.hostPlatform.system}.default}/share/noctalia/plugins/loom";
programs.noctalia.settings.plugins.enabled = [ "barbo/loom" ];
```

The Nix package pins `python3` and the helper tools to store paths, so nothing is looked up on `PATH`.

## Usage

- **Bar widget (`nowplaying`):** shows the selected zone's track with play/pause and next. Clicking it opens the player panel (or the
  Loom app, see *Click opens*). The mouse wheel changes the volume or the track (see *Scroll action*). The tooltip shows the
  zone, track and connection state.
- **Player panel (`player`):**

  ```sh
  noctalia msg panel-toggle barbo/loom:player
  ```

  - *Playing*: cover art, title, artist and album, Roon's waveform as a seek bar (click or drag), transport, *Roon Radio* and
    *N in queue* chips, and volume per output.
  - *Lyrics*: synced lyrics that follow the track, with the current line highlighted. Click a line to seek to it.
  - *Queue*: the upcoming tracks from the playing one on, with the remaining time and Roon's clear action. Click a track to play
    from there.
  - *Browse*: Roon's Explore tree (Library albums, artists and tracks, Playlists, My Live Radio, Genres, Qobuz) with a breadcrumb,
    search, album, artist, genre and playlist pages, and Roon's play actions (play now, shuffle, add next, add to queue, start radio).
  - *Zones*: every zone with its art, state, play/pause, transfer, and Roon's zone icon. The icon button picks a new zone icon,
    which is stored on the Roon Core, so Roon's apps show it too.
- **Launcher (`/loom`):** type `/loom` and a search, for example `/loom kind of blue`. Tracks play when activated; albums, artists and
  playlists open in the panel's *Browse* tab.
- **Desktop card (`card`):** the cover with the track and transport controls.
- **Shortcut (`playpause`):** a play/pause toggle for the control center; add it under Settings.

## Settings

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| `preferred_zone` | `string` | `""` | Zone name to select when no zone has been picked yet. |
| `seek_style` | `select` | `spectrum` | `spectrum` draws Roon's waveform of the track; `flat` is a plain slider. |
| `tab_labels` | `bool` | `true` | Show names under the panel's tab icons; off shows icons only, with the names on hover. |
| `mpris` | `select` | `keep` | loomd's own MPRIS player (`org.mpris.MediaPlayer2.loom`). `keep` never changes it; `on` / `off` set it when the bridge connects. It is a loomd-wide setting the Loom apps share. |
| `play_toasts` | `bool` | `true` | Show Roon's feedback after a play action (for example "1 track will play next") as a notification. |
| `volume_step` | `int` | `2` | Volume change per step for the panel's buttons and the `volume` IPC event. |

Bar widget (`nowplaying`):

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| `pill_size` | `select` | `2` | Text width, on the built-in media widget's scale; the smallest shows only the icon and buttons. |
| `pill_format` | `select` | `title-artist` | Which of title and artist the text shows. |
| `pill_icon` | `select` | `logo` | Leading icon: the disc, a note, the album art, the Roon wordmark, the Roon icon, or none. The Roon logos take the theme colour. |
| `click_action` | `select` | `panel` | What a click opens: the player panel or the Loom app. |
| `scroll_action` | `select` | `volume` | What the mouse wheel does: volume, change track (one skip per gesture) or nothing. |
| `scroll_text` | `bool` | `true` | While playing, scroll text wider than the pill instead of cutting it off. |
| `show_idle` | `bool` | `true` | Keep the widget visible (dimmed while disconnected) when nothing plays. |
| `show_controls` | `bool` | `true` | Show the play/pause and next buttons. |
| `scroll_volume_step` | `int` | `2` | Volume steps per mouse-wheel notch. |

Desktop card (`card`):

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| `bg_opacity` | `int` | `75` | Opacity of the card behind the art and controls, in percent (0 to 100). |
| `art_only` | `bool` | `false` | Show only the album art. |

## IPC

```sh
noctalia msg plugin barbo/loom:bridge all <event> [payload]
```

| Event | Payload | Effect |
| --- | --- | --- |
| `playpause`, `play`, `pause`, `next`, `previous`, `stop` | | Transport for the selected zone. |
| `volume` | `up` / `down` | The selected zone's volume by `volume_step`. |
| `seek` | `+10`, `-10`, `90` | Seek relative to the position, or to an absolute second. |
| `zone` | zone name | Select a zone. |
| `open` | `playing`, `lyrics`, `queue`, `browse`, `zones` | Open the player panel on a tab. |
| `status` | | Show "state · zone · title — artist" as a notification. |
| `restart` | | Restart the plugin and its bridge. |

## Notes

- **Processes:** the `bridge` service starts `bin/bridge.sh`, which runs `bridge/loom-bridge.py` with `python3`. It talks to `loomd`
  over its Unix socket and reads commands from a FIFO in `$XDG_RUNTIME_DIR/noctalia-loom/`. `restart` runs `noctalia msg plugins
  disable/enable barbo/loom` through `setsid`. *Click opens → Loom app* starts the Loom app.
- **Network:** album art is downloaded from your Roon Core's image server (on your LAN, the address `loomd` reports). Nothing else
  leaves the machine.
- **Files:** album art is cached in the plugin's data directory. The selected zone is remembered there, and the current status line is
  kept in `$XDG_RUNTIME_DIR/noctalia-loom/status` for scripts.
- **Roon-side changes:** the zone icon picker and the `mpris` setting change state that other Roon and Loom clients share.
- **Protocol:** the bridge follows `loomd`'s IPC protocol (`docs/ipc-protocol.md` in the Loom repo); a `loomd` with a changed protocol
  may need a newer version of this plugin.

## Develop

`nix develop` gives `luau` and `python3`; `nix flake check` lints the Luau (syntax, and unknown globals other than Noctalia's host
API) and parses the bridge. To run a checkout without a rebuild, add it as a path source
(`noctalia msg plugins source add dev path ~/src/loom-noctalia`), or, with the Nix install, use `tools/dev`:

```sh
tools/dev on      # swap the installed link for a writable copy of loom/, then restart the plugin
tools/dev         # after each edit: copy loom/ again and restart
tools/dev status  # which copy is live and which bridge is running
tools/dev off     # restore the home-manager link; do this before switching the system
```
