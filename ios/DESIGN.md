# Reef iOS design

Reef's native UI follows the layout of **Mornye** (https://github.com/mornyeapp/Mornye) in Apple Music's
colours, and follows the device's light / dark appearance.

## Provenance

- Reference: Mornye at commit `fb4945be910b0a7a8cce25eab3d1b3d80b3541e4`, read only. Looked at: the README
  showcase images (`assets/readme/showcase-light.png`, `showcase-dark.png`), the layout tokens in
  `lib/theme/app_tokens.dart` (radii 6/8/12/16/20/28, gaps 4/8/12/16/24), and the Home greeting strings for the
  kind of header it uses.
- Mornye is © 2026 zarzet, LGPL-3.0-only (its `NOTICE`, `LICENSE`, `COPYING`). **No Mornye source, assets, logo,
  fonts, icons or text are in Reef.** Reef's SwiftUI is written from scratch from the observed layout; the shared
  radius / spacing numbers are plain design measurements. Reef keeps its own name, icon and words (its greeting
  phrases are its own).
- No Flutter, Mornye runtime or third-party UI framework: SwiftUI, SF Symbols and SF text styles, plus two small
  Apple bridges: `UIColor`'s dynamic provider for the palette (light / dark / Increase Contrast) and AVKit's
  `AVRoutePickerView` for the player's AirPlay button.

## Palette (`Reef/Features/Common/ReefTheme.swift`)

| Token | Light | Dark | Use |
| --- | --- | --- | --- |
| accent | `#FA2D48` | `#FF375F` | active controls, main play button, progress |
| canvas | `#F7F7FA` | `#1C1C1E` | page background (never OLED black) |
| surface | `#FFFFFF` | `#2C2C2E` | cards, list rows |
| fill | `#EBEBF0` | `#2C2C2E` | search pills |
| accentSoft | `#FDE6EA` | `#3D2329` | selected chips, current-track card, primary shortcut |

Each colour has an Increase Contrast variant (darker red / stronger greys). Text uses the system label colours. The
app sets `.tint(accent)` once at the root and never forces a colour scheme.

## Screen mapping

| Mornye | Reef |
| --- | --- |
| Greeting, prompt, search pill | Home: time-of-day greeting as the large title, subtitle, pill that opens Search with its field focused |
| Continue listening card | The player's **current** track: tap opens Now Playing; its button plays / pauses that same track (never replaces the queue). Hidden when nothing is queued |
| Shortcuts 2×2 | Shuffle Liked (explicit tap starts the liked songs shuffled), Liked Songs, Kept Songs, Server & Services (opens Settings) |
| Library: search pill, chips, count / sort / grid-list, cover grid | Library: local filter pill; chips All / Playlists / Songs / Artists / Albums with real counts; "Default Order" or "Name" sort; grid or rows (rows at accessibility text sizes). All: Liked / Kept tiles (their pages keep Play and Shuffle), keeps in progress, playlists, recent server albums. Songs: liked and kept songs once each in one dense three-across cover grid with a play mark and a menu. Artists: named on those songs |
| Bottom navigation Home / Library / Repo / Settings | Native tab bar Home / Library / Search / Settings; the gear on each page still opens Settings as a sheet |
| Mini player with progress hairline | Tab bar accessory: red progress hairline, cover, title, "artist · status", Play / Pause, Next |
| Now Playing | Close (chevron, "Done") / title / Queue over an edge-to-edge cover that fades into the grey page; centred title, artist, album, status and source / failure notes; timeline; Shuffle · Previous · red capsule Play / Pause · Next · Repeat; Lyrics, Like and the system AirPlay picker (a shorter cover band at accessibility sizes) |
| Search (Mornye searches from Home) | Search tab in the same look: source menu pill, filter chips, results on rounded surfaces; Home's pill returns Search to its first page with the field focused |

## Reference features Reef doesn't show

Left out because Reef has no such feature (nothing is faked): Equalizer and its presets, listening statistics,
network storage (its tile maps to Reef's server settings instead), the Repo / extension store tab, audio-quality
badges (FLAC / bit depth / sample rate), sleep timer, an in-app volume slider, artwork-derived dynamic colours, and
opening library albums (Reef has no album page for them; they are shown, not opened). Library artists are derived
from the liked and kept songs' credits and open the artist's page (or a search for the name when the server gave no
page id).

## Accessibility

Dynamic Type throughout (SF text styles; layouts stack at accessibility sizes, Library forces rows and stacks its
chips), 44 pt minimum tap targets, VoiceOver labels and values on icon-only controls, Reduce Motion respected by
lyrics scrolling, Increase Contrast palette variants. The tab bar and mini player stay native Liquid Glass; pages use a
hard scroll edge under them, which reduces (but doesn't remove) how much covers behind them tint that glass.
