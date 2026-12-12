# Source logos

The Search source strip shows each source as its logo (`Reef/Features/Search/SourceLogo.swift`), drawn from
`Reef/Resources/SourceLogos.xcassets` (`source-logo-<key>`). Every logo is packaged in the app: none is fetched at run
time, and no extension or site JavaScript was run to get them. A source key the app doesn't know gets a plain SF Symbol
(`music.note`), never a made-up mark.

All names and logos are trademarks of their owners and are shown only to identify the source a search uses. Reef is
not affiliated with or endorsed by any of them.

## Where each logo comes from

Fetched 2026-10-25. SHA-256 is of the original file as downloaded or extracted.

| Key | Source | Asset | Original | License / terms | SHA-256 (original) |
| --- | --- | --- | --- | --- | --- |
| `yt` | YouTube | SVG, composed | Simple Icons 16.35.0 `icons/youtube.svg`, from YouTube brand resources (https://www.youtube.com/howyoutubeworks/resources/brand-resources/#logos-icons-and-colors) | Simple Icons package CC0-1.0; mark: YouTube brand guidelines (same URL) | `5038808acbbc4e6edda16cbeb1cc6dec80e4e4ee4e227e039c41229fa222aa8c` |
| `mc` | Monochrome | SVG, unchanged | https://raw.githubusercontent.com/monochrome-music/monochrome/cedea44d2532efd8f3645860ae80ccb6bb61f20f/images/monochrome_icon.svg | Project Apache-2.0 (https://github.com/monochrome-music/monochrome) | `54c620010181d748cb19cb81d2bf9e99236336e9fce61b717935dc896cd44297` |
| `nd` | Navidrome (Library) | PNG 144 px from 180 px | https://raw.githubusercontent.com/navidrome/navidrome/ec2e0a9ea9cd7c2f08f930fc0579b991e1fe0900/ui/public/apple-touch-icon-180x180.png | Project GPL-3.0 (https://github.com/navidrome/navidrome) | `41704f8f32f639b9c076f8330b4bdfa9d1dfda367f3a5d108b8d8b0d7bb44f08` |
| `js` | JioSaavn | PNG 128 px, unchanged pixels | `icon.png` inside `jiosaavn.sflx` 1.0.8 (https://raw.githubusercontent.com/spotiflacapp/SpotiFLAC-Extension/main/extensions/jiosaavn.sflx; the registry's `icon_url` names the same icon) | Extension repo LGPL-3.0; mark: JioSaavn trademark | `a7a6b2628139b6e1c7bf8321e2436d3839790d448bc4b2fda7320f47ac5d1665` |
| `sp` | Spotify | SVG, composed | Simple Icons 16.35.0 `icons/spotify.svg`, from https://developer.spotify.com/documentation/general/design-and-branding/#using-our-logo | Simple Icons package CC0-1.0; mark: Spotify design guidelines (same URL) | `b9ec9bec7769c35643981586d6ea0d675aaf3871b32f8a291bcac7a87fff0bc1` |
| `ap` | Apple Music | SVG, composed | Simple Icons 16.35.0 `icons/applemusic.svg`, from https://www.apple.com/itunes/marketing-on-music/identity-guidelines.html#apple-music-icon | Simple Icons package CC0-1.0; mark: Apple Music identity guidelines (same URL) | `365264bcf032a1acb6f18554cf7d34b1b2a75f7e571848629173bbfd0e1cadbb` |
| `bg` | Bugs | PNG 144 px from 512 px | `icon.png` inside `bugs-music.sflx` 2.0.2 (https://raw.githubusercontent.com/spotiflacapp/SpotiFLAC-Extension/main/extensions/bugs-music.sflx) | Extension repo LGPL-3.0; mark: NHN Bugs trademark | `eff60ce9a3912cbfb79ed17df74dfea00b980ced382160ac3c94c37dcca3ad9c` |
| `ml` | Melon | PNG 144 px from 512 px | `icon.png` inside `melon-music.sflx` 2.0.2 (https://raw.githubusercontent.com/spotiflacapp/SpotiFLAC-Extension/main/extensions/melon-music.sflx) | Extension repo LGPL-3.0; mark: Kakao Entertainment trademark | `fc05fc2b181b78b1523ba760a0240c13848cd135fc8555c7960b639c00b000e3` |
| `gn` | Genie | PNG 144 px from 512 px | `icon.png` inside `genie-music.sflx` 2.0.2 (https://raw.githubusercontent.com/spotiflacapp/SpotiFLAC-Extension/main/extensions/genie-music.sflx) | Extension repo LGPL-3.0; mark: Genie Music Corporation trademark | `3aa085bb3477d6cf89387bc8b79967e13e880054adbb3f3b60687d1c802c0ba0` |
| `sc` | SoundCloud | SVG, composed | Simple Icons 16.35.0 `icons/soundcloud.svg`, from https://press.soundcloud.com | Simple Icons package CC0-1.0; mark: SoundCloud brand terms (same URL) | `02bac3d2cb8c1091aeae61219803dadbb4364dd636e50f60567d25dfcde7c12c` |
| `am` | Amazon Music | PNG 144 px from 256 px | Amazon Music's own touch icon, https://m.media-amazon.com/images/G/01/music/logo/1.0/smile_256x256.png (linked as `apple-touch-icon` from https://music.amazon.com) | Amazon trademark; official site asset | `9a6cdd2eaa44353c9ed17b6cce1f1283537d444f9aae7b8412bfc82c7ab8673f` |
| `dz` | Deezer | SVG, composed | Simple Icons 16.35.0 `icons/deezer.svg`, from https://deezerbrand.com/document/37#/-/logo | Simple Icons package CC0-1.0; mark: Deezer brand guidelines (same URL) | `928ee1c513ccf49c125956f8cb300558701a112eb2adaede966d032408cc480c` |
| `qb` | Qobuz | SVG, unchanged | Qobuz's own favicon, https://static.qobuz.com/images/favicon/favicon.svg (linked from https://www.qobuz.com) | Qobuz trademark; official site asset | `59f10306a0b221bb0ab7dc6e6972426ddfdbe8ca536b8860fd62c31de6926837` |
| `td` | TIDAL | SVG, composed | Simple Icons 16.35.0 `icons/tidal.svg`, from https://tidal.com/press | Simple Icons package CC0-1.0; mark: TIDAL press terms (same URL) | `99f2c0efba4e756b58da03fa35b5d163f1033e77671f1bf2931df29f8694e4af` |

Simple Icons 16.35.0: https://registry.npmjs.org/simple-icons/-/simple-icons-16.35.0.tgz (tarball sha256
`20ebead4f6bc93464812a5e260d19fc4d84772e5eeff69a6fbea263ca2441c5f`); only its `icons/*.svg` files and metadata JSON
were read. The Simple Icons disclaimer applies: the package is CC0, the marks stay their owners'.

The four Korean/Indian catalog icons were extracted (as data, with `unzip`) from the extension packages listed in the
extension registry (`registry.json`, entries `bugs-music` sha256 `6df0a1f302569506f5ea3eadf4aad8d40756710bc69c86bb2fab55fc4e693cee`,
`genie-music` `5527c6b976243b8eea8e2c52ecbb9554d26246499f9b21ac017767a54c93a937`, `melon-music`
`ef27c033bd6f14ad1bd8c98b9980c26d40b37d829b1c40f07712a031f9ea87ce`, `jiosaavn`
`5c2f82768f5b4851b78a2a679d3f223d365b18a502829a29f29aedbbbbf0b55c`; each package hash matched). They are the services'
own app icons. The `ytmusic-spotiflac` package's `icon.jpg` was not used: it is that extension's download glyph, not
YouTube's mark.

## "Composed" SVGs

A Simple Icons glyph is one-colour path data. Each composed SVG keeps that path data byte for byte and places it,
scaled and centred, on a square tile in the brand's own colours (the hex Simple Icons records for the brand):

| Key | Tile | Glyph |
| --- | --- | --- |
| `yt` | white | `#FF0000` (the play triangle is the white tile) |
| `sp` | black | `#1ED760` |
| `ap` | white square inside the glyph | `#FA243C` (the note is the white tile) |
| `sc` | `#FF5500` | white |
| `dz` | black | `#A238FF` |
| `td` | black | white |

The app clips every logo to the same rounded square and adds a hairline `ReefTheme.outline` edge, so the black and
white tiles keep an edge in dark and light mode. The picked source gets the accent (Apple Music red) ring and checkmark.

## Updating

Replace the file inside `source-logo-<key>.imageset`, keep `Contents.json` (SVGs set
`preserves-vector-representation`), and update this table with the new URL, license and hash.
