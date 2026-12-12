# Reef for iPhone

<!-- impeccable:product-schema 1 -->

## Platform

ios

## Users

Listeners who use Reef on iPhone to find music, play it, and build a collection on their own server.

## Product Purpose

Reef brings music discovery, listening, and collection management into one iPhone app. The redesign gives equal weight to getting to music and controlling playback, finding music across sources, and managing saved music, playlists, and downloads.

## Positioning

Reef searches a listener's enabled sources and their Navidrome library. A listener can stream a result or download an eligible track to their Reef server, where it becomes part of their music collection.

## Operating Context

- Home presents server-provided picks and lets a listener resume the current track.
- Search supports songs, artists, albums, playlists, lyrics, and pasted links through the enabled sources. Recent searches and suggestions help listeners return to prior queries.
- The mini player follows the listener across tabs. Now Playing contains transport controls, queue, lyrics, and AirPlay when available.
- Library brings together liked songs, downloads, playlists, and recent server albums. Downloads run on the server and expose progress and recovery states in the app.
- Settings manages the Reef server connection and shows its status and search sources.

## Capabilities and Constraints

- This redesign covers Reef's native SwiftUI app for iPhone on iOS 26 or later.
- Search capabilities depend on which sources the Reef server has enabled. Downloads require an eligible source and a configured destination.
- A listener's likes, downloads, and playlists reflect confirmed server state. Connection errors and failed actions must leave listeners with a legible state and an available recovery action when supported.

## Product Principles

- Keep playback controls within reach while listeners browse, search, and manage their library.
- Make source choice visible when it changes results or available actions.
- Make it easy to distinguish a like, a queued track, and a downloaded copy.

## Brand Commitments

The iPhone redesign uses dark mode only, with red accents and white text. Keep surfaces clean and motion smooth.

## Accessibility & Inclusion

Support VoiceOver, Dynamic Type, Increase Contrast, and Reduce Motion. Keep primary controls reachable on compact iPhone screens.

## Evidence on Hand

`ios/README.md` documents native capabilities and constraints. `ios/Reef/Support/Fixtures/` supplies synthetic data and a silent media engine for simulator comparisons.
