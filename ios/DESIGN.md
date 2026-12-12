---
name: Reef for iPhone
description: Dark music shelves with flat navigation and a player tinted by the current cover.
colors:
  canvas: "#0B0B0D"
  surface: "#1B1B1E"
  fill: "#2A2A2E"
  outline: "#36363B"
  accent: "#FF394F"
  accent-fill: "#E0253C"
  white: "#FFFFFF"
  muted: "#B3B3B8"
  prompt: "#B8B8BE"
  sheet: "#1F1F22"
  chip-edge: "#4A4A50"
typography:
  destination:
    fontFamily: "San Francisco"
    fontSize: "11pt"
    fontWeight: 400
  initial:
    fontFamily: "San Francisco"
    fontSize: "16pt"
    fontWeight: 700
rounded:
  thumb: "4pt"
  cover: "4pt"
  control: "6pt"
  card: "8pt"
spacing:
  xs: "4pt"
  sm: "8pt"
  md: "12pt"
  lg: "16pt"
  xl: "24pt"
components:
  button-primary:
    backgroundColor: "{colors.accent-fill}"
    textColor: "{colors.white}"
  button-quiet:
    backgroundColor: "{colors.fill}"
    textColor: "{colors.white}"
  chip:
    backgroundColor: "{colors.surface}"
    textColor: "{colors.white}"
  chip-selected:
    backgroundColor: "{colors.accent-fill}"
    textColor: "{colors.white}"
  search-discovery:
    backgroundColor: "{colors.white}"
    rounded: "{rounded.control}"
  navigation:
    backgroundColor: "{colors.canvas}"
    textColor: "{colors.muted}"
    typography: "{typography.destination}"
  settings-initial:
    backgroundColor: "{colors.accent}"
    textColor: "{colors.white}"
    typography: "{typography.initial}"
    size: "32pt"
  page-play:
    backgroundColor: "{colors.accent}"
    textColor: "{colors.white}"
    size: "48pt"
  mini-player:
    height: "56pt"
    rounded: "{rounded.control}"
    textColor: "{colors.white}"
---

# Reef iPhone design system

## Overview

**Familiar Shelves**

Reef opens on music. Listeners can filter Home shelves, search across sources, and manage saved music while the current song stays within reach. The native iOS 26 app uses dark appearance throughout, including sheets and alerts.

- Charcoal surfaces, white type, and Reef red for actions and selection.
- Square covers, round artist portraits, and compact captions.
- A cover-tinted mini player above flat, labeled navigation.

## Colors

Use [ReefTheme.swift](Reef/Features/Common/ReefTheme.swift) for standard and Increase Contrast variants.

| Role | Use |
| --- | --- |
| Canvas, surface, fill | Page background, quiet chips, and raised controls or empty covers, respectively. |
| White, muted, prompt | Primary text and selected destination, secondary text and inactive destinations, and dark-field placeholders. |
| Accent, accent fill | Bright red for the playing track, the Reef initial, and page Play discs. Use the deeper red behind small white labels on buttons and selected chips. |
| Sheet, outline, chip edge | Queue background, fine separators, and unselected filter borders. |

[ArtworkTint](Reef/Features/Common/ArtworkTint.swift) samples the displayed image without fetching it again. Use its dark tint for the mini player, its shaded gradient for Now Playing, and its lighter variant for lyrics. Keep a neutral fallback when artwork is unavailable. Playback progress is white over a translucent white track.

## Typography

Use San Francisco and Dynamic Type for content. Let the system scale text styles. Use monospaced digits for elapsed and remaining time.

| SwiftUI style | Use |
| --- | --- |
| Bold Title 2 | Shelf headings, Search and Your Library titles, Now Playing title, and lyric lines |
| Bold Title 3 | List headings |
| Callout | Song titles in rows and the Search field |
| Semibold Subheadline | Shelf card titles |
| Footnote | Supporting metadata, filter labels, and mini player text |

The destination strip uses 11 pt labels under 21 pt symbols and supports the large content viewer. Give controls VoiceOver names, selected traits where applicable, and a tap area of at least 44 × 44 pt.

## Layout

Use 16 pt page margins and the 4, 8, 12, 16, and 24 pt spacing scale. Separate Home groups by 28 pt. At standard text size, use 150 pt shelf covers with 12 pt gaps so the next item peeks in. Allow captions to grow below the art. At accessibility sizes, shelf cards widen to 240 pt and Library uses rows.

[BottomBars](Reef/Features/Shell/BottomBars.swift) places Home, Search, Your Library, and Create at equal widths. The first three select native navigation stacks. Tapping the selected destination returns to its root. Search reopens at its field with the query and results preserved. Create opens a naming sheet. Use `clearsBottomBars()` on root and detail pages so the final row scrolls within reach.

