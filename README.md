# Experimental

# GPX Appender — QField Plugin

A [QField](https://qfield.org) plugin for importing GPX, KML and GeoJSON files into existing project layers and exporting layers back to GPX, KML or GeoJSON.

---

## Features

### Import
- **Multiple formats, auto-detected** — GPX (`.gpx`), KML (`.kml`) and GeoJSON (`.geojson`/`.json`) are all supported; the format is detected automatically from the file extension (or from the content, for pasted/typed text) — no extra step required
- **Recursive project folder scan** — all `.gpx`, `.kml` and `.geojson`/`.json` files in the project home and every sub-folder are listed in a dropdown automatically when the dialog opens
- **Browse…** — opens the system file picker, so files can come from anywhere on the device (on Android: Downloads, SD card, Google Drive and other providers). QField only lets plugins read files inside the project folder, so the picked file is copied into a hidden `.gpx_appender_tmp` folder in the project, read, and then deleted. Files with an unexpected extension (e.g. `track.xml`) are recognised from their content
- **Paste from clipboard** — paste raw GPX/KML XML or GeoJSON text directly
- **Separate point and line destinations** — a file with both waypoints and tracks imports in one go: pick a layer under **Points →** and another under **Lines →**, or "(don't import)" to skip that kind. Only editable layers of the matching type are offered, and only the rows for what the file contains are shown:
  - Points (GPX `<wpt>`, KML `<Point>`, GeoJSON `Point`/`MultiPoint`) → the point destination; GPX track/route vertices are never turned into points
  - Lines (GPX `<trkseg>`/`<rte>`, KML `<LineString>`, GeoJSON `LineString`/`MultiLineString`) → the line destination
- **Field mapping** — choose which source field populates each layer field, with a separate mapping for each destination; auto-matched by name, fully editable per import. The list of sources depends on the loaded format:
  - GPX — the fixed tag set below
  - KML — `name`, `description`, plus any `<ExtendedData><Data name="...">` attribute names found in the file
  - GeoJSON — every key found across all features' `properties`
  - All formats also offer **filename** and **foldername** to stamp the source file name or its parent folder into any field (foldername is left blank for files picked with **Browse…**, because the system picker doesn't reveal the original folder)
- **Elevation (Z)** — preserved from GPX `<ele>`, KML `<coordinates>` (3rd value) or GeoJSON 3-element coordinates into Z-geometry layers, and dropped automatically for 2D layers (which would otherwise reject the features); M (measure) values are correctly identified and not misread as elevation
- **Accurate results** — features a layer refuses to save (e.g. a required NOT NULL field with no value) are counted and reported separately rather than shown as imported
- **CRS reprojection** — all coordinates are reprojected from WGS 84 to the destination layer CRS
- **Show on map** — draw a file's lines and points over the map without importing anything, e.g. to check a track before importing it or just to follow it. The map zooms to the file and a label at the top names it: tap the name to zoom back to the file, or ✕ to remove it. Nothing is added to the project, and it disappears when QField closes

### Export
- **Choice of file type** — export to GPX, KML or GeoJSON via a "File type" selector
- **Feature checklist** — choose which features to export; tick All or None at once
- **Export Feature… in QField's feature menu** — with a feature open in QField, its ⋮ menu gets an **Export Feature…** entry that opens the Export view with just that feature ticked and the file named after it (point and line layers)
- **Label field** — pick which layer field is used as the checklist label
- **Always saved to the project folder** — type a filename and the file is written to `<project>/GPX/<name>.gpx`, `<project>/KML/<name>.kml` or `<project>/<name>.geojson` depending on the chosen format; a project-root fallback is tried automatically if the format-specific sub-folder does not exist
- **Share or save elsewhere** — on Android, **Share…** hands the file to another app (WhatsApp, email, Google Drive, Quick Share…) and **Save to folder…** copies it to a folder you pick on the device, such as a folder inside Downloads or on an SD card; on desktop, **Copy to folder…** does the same
- **Elevation (Z)** — written as `<ele>` (GPX), the 3rd coordinate value (KML/GeoJSON) for both points and lines
- **Full attribute export** — KML writes every non-empty field as `<ExtendedData><Data>`; GeoJSON writes the full attribute table to `properties`
- **XML/JSON-safe output** — attribute values containing `< > & "` (XML) are properly escaped, and GeoJSON is emitted via `JSON.stringify`

---

## Installation

<img width="150" height="150" alt="QR code linking to the latest GPX_appender_QField.zip" src="install_qr.png" />

The QR code links to `GPX_appender_QField.zip` in the [latest release](https://github.com/TyHol/GPX_appender_QField/releases/latest), so it always installs the newest version.


## Usage

Tap the **GPX Appender** button in the plugins toolbar to open the dialog.

### Import

The dialog opens on the **File** tab. Three tabs organise the workflow:

| Tab | Purpose |
|---|---|
| **File** | Pick a file from the project folder dropdown, browse for one, or paste from clipboard |
| **Content** | View / edit the raw file content (GPX/KML XML or GeoJSON text); scroll to check what was loaded |
| **Field Map** | Assign a source field to each field of the point and line destination layers (one section per destination); auto-populated from field names |

1. On the **File** tab, choose a GPX/KML/GeoJSON file from the dropdown (refreshed automatically on open) or browse/paste — the format is detected automatically
2. Under **Destination layers**, pick a layer for **Points →** and/or **Lines →** — only the kinds the file contains are shown; choose "(don't import)" to skip one
3. Review the **Field Map** tab and adjust any mappings. Give every required (NOT NULL) field a source, or the layer will refuse the features
4. Tap **Import now** (always visible below the tabs; the green **Import** at the top only switches between Import and Export mode) — the status shows how many points and lines went into each layer

To look at a file without importing it, load it (step 1) and tap **Show on map** instead. The dialog closes, the map zooms to the file, and its lines and points are drawn in purple (points labelled with their names). The label at the top of the map names the file: tap the name to zoom back to it, or ✕ to remove it. Showing another file replaces it.

#### File content → destination rules

| File contains | Imported into | Notes |
|---|---|---|
| Points (GPX `<wpt>`, KML `<Point>`, GeoJSON `Point`/`MultiPoint`) | **Points →** layer | Each point → one point feature |
| Lines (GPX `<trk>`/`<rte>`, KML `<LineString>`, GeoJSON `LineString`/`MultiLineString`) | **Lines →** layer | Each track segment/route/linestring → one line feature, carrying the track's or route's own name, description etc. |
| Points + lines | Both | One Import fills both layers; set either destination to "(don't import)" to skip it |

### Export

Tap **Export** at the top of the dialog.

1. Pick the **Layer to export**
2. Choose the **Label field** for the feature checklist (or leave on `(auto)`)
3. Tick the features to include; use **All** / **None** to select quickly
4. Choose the **File type** — GPX, KML or GeoJSON
5. Enter a **File name**
6. Tap one of the buttons at the bottom of the dialog. Each one first saves the file to `<project>/GPX/<name>.gpx`, `<project>/KML/<name>.kml` or `<project>/<name>.geojson` (depending on the type), then:
   - **Save to project** — stops there
   - **Share…** (Android) — opens the Android share sheet so you can send the file with WhatsApp, email, Drive, etc.
   - **Save to folder…** (Android) — opens the Android folder picker and puts a copy in the folder you choose. Android does not allow apps to use the top level of Download (or of internal storage), so choose or create a folder inside it, e.g. `Download/GPX`. Android then asks you to **Allow** access to that folder.
   - **Copy to folder…** (desktop) — asks for a folder and puts a copy there

   If you open the share sheet or folder picker by mistake, press Back. The file stays in the project folder.

To export a single feature, open it in QField (tap it on the map), tap the ⋮ button in the feature form and choose **Export Feature…**. The Export view opens with that feature ticked (at the top of the list) and the file name set from the feature's name; pick the file type and tap **Save to project**, **Share…** or **Save to folder…**. QField has no official way for plugins to add to this menu, so if a QField update changes the menu the entry may not appear; everything else keeps working.

---

## Field mapping sources

The available sources depend on the format of the loaded file.

### GPX

| Source | Description |
|---|---|
| `(ignore)` | Field is left blank |
| `name` | `<name>` tag |
| `time` | `<time>` tag (ISO 8601) |
| `desc` | `<desc>` tag |
| `cmt` | `<cmt>` tag |
| `ele` | `<ele>` elevation in metres |
| `sat` | `<sat>` satellite count |
| `hdop` / `vdop` / `pdop` | Dilution of precision values |
| `sym` | `<sym>` waypoint symbol |
| `type` | `<type>` feature type |
| `fix` | `<fix>` fix type |
| `speed` | `<speed>` |
| `course` | `<course>` |
| `magvar` | `<magvar>` magnetic variation |
| `filename` | Name of the file (without extension) |
| `foldername` | Name of the folder containing the file |

For the **line** destination, the GPX sources are the track's or route's own `name`, `desc`, `cmt` and `type`, plus `time` (the time of its first point), along with `filename` and `foldername`.

### KML

| Source | Description |
|---|---|
| `(ignore)` | Field is left blank |
| `name` | `<name>` tag |
| `description` | `<description>` tag |
| *(per-file)* | One source per `<ExtendedData><Data name="...">` attribute found in the file |
| `filename` | Name of the file (without extension) |
| `foldername` | Name of the folder containing the file |

### GeoJSON

| Source | Description |
|---|---|
| `(ignore)` | Field is left blank |
| *(per-file)* | One source per key found across all features' `properties` |
| `filename` | Name of the file (without extension) |
| `foldername` | Name of the folder containing the file |

---

## Requirements

- QField 3.x
- An open QGIS project with at least one editable Point or Line vector layer

---

## Known limitations

- Polygon layers are not supported by any of the export formats (GPX has no area geometry; KML/GeoJSON polygon export is not implemented)
- M (measure) values cannot be represented in GPX, KML or GeoJSON and are discarded on export
- GeoJSON `MultiPoint`/`MultiLineString` geometries are read on import (each part becomes a separate feature), but export always writes single `Point`/`LineString` geometries
- Android does not let apps save to the top level of Download or internal storage, so **Save to folder…** needs a sub-folder (e.g. `Download/GPX`)

---

## License

GPLv3

## Author

Tony Holmes — [github.com/TyHol](https://github.com/TyHol)
