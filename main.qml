import QtQuick
import QtQuick.Controls
import QtQuick.Dialogs
import QtQuick.Layouts
import Qt.labs.folderlistmodel
import org.qfield
import org.qgis
import QtCore
import Theme
import "qrc:/qml" as QFieldItems

Item {
    id: plugin

    property var mainWindow: iface.mainWindow()
    property string _exportAction:        "save" // "save" | "send" | "folder" | "quickshare" — what follows writing the file
    property bool   _isExportMode:        false  // toggles Import/Export view in the combined dialog
    property bool   _exportLabelUpdating: false  // guard against model-rebuild triggering reload

    // ── Loaded GPX file info (set in readAndLoadGpxFile; used in field mapping)
    property string _importedFileName:   ""   // filename without extension
    property string _importedFolderName: ""   // parent folder name
    property int    _importFailedCount:  0    // features the layer refused to save in the last import

    // ── Recursive GPX scan state ──────────────────────────────────────────────
    property var    _gpxScanQueue:       []   // dirs still to scan: [{path, label}, …]
    property bool   _gpxScanning:        false
    property string _gpxCurrentDirLabel: ""   // label prefix for current subdir scan
    property int    _gpxScanVersion:     0    // incremented on each refreshGpxFolder()

    // Field names of the chosen point / line destination layers (for mapping)
    property var pointFieldNames: []
    property var lineFieldNames:  []

    // What the loaded file contains — decides which destination rows show
    property bool _fileHasPoints: false
    property bool _fileHasLines:  false
    readonly property bool _contentLoaded: gpxTextArea.text.trim() !== ""
    // Import is possible when at least one kind in the file has a layer chosen
    // (index 0 of each destination dropdown is "(don't import)").
    readonly property bool _canImport: _contentLoaded
        && ((_fileHasPoints && pointLayerSelector.currentIndex > 0)
            || (_fileHasLines && lineLayerSelector.currentIndex > 0))

    // ── Multi-format import/export support ───────────────────────────────────
    // _importedFormat: "gpx" | "kml" | "geojson" | "csv" — detected from the
    // loaded file's extension (or content, for pasted text) and used to pick
    // the right parser / field-mapping source list. GeoPackage, KMZ,
    // Shapefile and MapInfo files are read with GDAL and converted to GeoJSON
    // (see loadOgrFile), so they go through the GeoJSON path.
    property string _importedFormat:      "gpx"
    property string _convertedFrom:       ""    // e.g. "GeoPackage" when the Content tab holds converted GeoJSON
    property var    _pointMappingSources: ["(ignore)"]  // sources offered for the point destination
    property var    _lineMappingSources:  ["(ignore)"]  // sources offered for the line destination
    property var    _csvParsed:           null  // { text, value } — parseCsv() cache
    property var    _csvFeatures:         null  // { text, value } — parseCsvFeatures() cache

    // Reading GeoPackage / KMZ / Shapefile / MapInfo needs QField 4.0+.
    readonly property bool _canReadOgr: typeof LayerUtils.loadVectorLayer === "function"
                                        && typeof LayerUtils.createFeatureIterator === "function"
    // File types listed from the project folder.
    readonly property var _importNameFilters: {
        var exts = ["gpx", "kml", "geojson", "json", "csv"]
        if (_canReadOgr) exts = exts.concat(["kmz", "gpkg", "shp", "tab", "zip"])
        var out = []
        for (var i = 0; i < exts.length; i++) out.push("*." + exts[i], "*." + exts[i].toUpperCase())
        return out
    }

    // ── Device file picker (Browse…) ─────────────────────────────────────────
    // Holds the in-flight resource source while platformUtilities.getFile() is
    // waiting for the user to pick a file via the OS file picker / SAF.
    // Typed as var so the plugin still loads if QField renames the QML type.
    property var _gpxResourceSource: null

    // ── Export hand-off ──────────────────────────────────────────────────────
    // Plugins can only write inside the project folder, so exports are saved
    // there first; Share… / Save to folder… then pass that file to the OS.
    property string _lastExportedPath: ""
    readonly property bool _isMobile: Qt.platform.os === "android" || Qt.platform.os === "ios"
    readonly property bool _canSendFile: {
        try { return !!(platformUtilities.capabilities & PlatformUtilities.CustomSend) } catch (e) { return false }
    }
    readonly property bool _canExportToFolder: {
        try { return !!(platformUtilities.capabilities & PlatformUtilities.CustomExport) } catch (e) { return false }
    }
    readonly property bool _canExport: (_quickExport ? !!_quickLayer : exportLayerSelector.currentIndex >= 0)
                                       && exportFormatSelector.currentIndex >= 0
                                       && exportFilenameField.text.trim() !== ""
    // Formats written by QGIS itself (LayerUtils.saveVectorLayerAs, QField
    // 4.2+): they keep the layer's CRS and every attribute, and take polygons.
    readonly property bool _hasQgisWriter: typeof LayerUtils.saveVectorLayerAs === "function"
    readonly property var  _qgisWriterDrivers: ({ "KMZ": "LIBKML", "GeoPackage": "GPKG",
                                                  "Shapefile": "ESRI Shapefile", "MapInfo": "MapInfo File" })

    // ── Show on map ──────────────────────────────────────────────────────────
    // The loaded file's points and lines drawn over the map without importing
    // them; nothing is added to the project. Kept in WGS 84 and reprojected to
    // the map CRS once (again if the map CRS changes) — see _paintOverlay().
    property var    _mapCanvas:        iface.mapCanvas()
    property string _loadedName:       ""   // file name of the loaded content, or "Pasted text"
    property string _overlayName:      ""   // what is on the map; "" = nothing shown
    property var    _overlayWgsPoints: []   // [{lon, lat, name}]
    property var    _overlayWgsLines:  []   // [[{lon, lat}, …], …]
    property var    _overlayPoints:    []   // [{x, y, name}] in the map CRS
    property var    _overlayLines:     []   // [[x0, y0, x1, y1, …], …] in the map CRS
    property var    _overlayBox:       null // {minX, minY, maxX, maxY} in the map CRS
    property bool   _overlayHidden:    false // not drawn; the map label stays so it can be shown again
    property var    _overlaySource:    null  // the shown file, kept so it can be reopened for import
    readonly property color _overlayColour: "#d500f9"

    // GPX tags we know how to detect and map

    Component.onCompleted: {
        iface.addItemToPluginsToolbar(gpxButton)
        _installFeatureMenuItem()
        _watchLayerPanel()
    }

    Component.onDestruction: {
        // Take our entries out of QField's menus and layer panel when the plugin unloads.
        try { if (_featureMenu && _featureMenuItem) _featureMenu.removeItem(_featureMenuItem) } catch (e) {}
        try { if (_featureListMenu && _featureListMenuItem) _featureListMenu.removeItem(_featureListMenuItem) } catch (e) {}
        try { if (_layerPanelButton) _layerPanelButton.destroy() } catch (e) {}
    }

    // React to a file picked via platformUtilities.getFile() (Browse…).
    // QField copies the picked file into _pickerTempDir() and reports its path
    // relative to that folder; we read it from there, then delete the copy
    // (after keeping one for the Recent list — see _keepPickedCopy()).
    Connections {
        target: _gpxResourceSource
        function onResourceReceived(path) {
            if (path) {
                var isAbsolute = path.charAt(0) === "/" || /^[a-zA-Z]:/.test(path)
                readAndLoadGpxFile(isAbsolute ? path : _pickerTempDir() + path, true)
            } else {
                statusLabel.text = qsTr("No file selected.")
            }
        }
    }

    // QField only lets plugins read files inside the project folder, so files
    // picked from elsewhere are copied into this hidden folder first.
    function _pickerTempDir() {
        return qgisProject.homePath + "/.gpx_appender_tmp/"
    }

    // Open the OS-native file picker (Storage Access Framework on Android,
    // native dialog on desktop) so the user can pick a file from anywhere —
    // Downloads, SD card, Google Drive etc. — not just the project folder.
    // No storage permission is needed: the picker grants access to the chosen
    // file only. MIME "*/*" because Android often labels .gpx/.kml/.geojson
    // files as generic binary, and a narrower filter would hide them.
    function browseDeviceGpxFile() {
        _gpxResourceSource = platformUtilities.getFile(_pickerTempDir(), "{filename}", "*/*", plugin)
    }

    // Browse… → Device folders… (Other folder… on desktop). Prefer QField's
    // picker: it reaches any folder (incl. Android's Downloads) and copies the
    // file into the project so it can be read. Android/iOS always need it
    // (sandboxed storage); on desktop, older QField builds without it fall
    // back to the Qt dialog.
    function browseOtherFile() {
        var usePicker = Qt.platform.os === "android" || Qt.platform.os === "ios"
        try {
            usePicker = usePicker || !!(platformUtilities.capabilities & PlatformUtilities.FilePicker)
        } catch (e) {}
        if (usePicker)
            browseDeviceGpxFile()
        else
            gpxFileDialog.open()
    }

    // Browse… → Received via Quick Share… (Android): Quick Share saves
    // received files in Download/Quick Share (older phones: Download); the
    // picker usually lists them under Recent too. QField's picker can't be
    // told which folder to open in.
    function browseQuickShare() {
        statusLabel.text = qsTr("Quick Share saves received files in Download › Quick Share (on older phones, in Download itself). They're usually at the top of Recent in the picker too.")
        browseOtherFile()
    }

    // Browse… → Clipboard: paste into the Content tab and load it from there.
    function pasteFromClipboard() {
        progressBar.indeterminate = true
        progressBar.visible = true
        gpxTextArea.selectAll()
        gpxTextArea.paste()
        Qt.callLater(function() {
            progressBar.indeterminate = false
            progressBar.visible = false
            if (gpxTextArea.text.trim().length > 0) {
                _loadPastedText(qsTr("Pasted from the clipboard"))
                _keepClipboardText(gpxTextArea.text)
            } else {
                mainWindow.displayToast(qsTr("The clipboard is empty"))
            }
        })
    }

    // Load the text now in the Content tab as pasted content.
    function _loadPastedText(label, loadedName) {
        _loadedName = loadedName || qsTr("Pasted text")
        _convertedFrom = ""
        fileLabel.text = label
        gpxTextArea.cursorPosition = 0
        _importedFormat = detectFormatFromContent(gpxTextArea.text)
        onFileLoaded(gpxTextArea.text)
        importTabBar.currentIndex = 1  // jump to Content tab
    }

    // ── Recent import sources (top of the Browse… menu) ──────────────────────
    // The last few files and clipboard texts loaded in each project, newest
    // first, kept in gpxSettings.recentImports as { projectHomePath: [entry] }.
    // entry: { kind, name, path, size, time }
    //   "project"   — a file in the project folder; path relative to it
    //   "file"      — a file elsewhere (desktop's Other folder…); absolute path
    //   "device"    — picked with Device folders…: QField's copy is temporary,
    //                 so a copy is kept in _recentFolder (path relative)
    //   "clipboard" — pasted text, also kept as a file in _recentFolder
    readonly property int    _maxRecent: 5
    readonly property real   _maxRecentCopyBytes: 20 * 1024 * 1024   // bigger files aren't kept
    readonly property string _recentFolder: ".gpx_appender_recent"   // inside the project folder

    ListModel { id: recentModel }   // { label, idx } — the Recent part of the Browse… menu

    function _recentStore() {
        try {
            var o = JSON.parse(gpxSettings.recentImports || "{}")
            return (o && typeof o === "object" && !Array.isArray(o)) ? o : {}
        } catch (e) { return {} }
    }
    function _recentList() {
        var list = _recentStore()[qgisProject.homePath || ""]
        return Array.isArray(list) ? list : []
    }
    function _saveRecentList(list) {
        var key = qgisProject.homePath || ""
        if (!key) return
        var store = _recentStore()
        if (list.length > 0) store[key] = list
        else delete store[key]
        gpxSettings.recentImports = JSON.stringify(store)
        _refreshRecentModel()
    }
    function _recentPath(e) {
        return e.kind === "file" ? e.path : qgisProject.homePath + "/" + e.path
    }
    function _refreshRecentModel() {
        recentModel.clear()
        var list = _recentList()
        var where = { project: qsTr("project folder"), file: qsTr("other folder"), device: qsTr("device") }
        for (var i = 0; i < list.length; i++) {
            var e = list[i]
            var hint = e.kind === "clipboard" ? Qt.formatDateTime(new Date(e.time), "d MMM, HH:mm")
                                              : (where[e.kind] || "")
            recentModel.append({ label: e.name + (hint ? "  ·  " + hint : ""), idx: i })
        }
    }

    // Put a source that loaded at the top of this project's list.
    function _addRecent(entry) {
        if (!qgisProject.homePath) return
        var e0 = { kind: entry.kind, name: entry.name, path: entry.path,
                   size: entry.size || 0, time: entry.time || Date.now() }
        var list = _recentList()
        var out = [e0]
        for (var i = 0; i < list.length; i++) {
            var e = list[i]
            if (e.kind === e0.kind && e.path === e0.path) continue   // reopened
            if (e0.kind === "device" && e.kind === "device" && e.name === e0.name && e.size === e0.size) {
                _dropRecentCopy(e)                                   // the same file picked again
                continue
            }
            if (out.length < _maxRecent) out.push(e)
            else _dropRecentCopy(e)
        }
        _saveRecentList(out)
    }

    // Delete the copy kept for a device / clipboard entry (it has its own folder).
    function _dropRecentCopy(e) {
        if (e.kind !== "device" && e.kind !== "clipboard") return
        var root = qgisProject.homePath + "/" + _recentFolder + "/"
        var file = _recentPath(e)
        var dir  = file.substring(0, file.lastIndexOf("/"))
        if (!qgisProject.homePath || dir.indexOf(root) !== 0 || dir.length <= root.length) return
        try { FileUtils.deleteDirectory(dir) } catch (e1) {
            try { platformUtilities.rmFile(file) } catch (e2) {}
        }
    }

    // The device picker's temporary copy loaded: keep a copy under its
    // original name for the Recent list, then delete the temporary one.
    function _keepPickedCopy(tempPath, name) {
        name = name || FileUtils.fileName(tempPath)
        var size = -1
        try { size = FileUtils.fileSize(tempPath) } catch (e) {}
        if (size > 0 && size <= _maxRecentCopyBytes) {
            var rel = _recentFolder + "/" + Date.now() + "/" + name
            var kept = false
            try { kept = FileUtils.copyFile(tempPath, qgisProject.homePath + "/" + rel, true) } catch (e2) {}
            if (kept) _addRecent({ kind: "device", name: name, path: rel, size: size })
        }
        try { platformUtilities.rmFile(tempPath) } catch (e3) {}
    }

    // Pasted (or scanned) text that loaded: keep it as a file so it can be
    // loaded again. name: the Recent list's label (default "Clipboard: GPX" etc.).
    function _keepClipboardText(text, name) {
        if (!text || text.length > _maxRecentCopyBytes) return
        var list = _recentList()
        for (var i = 0; i < list.length; i++) {
            var e = list[i]
            if (e.kind === "clipboard" && e.size === text.length && _readTextFile(_recentPath(e)) === text) {
                _addRecent(e)   // the same text again: just move it to the top
                return
            }
        }
        var labels = { gpx: "GPX", kml: "KML", geojson: "GeoJSON", csv: "CSV" }
        var fmt = labels[_importedFormat] ? _importedFormat : ""
        var rel = _recentFolder + "/" + Date.now() + "/clipboard." + (fmt || "txt")
        var ok = false
        try { ok = FileUtils.writeFileContent(qgisProject.homePath + "/" + rel, text) } catch (e2) {}
        if (ok) _addRecent({ kind: "clipboard", path: rel, size: text.length,
                             name: name || qsTr("Clipboard: %1").arg(fmt ? labels[fmt] : qsTr("text")) })
    }

    function _readTextFile(path) {
        try {
            var raw = FileUtils.readFileContent(path)
            return raw ? String(raw) : ""
        } catch (e) { return "" }
    }

    // A file that loaded without the device picker.
    function _recordLoadedFile(path) {
        var home = String(qgisProject.homePath || "").replace(/\\/g, "/")
        var p = String(path).replace(/\\/g, "/")
        if (home && p.indexOf(home + "/") === 0) {
            var rel = p.substring(home.length + 1)
            _addRecent({ kind: "project", name: rel, path: rel })
        } else {
            _addRecent({ kind: "file", name: FileUtils.fileName(p), path: p })
        }
    }

    // Browse… → a recent entry.
    function loadRecent(i) {
        var list = _recentList()
        var e = list[i]
        if (!e) return
        var path = _recentPath(e)
        if (!FileUtils.fileExists(path)) {
            mainWindow.displayToast(qsTr("%1 is no longer there").arg(e.name))
            list.splice(i, 1)
            _saveRecentList(list)
            return
        }
        if (e.kind === "clipboard") {
            var text = _readTextFile(path)
            if (text.trim() === "") {
                mainWindow.displayToast(qsTr("Could not read the saved clipboard text"))
                return
            }
            gpxTextArea.text = text
            _loadPastedText(e.name + "  ·  " + Qt.formatDateTime(new Date(e.time), "d MMM, HH:mm"))
            _addRecent(e)
        } else {
            readAndLoadGpxFile(path, false, e)
        }
    }

    // Browse… → Clear recent list: forget this project's entries and delete
    // the copies kept for them.
    function clearRecent() {
        if (!qgisProject.homePath) return
        var list = _recentList()
        for (var i = 0; i < list.length; i++) _dropRecentCopy(list[i])
        try { FileUtils.deleteDirectory(qgisProject.homePath + "/" + _recentFolder) } catch (e) {}
        _saveRecentList([])
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  Recursive GPX file scanner
    //  Scans project root + all immediate sub-directories; results collected
    //  into gpxFilesModel which drives the import ComboBox.
    // ══════════════════════════════════════════════════════════════════════════

    // Aggregated results: { displayName: string, filePath: string }
    ListModel { id: gpxFilesModel }

    // ── Project root: GPX files + sub-directories (one model, one Instantiator)
    // nameFilters filters files only — directories always pass through in Qt's
    // FolderListModel, so showDirs:true gives us dirs alongside matching files.
    FolderListModel {
        id: gpxRootScanModel
        nameFilters: plugin._importNameFilters
        showDirs:   true
        showFiles:  true
        showHidden: false
    }
    Instantiator {
        model: gpxRootScanModel
        delegate: QtObject {
            property bool   _isDir: fileIsDir
            property string _dn:    fileName
            property string _dp:    filePath
            Component.onCompleted: {
                if (_isDir) {
                    // Queue the sub-directory for a GPX scan
                    _gpxScanQueue.push({ path: _dp, label: _dn })
                    if (!_gpxScanning) _gpxProcessNextDir()
                } else {
                    // It's a GPX file — add directly to the dropdown
                    gpxFilesModel.append({ displayName: _dn, filePath: _dp })
                }
            }
        }
    }

    // ── Scan one sub-directory at a time ──────────────────────────────────────
    FolderListModel {
        id: gpxSubdirScanModel
        nameFilters: plugin._importNameFilters
        showDirs:   false
        showHidden: false
        onStatusChanged: {
            if (status !== FolderListModel.Ready) return
            var v = _gpxScanVersion
            Qt.callLater(function() {
                if (_gpxScanVersion !== v) return   // stale — a new refresh started
                _gpxScanning = false
                _gpxProcessNextDir()
            })
        }
    }
    Instantiator {
        model: gpxSubdirScanModel
        delegate: QtObject {
            property string _dp: filePath
            property string _dn: fileName
            property string _dl: _gpxCurrentDirLabel   // label captured at creation time
            Component.onCompleted: {
                gpxFilesModel.append({ displayName: _dl + "/" + _dn, filePath: _dp })
            }
        }
    }

    // ── FeatureModel for import ──────────────────────────────────────────────
    // Not used in batch mode: batch mode only commits when it is switched off
    // and discards the commit result, so rejected features (e.g. a NOT NULL
    // field with no value) were reported as imported and left stuck in the
    // edit buffer. Without batch mode, create() commits each feature and
    // returns false (after rolling back) when the layer rejects it.
    FeatureModel {
        id: importFeatureModel
        project: qgisProject
    }

    // ── Feature checklist for selective export ────────────────────────────────
    // items: { fid: number, label: string, checked: bool }
    ListModel { id: exportFeaturesModel }

    // ── Field-mapping state, one model per destination ───────────────────────
    // items: { fieldName: string, sourceTag: string } — one row per layer field
    ListModel { id: pointMappingModel }
    ListModel { id: lineMappingModel }

    // ── Field Map section for one destination (points or lines) ──────────────
    // One row per layer field; the dropdown picks the source from the file.
    // Only a user choice (onActivated) writes back to the model, so rebuilding
    // the source list can't feed back into currentIndex (binding loop).
    component MappingSection: ColumnLayout {
        id: section
        property string title: ""
        property var mappingModel: null
        property var sources: []
        Layout.fillWidth: true
        spacing: 0
        Label {
            Layout.fillWidth: true
            Layout.topMargin: 6
            text: section.title
            font.pointSize: Theme.defaultFont.pointSize
            font.bold: true
            color: Theme.mainTextColor
            elide: Text.ElideRight
        }
        Repeater {
            model: section.mappingModel
            delegate: RowLayout {
                Layout.fillWidth: true
                spacing: 8
                property int rowIdx: index
                Label {
                    text: fieldName
                    font: Theme.defaultFont
                    color: Theme.mainTextColor
                    Layout.preferredWidth: 90
                    elide: Text.ElideRight
                }
                ComboBox {
                    Layout.fillWidth: true
                    font: Theme.tipFont
                    model: section.sources
                    currentIndex: Math.max(0, section.sources.indexOf(sourceTag))
                    onActivated: function(i) {
                        section.mappingModel.setProperty(rowIdx, "sourceTag", section.sources[i])
                        plugin._mappingRevision++
                    }
                }
            }
        }
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  Single toolbar button — opens the combined Import / Export dialog
    // ══════════════════════════════════════════════════════════════════════════

    QfToolButton {
        id: gpxButton
        bgcolor: Theme.darkGray
        iconSource: "icon.svg"
        iconColor: Theme.mainColor
        round: true
        onClicked: {
            // A file shown on the map stays loaded, ready to import.
            if (_overlaySource) { openOverlayForImport(); return }
            // Default to Import mode; reset import state
            _endQuickExport()
            _isExportMode = false
            refreshLayers()
            fileLabel.text = qsTr("No file selected")
            _convertedFrom = ""
            gpxTextArea.text = ""
            _fileHasPoints = false
            _fileHasLines  = false
            pointMappingModel.clear()
            lineMappingModel.clear()
            statusLabel.text = ""
            progressBar.visible = false
            refreshGpxFolder()
            gpxDialog.open()
        }
    }

    // ── Export entries in QField's feature menus ─────────────────────────────
    // QField has no plugin API for the menus behind the feature form's ⋮
    // button, so they are found by their layout: feature form (objectName
    // "featureForm") → its navigation bar → its menus. "Export Feature…" goes
    // into the single-feature menu (the one that starts with the cut/copy/paste
    // row) and "Export Selected Feature(s)…" into the feature list menu (the
    // one with "Toggle Feature Selection"). If a QField update changes that,
    // the entries simply don't appear.
    property var _featureNavBar:       null
    property var _featureMenu:         null
    property var _featureMenuItem:     null
    property var _featureListMenu:     null
    property var _featureListMenuItem: null
    property int _featureMenuTries:    0

    // Quick export: the Export view cut down to the feature(s) picked in
    // QField — no layer, label field or checklist. See _openQuickExport().
    property bool   _quickExport:  false
    property bool   _quickAll:     false   // the whole layer (Export Layer…), not _quickFids
    property int    _quickCount:   -1      // its feature count, when known
    property var    _quickLayer:   null
    property var    _quickFids:    []
    property string _exportSummary: ""   // what the export options dialog will export
    property string _autoFileName:  ""   // file name the plugin filled in (replaced when the layer changes)

    // ── Settings (the button next to the plugin in QField's plugin list) ─────
    Settings {
        id: gpxSettings
        category: "GPXAppender"
        property bool featureMenuEntry:     true   // Export Feature… in the feature form's ⋮ menu
        property bool featureListMenuEntry: true   // Export Selected Feature(s)… in the feature list's ⋮ menu
        property bool layerPanelEntry:      true   // Export Layer… in the layer panel (long-press a layer in the legend)
        property bool importUpdateModes:    false  // Import's Mode choice: add new only / update / replace — see _prepareImportMode()
        property string recentImports:      "{}"   // recent import sources per project — see _addRecent()
    }

    // Called by QField's plugin manager; having it shows the settings button.
    function configure() {
        settingsDialog.open()
    }

    Component {
        id: exportFeatureMenuItemComponent
        MenuItem {
            text: qsTr("Export Feature…")
            icon.source: Qt.resolvedUrl("icon.svg")
            font: Theme.defaultFont
            height: 48
            leftPadding: Theme.menuItemLeftPadding
            onTriggered: plugin.exportFocusedFeature()
        }
    }

    Component {
        id: exportSelectedMenuItemComponent
        MenuItem {
            text: qsTr("Export Selected Feature(s)…")
            icon.source: Qt.resolvedUrl("icon.svg")
            font: Theme.defaultFont
            height: 48
            leftPadding: Theme.menuItemLeftPadding
            enabled: !!(plugin._featureNavBar && plugin._featureNavBar.model
                        && plugin._featureNavBar.model.selectedCount > 0)
            onTriggered: plugin.exportSelectedFeatures()
        }
    }

    Timer {
        id: featureMenuRetry
        interval: 2000
        onTriggered: plugin._installFeatureMenuItem()
    }

    // The navigation bar is a few levels down (inside a drawer in QField 4.x).
    function _findNavigationBar(item, depth) {
        var kids = (item && item.children) || []
        for (var i = 0; i < kids.length; i++) {
            var k = kids[i]
            if (k && typeof k.moveClicked === "function" && k.extentController !== undefined) return k
        }
        if (depth <= 0) return null
        for (var j = 0; j < kids.length; j++) {
            var found = _findNavigationBar(kids[j], depth - 1)
            if (found) return found
        }
        return null
    }

    // {bar, feature, list}: the navigation bar, its single-feature menu and
    // its feature list menu (null where not found).
    function _findFeatureMenus() {
        var found = { bar: null, feature: null, list: null }
        var bar = _findNavigationBar(iface.findItemByObjectName("featureForm"), 3)
        if (!bar) return found
        found.bar = bar
        var data = bar.data || []
        for (var j = 0; j < data.length; j++) {
            var m = data[j]
            if (!m || typeof m.insertItem !== "function" || typeof m.itemAt !== "function") continue
            if (m.printTimer !== undefined) continue                  // the atlas print menu
            var first = m.count > 0 ? m.itemAt(0) : null
            if (m.objectName === "featureListMenu" || (first && first.checkable === true))
                found.list = m                                        // starts with Toggle Feature Selection
            else if (first && first.text === undefined)
                found.feature = m                                     // starts with the toolbar row
        }
        return found
    }

    // Adds the entries switched on in the settings (both, by default).
    function _installFeatureMenuItem() {
        var wantFeature = gpxSettings.featureMenuEntry
        var wantList    = gpxSettings.featureListMenuEntry
        var done = function() {
            return (!wantFeature || !!_featureMenuItem) && (!wantList || !!_featureListMenuItem)
        }
        if (done()) return
        var menus = null
        try { menus = _findFeatureMenus() } catch (e) {}
        if (menus && menus.bar) _featureNavBar = menus.bar
        if (wantFeature && !_featureMenuItem && menus && menus.feature) {
            var item = exportFeatureMenuItemComponent.createObject(plugin)
            menus.feature.insertItem(Math.max(0, menus.feature.count - 1), item)   // just above Delete Feature
            _featureMenu = menus.feature
            _featureMenuItem = item
        }
        if (wantList && !_featureListMenuItem && menus && menus.list) {
            var listItem = exportSelectedMenuItemComponent.createObject(plugin)
            menus.list.insertItem(Math.min(3, menus.list.count), listItem)        // after Print Atlas Feature(s) to PDF
            _featureListMenu = menus.list
            _featureListMenuItem = listItem
        }
        if (done()) return
        if (++_featureMenuTries < 10) featureMenuRetry.restart()
        else iface.logMessage("GPX Appender: " + (wantFeature && !_featureMenuItem ? "feature menu" : "feature list menu")
                              + " not found; its Export entry was not added")
    }

    // After a settings change: take out the entries switched off and add the
    // ones switched on. (Menu.removeItem() also destroys the item.)
    function _applyMenuSettings() {
        if (!gpxSettings.featureMenuEntry && _featureMenuItem) {
            try { _featureMenu.removeItem(_featureMenuItem) } catch (e) { _featureMenuItem.destroy() }
            _featureMenuItem = null
        }
        if (!gpxSettings.featureListMenuEntry && _featureListMenuItem) {
            try { _featureListMenu.removeItem(_featureListMenuItem) } catch (e) { _featureListMenuItem.destroy() }
            _featureListMenuItem = null
        }
        _featureMenuTries = 0
        _installFeatureMenuItem()
    }

    // "Export Feature…": the feature shown in the feature form.
    function exportFocusedFeature() {
        var form    = iface.findItemByObjectName("featureForm")
        var sel     = form ? form.selection : null
        var layer   = sel ? sel.focusedLayer : null
        var feature = sel ? sel.focusedFeature : null
        if (!layer || !feature) { mainWindow.displayToast(qsTr("No feature selected")); return }
        _openQuickExport(layer, [feature], 0)
    }

    // "Export Selected Feature(s)…": every feature ticked in QField's feature
    // list, in one file. A file holds one layer, so when the selection spans
    // layers only the first layer's features are exported (and the rest
    // counted in the summary).
    function exportSelectedFeatures() {
        var picked = _selectedListFeatures(_featureNavBar ? _featureNavBar.model : null)
        if (!picked.layer || picked.features.length === 0) {
            mainWindow.displayToast(qsTr("No features selected"))
            return
        }
        _openQuickExport(picked.layer, picked.features, picked.otherLayers)
    }

    // The features ticked in QField's feature list (QfMultiFeatureListModel),
    // in list order: {layer, features, otherLayers}. The rows are read so the
    // features of the first selected layer can be told apart from the rest;
    // selectedFeatures (no layers) is the fallback.
    function _modelRole(name, fallback) {
        try {
            if (typeof QfMultiFeatureListModel !== "undefined" && QfMultiFeatureListModel[name] !== undefined)
                return QfMultiFeatureListModel[name]
        } catch (e) {}
        return fallback
    }
    function _selectedListFeatures(model) {
        var out = { layer: null, features: [], otherLayers: 0 }
        if (!model) return out
        out.layer = model.selectedLayer || null
        if (!out.layer) return out
        try {
            var selRole   = _modelRole("FeatureSelectedRole", 258)   // Qt::UserRole + 2
            var featRole  = _modelRole("FeatureRole",         260)
            var layerRole = _modelRole("LayerRole",           262)
            for (var i = 0; i < model.count; i++) {
                var idx = model.index(i, 0)
                if (!model.data(idx, selRole)) continue
                var lyr = model.data(idx, layerRole)
                if (lyr && lyr !== out.layer) { out.otherLayers++; continue }
                var f = model.data(idx, featRole)
                if (f) out.features.push(f)
            }
        } catch (e) {
            out.features = []
        }
        if (out.features.length === 0) {
            out.otherLayers = 0
            var sf = model.selectedFeatures || []
            for (var k = 0; k < sf.length; k++) out.features.push(sf[k])
        }
        return out
    }

    // Open the export options for just these features of this layer: a
    // summary of what will be exported, the file type and the file name.
    // Point and line layers can be exported (polygons too where QGIS writes the file).
    function _exportableGeometry(layer) {
        var gt = -1
        try { gt = layer && layer.geometryType ? layer.geometryType() : -1 } catch (e) {}
        return gt === Qgis.GeometryType.Point || gt === Qgis.GeometryType.Line
            || (gt === Qgis.GeometryType.Polygon && _hasQgisWriter)
    }

    function _openQuickExport(layer, features, otherLayers) {
        if (!_exportableGeometry(layer)) {
            mainWindow.displayToast(qsTr("Only point and line features can be exported"))
            return
        }
        var fids = [], names = []
        for (var i = 0; i < features.length; i++) {
            var f = features[i]
            if (!f) continue
            var fid = Number(f.id)
            if (isNaN(fid) || fids.indexOf(fid) >= 0) continue
            fids.push(fid)
            names.push(featureDisplayName(layer, f))
        }
        if (fids.length === 0) { mainWindow.displayToast(qsTr("No feature selected")); return }

        var labels = []
        for (var j = 0; j < names.length; j++) labels.push(names[j] || qsTr("Feature %1").arg(fids[j]))
        var summary
        if (fids.length === 1) {
            summary = qsTr("Feature: %1").arg(labels[0]) + "\n" + qsTr("Layer: %1").arg(layer.name)
        } else {
            var shown = 8
            summary = qsTr("%1 features from %2:").arg(fids.length).arg(layer.name)
                    + "\n• " + labels.slice(0, shown).join("\n• ")
            if (labels.length > shown) summary += "\n" + qsTr("… and %1 more").arg(labels.length - shown)
        }
        if (otherLayers > 0)
            summary += "\n" + qsTr("%1 selected feature(s) from other layers are not included: a file holds one layer.").arg(otherLayers)

        _quickExport   = true
        _quickAll      = false
        _quickLayer    = layer
        _quickFids     = fids
        _exportSummary = summary
        _lastExportedPath = ""
        exportStatusLabel.text = ""
        exportProgressBar.visible = false
        updateExportFormats()
        var fileName = fids.length === 1 ? (names[0] || (layer.name + "_" + fids[0]))
                                         : (layer.name + "_" + fids.length + "_features")
        exportFilenameField.text = fileName.replace(/[\\/:*?"<>|]/g, "_")
        exportOptionsDialog.open()
    }

    // Export… in the Export view: on to the file type, file name and
    // destination for the ticked features.
    function openExportOptions() {
        var layer = _exportLayer()
        if (!layer) { mainWindow.displayToast(qsTr("Choose a layer to export")); return }
        var total = exportFeaturesModel.count, ticked = 0
        for (var i = 0; i < total; i++) if (exportFeaturesModel.get(i).checked) ticked++
        if (total === 0) { mainWindow.displayToast(qsTr("%1 has no features to export").arg(layer.name)); return }
        if (ticked === 0) { mainWindow.displayToast(qsTr("Tick at least one feature to export")); return }
        _exportSummary = ticked === total
                ? qsTr("All %1 feature(s) of %2").arg(total).arg(layer.name)
                : qsTr("%1 of the %2 features of %3").arg(ticked).arg(total).arg(layer.name)
        _lastExportedPath = ""
        exportStatusLabel.text = ""
        exportProgressBar.visible = false
        updateExportFormats()
        // Name the file after the layer, unless the user typed a name.
        var fn = exportFilenameField.text.trim()
        if (!fn || fn === _autoFileName) {
            _autoFileName = layer.name.replace(/[\\/:*?"<>|]/g, "_")
            exportFilenameField.text = _autoFileName
        }
        exportOptionsDialog.open()
    }

    // When the export options close after a quick export, and when the
    // toolbar button opens the main dialog (in case that happens before the
    // closing animation ends).
    function _endQuickExport() {
        if (!_quickExport) return
        _quickExport = false
        _quickAll    = false
        _quickCount  = -1
        _quickLayer  = null
        _quickFids   = []
        exportFilenameField.text = ""
    }

    // "Export Layer…" in QField's layer panel: every feature of the layer,
    // straight to the export options (like the quick exports). count: the
    // feature count from the panel title (-1 if not shown).
    function exportWholeLayer(layer, count) {
        if (!layer) return
        if (!_exportableGeometry(layer)) {
            mainWindow.displayToast(qsTr("Only point and line layers can be exported"))
            return
        }
        var n = (typeof count === "number" && count >= 0) ? count : -1
        if (n === 0) { mainWindow.displayToast(qsTr("%1 has no features to export").arg(layer.name)); return }
        _quickExport   = true
        _quickAll      = true
        _quickCount    = n
        _quickLayer    = layer
        _quickFids     = []
        _exportSummary = n > 0 ? qsTr("All %1 feature(s) of %2").arg(n).arg(layer.name)
                               : qsTr("All features of %1").arg(layer.name)
        _lastExportedPath = ""
        exportStatusLabel.text = ""
        exportProgressBar.visible = false
        updateExportFormats()
        exportFilenameField.text = String(layer.name).replace(/[\\/:*?"<>|]/g, "_")
        exportOptionsDialog.open()
    }

    // ── "Export Layer…" in QField's layer panel ──────────────────────────────
    // Long-pressing a layer in QField's legend opens a panel (Zoom to layer,
    // Show features list, Setup tracking…). It has no hook for plugins, so
    // when a popup opens we look for that panel — the column holding QField's
    // features-list and tracking buttons, found by their icons, which don't
    // change with the language — and add our button under them (once; the
    // panel is reused for every layer).
    property var _overlay:          null   // the window's popup layer
    property var _layerPanelButton: null
    property var _layerPanelTitle:  null   // the panel's title, e.g. "Apiary [45]"

    Connections {
        target: plugin._overlay
        ignoreUnknownSignals: true
        function onChildrenChanged() {
            if (!plugin._layerPanelButton) Qt.callLater(plugin._findLayerPanel)
        }
    }

    function _watchLayerPanel() {
        try { _overlay = mainWindow.Overlay.overlay } catch (e) {}
        if (!_overlay) { try { _overlay = gpxButton.Overlay.overlay } catch (e2) {} }
    }

    function _iconSource(item) {
        try { return item && item.icon && item.icon.source ? String(item.icon.source) : "" } catch (e) { return "" }
    }
    function _childWithIcon(item, name) {
        var kids = item ? item.children : []
        for (var i = 0; i < kids.length; i++)
            if (_iconSource(kids[i]).indexOf(name) >= 0) return kids[i]
        return null
    }
    function _findLayerPanelColumn(item, depth) {
        if (!item || depth > 10) return null
        if (_childWithIcon(item, "ic_list_black_24dp") && _childWithIcon(item, "directions_walk_24dp")) return item
        var kids = item.children || []
        for (var i = 0; i < kids.length; i++) {
            var r = _findLayerPanelColumn(kids[i], depth + 1)
            if (r) return r
        }
        return null
    }
    function _findPanelTitle(item, depth) {
        if (!item || depth > 4) return null
        try {
            var h = item.header
            if (h && h.children && h.children.length > 0 && h.children[0].text !== undefined) return h.children[0]
        } catch (e) {}
        var kids = item.children || []
        for (var i = 0; i < kids.length; i++) {
            var r = _findPanelTitle(kids[i], depth + 1)
            if (r) return r
        }
        return null
    }

    function _findLayerPanel() {
        if (_layerPanelButton || !_overlay) return
        var popups = _overlay.children
        for (var i = 0; i < popups.length; i++) {
            var col = _findLayerPanelColumn(popups[i], 0)
            if (!col) continue
            var title = _findPanelTitle(popups[i], 0)
            if (title) _addLayerPanelButton(col, title)
            return
        }
    }

    function _addLayerPanelButton(col, title) {
        var btn = null
        try {   // QField's own button style (QField 4.x)
            btn = Qt.createQmlObject('import QtQuick; import QtQuick.Layouts; import org.qfield.gui; '
                                     + 'QfButton { Layout.fillWidth: true; Layout.topMargin: 5 }', col, "GPXAppenderLayerPanel")
        } catch (e) {}
        if (!btn) {
            try {
                btn = Qt.createQmlObject('import QtQuick; import QtQuick.Controls; import QtQuick.Layouts; '
                                         + 'Button { Layout.fillWidth: true; Layout.topMargin: 5 }', col, "GPXAppenderLayerPanel")
            } catch (e2) { return }
        }
        btn.text = qsTr("Export Layer…")
        try { btn.icon.source = Theme.getThemeVectorIcon("ic_export_black_24dp") } catch (e3) {}
        var listButton  = _childWithIcon(col, "ic_list_black_24dp")
        var trackButton = _childWithIcon(col, "directions_walk_24dp")
        try { btn.stackAfter(trackButton) } catch (e4) {}   // under QField's buttons, above its notes
        // Shown for point/line (polygon) layers; not for groups, symbols or rasters.
        btn.visible = Qt.binding(function() {
            return gpxSettings.layerPanelEntry && listButton.visible && !!plugin._layerForPanelTitle(title.text)
        })
        btn.clicked.connect(function() {
            var m = String(title.text).match(/ \[(\d+)\]$/)
            plugin.exportWholeLayer(plugin._layerForPanelTitle(title.text), m ? Number(m[1]) : -1)
        })
        _layerPanelTitle  = title
        _layerPanelButton = btn
    }

    // The layer a panel title names: "Apiary [45]" → Apiary. Symbol entries
    // ("Buckfast bee [14] (Apiary)") and groups don't match a point/line
    // layer, so the button stays hidden for them.
    function _layerForPanelTitle(text) {
        var t = String(text || "")
        var m = t.match(/^(.*) \[\d+\]$/)
        var layers = []
        try { layers = qgisProject.mapLayersByName(m ? m[1] : t) || [] } catch (e) {}
        for (var i = 0; i < layers.length; i++) {
            var l = layers[i]
            if (l && l.geometryType && _exportableGeometry(l)) return l
        }
        return null
    }

    // The layer being exported: the quick-export layer, or the one picked
    // under "Layer to export".
    function _exportLayer() {
        if (_quickExport) return _quickLayer
        var layerName = exportLayerSelector.currentText
        return layerName ? (qgisProject.mapLayersByName(layerName)[0] || null) : null
    }

    // ── Show on map: drawn on QField's map canvas ────────────────────────────
    Item {
        id: overlayLayer
        parent: plugin._mapCanvas
        anchors.fill: parent
        visible: plugin._overlayName !== ""

        Canvas {
            id: overlayCanvas
            anchors.fill: parent
            visible: !plugin._overlayHidden
            renderStrategy: Canvas.Cooperative
            onPaint: plugin._paintOverlay(getContext("2d"), width, height)
        }

        // What is shown: tap the name to zoom to it; then hide/show,
        // import (reopens the dialog with the file loaded) and ✕ to remove it.
        Rectangle {
            id: overlayChip
            readonly property real side: 56      // clear of QField's buttons down both edges
            anchors.horizontalCenter: parent.horizontalCenter
            y: (plugin.mainWindow.sceneTopMargin || 0) + 8
            width: Math.min(parent.width - 2 * side, chipRow.implicitWidth + 16)
            height: 40
            radius: height / 2
            color: "#f2ffffff"
            border.color: plugin._overlayColour
            border.width: 2

            RowLayout {
                id: chipRow
                anchors.fill: parent
                anchors.leftMargin: 14
                anchors.rightMargin: 2
                spacing: 2
                Label {
                    Layout.fillWidth: true
                    text: plugin._overlayName
                    elide: Text.ElideMiddle
                    font: Theme.tipFont
                    color: "#212121"
                    opacity: plugin._overlayHidden ? 0.5 : 1
                    MouseArea {
                        anchors.fill: parent
                        onClicked: {
                            if (plugin._overlayHidden) plugin.toggleOverlay()
                            plugin.zoomToOverlay()
                        }
                    }
                }
                QfToolButton {
                    Layout.preferredWidth: 36
                    Layout.preferredHeight: 36
                    round: true
                    bgcolor: "transparent"
                    iconSource: Theme.getThemeVectorIcon(plugin._overlayHidden ? "ic_hide_green_48dp" : "ic_show_green_48dp")
                    iconColor: "#212121"
                    onClicked: plugin.toggleOverlay()
                }
                QfToolButton {
                    Layout.preferredWidth: 36
                    Layout.preferredHeight: 36
                    round: true
                    bgcolor: "transparent"
                    iconSource: Theme.getThemeVectorIcon("ic_download_white_24dp")
                    iconColor: "#212121"
                    onClicked: plugin.openOverlayForImport()
                }
                QfToolButton {
                    Layout.preferredWidth: 36
                    Layout.preferredHeight: 36
                    round: true
                    bgcolor: "transparent"
                    iconSource: Theme.getThemeVectorIcon("ic_close_white_24dp")
                    iconColor: "#212121"
                    onClicked: plugin.clearOverlay()
                }
            }
        }
    }

    Connections {
        target: plugin._mapCanvas ? plugin._mapCanvas.mapSettings : null
        enabled: plugin._overlayName !== ""
        function onVisibleExtentChanged()  { if (!plugin._overlayHidden) overlayCanvas.requestPaint() }
        function onRotationChanged()       { if (!plugin._overlayHidden) overlayCanvas.requestPaint() }
        function onOutputSizeChanged()     { if (!plugin._overlayHidden) overlayCanvas.requestPaint() }
        function onDestinationCrsChanged() { plugin._projectOverlay() }
    }

    Dialog {
        id: gpxDialog
        parent: mainWindow.contentItem
        title: qsTr("GPX Appender v0.5.2")
        standardButtons: Dialog.Close
        closePolicy: Popup.CloseOnEscape

        onClosed: {
            progressBar.indeterminate = false
            progressBar.visible = false
        }

        anchors.centerIn: parent
        width:  parent.width - 20
        height: Math.min(implicitHeight, parent.height - Theme.popupScreenEdgeMargin * 2)

        // FileDialog lives here (non-visual, accessible from all tabs)
        FileDialog {
            id: gpxFileDialog
            title: qsTr("Select a file to import")
            nameFilters: [qsTr("Supported files (*.gpx *.kml *.kmz *.geojson *.json *.csv *.gpkg *.shp *.tab *.zip)"),
                           "GPX (*.gpx)", "KML / KMZ (*.kml *.kmz)", "GeoJSON (*.geojson *.json)",
                           "CSV (*.csv)", "GeoPackage (*.gpkg)",
                           qsTr("Shapefile / MapInfo (*.shp *.tab *.zip)"), qsTr("All files (*)")]
            onAccepted: {
                var url  = gpxFileDialog.selectedFile.toString()
                var path = url.replace(/^file:\/\/\/(?=[a-zA-Z]:)/, "").replace(/^file:\/\//, "")
                readAndLoadGpxFile(path)
            }
        }

        ColumnLayout {
            id: dialogLayout
            anchors.left:  parent.left
            anchors.right: parent.right
            spacing: 8

            // ── Import / Export toggle ────────────────────────────────────────
            RowLayout {
                Layout.fillWidth: true
                spacing: 4
                Button {
                    text: qsTr("Import")
                    Layout.fillWidth: true
                    highlighted: !_isExportMode
                    font: Theme.defaultFont
                    onClicked: _isExportMode = false
                }
                Button {
                    text: qsTr("Export")
                    Layout.fillWidth: true
                    highlighted: _isExportMode
                    font: Theme.defaultFont
                    onClicked: {
                        _isExportMode = true
                        _lastExportedPath = ""
                        refreshLayersForExport()
                        exportStatusLabel.text = ""
                        exportProgressBar.visible = false
                    }
                }
            }

            // ══════════════════════════════════════════════════════════════════
            //  IMPORT section
            // ══════════════════════════════════════════════════════════════════
            ColumnLayout {
                visible: !_isExportMode
                Layout.fillWidth: true
                spacing: 8

            // ── Scrollable content (everything except progress/status) ────────
            ScrollView {
                id: importScrollView
                Layout.fillWidth: true
                Layout.preferredHeight: Math.min(importContent.implicitHeight, mainWindow.height * 0.45)
                clip: true
                // contentWidth = visible width: scroll up/down only, never sideways
                contentWidth: availableWidth
                ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
                ScrollBar.vertical.policy:   ScrollBar.AsNeeded

            ColumnLayout {
                id: importContent
                // Fixed gap for the scroll bar: its width changes (8–16) as it
                // appears/activates, which would make the layout shift sideways.
                width: importScrollView.availableWidth - 20
                spacing: 8

            // ── Destination layers ────────────────────────────────────────────
            // One destination per geometry kind, so a mixed file (waypoints +
            // tracks) imports in one go. Before a file is loaded both rows
            // show; afterwards only the kinds the file contains.
            Label { text: qsTr("Destination layers"); font: Theme.defaultFont; color: Theme.mainTextColor }
            GridLayout {
                Layout.fillWidth: true
                columns: 2
                columnSpacing: 8
                rowSpacing: 4
                Label {
                    visible: pointLayerSelector.visible
                    text: qsTr("Points →")
                    font: Theme.defaultFont; color: Theme.mainTextColor
                }
                ComboBox {
                    id: pointLayerSelector
                    Layout.fillWidth: true
                    visible: !_contentLoaded || _fileHasPoints
                    model: []
                    font: Theme.defaultFont
                    onActivated: buildDestinationMapping("points")
                }
                Label {
                    visible: lineLayerSelector.visible
                    text: qsTr("Lines →")
                    font: Theme.defaultFont; color: Theme.mainTextColor
                }
                ComboBox {
                    id: lineLayerSelector
                    Layout.fillWidth: true
                    visible: !_contentLoaded || _fileHasLines
                    model: []
                    font: Theme.defaultFont
                    onActivated: buildDestinationMapping("lines")
                }
            }

            // ── Import mode (Settings → Update / replace on import) ───────────
            // How Import treats features already in the destination layer;
            // features are matched on a layer field with a source on the
            // Field Map. See _prepareImportMode().
            GridLayout {
                Layout.fillWidth: true
                visible: gpxSettings.importUpdateModes
                columns: 2
                columnSpacing: 8
                rowSpacing: 4
                Label { text: qsTr("Mode"); font: Theme.defaultFont; color: Theme.mainTextColor }
                ComboBox {
                    id: importModeSelector
                    Layout.fillWidth: true
                    font: Theme.defaultFont
                    textRole: "text"
                    valueRole: "value"
                    model: [
                        { value: "add",     text: qsTr("Add all") },
                        { value: "addNew",  text: qsTr("Add new only") },
                        { value: "upsert",  text: qsTr("Update + add") },
                        { value: "update",  text: qsTr("Update only") },
                        { value: "replace", text: qsTr("Replace layer contents") }
                    ]
                }
                Label {
                    Layout.columnSpan: 2
                    Layout.fillWidth: true
                    text: plugin._importModeHint(plugin._importMode)
                    font: Theme.tipFont; color: Theme.secondaryTextColor
                    wrapMode: Text.Wrap
                }
                Label {
                    visible: pointMatchSelector.visible
                    text: qsTr("Match points on")
                    font: Theme.defaultFont; color: Theme.mainTextColor
                }
                ComboBox {
                    id: pointMatchSelector
                    Layout.fillWidth: true
                    visible: plugin._importMatches && pointLayerSelector.visible && pointLayerSelector.currentIndex > 0
                    font: Theme.defaultFont
                    property string chosen: ""
                    model: { plugin._mappingRevision; return plugin._mappedFields(pointMappingModel) }
                    displayText: count > 0 ? currentText : qsTr("(map a field first)")
                    onModelChanged: Qt.callLater(function() { plugin._restoreMatchField(pointMatchSelector) })
                    onActivated: chosen = currentText
                }
                Label {
                    visible: lineMatchSelector.visible
                    text: qsTr("Match lines on")
                    font: Theme.defaultFont; color: Theme.mainTextColor
                }
                ComboBox {
                    id: lineMatchSelector
                    Layout.fillWidth: true
                    visible: plugin._importMatches && lineLayerSelector.visible && lineLayerSelector.currentIndex > 0
                    font: Theme.defaultFont
                    property string chosen: ""
                    model: { plugin._mappingRevision; return plugin._mappedFields(lineMappingModel) }
                    displayText: count > 0 ? currentText : qsTr("(map a field first)")
                    onModelChanged: Qt.callLater(function() { plugin._restoreMatchField(lineMatchSelector) })
                    onActivated: chosen = currentText
                }
                CheckBox {
                    id: importUpdateGeometry
                    Layout.columnSpan: 2
                    visible: plugin._importUpdates
                    text: qsTr("Also move / redraw matched features")
                    font: Theme.tipFont
                }
                CheckBox {
                    id: importFillEmptyOnly
                    Layout.columnSpan: 2
                    visible: plugin._importUpdates
                    text: qsTr("Only fill fields that are empty")
                    font: Theme.tipFont
                }
            }

            // ── Tab bar ───────────────────────────────────────────────────────
            // Content and Field Map only have something to show once a file
            // (or clipboard text) is loaded: until then they are greyed out
            // and the File tab stays in front.
            TabBar {
                id: importTabBar
                Layout.fillWidth: true
                font: Theme.tipFont
                property bool contentLoaded: _contentLoaded
                onContentLoadedChanged: if (!contentLoaded) currentIndex = 0
                TabButton { text: qsTr("File") }
                TabButton { text: qsTr("Content");   enabled: _contentLoaded }
                TabButton { text: qsTr("Field Map"); enabled: _contentLoaded }
            }

            // ── Tab pages ────────────────────────────────────────────────────
            StackLayout {
                Layout.fillWidth: true
                currentIndex: importTabBar.currentIndex

                // ── Tab 0 : File ──────────────────────────────────────────────
                ColumnLayout {
                    width: parent.width
                    spacing: 10

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 8
                        Button {
                            id: browseButton
                            text: qsTr("Browse…")
                            font: Theme.defaultFont
                            // Where from: the project folder, any folder on the
                            // device, or the clipboard — see importSourceMenu.
                            onClicked: {
                                refreshGpxFolder()
                                plugin._refreshRecentModel()
                                importSourceMenu.popup(browseButton, 0, browseButton.height)
                            }
                        }
                        Label {
                            id: fileLabel
                            Layout.fillWidth: true
                            text: qsTr("No file selected")
                            font: Theme.tipFont
                            color: Theme.secondaryTextColor
                            elide: Text.ElideMiddle
                        }
                    }
                    Label {
                        Layout.fillWidth: true
                        font: Theme.tipFont; color: Theme.secondaryTextColor
                        wrapMode: Text.Wrap; opacity: 0.7
                        text: qsTr("Browse… opens a file from the project folder or from anywhere on the device (Downloads, SD card, cloud storage), takes GPX, KML, GeoJSON or CSV text from the clipboard, or scans QR codes shown by GPX Appender on another phone.")
                              + (_canReadOgr ? " " + qsTr("A Shapefile or MapInfo file is several files: zip them and pick the .zip.") : "")
                    }

                    // Browse… → where to load from: the recent sources
                    // (recentModel), then project folder / device / clipboard
                    Menu {
                        id: importSourceMenu
                        width: Math.min(mainWindow.width - 40, recentModel.count > 0 ? 440 : 320)
                        MenuItem {
                            text: qsTr("Recent")
                            font: Theme.tipFont
                            enabled: false
                            visible: recentModel.count > 0
                            height: visible ? implicitHeight : 0
                        }
                        Instantiator {
                            model: recentModel
                            delegate: MenuItem {
                                text: model.label
                                font: Theme.defaultFont
                                // Later: loading rebuilds recentModel, which
                                // destroys this item.
                                onTriggered: {
                                    var i = model.idx
                                    Qt.callLater(function() { plugin.loadRecent(i) })
                                }
                            }
                            onObjectAdded: (index, object) => importSourceMenu.insertItem(index + 1, object)
                            onObjectRemoved: (index, object) => importSourceMenu.removeItem(object)
                        }
                        MenuSeparator {
                            visible: recentModel.count > 0
                            height: visible ? implicitHeight : 0
                        }
                        MenuItem {
                            text: qsTr("Project folder…")
                            font: Theme.defaultFont
                            onTriggered: projectFilesMenu.popup(browseButton, 0, browseButton.height)
                        }
                        MenuItem {
                            text: _isMobile ? qsTr("Device folders…") : qsTr("Other folder…")
                            font: Theme.defaultFont
                            onTriggered: plugin.browseOtherFile()
                        }
                        MenuItem {
                            text: qsTr("Received via Quick Share…")
                            font: Theme.defaultFont
                            visible: Qt.platform.os === "android"
                            height: visible ? implicitHeight : 0
                            onTriggered: plugin.browseQuickShare()
                        }
                        MenuItem {
                            text: qsTr("Clipboard")
                            font: Theme.defaultFont
                            onTriggered: plugin.pasteFromClipboard()
                        }
                        MenuItem {
                            text: qsTr("Scan QR code…")
                            font: Theme.defaultFont
                            visible: plugin._canScanQr
                            height: visible ? implicitHeight : 0
                            // Later: the menu closes first, then QField's code reader opens.
                            onTriggered: Qt.callLater(plugin.scanQrCodes)
                        }
                        MenuSeparator {
                            visible: recentModel.count > 0
                            height: visible ? implicitHeight : 0
                        }
                        MenuItem {
                            text: qsTr("Clear recent list")
                            font: Theme.tipFont
                            visible: recentModel.count > 0
                            height: visible ? implicitHeight : 0
                            onTriggered: plugin.clearRecent()
                        }
                    }
                    // Project folder… → the supported files found in the
                    // project folder and its sub-folders (gpxFilesModel)
                    Menu {
                        id: projectFilesMenu
                        width: Math.min(mainWindow.width - 40, 480)
                        Instantiator {
                            model: gpxFilesModel
                            delegate: MenuItem {
                                text: model.displayName
                                font: Theme.defaultFont
                                onTriggered: plugin.readAndLoadGpxFile(model.filePath)
                            }
                            onObjectAdded: (index, object) => projectFilesMenu.insertItem(index, object)
                            onObjectRemoved: (index, object) => projectFilesMenu.removeItem(object)
                        }
                        MenuItem {
                            text: qsTr("No supported files in the project folder")
                            font: Theme.tipFont
                            enabled: false
                            visible: gpxFilesModel.count === 0
                            height: visible ? implicitHeight : 0
                        }
                    }
                }   // end Tab 0

                // ── Tab 1 : Content ───────────────────────────────────────────
                ColumnLayout {
                    width: parent.width
                    spacing: 10

                    Label {
                        Layout.fillWidth: true
                        text: _convertedFrom !== ""
                              ? qsTr("Converted from %1 to GeoJSON (WGS 84) — edit below if needed:").arg(_convertedFrom)
                              : qsTr("File content — paste or edit below:")
                        font: Theme.tipFont; color: Theme.secondaryTextColor
                        wrapMode: Text.Wrap
                    }
                    // Full-width divider line
                    Rectangle {
                        Layout.fillWidth: true
                        height: 1
                        color: Theme.secondaryTextColor
                        opacity: 0.3
                    }
                    ScrollView {
                        Layout.fillWidth: true
                        Layout.preferredHeight: 260
                        clip: true
                        contentWidth: availableWidth
                        ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
                        ScrollBar.vertical.policy:   ScrollBar.AsNeeded

                        TextArea {
                            id: gpxTextArea
                            width: parent.width
                            topPadding: 4; bottomPadding: 4
                            leftPadding: 6; rightPadding: 6
                            placeholderText: text.length > 0 ? "" : qsTr("<?xml version=\"1.0\"?>\n<gpx …>\n  …\n</gpx>")
                            wrapMode: TextArea.WrapAnywhere
                            font.family: "monospace"
                            font.pointSize: Theme.tipFont.pointSize
                            background: Rectangle { color: "transparent" }
                            onTextChanged: {
                                if (text.trim().length > 0 && !activeFocus) {
                                    _importedFormat = detectFormatFromContent(text)
                                    onFileLoaded(text)
                                }
                            }
                        }
                    }
                }   // end Tab 1

                // ── Tab 2 : Field mapping ─────────────────────────────────────
                ColumnLayout {
                    width: parent.width
                    spacing: 10

                    Label {
                        Layout.fillWidth: true
                        text: (pointMappingSection.visible || lineMappingSection.visible)
                              ? qsTr("Layer field  →  source  (or ignore):")
                              : qsTr("Load a file and choose a destination layer to see field mapping.")
                        font: Theme.tipFont; color: Theme.secondaryTextColor; wrapMode: Text.Wrap
                    }
                    // No inner ScrollView here — the outer importScrollView
                    // handles scrolling for the whole tab, so the field
                    // mapping rows just lay out at their natural height.
                    // Source lists depend on the file's format and the
                    // destination kind — see getFieldMappingSources().
                    MappingSection {
                        id: pointMappingSection
                        visible: _fileHasPoints && pointLayerSelector.currentIndex > 0 && pointMappingModel.count > 0
                        title: qsTr("Points → %1").arg(pointLayerSelector.currentText)
                        mappingModel: pointMappingModel
                        sources: plugin._pointMappingSources
                    }
                    MappingSection {
                        id: lineMappingSection
                        visible: _fileHasLines && lineLayerSelector.currentIndex > 0 && lineMappingModel.count > 0
                        title: qsTr("Lines → %1").arg(lineLayerSelector.currentText)
                        mappingModel: lineMappingModel
                        sources: plugin._lineMappingSources
                    }
                }   // end Tab 2

            }   // end StackLayout

            }   // end importContent ColumnLayout
            }   // end importScrollView

            // ── Actions ───────────────────────────────────────────────────────
            // Outside the scroll area so they are always on screen: inside it,
            // the button could sit below the visible area with no hint, and
            // the green Import/Export mode switch at the top got tapped instead.
            RowLayout {
                Layout.fillWidth: true
                spacing: 8
                Button {
                    Layout.fillWidth: true
                    text: qsTr("Show on map")
                    font: Theme.defaultFont
                    enabled: _contentLoaded
                    onClicked: showOnMap()
                }
                Button {
                    Layout.fillWidth: true
                    text: qsTr("Import now")
                    font: Theme.defaultFont
                    enabled: _canImport
                    onClicked: startImport()
                }
            }

            // ── Status / progress (always visible, below tabs) ────────────────
            ProgressBar {
                id: progressBar
                Layout.fillWidth: true
                visible: false
                from: 0; to: 1; value: 0
                indeterminate: false
            }
            Label {
                id: statusLabel
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                font: Theme.tipFont
                color: Theme.secondaryTextColor
                text: ""
            }

            }   // end import ColumnLayout

            // ══════════════════════════════════════════════════════════════════
            //  EXPORT section
            // ══════════════════════════════════════════════════════════════════
            ColumnLayout {
                visible: _isExportMode
                Layout.fillWidth: true
                spacing: 12

            // ── Scrollable content (everything except Export/status/share) ────
            ScrollView {
                id: exportScrollView
                Layout.fillWidth: true
                Layout.preferredHeight: Math.min(exportContent.implicitHeight, mainWindow.height * 0.45)
                clip: true
                // contentWidth = visible width: scroll up/down only, never sideways
                contentWidth: availableWidth
                ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
                ScrollBar.vertical.policy:   ScrollBar.AsNeeded

            ColumnLayout {
                id: exportContent
                // Fixed gap for the scroll bar: its width changes (8–16) as it
                // appears/activates, which would make the layout shift sideways.
                width: exportScrollView.availableWidth - 20
                spacing: 12

                Label { text: qsTr("Layer to export"); font: Theme.defaultFont; color: Theme.mainTextColor }
                ComboBox {
                    id: exportLayerSelector
                    Layout.fillWidth: true
                    model: []
                    font: Theme.defaultFont
                    onCurrentTextChanged: {
                        updateExportFormats()
                        updateExportLabelSelector()
                        loadExportFeatures()
                    }
                }

                // ── Label field ───────────────────────────────────────────────
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 6
                    Label { text: qsTr("Label field:"); font: Theme.tipFont; color: Theme.secondaryTextColor }
                    ComboBox {
                        id: exportLabelSelector
                        Layout.fillWidth: true
                        font: Theme.tipFont
                        model: ["(auto)"]
                        onCurrentTextChanged: {
                            if (_exportLabelUpdating) return
                            if (exportFeaturesModel.count > 0) loadExportFeatures()
                        }
                    }
                }

                // ── Feature checklist ─────────────────────────────────────────
                RowLayout {
                    Layout.fillWidth: true
                    Label {
                        id: exportFeaturesLabel
                        Layout.fillWidth: true
                        text: exportFeaturesModel.count > 0
                              ? qsTr("%1 feature(s) — tick to select:").arg(exportFeaturesModel.count)
                              : qsTr("No features loaded")
                        font: Theme.tipFont; color: Theme.secondaryTextColor; wrapMode: Text.Wrap
                    }
                    Button {
                        text: qsTr("All"); font: Theme.tipFont
                        visible: exportFeaturesModel.count > 0
                        onClicked: { for (var i = 0; i < exportFeaturesModel.count; i++) exportFeaturesModel.setProperty(i, "checked", true) }
                    }
                    Button {
                        text: qsTr("None"); font: Theme.tipFont
                        visible: exportFeaturesModel.count > 0
                        onClicked: { for (var i = 0; i < exportFeaturesModel.count; i++) exportFeaturesModel.setProperty(i, "checked", false) }
                    }
                }
                // No inner ScrollView here — the outer exportScrollView
                // handles scrolling for the whole export tab.
                ColumnLayout {
                    Layout.fillWidth: true
                    visible: exportFeaturesModel.count > 0
                    spacing: 0
                    Repeater {
                        model: exportFeaturesModel
                        delegate: CheckBox {
                            Layout.fillWidth: true
                            text: label
                            checked: model.checked
                            font: Theme.tipFont
                            onCheckedChanged: exportFeaturesModel.setProperty(index, "checked", checked)
                        }
                    }
                }
            }   // end exportContent ColumnLayout
            }   // end exportScrollView

                // ── Export… (outside the scroll area: always visible) ─────────
                // The file type, file name and where the file goes come next,
                // in exportOptionsDialog, so they are never buried below a long
                // feature list.
                Button {
                    id: exportNextButton
                    Layout.fillWidth: true
                    text: qsTr("Export…")
                    font: Theme.defaultFont
                    enabled: exportLayerSelector.currentIndex >= 0
                    onClicked: plugin.openExportOptions()
                }
            }   // end export ColumnLayout

        }   // end outer ColumnLayout
    }   // end gpxDialog

    // ══════════════════════════════════════════════════════════════════════════
    //  Export options: file type, file name and where the file goes
    //  The second step of an export: opened by Export… in the Export view (for
    //  the ticked features) or straight from QField's feature menus (quick
    //  export, see _openQuickExport()).
    // ══════════════════════════════════════════════════════════════════════════
    Dialog {
        id: exportOptionsDialog
        parent: mainWindow.contentItem
        title: qsTr("Export")
        standardButtons: Dialog.Close
        closePolicy: Popup.CloseOnEscape
        modal: true

        anchors.centerIn: parent
        width:  parent.width - 20
        height: Math.min(implicitHeight, parent.height - Theme.popupScreenEdgeMargin * 2)

        // From the Export view this goes back to the feature list.
        onAboutToShow: {
            var b = standardButton(Dialog.Close)
            if (b) b.text = _quickExport ? qsTr("Close") : qsTr("Back")
        }
        onClosed: _endQuickExport()

        ColumnLayout {
            anchors.left:  parent.left
            anchors.right: parent.right
            spacing: 12

            ScrollView {
                id: exportOptionsScrollView
                Layout.fillWidth: true
                Layout.preferredHeight: Math.min(exportOptionsContent.implicitHeight, mainWindow.height * 0.45)
                clip: true
                // contentWidth = visible width: scroll up/down only, never sideways
                contentWidth: availableWidth
                ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
                ScrollBar.vertical.policy:   ScrollBar.AsNeeded

                ColumnLayout {
                    id: exportOptionsContent
                    // Fixed gap for the scroll bar (see exportContent).
                    width: exportOptionsScrollView.availableWidth - 20
                    spacing: 12

                    // ── What is being exported ────────────────────────────────
                    Label {
                        Layout.fillWidth: true
                        text: _exportSummary
                        font: Theme.defaultFont; color: Theme.mainTextColor
                        wrapMode: Text.Wrap
                    }

                    // ── File type ─────────────────────────────────────────────
                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 6
                        Label { text: qsTr("File type:"); font: Theme.defaultFont; color: Theme.mainTextColor }
                        ComboBox {
                            id: exportFormatSelector
                            Layout.fillWidth: true
                            font: Theme.defaultFont
                            model: []   // set per layer — see updateExportFormats()
                        }
                    }
                    Label {
                        Layout.fillWidth: true
                        visible: text !== ""
                        font: Theme.tipFont; color: Theme.secondaryTextColor
                        wrapMode: Text.Wrap; opacity: 0.7
                        text: exportFormatHint(exportFormatSelector.currentText)
                    }

                    // ── File name ─────────────────────────────────────────────
                    Label {
                        text: qsTr("File name")
                        font: Theme.defaultFont; color: Theme.mainTextColor
                    }
                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 4
                        TextField {
                            id: exportFilenameField
                            Layout.fillWidth: true
                            font: Theme.defaultFont
                            placeholderText: qsTr("e.g. my_track")
                        }
                        Label {
                            text: extForFormat(exportFormatSelector.currentText)
                            font: Theme.defaultFont; color: Theme.secondaryTextColor
                        }
                    }
                    Label {
                        Layout.fillWidth: true
                        font: Theme.tipFont; color: Theme.secondaryTextColor
                        wrapMode: Text.Wrap; opacity: 0.7
                        text: (_isMobile
                              ? qsTr("Save to project keeps the file in the project folder. Share… also sends it to an app (WhatsApp, email, Drive…); Save to folder… also puts a copy in a folder you pick (Android won't allow Download itself — create or pick a folder inside it).")
                              : qsTr("Save to project keeps the file in the project folder. Copy to folder… also puts a copy in a folder you pick."))
                              + (Qt.platform.os === "android" ? " " + qsTr("Quick Share… sends the file to a nearby Android phone, without any signal.") : "")
                              + " " + qsTr("QR code… shows a few features as codes for another phone to scan (no file, no signal).")
                    }
                }
            }

            // ── Actions (outside the scroll area: always visible) ─────────────
            // Every action first saves the file in the project folder (the only
            // place plugins may write); Share… and Save to folder… then hand
            // that file to the OS — see _handOffExport().
            Button {
                Layout.fillWidth: true
                text: qsTr("Save to project")
                font: Theme.defaultFont
                enabled: _canExport
                onClicked: startExport("save")
            }
            RowLayout {
                Layout.fillWidth: true
                spacing: 8
                visible: _canSendFile || _canExportToFolder
                Button {
                    Layout.fillWidth: true
                    visible: _canSendFile
                    text: _isMobile ? qsTr("Share…") : qsTr("Copy to folder…")
                    font: Theme.defaultFont
                    enabled: _canExport
                    onClicked: startExport("send")
                }
                Button {
                    Layout.fillWidth: true
                    visible: _canExportToFolder
                    text: qsTr("Save to folder…")
                    font: Theme.defaultFont
                    enabled: _canExport
                    onClicked: startExport("folder")
                }
            }
            // No-signal transfers: Quick Share (a file, Android to Android)
            // and QR codes (a few features, any phone) — see showQrCodes().
            RowLayout {
                Layout.fillWidth: true
                spacing: 8
                Button {
                    Layout.fillWidth: true
                    visible: _canSendFile && Qt.platform.os === "android"
                    text: qsTr("Quick Share…")
                    font: Theme.defaultFont
                    enabled: _canExport
                    onClicked: startExport("quickshare")
                }
                Button {
                    Layout.fillWidth: true
                    text: qsTr("QR code…")
                    font: Theme.defaultFont
                    enabled: _quickExport ? !!_quickLayer : exportLayerSelector.currentIndex >= 0
                    onClicked: plugin.showQrCodes()
                }
            }
            ProgressBar {
                id: exportProgressBar
                Layout.fillWidth: true
                visible: false
                from: 0; to: 1; value: 0
                indeterminate: false
            }
            Label {
                id: exportStatusLabel
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                font: Theme.tipFont; color: Theme.secondaryTextColor
                text: ""
            }
        }
    }   // end exportOptionsDialog

    // ══════════════════════════════════════════════════════════════════════════
    //  Settings — opened from QField's plugin list (see configure())
    // ══════════════════════════════════════════════════════════════════════════
    Dialog {
        id: settingsDialog
        parent: mainWindow.contentItem
        title: qsTr("GPX Appender settings")
        standardButtons: Dialog.Close
        modal: true

        anchors.centerIn: parent
        width: Math.min(parent.width - 20, 520)

        onAboutToShow: {
            importModesSwitch.checked     = gpxSettings.importUpdateModes
            featureMenuSwitch.checked     = gpxSettings.featureMenuEntry
            featureListMenuSwitch.checked = gpxSettings.featureListMenuEntry
            layerPanelSwitch.checked      = gpxSettings.layerPanelEntry
        }

        ColumnLayout {
            anchors.left:  parent.left
            anchors.right: parent.right
            spacing: 8

            Label {
                Layout.fillWidth: true
                text: qsTr("Add to QField's menus:")
                font: Theme.defaultFont; color: Theme.mainTextColor
                wrapMode: Text.Wrap
            }
            RowLayout {
                Layout.fillWidth: true
                spacing: 8
                Label {
                    Layout.fillWidth: true
                    text: qsTr("Export Feature… — in an open feature's menu")
                    font: Theme.tipFont; color: Theme.mainTextColor
                    wrapMode: Text.Wrap
                }
                Switch {
                    id: featureMenuSwitch
                    onToggled: {
                        gpxSettings.featureMenuEntry = checked
                        plugin._applyMenuSettings()
                    }
                }
            }
            RowLayout {
                Layout.fillWidth: true
                spacing: 8
                Label {
                    Layout.fillWidth: true
                    text: qsTr("Export Selected Feature(s)… — in the feature list's menu")
                    font: Theme.tipFont; color: Theme.mainTextColor
                    wrapMode: Text.Wrap
                }
                Switch {
                    id: featureListMenuSwitch
                    onToggled: {
                        gpxSettings.featureListMenuEntry = checked
                        plugin._applyMenuSettings()
                    }
                }
            }
            RowLayout {
                Layout.fillWidth: true
                spacing: 8
                Label {
                    Layout.fillWidth: true
                    text: qsTr("Export Layer… — in the layer panel (long-press a layer in the legend)")
                    font: Theme.tipFont; color: Theme.mainTextColor
                    wrapMode: Text.Wrap
                }
                Switch {
                    id: layerPanelSwitch
                    onToggled: gpxSettings.layerPanelEntry = checked
                }
            }
            Label {
                Layout.fillWidth: true
                text: qsTr("Switch these off to leave QField's menus and layer panel as they are. Exporting is always available from the GPX Appender button.")
                font: Theme.tipFont; color: Theme.secondaryTextColor
                wrapMode: Text.Wrap; opacity: 0.7
            }
            Label {
                Layout.fillWidth: true
                Layout.topMargin: 8
                text: qsTr("Import:")
                font: Theme.defaultFont; color: Theme.mainTextColor
                wrapMode: Text.Wrap
            }
            RowLayout {
                Layout.fillWidth: true
                spacing: 8
                Label {
                    Layout.fillWidth: true
                    text: qsTr("Update / replace on import — adds a Mode choice to Import that can change or delete features already in a layer")
                    font: Theme.tipFont; color: Theme.mainTextColor
                    wrapMode: Text.Wrap
                }
                Switch {
                    id: importModesSwitch
                    onToggled: {
                        gpxSettings.importUpdateModes = checked
                        if (!checked) importModeSelector.currentIndex = 0   // back to Add all
                    }
                }
            }
        }
    }   // end settingsDialog

    // Import → Mode: Replace layer contents asks first (see _askReplace()).
    Dialog {
        id: replaceConfirmDialog
        parent: mainWindow.contentItem
        title: qsTr("Replace layer contents?")
        standardButtons: Dialog.Yes | Dialog.Cancel
        modal: true
        anchors.centerIn: parent
        width: Math.min(parent.width - 20, 520)
        property string message: ""
        Label {
            width: parent.width
            text: replaceConfirmDialog.message
            font: Theme.defaultFont; color: Theme.mainTextColor
            wrapMode: Text.Wrap
        }
        onAccepted: plugin.startImport(true)
    }

    // Export options → QR code…: the codes, cycling every 2 s when there
    // are several (the reader takes them in any order). See showQrCodes().
    Dialog {
        id: qrDialog
        parent: mainWindow.contentItem
        title: qsTr("QR codes")
        standardButtons: Dialog.Close
        modal: true
        anchors.centerIn: parent
        width: Math.min(parent.width - 10, 560)
        property var    parts:   []
        property int    index:   0
        property bool   playing: true
        property string summary: ""
        onAboutToShow: { index = 0; playing = true }

        ColumnLayout {
            anchors.left:  parent.left
            anchors.right: parent.right
            spacing: 6
            Label {
                Layout.fillWidth: true
                text: qrDialog.summary
                font: Theme.defaultFont; color: Theme.mainTextColor
                wrapMode: Text.Wrap
            }
            Rectangle {
                // White surround: the quiet zone scanners need, also in dark mode
                readonly property real side: Math.min(qrDialog.availableWidth, mainWindow.height * 0.5)
                Layout.alignment: Qt.AlignHCenter
                Layout.preferredWidth: side
                Layout.preferredHeight: side
                color: "white"
                Image {
                    id: qrImage
                    anchors.fill: parent
                    anchors.margins: parent.width * 0.06
                    fillMode: Image.PreserveAspectFit
                    smooth: false
                    cache: false
                    sourceSize.width:  Math.round(width * Screen.devicePixelRatio)
                    sourceSize.height: Math.round(height * Screen.devicePixelRatio)
                    source: qrDialog.visible && qrDialog.parts.length > 0
                            ? "image://barcode/?text=" + encodeURIComponent(qrDialog.parts[Math.min(qrDialog.index, qrDialog.parts.length - 1)])
                            : ""
                }
                Label {
                    anchors.centerIn: parent
                    width: parent.width - 20
                    visible: qrImage.status === Image.Error
                    text: qsTr("This QField version can't draw QR codes.")
                    color: "black"
                    horizontalAlignment: Text.AlignHCenter
                    wrapMode: Text.Wrap
                }
            }
            Label {
                Layout.alignment: Qt.AlignHCenter
                visible: qrDialog.parts.length > 1
                text: qsTr("Code %1 of %2").arg(qrDialog.index + 1).arg(qrDialog.parts.length)
                font: Theme.defaultFont; color: Theme.mainTextColor
            }
            RowLayout {
                Layout.fillWidth: true
                visible: qrDialog.parts.length > 1
                spacing: 6
                Button {
                    Layout.fillWidth: true
                    text: qsTr("Previous")
                    font: Theme.tipFont
                    onClicked: { qrDialog.playing = false; qrDialog.index = (qrDialog.index + qrDialog.parts.length - 1) % qrDialog.parts.length }
                }
                Button {
                    Layout.fillWidth: true
                    text: qrDialog.playing ? qsTr("Pause") : qsTr("Play")
                    font: Theme.tipFont
                    onClicked: qrDialog.playing = !qrDialog.playing
                }
                Button {
                    Layout.fillWidth: true
                    text: qsTr("Next")
                    font: Theme.tipFont
                    onClicked: { qrDialog.playing = false; qrDialog.index = (qrDialog.index + 1) % qrDialog.parts.length }
                }
            }
            Label {
                Layout.fillWidth: true
                text: qsTr("On the other phone: GPX Appender → Browse… → Scan QR code…. Turn this screen's brightness up.")
                      + (qrDialog.parts.length > 1 ? " " + qsTr("The codes change every 2 seconds; keep the camera on the screen until all are read, in any order.") : "")
                font: Theme.tipFont; color: Theme.secondaryTextColor
                wrapMode: Text.Wrap
            }
        }
        Timer {
            interval: 2000
            repeat: true
            running: qrDialog.visible && qrDialog.playing && qrDialog.parts.length > 1
            onTriggered: qrDialog.index = (qrDialog.index + 1) % qrDialog.parts.length
        }
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  IMPORT logic
    // ══════════════════════════════════════════════════════════════════════════

    // Build a correctly-formed file:// URL from a plain path or an existing URL.
    // Handles Windows (C:\...), Unix/Android (/storage/...) and file:// inputs.
    function toFolderUrl(plainPath) {
        if (!plainPath) return ""
        var s = plainPath.toString()
        if (s.startsWith("file://"))
            return s.replace(/\/?$/, "")          // strip any trailing slash
        var p = s.replace(/\\/g, "/").replace(/\/$/, "")
        var prefix = p.match(/^[a-zA-Z]:/) ? "file:///" : "file://"
        var encoded = p.split("/").map(function(seg) {
            return seg.replace(/ /g, "%20")
        }).join("/")
        return prefix + encoded
    }

    // Kick off a fresh recursive scan of the project home directory.
    function refreshGpxFolder() {
        var raw = qgisProject.homePath || ""

        // Reset scan state
        _gpxScanVersion++
        _gpxScanQueue  = []
        _gpxScanning   = false
        _gpxCurrentDirLabel = ""
        gpxFilesModel.clear()

        // Clear all models before pointing at the new location
        gpxRootScanModel.folder   = ""
        gpxSubdirScanModel.folder = ""

        var rootUrl = toFolderUrl(raw)

        // Defer so model clearing takes effect before we set the new URL
        Qt.callLater(function() {
            gpxRootScanModel.folder = rootUrl   // files + sub-dirs in root
        })
    }

    // Advance to the next queued sub-directory scan.
    // Called when a sub-directory scan completes or when a new dir is enqueued
    // and nothing is currently scanning.
    function _gpxProcessNextDir() {
        if (_gpxScanQueue.length === 0) return
        var next = _gpxScanQueue.shift()
        _gpxCurrentDirLabel = next.label
        _gpxScanning = true
        gpxSubdirScanModel.folder = ""
        // Convert the plain filePath to a proper file:// URL before assigning
        var url = toFolderUrl(next.path)
        Qt.callLater(function() { gpxSubdirScanModel.folder = url })
    }

    // Read a GPX/KML/GeoJSON file and load it into the import dialog.
    // isPickedCopy: true when `path` is a temporary copy made by the device
    // file picker (Browse…). The copy is deleted once its content is loaded,
    // and foldername is left blank because the original folder is unknown.
    // QField only lets plugins read files inside the project folder; a file
    // outside it (only reachable via the fallback Qt dialog) is temporarily
    // moved into the project folder to read it, then moved back.
    // recent: the Recent-list entry being reopened (Browse… → a recent file);
    // a file that loads is put at the top of that list.
    function readAndLoadGpxFile(path, isPickedCopy, recent) {
        // Capture filename (no extension) and parent folder for field mapping
        var cleanPath = path.replace(/\\/g, "/")
        var parts = cleanPath.split("/").filter(function(s) { return s !== "" })
        // Unknown extension (e.g. "track.xml" from a browser download): the
        // format is sniffed from the content once it has been read.
        var knownExt = /\.(gpx|kml|geojson|json|csv)$/i.test(cleanPath)
        _importedFormat = detectFormat(path)
        _convertedFrom  = ""
        _importedFileName   = parts.length > 0
            ? parts[parts.length - 1].replace(/\.zip$/i, "")
                                     .replace(/\.(gpx|kml|kmz|geojson|json|csv|gpkg|shp|tab)$/i, "") : ""
        // (A kept copy of a picked file sits in a folder of ours, not the original one.)
        var folderKnown = !isPickedCopy && !(recent && recent.kind === "device")
        _importedFolderName = (folderKnown && parts.length > 1) ? parts[parts.length - 2] : ""

        fileLabel.text = FileUtils.fileName(path)
        _loadedName = fileLabel.text

        // GeoPackage, KMZ, Shapefile, MapInfo, zip: binary, read with GDAL.
        if (ogrSourceLabel(path) !== "") {
            if (_canReadOgr) {
                if (loadOgrFile(path, isPickedCopy) && !isPickedCopy) {
                    if (recent) _addRecent(recent)
                    else _recordLoadedFile(path)
                }
            } else {
                statusLabel.text = qsTr("Reading %1 files needs QField 4.0 or later.").arg(ogrSourceLabel(path))
                if (isPickedCopy) { try { platformUtilities.rmFile(path) } catch (e0) {} }
            }
            return
        }

        statusLabel.text = qsTr("Reading file…")
        progressBar.indeterminate = true
        progressBar.visible = true

        var readPath = path
        var tempPath = ""
        var loaded = false
        if (!FileUtils.isWithinProjectDirectory(path)) {
            var projDir = qgisProject.homePath
            tempPath = projDir + "/_gpx_tmp_" + FileUtils.fileName(path)
            if (!platformUtilities.renameFile(path, tempPath, true)) {
                statusLabel.text = qsTr("Could not access file. Paste content below.")
                progressBar.visible = false
                return
            }
            readPath = tempPath
        }
        try {
            var raw   = FileUtils.readFileContent(readPath)
            var text  = ""
            var asStr = String(raw)
            var looksValid = function(t) {
                var s = t.trim(), c = s.charAt(0)
                if (!knownExt) return c === "<" || c === "{" || c === "[" || looksLikeCsv(s)
                if (_importedFormat === "csv") return s.length > 0
                return _importedFormat === "geojson" ? (c === "{" || c === "[") : c === "<"
            }
            if (asStr && looksValid(asStr)) {
                text = asStr
            } else if (raw && raw.length > 0) {
                for (var i = 0; i < raw.length; i++)
                    text += String.fromCharCode(raw[i])
            }
            if (looksValid(text)) {
                if (!knownExt) _importedFormat = detectFormatFromContent(text)
                gpxTextArea.text = text
                Qt.callLater(function() { gpxTextArea.cursorPosition = 0 })
                onFileLoaded(text)
                loaded = true
            } else {
                statusLabel.text = qsTr("File not found or content looks wrong. Try Browse or paste below.")
            }
        } catch(e) {
            statusLabel.text = qsTr("Could not read file: ") + e
        }
        if (tempPath !== "")
            platformUtilities.renameFile(tempPath, path, true)
        // The picker's temporary copy is no longer needed — its content is
        // loaded (a copy is kept for the Recent list).
        if (isPickedCopy) {
            if (loaded) _keepPickedCopy(path)
            else { try { platformUtilities.rmFile(path) } catch(e) {} }
        } else if (loaded) {
            if (recent) _addRecent(recent)
            else _recordLoadedFile(path)
        }
        progressBar.indeterminate = false
        progressBar.value = 1
        progressBar.visible = false
    }

    // ── GeoPackage / KMZ / Shapefile / MapInfo (via GDAL) ────────────────────
    // Which GDAL-read format a path is ("" for the text formats).
    function ogrSourceLabel(path) {
        var p = String(path).toLowerCase()
        if (/\.gpkg$/.test(p))        return "GeoPackage"
        if (/\.kmz$/.test(p))         return "KMZ"
        if (/\.shp(\.zip)?$/.test(p)) return "Shapefile"
        if (/\.tab(\.zip)?$/.test(p)) return "MapInfo"
        if (/\.zip$/.test(p))         return qsTr("zip file")
        return ""
    }

    // Read the file with GDAL, convert its points and lines to GeoJSON in
    // WGS 84 and load that like a GeoJSON file — so the Content tab, Field
    // Map, Show on map and import all work as for the text formats.
    // Polygons are skipped (only point and line layers are import targets).
    function loadOgrFile(path, isPickedCopy) {
        statusLabel.text = qsTr("Reading file…")
        progressBar.indeterminate = true
        progressBar.visible = true
        var label = ogrSourceLabel(path)
        var readPath = path
        if (isPickedCopy) {
            // A unique name, so GDAL never reuses a handle it still holds
            // for an earlier copy with the same name.
            var unique = _pickerTempDir() + Date.now() + "_" + FileUtils.fileName(path)
            try { if (platformUtilities.renameFile(path, unique, true)) readPath = unique } catch (e0) {}
        }
        var res = null
        try { res = readOgrDataset(readPath) } catch (e) { res = { error: String(e) } }
        var loaded = !!res && !res.error && !!res.features && res.features.length > 0
        // The picker's temporary copy: if it loaded, a copy is kept for the
        // Recent list (under the original name); then it's deleted.
        if (isPickedCopy) {
            if (loaded) _keepPickedCopy(readPath, FileUtils.fileName(path))
            else { try { platformUtilities.rmFile(readPath) } catch (e2) {} }
        }
        progressBar.indeterminate = false
        progressBar.visible = false

        if (!res || res.error || res.features.length === 0) {
            // Don't leave the previous file's content loaded under this name.
            gpxTextArea.text = ""
            _fileHasPoints = false
            _fileHasLines  = false
            pointMappingModel.clear()
            lineMappingModel.clear()
        }
        if (!res || res.error) {
            statusLabel.text = qsTr("Could not read %1: %2").arg(fileLabel.text).arg(res ? res.error : "")
            return false
        }
        if (res.features.length === 0) {
            statusLabel.text = res.polygons > 0
                ? qsTr("%1 only has polygons — only points and lines can be imported.").arg(fileLabel.text)
                : qsTr("No points or lines found in %1.").arg(fileLabel.text)
            return false
        }
        // One feature per line keeps the Content tab quick to lay out.
        var text = '{"type":"FeatureCollection","features":[\n'
                 + res.features.map(function(f) { return JSON.stringify(f) }).join(",\n")
                 + '\n]}\n'
        _convertedFrom  = label
        _importedFormat = "geojson"
        gpxTextArea.text = text
        Qt.callLater(function() { gpxTextArea.cursorPosition = 0 })
        onFileLoaded(text)
        var notes = []
        if (res.layers > 1)   notes.push(qsTr("Read from %1 layers.").arg(res.layers))
        if (res.polygons > 0) notes.push(qsTr("%1 polygon(s) skipped — only points and lines can be imported.").arg(res.polygons))
        if (notes.length > 0) statusLabel.text += "\n" + notes.join("\n")
        return true
    }

    // Every layer of a GDAL dataset → { features: [GeoJSON features in WGS 84],
    // layers, polygons, error }. A .zip is opened through /vsizip/ (its files
    // must sit at the top level of the zip).
    function readOgrDataset(path) {
        var uri   = /\.zip$/i.test(path) ? "/vsizip/" + path : path
        var wgs84 = CoordinateReferenceSystemUtils.wgs84Crs()
        var out   = { features: [], layers: 0, polygons: 0, error: "" }
        var round = function(v, f) { return Math.round(v * f) / f }
        var id = 0
        for (; id < 100; id++) {
            var layer = LayerUtils.loadVectorLayer(uri + "|layerid=" + id, "gpx_appender_read", "ogr")
            if (!layer) break
            var valid = typeof layer.isValid === "function" ? layer.isValid() : layer.isValid
            if (!valid) { try { layer.deleteLater() } catch (e0) {} break }
            var names = []
            try { names = (layer.fields.names || []).slice() } catch (e1) {}
            // KMZ (LIBKML) adds its own KML element fields; keep Name/description.
            if (/\.kmz$/i.test(path))
                names = names.filter(function(n) { return kmlInternalFields.indexOf(n) === -1 })
            // A GPX inside a zip also lists every track/route vertex as a point layer.
            if (names.indexOf("track_seg_point_id") !== -1 || names.indexOf("route_point_id") !== -1) {
                try { layer.deleteLater() } catch (e2) {}
                continue
            }
            var crs = layer.crs
            var reproject = !(crs && crs.authid === "EPSG:4326")
            var toCoords = function(v) {
                var x = v.x, y = v.y, z = v.z
                if (reproject) {
                    var src = z !== null ? GeometryUtils.point(x, y, z) : GeometryUtils.point(x, y)
                    var dst = GeometryUtils.reprojectPoint(src, crs, wgs84)
                    x = dst.x; y = dst.y
                    if (z !== null) z = dst.z
                }
                var c = [round(x, 1e7), round(y, 1e7)]
                if (z !== null && isFinite(z)) c.push(round(z, 100))
                return c
            }
            var before = out.features.length
            var it = LayerUtils.createFeatureIterator(layer)
            while (it.hasNext()) {
                var f = it.next()
                var g = null
                try { g = parseWktGeometry(f.geometry.asWkt()) } catch (e3) {}
                if (!g || g.parts.length === 0) continue
                if (g.kind === "polygon") { out.polygons++; continue }
                var geometry
                if (g.kind === "point") {
                    var pts = g.parts.map(function(part) { return toCoords(part[0]) })
                    geometry = pts.length === 1 ? { type: "Point", coordinates: pts[0] }
                                                : { type: "MultiPoint", coordinates: pts }
                } else {
                    var lines = g.parts.filter(function(part) { return part.length >= 2 })
                                       .map(function(part) { return part.map(toCoords) })
                    if (lines.length === 0) continue
                    geometry = lines.length === 1 ? { type: "LineString", coordinates: lines[0] }
                                                  : { type: "MultiLineString", coordinates: lines }
                }
                var props = {}
                for (var k = 0; k < names.length; k++) {
                    var val = null
                    try { val = f.attribute(names[k]) } catch (e4) {}
                    props[names[k]] = _jsonValue(val)
                }
                out.features.push({ type: "Feature", properties: props, geometry: geometry })
            }
            it.close()
            if (out.features.length > before) out.layers++
            try { layer.deleteLater() } catch (e5) {}
        }
        if (id === 0) out.error = qsTr("GDAL could not open it.")
        return out
    }

    readonly property var kmlInternalFields: ["id", "timestamp", "begin", "end", "altitudeMode", "tessellate",
                                              "extrude", "visibility", "drawOrder", "icon", "snippet"]

    // An attribute value as plain JSON (dates as ISO 8601 text).
    function _jsonValue(v) {
        if (v === null || v === undefined) return null
        var t = typeof v
        if (t === "number")  return isFinite(v) ? v : null
        if (t === "string" || t === "boolean") return v
        if (v instanceof Date) {
            if (isNaN(v.getTime())) return null
            var midnight = v.getHours() === 0 && v.getMinutes() === 0 && v.getSeconds() === 0 && v.getMilliseconds() === 0
            return midnight ? Qt.formatDate(v, "yyyy-MM-dd") : v.toISOString()
        }
        return String(v)
    }

    // Vertices of a WKT geometry: { kind: "point" | "line" | "polygon",
    // parts: [[{x, y, z}, …], …] } (z is null without Z), or null when it
    // can't be read. Multi-geometries give one part per member; points give
    // one single-vertex part each. Accepts QGIS's "PointZ (…)" and EWKT.
    function parseWktGeometry(wkt) {
        var s = String(wkt || "").trim().replace(/^SRID=\d+;/i, "")
        var open = s.indexOf("(")
        if (open < 0) return null
        var head = s.substring(0, open).replace(/\s+/g, "").toUpperCase()
        var dim  = /ZM$/.test(head) ? "ZM" : /Z$/.test(head) ? "Z" : /M$/.test(head) ? "M" : ""
        var type = head.substring(0, head.length - dim.length)
        var kind = /POINT$/.test(type) ? "point"
                 : /(POLYGON|SURFACE|^TRIANGLE|^TIN)$/.test(type) ? "polygon"
                 : /(LINESTRING|CURVE|STRING)$/.test(type) ? "line" : ""
        if (!kind) return null
        var parts = []
        var re = /\(([^()]*)\)/g, m
        while ((m = re.exec(s)) !== null) {
            var verts = []
            var tuples = m[1].split(",")
            for (var i = 0; i < tuples.length; i++) {
                var c = tuples[i].trim().split(/\s+/)
                if (c.length < 2) continue
                var x = parseFloat(c[0]), y = parseFloat(c[1])
                if (!isFinite(x) || !isFinite(y)) continue
                var z = (dim !== "M" && c.length >= 3) ? parseFloat(c[2]) : NaN
                verts.push({ x: x, y: y, z: isFinite(z) ? z : null })
            }
            if (verts.length === 0) continue
            if (kind === "point") { for (var v = 0; v < verts.length; v++) parts.push([verts[v]]) }
            else parts.push(verts)
        }
        if (type === "COMPOUNDCURVE" && parts.length > 1)
            parts = [Array.prototype.concat.apply([], parts)]
        return { kind: kind, parts: parts }
    }

    // Determine which geometry kinds a loaded file contains, format-aware.
    function detectContentTypes(content) {
        if (_importedFormat === "csv") {
            var cf = parseCsvFeatures(content)
            return { hasLines: cf.lines.length > 0, hasWaypoints: cf.points.length > 0 }
        }
        if (_importedFormat === "kml") {
            return {
                hasLines:     content.indexOf("<LineString") !== -1,
                hasWaypoints: content.indexOf("<Point")      !== -1
            }
        }
        if (_importedFormat === "geojson") {
            var hasLines = false, hasWaypoints = false
            var gj = parseGeoJson(content)
            var feats = geoJsonFeatures(gj)
            for (var i = 0; i < feats.length; i++) {
                var t = (feats[i] && feats[i].geometry) ? feats[i].geometry.type : ""
                if (t === "Point" || t === "MultiPoint") hasWaypoints = true
                if (t === "LineString" || t === "MultiLineString") hasLines = true
            }
            return { hasLines: hasLines, hasWaypoints: hasWaypoints }
        }
        // GPX: distinguish true standalone waypoints (<wpt>) from track/route
        // vertices (<trkpt>, <rtept>) which are internal to a line geometry.
        // Only <wpt> elements justify showing point layers in the selector.
        var hasTracks = content.indexOf("<trkseg") !== -1 || content.indexOf("<trk>") !== -1
                     || content.indexOf("<trk ")   !== -1
        var hasRoutes = content.indexOf("<rte>") !== -1 || content.indexOf("<rte ") !== -1
        return {
            hasLines:     hasTracks || hasRoutes,
            hasWaypoints: content.indexOf("<wpt ") !== -1 || content.indexOf("<wpt>") !== -1
        }
    }

    function onFileLoaded(content) {
        var types = detectContentTypes(content)
        _fileHasPoints = types.hasWaypoints
        _fileHasLines  = types.hasLines
        refreshLayers()
        buildFieldMapping(content)
        var notes = [summariseFile(content, types.hasLines, types.hasWaypoints)]
        if (types.hasWaypoints && pointLayerSelector.count <= 1)
            notes.push(qsTr("No editable point layer in this project — the points can't be imported."))
        if (types.hasLines && lineLayerSelector.count <= 1)
            notes.push(qsTr("No editable line layer in this project — the lines can't be imported."))
        statusLabel.text = notes.join("\n")
    }

    // Rebuild one destination's Field Map rows (kind: "points" | "lines"):
    // one row per field of the chosen layer, auto-matched to a source from
    // the loaded file (GPX tag / KML name+description+ExtendedData / GeoJSON
    // property), or "filename" / "foldername" / "(ignore)".
    function buildDestinationMapping(kind, content) {
        if (content === undefined) content = gpxTextArea.text
        var isPoints = kind === "points"
        var model    = isPoints ? pointMappingModel : lineMappingModel
        var combo    = isPoints ? pointLayerSelector : lineLayerSelector
        var sources  = getFieldMappingSources(content, kind)
        var names    = []
        if (combo.currentIndex > 0) {
            var layer = qgisProject.mapLayersByName(combo.currentText)[0]
            if (layer) names = layer.fields.names
        }
        // Sources first, so new rows resolve their dropdown index against them
        if (isPoints) _pointMappingSources = sources
        else          _lineMappingSources  = sources
        model.clear()
        for (var i = 0; i < names.length; i++)
            model.append({ fieldName: names[i], sourceTag: autoMatchTagForField(names[i], sources) })
        if (isPoints) pointFieldNames = names
        else          lineFieldNames  = names
        _mappingRevision++
    }

    function buildFieldMapping(content) {
        buildDestinationMapping("points", content)
        buildDestinationMapping("lines", content)
    }
    // Build the list of source tags offered in the Field Map tab for the
    // current format / loaded content.
    function getFieldMappingSources(content, kind) {
        var sources = ["(ignore)"]
        if (_importedFormat === "csv") {
            var csv  = parseCsv(content)
            var cols = csvGeometryColumns(csv.header)
            sources = sources.concat(csv.header.filter(function(h, i) { return h !== "" && i !== cols.wkt }))
        } else if (_importedFormat === "kml") {
            sources = sources.concat(["name", "description"])
            sources = sources.concat(extractKmlDataNames(content))
        } else if (_importedFormat === "geojson") {
            sources = sources.concat(extractGeoJsonPropertyNames(content))
        } else if (kind === "lines") {
            // Tags read from <trk>/<rte> — see gpxLineAttrs()
            sources = sources.concat(["name", "desc", "cmt", "type", "time"])
        } else {
            sources = sources.concat(["name","time","desc","cmt","ele",
                                       "sat","hdop","vdop","pdop","sym","type",
                                       "fix","speed","course","magvar"])
        }
        sources.push("filename")
        sources.push("foldername")
        // de-duplicate while preserving order
        return sources.filter(function(v, i, a) { return a.indexOf(v) === i })
    }

    // Reverse alias lookup: given a layer field name, return the best-matching
    // source tag from `sources` (or "(ignore)" if no match).
    function autoMatchTagForField(fieldName, sources) {
        var fn = fieldName.toLowerCase()
        // Never fill a layer's own feature ids from the file (an import of an
        // exported GeoPackage/CSV would duplicate them); map them by hand if needed.
        if (fn === "fid" || fn === "ogc_fid" || fn === "uuid") return "(ignore)"

        // Direct case-insensitive match against whatever sources are available —
        // covers GeoJSON properties and KML ExtendedData fields, which are
        // arbitrary names not covered by the alias table below.
        for (var i = 0; i < sources.length; i++) {
            if (sources[i].toLowerCase() === fn) return sources[i]
        }

        var aliases = {
            "ele":         ["ele","elevation","elev","altitude","alt","height"],
            "time":        ["time","timestamp","datetime","date_time","date"],
            "name":        ["name","label"],
            "desc":        ["desc","description","notes"],
            "description": ["desc","description","notes"],
            "cmt":         ["cmt","comment","comments","note"],
            "sat":         ["sat","satellites","num_sat"],
            "hdop":        ["hdop"],
            "vdop":        ["vdop"],
            "pdop":        ["pdop"],
            "sym":         ["sym","symbol","icon"],
            "type":        ["type","feature_type","feat_type"],
            "fix":         ["fix","fix_type"],
            "speed":       ["speed"],
            "course":      ["course","bearing","direction"],
            "magvar":      ["magvar","magnetic_variation"]
        }
        for (var tag in aliases) {
            if (sources.indexOf(tag) === -1) continue
            if (aliases[tag].indexOf(fn) !== -1) return tag
        }
        return "(ignore)"
    }

    // Fill the two destination dropdowns with editable point / line layers.
    // Index 0 is always "(don't import)". A previous choice is kept while the
    // layer still exists; otherwise the first layer is preselected.
    function refreshLayers() {
        var layers = ProjectUtils.mapLayers(qgisProject)
        var pts = [], lns = []
        for (var id in layers) {
            var layer = layers[id]
            if (!layer || !layer.supportsEditing || layer.readOnly === true) continue
            var gt = layer.geometryType ? layer.geometryType() : -1
            if (gt === Qgis.GeometryType.Point)     pts.push(layer.name)
            else if (gt === Qgis.GeometryType.Line) lns.push(layer.name)
        }
        _setDestinationModel(pointLayerSelector, pts)
        _setDestinationModel(lineLayerSelector, lns)
    }

    function _setDestinationModel(combo, names) {
        names.sort()
        var previous = combo.currentIndex > 0 ? combo.currentText : ""
        combo.model = [qsTr("(don't import)")].concat(names)
        var idx = previous ? names.indexOf(previous) : -1
        combo.currentIndex = idx >= 0 ? idx + 1 : (names.length > 0 ? 1 : 0)
    }
    // Import every kind the file contains into its chosen destination layer.
    // confirmed: Replace layer contents was confirmed (replaceConfirmDialog).
    function startImport(confirmed) {
        var content = gpxTextArea.text.trim()
        if (!content) { statusLabel.text = qsTr("Please load or paste file content first."); return }

        var types = detectContentTypes(content)
        var jobs = []
        if (types.hasWaypoints && pointLayerSelector.currentIndex > 0)
            jobs.push({ kind: "points", layerName: pointLayerSelector.currentText })
        if (types.hasLines && lineLayerSelector.currentIndex > 0)
            jobs.push({ kind: "lines", layerName: lineLayerSelector.currentText })
        if (jobs.length === 0) {
            statusLabel.text = qsTr("Choose a destination layer for the points and/or lines in this file.")
            return
        }
        if (_importMode === "replace" && confirmed !== true) {
            _askReplace(jobs, content)
            return
        }

        statusLabel.text = qsTr("Importing…")
        progressBar.indeterminate = true
        progressBar.visible = true

        var report = [], total = 0, changes = 0
        for (var j = 0; j < jobs.length; j++) {
            var job  = jobs[j]
            var what = job.kind === "points" ? qsTr("point(s)") : qsTr("line(s)")
            var layer = qgisProject.mapLayersByName(job.layerName)[0]
            if (!layer) { report.push(qsTr("Layer not found: %1").arg(job.layerName)); continue }
            _importFailedCount = 0
            var count = 0
            var ctx = _prepareImportMode(layer, job.kind)
            if (ctx && ctx.error) { report.push(ctx.error); continue }
            _importCtx = ctx
            try {
                count = job.kind === "lines" ? importAsLines(layer, content)
                                             : importAsPoints(layer, content)
            } catch (e) {
                _importCtx = null
                // Report the error rather than leaving the status stuck
                report.push(qsTr("Import into '%1' failed: %2").arg(job.layerName).arg(String(e)))
                continue
            }
            _importCtx = null
            total += count
            if (ctx) {
                if (ctx.mode === "replace") _deleteReplaced(layer, ctx, count)
                changes += count + ctx.updated + ctx.deleted
                report.push(_importModeReport(job.layerName, what, ctx, count))
                continue
            }
            changes += count
            if (count > 0) {
                var line = qsTr("%1 %2 imported into '%3'.").arg(count).arg(what).arg(job.layerName)
                if (_importFailedCount > 0)
                    line += qsTr(" %1 could not be saved — check required fields; details are in the QField message log.").arg(_importFailedCount)
                report.push(line)
            } else if (_importFailedCount > 0) {
                report.push(qsTr("'%1' refused all %2 %3 — most likely a required (NOT NULL) field has no value. Map a source to it on the Field Map tab, or see the QField message log.")
                            .arg(job.layerName).arg(_importFailedCount).arg(what))
            } else {
                report.push(qsTr("No %1 found for '%2' — check the file is valid.").arg(what).arg(job.layerName))
            }
        }
        // Mention kinds in the file that were deliberately left out
        if (types.hasWaypoints && pointLayerSelector.currentIndex <= 0)
            report.push(qsTr("Points were not imported (no point destination chosen)."))
        if (types.hasLines && lineLayerSelector.currentIndex <= 0)
            report.push(qsTr("Lines were not imported (no line destination chosen)."))

        progressBar.indeterminate = false
        progressBar.value = 1.0
        statusLabel.text = report.join("\n")
        if (_importMode === "add") {
            if (total > 0) mainWindow.displayToast(qsTr("%1 feature(s) imported").arg(total))
        } else if (changes > 0) {
            mainWindow.displayToast(qsTr("Import finished — see the summary"))
        }
    }

    // ── Import modes (Settings → Update / replace on import) ─────────────────
    //   add      — every feature is added (the default; the only mode when
    //              the setting is off)
    //   addNew   — features whose Match on value is already in the layer are skipped
    //   upsert   — those are updated instead; the rest are added
    //   update   — those are updated; nothing is added
    //   replace  — everything is added, then the layer's old features deleted
    // A value matching more than one feature is ambiguous: those are left alone.
    // Updates and deletions go through QField's feature model / LayerUtils, like
    // edits made in QField (QFieldCloud records them; layer locks apply).
    property var _importCtx:       null   // the running import's mode state, or null (add)
    property int _mappingRevision: 0      // bumped when a Field Map changes (Match on lists mapped fields)
    readonly property string _importMode: gpxSettings.importUpdateModes && importModeSelector.currentValue
                                          ? importModeSelector.currentValue : "add"
    readonly property bool _importMatches: _importMode === "addNew" || _importMode === "upsert" || _importMode === "update"
    readonly property bool _importUpdates: _importMode === "upsert" || _importMode === "update"

    function _importModeHint(mode) {
        switch (mode) {
        case "addNew":  return qsTr("Features whose Match on value is already in the layer are skipped, so importing the same file again doesn't add them twice.")
        case "upsert":  return qsTr("Features already in the layer (same Match on value) get the file's values for the mapped fields; the rest are added.")
        case "update":  return qsTr("Only features already in the layer (same Match on value) are changed; nothing is added.")
        case "replace": return qsTr("The file's features are added, then everything that was in the layer before is deleted. You'll be asked to confirm.")
        default:        return qsTr("Every feature in the file is added.")
        }
    }

    // Layer fields with a source on a Field Map — the Match on choices.
    function _mappedFields(model) {
        var out = []
        for (var i = 0; i < model.count; i++) {
            var it = model.get(i)
            if (it.sourceTag !== "(ignore)") out.push(it.fieldName)
        }
        return out
    }
    // Keep the user's Match on choice while it's still offered; otherwise
    // prefer an id- or name-like field.
    function _restoreMatchField(combo) {
        var names = combo.model || []
        var idx = combo.chosen ? names.indexOf(combo.chosen) : -1
        var prefer = ["uuid", "guid", "globalid", "name", "id", "label", "title"]
        for (var p = 0; p < prefer.length && idx < 0; p++) {
            for (var i = 0; i < names.length; i++) {
                if (String(names[i]).toLowerCase() === prefer[p]) { idx = i; break }
            }
        }
        combo.currentIndex = idx >= 0 ? idx : (names.length > 0 ? 0 : -1)
    }

    // The value features are matched on: trimmed text, numbers compared as numbers.
    function _matchKey(v) {
        if (v === null || v === undefined) return ""
        var s = String(v).trim()
        if (/^-?\d+(\.\d+)?$/.test(s)) return String(Number(s))
        return s
    }
    function _sameValue(a, b) {
        var ea = a === null || a === undefined || String(a) === ""
        var eb = b === null || b === undefined || String(b) === ""
        if (ea || eb) return ea === eb
        if (a instanceof Date) {
            var t = Date.parse(String(b))
            return !isNaN(t) && Math.abs(t - a.getTime()) < 1000
        }
        return _matchKey(a) === _matchKey(b)
    }

    // The mode state for one import job, null for a plain add, or { error }.
    function _prepareImportMode(layer, kind) {
        var mode = _importMode
        if (mode === "add") return null
        var what = kind === "lines" ? qsTr("lines") : qsTr("points")
        var ctx = { mode: mode, fields: _mappedFields(kind === "lines" ? lineMappingModel : pointMappingModel),
                    matchField: "", index: {}, oldFids: [],
                    updateGeometry: importUpdateGeometry.checked, fillEmptyOnly: importFillEmptyOnly.checked,
                    updated: 0, unchanged: 0, skipped: 0, notFound: 0, ambiguous: 0,
                    deleted: 0, deleteFailed: 0, keptOld: false }
        if (mode !== "replace") {
            var mf = kind === "lines" ? lineMatchSelector.currentText : pointMatchSelector.currentText
            if (!mf || ctx.fields.indexOf(mf) < 0)
                return { error: qsTr("'%1': to match the %2, choose a Match on field — it needs a source on the Field Map tab.").arg(layer.name).arg(what) }
            ctx.matchField = mf
        }
        // What is in the layer now: the old ids (replace), or the features by match value
        var it = LayerUtils.createFeatureIterator(layer)
        while (it.hasNext()) {
            var f = it.next()
            if (mode === "replace") { ctx.oldFids.push(f.id); continue }
            var k = _matchKey(f.attribute(ctx.matchField))
            if (k === "") continue
            if (!ctx.index[k]) ctx.index[k] = []
            ctx.index[k].push(f)
        }
        it.close()
        return ctx
    }

    // Write one feature built from the file (attributes stamped from the
    // Field Map). Returns true when it was added.
    function _writeImported(layer, feat) {
        var ctx = _importCtx
        if (!ctx || ctx.mode === "add" || ctx.mode === "replace") return _createImported(feat)
        var key  = _matchKey(feat.attribute(ctx.matchField))
        var hits = key !== "" ? (ctx.index[key] || []) : []
        if (hits.length > 0 && ctx.mode === "addNew") { ctx.skipped++; return false }
        if (hits.length > 1) { ctx.ambiguous++; return false }
        if (hits.length === 1) { _updateImported(ctx, hits[0], feat); return false }
        if (ctx.mode === "update") { ctx.notFound++; return false }
        return _createImported(feat)
    }
    function _createImported(feat) {
        importFeatureModel.feature = feat
        if (importFeatureModel.create()) return true
        _importFailedCount++
        return false
    }
    // Copy the file's values for the mapped fields (and optionally the
    // geometry) onto the matching feature; a field with no value in the file
    // keeps its value. Nothing is written when nothing differs.
    function _updateImported(ctx, existing, feat) {
        var changed = false
        for (var i = 0; i < ctx.fields.length; i++) {
            var name = ctx.fields[i]
            var nv = feat.attribute(name)
            if (nv === null || nv === undefined || String(nv) === "") continue
            var ov = existing.attribute(name)
            var empty = ov === null || ov === undefined || String(ov) === ""
            if (ctx.fillEmptyOnly && !empty) continue
            if (_sameValue(ov, nv)) continue
            existing.setAttribute(name, nv)
            changed = true
        }
        if (ctx.updateGeometry) {
            var a = "", b = ""
            try { a = existing.geometry.asWkt(); b = feat.geometry.asWkt() } catch (e) {}
            if (!a || a !== b) { existing.geometry = feat.geometry; changed = true }
        }
        if (!changed) { ctx.unchanged++; return }
        importFeatureModel.feature = existing
        if (importFeatureModel.save()) ctx.updated++
        else _importFailedCount++
    }

    // Replace layer contents: once every feature from the file is in, delete
    // the ones that were there before. If any could not be added, nothing is
    // deleted, so no data is lost. Like a delete in QField, records linked to
    // a deleted feature through the project's relations go with it.
    function _deleteReplaced(layer, ctx, added) {
        if (added === 0 || _importFailedCount > 0) { ctx.keptOld = ctx.oldFids.length > 0; return }
        for (var i = 0; i < ctx.oldFids.length; i++) {
            var ok = false
            try { ok = LayerUtils.deleteFeature(qgisProject, layer, ctx.oldFids[i], true) } catch (e) {}
            if (ok) ctx.deleted++
            else ctx.deleteFailed++
        }
    }

    function _importModeReport(layerName, what, ctx, added) {
        var parts = []
        if (added > 0)          parts.push(qsTr("%1 added").arg(added))
        if (ctx.updated > 0)    parts.push(qsTr("%1 updated").arg(ctx.updated))
        if (ctx.unchanged > 0)  parts.push(qsTr("%1 already up to date").arg(ctx.unchanged))
        if (ctx.skipped > 0)    parts.push(qsTr("%1 already in the layer (skipped)").arg(ctx.skipped))
        if (ctx.notFound > 0)   parts.push(qsTr("%1 not in the layer (not added)").arg(ctx.notFound))
        if (ctx.ambiguous > 0)  parts.push(qsTr("%1 matched more than one feature (left alone)").arg(ctx.ambiguous))
        if (ctx.deleted > 0)    parts.push(qsTr("%1 old feature(s) deleted").arg(ctx.deleted))
        if (_importFailedCount > 0) parts.push(qsTr("%1 could not be saved").arg(_importFailedCount))
        var s = qsTr("'%1', %2: ").arg(layerName).arg(what)
              + (parts.length > 0 ? parts.join(", ") : qsTr("nothing found to import")) + "."
        if (ctx.keptOld)
            s += " " + qsTr("Not every feature from the file could be added, so the %1 old feature(s) were kept — nothing was deleted.").arg(ctx.oldFids.length)
        if (ctx.deleteFailed > 0)
            s += " " + qsTr("%1 old feature(s) could not be deleted.").arg(ctx.deleteFailed)
        if (_importFailedCount > 0)
            s += " " + qsTr("Check required fields; details are in the QField message log.")
        return s
    }

    // Replace layer contents: say what will happen and ask first.
    function _askReplace(jobs, content) {
        var lines = []
        for (var j = 0; j < jobs.length; j++) {
            var layer = qgisProject.mapLayersByName(jobs[j].layerName)[0]
            if (!layer) continue
            var have = 0
            try {
                var it = LayerUtils.createFeatureIterator(layer)
                while (it.hasNext()) { it.next(); have++ }
                it.close()
            } catch (e) {}
            var isLines  = jobs[j].kind === "lines"
            var incoming = isLines ? parseFileLines(content).length : parseFilePoints(content).length
            lines.push(qsTr("• '%1': its %2 feature(s) are replaced by the %3 %4 in the file.")
                       .arg(layer.name).arg(have).arg(incoming).arg(isLines ? qsTr("line(s)") : qsTr("point(s)")))
        }
        replaceConfirmDialog.message = lines.join("\n") + "\n\n"
                + qsTr("The file's features are added first; the old ones are deleted only if all of them were added. Records linked to the deleted features (e.g. in child tables) are deleted with them, as when deleting in QField. This can't be undone.")
        replaceConfirmDialog.open()
    }
    // True when the layer's geometry type stores Z (PointZ = 1001,
    // LineStringZM = 3002, legacy 2.5D types flagged with 0x80000000).
    // QGIS rejects Z geometries on a 2D layer at commit time ("geometry type
    // is not compatible with the current layer"), so elevation is only
    // written when the layer can hold it.
    function layerHasZ(layer) {
        var t = -1
        try { t = layer.wkbType() } catch (e) {}
        if (typeof t !== "number" || t < 0) return true   // unknown → keep Z
        if (t >= 0x80000000) return true                  // 2.5D types
        var dim = Math.floor(t / 1000)                    // 0 XY, 1 Z, 2 M, 3 ZM
        return dim === 1 || dim === 3
    }

    function gpxPointToLayerCrs(p, layerCrs) {
        var wgs84 = CoordinateReferenceSystemUtils.wgs84Crs()
        var src = (p.ele !== null)
            ? GeometryUtils.point(p.lon, p.lat, p.ele)
            : GeometryUtils.point(p.lon, p.lat)
        return GeometryUtils.reprojectPoint(src, wgs84, layerCrs)
    }

    // Stamp attributes onto a feature using one destination's field mapping.
    // sourceTag can be a source tag name, "filename", "foldername", or "(ignore)".
    function stampMappedFields(feat, p, model, fieldNames) {
        for (var i = 0; i < model.count; i++) {
            var item = model.get(i)
            if (item.sourceTag === "(ignore)") continue
            var val = null
            if      (item.sourceTag === "filename")   val = _importedFileName
            else if (item.sourceTag === "foldername") val = _importedFolderName
            else                                      val = p[item.sourceTag]
            if (val === undefined || val === null || val === "") continue
            var fieldIdx = fieldNames.indexOf(item.fieldName)
            if (fieldIdx >= 0) feat.setAttribute(fieldIdx, String(val))
        }
    }
    // Points in the loaded content, in WGS 84: [{lat, lon, ele, name, …}].
    // Used by import and Show on map.
    function parseFilePoints(content) {
        if (_importedFormat === "csv")     return parseCsvFeatures(content).points
        if (_importedFormat === "kml")     return parseKmlPoints(content)
        if (_importedFormat === "geojson") return parseGeoJsonPoints(parseGeoJson(content))
        // Only standalone waypoints become points; track/route vertices
        // belong to lines (see the README's layer-type rules).
        return parsePointElements(content, "wpt")
    }

    // Lines in the loaded content, in WGS 84:
    // [{ points: [{lat, lon, ele, …}], attrs: {name, …} }]. Used by import and Show on map.
    function parseFileLines(content) {
        if (_importedFormat === "csv")     return parseCsvFeatures(content).lines
        if (_importedFormat === "kml")     return parseKmlLines(content)
        if (_importedFormat === "geojson") return parseGeoJsonLines(parseGeoJson(content))
        // Each track segment becomes one line carrying its parent <trk>'s
        // tags (name, desc, …), so the Field Map applies to tracks too.
        var groups = []
        var trks = splitByTag(content, "trk")
        if (trks.length === 0) trks = [content]   // e.g. <trk> written with attributes
        for (var k = 0; k < trks.length; k++) {
            var segs = splitByTag(trks[k], "trkseg")
            for (var i = 0; i < segs.length; i++) {
                var pts = parsePointElements(segs[i], "trkpt")
                if (pts.length >= 2) groups.push({ points: pts, attrs: gpxLineAttrs(trks[k], pts) })
            }
        }
        var rtes = splitByTag(content, "rte")
        for (var j = 0; j < rtes.length; j++) {
            var rpts = parsePointElements(rtes[j], "rtept")
            if (rpts.length >= 2) groups.push({ points: rpts, attrs: gpxLineAttrs(rtes[j], rpts) })
        }
        return groups
    }

    function importAsPoints(layer, content) {
        var pts = parseFilePoints(content)
        if (pts.length === 0) return 0

        var layerCrs = layer.crs
        var wantZ = layerHasZ(layer)
        importFeatureModel.currentLayer = layer
        var count = 0
        for (var i = 0; i < pts.length; i++) {
            try {
                var p = pts[i]
                var lp = gpxPointToLayerCrs(p, layerCrs)
                if (!lp) continue
                var useZ = wantZ && p.ele !== null
                var wkt = useZ
                    ? "POINT Z(" + lp.x + " " + lp.y + " " + lp.z + ")"
                    : "POINT("   + lp.x + " " + lp.y + ")"
                var geom = GeometryUtils.createGeometryFromWkt(wkt)
                if (!geom && useZ) {
                    wkt  = "POINT(" + lp.x + " " + lp.y + ")"
                    geom = GeometryUtils.createGeometryFromWkt(wkt)
                }
                if (!geom) continue
                var feat = FeatureUtils.createBlankFeature(layer.fields, geom)
                stampMappedFields(feat, p, pointMappingModel, pointFieldNames)
                if (_writeImported(layer, feat)) count++
            } catch(e) {
                iface.logMessage("GPX import point error: " + e)
            }
        }
        return count
    }

    function importAsLines(layer, content) {
        var layerCrs = layer.crs
        importFeatureModel.currentLayer = layer
        var count = 0

        var groups = parseFileLines(content)
        for (var g = 0; g < groups.length; g++) {
            var grp = groups[g]
            if (grp.points.length < 2) continue
            var feat = buildLineFeature(layer, grp.points, grp.attrs.name || "", layerCrs)
            if (feat) {
                stampMappedFields(feat, grp.attrs, lineMappingModel, lineFieldNames)
                if (_writeImported(layer, feat)) count++
            }
        }
        return count
    }

    function buildLineFeature(layer, pts, name, layerCrs) {
        var hasZ = layerHasZ(layer) && pts.some(function(p) { return p.ele !== null })
        var coords = pts.map(function(p) {
            var lp = gpxPointToLayerCrs(p, layerCrs)
            return hasZ ? (lp.x + " " + lp.y + " " + (p.ele !== null ? lp.z : 0))
                        : (lp.x + " " + lp.y)
        }).join(", ")
        var wkt = hasZ ? "LINESTRING Z(" + coords + ")" : "LINESTRING(" + coords + ")"
        var geom = GeometryUtils.createGeometryFromWkt(wkt)
        if (!geom) return null
        var feat = FeatureUtils.createBlankFeature(layer.fields, geom)
        if (name) trySetField(feat, layer.fields, ["name"], name)
        return feat
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  SHOW ON MAP — draw the loaded file over the map without importing it
    // ══════════════════════════════════════════════════════════════════════════

    function showOnMap() {
        var content = gpxTextArea.text.trim()
        if (!content) { statusLabel.text = qsTr("Please load or paste file content first."); return }
        var pts = [], lines = []
        try {
            pts   = parseFilePoints(content)
            lines = parseFileLines(content)
        } catch (e) {
            statusLabel.text = qsTr("Could not read the file: ") + e
            return
        }
        var ok = function(q) { return isFinite(q.lon) && isFinite(q.lat) }
        var wgsPts = [], wgsLines = []
        for (var i = 0; i < pts.length; i++)
            if (ok(pts[i])) wgsPts.push({ lon: pts[i].lon, lat: pts[i].lat, name: pts[i].name ? String(pts[i].name) : "" })
        for (var j = 0; j < lines.length; j++) {
            var line = lines[j].points.filter(ok)
            if (line.length >= 2) wgsLines.push(line)
        }
        if (wgsPts.length === 0 && wgsLines.length === 0) {
            statusLabel.text = qsTr("Nothing to show: no points or lines found.")
            return
        }
        _overlayWgsPoints = wgsPts
        _overlayWgsLines  = wgsLines
        _overlayName      = _loadedName || qsTr("Loaded file")
        _overlayHidden    = false
        _overlaySource    = {
            content: gpxTextArea.text, format: _importedFormat, convertedFrom: _convertedFrom,
            fileName: _importedFileName, folderName: _importedFolderName, label: fileLabel.text
        }
        if (!_projectOverlay()) {
            clearOverlay()
            statusLabel.text = qsTr("Could not place the file on the map.")
            return
        }
        gpxDialog.close()
        zoomToOverlay()
        var what = []
        if (wgsLines.length) what.push(qsTr("%1 line(s)").arg(wgsLines.length))
        if (wgsPts.length)   what.push(qsTr("%1 point(s)").arg(wgsPts.length))
        mainWindow.displayToast(qsTr("Showing %1: %2").arg(_overlayName).arg(what.join(", ")))
    }

    function clearOverlay() {
        _overlayName      = ""
        _overlayHidden    = false
        _overlaySource    = null
        _overlayWgsPoints = []
        _overlayWgsLines  = []
        _overlayPoints    = []
        _overlayLines     = []
        _overlayBox       = null
        overlayCanvas.requestPaint()
    }

    // Hide the drawing (keeping the file and the map label) or show it again.
    function toggleOverlay() {
        _overlayHidden = !_overlayHidden
        if (!_overlayHidden) overlayCanvas.requestPaint()
    }

    // Open the dialog with the file that is shown on the map loaded, ready
    // for Import now — from the map label's import button and the toolbar.
    function openOverlayForImport() {
        var src = _overlaySource
        if (!src) return
        _endQuickExport()
        _isExportMode = false
        progressBar.visible = false
        _convertedFrom      = src.convertedFrom
        _importedFileName   = src.fileName
        _importedFolderName = src.folderName
        _loadedName         = _overlayName
        fileLabel.text      = src.label
        _importedFormat     = src.format
        gpxTextArea.text    = src.content
        _importedFormat     = src.format   // the text change re-detects it from content
        Qt.callLater(function() { gpxTextArea.cursorPosition = 0 })
        onFileLoaded(src.content)
        statusLabel.text = qsTr("Shown on the map: %1").arg(_overlayName) + "\n" + statusLabel.text
        importTabBar.currentIndex = 0
        refreshGpxFolder()
        gpxDialog.open()
    }

    // Reproject the overlay to the map CRS: when shown, and when the map CRS
    // changes. Returns false if nothing could be placed.
    function _projectOverlay() {
        if (!_mapCanvas || _overlayName === "") return false
        var dst   = _mapCanvas.mapSettings.destinationCrs
        var wgs84 = CoordinateReferenceSystemUtils.wgs84Crs()
        var box   = { minX: Infinity, minY: Infinity, maxX: -Infinity, maxY: -Infinity }
        var toMap = function(lon, lat) {
            var q = GeometryUtils.reprojectPoint(GeometryUtils.point(lon, lat), wgs84, dst)
            if (!q || !isFinite(q.x) || !isFinite(q.y)) return null
            if (q.x < box.minX) box.minX = q.x
            if (q.x > box.maxX) box.maxX = q.x
            if (q.y < box.minY) box.minY = q.y
            if (q.y > box.maxY) box.maxY = q.y
            return q
        }
        var mapPts = []
        for (var i = 0; i < _overlayWgsPoints.length; i++) {
            var p = _overlayWgsPoints[i]
            var q = toMap(p.lon, p.lat)
            if (q) mapPts.push({ x: q.x, y: q.y, name: p.name })
        }
        var mapLines = []
        for (var j = 0; j < _overlayWgsLines.length; j++) {
            var src = _overlayWgsLines[j], xy = []
            for (var k = 0; k < src.length; k++) {
                var r = toMap(src[k].lon, src[k].lat)
                if (r) xy.push(r.x, r.y)
            }
            if (xy.length >= 4) mapLines.push(xy)
        }
        _overlayPoints = mapPts
        _overlayLines  = mapLines
        _overlayBox    = isFinite(box.minX) ? box : null
        overlayCanvas.requestPaint()
        return _overlayBox !== null
    }

    // Fit the map to what is shown (a lone point is only centred on).
    function zoomToOverlay() {
        var b = _overlayBox
        if (!b || !_mapCanvas) return
        var ms  = _mapCanvas.mapSettings
        var one = (b.minX === b.maxX && b.minY === b.maxY)
        var pts = one ? [GeometryUtils.point(b.minX, b.minY)]
                      : [GeometryUtils.point(b.minX, b.minY), GeometryUtils.point(b.maxX, b.maxY)]
        try {
            ms.setExtentFromPoints(pts, 2000, true)   // never closer than 1:2000
        } catch (e) {
            if (one) ms.setCenter(pts[0])
            else     ms.setExtent(GeometryUtils.createRectangleFromPoints(pts[0], pts[1]))
        }
    }

    // Map → screen is an affine transform (pan, zoom, rotation), so it is
    // measured once per repaint from three points instead of calling
    // coordinateToScreen() for every vertex.
    function _paintOverlay(ctx, w, h) {
        ctx.reset()
        if (_overlayName === "" || !_mapCanvas) return
        var ms = _mapCanvas.mapSettings
        var c  = ms.center
        var d  = ms.mapUnitsPerPoint * 100
        if (!c || !(d > 0)) return
        var s0 = ms.coordinateToScreen(GeometryUtils.point(c.x, c.y))
        var sx = ms.coordinateToScreen(GeometryUtils.point(c.x + d, c.y))
        var sy = ms.coordinateToScreen(GeometryUtils.point(c.x, c.y + d))
        var ax = (sx.x - s0.x) / d, ay = (sx.y - s0.y) / d   // screen change per map x unit
        var bx = (sy.x - s0.x) / d, by = (sy.y - s0.y) / d   // screen change per map y unit
        var ox = s0.x - c.x * ax - c.y * bx
        var oy = s0.y - c.x * ay - c.y * by

        // Lines: segments wholly off one side of the screen are skipped, and
        // vertices closer than 1.5 px to the last drawn one are dropped.
        var M = 50
        var side = function(x, y) {
            return (x < -M ? 1 : x > w + M ? 2 : 0) | (y < -M ? 4 : y > h + M ? 8 : 0)
        }
        ctx.beginPath()
        for (var i = 0; i < _overlayLines.length; i++) {
            var xy = _overlayLines[i], last = xy.length - 2
            var px = 0, py = 0, pc = 0
            for (var k = 0; k <= last; k += 2) {
                var x = ox + xy[k] * ax + xy[k + 1] * bx
                var y = oy + xy[k] * ay + xy[k + 1] * by
                var sc = side(x, y)
                if (k === 0 || (pc & sc) !== 0) {
                    ctx.moveTo(x, y)
                } else {
                    var dx = x - px, dy = y - py
                    if (dx * dx + dy * dy < 2.25 && k !== last) continue
                    ctx.lineTo(x, y)
                }
                px = x; py = y; pc = sc
            }
        }
        ctx.lineCap  = "round"
        ctx.lineJoin = "round"
        ctx.lineWidth   = 6                    // white casing + coloured line
        ctx.strokeStyle = "#e6ffffff"
        ctx.stroke()
        ctx.lineWidth   = 3
        ctx.strokeStyle = _overlayColour
        ctx.stroke()

        // Points, labelled with their names unless there are very many.
        var labels = _overlayPoints.length <= 200
        ctx.font = "bold 12px sans-serif"
        for (var j = 0; j < _overlayPoints.length; j++) {
            var p  = _overlayPoints[j]
            var px2 = ox + p.x * ax + p.y * bx
            var py2 = oy + p.x * ay + p.y * by
            if (px2 < -20 || py2 < -20 || px2 > w + 20 || py2 > h + 20) continue
            ctx.beginPath()
            ctx.arc(px2, py2, 6, 0, 2 * Math.PI)
            ctx.fillStyle = _overlayColour
            ctx.fill()
            ctx.lineWidth   = 2
            ctx.strokeStyle = "#ffffff"
            ctx.stroke()
            if (labels && p.name) {
                // to the right of the point, or the left if it would run off screen
                var tw = ctx.measureText(p.name).width
                var lx = (px2 + 10 + tw > w - 4 && px2 - 10 - tw >= 4) ? px2 - 10 - tw : px2 + 10
                ctx.lineWidth   = 3
                ctx.strokeStyle = "#e6ffffff"
                ctx.strokeText(p.name, lx, py2 + 4)
                ctx.fillStyle = "#212121"
                ctx.fillText(p.name, lx, py2 + 4)
            }
        }
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  EXPORT logic
    // ══════════════════════════════════════════════════════════════════════════

    function refreshLayersForExport() {
        var layers = ProjectUtils.mapLayers(qgisProject)
        var names = []
        for (var id in layers) {
            var layer = layers[id]
            if (!layer) continue
            var gt = layer.geometryType ? layer.geometryType() : -1
            if (gt === Qgis.GeometryType.Point || gt === Qgis.GeometryType.Line
                    || (gt === Qgis.GeometryType.Polygon && _hasQgisWriter))
                names.push(layer.name)
        }
        names.sort()
        exportLayerSelector.model = names
        exportLayerSelector.currentIndex = names.length > 0 ? 0 : -1
        updateExportLabelSelector()
        loadExportFeatures()
    }

    // File types offered for the export layer: the plugin's own writers
    // (WGS 84; points and lines) plus, on QField 4.2+, formats written by
    // QGIS, which keep the layer's CRS and also take polygons.
    function updateExportFormats() {
        var layer = _exportLayer()
        var gt = (layer && layer.geometryType) ? layer.geometryType() : -1
        var pointOrLine = gt === Qgis.GeometryType.Point || gt === Qgis.GeometryType.Line
        var list = []
        if (pointOrLine) list.push("GPX", "KML")
        if (_hasQgisWriter) list.push("KMZ")
        if (pointOrLine) list.push("GeoJSON", "CSV")
        if (_hasQgisWriter) list.push("GeoPackage", "Shapefile", "MapInfo")
        var previous = exportFormatSelector.currentText
        exportFormatSelector.model = list
        var idx = list.indexOf(previous)
        exportFormatSelector.currentIndex = idx >= 0 ? idx : (list.length > 0 ? 0 : -1)
    }

    function exportFormatHint(fmt) {
        if (fmt === "CSV")
            return qsTr("Every attribute plus WGS 84 coordinates: latitude/longitude for points, WKT for lines. Opens in Excel, Google Sheets and QGIS.")
        if (fmt === "KMZ")
            return qsTr("Zipped KML (Google Earth) with every attribute.")
        if (fmt === "GeoPackage")
            return qsTr("Keeps the layer's coordinate system and every attribute.")
        if (fmt === "Shapefile" || fmt === "MapInfo")
            return qsTr("Keeps the layer's coordinate system. Saved as several files")
                   + (_isMobile && _canSendFile ? qsTr("; Share… sends them together as one .zip.") : ".")
        return ""
    }

    // Populate the label-field selector for the current export layer
    function updateExportLabelSelector() {
        var layerName = exportLayerSelector.currentText
        var layer = layerName ? qgisProject.mapLayersByName(layerName)[0] : null
        _exportLabelUpdating = true
        if (!layer || !layer.fields) {
            exportLabelSelector.model = ["(auto)"]
            exportLabelSelector.currentIndex = 0
        } else {
            var names = []
            try { names = layer.fields.names ? layer.fields.names.slice() : [] } catch(e) {}
            names.sort()
            exportLabelSelector.model = ["(auto)"].concat(names)
            exportLabelSelector.currentIndex = 0
        }
        _exportLabelUpdating = false
    }

    // Load all layer features into the checklist model (called on layer/label-field change)
    function loadExportFeatures() {
        exportFeaturesModel.clear()
        if (_quickExport) return          // the features come from QField's selection
        var layerName = exportLayerSelector.currentText
        if (!layerName) return
        var layer = qgisProject.mapLayersByName(layerName)[0]
        if (!layer) return

        layer.selectAll()
        var features = null
        try { features = layer.selectedFeatures ? layer.selectedFeatures() : null } catch(e) {}
        layer.removeSelection()
        if (!features || features.length === 0) return

        var chosenField = exportLabelSelector.currentText
        var useAuto = (!chosenField || chosenField === "(auto)")

        for (var i = 0; i < features.length; i++) {
            var f   = features[i]
            var label = qsTr("Feature %1").arg(f.id)

            if (useAuto) {
                // The name QField shows for the feature (see featureDisplayName)
                var dn = featureDisplayName(layer, f)
                if (dn !== "") label = dn
            } else {
                try {
                    var cv = f.attribute(chosenField)
                    if (cv !== null && cv !== undefined && String(cv).trim() !== "")
                        label = String(cv).trim()
                } catch(e) {}
            }

            exportFeaturesModel.append({ fid: Number(f.id), label: label, checked: true })
        }
    }

    // Map an export format name to its file extension.
    function extForFormat(fmt) {
        var exts = { "KML": ".kml", "KMZ": ".kmz", "GeoJSON": ".geojson", "CSV": ".csv",
                     "GeoPackage": ".gpkg", "Shapefile": ".shp", "MapInfo": ".tab" }
        return exts[fmt] || ".gpx"
    }

    // action: "save" (project folder only), "send" (then the share sheet) or
    // "folder" (then Android's folder picker) — see _handOffExport().
    function startExport(action) {
        _exportAction = action || "save"
        if (!_quickExport && !exportLayerSelector.currentText) {
            exportStatusLabel.text = qsTr("Please select a layer.")
            return
        }
        var layer = _exportLayer()
        if (!layer) { exportStatusLabel.text = qsTr("Layer not found."); return }

        var fmt = exportFormatSelector.currentText   // see updateExportFormats()
        if (!fmt) { exportStatusLabel.text = qsTr("Choose a file type."); return }
        var ext = extForFormat(fmt)
        var rawName = exportFilenameField.text.trim()
        if (!rawName) { exportStatusLabel.text = qsTr("Enter a file name."); return }

        // Save to <project>/GPX/ (GPX), <project>/KML/ (KML, KMZ) or
        // <project>/Exports/ (CSV, GeoPackage, Shapefile, MapInfo); GeoJSON
        // goes to the project root, which is also the fallback.
        var projDir      = qgisProject.homePath
        var safeName     = rawName.replace(/[\\/:*?"<>|]/g, "_")
                                  .replace(/\.(gpx|kml|kmz|geojson|json|csv|gpkg|shp|tab)$/i, "") + ext
        var subDir       = (fmt === "GPX") ? "GPX"
                         : (fmt === "KML" || fmt === "KMZ") ? "KML"
                         : (fmt === "GeoJSON") ? "" : "Exports"
        var destPath     = subDir !== "" ? (projDir + "/" + subDir + "/" + safeName) : (projDir + "/" + safeName)
        var fallbackPath = projDir + "/" + safeName

        exportProgressBar.indeterminate = true
        exportProgressBar.visible = true
        exportStatusLabel.text = qsTr("Exporting…")
        _lastExportedPath = ""

        var gt    = layer.geometryType ? layer.geometryType() : -1
        var wgs84 = CoordinateReferenceSystemUtils.wgs84Crs()
        var lCrs  = layer.crs

        doExport(layer, gt, lCrs, wgs84, destPath, fallbackPath, fmt)
    }
    function doExport(layer, gt, lCrs, wgs84, destPath, fallbackPath, fmt) {
        // ── Build the filter from the checklist ───────────────────────────────
        // exportFeaturesModel contains { fid, label, checked } for every
        // feature. If everything is checked (or model is empty) → export all;
        // otherwise only the checked feature ids. A quick export takes just
        // the feature(s) picked in QField.
        var checkedFids = {}
        var anyUnchecked = false
        if (_quickAll) {
            // Export Layer…: every feature, no filter
        } else if (_quickExport) {
            for (var qi = 0; qi < _quickFids.length; qi++) checkedFids[_quickFids[qi]] = true
            anyUnchecked = true
        } else {
            for (var mi = 0; mi < exportFeaturesModel.count; mi++) {
                var item = exportFeaturesModel.get(mi)
                if (item.checked) checkedFids[item.fid] = true
                else              anyUnchecked = true
            }
        }
        var useFilter = anyUnchecked && Object.keys(checkedFids).length > 0

        if (anyUnchecked && Object.keys(checkedFids).length === 0) {
            exportStatusLabel.text = qsTr("No features ticked — tick at least one to export.")
            exportProgressBar.visible = false
            return
        }

        // ── Formats written by QGIS (GDAL) ────────────────────────────────────
        if (_qgisWriterDrivers[fmt] !== undefined) {
            if (!_quickExport && exportFeaturesModel.count === 0) {
                exportStatusLabel.text = qsTr("No features found in layer.")
                exportProgressBar.visible = false
                return
            }
            var ids = useFilter ? Object.keys(checkedFids) : null
            var written = ""
            try {
                written = LayerUtils.saveVectorLayerAs(layer, destPath, _qgisWriterDrivers[fmt],
                                                       ids ? "$id IN (" + ids.join(",") + ")" : "") || ""
            } catch (we) {
                iface.logMessage("GPX Appender: " + fmt + " export failed: " + we)
            }
            exportProgressBar.indeterminate = false
            exportProgressBar.value = 1
            if (!written) {
                exportProgressBar.visible = false
                exportStatusLabel.text = qsTr("Could not write the %1 file.").arg(fmt)
                return
            }
            var n = ids ? ids.length : (_quickAll ? _quickCount : exportFeaturesModel.count)
            _lastExportedPath = written
            exportStatusLabel.text = n >= 0 ? qsTr("Exported %1 feature(s) to:\n%2").arg(n).arg(written)
                                            : qsTr("Exported to:\n%1").arg(written)
            _handOffExport(written, fmt, n)
            return
        }

        // ── Get the features ──────────────────────────────────────────────────
        // Just the chosen ones when there is a filter; otherwise every
        // feature, via a select-all (the only reliable path in older QField).
        var allFeatures = null
        if (useFilter && typeof LayerUtils.createFeatureIteratorFromExpression === "function") {
            try {
                var fit = LayerUtils.createFeatureIteratorFromExpression(
                              layer, "$id IN (" + Object.keys(checkedFids).join(",") + ")")
                var picked = []
                while (fit.hasNext()) picked.push(fit.next())
                fit.close()
                allFeatures = picked
            } catch (ie) {
                iface.logMessage("GPX Appender: feature iterator failed: " + ie)
                allFeatures = null
            }
        }
        if (allFeatures === null) {
            layer.selectAll()
            try { allFeatures = layer.selectedFeatures ? layer.selectedFeatures() : null } catch(e) {}
            layer.removeSelection()
        }

        if (!allFeatures || allFeatures.length === 0) {
            exportStatusLabel.text = qsTr("No features found in layer.")
            exportProgressBar.visible = false
            return
        }

        // ── Filter to ticked features ─────────────────────────────────────────
        var featureList = []
        if (useFilter) {
            for (var fi = 0; fi < allFeatures.length; fi++) {
                if (checkedFids[Number(allFeatures[fi].id)]) featureList.push(allFeatures[fi])
            }
        } else {
            featureList = allFeatures
        }

        // ── Build the output document for the chosen format ───────────────────
        var result
        if (fmt === "KML")          result = buildKmlDocument(layer, gt, featureList, lCrs, wgs84)
        else if (fmt === "GeoJSON") result = buildGeoJsonDocument(layer, gt, featureList, lCrs, wgs84)
        else if (fmt === "CSV")     result = buildCsvDocument(layer, gt, featureList, lCrs, wgs84)
        else                        result = buildGpxDocument(layer, gt, featureList, lCrs, wgs84)

        var exported = result.exported
        var skipped  = result.skipped
        var content  = result.content

        if (exported === 0) {
            exportStatusLabel.text = qsTr("No features exported (skipped %1).").arg(skipped)
            exportProgressBar.visible = false
            return
        }

        // ── Write the file ────────────────────────────────────────────────────
        // Plugins may only write inside the project folder: try
        // <project>/<Format>/<name>.<ext> first, then the project root.
        var savedPath = ""
        try { if (FileUtils.writeFileContent(destPath, content)) savedPath = destPath } catch(e) {}
        if (!savedPath && fallbackPath && fallbackPath !== destPath) {
            try { if (FileUtils.writeFileContent(fallbackPath, content)) savedPath = fallbackPath } catch(e) {}
        }

        exportProgressBar.indeterminate = false
        exportProgressBar.value = 1
        if (!savedPath) {
            exportProgressBar.visible = false
            exportStatusLabel.text = qsTr("Could not write file.\nCheck the folder exists and is writable.")
            return
        }
        _lastExportedPath = savedPath
        exportStatusLabel.text = qsTr("Exported %1 feature(s) to:\n%2").arg(exported).arg(savedPath)
        _handOffExport(savedPath, fmt, exported)
    }

    // After saving, pass the file to the OS for the chosen action:
    //   "send"   → Android share sheet (WhatsApp, email, Drive, Bluetooth…);
    //              on desktop QField asks for a folder and copies it there
    //   "folder" → Android's folder picker; the file is copied into the folder
    // QField reports nothing back from either, so the status only says what
    // was opened (cancelling simply leaves the copy in the project folder).
    function _handOffExport(path, fmt, exported) {
        try {
            if (_exportAction === "send") {
                platformUtilities.sendDatasetTo(path)
                exportStatusLabel.text += "\n" + (_isMobile ? qsTr("Choose an app to share it with.")
                                                            : qsTr("Choose a folder to copy it to."))
                return
            }
            if (_exportAction === "folder") {
                platformUtilities.exportDatasetTo(path)
                exportStatusLabel.text += "\n" + qsTr("Choose a folder to save a copy in.")
                return
            }
            if (_exportAction === "quickshare") {
                platformUtilities.sendDatasetTo(path)
                exportStatusLabel.text += "\n" + qsTr("In the share sheet, choose Quick Share — it works without signal. On the other phone, accept the file (it goes to Download › Quick Share), then in GPX Appender: Browse… → Received via Quick Share….")
                return
            }
        } catch (e) {
            exportStatusLabel.text += "\n" + qsTr("Could not open the system dialog: ") + e
            return
        }
        mainWindow.displayToast(qsTr("%1 exported: %2 feature(s)").arg(fmt).arg(exported))
    }

    // ── QR codes: a few features to another phone, with no network ──────────
    // The features become a compact text — coordinates packed with the
    // "encoded polyline" scheme (~0.1 m for points, ~1 m for lines; no
    // elevation), the non-empty fields as JSON — split over up to _qrMaxParts
    // codes of _qrPartChars characters: "GPXA1:<transfer id>:<n>/<parts>:<text>".
    // QField draws the codes (image://barcode — high error correction with its
    // logo in the middle, so each code holds a few hundred characters) and
    // its code reader scans them: Browse… → Scan QR code… (see scanQrCodes()).
    readonly property int _qrPartChars: 480   // characters per code: dense enough, still easy to scan from a screen
    readonly property int _qrMaxParts:  10    // codes per transfer
    readonly property int _qrMaxFetch:  300   // features read when working out what fits

    function _polyValue(v) {
        v = v < 0 ? ~(v << 1) : (v << 1)
        var s = ""
        while (v >= 0x20) { s += String.fromCharCode((0x20 | (v & 0x1f)) + 63); v >>>= 5 }
        return s + String.fromCharCode(v + 63)
    }
    // [[lat, lon], …] → text; factor 1e6 (points) or 1e5 (lines)
    function _polyEncode(coords, factor) {
        var out = "", pLat = 0, pLon = 0
        for (var i = 0; i < coords.length; i++) {
            var lat = Math.round(coords[i][0] * factor), lon = Math.round(coords[i][1] * factor)
            out += _polyValue(lat - pLat) + _polyValue(lon - pLon)
            pLat = lat; pLon = lon
        }
        return out
    }
    // text → [[lon, lat], …] (GeoJSON order)
    function _polyDecode(str, factor) {
        var coords = [], i = 0, lat = 0, lon = 0
        var next = function() {
            var result = 0, shift = 0, b
            do {
                if (i >= str.length) return null
                b = str.charCodeAt(i++) - 63
                result |= (b & 0x1f) << shift
                shift += 5
            } while (b >= 0x20)
            return (result & 1) ? ~(result >> 1) : (result >> 1)
        }
        while (i < str.length) {
            var dLat = next(), dLon = next()
            if (dLat === null || dLon === null) break
            lat += dLat; lon += dLon
            coords.push([lon / factor, lat / factor])
        }
        return coords
    }
    // Non-ASCII as \uXXXX, so every scanner reads the text the same way.
    function _qrAscii(s) {
        return s.replace(/[\u007f-\uffff]/g, function(c) { return "\\u" + ("0000" + c.charCodeAt(0).toString(16)).slice(-4) })
    }
    function _qrValue(v) {
        if (v === null || v === undefined) return null
        if (v instanceof Date) {
            if (isNaN(v.getTime())) return null
            return Qt.formatDateTime(v, "HH:mm:ss") === "00:00:00" ? Qt.formatDateTime(v, "yyyy-MM-dd")   // a date
                                                                   : Qt.formatDateTime(v, "yyyy-MM-ddTHH:mm:ss")
        }
        if (typeof v === "number" || typeof v === "boolean") return v
        var s = String(v)
        return s === "" ? null : s
    }

    // The features the export options are for (as doExport() picks them).
    function _selectedExportFids() {
        if (_quickAll)    return { all: true,  fids: [], total: _quickCount }
        if (_quickExport) return { all: false, fids: _quickFids.slice(), total: _quickFids.length }
        var fids = [], unticked = false
        for (var i = 0; i < exportFeaturesModel.count; i++) {
            var it = exportFeaturesModel.get(i)
            if (it.checked) fids.push(it.fid)
            else unticked = true
        }
        return unticked ? { all: false, fids: fids, total: fids.length }
                        : { all: true,  fids: [],   total: exportFeaturesModel.count }
    }
    function _qrFeatures(layer) {
        var sel = _selectedExportFids()
        var want = null
        if (!sel.all) { want = {}; for (var i = 0; i < sel.fids.length; i++) want[Number(sel.fids[i])] = true }
        var it = (sel.all || typeof LayerUtils.createFeatureIteratorFromExpression !== "function")
                 ? LayerUtils.createFeatureIterator(layer)
                 : LayerUtils.createFeatureIteratorFromExpression(layer, "$id IN (" + sel.fids.slice(0, _qrMaxFetch).join(",") + ")")
        var feats = []
        while (it.hasNext() && feats.length < _qrMaxFetch) {
            var f = it.next()
            if (!want || want[Number(f.id)]) feats.push(f)
        }
        it.close()
        return { features: feats, total: sel.total >= 0 ? sel.total : feats.length }
    }
    // { keys: [field names], entries: [["P"|"L", geometry text, [values]]] };
    // fields empty in every feature are left out.
    function _qrEntries(layer, feats) {
        var isPoint = layer.geometryType() === Qgis.GeometryType.Point
        var lCrs = layer.crs, wgs84 = CoordinateReferenceSystemUtils.wgs84Crs()
        var names = (layer.fields.names || []).filter(function(n) {
            var l = String(n).toLowerCase(); return l !== "fid" && l !== "ogc_fid"
        })
        var rows = []
        for (var i = 0; i < feats.length; i++) {
            var f = feats[i]
            var g = null
            try { g = parseWktGeometry(f.geometry.asWkt()) } catch (e) {}
            if (!g || g.kind !== (isPoint ? "point" : "line")) continue
            var pts = [], lines = []
            for (var p = 0; p < g.parts.length; p++) {
                var part = g.parts[p].map(function(v) {
                    var w = GeometryUtils.reprojectPoint(GeometryUtils.point(v.x, v.y), lCrs, wgs84)
                    return [w.y, w.x]
                })
                if (isPoint) pts = pts.concat(part)
                else if (part.length >= 2) lines.push(_polyEncode(part, 1e5))
            }
            var geom = isPoint ? _polyEncode(pts, 1e6) : lines.join(" ")
            if (!geom) continue
            var vals = names.map(function(n) {
                var v = null
                try { v = f.attribute(n) } catch (e2) {}
                return _qrValue(v)
            })
            rows.push({ type: isPoint ? "P" : "L", geom: geom, vals: vals })
        }
        var keep = []
        for (var k = 0; k < names.length; k++) {
            if (rows.some(function(r) { return r.vals[k] !== null })) keep.push(k)
        }
        return { keys: keep.map(function(k) { return names[k] }),
                 entries: rows.map(function(r) { return [r.type, r.geom, keep.map(function(k) { return r.vals[k] })] }) }
    }
    function _qrPayload(layerName, keys, entries) {
        return _qrAscii(JSON.stringify({ t: "GPXA", v: 1, n: layerName, k: keys, f: entries }))
    }
    function _qrSplit(text) {
        var id = ("0000" + Math.floor(Math.random() * 1679616).toString(36)).slice(-4)
        var size = _qrPartChars - 20
        var n = Math.max(1, Math.ceil(text.length / size))
        var parts = []
        for (var i = 0; i < n; i++)
            parts.push("GPXA1:" + id + ":" + (i + 1) + "/" + n + ":" + text.substr(i * size, size))
        return parts
    }

    // Export options → QR code…: show the features as QR codes, or say how
    // many would fit when there are too many.
    function showQrCodes() {
        var layer = _exportLayer()
        if (!layer) { exportStatusLabel.text = qsTr("Choose a layer to export."); return }
        var gt = layer.geometryType ? layer.geometryType() : -1
        if (gt !== Qgis.GeometryType.Point && gt !== Qgis.GeometryType.Line) {
            exportStatusLabel.text = qsTr("QR codes can carry point and line features only.")
            return
        }
        var sel = _selectedExportFids()
        if (!sel.all && sel.fids.length === 0) { exportStatusLabel.text = qsTr("Tick the features to send."); return }
        var got = _qrFeatures(layer)
        var built = _qrEntries(layer, got.features)
        if (built.entries.length === 0) { exportStatusLabel.text = qsTr("No features to put in QR codes."); return }
        var size = _qrPartChars - 20
        var capacity = _qrMaxParts * size
        var text = _qrPayload(layer.name, built.keys, built.entries)
        var needed = Math.ceil(text.length / size)
        if (needed > _qrMaxParts || got.total > got.features.length) {
            // How many of them fit, in order
            var used = _qrPayload(layer.name, built.keys, []).length, fits = 0
            for (var i = 0; i < built.entries.length; i++) {
                used += _qrAscii(JSON.stringify(built.entries[i])).length + 1
                if (used > capacity) break
                fits++
            }
            if (got.total > got.features.length) needed = Math.max(needed, Math.ceil(needed * got.total / got.features.length))
            exportStatusLabel.text = fits === 0
                ? qsTr("Too much for QR codes: even one of these features needs more than %1 codes (a long track?). Send the file with Quick Share… or Share… instead.").arg(_qrMaxParts)
                : qsTr("Too many for QR codes: these %1 features would need about %2 codes, and up to %3 can be shown. About %4 of them fit — select %4 or fewer, or send the file with Quick Share… or Share….")
                      .arg(got.total).arg(needed).arg(_qrMaxParts).arg(fits)
            return
        }
        exportStatusLabel.text = ""
        qrDialog.parts = _qrSplit(text)
        qrDialog.summary = qsTr("%1 feature(s) from '%2' in %3 QR code(s).").arg(built.entries.length).arg(layer.name).arg(qrDialog.parts.length)
        qrDialog.open()
    }

    // ── Scanning QR codes: Browse… → Scan QR code… ───────────────────────────
    // Uses QField's own code reader (objectName "codeReader"). The parts of
    // a transfer can be read in any order; the reader's text line shows how
    // many have been read. Plain GPX/KML/GeoJSON/CSV text or a geo: location
    // in a single code is loaded too.
    property var    _codeReader: null
    property bool   _qrScanning: false
    property bool   _qrDone:     false
    property string _qrId:       ""
    property int    _qrTotal:    0
    property var    _qrParts:    ({})
    readonly property bool _canScanQr: !!iface.findItemByObjectName("codeReader")

    Connections {
        target: plugin._qrScanning ? plugin._codeReader : null
        ignoreUnknownSignals: true
        function onDecoded(string) { plugin._onQrDecoded(String(string)) }
        function onAccepted(string) { plugin._onQrDecoded(String(string)) }
        function onClosed() { plugin._qrReaderClosed() }
    }

    function scanQrCodes() {
        var reader = iface.findItemByObjectName("codeReader")
        if (!reader) { mainWindow.displayToast(qsTr("This QField version has no code reader")); return }
        _codeReader = reader
        _qrId = ""; _qrTotal = 0; _qrParts = {}; _qrDone = false
        _qrScanning = true
        reader.open()
    }

    function _qrSay(text) {
        try { _codeReader.decodedString = qsTr("GPX Appender: ") + text } catch (e) {}
    }

    function _onQrDecoded(s) {
        if (_qrDone || s.indexOf(qsTr("GPX Appender: ")) === 0) return   // done, or our own message (Accept)
        var m = s.match(/^GPXA1:([0-9a-z]+):(\d+)\/(\d+):([\s\S]*)$/)
        if (!m) {
            var plain = _qrPlainData(s)
            if (plain) _qrFinish(plain)
            else _qrSay(qsTr("not a code it can load"))
            return
        }
        var part = Number(m[2]), n = Number(m[3])
        if (m[1] !== _qrId || n !== _qrTotal) { _qrId = m[1]; _qrTotal = n; _qrParts = {} }
        _qrParts[part] = m[4]
        var have = Object.keys(_qrParts).length
        if (have < n) {
            _qrSay(qsTr("%1 of %2 codes read").arg(have).arg(n))   // QField's reader shows one short line
            return
        }
        var text = ""
        for (var k = 1; k <= n; k++) text += _qrParts[k] || ""
        var res = _qrToGeoJson(text)
        if (!res) {
            _qrSay(qsTr("unreadable — scan again"))
            _qrId = ""; _qrTotal = 0; _qrParts = {}
            return
        }
        _qrFinish(res)
    }

    // The scanned transfer → GeoJSON text for the Content tab.
    function _qrToGeoJson(text) {
        var o = null
        try { o = JSON.parse(text) } catch (e) { return null }
        if (!o || o.t !== "GPXA" || !Array.isArray(o.f)) return null
        var keys = Array.isArray(o.k) ? o.k : []
        var feats = []
        for (var i = 0; i < o.f.length; i++) {
            var e = o.f[i] || []
            var geom = null
            if (e[0] === "P") {
                var pts = _polyDecode(String(e[1] || ""), 1e6)
                if (pts.length === 1)     geom = { type: "Point", coordinates: pts[0] }
                else if (pts.length > 1)  geom = { type: "MultiPoint", coordinates: pts }
            } else if (e[0] === "L") {
                var lines = String(e[1] || "").split(" ")
                                .map(function(s) { return _polyDecode(s, 1e5) })
                                .filter(function(l) { return l.length >= 2 })
                if (lines.length === 1)     geom = { type: "LineString", coordinates: lines[0] }
                else if (lines.length > 1)  geom = { type: "MultiLineString", coordinates: lines }
            }
            if (!geom) continue
            var vals = Array.isArray(e[2]) ? e[2] : []
            var props = {}
            for (var k = 0; k < keys.length; k++) {
                if (vals[k] !== null && vals[k] !== undefined) props[keys[k]] = vals[k]
            }
            feats.push({ type: "Feature", geometry: geom, properties: props })
        }
        if (feats.length === 0) return null
        var name = String(o.n || "")
        // One feature per line keeps the Content tab quick to lay out.
        return { text: '{"type":"FeatureCollection","features":[\n'
                       + feats.map(function(f) { return JSON.stringify(f) }).join(",\n") + '\n]}\n',
                 label: qsTr("QR code: %1 feature(s) from %2").arg(feats.length).arg(name || "?"),
                 name: name }
    }

    // A single code with plain data: GPX/KML/GeoJSON/CSV text, or a geo: location.
    function _qrPlainData(s) {
        var t = String(s).trim()
        var g = t.match(/^geo:(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)/i)
        if (g) {
            var lat = Number(g[1]), lon = Number(g[2])
            var q = t.match(/[?&]q=(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)(?:\(([^)]*)\))?/i)
            if (q && lat === 0 && lon === 0) { lat = Number(q[1]); lon = Number(q[2]) }
            var label = qsTr("QR location")
            if (q && q[3]) { try { label = decodeURIComponent(q[3].replace(/\+/g, " ")) } catch (e) { label = q[3] } }
            var fc = { type: "FeatureCollection", features: [{ type: "Feature",
                       geometry: { type: "Point", coordinates: [lon, lat] }, properties: { name: label } }] }
            return { text: JSON.stringify(fc), label: qsTr("QR code: %1").arg(label), name: "" }
        }
        var c = t.charAt(0)
        if (c === "<" || c === "{" || c === "[" || looksLikeCsv(t))
            return { text: t, label: qsTr("QR code: text"), name: "" }
        return null
    }

    function _qrFinish(res) {
        _qrDone = true
        _qrScanning = false
        try { _codeReader.close() } catch (e) {}
        gpxTextArea.text = res.text
        _importedFileName   = res.name || ""
        _importedFolderName = ""
        _loadPastedText(res.label, qsTr("QR code"))
        _keepClipboardText(gpxTextArea.text, res.label)
    }

    function _qrReaderClosed() {
        if (!_qrScanning) return
        _qrScanning = false
        if (_qrTotal > 0 && !_qrDone)
            mainWindow.displayToast(qsTr("QR scan stopped: %1 of %2 codes read").arg(Object.keys(_qrParts).length).arg(_qrTotal))
    }
    // Escape characters that are illegal inside XML text content.
    // Prevents malformed GPX when feature attributes contain < > & " '
    function escapeXml(str) {
        if (str === null || str === undefined) return ""
        return String(str)
            .replace(/&/g, "&amp;")
            .replace(/</g, "&lt;")
            .replace(/>/g, "&gt;")
            .replace(/"/g, "&quot;")
    }

    // Build GPX child tags for well-known attribute fields (in GPX 1.1 order).
    // fallbackName (the feature's display name) is used when no name field.
    function buildAttributeTags(feature, fields, indent, fallbackName) {
        var tagMap = [
            { fields: ["name","label"],                          tag: "name"  },
            { fields: ["cmt","comment","comments"],              tag: "cmt"   },
            { fields: ["desc","description","notes"],            tag: "desc"  },
            { fields: ["sym","symbol"],                          tag: "sym"   },
            { fields: ["type","feature_type"],                   tag: "type"  },
        ]
        var out = ""
        for (var i = 0; i < tagMap.length; i++) {
            var val = findFieldValue(feature, fields, tagMap[i].fields)
            if ((val === null || val === "") && tagMap[i].tag === "name") val = fallbackName || null
            if (val !== null && val !== "") out += indent + "<" + tagMap[i].tag + ">" + escapeXml(val) + "</" + tagMap[i].tag + ">\n"
        }
        return out
    }

    // The feature's name as QField shows it (the layer's display expression),
    // or "" — used to name GPX/KML features of layers without a name field,
    // and for the export lists. A display expression that gives a UUID-style
    // id (e.g. "{d89d4955-…}") says nothing to the user, so then a name-like
    // field is used instead.
    function featureDisplayName(layer, feature) {
        var isId = function(s) {
            return /^\{?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\}?$/i.test(s)
        }
        var n = ""
        try { n = FeatureUtils.displayName(layer, feature) } catch (e) {}
        n = String(n === null || n === undefined ? "" : n).trim()
        if (n !== "" && !isId(n)) return n
        var candidates = ["name", "label", "title", "desc", "description"]
        for (var i = 0; i < candidates.length; i++) {
            var v = null
            try { v = feature.attribute(candidates[i]) } catch (e2) {}
            var s = String(v === null || v === undefined ? "" : v).trim()
            if (s !== "" && !isId(s)) return s
        }
        return ""
    }

    function findFieldValue(feature, fields, candidates) {
        for (var i = 0; i < candidates.length; i++) {
            var idx = fields.indexOf(candidates[i])
            if (idx !== -1) {
                var val = feature.attribute(candidates[i])
                if (val !== null && val !== undefined && val !== "") return String(val)
            }
        }
        return null
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  EXPORT FORMAT BUILDERS
    // ══════════════════════════════════════════════════════════════════════════

    // Reproject a point feature's centroid to WGS84 and detect whether its Z
    // (elevation) is meaningful — distinguishes Z from M and handles Z=0
    // (sea level), same logic as the GPX point export used previously.
    function exportPointWgs84(feature, lCrs, wgs84) {
        var ptWkt = ""
        try { ptWkt = feature.geometry.asWkt ? feature.geometry.asWkt() : "" } catch(e) {}
        var ptType = ptWkt.replace(/\s*\([\s\S]*$/, "").trim().toUpperCase()
        var hasZ = ptType.indexOf("Z") !== -1   // Z or ZM → elevation exists
        var pt  = GeometryUtils.centroid(feature.geometry)
        var wPt = GeometryUtils.reprojectPoint(pt, lCrs, wgs84)
        var ele = (hasZ && !isNaN(wPt.z) && isFinite(wPt.z)) ? wPt.z : null
        return { lon: wPt.x, lat: wPt.y, ele: ele }
    }

    // Build a GPX document: waypoints for point layers, tracks for line layers.
    function buildGpxDocument(layer, gt, featureList, lCrs, wgs84) {
        var xml = '<?xml version="1.0" encoding="UTF-8"?>\n'
        xml    += '<gpx version="1.1" creator="QField GPX Appender">\n'
        var exported = 0, skipped = 0

        for (var i = 0; i < featureList.length; i++) {
            var feature = featureList[i]
            if (!feature) { skipped++; continue }
            try {
                if (gt === Qgis.GeometryType.Point) {
                    var p = exportPointWgs84(feature, lCrs, wgs84)
                    xml += '  <wpt lat="' + p.lat + '" lon="' + p.lon + '">\n'
                    if (p.ele !== null) xml += '    <ele>' + p.ele.toFixed(3) + '</ele>\n'
                    xml += buildAttributeTags(feature, layer.fields, "    ", featureDisplayName(layer, feature))
                    xml += '  </wpt>\n'
                } else {
                    xml += '  <trk>\n'
                    xml += buildAttributeTags(feature, layer.fields, "    ", featureDisplayName(layer, feature))
                    xml += '    <trkseg>\n'
                    var wktStr = ""
                    try { wktStr = feature.geometry.asWkt ? feature.geometry.asWkt() : "" } catch(e2) {}
                    var verts = parseWktVertices(wktStr, lCrs, wgs84)
                    for (var v = 0; v < verts.length; v++) {
                        xml += '      <trkpt lat="' + verts[v].lat + '" lon="' + verts[v].lon + '">'
                        if (verts[v].ele !== null) xml += '<ele>' + verts[v].ele.toFixed(3) + '</ele>'
                        xml += '</trkpt>\n'
                    }
                    xml += '    </trkseg>\n  </trk>\n'
                }
                exported++
            } catch(e) { skipped++ }
        }
        xml += '</gpx>\n'
        return { content: xml, exported: exported, skipped: skipped }
    }

    // Build a KML document: Point/LineString placemarks, with <name>,
    // <description> and the full attribute table as <ExtendedData>.
    function buildKmlDocument(layer, gt, featureList, lCrs, wgs84) {
        var xml = '<?xml version="1.0" encoding="UTF-8"?>\n'
        xml    += '<kml xmlns="http://www.opengis.net/kml/2.2">\n<Document>\n'
        var exported = 0, skipped = 0

        for (var i = 0; i < featureList.length; i++) {
            var feature = featureList[i]
            if (!feature) { skipped++; continue }
            try {
                xml += '  <Placemark>\n'
                xml += buildKmlNameDesc(feature, layer.fields, featureDisplayName(layer, feature))
                xml += buildKmlExtendedDataOut(feature, layer.fields)
                if (gt === Qgis.GeometryType.Point) {
                    var p = exportPointWgs84(feature, lCrs, wgs84)
                    xml += '    <Point><coordinates>' + p.lon + ',' + p.lat
                    if (p.ele !== null) xml += ',' + p.ele.toFixed(3)
                    xml += '</coordinates></Point>\n'
                } else {
                    var wktStr = ""
                    try { wktStr = feature.geometry.asWkt ? feature.geometry.asWkt() : "" } catch(e2) {}
                    var verts = parseWktVertices(wktStr, lCrs, wgs84)
                    var coordParts = verts.map(function(v) {
                        return v.ele !== null ? (v.lon + ',' + v.lat + ',' + v.ele.toFixed(3))
                                               : (v.lon + ',' + v.lat)
                    })
                    xml += '    <LineString><coordinates>' + coordParts.join(' ') + '</coordinates></LineString>\n'
                }
                xml += '  </Placemark>\n'
                exported++
            } catch(e) { skipped++ }
        }
        xml += '</Document>\n</kml>\n'
        return { content: xml, exported: exported, skipped: skipped }
    }

    // <name>/<description> from the same candidate fields used for GPX export;
    // fallbackName (the display name) when there is no name field.
    function buildKmlNameDesc(feature, fields, fallbackName) {
        var out = ""
        var nameVal = findFieldValue(feature, fields, ["name","label"]) || fallbackName || null
        var descVal = findFieldValue(feature, fields, ["desc","description","notes"])
        if (nameVal) out += '    <name>' + escapeXml(nameVal) + '</name>\n'
        if (descVal) out += '    <description>' + escapeXml(descVal) + '</description>\n'
        return out
    }

    // Every non-empty layer field is written as an <ExtendedData><Data> entry —
    // unlike GPX's fixed tag set, KML can carry the full attribute table.
    function buildKmlExtendedDataOut(feature, fields) {
        var names = fields.names || []
        var rows = ''
        for (var i = 0; i < names.length; i++) {
            var fn = names[i]
            var val = null
            try { val = feature.attribute(fn) } catch(e) {}
            if (val === null || val === undefined || String(val) === "") continue
            rows += '      <Data name="' + escapeXml(fn) + '"><value>' + escapeXml(val) + '</value></Data>\n'
        }
        return rows ? ('    <ExtendedData>\n' + rows + '    </ExtendedData>\n') : ''
    }

    // Build a GeoJSON FeatureCollection: Point/LineString geometries with the
    // full attribute table written to "properties".
    function buildGeoJsonDocument(layer, gt, featureList, lCrs, wgs84) {
        var names = layer.fields.names || []
        var features = []
        var exported = 0, skipped = 0

        for (var i = 0; i < featureList.length; i++) {
            var feature = featureList[i]
            if (!feature) { skipped++; continue }
            try {
                var geom
                if (gt === Qgis.GeometryType.Point) {
                    var p = exportPointWgs84(feature, lCrs, wgs84)
                    geom = { type: "Point", coordinates: p.ele !== null ? [p.lon, p.lat, p.ele] : [p.lon, p.lat] }
                } else {
                    var wktStr = ""
                    try { wktStr = feature.geometry.asWkt ? feature.geometry.asWkt() : "" } catch(e2) {}
                    var verts = parseWktVertices(wktStr, lCrs, wgs84)
                    var coordsArr = verts.map(function(v) {
                        return v.ele !== null ? [v.lon, v.lat, v.ele] : [v.lon, v.lat]
                    })
                    geom = { type: "LineString", coordinates: coordsArr }
                }
                var props = {}
                for (var n = 0; n < names.length; n++) {
                    var val = null
                    try { val = feature.attribute(names[n]) } catch(e3) {}
                    props[names[n]] = (val === undefined) ? null : val
                }
                features.push({ type: "Feature", geometry: geom, properties: props })
                exported++
            } catch(e) { skipped++ }
        }
        var fc = { type: "FeatureCollection", features: features }
        return { content: JSON.stringify(fc, null, 2), exported: exported, skipped: skipped }
    }

    // Build a CSV: every attribute, then WGS 84 coordinates — latitude,
    // longitude (and elevation) for points, a WKT column for lines. UTF-8 with
    // a byte-order mark so Excel shows accented text correctly; CRLF rows.
    function buildCsvDocument(layer, gt, featureList, lCrs, wgs84) {
        var names   = (layer.fields.names || []).slice()
        var isPoint = gt === Qgis.GeometryType.Point
        var taken   = names.map(function(n) { return n.toLowerCase() })
        var col     = function(n) { return taken.indexOf(n) === -1 ? n : "wgs84_" + n }
        var rows = [], exported = 0, skipped = 0, anyEle = false
        for (var i = 0; i < featureList.length; i++) {
            var feature = featureList[i]
            if (!feature) { skipped++; continue }
            try {
                var vals = names.map(function(n) {
                    var v = null
                    try { v = feature.attribute(n) } catch (e2) {}
                    return csvValue(v)
                })
                var geo
                if (isPoint) {
                    var p = exportPointWgs84(feature, lCrs, wgs84)
                    if (!isFinite(p.lat) || !isFinite(p.lon)) { skipped++; continue }
                    if (p.ele !== null) anyEle = true
                    geo = [String(p.lat), String(p.lon), p.ele]
                } else {
                    var wktStr = ""
                    try { wktStr = feature.geometry.asWkt ? feature.geometry.asWkt() : "" } catch (e3) {}
                    var lineWkt = wktLinesToWgs84(wktStr, lCrs, wgs84)
                    if (!lineWkt) { skipped++; continue }
                    geo = [lineWkt]
                }
                rows.push({ vals: vals, geo: geo })
                exported++
            } catch (e) { skipped++ }
        }
        var header = names.concat(isPoint ? [col("latitude"), col("longitude")].concat(anyEle ? [col("elevation")] : [])
                                          : [col("wkt")])
        var lines = [header.map(csvField).join(",")]
        for (var r = 0; r < rows.length; r++) {
            var g = rows[r].geo
            var geoCells = isPoint ? [g[0], g[1]].concat(anyEle ? [g[2] === null ? "" : g[2].toFixed(3)] : []) : g
            lines.push(rows[r].vals.concat(geoCells).map(csvField).join(","))
        }
        var content = String.fromCharCode(0xFEFF) + lines.join("\r\n") + "\r\n"
        return { content: content, exported: exported, skipped: skipped }
    }

    // An attribute value as CSV text (dates as ISO 8601).
    function csvValue(v) {
        var j = _jsonValue(v)
        return j === null ? "" : String(j)
    }

    // Quote a CSV cell when it holds a comma, quote, line break or edge spaces.
    function csvField(s) {
        s = String(s)
        return /[",\r\n]|^\s|\s$/.test(s) ? '"' + s.replace(/"/g, '""') + '"' : s
    }

    // A line geometry's WKT reprojected to WGS 84 ("LINESTRING (lon lat, …)",
    // or MULTILINESTRING for several parts; Z kept), or "" if not a line.
    function wktLinesToWgs84(wkt, srcCrs, dstCrs) {
        var g = parseWktGeometry(wkt)
        if (!g || g.kind !== "line") return ""
        var hasZ = false
        var parts = []
        for (var i = 0; i < g.parts.length; i++) {
            if (g.parts[i].length < 2) continue
            parts.push(g.parts[i].map(function(v) {
                var src = v.z !== null ? GeometryUtils.point(v.x, v.y, v.z) : GeometryUtils.point(v.x, v.y)
                var dst = GeometryUtils.reprojectPoint(src, srcCrs, dstCrs)
                if (v.z !== null) hasZ = true
                return { x: dst.x, y: dst.y, z: v.z !== null ? dst.z : null }
            }))
        }
        if (parts.length === 0) return ""
        var ring = function(pts) {
            return "(" + pts.map(function(q) {
                return q.x + " " + q.y + (hasZ ? " " + (q.z !== null && isFinite(q.z) ? q.z : 0) : "")
            }).join(", ") + ")"
        }
        var z = hasZ ? " Z" : ""
        return parts.length === 1 ? "LINESTRING" + z + " " + ring(parts[0])
                                  : "MULTILINESTRING" + z + " (" + parts.map(ring).join(", ") + ")"
    }

    // Parse WKT vertices and reproject to WGS84.
    // Handles 2D, Z, M, and ZM geometry types:
    //   LINESTRING (x y)            → no elevation
    //   LINESTRING Z (x y z)        → coords[2] = elevation  ✓
    //   LINESTRING M (x y m)        → coords[2] = measure; GPX has no M field → skipped
    //   LINESTRING ZM (x y z m)     → coords[2] = elevation, coords[3] = measure (ignored)
    // Note: M values cannot be represented in GPX and are always discarded.
    function parseWktVertices(wkt, srcCrs, dstCrs) {
        if (!wkt) return []
        // Determine dimensionality from the WKT type keyword (before the first '(')
        var typeStr   = wkt.replace(/\s*\([\s\S]*$/, "").trim().toUpperCase()
        var hasZ      = typeStr.indexOf("Z") !== -1   // Z or ZM → elevation in coords[2]
        var hasMOnly  = typeStr.indexOf("M") !== -1 && !hasZ  // M but no Z → coords[2] is measure

        // Strip type prefix, keep everything inside the outer parentheses
        var inner = wkt.replace(/^[^(]+\(/, "").replace(/\)$/, "").trim()
        // Strip inner parens (for MULTILINESTRING etc.) - take first ring
        if (inner.charAt(0) === "(") inner = inner.substring(1, inner.indexOf(")"))
        var verts = []
        var parts = inner.split(",")
        for (var i = 0; i < parts.length; i++) {
            var coords = parts[i].trim().split(/\s+/)
            if (coords.length < 2) continue
            var x = parseFloat(coords[0])
            var y = parseFloat(coords[1])
            // Only use coords[2] as elevation when the type declares Z (not M-only)
            var z = (hasZ && !hasMOnly && coords.length >= 3) ? parseFloat(coords[2]) : null
            var srcPt = (z !== null) ? GeometryUtils.point(x, y, z) : GeometryUtils.point(x, y)
            var dstPt = GeometryUtils.reprojectPoint(srcPt, srcCrs, dstCrs)
            verts.push({ lat: dstPt.y, lon: dstPt.x, ele: (z !== null) ? dstPt.z : null })
        }
        return verts
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  GPX PARSING helpers
    // ══════════════════════════════════════════════════════════════════════════

    function parsePointElements(xml, tagName) {
        var results = [], pos = 0
        var openTag = "<" + tagName, closeTag = "</" + tagName + ">"
        while (true) {
            var tagStart = xml.indexOf(openTag, pos)
            if (tagStart === -1) break
            var tagEnd = xml.indexOf(">", tagStart)
            if (tagEnd === -1) break
            var header = xml.substring(tagStart, tagEnd + 1)
            var latM = header.match(/lat="([^"]+)"/)
            var lonM = header.match(/lon="([^"]+)"/)
            if (!latM || !lonM) { pos = tagEnd + 1; continue }
            var closePos = xml.indexOf(closeTag, tagEnd)
            var inner = ""
            if (closePos !== -1) { inner = xml.substring(tagEnd + 1, closePos); pos = closePos + closeTag.length }
            else { pos = tagEnd + 1 }
            var eleStr = extractTagValue(inner, "ele")
            results.push({
                lat:    parseFloat(latM[1]),
                lon:    parseFloat(lonM[1]),
                ele:    eleStr !== null ? parseFloat(eleStr) : null,
                time:   extractTagValue(inner, "time")   || "",
                name:   extractTagValue(inner, "name")   || "",
                desc:   extractTagValue(inner, "desc")   || "",
                cmt:    extractTagValue(inner, "cmt")    || "",
                sat:    extractTagValue(inner, "sat")    || "",
                hdop:   extractTagValue(inner, "hdop")   || "",
                vdop:   extractTagValue(inner, "vdop")   || "",
                pdop:   extractTagValue(inner, "pdop")   || "",
                sym:    extractTagValue(inner, "sym")    || "",
                type:   extractTagValue(inner, "type")   || "",
                fix:    extractTagValue(inner, "fix")    || "",
                speed:  extractTagValue(inner, "speed")  || "",
                course: extractTagValue(inner, "course") || "",
                magvar: extractTagValue(inner, "magvar") || ""
            })
        }
        return results
    }

    // Attributes of a GPX line (<trk> or <rte>): its own tags, read only from
    // the part before the first segment/point so a point's <name> or <desc>
    // isn't picked up, plus the first point's time.
    function gpxLineAttrs(xml, pts) {
        var cut  = xml.search(/<(trkseg|trkpt|rtept)[\s>]/)
        var head = cut >= 0 ? xml.substring(0, cut) : xml
        var attrs = {}
        var tags = ["name", "desc", "cmt", "type"]
        for (var i = 0; i < tags.length; i++)
            attrs[tags[i]] = extractTagValue(head, tags[i]) || ""
        attrs.time = (pts && pts.length > 0) ? (pts[0].time || "") : ""
        return attrs
    }

    function splitByTag(xml, tagName) {
        var results = [], pos = 0
        var open = "<" + tagName + ">", close = "</" + tagName + ">"
        while (true) {
            var s = xml.indexOf(open, pos); if (s === -1) break
            var e = xml.indexOf(close, s);  if (e === -1) break
            results.push(xml.substring(s + open.length, e))
            pos = e + close.length
        }
        return results
    }

    function extractTagValue(xml, tag) {
        var s = xml.indexOf("<" + tag); if (s === -1) return null
        var e = xml.indexOf(">", s);   if (e === -1) return null
        if (xml[e - 1] === "/") return null
        var c = xml.indexOf("</" + tag + ">", e); if (c === -1) return null
        return xml.substring(e + 1, c).trim()
    }

    function trySetField(feat, fields, candidates, value) {
        if (value === undefined || value === null || value === "") return
        for (var i = 0; i < candidates.length; i++) {
            var idx = fields.indexOf(candidates[i])
            if (idx !== -1) { feat.setAttribute(idx, value); return }
        }
    }

    // ── GPX summary for status label ─────────────────────────────────────────
    function summariseGpx(xml) {
        var lines = []
        var wpts = countTag(xml, "wpt")
        if (wpts > 0) lines.push(wpts + " " + (wpts === 1 ? qsTr("waypoint") : qsTr("waypoints")))
        var trks = countTag(xml, "trk"), segs = countTag(xml, "trkseg"), trkpts = countTag(xml, "trkpt")
        if (trks > 0 || segs > 0) {
            var s = trks + " " + (trks === 1 ? qsTr("track") : qsTr("tracks"))
            if (segs > 0)   s += " (" + segs + " " + (segs === 1 ? qsTr("segment") : qsTr("segments")) + ")"
            if (trkpts > 0) s += " · " + trkpts + " " + qsTr("track points")
            lines.push(s)
        }
        var rtes = countTag(xml, "rte"), rtepts = countTag(xml, "rtept")
        if (rtes > 0) {
            var r = rtes + " " + (rtes === 1 ? qsTr("route") : qsTr("routes"))
            if (rtepts > 0) r += " · " + rtepts + " " + qsTr("route points")
            lines.push(r)
        }
        if (lines.length === 0) return qsTr("No tracks, routes or waypoints found.")
        return qsTr("Found: ") + lines.join("  |  ") + "\n" + qsTr("Press Import now when ready.")
    }

    function countTag(xml, tagName) {
        var count = 0, search = "<" + tagName, pos = 0
        while (true) {
            var idx = xml.indexOf(search, pos)
            if (idx === -1) break
            var nc = xml.charAt(idx + search.length)
            if (nc === ">" || nc === " " || nc === "\t" || nc === "\n" || nc === "\r" || nc === "/") count++
            pos = idx + 1
        }
        return count
    }

    // ── File summary for status label (KML / GeoJSON) ────────────────────────
    function summariseFile(content, hasLines, hasWaypoints) {
        if (_importedFormat === "gpx") return summariseGpx(content)
        if (_importedFormat === "csv") return summariseCsv(content)

        var count = 0, kind = ""
        if (_importedFormat === "kml") {
            count = countTag(content, "Placemark")
            kind  = count === 1 ? qsTr("placemark") : qsTr("placemarks")
        } else {
            count = geoJsonFeatures(parseGeoJson(content)).length
            kind  = count === 1 ? qsTr("feature") : qsTr("features")
        }
        if (count === 0) return qsTr("No points or lines found.")

        var kindNote = hasLines && hasWaypoints ? qsTr(" (points and lines)")
                     : hasLines                  ? qsTr(" (lines)")
                     : hasWaypoints              ? qsTr(" (points)") : ""
        return qsTr("Found %1 %2%3.\n").arg(count).arg(kind).arg(kindNote) + qsTr("Press Import now when ready.")
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  FORMAT DETECTION
    // ══════════════════════════════════════════════════════════════════════════

    // Detect the file format from its extension. Defaults to "gpx".
    function detectFormat(path) {
        var p = path.toLowerCase()
        if (p.endsWith(".kml")) return "kml"
        if (p.endsWith(".geojson") || p.endsWith(".json")) return "geojson"
        if (p.endsWith(".csv")) return "csv"
        return "gpx"
    }

    // Detect the format of pasted/typed text from its content.
    function detectFormatFromContent(text) {
        var t = text.trim()
        if (t.charAt(0) === "{" || t.charAt(0) === "[") return "geojson"
        if (/<kml[\s>]/i.test(t) || t.indexOf("<Placemark") !== -1) return "kml"
        if (t.charAt(0) !== "<" && looksLikeCsv(t)) return "csv"
        return "gpx"
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  CSV PARSING helpers
    // ══════════════════════════════════════════════════════════════════════════

    // Text whose first line has a comma, semicolon, tab or | in it.
    function looksLikeCsv(t) {
        var nl = t.indexOf("\n")
        return /[,;\t|]/.test(nl >= 0 ? t.substring(0, nl) : t)
    }

    // RFC 4180 CSV → { header: [names], rows: [[values]] }. The delimiter
    // (comma, semicolon, tab or |) is whichever is most common in the first
    // line; a byte-order mark is ignored. Cached for the current text.
    function parseCsv(text) {
        if (_csvParsed && _csvParsed.text === text) return _csvParsed.value
        var s = text.charCodeAt(0) === 0xFEFF ? text.substring(1) : text
        var nl = s.indexOf("\n")
        var first = nl >= 0 ? s.substring(0, nl) : s
        var delim = ",", best = 0, cands = [",", ";", "\t", "|"]
        for (var d = 0; d < cands.length; d++) {
            var n = first.split(cands[d]).length - 1
            if (n > best) { best = n; delim = cands[d] }
        }
        var rows = [], row = [], field = "", i = 0, len = s.length
        var endRow = function() {
            row.push(field); field = ""
            if (row.length > 1 || row[0].trim() !== "") rows.push(row)
            row = []
        }
        // Jump between the characters that matter (quote, delimiter, line
        // break) rather than walking every character — WKT cells are long.
        var special = new RegExp('["\\r\\n' + (delim === "\t" ? "\\t" : "\\" + delim) + "]", "g")
        while (i < len) {
            var ch = s.charAt(i)
            if (ch === '"' && field.trim() === "") {
                // Quoted field: runs to the next lone quote; "" is a literal quote.
                field = ""
                i++
                while (i < len) {
                    var q = s.indexOf('"', i)
                    if (q < 0) { field += s.substring(i); i = len; break }
                    field += s.substring(i, q)
                    if (s.charAt(q + 1) === '"') { field += '"'; i = q + 2; continue }
                    i = q + 1
                    break
                }
                continue
            }
            if (ch === delim) { row.push(field); field = ""; i++; continue }
            if (ch === "\r" || ch === "\n") {
                endRow()
                if (ch === "\r" && s.charAt(i + 1) === "\n") i++
                i++; continue
            }
            special.lastIndex = i
            var m = special.exec(s)
            var next = m ? m.index : len
            if (next === i) { field += ch; i++; continue }   // a stray quote mid-field
            field += s.substring(i, next)
            i = next
        }
        if (field !== "" || row.length > 0) endRow()
        var header = rows.length > 0 ? rows.shift().map(function(h) { return h.trim() }) : []
        var value = { header: header, rows: rows }
        _csvParsed = { text: text, value: value }
        return value
    }

    // Which columns hold the geometry, matched by common names (-1 = none):
    // latitude/longitude (+ elevation) for points, or a WKT column.
    function csvGeometryColumns(header) {
        var lower = header.map(function(h) { return h.toLowerCase() })
        var find = function(names) {
            for (var i = 0; i < names.length; i++) {
                var k = lower.indexOf(names[i])
                if (k >= 0) return k
            }
            return -1
        }
        var lat = find(["latitude", "lat", "wgs84_latitude", "lat_wgs84", "lat_dd", "decimallatitude"])
        var lon = find(["longitude", "lon", "lng", "long", "wgs84_longitude", "lon_wgs84", "lon_dd", "decimallongitude"])
        if (lat < 0 || lon < 0) {
            lat = find(["y", "point_y", "ycoord", "y_coord"])
            lon = find(["x", "point_x", "xcoord", "x_coord"])
            if (lat < 0 || lon < 0) { lat = -1; lon = -1 }
        }
        return {
            lat: lat, lon: lon,
            ele: find(["elevation", "ele", "altitude", "alt", "z", "height"]),
            wkt: find(["wkt", "geometry", "geom", "the_geom", "wkt_geom", "shape"])
        }
    }

    // A coordinate from a CSV cell; accepts a decimal comma ("53,27").
    function parseCsvNumber(s) {
        var t = String(s === undefined || s === null ? "" : s).trim()
        if (/^[-+]?\d+,\d+$/.test(t)) t = t.replace(",", ".")
        return t === "" ? NaN : Number(t)
    }

    // Points and lines of a CSV in WGS 84: { points, lines, skipped, polygons,
    // cols }. A row's WKT is used when present, else its latitude/longitude.
    // Every record carries all of its row's cells, so any column can be mapped.
    function parseCsvFeatures(text) {
        if (_csvFeatures && _csvFeatures.text === text) return _csvFeatures.value
        var csv  = parseCsv(text)
        var cols = csvGeometryColumns(csv.header)
        var out  = { points: [], lines: [], skipped: 0, polygons: 0, cols: cols }
        var copy = function(o) { var r = {}; for (var k in o) r[k] = o[k]; return r }
        for (var r = 0; r < csv.rows.length; r++) {
            var row = csv.rows[r]
            var attrs = {}
            for (var c = 0; c < csv.header.length; c++)
                if (c !== cols.wkt && csv.header[c] !== "") attrs[csv.header[c]] = c < row.length ? row[c] : ""
            var wkt = (cols.wkt >= 0 && cols.wkt < row.length) ? row[cols.wkt].trim() : ""
            if (wkt !== "") {
                var g = parseWktGeometry(wkt)
                if (!g || g.parts.length === 0) { out.skipped++; continue }
                if (g.kind === "polygon") { out.polygons++; continue }
                for (var pi = 0; pi < g.parts.length; pi++) {
                    var verts = g.parts[pi].map(function(v) { return { lat: v.y, lon: v.x, ele: v.z } })
                    if (g.kind === "point") {
                        var rec = copy(attrs)
                        rec.lat = verts[0].lat; rec.lon = verts[0].lon; rec.ele = verts[0].ele
                        out.points.push(rec)
                    } else if (verts.length >= 2) {
                        out.lines.push({ points: verts, attrs: copy(attrs) })
                    }
                }
                continue
            }
            var lat = cols.lat >= 0 ? parseCsvNumber(row[cols.lat]) : NaN
            var lon = cols.lon >= 0 ? parseCsvNumber(row[cols.lon]) : NaN
            if (!isFinite(lat) || !isFinite(lon) || Math.abs(lat) > 90 || Math.abs(lon) > 180) { out.skipped++; continue }
            var ele = cols.ele >= 0 ? parseCsvNumber(row[cols.ele]) : NaN
            attrs.lat = lat; attrs.lon = lon; attrs.ele = isFinite(ele) ? ele : null
            out.points.push(attrs)
        }
        _csvFeatures = { text: text, value: out }
        return out
    }

    function summariseCsv(content) {
        var cf = parseCsvFeatures(content)
        if (cf.cols.lat < 0 && cf.cols.wkt < 0)
            return qsTr("No coordinate columns found — the CSV needs latitude and longitude columns (WGS 84) or a WKT column.")
        var found = []
        if (cf.points.length > 0) found.push(qsTr("%1 point(s)").arg(cf.points.length))
        if (cf.lines.length > 0)  found.push(qsTr("%1 line(s)").arg(cf.lines.length))
        var s = found.length > 0 ? qsTr("Found %1.").arg(found.join(", ")) : qsTr("No points or lines found.")
        if (cf.skipped > 0)  s += "\n" + qsTr("%1 row(s) without valid WGS 84 coordinates skipped.").arg(cf.skipped)
        if (cf.polygons > 0) s += "\n" + qsTr("%1 polygon(s) skipped — only points and lines can be imported.").arg(cf.polygons)
        if (found.length > 0) s += "\n" + qsTr("Press Import now when ready.")
        return s
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  KML PARSING helpers
    // ══════════════════════════════════════════════════════════════════════════

    // Parse "lon,lat[,ele]" into {lon, lat, ele}. ele is null when absent/invalid.
    function parseKmlCoordTuple(s) {
        var parts = s.trim().split(",")
        var ele = parts.length > 2 ? parseFloat(parts[2]) : NaN
        return {
            lon: parseFloat(parts[0]),
            lat: parseFloat(parts[1]),
            ele: !isNaN(ele) ? ele : null
        }
    }

    // Extract <Data name="..."><value>...</value></Data> pairs from a
    // Placemark's <ExtendedData> block.
    function parseKmlExtendedData(body) {
        var attrs = {}
        var edStart = body.indexOf("<ExtendedData")
        if (edStart === -1) return attrs
        var edEnd = body.indexOf("</ExtendedData>", edStart)
        var block = edEnd !== -1 ? body.substring(edStart, edEnd) : body.substring(edStart)
        var re = /<Data\s+name="([^"]*)"\s*>([\s\S]*?)<\/Data>/g
        var m
        while ((m = re.exec(block)) !== null) {
            var val = extractTagValue(m[2], "value")
            attrs[m[1]] = (val !== null ? val : m[2].trim())
        }
        return attrs
    }

    // Every <Data name="..."> field found anywhere in the KML — used to build
    // the Field Map source list.
    function extractKmlDataNames(xml) {
        var names = [], seen = {}
        var re = /<Data\s+name="([^"]*)"/g
        var m
        while ((m = re.exec(xml)) !== null) {
            if (!seen[m[1]]) { seen[m[1]] = true; names.push(m[1]) }
        }
        return names
    }

    // Standalone points: one entry per <Placemark> containing a <Point>.
    function parseKmlPoints(xml) {
        var results = []
        var placemarks = splitByTag(xml, "Placemark")
        for (var i = 0; i < placemarks.length; i++) {
            var body = placemarks[i]
            var pStart = body.indexOf("<Point")
            if (pStart === -1) continue
            var coordStr = extractTagValue(body.substring(pStart), "coordinates")
            if (!coordStr) continue
            var c = parseKmlCoordTuple(coordStr)
            if (isNaN(c.lon) || isNaN(c.lat)) continue
            var rec = { lat: c.lat, lon: c.lon, ele: c.ele }
            rec.name        = extractTagValue(body, "name")        || ""
            rec.description = extractTagValue(body, "description") || ""
            var ed = parseKmlExtendedData(body)
            for (var k in ed) rec[k] = ed[k]
            results.push(rec)
        }
        return results
    }

    // Lines: one entry per <Placemark> containing a <LineString>.
    // Returns [{ points: [{lat,lon,ele}], attrs: {name, description, ...} }]
    function parseKmlLines(xml) {
        var results = []
        var placemarks = splitByTag(xml, "Placemark")
        for (var i = 0; i < placemarks.length; i++) {
            var body = placemarks[i]
            var lStart = body.indexOf("<LineString")
            if (lStart === -1) continue
            var coordStr = extractTagValue(body.substring(lStart), "coordinates")
            if (!coordStr) continue
            var tuples = coordStr.trim().split(/\s+/)
            var pts = []
            for (var t = 0; t < tuples.length; t++) {
                var c = parseKmlCoordTuple(tuples[t])
                if (isNaN(c.lon) || isNaN(c.lat)) continue
                pts.push({ lat: c.lat, lon: c.lon, ele: c.ele })
            }
            if (pts.length < 2) continue
            var attrs = {
                name:        extractTagValue(body, "name")        || "",
                description: extractTagValue(body, "description") || ""
            }
            var ed = parseKmlExtendedData(body)
            for (var k in ed) attrs[k] = ed[k]
            results.push({ points: pts, attrs: attrs })
        }
        return results
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  GeoJSON PARSING helpers
    // ══════════════════════════════════════════════════════════════════════════

    function parseGeoJson(text) {
        try { return JSON.parse(text) } catch(e) { return null }
    }

    function geoJsonFeatures(geojson) {
        if (!geojson) return []
        if (geojson.type === "FeatureCollection") return geojson.features || []
        return [geojson]
    }

    // Union of every "properties" key across all features — used to build the
    // Field Map source list.
    function extractGeoJsonPropertyNames(text) {
        var names = [], seen = {}
        var feats = geoJsonFeatures(parseGeoJson(text))
        for (var i = 0; i < feats.length; i++) {
            var props = feats[i] && feats[i].properties
            if (!props) continue
            for (var k in props) {
                if (!seen[k]) { seen[k] = true; names.push(k) }
            }
        }
        return names
    }

    // Standalone points from Point/MultiPoint geometries.
    function parseGeoJsonPoints(geojson) {
        var results = []
        var feats = geoJsonFeatures(geojson)
        for (var i = 0; i < feats.length; i++) {
            var f = feats[i]
            if (!f || !f.geometry) continue
            var geom = f.geometry
            var coordsList = []
            if (geom.type === "Point") coordsList = [geom.coordinates]
            else if (geom.type === "MultiPoint") coordsList = geom.coordinates || []
            else continue
            var props = f.properties || {}
            for (var c = 0; c < coordsList.length; c++) {
                var co = coordsList[c]
                if (!co || co.length < 2) continue
                var rec = { lat: co[1], lon: co[0], ele: co.length > 2 ? co[2] : null }
                for (var k in props) rec[k] = props[k]
                results.push(rec)
            }
        }
        return results
    }

    // Lines from LineString/MultiLineString geometries.
    // Returns [{ points: [{lat,lon,ele}], attrs: {...properties} }]
    function parseGeoJsonLines(geojson) {
        var results = []
        var feats = geoJsonFeatures(geojson)
        for (var i = 0; i < feats.length; i++) {
            var f = feats[i]
            if (!f || !f.geometry) continue
            var geom = f.geometry
            var lines = []
            if (geom.type === "LineString") lines = [geom.coordinates]
            else if (geom.type === "MultiLineString") lines = geom.coordinates || []
            else continue
            var props = f.properties || {}
            for (var li = 0; li < lines.length; li++) {
                var coords = lines[li]
                if (!coords || coords.length < 2) continue
                var pts = []
                for (var c = 0; c < coords.length; c++) {
                    var co = coords[c]
                    pts.push({ lat: co[1], lon: co[0], ele: co.length > 2 ? co[2] : null })
                }
                var attrs = {}
                for (var k in props) attrs[k] = props[k]
                results.push({ points: pts, attrs: attrs })
            }
        }
        return results
    }
}
