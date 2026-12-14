# God's Music Controller

Control the music player on your computer from an E Ink screen: large cover art, track title and artist, progress bar and volume, skip, play and pause. A small helper in `project-files/docs/mac-helper/` runs on your Mac and talks to the player; the app settings hold its address, screen orientation and cover style. Published on the InkApp store (store build 0.2.39; this export is the Studio source). Note: the feedback QR asset was removed from this public copy, so the QR entry needs your own image if you rebuild it.

## Device and platform

Built for the XTEINK X4 Pro E Ink reader (InkApp devices such as S4 and X4 Classic where supported), written in Lua on the InkApp AI Studio platform. Current version: 0.2.35 (see `project-files/manifest.json`).

## Structure

- `project-files/` — the app source (Lua). Entry point and modules live here; `manifest.json` describes the app.
- `assets/` — icons and artwork in raw and `.xic` runtime form.
- `xtapp-studio/` — Studio project metadata from the export, kept so the project can be re-imported into InkApp AI Studio.

## Status

Maintained by Mark. Exported from InkApp AI Studio for open-source release; the feedback QR asset was removed from this public copy.

## License

MIT
