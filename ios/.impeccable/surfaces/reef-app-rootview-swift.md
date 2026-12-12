---
version: 1
slug: "reef-app-rootview-swift"
primary_target: "Reef/App/RootView.swift"
related_targets: ["Reef/Features/Home/HomeView.swift","Reef/Features/Search/SearchView.swift","Reef/Features/Library/LibraryView.swift","Reef/Features/Player/NowPlayingView.swift"]
---

# Reef for iPhone

Mode: Operate. The listener uses Reef to find a track, listen, and manage a collection on their server. The redesign covers Home, Search, Library, Now Playing, queue, lyrics, browsing details, and Settings. Preserve existing server-backed functions and native navigation. Test with Reef fixtures on compact and standard iPhones.

## Direction contract

**THESIS:** Familiar music shelves lead with music. Give Search and Library direct entry and keep the current track within reach while the listener moves around.

**OWN-WORLD:** Dark-only charcoal canvas `#0B0B0D` and matte `#1B1B1E` surfaces, white type, album artwork, and red `#FF394F` for active controls and progress. Native iOS tabs, controls, and sheet transitions. Keep white text readable and use the semantic selection, loading, error, and disabled states in addition to color.

**STORY:** Enter Home to reach music or open Search. Identify the active search source and get to playable results quickly. Open Library to find liked songs, playlists, or downloads. Open the player, queue, and lyrics without losing the browsing context.

**FIRST VIEWPORT:** Follow the selected Familiar Shelves sketch: Home title and search at the top, a compact shortcut group, then visible covers with captions. A persistent mini player and native tabs anchor the bottom. Recover vertical space by reducing header boilerplate and keeping shortcuts compact. The red progress hairline follows the current track between compact and full playback views.

**FORM:** Familiar Shelves, the owner-selected canon option, seed:28a0cb3a38622324. Sketch `.impeccable/mocks/decision/dark-canon.html`. Code-led.

**FINISH:** "unreviewed and undocumented is unfinished; this build ends with the finish review, the verdict, DESIGN.md, and every shipping raster carrying its provenance".