## Elevation & Depth

Keep lists flat. Fade the cover color into charcoal below detail headers. Use a soft shadow under centered album art and a smaller shadow under the angled artwork on browse tiles. The player, Queue, Lyrics, and Settings use native sheets.

Search opens and closes with a 200 ms ease-out. Timed lyrics scroll with a 300 ms ease-in-out. Cover tints change with a 350 ms ease-out. Respect Reduce Motion for all three.

## Shapes

Use 4 pt corners on thumbnails and covers, 6 pt on controls, and 8 pt on cards. Show artists as circles in shelves and as a full-width portrait on their page. A filter has a 32 pt capsule inside a larger tap area.

## Components

Use `.reefProminent` for primary text actions, `.reefQuiet` for secondary filled actions, and `.reefIcon` for icon controls. Dim disabled controls and keep their frames stable. Pair active color with a label, symbol, or selected state.

### Find and save music

- **Home** pins only the red R and filters for available music. Leave the trailing edge for scrolling filters. Start All with up to eight personal shortcuts in two columns, followed by Your top mixes and Recents when available. Use compact 86 pt covers for Recents and open its full list with Show all. Follow with song shelves, a featured mix and artist recommendations drawn from listening activity. Omit charts, generic provider playlists and mood tiles. When there is no personal music, offer Find Music in the empty state.
- **Search** starts with a white field and two columns of mood and genre tiles. Show loading feedback until the shared Home feed arrives. Focusing the field reveals a dark input, Cancel, and the named source menu. Changing sources reruns the same query. Find Music on empty Home focuses the field. The bottom Search tab leaves the keyboard closed.
- **Your Library** starts in list view unless the listener saved a grid preference. Keep category filters above separate sort and layout controls. Use three columns in grid view. Keep Liked Songs and Kept Songs distinct.
- **Create** keeps the playlist name visible and blocks edits, duplicate submission, and dismissal during the request. On success, open the playlist in Your Library. On failure, retain the name. If the server may have saved it, ask the listener to check the library before trying again.
- **Settings** opens from the red R on each root page. Group server address and validation separately from connection status and available search sources. Explain that changing servers stops playback.

### Play music

- **Mini player** appears only with a current track. Inset the 56 pt bar by 8 pt on each side. Show a 40 pt cover, two text lines, AirPlay, Like, and Play or Pause. Tap the track to expand it. Swipe left for Next or right for Previous when available.
- **Now Playing** fits a square cover above the metadata, timeline, five transport controls, and footer. Shrink the cover for long titles. Use a white Play disc and keep the Queue action and Lyrics preview easy to reach. Dismissing the player preserves playback.
- **Queue** opens at 62% height and expands for editing. Separate the current song, Next up, and Played. Keep Shuffle and Repeat at the bottom. Reorder and remove individual occurrences, including duplicate songs.
- **Lyrics** keeps the song header, timeline, and Play button visible. Highlight the active line. Drag to pause automatic following, tap Follow Lyrics to resume without seeking, or tap a timed line to seek. In both timelines, discard a cancelled drag or one overtaken by another queue entry.

### Browse details

Place utility actions on the left and Shuffle and a red Play disc on the right. Keep attribution available wherever provider artwork appears.

- **Album** centers the cover above the title, linked artist credits, and numbered songs.
- **Artist** overlays the name on a shaded portrait, then shows Popular tracks and release shelves when available.
- **Playlist** pairs the cover with the name on saved and remote pages. Show Download to Android with progress and recovery when supported. Offer editing and renaming on saved playlists.

### Provenance

The owner selected Spotify’s iPhone screen layouts as the reference and retained Reef red. Reef uses native SwiftUI controls, SF Symbols, and provider artwork. The geometric covers in simulator captures are debug fixtures. Reference screenshots do not ship with the app.

Earlier Reef layouts referenced Mornye’s showcase and spacing. Reef’s SwiftUI, name, and assets are its own. Mornye is © 2026 zarzet, LGPL-3.0-only. [Pinned showcase](https://github.com/mornyeapp/Mornye/blob/fb4945be910b0a7a8cce25eab3d1b3d80b3541e4/assets/readme/showcase-light.png), [pinned layout tokens](https://github.com/mornyeapp/Mornye/blob/fb4945be910b0a7a8cce25eab3d1b3d80b3541e4/lib/theme/app_tokens.dart).

## Do's and Don'ts

### Do

- Do keep playback available across tabs and preserve listening position when sheets close.
- Do name the active source and distinguish likes, queue entries, and downloads to Android.

### Don't

- Don't start a second artwork request to tint a surface.
- Don't retry an uncertain playlist creation automatically.
