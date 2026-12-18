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
    property string exportPickerPath:     ""     // path chosen via export file picker (empty = not used)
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

    // ── Last successful export (for "Export to folder…" / "Send…") ───────────
    property string _lastExportedPath: ""

    // GPX tags we know how to detect and map

    Component.onCompleted: {
        iface.addItemToPluginsToolbar(gpxButton)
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

    Dialog {
        id: gpxDialog
        parent: mainWindow.contentItem
        title: qsTr("GPX Appender v0.2.0")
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
                        exportPickerPath = ""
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
                ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
                ScrollBar.vertical.policy:   ScrollBar.AsNeeded

            ColumnLayout {
                id: importContent
                width: importScrollView.width - importScrollView.ScrollBar.vertical.width - 4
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
                                    gpxTextArea.cursorPosition = 0
                                    _importedFormat = detectFormatFromContent(gpxTextArea.text)
                                    onFileLoaded(gpxTextArea.text)
                                    importTabBar.currentIndex = 1  // jump to Content tab
                                }
                            })
                        }
                    }
                    Button {
                        Layout.fillWidth: true
                        text: qsTr("Import")
                        font: Theme.defaultFont
                        enabled: _canImport
                        onClicked: startImport()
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
                    Button {
                        Layout.fillWidth: true
                        text: qsTr("Import")
                        font: Theme.defaultFont
                        enabled: _canImport
                        onClicked: startImport()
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
                    Button {
                        Layout.fillWidth: true
                        text: qsTr("Import")
                        font: Theme.defaultFont
                        enabled: _canImport
                        onClicked: startImport()
                    }
                }   // end Tab 2

            }   // end StackLayout

            }   // end importContent ColumnLayout
            }   // end importScrollView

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
                ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
                ScrollBar.vertical.policy:   ScrollBar.AsNeeded

            ColumnLayout {
                id: exportContent
                width: exportScrollView.width - exportScrollView.ScrollBar.vertical.width - 4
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

                // ── File name → project folder ────────────────────────────────
                Label {
                    text: qsTr("File name  (saved to project folder)")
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
                // ── File picker (optional, works well on Windows/desktop) ────────
                Label {
                    Layout.fillWidth: true
                    text: qsTr("— or choose a specific save location —")
                    font: Theme.tipFont; color: Theme.secondaryTextColor
                    horizontalAlignment: Text.AlignHCenter
                }
                Label {
                    Layout.fillWidth: true
                    font: Theme.tipFont; color: Theme.secondaryTextColor
                    wrapMode: Text.Wrap; opacity: 0.7
                    text: qsTr("Note: locations outside the project folder may not be accessible on all devices.")
                }
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 8
                    Button {
                        text: qsTr("Choose…")
                        font: Theme.defaultFont
                        onClicked: exportSaveDialog.open()
                    }
                    Label {
                        id: exportPathLabel
                        Layout.fillWidth: true
                        text: exportPickerPath !== "" ? exportPickerPath : qsTr("No location chosen")
                        font: Theme.tipFont
                        color: exportPickerPath !== "" ? Theme.mainTextColor : Theme.secondaryTextColor
                        elide: Text.ElideMiddle
                        wrapMode: Text.Wrap
                    }
                    Button {
                        text: qsTr("✕")
                        font: Theme.tipFont
                        visible: exportPickerPath !== ""
                        onClicked: exportPickerPath = ""
                    }
                }
                FileDialog {
                    id: exportSaveDialog
                    title: qsTr("Save file as…")
                    fileMode: FileDialog.SaveFile
                    nameFilters: {
                        var fmt = exportFormatSelector.currentText
                        if (fmt === "KML")     return ["KML files (*.kml)", "All files (*)"]
                        if (fmt === "GeoJSON") return ["GeoJSON files (*.geojson)", "All files (*)"]
                        return ["GPX files (*.gpx)", "All files (*)"]
                    }
                    onAccepted: {
                        var url = exportSaveDialog.selectedFile.toString()
                        exportPickerPath = url.replace(/^file:\/\/\/(?=[a-zA-Z]:)/, "")
                                             .replace(/^file:\/\//, "")
                    }
                }

            }   // end exportContent ColumnLayout
            }   // end exportScrollView

                Button {
                    id: exportButton2
                    Layout.fillWidth: true
                    text: qsTr("Export")
                    font: Theme.defaultFont
                    enabled: exportLayerSelector.currentIndex >= 0
                          && (exportFilenameField.text.trim() !== "" || exportPickerPath !== "")
                    onClicked: startExport()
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

                // ── Hand the exported file to the OS (Android) ────────────────
                // exportDatasetTo opens the native "save to folder" picker
                // (SAF), letting the user copy the file anywhere on the
                // device — including outside the project folder.
                // sendDatasetTo opens the native share sheet (email, Drive,
                // Bluetooth, etc.). Neither is available on desktop, where
                // the file picker above already covers this.
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 8
                    visible: _lastExportedPath !== ""
                          && (platformUtilities.capabilities & (PlatformUtilities.CustomExport | PlatformUtilities.CustomSend))
                    Button {
                        Layout.fillWidth: true
                        text: qsTr("Export to folder…")
                        font: Theme.defaultFont
                        visible: platformUtilities.capabilities & PlatformUtilities.CustomExport
                        onClicked: platformUtilities.exportDatasetTo(_lastExportedPath)
                    }
                    Button {
                        Layout.fillWidth: true
                        text: qsTr("Send…")
                        font: Theme.defaultFont
                        visible: platformUtilities.capabilities & PlatformUtilities.CustomSend
                        onClicked: platformUtilities.sendDatasetTo(_lastExportedPath)
                    }
                }
            }   // end export ColumnLayout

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
    function importAsPoints(layer, content) {
        var pts = []
        if (_importedFormat === "kml") {
            pts = parseKmlPoints(content)
        } else if (_importedFormat === "geojson") {
            pts = parseGeoJsonPoints(parseGeoJson(content))
        } else {
            // Only standalone waypoints become point features; track/route
            // vertices belong to line geometries (see the type guard in
            // startImport and the README's layer-type rules).
            pts = parsePointElements(content, "wpt")
        }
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

        // groups: [{ points: [{lat,lon,ele}], attrs: {name, ...} }]
        var groups = []
        if (_importedFormat === "kml") {
            groups = parseKmlLines(content)
        } else if (_importedFormat === "geojson") {
            groups = parseGeoJsonLines(parseGeoJson(content))
        } else {
            // Each track segment becomes one line carrying its parent <trk>'s
            // tags (name, desc, …), so the Field Map applies to tracks too.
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
        }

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
            exportFeaturesModel.append({ wkt: wkt, label: label, checked: true })
        }
    }

    // Map an export format name to its file extension.
    function extForFormat(fmt) {
        if (fmt === "KML")     return ".kml"
        if (fmt === "GeoJSON") return ".geojson"
        return ".gpx"
    }

    function startExport() {
        var layerName = exportLayerSelector.currentText
        if (!layerName) { exportStatusLabel.text = qsTr("Please select a layer."); return }
        var layer = qgisProject.mapLayersByName(layerName)[0]
        if (!layer) { exportStatusLabel.text = qsTr("Layer not found."); return }

        var fmt = exportFormatSelector.currentText   // "GPX" | "KML" | "GeoJSON"
        var ext = extForFormat(fmt)

        var projDir  = qgisProject.homePath
        var destPath = ""
        var safeName = ""
        var fallbackPath = ""

        if (exportPickerPath !== "") {
            // Specific location chosen via file picker
            destPath = exportPickerPath
            safeName = destPath.replace(/\\/g, "/").split("/").pop()
            if (!safeName) safeName = "export" + ext
            fallbackPath = projDir + "/" + safeName
        } else {
            // Default: save to <project>/GPX/ (GPX) or <project>/KML/ (KML),
            // for backwards compatibility / parity; GeoJSON goes to project root.
            var rawName = exportFilenameField.text.trim()
            if (!rawName) { exportStatusLabel.text = qsTr("Enter a file name or choose a location."); return }
            safeName = rawName.replace(/[\\/:*?"<>|]/g, "_").replace(/\.(gpx|kml|geojson|json)$/i, "") + ext
            var subDir = (fmt === "GPX") ? "GPX" : (fmt === "KML") ? "KML" : ""
            destPath     = subDir !== "" ? (projDir + "/" + subDir + "/" + safeName) : (projDir + "/" + safeName)
            fallbackPath = projDir + "/" + safeName
        }

        exportProgressBar.indeterminate = true
        exportProgressBar.visible = true
        exportButton2.enabled = false
        exportStatusLabel.text = qsTr("Exporting…")
        _lastExportedPath = ""

        var gt    = layer.geometryType ? layer.geometryType() : -1
        var wgs84 = CoordinateReferenceSystemUtils.wgs84Crs()
        var lCrs  = layer.crs

        doExport(layer, gt, lCrs, wgs84, destPath, fallbackPath, fmt)
    }

    function doExport(layer, gt, lCrs, wgs84, destPath, fallbackPath, fmt) {
        // ── Build WKT filter from checklist ───────────────────────────────────
        // exportFeaturesModel contains { wkt, label, checked } for every feature.
        // If everything is checked (or model is empty) → export all.
        // If any box is unchecked → export only checked WKTs.
        var checkedWkts = {}
        var anyUnchecked = false
        for (var mi = 0; mi < exportFeaturesModel.count; mi++) {
            var item = exportFeaturesModel.get(mi)
            if (item.checked) checkedWkts[item.wkt] = true
            else              anyUnchecked = true
        }
        var useFilter = anyUnchecked && Object.keys(checkedWkts).length > 0

        if (anyUnchecked && Object.keys(checkedWkts).length === 0) {
            exportStatusLabel.text = qsTr("No features ticked — tick at least one to export.")
            exportProgressBar.visible = false
            exportButton2.enabled = true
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
            exportButton2.enabled = true
            return
        }

        // ── Filter to ticked features ─────────────────────────────────────────
        var featureList = []
        if (useFilter) {
            for (var fi = 0; fi < allFeatures.length; fi++) {
                var wktF = ""
                try { wktF = allFeatures[fi].geometry.asWkt ? allFeatures[fi].geometry.asWkt() : "" } catch(e) {}
                if (checkedWkts[wktF]) featureList.push(allFeatures[fi])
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
            exportButton2.enabled = true
            return
        }

        // ── Write the file ────────────────────────────────────────────────────
        // Try destPath first (either the picker path or <project>/<Format>/<name>.<ext>).
        // If that fails, try fallbackPath (<project>/<name>.<ext>), which always
        // stays inside the project directory and works on Android.
        var wrote = false
        try { wrote = FileUtils.writeFileContent(destPath, content) } catch(e) {}

        if (wrote) {
            exportStatusLabel.text = qsTr("Exported %1 feature(s) to:\n%2").arg(exported).arg(destPath)
            mainWindow.displayToast(qsTr("%1 exported: %2 feature(s)").arg(fmt).arg(exported))
            _lastExportedPath = destPath
        } else if (fallbackPath && fallbackPath !== destPath) {
            var wroteFallback = false
            try { wroteFallback = FileUtils.writeFileContent(fallbackPath, content) } catch(e) {}
            if (wroteFallback) {
                exportStatusLabel.text = qsTr("Exported %1 feature(s).\nCould not write to chosen location — saved to:\n%2")
                    .arg(exported).arg(fallbackPath)
                mainWindow.displayToast(qsTr("%1 saved to project folder").arg(fmt))
                _lastExportedPath = fallbackPath
            } else {
                exportStatusLabel.text = qsTr("Could not write file.\nCheck the folder exists and is writable.")
            }
        } else {
            exportStatusLabel.text = qsTr("Could not write file.\nCheck the folder exists and is writable.")
        }

        exportProgressBar.indeterminate = false
        exportProgressBar.value = 1
        exportButton2.enabled = true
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
        return qsTr("Found: ") + lines.join("  |  ") + "\n" + qsTr("Press Import when ready.")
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
        return qsTr("Found %1 %2%3.\n").arg(count).arg(kind).arg(kindNote) + qsTr("Press Import when ready.")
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
