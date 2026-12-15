// itera's vLLM toggle, as a DankMaterialShell dank-bar widget.
//
// vLLM runs on demand (modules/nixos/services/ai.nix): one `vllm@<model>` unit at a
// time, never at boot, because it claims most of the GPU. This widget is a thin
// face on the `itera-vllm` helper baked into plugin_settings.json:
//   status            {model, state, port, models, downloads, sizes}
//   search QUERY      {results: [{id, downloads, bytes}]} from Hugging Face
//   download ID       starts vllm-download@ID (root, via the polkit rule)
//   cancel ID         stops it
//   delete ID         stops it (and the server, if serving it) and removes it
//   start ID / stop   drive vllm@ID
// Settings are one-way (store symlink), so every knob is an `itera.ai.vllm.*` option.
import QtQuick
import Quickshell.Io
import qs.Common
import qs.DCommon.Widgets
import qs.Modules.Plugins
import qs.Widgets

PluginComponent {
    id: root

    readonly property string command: pluginData.command ?? ""
    readonly property int port: pluginData.port ?? 8000

    // inactive | pulling | loading | ready | failed | deactivating
    property string vllmState: "inactive"
    property string model: ""
    property var models: []
    // [{id, state: activating|active|failed, bytes}]
    property var downloads: []
    // {id: bytes on disk} for downloaded models.
    property var sizes: ({})
    property string error: ""

    property var results: []
    property bool searching: false
    // Hide models whose weights do not fit the GPU (detected by the helper).
    property bool fitOnly: true
    property double vramBytes: 0
    property double budgetBytes: 0
    property string lastQuery: ""
    property string searchError: ""

    readonly property bool running: ["pulling", "loading", "ready", "deactivating"].indexOf(vllmState) >= 0
    readonly property bool downloading: downloads.some(d => d.state !== "failed")

    readonly property color statusColor: {
        if (error !== "" || vllmState === "failed")
            return Theme.error;
        if (vllmState === "ready")
            return Theme.success;
        if (running || downloading)
            return Theme.warning;
        return Theme.surfaceVariantText;
    }

    readonly property string summary: {
        if (error !== "")
            return error;
        switch (vllmState) {
        case "ready":
            return "Serving " + model + " on 127.0.0.1:" + port;
        case "pulling":
            return "Pulling the vLLM image (first start, ~10 GB)…";
        case "loading":
            return "Loading " + model + "…";
        case "deactivating":
            return "Stopping " + model + "…";
        case "failed":
            return model + " failed — journalctl -u 'vllm@*'";
        }
        return "Stopped";
    }

    function formatBytes(b) {
        if (!b)
            return "";
        return b >= 1e9 ? (b / 1e9).toFixed(1) + " GB" : Math.round(b / 1e6) + " MB";
    }

    function formatCount(n) {
        if (n >= 1e6)
            return (n / 1e6).toFixed(1) + "M";
        if (n >= 1e3)
            return Math.round(n / 1e3) + "k";
        return String(n);
    }

    function downloadOf(id) {
        return downloads.find(d => d.id === id);
    }

    // A refresh asked for mid-run is queued, not dropped, so a click's result
    // never waits a whole poll interval.
    property bool refreshPending: false

    function refresh() {
        if (command === "")
            return;
        if (statusProcess.running)
            refreshPending = true;
        else
            statusProcess.running = true;
    }

    // Read fresh state the moment the popout opens.
    onInteractionActiveChanged: if (interactionActive)
        refresh()

    // One Process per job and per instance (see IteraUpdate.qml: DankBar makes one
    // copy per bar, and the shared Proc helper would collapse them).
    function act(args) {
        if (command === "" || actionProcess.running)
            return;
        actionProcess.command = [command].concat(args);
        actionProcess.running = true;
    }

    function search(query) {
        query = query.trim();
        if (command === "" || query === "" || searchProcess.running)
            return;
        lastQuery = query;
        searching = true;
        searchProcess.command = [command, "search", query].concat(fitOnly ? [] : ["--all"]);
        searchProcess.running = true;
    }

    Process {
        id: statusProcess

        command: [root.command, "status"]
        running: false

        stdout: StdioCollector {
            id: statusOutput
        }

        onExited: exitCode => {
            if (root.refreshPending) {
                root.refreshPending = false;
                Qt.callLater(root.refresh);
            }
            let data = null;
            try {
                data = JSON.parse(statusOutput.text);
            } catch (e) {}
            if (!data) {
                root.error = "itera-vllm status failed (exit " + exitCode + ")";
                return;
            }
            root.error = "";
            root.vllmState = data.state ?? "inactive";
            root.model = data.model ?? "";
            // Assign only on change: a new array rebuilds the Repeater rows,
            // which drops their hover state on every 2 s poll.
            root.setIfChanged("models", data.models ?? []);
            root.setIfChanged("downloads", data.downloads ?? []);
            root.setIfChanged("sizes", data.sizes ?? {});
        }
    }

    Process {
        id: actionProcess

        running: false

        stderr: StdioCollector {
            id: actionError
        }

        onExited: exitCode => {
            if (exitCode !== 0)
                root.error = actionError.text.trim() || ("itera-vllm exited " + exitCode);
            root.refresh();
        }
    }

    Process {
        id: searchProcess

        running: false

        stdout: StdioCollector {
            id: searchOutput
        }

        onExited: exitCode => {
            root.searching = false;
            let data = null;
            try {
                data = JSON.parse(searchOutput.text);
            } catch (e) {}
            root.results = data?.results ?? [];
            if (data) {
                root.vramBytes = data.vramBytes ?? 0;
                root.budgetBytes = data.budgetBytes ?? 0;
            }
            root.searchError = !data ? "Search failed (exit " + exitCode + ")." : root.results.length > 0 ? "" : root.budgetBytes > 0 ? "No vLLM-loadable models fit this GPU. Turn off the filter to see all." : "No vLLM-loadable models found.";
        }
    }

    // Fast while the popout is open or something is changing, slow otherwise.
    Timer {
        interval: (root.interactionActive || root.downloading || ["pulling", "loading", "deactivating"].indexOf(root.vllmState) >= 0) ? 2000 : 15000
        repeat: true
        running: root.command !== ""
        triggeredOnStart: true
        onTriggered: root.refresh()
    }

    readonly property int shownResults: Math.min(results.length, 8)
    readonly property int listRows: Math.max(1, models.length + downloads.length)

    popoutWidth: 460
    popoutHeight: Math.min(760, 274 + listRows * 44 + shownResults * 44 + (searchError !== "" ? 24 : 0))

    horizontalBarPill: Component {
        DIcon {
            name: root.downloading ? "downloading" : "neurology"
            size: root.iconSize
            color: root.statusColor
        }
    }

    verticalBarPill: Component {
        DIcon {
            name: root.downloading ? "downloading" : "neurology"
            size: root.iconSize
            color: root.statusColor
        }
    }

    // One clickable list row: an icon, a title, a right-aligned detail and, when
    // `deletable`, a trash button that needs a second click within 4 s.
    component ModelRow: StyledRect {
        id: rowRect

        property string icon: ""
        property color iconColor: Theme.surfaceText
        property string title: ""
        property string detail: ""
        property bool highlighted: false
        property bool clickable: true
        property bool deletable: false
        // Kept on root by key, not on the row: the rows can be rebuilt between
        // the two clicks.
        property string armKey: title
        readonly property bool armed: root.armedKey !== "" && root.armedKey === armKey
        signal clicked
        signal deleteRequested

        width: parent ? parent.width : 0
        height: 36
        radius: Theme.cornerRadius
        color: (clickable && rowArea.containsMouse) ? Theme.surfaceContainerHighest : Theme.surfaceContainerHigh
        border.color: highlighted ? root.statusColor : "transparent"
        border.width: highlighted ? 1 : 0

        DIcon {
            id: rowIcon

            anchors.left: parent.left
            anchors.leftMargin: Theme.spacingS
            anchors.verticalCenter: parent.verticalCenter
            name: rowRect.icon
            size: Theme.iconSizeSmall
            color: rowRect.iconColor
        }

        DIcon {
            id: trashIcon

            anchors.right: parent.right
            anchors.rightMargin: Theme.spacingS
            anchors.verticalCenter: parent.verticalCenter
            visible: rowRect.deletable
            width: visible ? implicitWidth : 0
            name: "delete"
            size: Theme.iconSizeSmall
            color: (rowRect.armed || trashArea.containsMouse) ? Theme.error : Theme.surfaceVariantText
        }

        StyledText {
            id: rowDetail

            anchors.right: trashIcon.left
            anchors.rightMargin: Theme.spacingS
            anchors.verticalCenter: parent.verticalCenter
            text: rowRect.armed ? "click again to delete" : rowRect.detail
            color: rowRect.armed ? Theme.error : Theme.surfaceVariantText
            font.pixelSize: Theme.fontSizeSmall
        }

        StyledText {
            anchors.left: rowIcon.right
            anchors.right: rowDetail.left
            anchors.margins: Theme.spacingS
            anchors.verticalCenter: parent.verticalCenter
            text: rowRect.title
            color: Theme.surfaceText
            font.pixelSize: Theme.fontSizeSmall
            elide: Text.ElideMiddle
        }

        MouseArea {
            id: rowArea

            anchors.fill: parent
            enabled: rowRect.clickable
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: rowRect.clicked()
        }

        // Declared after rowArea so it sits on top and wins clicks on the icon.
        MouseArea {
            id: trashArea

            anchors.fill: trashIcon
            anchors.margins: -Theme.spacingXS
            enabled: rowRect.deletable
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: {
                if (rowRect.armed) {
                    root.armedKey = "";
                    rowRect.deleteRequested();
                } else {
                    root.armedKey = rowRect.armKey;
                }
            }
        }
    }

    // Which row's trash button is waiting for its confirming click; clears after 4 s.
    property string armedKey: ""

    Timer {
        running: root.armedKey !== ""
        interval: 4000
        onTriggered: root.armedKey = ""
    }

    function setIfChanged(name, value) {
        if (JSON.stringify(root[name]) !== JSON.stringify(value))
            root[name] = value;
    }

    popoutContent: Component {
        FocusScope {
            width: parent ? parent.width : 0
            implicitHeight: mainContent.implicitHeight

            PopoutComponent {
                id: mainContent

                width: parent.width
                headerText: "vLLM"
                detailsText: root.summary
                showCloseButton: false

                headerActions: Component {
                    Rectangle {
                        width: 32
                        height: 32
                        radius: 16
                        visible: root.running || root.vllmState === "failed"
                        color: stopArea.containsMouse ? Theme.surfaceContainerHigh : "transparent"
                        anchors.verticalCenter: parent.verticalCenter

                        DIcon {
                            anchors.centerIn: parent
                            name: "stop_circle"
                            size: Theme.iconSizeSmall
                            color: Theme.error
                        }

                        MouseArea {
                            id: stopArea

                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: root.act(["stop"])
                        }
                    }
                }

                Column {
                    width: parent.width
                    spacing: Theme.spacingS

                    // ── Local models: in progress downloads, then everything runnable.
                    StyledText {
                        width: parent.width
                        visible: root.models.length === 0 && root.downloads.length === 0
                        text: "No models yet. Search Hugging Face below and download one."
                        color: Theme.surfaceVariantText
                        font.pixelSize: Theme.fontSizeSmall
                        wrapMode: Text.WordWrap
                    }

                    Repeater {
                        model: root.downloads

                        ModelRow {
                            readonly property bool failed: modelData.state === "failed"

                            icon: failed ? "error" : "downloading"
                            iconColor: failed ? Theme.error : Theme.warning
                            title: modelData.id
                            detail: failed ? "download failed · retry" : (root.formatBytes(modelData.bytes) || "starting…") + " · cancel"
                            // Click to retry a failed download, or cancel a running one.
                            onClicked: root.act([failed ? "download" : "cancel", modelData.id])
                            deletable: failed
                            onDeleteRequested: root.act(["delete", modelData.id])
                        }
                    }

                    Repeater {
                        model: root.models

                        ModelRow {
                            readonly property bool current: modelData === root.model && root.vllmState !== "inactive"

                            icon: current ? "stop" : "play_arrow"
                            iconColor: current ? root.statusColor : Theme.surfaceText
                            title: modelData
                            highlighted: current
                            // Click the running model to stop it, any other to switch.
                            onClicked: root.act(current ? ["stop"] : ["start", modelData])
                            detail: root.formatBytes(root.sizes[modelData] ?? 0)
                            deletable: true
                            onDeleteRequested: root.act(["delete", modelData])
                        }
                    }

                    // ── Hugging Face search.
                    DTextField {
                        id: searchField

                        width: parent.width
                        placeholderText: "Search Hugging Face (e.g. qwen3 awq)"
                        onAccepted: root.search(text)
                    }

                    ModelRow {
                        icon: root.fitOnly ? "check_box" : "check_box_outline_blank"
                        iconColor: root.fitOnly ? Theme.primary : Theme.surfaceVariantText
                        title: "Only models that fit this GPU"
                        // GiB, as nvidia-smi reports it; the cap is 80% of it.
                        detail: root.vramBytes > 0 ? Math.round(root.vramBytes / 1073741824) + " GB" : ""
                        onClicked: {
                            root.fitOnly = !root.fitOnly;
                            if (root.lastQuery !== "")
                                root.search(root.lastQuery);
                        }
                    }

                    StyledText {
                        width: parent.width
                        visible: root.searching || root.searchError !== ""
                        text: root.searching ? "Searching…" : root.searchError
                        color: Theme.surfaceVariantText
                        font.pixelSize: Theme.fontSizeSmall
                    }

                    Repeater {
                        model: root.results.slice(0, 8)

                        ModelRow {
                            readonly property var dl: root.downloadOf(modelData.id)
                            readonly property bool have: root.models.indexOf(modelData.id) >= 0

                            icon: have ? "check" : (dl ? "downloading" : "download")
                            iconColor: have ? Theme.success : (dl ? Theme.warning : Theme.surfaceText)
                            title: modelData.id
                            detail: [root.formatBytes(modelData.bytes), "↓" + root.formatCount(modelData.downloads)].filter(s => s !== "").join(" · ")
                            clickable: !have && !dl
                            onClicked: root.act(["download", modelData.id])
                        }
                    }
                }
            }
        }
    }
}
