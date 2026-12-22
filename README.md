# Experimental

# GPX Appender — QField Plugin

A [QField](https://qfield.org) plugin for importing GPX, KML/KMZ, GeoJSON, CSV, GeoPackage, Shapefile and MapInfo files into existing project layers, and exporting layers to the same formats.

---

## Features

### Import
- **Multiple formats, auto-detected** — GPX (`.gpx`), KML (`.kml`), GeoJSON (`.geojson`/`.json`) and CSV (`.csv`) are read as text; KMZ (`.kmz`), GeoPackage (`.gpkg`), Shapefile (`.shp`), MapInfo (`.tab`) and zipped Shapefile/MapInfo (`.zip`) are read with GDAL (QField 4.0+). The format is detected automatically from the file extension (or from the content, for pasted/typed text) — no extra step required
- **CSV** — points from latitude/longitude columns (WGS 84; also `lat`/`lon`/`lng`, or `x`/`y`, plus an optional `elevation`/`ele`/`alt` column) or points and lines from a WKT column (`wkt`, `geometry`, `geom`…). Comma, semicolon, tab or `|` separated, quoted cells and decimal commas (`53,27`) are all handled
- **GeoPackage, KMZ, Shapefile, MapInfo** — every layer in the file is read and converted to GeoJSON in WGS 84, which is what the **Content** tab then shows; Field Map, Show on map and Import work exactly as for a GeoJSON file. A Shapefile or MapInfo file is really several files (`.shp` + `.shx` + `.dbf` + `.prj`…), so to pick one with **Browse… → Device folders…** zip the parts together (at the top level of the zip) and pick the `.zip`; from **Browse… → Project folder…** the `.shp`/`.tab` can be picked directly. Polygons are skipped (with a count), as only point and line layers can be import targets
- **One Browse… button** with these sources:
  - **Project folder…** — every supported file in the project folder and its sub-folders, found automatically
  - **Device folders…** — the system file picker, so files can come from anywhere on the device (on Android: Downloads, SD card, Google Drive and other providers). QField only lets plugins read files inside the project folder, so the picked file is copied into a hidden `.gpx_appender_tmp` folder in the project, read, and then deleted (a copy is kept for the recent list — see below). Files with an unexpected extension (e.g. `track.xml`) are recognised from their content
  - **Received via Quick Share…** (Android) — the same file picker, for a file another phone sent with Quick Share (it lands in `Download/Quick Share`, or `Download` on older phones)
  - **Clipboard** — raw GPX/KML XML, GeoJSON or CSV text
  - **Scan QR code…** — QField's code reader, to take features from QR codes shown by GPX Appender on another phone (no signal needed — see Export). A single code holding GPX/KML/GeoJSON/CSV text or a `geo:` location is loaded too
- **Recent sources** — the last 5 files, clipboard texts or QR transfers loaded in the project are listed at the top of the **Browse…** menu, so the same one can be loaded again in one tap. Files picked with **Device folders…**, pasted text and scanned features are kept as copies in a hidden `.gpx_appender_recent` folder in the project (files up to 20 MB); **Clear recent list** at the bottom of the menu forgets them and deletes the copies
- **Separate point and line destinations** — a file with both waypoints and tracks imports in one go: pick a layer under **Points →** and another under **Lines →**, or "(don't import)" to skip that kind. Only editable layers of the matching type are offered, and only the rows for what the file contains are shown:
  - Points (GPX `<wpt>`, KML `<Point>`, GeoJSON `Point`/`MultiPoint`) → the point destination; GPX track/route vertices are never turned into points
  - Lines (GPX `<trkseg>`/`<rte>`, KML `<LineString>`, GeoJSON `LineString`/`MultiLineString`) → the line destination
- **Update or replace instead of adding (optional, off by default)** — switch on **Update / replace on import** in the plugin's settings to get a **Mode** choice: **Add new only**, **Update + add**, **Update only** or **Replace layer contents**, with features matched on a field you choose. See [Updating or replacing features](#updating-or-replacing-features-optional)
- **Field mapping** — choose which source field populates each layer field, with a separate mapping for each destination; auto-matched by name, fully editable per import. The list of sources depends on the loaded format:
  - GPX — the fixed tag set below
  - KML — `name`, `description`, plus any `<ExtendedData><Data name="...">` attribute names found in the file
  - GeoJSON, GeoPackage, KMZ, Shapefile, MapInfo — every attribute found across all features
  - CSV — every column of the header row
  - Layer id fields (`fid`, `ogc_fid`, `uuid`) are never auto-matched, so re-importing an exported file doesn't duplicate ids; map them by hand if you really want them copied
  - All formats also offer **filename** and **foldername** to stamp the source file name or its parent folder into any field (foldername is left blank for files picked with **Browse…**, because the system picker doesn't reveal the original folder)
- **Elevation (Z)** — preserved from GPX `<ele>`, KML `<coordinates>` (3rd value) or GeoJSON 3-element coordinates into Z-geometry layers, and dropped automatically for 2D layers (which would otherwise reject the features); M (measure) values are correctly identified and not misread as elevation
- **Accurate results** — features a layer refuses to save (e.g. a required NOT NULL field with no value) are counted and reported separately rather than shown as imported
- **CRS reprojection** — all coordinates are reprojected from WGS 84 to the destination layer CRS
- **Show on map** — draw a file's lines and points over the map without importing anything, e.g. to check a track before importing it or just to follow it. The map zooms to the file and a label at the top names it, with buttons to work with it:
  - **tap the name** — zoom back to the file (and show it again if hidden)
  - **eye** — hide the drawing without forgetting the file; tap again to show it
  - **import (down arrow)** — reopen the dialog with the file loaded, ready for **Import now** into your layers. The toolbar button does the same while a file is shown, so the file doesn't have to be picked again
  - **✕** — remove it from the map

  Nothing is added to the project until you import, and the drawing disappears when QField closes

### Export
- **Choice of file type** — the "File type" selector offers:
  - **GPX**, **KML**, **GeoJSON** — written by the plugin in WGS 84 (point and line layers)
  - **CSV** — every attribute plus WGS 84 coordinates: `latitude`/`longitude` (and `elevation`) columns for points, a `wkt` column for lines. UTF-8 with a byte-order mark, so Excel shows accented text correctly; opens in Google Sheets and QGIS too
  - **KMZ**, **GeoPackage**, **Shapefile**, **MapInfo** — written by QGIS itself (QField 4.2+), with every attribute; GeoPackage, Shapefile and MapInfo keep the layer's coordinate system, KMZ is in WGS 84. These also export **polygon** layers
- **Feature names** — GPX waypoints/tracks and KML placemarks take their name from a `name`/`label` field, or else from the feature's display name in QField (the layer's display expression)
- **Feature checklist** — choose which features to export; tick All or None at once
- **Two-step export** — first the layer and the features to export; then **Export…** shows the file type, file name and where the file goes, so they are never buried below a long feature list
- **Export from QField's feature menus** — **Export Feature…** in an open feature's ⋮ menu, and **Export Selected Feature(s)…** in the feature list's ⋮ menu to put several selected features into one file. Both go straight to the file type, file name and where the file goes (point and line layers; polygon layers too on QField 4.2+). Either entry can be switched off in the plugin's settings
- **Export a whole layer from the layer panel** — long-press a layer in QField's legend and tap **Export Layer…** under **Setup tracking**; it goes straight to the export options for every feature of the layer
- **Label field** — pick which layer field is used as the checklist label; `(auto)` shows the feature names QField shows (the layer's display expression), or a name-like field when that is only an ID code
- **Always saved to the project folder** — type a filename and the file is written to `<project>/GPX/` (GPX), `<project>/KML/` (KML, KMZ), `<project>/Exports/` (CSV, GeoPackage, Shapefile, MapInfo) or the project folder itself (GeoJSON); the folder is created if needed
- **Share or save elsewhere** — on Android, **Share…** hands the file to another app (WhatsApp, email, Google Drive, Quick Share…) and **Save to folder…** copies it to a folder you pick on the device, such as a folder inside Downloads or on an SD card; on desktop, **Copy to folder…** does the same. A Shapefile or MapInfo export is several files: **Share…** sends them together as one `.zip`, and **Save to folder…** copies them all
- **Send without signal** — **Quick Share…** (Android) saves the file and opens the share sheet to send it to a nearby Android phone over Bluetooth/Wi-Fi Direct; **QR code…** shows a few point or line features as QR codes (up to 10, cycling on screen) for another phone running GPX Appender to scan — no file and no network. If the selection is too big for QR codes, it says how many codes it would need and how many of the features fit
- **Elevation (Z)** — written as `<ele>` (GPX), the 3rd coordinate value (KML/GeoJSON) for both points and lines
- **Full attribute export** — KML writes every non-empty field as `<ExtendedData><Data>`; GeoJSON writes the full attribute table to `properties`; CSV, KMZ, GeoPackage, Shapefile and MapInfo carry every field (Shapefile cuts field names to 10 characters)
- **XML/JSON-safe output** — attribute values containing `< > & "` (XML) are properly escaped, and GeoJSON is emitted via `JSON.stringify`

---

## Installation

<img width="150" height="150" alt="QR code linking to the latest GPX_appender_QField.zip" src="install_qr.png" />

The QR code links to `GPX_appender_QField.zip` in the [latest release](https://github.com/TyHol/GPX_appender_QField/releases/latest), so it always installs the newest version.

### Test version (`dev` branch)

<img width="150" height="150" alt="QR code linking to GPX_appender_QField.zip on the dev branch" src="install_qr_dev.png" />

This QR code installs the newest test build from the [`dev` branch](https://github.com/TyHol/GPX_appender_QField/tree/dev), ahead of the next release. Scan the release QR code above to go back to the released version. A new test build can take up to 5 minutes to appear after it is pushed.


## Usage

Tap the **GPX Appender** button in the plugins toolbar to open the dialog.

### Import

The dialog opens on the **File** tab. Three tabs organise the workflow:

| Tab | Purpose |
|---|---|
| **File** | **Browse…** to load a file from the project folder or the device, text from the clipboard, or features from QR codes |
| **Content** | (Once a file or clipboard text is loaded, like **Field Map**.) View / edit the raw file content (GPX/KML XML, GeoJSON or CSV text; GeoPackage, KMZ, Shapefile and MapInfo files are shown converted to GeoJSON); scroll to check what was loaded |
| **Field Map** | Assign a source field to each field of the point and line destination layers (one section per destination); auto-populated from field names |

1. On the **File** tab, tap **Browse…** and choose a recent source, **Project folder…** (then the file), **Device folders…**, **Received via Quick Share…**, **Clipboard** or **Scan QR code…** — the format is detected automatically
2. Under **Destination layers**, pick a layer for **Points →** and/or **Lines →** — only the kinds the file contains are shown; choose "(don't import)" to skip one
3. Review the **Field Map** tab and adjust any mappings. Give every required (NOT NULL) field a source, or the layer will refuse the features
4. Tap **Import now** (always visible below the tabs; the green **Import** at the top only switches between Import and Export mode) — the status shows how many points and lines went into each layer

#### Updating or replacing features (optional)

Normally every feature in the file is added to the layer. To change features that are already there instead, switch on **Update / replace on import** in the plugin's settings (see [Settings](#settings)). A **Mode** choice then appears under **Destination layers**:

| Mode | What happens |
|---|---|
| **Add all** | Every feature in the file is added (the normal behaviour) |
| **Add new only** | Features already in the layer are skipped, so importing the same file again doesn't add them twice |
| **Update + add** | Features already in the layer get the file's values; the rest are added |
| **Update only** | Only features already in the layer are changed; nothing is added |
| **Replace layer contents** | The file's features are added, then everything that was in the layer before is deleted |

- **Match points on / Match lines on** — which layer field decides that a feature is "already in the layer": a file feature and a layer feature match when that field has the same value. Only fields with a source on the **Field Map** are offered (e.g. `name`, or `uuid` if you map it from a file exported from this layer). Numbers match as numbers (`5` = `5.0`); text must match exactly, apart from leading/trailing spaces
- A value that matches **more than one** feature in the layer is ambiguous: those features are left alone and counted in the summary
- **Updating** writes the file's values into the mapped fields only. A field with no value in the file keeps its value, and nothing is written for a feature whose values are already the same, so unchanged features don't create edits (or QFieldCloud changes)
  - **Also move / redraw matched features** — also replace the geometry with the file's (off: positions and shapes stay as they are)
  - **Only fill fields that are empty** — leave values that are already filled in
- **Replace layer contents** asks for confirmation first, showing how many features will go. The file's features are added before anything is deleted, and the old ones are deleted only if all of them were added. As when deleting in QField, records linked to a deleted feature through the project's relations (e.g. child tables) are deleted with it. This can't be undone
- Updates and deletions are made the same way as edits in QField, so layer locks apply and QFieldCloud records them
- The status lists what happened for each layer, e.g. `'Waypoints', point(s): 2 added, 5 updated, 12 already up to date.`

To look at a file without importing it, load it (step 1) and tap **Show on map** instead. The dialog closes, the map zooms to the file, and its lines and points are drawn in purple (points labelled with their names). The label at the top of the map names the file: tap the name to zoom back to it, the eye to hide or show it, the down arrow to open the dialog with it loaded (pick the destination layers and tap **Import now** to keep it), or ✕ to remove it. While a file is shown, the toolbar button also opens the dialog with it loaded. Showing another file replaces it.

#### File content → destination rules

| File contains | Imported into | Notes |
|---|---|---|
| Points (GPX `<wpt>`, KML `<Point>`, GeoJSON `Point`/`MultiPoint`, CSV latitude/longitude or WKT `POINT`, point layers of GeoPackage/KMZ/Shapefile/MapInfo) | **Points →** layer | Each point → one point feature |
| Lines (GPX `<trk>`/`<rte>`, KML `<LineString>`, GeoJSON `LineString`/`MultiLineString`, CSV WKT `LINESTRING`/`MULTILINESTRING`, line layers of GeoPackage/KMZ/Shapefile/MapInfo) | **Lines →** layer | Each track segment/route/linestring (or part of a multi-line) → one line feature, carrying the track's or route's own name, description etc. |
| Points + lines | Both | One Import fills both layers; set either destination to "(don't import)" to skip it |
| Polygons | — | Skipped; the status says how many |

### Export

Tap **Export** at the top of the dialog.

1. Pick the **Layer to export**
2. Choose the **Label field** for the feature checklist (or leave on `(auto)`)
3. Tick the features to include; use **All** / **None** to select quickly
4. Tap **Export…** at the bottom of the dialog. The export options open (**Back** returns to the feature list):
5. Choose the **File type** — GPX, KML, KMZ, GeoJSON, CSV, GeoPackage, Shapefile or MapInfo (polygon layers: KMZ, GeoPackage, Shapefile, MapInfo)
6. Check the **File name** — it is the layer's name unless you type another
7. Tap one of the buttons. Each one first saves the file in the project folder — `GPX/`, `KML/`, `Exports/` or the project folder itself, depending on the type (see Features above) — then:
   - **Save to project** — stops there
   - **Share…** (Android) — opens the Android share sheet so you can send the file with WhatsApp, email, Drive, etc. (Shapefile and MapInfo go as one `.zip`)
   - **Save to folder…** (Android) — opens the Android folder picker and puts a copy in the folder you choose. Android does not allow apps to use the top level of Download (or of internal storage), so choose or create a folder inside it, e.g. `Download/GPX`. Android then asks you to **Allow** access to that folder.
   - **Copy to folder…** (desktop) — asks for a folder and puts a copy there
   - **Quick Share…** (Android) — opens the share sheet like **Share…**; choose **Quick Share** there to send the file to a nearby Android phone, which works without mobile signal or Wi-Fi (see below)
   - **QR code…** — doesn't write a file: shows the ticked features as QR codes for another phone to scan (see below)

   If you open the share sheet or folder picker by mistake, press Back. The file stays in the project folder.

To export a single feature, open it in QField (tap it on the map), tap the ⋮ button in the feature form and choose **Export Feature…**. The export options open showing the feature and its layer, with the file name set from the feature's name; pick the file type and tap **Save to project**, **Share…** or **Save to folder…**.

To export several features to one file, select them in QField's feature list (⋮ → **Toggle Feature Selection**, then tick the features), tap ⋮ again and choose **Export Selected Feature(s)…**. The export options list the selected features and name the file after the layer (e.g. `Waypoints_3_features`). A file holds one layer, so if the selection spans several layers only the first layer's features are exported (the options say how many were left out). QField's selection is left as it was.

To export a whole layer, open the layer list (the ☰ button), long-press (or double-tap) the layer and tap **Export Layer…** in the panel that opens, below **Setup tracking**. The export options open showing the layer and its feature count, with the file name set to the layer name. **Close** returns to the layer panel. The button is shown for point and line layers (polygon layers too on QField 4.2+), not for groups, raster layers or the symbol entries under a layer.

QField has no official way for plugins to add to these menus or the layer panel, so if a QField update changes them the entries may not appear; everything else keeps working.

#### Sending features with no signal

**Quick Share** (Android to Android, any amount of data): on the sending phone, export with **Quick Share…** and pick **Quick Share** in the share sheet, then the receiving phone (it must be visible to nearby devices — swipe down → Quick Share). On the receiving phone, accept the file; Android saves it in the **Quick Share** folder inside **Download** (older phones: in **Download** itself). Then in GPX Appender on that phone: **Browse… → Received via Quick Share…**, open **Download → Quick Share** and pick the file (it is usually at the top of **Recent** in the picker too).

**QR codes** (a few features, any two phones with QField and GPX Appender):

1. On the sending phone, tick the features (or use **Export Feature…** / **Export Selected Feature(s)…**), go on to the export options and tap **QR code…**. Point and line layers only.
2. The codes appear one at a time; with more than one they change every 2 seconds (**Pause**, **Previous** and **Next** step through them by hand). Turn the screen brightness up.
3. On the receiving phone: **Browse… → Scan QR code…** and hold the camera on the sending screen. The reader's text line counts the codes read (`GPX Appender: 2 of 4 codes read`); they can be read in any order. When all are read the reader closes and the features load on the **Content** tab as GeoJSON — then set the destination layers and **Import now** as usual.

A transfer holds up to 10 codes of about 460 characters — roughly 25–30 points with a dozen fields, fewer with long text, or a track of several hundred vertices. When the selection is too big, the export options say so, e.g. *"these 45 features would need about 15 codes, and up to 10 can be shown. About 27 of them fit"*; untick some or use Quick Share. Fields that are empty in every sent feature are left out.

### Settings

In QField's plugin list (main menu → **Plugin Manager**), tap the settings button next to GPX Appender to switch **Export Feature…** and **Export Selected Feature(s)…** (QField's ⋮ menus) and **Export Layer…** (the layer panel) on or off. All are on by default; the change applies straight away and is remembered.

The same dialog has **Update / replace on import** (off by default), which adds the **Mode** choice to Import — see [Updating or replacing features](#updating-or-replacing-features-optional).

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

### GeoJSON, GeoPackage, KMZ, Shapefile, MapInfo

| Source | Description |
|---|---|
| `(ignore)` | Field is left blank |
| *(per-file)* | One source per attribute (GeoJSON `properties` key) found across all features; KMZ also gives `Name` and `description` |
| `filename` | Name of the file (without extension) |
| `foldername` | Name of the folder containing the file |

### CSV

| Source | Description |
|---|---|
| `(ignore)` | Field is left blank |
| *(per-file)* | One source per column of the header row (except the WKT column) |
| `filename` | Name of the file (without extension) |
| `foldername` | Name of the folder containing the file |

---

## Requirements

- QField 3.x for GPX, KML, GeoJSON and CSV; QField 4.0+ to import GeoPackage, KMZ, Shapefile and MapInfo; QField 4.2+ to export KMZ, GeoPackage, Shapefile and MapInfo (the dialog only offers what the running QField can do)
- An open QGIS project with at least one editable Point or Line vector layer

---

## Known limitations

- Polygon layers can only be exported to KMZ, GeoPackage, Shapefile and MapInfo (GPX has no area geometry; the plugin's own KML/GeoJSON/CSV writers handle points and lines), and polygons are never imported
- M (measure) values cannot be represented in GPX, KML, GeoJSON or CSV and are discarded on export
- `MultiPoint`/`MultiLineString` geometries are read on import (each part becomes a separate feature); the GPX, KML and GeoJSON exports write only the first part of a multi-part line (CSV, KMZ, GeoPackage, Shapefile and MapInfo keep all parts)
- CSV coordinates are read as WGS 84 latitude/longitude; projected `x`/`y` columns aren't converted, and rows outside ±90/±180 are skipped
- A zipped Shapefile/MapInfo must have its files at the top level of the zip, not inside a folder
- Android does not let apps save to the top level of Download or internal storage, so **Save to folder…** needs a sub-folder (e.g. `Download/GPX`)
- QR codes carry points and lines only, without elevation; coordinates are rounded to about 0.1 m (points) and 1 m (lines), and multi-part features arrive as `MultiPoint`/`MultiLineString` (imported as separate features)
- QField can't launch Quick Share directly, so **Quick Share…** opens the share sheet with a reminder to pick it

---

## License

GPLv3

## Author

Tony Holmes — [github.com/TyHol](https://github.com/TyHol)
