---
name: Reef for iPhone
description: Dark music shelves and native playback controls.
colors:
  canvas: "#0B0B0D"
  surface: "#1B1B1E"
  fill: "#2A2A2E"
  outline: "#36363B"
  accent: "#FF394F"
  tab-accent: "#FF727E"
  accent-fill: "#E0253C"
  prompt: "#B8B8BE"
---

# Reef iPhone design system

## Overview

Familiar Shelves leads with music and keeps playback within reach. Artwork supplies color. Reef uses dark appearance throughout its native iOS 26 app, including sheets and alerts.

## Colors

Use canvas for pages, surface for fields and the mini player, fill for quiet controls and empty covers, and outline for separators. Use accent for active glyphs and progress, accent fill behind white labels, tab accent for the native selection, and prompt for placeholders. Pair color with a label or glyph. Use semantic text and the Increase Contrast variants in [ReefTheme.swift](Reef/Features/Common/ReefTheme.swift).

## Typography

Use San Francisco and Dynamic Type. Use native large inline titles on Home and Library, bold Title 2 for shelves and detail titles, and bold Title 3 for list headings. Use semibold Subheadline for card titles and monospaced digits for time.

## Layout

Use 4, 8, 12, 16, and 24 pt spacing and 44 pt minimum targets. On Home, compact shortcuts leave room for cover captions above the mini player. Library uses rows at accessibility text sizes. Keep the final row clear of the tab accessory.

## Shapes

Use 8 pt thumbnail, 12 pt cover, 16 pt control, and 20 pt card radii. Use capsule category chips and circular artist art. Keep native tabs, stack navigation, and sheets.

## Components

- Use `ShelfSection` and `CardTile` for artwork shelves, and `TrackRow` for artwork, title, artist, and actions.
- Keep the Search field above results. Use one native menu with the selected source name and logo. Show filters where supported.
- Use one View options menu for Library sort and list or grid layout.
- Keep the mini player across tabs. Its track area opens Now Playing. Use named Queue and Lyrics controls and native AirPlay. Timed lyrics stop following during a drag and resume with Follow Lyrics. Respect Reduce Motion for artwork scaling and synced lyrics.
- Use `.reefProminent`, `.reefQuiet`, and `.reefIcon` for actions. Distinguish liked, queued, and downloaded. Name Android as the download destination and show recovery near errors.

## Provenance

Earlier Reef layouts referenced Mornye’s showcase and spacing. Reef’s SwiftUI, name, and assets are its own. Mornye is © 2026 zarzet, LGPL-3.0-only. [Pinned showcase](https://github.com/mornyeapp/Mornye/blob/fb4945be910b0a7a8cce25eab3d1b3d80b3541e4/assets/readme/showcase-light.png), [pinned layout tokens](https://github.com/mornyeapp/Mornye/blob/fb4945be910b0a7a8cce25eab3d1b3d80b3541e4/lib/theme/app_tokens.dart).
