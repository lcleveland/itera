// itera's vLLM toggle, as a DankMaterialShell dank-bar widget.
//
// vLLM runs on demand (modules/nixos/services/ai.nix): one `vllm@<model>` unit at a
// time, never at boot, because it claims most of the GPU. This widget is a thin
// face on the `itera-vllm` helper baked into plugin_settings.json: `status` prints
// one JSON object ({model, state, port, models}), `start ID` / `stop` drive the
// unit through a polkit rule. Settings are one-way (store symlink), so every knob
// is an `itera.ai.vllm.*` option.
import QtQuick
import Quickshell.Io
import qs.Common
import qs.Modules.Plugins
import qs.Widgets

PluginComponent {
    id: root

    readonly property string command: pluginData.command ?? ""
    readonly property int port: pluginData.port ?? 8000

    // inactive | loading | ready | failed | deactivating
    property string vllmState: "inactive"
    property string model: ""
    property var models: []
    property string error: ""

    readonly property bool running: vllmState === "loading" || vllmState === "ready" || vllmState === "deactivating"

    readonly property color statusColor: {
        if (error !== "" || vllmState === "failed")
            return Theme.error;
        if (vllmState === "ready")
            return Theme.success;
        if (running)
            return Theme.warning;
        return Theme.surfaceVariantText;
    }

    readonly property string summary: {
        if (error !== "")
            return error;
        switch (vllmState) {
        case "ready":
            return "Serving " + model + " on 127.0.0.1:" + port;
        case "loading":
            return "Loading " + model + "… (first start downloads it)";
        case "deactivating":
            return "Stopping " + model + "…";
        case "failed":
            return model + " failed — journalctl -u 'vllm@*'";
        }
        return "Stopped";
    }

    function refresh() {
        if (command !== "" && !statusProcess.running)
            statusProcess.running = true;
    }

    // Start or stop, then re-read status. One Process per instance (see
    // IteraUpdate.qml: DankBar makes one copy per bar).
    function act(args) {
        if (command === "" || actionProcess.running)
            return;
        actionProcess.command = [command].concat(args);
        actionProcess.running = true;
    }

    Process {
        id: statusProcess

        command: [root.command, "status"]
        running: false

        stdout: StdioCollector {
            id: statusOutput
        }

        onExited: exitCode => {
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
            root.models = data.models ?? [];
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

    // Fast while something is starting, slow otherwise.
    Timer {
        interval: root.vllmState === "loading" || root.vllmState === "deactivating" ? 3000 : 15000
        repeat: true
        running: root.command !== ""
        triggeredOnStart: true
        onTriggered: root.refresh()
    }

    popoutWidth: 420
    popoutHeight: Math.min(560, 170 + Math.max(1, root.models.length) * 44)

    horizontalBarPill: Component {
        DankIcon {
            name: "neurology"
            size: root.iconSize
            color: root.statusColor
        }
    }

    verticalBarPill: Component {
        DankIcon {
            name: "neurology"
            size: root.iconSize
            color: root.statusColor
        }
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

                        DankIcon {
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

                    StyledText {
                        width: parent.width
                        visible: root.models.length === 0
                        text: "No models. Add Hugging Face ids to itera.ai.vllm.models."
                        color: Theme.surfaceVariantText
                        font.pixelSize: Theme.fontSizeSmall
                        wrapMode: Text.WordWrap
                    }

                    Repeater {
                        model: root.models

                        StyledRect {
                            id: row

                            readonly property bool current: modelData === root.model && root.vllmState !== "inactive"

                            width: parent.width
                            height: 36
                            radius: Theme.cornerRadius
                            color: rowArea.containsMouse ? Theme.surfaceContainerHighest : Theme.surfaceContainerHigh
                            border.color: current ? root.statusColor : "transparent"
                            border.width: current ? 1 : 0

                            DankIcon {
                                id: rowIcon

                                anchors.left: parent.left
                                anchors.leftMargin: Theme.spacingS
                                anchors.verticalCenter: parent.verticalCenter
                                name: row.current ? "stop" : "play_arrow"
                                size: Theme.iconSizeSmall
                                color: row.current ? root.statusColor : Theme.surfaceText
                            }

                            StyledText {
                                anchors.left: rowIcon.right
                                anchors.right: parent.right
                                anchors.margins: Theme.spacingS
                                anchors.verticalCenter: parent.verticalCenter
                                text: modelData
                                color: Theme.surfaceText
                                font.pixelSize: Theme.fontSizeSmall
                                elide: Text.ElideMiddle
                            }

                            // Click the running model to stop it, any other to switch.
                            MouseArea {
                                id: rowArea

                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: root.act(row.current ? ["stop"] : ["start", modelData])
                            }
                        }
                    }
                }
            }
        }
    }
}
