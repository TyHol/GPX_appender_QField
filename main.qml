import QtQuick
import QtQuick.Controls
import QtQuick.Dialogs
import QtQuick.Layouts
import Qt.labs.folderlistmodel
import org.qfield
import org.qgis
import Theme
import "qrc:/qml" as QFieldItems

Item {
    id: plugin

    property var mainWindow: iface.mainWindow()
    property string _exportAction:        "save" // "save" | "send" | "folder" — what follows writing the file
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
    // _importedFormat: "gpx" | "kml" | "geojson" — detected from the loaded
    // file's extension (or content, for pasted text) and used to pick the
    // right parser / field-mapping source list.
    property string _importedFormat:      "gpx"
    property var    _pointMappingSources: ["(ignore)"]  // sources offered for the point destination
    property var    _lineMappingSources:  ["(ignore)"]  // sources offered for the line destination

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
    readonly property bool _canExport: exportLayerSelector.currentIndex >= 0
                                       && exportFilenameField.text.trim() !== ""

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
    readonly property color _overlayColour: "#d500f9"

    // GPX tags we know how to detect and map

    Component.onCompleted: {
        iface.addItemToPluginsToolbar(gpxButton)
        _installFeatureMenuItem()
    }

    Component.onDestruction: {
        // Take our entry out of QField's feature menu when the plugin unloads.
        try { if (_featureMenu && _featureMenuItem) _featureMenu.removeItem(_featureMenuItem) } catch (e) {}
    }

    // React to a file picked via platformUtilities.getFile() (Browse…).
    // QField copies the picked file into _pickerTempDir() and reports its path
    // relative to that folder; we read it from there, then delete the copy.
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
        nameFilters: ["*.gpx", "*.GPX", "*.kml", "*.KML", "*.geojson", "*.GEOJSON", "*.json", "*.JSON"]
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
        nameFilters: ["*.gpx", "*.GPX", "*.kml", "*.KML", "*.geojson", "*.GEOJSON", "*.json", "*.JSON"]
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
    // items: { wkt: string, label: string, checked: bool }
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
            // Default to Import mode; reset import state
            _isExportMode = false
            refreshLayers()
            fileLabel.text = qsTr("No file selected")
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

    // ── "Export Feature…" in QField's feature menu ───────────────────────────
    // QField has no plugin API for the menu behind a feature form's ⋮ button,
    // so it is found by its layout: feature form (objectName "featureForm") →
    // its navigation bar → the menu that starts with the cut/copy/paste row.
    // If a QField update changes that, the entry simply doesn't appear.
    property var _featureMenu:     null
    property var _featureMenuItem: null
    property int _featureMenuTries: 0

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

    function _findFeatureMenu() {
        var bar = _findNavigationBar(iface.findItemByObjectName("featureForm"), 3)
        if (bar) {
            var data = bar.data || []
            for (var j = 0; j < data.length; j++) {
                var m = data[j]
                if (!m || typeof m.insertItem !== "function" || typeof m.itemAt !== "function") continue
                if (m.printTimer !== undefined) continue          // the atlas print menu
                var first = m.count > 0 ? m.itemAt(0) : null
                if (first && first.text === undefined) return m   // starts with the toolbar row
            }
        }
        return null
    }

    function _installFeatureMenuItem() {
        if (_featureMenuItem) return
        var menu = null
        try { menu = _findFeatureMenu() } catch (e) {}
        if (!menu) {
            if (++_featureMenuTries < 10) featureMenuRetry.restart()
            else iface.logMessage("GPX Appender: feature menu not found; Export Feature… not added")
            return
        }
        var item = exportFeatureMenuItemComponent.createObject(plugin)
        menu.insertItem(Math.max(0, menu.count - 1), item)   // just above Delete Feature
        _featureMenu = menu
        _featureMenuItem = item
    }

    // Open the Export view with only the feature shown in the feature form
    // ticked, ready to save or share.
    function exportFocusedFeature() {
        var form    = iface.findItemByObjectName("featureForm")
        var sel     = form ? form.selection : null
        var layer   = sel ? sel.focusedLayer : null
        var feature = sel ? sel.focusedFeature : null
        if (!layer || !feature) { mainWindow.displayToast(qsTr("No feature selected")); return }
        var gt = layer.geometryType ? layer.geometryType() : -1
        if (gt !== Qgis.GeometryType.Point && gt !== Qgis.GeometryType.Line) {
            mainWindow.displayToast(qsTr("Only point and line features can be exported"))
            return
        }

        _isExportMode = true
        _lastExportedPath = ""
        exportStatusLabel.text = ""
        exportProgressBar.visible = false
        refreshLayersForExport()
        var idx = exportLayerSelector.model.indexOf(layer.name)
        if (idx < 0) { mainWindow.displayToast(qsTr("Layer not found: %1").arg(layer.name)); return }
        exportLayerSelector.currentIndex = idx      // reloads the checklist
        loadExportFeatures()

        // Tick only this feature and move it to the top of the list.
        var fid = Number(feature.id)
        for (var i = exportFeaturesModel.count - 1; i >= 0; i--)
            exportFeaturesModel.setProperty(i, "checked", exportFeaturesModel.get(i).fid === fid)
        for (var k = 0; k < exportFeaturesModel.count; k++) {
            if (exportFeaturesModel.get(k).fid === fid) { exportFeaturesModel.move(k, 0, 1); break }
        }

        var name = ""
        try { name = FeatureUtils.displayName(layer, feature) } catch (e) {}
        name = String(name || "").trim() || (layer.name + "_" + fid)
        exportFilenameField.text = name.replace(/[\\/:*?"<>|]/g, "_")
        gpxDialog.open()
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
            renderStrategy: Canvas.Cooperative
            onPaint: plugin._paintOverlay(getContext("2d"), width, height)
        }

        // What is shown: tap the name to zoom to it, ✕ to remove it.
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
                    MouseArea { anchors.fill: parent; onClicked: plugin.zoomToOverlay() }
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
        function onVisibleExtentChanged()  { overlayCanvas.requestPaint() }
        function onRotationChanged()       { overlayCanvas.requestPaint() }
        function onOutputSizeChanged()     { overlayCanvas.requestPaint() }
        function onDestinationCrsChanged() { plugin._projectOverlay() }
    }

    Dialog {
        id: gpxDialog
        parent: mainWindow.contentItem
        title: qsTr("GPX Appender v0.4.0")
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
            title: qsTr("Select a GPX, KML or GeoJSON file")
            nameFilters: ["GPX/KML/GeoJSON files (*.gpx *.kml *.geojson *.json)",
                           "GPX files (*.gpx)", "KML files (*.kml)",
                           "GeoJSON files (*.geojson *.json)", "All files (*)"]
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
                        var ln = exportLayerSelector.currentText
                        if (ln && exportFilenameField.text.trim() === "")
                            exportFilenameField.text = ln.replace(/[\\/:*?"<>|]/g, "_")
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

            // ── Tab bar ───────────────────────────────────────────────────────
            TabBar {
                id: importTabBar
                Layout.fillWidth: true
                font: Theme.tipFont
                TabButton { text: qsTr("File") }
                TabButton { text: qsTr("Content") }
                TabButton { text: qsTr("Field Map") }
            }

            // ── Tab pages ────────────────────────────────────────────────────
            StackLayout {
                Layout.fillWidth: true
                currentIndex: importTabBar.currentIndex

                // ── Tab 0 : File ──────────────────────────────────────────────
                ColumnLayout {
                    width: parent.width
                    spacing: 10

                    Label {
                        Layout.fillWidth: true
                        text: qsTr("From project folder:")
                        font: Theme.tipFont; color: Theme.secondaryTextColor
                    }
                    ComboBox {
                        id: gpxFileCombo
                        Layout.fillWidth: true
                        font: Theme.defaultFont
                        model: gpxFilesModel
                        textRole: "displayName"
                        enabled: gpxFilesModel.count > 0
                        displayText: gpxFilesModel.count > 0 ? currentText
                                                             : qsTr("(no GPX/KML/GeoJSON files found)")
                        onActivated: {
                            if (currentIndex >= 0 && currentIndex < gpxFilesModel.count) {
                                var fp = gpxFilesModel.get(currentIndex).filePath
                                if (fp) readAndLoadGpxFile(fp)
                            }
                        }
                    }
                    Label {
                        text: qsTr("— or browse —")
                        font: Theme.tipFont; color: Theme.secondaryTextColor
                        Layout.fillWidth: true
                        horizontalAlignment: Text.AlignHCenter
                    }
                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 8
                        Button {
                            text: qsTr("Browse…")
                            font: Theme.defaultFont
                            // Prefer QField's picker: it reaches any folder (incl.
                            // Android's Downloads) and copies the file into the
                            // project so it can be read. Android/iOS always need
                            // it (sandboxed storage); on desktop, older QField
                            // builds without it fall back to the Qt dialog.
                            onClicked: {
                                var usePicker = Qt.platform.os === "android" || Qt.platform.os === "ios"
                                try {
                                    usePicker = usePicker || !!(platformUtilities.capabilities & PlatformUtilities.FilePicker)
                                } catch (e) {}
                                if (usePicker)
                                    browseDeviceGpxFile()
                                else
                                    gpxFileDialog.open()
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
                        text: qsTr("Browse… can open files from anywhere on the device, e.g. Downloads, SD card or cloud storage.")
                    }
                    Button {
                        Layout.fillWidth: true
                        text: qsTr("📋  Paste from clipboard")
                        font: Theme.defaultFont
                        onClicked: {
                            progressBar.indeterminate = true
                            progressBar.visible = true
                            gpxTextArea.selectAll()
                            gpxTextArea.paste()
                            Qt.callLater(function() {
                                progressBar.indeterminate = false
                                progressBar.visible = false
                                if (gpxTextArea.text.trim().length > 0) {
                                    _loadedName = qsTr("Pasted text")
                                    gpxTextArea.cursorPosition = 0
                                    _importedFormat = detectFormatFromContent(gpxTextArea.text)
                                    onFileLoaded(gpxTextArea.text)
                                    importTabBar.currentIndex = 1  // jump to Content tab
                                }
                            })
                        }
                    }
                }   // end Tab 0

                // ── Tab 1 : Content ───────────────────────────────────────────
                ColumnLayout {
                    width: parent.width
                    spacing: 10

                    Label {
                        Layout.fillWidth: true
                        text: qsTr("GPX content — paste or edit below:")
                        font: Theme.tipFont; color: Theme.secondaryTextColor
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
                        updateExportLabelSelector()
                        loadExportFeatures()
                        if (exportFilenameField.text.trim() === "" && currentText !== "")
                            exportFilenameField.text = currentText.replace(/[\\/:*?"<>|]/g, "_")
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

                // ── File type ──────────────────────────────────────────────────
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 6
                    Label { text: qsTr("File type:"); font: Theme.defaultFont; color: Theme.mainTextColor }
                    ComboBox {
                        id: exportFormatSelector
                        Layout.fillWidth: true
                        font: Theme.defaultFont
                        model: ["GPX", "KML", "GeoJSON"]
                        currentIndex: 0
                    }
                }

                // ── File name ─────────────────────────────────────────────────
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
                    text: _isMobile
                          ? qsTr("Save to project keeps the file in the project folder. Share… also sends it to an app (WhatsApp, email, Drive…); Save to folder… also puts a copy in a folder you pick (Android won't allow Download itself — create or pick a folder inside it).")
                          : qsTr("Save to project keeps the file in the project folder. Copy to folder… also puts a copy in a folder you pick.")
                }
            }   // end exportContent ColumnLayout
            }   // end exportScrollView

                // ── Export actions (outside the scroll area: always visible) ──
                // Every action first saves the file in the project folder (the
                // only place plugins may write); Share… and Save to folder…
                // then hand that file to the OS — see _handOffExport().
                Button {
                    id: exportButton2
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
                }            }   // end export ColumnLayout

        }   // end outer ColumnLayout
    }   // end gpxDialog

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
    function readAndLoadGpxFile(path, isPickedCopy) {
        // Capture filename (no extension) and parent folder for field mapping
        var cleanPath = path.replace(/\\/g, "/")
        var parts = cleanPath.split("/").filter(function(s) { return s !== "" })
        // Unknown extension (e.g. "track.xml" from a browser download): the
        // format is sniffed from the content once it has been read.
        var knownExt = /\.(gpx|kml|geojson|json)$/i.test(cleanPath)
        _importedFormat = detectFormat(path)
        _importedFileName   = parts.length > 0
            ? parts[parts.length - 1].replace(/\.(gpx|kml|geojson|json)$/i, "") : ""
        _importedFolderName = (!isPickedCopy && parts.length > 1) ? parts[parts.length - 2] : ""

        fileLabel.text = FileUtils.fileName(path)
        _loadedName = fileLabel.text
        statusLabel.text = qsTr("Reading file…")
        progressBar.indeterminate = true
        progressBar.visible = true

        var readPath = path
        var tempPath = ""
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
                var c = t.trim().charAt(0)
                if (!knownExt) return c === "<" || c === "{" || c === "["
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
            } else {
                statusLabel.text = qsTr("File not found or content looks wrong. Try Browse or paste below.")
            }
        } catch(e) {
            statusLabel.text = qsTr("Could not read file: ") + e
        }
        if (tempPath !== "")
            platformUtilities.renameFile(tempPath, path, true)
        // The picker's temporary copy is no longer needed — its content is loaded.
        if (isPickedCopy) {
            try { platformUtilities.rmFile(path) } catch(e) {}
        }
        progressBar.indeterminate = false
        progressBar.value = 1
        progressBar.visible = false
    }

    // Determine which geometry kinds a loaded file contains, format-aware.
    function detectContentTypes(content) {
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
    }

    function buildFieldMapping(content) {
        buildDestinationMapping("points", content)
        buildDestinationMapping("lines", content)
    }
    // Build the list of source tags offered in the Field Map tab for the
    // current format / loaded content.
    function getFieldMappingSources(content, kind) {
        var sources = ["(ignore)"]
        if (_importedFormat === "kml") {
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
    function startImport() {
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

        statusLabel.text = qsTr("Importing…")
        progressBar.indeterminate = true
        progressBar.visible = true

        var report = [], total = 0
        for (var j = 0; j < jobs.length; j++) {
            var job  = jobs[j]
            var what = job.kind === "points" ? qsTr("point(s)") : qsTr("line(s)")
            var layer = qgisProject.mapLayersByName(job.layerName)[0]
            if (!layer) { report.push(qsTr("Layer not found: %1").arg(job.layerName)); continue }
            _importFailedCount = 0
            var count = 0
            try {
                count = job.kind === "lines" ? importAsLines(layer, content)
                                             : importAsPoints(layer, content)
            } catch (e) {
                // Report the error rather than leaving the status stuck
                report.push(qsTr("Import into '%1' failed: %2").arg(job.layerName).arg(String(e)))
                continue
            }
            total += count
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
        if (total > 0) mainWindow.displayToast(qsTr("%1 feature(s) imported").arg(total))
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
        if (_importedFormat === "kml")     return parseKmlPoints(content)
        if (_importedFormat === "geojson") return parseGeoJsonPoints(parseGeoJson(content))
        // Only standalone waypoints become points; track/route vertices
        // belong to lines (see the README's layer-type rules).
        return parsePointElements(content, "wpt")
    }

    // Lines in the loaded content, in WGS 84:
    // [{ points: [{lat, lon, ele, …}], attrs: {name, …} }]. Used by import and Show on map.
    function parseFileLines(content) {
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
                importFeatureModel.feature = feat
                if (importFeatureModel.create()) count++
                else _importFailedCount++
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
                importFeatureModel.feature = feat
                if (importFeatureModel.create()) count++
                else _importFailedCount++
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
        _overlayWgsPoints = []
        _overlayWgsLines  = []
        _overlayPoints    = []
        _overlayLines     = []
        _overlayBox       = null
        overlayCanvas.requestPaint()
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
            if (gt === Qgis.GeometryType.Point || gt === Qgis.GeometryType.Line)
                names.push(layer.name)
        }
        names.sort()
        exportLayerSelector.model = names
        exportLayerSelector.currentIndex = names.length > 0 ? 0 : -1
        updateExportLabelSelector()
        loadExportFeatures()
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
        var nameCandidates = ["name","label","desc","description","title","id","fid"]

        for (var i = 0; i < features.length; i++) {
            var f   = features[i]
            var wkt = ""
            var label = qsTr("Feature %1").arg(i + 1)

            if (useAuto) {
                for (var nc = 0; nc < nameCandidates.length; nc++) {
                    try {
                        var val = f.attribute(nameCandidates[nc])
                        if (val !== null && val !== undefined && String(val).trim() !== "") {
                            label = String(val).trim(); break
                        }
                    } catch(e) {}
                }
            } else {
                try {
                    var cv = f.attribute(chosenField)
                    if (cv !== null && cv !== undefined && String(cv).trim() !== "")
                        label = String(cv).trim()
                } catch(e) {}
            }

            try { wkt = f.geometry.asWkt ? f.geometry.asWkt() : "" } catch(e) {}
            exportFeaturesModel.append({ fid: Number(f.id), wkt: wkt, label: label, checked: true })
        }
    }

    // Map an export format name to its file extension.
    function extForFormat(fmt) {
        if (fmt === "KML")     return ".kml"
        if (fmt === "GeoJSON") return ".geojson"
        return ".gpx"
    }

    // action: "save" (project folder only), "send" (then the share sheet) or
    // "folder" (then Android's folder picker) — see _handOffExport().
    function startExport(action) {
        _exportAction = action || "save"
        var layerName = exportLayerSelector.currentText
        if (!layerName) { exportStatusLabel.text = qsTr("Please select a layer."); return }
        var layer = qgisProject.mapLayersByName(layerName)[0]
        if (!layer) { exportStatusLabel.text = qsTr("Layer not found."); return }

        var fmt = exportFormatSelector.currentText   // "GPX" | "KML" | "GeoJSON"
        var ext = extForFormat(fmt)
        var rawName = exportFilenameField.text.trim()
        if (!rawName) { exportStatusLabel.text = qsTr("Enter a file name."); return }

        // Save to <project>/GPX/ (GPX) or <project>/KML/ (KML); GeoJSON goes to
        // the project root, which is also the fallback when the sub-folder
        // doesn't exist.
        var projDir      = qgisProject.homePath
        var safeName     = rawName.replace(/[\\/:*?"<>|]/g, "_").replace(/\.(gpx|kml|geojson|json)$/i, "") + ext
        var subDir       = (fmt === "GPX") ? "GPX" : (fmt === "KML") ? "KML" : ""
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
        // exportFeaturesModel contains { fid, wkt, label, checked } for every
        // feature. If everything is checked (or model is empty) → export all;
        // otherwise only the checked feature ids.
        var checkedFids = {}
        var anyUnchecked = false
        for (var mi = 0; mi < exportFeaturesModel.count; mi++) {
            var item = exportFeaturesModel.get(mi)
            if (item.checked) checkedFids[item.fid] = true
            else              anyUnchecked = true
        }
        var useFilter = anyUnchecked && Object.keys(checkedFids).length > 0

        if (anyUnchecked && Object.keys(checkedFids).length === 0) {
            exportStatusLabel.text = qsTr("No features ticked — tick at least one to export.")
            exportProgressBar.visible = false
            return
        }

        // ── Get all features (only reliable path in QField QML) ───────────────
        layer.selectAll()
        var allFeatures = null
        try { allFeatures = layer.selectedFeatures ? layer.selectedFeatures() : null } catch(e) {}
        layer.removeSelection()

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
        } catch (e) {
            exportStatusLabel.text += "\n" + qsTr("Could not open the system dialog: ") + e
            return
        }
        mainWindow.displayToast(qsTr("%1 exported: %2 feature(s)").arg(fmt).arg(exported))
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

    // Build GPX child tags for well-known attribute fields
    function buildAttributeTags(feature, fields, indent) {
        var tagMap = [
            { fields: ["name","label"],                          tag: "name"  },
            { fields: ["desc","description","notes"],            tag: "desc"  },
            { fields: ["cmt","comment","comments"],              tag: "cmt"   },
            { fields: ["sym","symbol"],                          tag: "sym"   },
            { fields: ["type","feature_type"],                   tag: "type"  },
        ]
        var out = ""
        for (var i = 0; i < tagMap.length; i++) {
            var val = findFieldValue(feature, fields, tagMap[i].fields)
            if (val !== null && val !== "") out += indent + "<" + tagMap[i].tag + ">" + escapeXml(val) + "</" + tagMap[i].tag + ">\n"
        }
        return out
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
                    xml += buildAttributeTags(feature, layer.fields, "    ")
                    xml += '  </wpt>\n'
                } else {
                    xml += '  <trk>\n'
                    xml += buildAttributeTags(feature, layer.fields, "    ")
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
                xml += buildKmlNameDesc(feature, layer.fields)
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

    // <name>/<description> from the same candidate fields used for GPX export.
    function buildKmlNameDesc(feature, fields) {
        var out = ""
        var nameVal = findFieldValue(feature, fields, ["name","label"])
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
        return "gpx"
    }

    // Detect the format of pasted/typed text from its content.
    function detectFormatFromContent(text) {
        var t = text.trim()
        if (t.charAt(0) === "{" || t.charAt(0) === "[") return "geojson"
        if (/<kml[\s>]/i.test(t) || t.indexOf("<Placemark") !== -1) return "kml"
        return "gpx"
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
