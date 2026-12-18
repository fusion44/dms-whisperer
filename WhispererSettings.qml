import QtQuick
import QtQuick.Templates as T
import Quickshell
import Quickshell.Io
import qs.Common
import qs.DCommon.Widgets
import qs.Services
import qs.Modules.Plugins
import "scripts/parakeet.js" as Parakeet

PluginSettings {
    id: settingsRoot
    pluginId: "whisperer"

    readonly property string home: Quickshell.env("HOME")
    readonly property string modelsDir: home + "/.local/share/whisperer/models"
    readonly property string hfBase: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/"
    readonly property string parakeetClientScript: decodeURIComponent(
        Qt.resolvedUrl("scripts/sherpa-ws-client.py").toString().replace(/^file:\/\//, ""))

    readonly property var catalog: [
        { name: "tiny.en", desc: "Fastest, lower accuracy", mb: 75, bytes: 77704715 },
        { name: "base.en", desc: "Good balance (default)", mb: 142, bytes: 147964211 },
        { name: "small.en", desc: "More accurate, ~3x slower", mb: 466, bytes: 487614201 },
        { name: "small", desc: "Multilingual — pair with Auto-detect", mb: 466, bytes: 487601967 },
        { name: "medium.en", desc: "Most accurate, slow on this CPU", mb: 1500, bytes: 1533774781 }
    ]

    // Local transcription backends. Descriptions surface the trade-off; the
    // picker only offers the ones actually installed (detectBackends below).
    readonly property var backendMeta: ({
        "whisper.cpp":    { desc: "Local C++ engine. GPU via Vulkan/CUDA if your build supports it, otherwise CPU. Uses the downloadable models below." },
        "faster-whisper": { desc: "CTranslate2 reimplementation — the fastest option on CPU (int8). Needs the whisper-ctranslate2 command." },
        "whisper-server": { desc: "A running whisper-server keeps the model loaded in RAM, so every dictation skips the model-load delay. Threads and GPU are fixed when the server starts; models hot-swap from the list below. See the README for setup." },
        "parakeet":       { desc: "NVIDIA Parakeet TDT 0.6B via sherpa-onnx — int8 CPU inference (AVX2/AVX512), auto-detects 25 European languages. Needs sherpa-onnx-offline on PATH; download the model below." },
        "parakeet-server": { desc: "A running sherpa-onnx offline WebSocket server keeps Parakeet resident, skipping the ~2 s model load per dictation. Needs python3; see the README for the server command." }
    })
    readonly property var backendOrder: ["whisper.cpp", "faster-whisper", "whisper-server", "parakeet", "parakeet-server"]

    // Which backends are available, and where they resolved (a binary path, or
    // the probed URL for whisper-server). Reactive: the detection list and the
    // picker rebuild when these change. whisper.cpp counts as present if any of
    // its binary names resolve; its model files are handled separately below.
    property var backendAvail: ({ "whisper.cpp": false, "faster-whisper": false, "whisper-server": false, "parakeet": false, "parakeet-server": false })
    property var backendPath: ({ "whisper.cpp": "", "faster-whisper": "", "whisper-server": "", "parakeet": "", "parakeet-server": "" })

    // The live backend selection, mirrored from the saved value so the
    // per-backend model UI (the whisper.cpp file manager vs the CLI name
    // picker) can show/hide reactively.
    property string currentBackend: "whisper.cpp"

    // Live mirrors of the language / translate-to-English settings, resynced via
    // onPluginDataChanged, so the English-only-model warning can react without
    // each SelectionSetting/ToggleSetting exposing its value.
    property string curLanguage: "en"
    property bool curTranslate: false

    function loadModelWarningState() {
        curLanguage = PluginService.loadPluginData(pluginId, "language", "en")
        curTranslate = PluginService.loadPluginData(pluginId, "translateToEnglish", false)
    }

    // The local model selected for the active backend, and whether it's an
    // English-only (.en) build. Those can't transcribe non-English audio or run
    // the translate task — the most common footgun — so we warn on the combo.
    // whisper-server shares modelPath with whisper.cpp (selecting a model
    // hot-swaps the server to it), so the same warning applies.
    readonly property string selectedLocalModel: currentBackend === "faster-whisper"
        ? fwSelected
        : (currentBackend === "parakeet" || currentBackend === "parakeet-server")
          ? pkSelected
          : activeModelPath.split("/").pop().replace("ggml-", "").replace(".bin", "")
    readonly property bool englishOnlyMismatch:
        selectedLocalModel.endsWith(".en") && (curLanguage !== "en" || curTranslate)
    readonly property bool parakeetSelected: currentBackend === "parakeet" || currentBackend === "parakeet-server"

    // Hardware thread count, so the CPU-threads slider can't be pushed past what
    // the machine actually has. Falls back to 4 if nproc is unavailable.
    property int cpuThreads: 4
    function detectCpuThreads() {
        Proc.runCommand("whisperer.settings.nproc",
                        ["sh", "-c", "nproc 2>/dev/null || echo 4"],
                        (out, code) => {
                            const n = parseInt((out || "").trim(), 10)
                            if (!isNaN(n) && n > 0)
                                cpuThreads = n
                        })
    }

    // Whether the resolved whisper-cli was built with a GPU backend. A CPU-only
    // build ignores GPU flags entirely, so the "Use GPU" toggle only makes sense
    // when a Vulkan/CUDA/HIP/SYCL backend is linked into the binary. Detected via
    // ldd's (transitive) dependency list — the one signal that's specific to this
    // binary rather than to whatever else shares its lib directory.
    property bool whisperGpuCapable: false
    function detectWhisperGpu() {
        Proc.runCommand("whisperer.settings.gpucap",
                        ["sh", "-c",
                         "b=$(command -v whisper-cli || command -v whisper-cpp || command -v whisper.cpp); "
                         + "[ -z \"$b\" ] && { echo no; exit 0; }; "
                         + "ldd \"$(readlink -f \"$b\")\" 2>/dev/null "
                         + "| grep -qiE 'libggml-(vulkan|cuda|hip|rocm|sycl)|libvulkan|libcudart|libcuda\\.|libamdhip' "
                         + "&& echo yes || echo no"],
                        (out, code) => {
                            whisperGpuCapable = (out || "").trim() === "yes"
                        })
    }

    // Resolve each backend's binary (or probe the server's /health URL) and
    // remember where it landed, so the detection list can show exactly what was
    // found and the picker can offer only what's installed. Emits one
    // "<key>=<path>" line per backend present. The URL is passed as a positional
    // arg, never spliced into the script, so any stored value is probe-safe.
    function detectBackends() {
        const url = PluginService.loadPluginData(pluginId, "serverUrl", "http://127.0.0.1:8910")
        const pkUrl = PluginService.loadPluginData(pluginId, "parakeetServerUrl", "ws://127.0.0.1:6006")
        Proc.runCommand("whisperer.settings.detectBackends",
                        ["sh", "-c",
                         "p=$(command -v whisper-cli || command -v whisper-cpp || command -v whisper.cpp); [ -n \"$p\" ] && echo \"cpp=$p\"; "
                         + "p=$(command -v whisper-ctranslate2); [ -n \"$p\" ] && echo \"fw=$p\"; "
                         + "p=$(command -v sherpa-onnx-offline); [ -n \"$p\" ] && echo \"pk=$p\"; "
                         + "curl -sf --max-time 2 -o /dev/null \"$1/health\" && echo \"srv=$1\"; "
                         + "python3 \"$2\" --probe \"$3\" >/dev/null 2>&1 && echo \"pks=$3\"; true",
                         "sh", url, settingsRoot.parakeetClientScript, pkUrl],
                        (out, code) => {
                            const keyMap = { "cpp": "whisper.cpp", "fw": "faster-whisper", "srv": "whisper-server", "pk": "parakeet", "pks": "parakeet-server" }
                            const paths = { "whisper.cpp": "", "faster-whisper": "", "whisper-server": "", "parakeet": "", "parakeet-server": "" }
                            for (const line of (out || "").split("\n")) {
                                const i = line.indexOf("=")
                                if (i === -1)
                                    continue
                                const k = keyMap[line.slice(0, i)]
                                if (k)
                                    paths[k] = line.slice(i + 1).trim()
                            }
                            backendPath = paths
                            backendAvail = {
                                "whisper.cpp": paths["whisper.cpp"].length > 0,
                                "faster-whisper": paths["faster-whisper"].length > 0,
                                "whisper-server": paths["whisper-server"].length > 0,
                                "parakeet": paths["parakeet"].length > 0,
                                "parakeet-server": paths["parakeet-server"].length > 0
                            }
                        })
    }

    // Audio-capable OpenRouter models for the AI-transcription dropdown,
    // fetched live from the catalog; static fallback if the fetch fails
    readonly property var aiModelFallback: [
        { label: "Google: Gemini 3.5 Flash", value: "google/gemini-3.5-flash" },
        { label: "Google: Gemini 2.5 Flash", value: "google/gemini-2.5-flash" },
        { label: "Google: Gemini 2.5 Pro", value: "google/gemini-2.5-pro" },
        { label: "OpenAI: GPT Audio", value: "openai/gpt-audio" },
        { label: "OpenAI: GPT Audio Mini", value: "openai/gpt-audio-mini" },
        { label: "Mistral: Voxtral Small 24B", value: "mistralai/voxtral-small-24b-2507" }
    ]
    property var aiModelOptions: aiModelFallback
    property bool aiModelsLive: false

    // Gemini API models (Google tab); the list endpoint needs the API key,
    // so this only goes live once one is configured
    readonly property var googleModelFallback: [
        { label: "gemini-2.5-flash", value: "gemini-2.5-flash" },
        { label: "gemini-2.5-flash-lite", value: "gemini-2.5-flash-lite" },
        { label: "gemini-2.5-pro", value: "gemini-2.5-pro" }
    ]
    property var googleModelOptions: googleModelFallback
    property bool googleModelsLive: false

    // Same display name can appear for several catalog entries (e.g. preview
    // revisions); append the model id so every row is tellable apart
    function disambiguate(models) {
        const counts = {}
        for (const m of models)
            counts[m.label] = (counts[m.label] || 0) + 1
        return models.map(m => counts[m.label] > 1
                          ? { label: m.label + " · " + m.value, value: m.value }
                          : m)
    }

    // Secret string setting: a saved value is masked with bullets and is
    // never readable from the settings page (no reveal toggle). Mirrors
    // StringSetting's self-loading pattern so it works nested inside tab
    // columns without relying on PluginSettings' direct-child load walk.
    component SecretSetting: Column {
        id: secret

        required property string settingKey
        required property string label
        property string description: ""
        property string placeholder: ""
        property string defaultValue: ""
        property string value: defaultValue

        width: parent.width
        spacing: Theme.spacingS

        property bool isInitialized: false

        function findSettings() {
            let item = parent
            while (item) {
                if (item.saveValue !== undefined && item.loadValue !== undefined)
                    return item
                item = item.parent
            }
            return null
        }

        // Keys live in the login keyring (gnome-keyring), not the settings JSON.
        // The real value is loaded back masked so the bullet count reflects the
        // stored key and blanking the field still clears it.
        function loadValue() {
            Proc.runCommand("whisperer.key.show." + settingKey,
                            ["secret-tool", "lookup", "service", "whisperer", "key", settingKey],
                            (out, code) => {
                                if (textField.activeFocus && isInitialized)
                                    return
                                let loaded = code === 0 ? out.replace(/\n+$/, "") : ""
                                if (loaded.length === 0) {
                                    // Pre-migration fallback: an older build may
                                    // still hold the key in plaintext JSON until
                                    // the widget migrates it to the keyring.
                                    const settings = findSettings()
                                    if (settings)
                                        loaded = settings.loadValue(settingKey, defaultValue)
                                }
                                value = loaded
                                textField.text = loaded
                                isInitialized = true
                            })
        }

        function commit() {
            if (!isInitialized)
                return
            if (textField.text === value)
                return
            value = textField.text
            const settings = findSettings()
            if (value.length > 0) {
                // Store into the keyring (secret via env, never argv). On success
                // purge any plaintext JSON copy and flip the "<key>Set" flag —
                // that flag change is what notifies the widget to reload.
                const p = Qt.createQmlObject('import Quickshell.Io; Process { running: false }', secret)
                p.environment = ({ "PW_SECRET": value })
                p.command = ["sh", "-c",
                             "printf %s \"$PW_SECRET\" | secret-tool store --label=\"Whisperer API key\" service \"$1\" key \"$2\"",
                             "sh", "whisperer", settingKey]
                p.exited.connect(code => {
                    if (code === 0 && settings) {
                        settings.saveValue(settingKey, "")
                        settings.saveValue(settingKey + "Set", true)
                    }
                    p.destroy()
                })
                p.running = true
            } else {
                // Cleared: drop it from the keyring and record "not set".
                Proc.runCommand("whisperer.key.clear." + settingKey,
                                ["secret-tool", "clear", "service", "whisperer", "key", settingKey],
                                (out, code) => {})
                if (settings) {
                    settings.saveValue(settingKey, "")
                    settings.saveValue(settingKey + "Set", false)
                }
            }
        }

        Component.onCompleted: Qt.callLater(loadValue)

        StyledText {
            text: secret.label
            font.pixelSize: Theme.fontSizeMedium
            font.weight: Font.Medium
            color: Theme.surfaceText
        }

        StyledText {
            text: secret.description
            font.pixelSize: Theme.fontSizeSmall
            color: Theme.surfaceVariantText
            width: parent.width
            wrapMode: Text.WordWrap
            visible: secret.description !== ""
        }

        DTextField {
            id: textField
            width: parent.width
            placeholderText: secret.placeholder
            echoMode: TextInput.Password
            showPasswordToggle: false
            onEditingFinished: secret.commit()
            onActiveFocusChanged: if (!activeFocus) secret.commit()
        }
    }

    // Read-only summary of which local engines are installed, shown at the top
    // of the Transcription card. Reads the paths resolved by detectBackends()
    // and offers a manual re-scan; the picker below offers whatever's found
    // here. whisper.cpp's own binary is detected and persisted by the plugin,
    // so there's nothing to configure — this is purely informational.
    component BackendDetection: Column {
        width: parent.width
        spacing: Theme.spacingS

        Item {
            width: parent.width
            height: Math.max(detectTitle.implicitHeight, 32)

            StyledText {
                id: detectTitle
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                text: "Detected engines"
                font.pixelSize: Theme.fontSizeMedium
                font.weight: Font.Medium
                color: Theme.surfaceText
            }

            DActionButton {
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                iconName: "refresh"
                tooltipText: "Scan again"
                buttonSize: 32
                onClicked: settingsRoot.detectBackends()
            }
        }

        StyledText {
            width: parent.width
            text: "Engines are available when found on DMS’s PATH or reachable at the configured server URL."
            font.pixelSize: Theme.fontSizeSmall
            color: Theme.surfaceVariantText
            wrapMode: Text.WordWrap
        }

        Repeater {
            model: settingsRoot.backendOrder

            StyledRect {
                id: engineRow
                required property string modelData
                readonly property bool found: settingsRoot.backendAvail[modelData] === true
                readonly property string resolvedPath: settingsRoot.backendPath[modelData] || ""

                width: parent.width
                height: engineText.implicitHeight + Theme.spacingM * 2
                radius: Theme.cornerRadius
                color: Theme.surfaceContainerHighest

                DIcon {
                    id: engineIcon
                    anchors.left: parent.left
                    anchors.leftMargin: Theme.spacingM
                    anchors.verticalCenter: parent.verticalCenter
                    name: engineRow.found ? "check_circle" : "cancel"
                    size: Theme.iconSize - 4
                    color: engineRow.found ? Theme.primary : Theme.surfaceVariantText
                }

                Column {
                    id: engineText
                    anchors.left: engineIcon.right
                    anchors.leftMargin: Theme.spacingS
                    anchors.right: parent.right
                    anchors.rightMargin: Theme.spacingM
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: 1

                    StyledText {
                        width: parent.width
                        text: engineRow.modelData
                        font.pixelSize: Theme.fontSizeMedium
                        color: Theme.surfaceText
                    }

                    StyledText {
                        width: parent.width
                        text: engineRow.found ? engineRow.resolvedPath
                              : (engineRow.modelData === "whisper-server"
                                 || engineRow.modelData === "parakeet-server") ? "not running"
                              : "not installed"
                        font.pixelSize: Theme.fontSizeSmall
                        color: Theme.surfaceVariantText
                        elide: Text.ElideMiddle
                    }
                }
            }
        }
    }

    // whisper.cpp's downloadable model manager: pick, download, or delete the
    // ggml model files. Only meaningful for the whisper.cpp backend (the CLI
    // backends fetch their own models by name), so the Transcription card shows
    // it only when whisper.cpp is the selected backend.
    component WhisperCppModels: Column {
        width: parent.width
        spacing: Theme.spacingS

        StyledText {
            text: "Model"
            font.pixelSize: Theme.fontSizeMedium
            font.weight: Font.Medium
            color: Theme.surfaceText
        }

        StyledText {
            width: parent.width
            text: settingsRoot.currentBackend === "whisper-server"
                  ? "Download a model, then click it to load it into the running server. To keep it after a restart, update the model in your server's own launch command or service."
                  : "Download a model, then click it to make it active."
            font.pixelSize: Theme.fontSizeSmall
            color: Theme.surfaceVariantText
            wrapMode: Text.WordWrap
        }

            Rectangle {
            visible: settingsRoot.downloadError.length > 0
            width: parent.width
            implicitHeight: downloadErrorRow.implicitHeight + Theme.spacingM
            radius: Theme.cornerRadius
            color: Qt.alpha(Theme.error, 0.12)
            border.width: 1
            border.color: Qt.alpha(Theme.error, 0.45)

            Row {
                id: downloadErrorRow
                anchors.fill: parent
                anchors.margins: Theme.spacingS
                spacing: Theme.spacingS

                DIcon {
                    name: "error_outline"
                    size: Theme.iconSize - 4
                    color: Theme.error
                    anchors.verticalCenter: parent.verticalCenter
                }

                StyledText {
                    width: parent.width - (Theme.iconSize - 4) - 28 - Theme.spacingS * 2
                    text: settingsRoot.downloadError
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.error
                    wrapMode: Text.WordWrap
                    anchors.verticalCenter: parent.verticalCenter
                }

                DActionButton {
                    iconName: "close"
                    tooltipText: "Dismiss"
                    buttonSize: 28
                    anchors.verticalCenter: parent.verticalCenter
                    onClicked: settingsRoot.downloadError = ""
                }
            }
        }

        Repeater {
            model: settingsRoot.catalog

            Rectangle {
                id: modelRow
                required property var modelData

                readonly property bool installed: settingsRoot.isInstalled(modelData.name)
                readonly property bool downloading: settingsRoot.isDownloading(modelData.name)
                readonly property bool active: settingsRoot.modelFullPath(modelData.name) === settingsRoot.activeModelPath
                readonly property int percent: settingsRoot.shownPercent(modelData.name)

                width: parent.width
                height: downloading ? 74 : 60
                radius: Theme.cornerRadius
                color: active ? Qt.alpha(Theme.primary, 0.12) : Theme.surfaceContainerHigh
                border.width: active ? 1 : 0
                border.color: Qt.alpha(Theme.primary, 0.5)

                Behavior on height {
                    NumberAnimation { duration: 150; easing.type: Easing.OutCubic }
                }

                Row {
                    anchors.left: parent.left
                    anchors.leftMargin: Theme.spacingM
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.verticalCenterOffset: modelRow.downloading ? -7 : 0
                    spacing: Theme.spacingM

                    DIcon {
                        name: modelRow.downloading ? "downloading" : (modelRow.active ? "radio_button_checked" : (modelRow.installed ? "radio_button_unchecked" : "cloud_download"))
                        size: Theme.iconSize
                        color: (modelRow.active || modelRow.downloading) ? Theme.primary : Theme.surfaceVariantText
                        anchors.verticalCenter: parent.verticalCenter
                    }

                    Column {
                        spacing: 2
                        anchors.verticalCenter: parent.verticalCenter

                        StyledText {
                            text: modelRow.modelData.name + "  ·  " + modelRow.modelData.mb + " MB"
                            font.pixelSize: Theme.fontSizeMedium
                            font.weight: modelRow.active ? Font.Medium : Font.Normal
                            color: Theme.surfaceText
                        }

                        StyledText {
                            text: modelRow.downloading
                                  ? "Downloading… " + modelRow.percent + "% of " + modelRow.modelData.mb + " MB"
                                  : modelRow.modelData.desc
                            font.pixelSize: Theme.fontSizeSmall
                            color: modelRow.downloading ? Theme.primary : Theme.surfaceVariantText
                        }
                    }
                }

                // Download progress bar
                Rectangle {
                    visible: modelRow.downloading
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.bottom: parent.bottom
                    anchors.leftMargin: Theme.spacingM
                    anchors.rightMargin: Theme.spacingM
                    anchors.bottomMargin: 8
                    height: 5
                    radius: 2.5
                    color: Qt.alpha(Theme.primary, 0.2)

                    Rectangle {
                        width: parent.width * modelRow.percent / 100
                        height: parent.height
                        radius: parent.radius
                        color: Theme.primary

                        Behavior on width {
                            NumberAnimation { duration: 400; easing.type: Easing.OutQuad }
                        }
                    }
                }

                MouseArea {
                    anchors.fill: parent
                    enabled: modelRow.installed && !modelRow.active
                    cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
                    onClicked: settingsRoot.selectModel(modelRow.modelData)
                }

                Row {
                    anchors.right: parent.right
                    anchors.rightMargin: Theme.spacingS
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.verticalCenterOffset: modelRow.downloading ? -7 : 0
                    spacing: Theme.spacingXS

                    DActionButton {
                        visible: !modelRow.installed && !modelRow.downloading
                        iconName: "download"
                        tooltipText: "Download"
                        buttonSize: 34
                        anchors.verticalCenter: parent.verticalCenter
                        onClicked: settingsRoot.downloadModel(modelRow.modelData)
                    }

                    DActionButton {
                        visible: modelRow.downloading
                        iconName: "close"
                        tooltipText: "Cancel download"
                        buttonSize: 34
                        anchors.verticalCenter: parent.verticalCenter
                        onClicked: settingsRoot.cancelDownload(modelRow.modelData)
                    }

                    DActionButton {
                        visible: modelRow.installed && !modelRow.active
                        iconName: "delete"
                        tooltipText: "Delete model file"
                        iconColor: Theme.error
                        buttonSize: 34
                        anchors.verticalCenter: parent.verticalCenter
                        onClicked: settingsRoot.deleteModel(modelRow.modelData)
                    }
                }
            }
        }
    }

    // faster-whisper's model manager, mirroring WhisperCppModels: shows which
    // models are cached locally, downloads/deletes them, and selects the active
    // one (saved to ctModel). Shown only for the faster-whisper backend.
    component FasterWhisperModels: Column {
        width: parent.width
        spacing: Theme.spacingS

        function loadValue() {
            settingsRoot.fwRefresh()
        }
        Component.onCompleted: loadValue()

        StyledText {
            text: "Model"
            font.pixelSize: Theme.fontSizeMedium
            font.weight: Font.Medium
            color: Theme.surfaceText
        }

        StyledText {
            width: parent.width
            text: "Download a model, then click it to make it active. Stored under ~/.local/share/whisperer/faster-whisper. If you skip this, the tool fetches your selected model into its own cache on first use."
            font.pixelSize: Theme.fontSizeSmall
            color: Theme.surfaceVariantText
            wrapMode: Text.WordWrap
        }

        Rectangle {
            visible: settingsRoot.downloadError.length > 0
            width: parent.width
            implicitHeight: errorRow.implicitHeight + Theme.spacingM
            radius: Theme.cornerRadius
            color: Qt.alpha(Theme.error, 0.12)
            border.width: 1
            border.color: Qt.alpha(Theme.error, 0.45)

            Row {
                id: errorRow
                anchors.fill: parent
                anchors.margins: Theme.spacingS
                spacing: Theme.spacingS

                DIcon {
                    name: "error_outline"
                    size: Theme.iconSizeSmall
                    color: Theme.error
                    anchors.verticalCenter: parent.verticalCenter
                }

                StyledText {
                    width: parent.width - Theme.iconSizeSmall - 28 - Theme.spacingS * 2
                    text: settingsRoot.downloadError
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.error
                    wrapMode: Text.WordWrap
                    anchors.verticalCenter: parent.verticalCenter
                }

                DActionButton {
                    iconName: "close"
                    tooltipText: "Dismiss"
                    buttonSize: 28
                    anchors.verticalCenter: parent.verticalCenter
                    onClicked: settingsRoot.downloadError = ""
                }
            }
        }

        Repeater {
            model: settingsRoot.fwCatalog

            Rectangle {
                id: fwRow
                required property var modelData

                readonly property bool installed: settingsRoot.fwIsInstalled(modelData.name)
                readonly property bool downloading: settingsRoot.fwIsDownloading(modelData.name)
                readonly property bool active: settingsRoot.fwSelected === modelData.name
                readonly property int percent: settingsRoot.fwShownPercent(modelData.name)

                width: parent.width
                height: downloading ? 74 : 60
                radius: Theme.cornerRadius
                color: active ? Qt.alpha(Theme.primary, 0.12) : Theme.surfaceContainerHigh
                border.width: active ? 1 : 0
                border.color: Qt.alpha(Theme.primary, 0.5)

                Behavior on height {
                    NumberAnimation { duration: 150; easing.type: Easing.OutCubic }
                }

                Row {
                    anchors.left: parent.left
                    anchors.leftMargin: Theme.spacingM
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.verticalCenterOffset: fwRow.downloading ? -7 : 0
                    spacing: Theme.spacingM

                    DIcon {
                        name: fwRow.downloading ? "downloading" : (fwRow.active ? "radio_button_checked" : (fwRow.installed ? "radio_button_unchecked" : "cloud_download"))
                        size: Theme.iconSize
                        color: (fwRow.active || fwRow.downloading) ? Theme.primary : Theme.surfaceVariantText
                        anchors.verticalCenter: parent.verticalCenter
                    }

                    Column {
                        spacing: 2
                        anchors.verticalCenter: parent.verticalCenter

                        StyledText {
                            text: fwRow.modelData.name + "  ·  " + fwRow.modelData.mb + " MB"
                            font.pixelSize: Theme.fontSizeMedium
                            font.weight: fwRow.active ? Font.Medium : Font.Normal
                            color: Theme.surfaceText
                        }

                        StyledText {
                            text: fwRow.downloading
                                  ? "Downloading… " + fwRow.percent + "% of " + fwRow.modelData.mb + " MB"
                                  : (fwRow.installed ? "Cached — " + fwRow.modelData.desc : fwRow.modelData.desc)
                            font.pixelSize: Theme.fontSizeSmall
                            color: fwRow.downloading ? Theme.primary : Theme.surfaceVariantText
                        }
                    }
                }

                // Download progress bar
                Rectangle {
                    visible: fwRow.downloading
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.bottom: parent.bottom
                    anchors.leftMargin: Theme.spacingM
                    anchors.rightMargin: Theme.spacingM
                    anchors.bottomMargin: 8
                    height: 5
                    radius: 2.5
                    color: Qt.alpha(Theme.primary, 0.2)

                    Rectangle {
                        width: parent.width * fwRow.percent / 100
                        height: parent.height
                        radius: parent.radius
                        color: Theme.primary

                        Behavior on width {
                            NumberAnimation { duration: 400; easing.type: Easing.OutQuad }
                        }
                    }
                }

                MouseArea {
                    anchors.fill: parent
                    enabled: fwRow.installed && !fwRow.active
                    cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
                    onClicked: settingsRoot.fwSelect(fwRow.modelData)
                }

                Row {
                    anchors.right: parent.right
                    anchors.rightMargin: Theme.spacingS
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.verticalCenterOffset: fwRow.downloading ? -7 : 0
                    spacing: Theme.spacingXS

                    DActionButton {
                        visible: !fwRow.installed && !fwRow.downloading
                        iconName: "download"
                        tooltipText: "Download"
                        buttonSize: 34
                        anchors.verticalCenter: parent.verticalCenter
                        onClicked: settingsRoot.fwDownload(fwRow.modelData)
                    }

                    DActionButton {
                        visible: fwRow.downloading
                        iconName: "close"
                        tooltipText: "Cancel download"
                        buttonSize: 34
                        anchors.verticalCenter: parent.verticalCenter
                        onClicked: settingsRoot.fwCancel(fwRow.modelData)
                    }

                    DActionButton {
                        visible: fwRow.installed && !fwRow.downloading
                        iconName: "delete"
                        tooltipText: "Delete model files"
                        iconColor: Theme.error
                        buttonSize: 34
                        anchors.verticalCenter: parent.verticalCenter
                        onClicked: settingsRoot.fwDelete(fwRow.modelData)
                    }
                }
            }
        }
    }

    // Parakeet's model manager (sherpa-onnx). Models are directories with the
    // encoder/decoder/joiner ONNX files + tokens; the release tarball is unpacked
    // under ~/.local/share/whisperer/parakeet.
    component ParakeetModels: Column {
        width: parent.width
        spacing: Theme.spacingS

        function loadValue() {
            settingsRoot.pkRefresh()
        }
        Component.onCompleted: loadValue()

        StyledText {
            text: "Model"
            font.pixelSize: Theme.fontSizeMedium
            font.weight: Font.Medium
            color: Theme.surfaceText
        }

        StyledText {
            width: parent.width
            text: settingsRoot.currentBackend === "parakeet-server"
                  ? "Download a model, then click it to make it active. The running server loads its model at startup — restart it after changing the selection. Parakeet detects languages automatically and does not translate."
                  : "Download a model, then click it to make it active. Stored under ~/.local/share/whisperer/parakeet. Parakeet detects 25 European languages automatically; the Language and Translate settings are whisper-only, and custom vocabulary is applied as hotwords."
            font.pixelSize: Theme.fontSizeSmall
            color: Theme.surfaceVariantText
            wrapMode: Text.WordWrap
        }

        Rectangle {
            visible: settingsRoot.downloadError.length > 0
            width: parent.width
            implicitHeight: pkErrorRow.implicitHeight + Theme.spacingM
            radius: Theme.cornerRadius
            color: Qt.alpha(Theme.error, 0.12)
            border.width: 1
            border.color: Qt.alpha(Theme.error, 0.45)

            Row {
                id: pkErrorRow
                anchors.fill: parent
                anchors.margins: Theme.spacingS
                spacing: Theme.spacingS

                DIcon {
                    name: "error_outline"
                    size: Theme.iconSizeSmall
                    color: Theme.error
                    anchors.verticalCenter: parent.verticalCenter
                }

                StyledText {
                    width: parent.width - Theme.iconSizeSmall - 28 - Theme.spacingS * 2
                    text: settingsRoot.downloadError
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.error
                    wrapMode: Text.WordWrap
                    anchors.verticalCenter: parent.verticalCenter
                }

                DActionButton {
                    iconName: "close"
                    tooltipText: "Dismiss"
                    buttonSize: 28
                    anchors.verticalCenter: parent.verticalCenter
                    onClicked: settingsRoot.downloadError = ""
                }
            }
        }

        Repeater {
            model: settingsRoot.pkCatalog

            Rectangle {
                id: pkRow
                required property var modelData

                readonly property bool installed: settingsRoot.pkIsInstalled(modelData.name)
                readonly property bool downloading: settingsRoot.pkIsDownloading(modelData.name)
                readonly property bool active: settingsRoot.pkSelected === modelData.name
                readonly property int percent: settingsRoot.pkShownPercent(modelData.name)

                width: parent.width
                height: downloading ? 74 : 60
                radius: Theme.cornerRadius
                color: active ? Qt.alpha(Theme.primary, 0.12) : Theme.surfaceContainerHigh
                border.width: active ? 1 : 0
                border.color: Qt.alpha(Theme.primary, 0.5)

                Behavior on height {
                    NumberAnimation { duration: 150; easing.type: Easing.OutCubic }
                }

                Row {
                    anchors.left: parent.left
                    anchors.leftMargin: Theme.spacingM
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.verticalCenterOffset: pkRow.downloading ? -7 : 0
                    spacing: Theme.spacingM

                    DIcon {
                        name: pkRow.downloading ? "downloading" : (pkRow.active ? "radio_button_checked" : (pkRow.installed ? "radio_button_unchecked" : "cloud_download"))
                        size: Theme.iconSize
                        color: (pkRow.active || pkRow.downloading) ? Theme.primary : Theme.surfaceVariantText
                        anchors.verticalCenter: parent.verticalCenter
                    }

                    Column {
                        spacing: 2
                        anchors.verticalCenter: parent.verticalCenter

                        StyledText {
                            text: pkRow.modelData.name + "  ·  " + pkRow.modelData.mb + " MB"
                            font.pixelSize: Theme.fontSizeMedium
                            font.weight: pkRow.active ? Font.Medium : Font.Normal
                            color: Theme.surfaceText
                        }

                        StyledText {
                            text: pkRow.downloading
                                  ? "Downloading… " + pkRow.percent + "% of " + pkRow.modelData.mb + " MB"
                                  : (pkRow.installed ? "Cached — " + pkRow.modelData.desc : pkRow.modelData.desc)
                            font.pixelSize: Theme.fontSizeSmall
                            color: pkRow.downloading ? Theme.primary : Theme.surfaceVariantText
                        }
                    }
                }

                Rectangle {
                    visible: pkRow.downloading
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.bottom: parent.bottom
                    anchors.leftMargin: Theme.spacingM
                    anchors.rightMargin: Theme.spacingM
                    anchors.bottomMargin: 8
                    height: 5
                    radius: 2.5
                    color: Qt.alpha(Theme.primary, 0.2)

                    Rectangle {
                        width: parent.width * pkRow.percent / 100
                        height: parent.height
                        radius: parent.radius
                        color: Theme.primary

                        Behavior on width {
                            NumberAnimation { duration: 400; easing.type: Easing.OutQuad }
                        }
                    }
                }

                MouseArea {
                    anchors.fill: parent
                    enabled: pkRow.installed && !pkRow.active
                    cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
                    onClicked: settingsRoot.pkSelect(pkRow.modelData)
                }

                Row {
                    anchors.right: parent.right
                    anchors.rightMargin: Theme.spacingS
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.verticalCenterOffset: pkRow.downloading ? -7 : 0
                    spacing: Theme.spacingXS

                    DActionButton {
                        visible: !pkRow.installed && !pkRow.downloading
                        iconName: "download"
                        tooltipText: "Download"
                        buttonSize: 34
                        anchors.verticalCenter: parent.verticalCenter
                        onClicked: settingsRoot.pkDownload(pkRow.modelData)
                    }

                    DActionButton {
                        visible: pkRow.downloading
                        iconName: "close"
                        tooltipText: "Cancel download"
                        buttonSize: 34
                        anchors.verticalCenter: parent.verticalCenter
                        onClicked: settingsRoot.pkCancel(pkRow.modelData)
                    }

                    DActionButton {
                        visible: pkRow.installed && !pkRow.downloading
                        iconName: "delete"
                        tooltipText: "Delete model files"
                        iconColor: Theme.error
                        buttonSize: 34
                        anchors.verticalCenter: parent.verticalCenter
                        onClicked: settingsRoot.pkDelete(pkRow.modelData)
                    }
                }
            }
        }
    }

    // Model pickers need more room than SelectionSetting's fixed 200px
    // control, which elides long model names into ambiguity: full-width
    // dropdown, wide popup, fuzzy search over the whole catalog
    component ModelSelect: Column {
        id: modelSelect

        required property string settingKey
        required property string label
        property string description: ""
        property var options: []
        property string defaultValue: ""
        property string value: defaultValue

        readonly property var valueToLabel: {
            const map = {}
            for (const opt of options)
                map[opt.value] = opt.label
            return map
        }
        readonly property var labelToValue: {
            const map = {}
            for (const opt of options)
                map[opt.label] = opt.value
            return map
        }

        width: parent.width
        spacing: Theme.spacingS

        // Called by PluginSettings when the plugin service appears
        function loadValue() {
            if (settingsRoot.pluginService)
                value = settingsRoot.loadValue(settingKey, defaultValue)
        }

        Component.onCompleted: loadValue()

        StyledText {
            text: modelSelect.label
            font.pixelSize: Theme.fontSizeMedium
            font.weight: Font.Medium
            color: Theme.surfaceText
        }

        StyledText {
            text: modelSelect.description
            font.pixelSize: Theme.fontSizeSmall
            color: Theme.surfaceVariantText
            width: parent.width
            wrapMode: Text.WordWrap
            visible: modelSelect.description !== ""
        }

        DDropdown {
            width: parent.width
            enableFuzzySearch: true
            maxPopupHeight: 440
            currentValue: modelSelect.valueToLabel[modelSelect.value] || modelSelect.value
            options: modelSelect.options.map(o => o.label)
            onValueChanged: newValue => {
                modelSelect.value = modelSelect.labelToValue[newValue] || newValue
                settingsRoot.saveValue(modelSelect.settingKey, modelSelect.value)
            }
        }
    }

    // List every backend, but only allow detected engines to be selected.
    component BackendSelect: Column {
        id: backendSelect

        required property string settingKey
        property string defaultValue: "whisper.cpp"
        property string value: defaultValue

        width: parent.width
        spacing: Theme.spacingS

        function loadValue() {
            if (settingsRoot.pluginService) {
                value = settingsRoot.loadValue(settingKey, defaultValue)
                settingsRoot.currentBackend = value
            }
        }

        Component.onCompleted: {
            settingsRoot.detectBackends()
            settingsRoot.detectCpuThreads()
            settingsRoot.detectWhisperGpu()
            loadValue()
        }

        StyledText {
            text: "Local backend"
            font.pixelSize: Theme.fontSizeMedium
            font.weight: Font.Medium
            color: Theme.surfaceText
        }

        StyledText {
            text: settingsRoot.backendMeta[backendSelect.value]
                  ? settingsRoot.backendMeta[backendSelect.value].desc : ""
            font.pixelSize: Theme.fontSizeSmall
            color: Theme.surfaceVariantText
            width: parent.width
            wrapMode: Text.WordWrap
        }

        T.Button {
            id: trigger
            width: parent.width
            implicitHeight: 40
            text: backendSelect.value
            Accessible.name: "Local backend: " + text
            onClicked: choices.open()
            background: Rectangle {
                radius: Theme.cornerRadius
                color: Theme.surfaceContainerHighest
                border.color: trigger.visualFocus ? Theme.primary : Theme.outline
            }
            contentItem: StyledText {
                leftPadding: Theme.spacingM
                verticalAlignment: Text.AlignVCenter
                text: trigger.text + "  ▾"
                color: Theme.surfaceText
            }

            T.Popup {
                id: choices
                y: trigger.height + 2
                width: trigger.width
                height: contentItem.implicitHeight + topPadding + bottomPadding
                padding: 4
                focus: true
                closePolicy: T.Popup.CloseOnEscape | T.Popup.CloseOnPressOutside
                onOpened: {
                    for (let i = 0; i < backendRows.count; ++i) {
                        const item = backendRows.itemAt(i)
                        if (item.enabled) {
                            item.forceActiveFocus()
                            break
                        }
                    }
                }
                onClosed: if (trigger.visible) trigger.forceActiveFocus()
                background: Rectangle {
                    radius: Theme.cornerRadius
                    color: Theme.surfaceContainerHigh
                    border.color: Theme.outline
                }
                contentItem: Column {
                    Repeater {
                        id: backendRows
                        model: {
                            const available = []
                            const unavailable = []
                            for (const key of settingsRoot.backendOrder)
                                (settingsRoot.backendAvail[key] ? available : unavailable).push(key)
                            return available.concat(unavailable)
                        }
                        delegate: T.ItemDelegate {
                            id: option
                            required property string modelData
                            width: parent.width
                            implicitHeight: 36
                            enabled: settingsRoot.backendAvail[modelData] === true
                            hoverEnabled: true
                            focusPolicy: Qt.StrongFocus
                            text: modelData + (enabled ? "" : " — Not detected")
                            highlighted: modelData === backendSelect.value
                            background: Rectangle {
                                radius: Theme.cornerRadius
                                color: option.enabled && (option.hovered || option.visualFocus || option.highlighted)
                                       ? Theme.surfaceContainerHighest : "transparent"
                            }
                            contentItem: StyledText {
                                leftPadding: Theme.spacingM
                                verticalAlignment: Text.AlignVCenter
                                text: option.text
                                color: option.enabled ? Theme.surfaceText : Qt.alpha(Theme.surfaceVariantText, 0.65)
                            }
                            onClicked: {
                                backendSelect.value = modelData
                                settingsRoot.currentBackend = modelData
                                settingsRoot.saveValue(backendSelect.settingKey, modelData)
                                choices.close()
                            }
                        }
                    }
                }
            }
        }

        StyledText {
            visible: settingsRoot.backendOrder.some(key => !settingsRoot.backendAvail[key])
            width: parent.width
            wrapMode: Text.WordWrap
            text: "Not detected? Install the engine on DMS’s PATH or configure an existing server, then rescan in Advanced."
            font.pixelSize: Theme.fontSizeSmall
            color: Theme.surfaceVariantText
        }
    }

    // Groups a section's settings into a titled card so the page reads as
    // distinct panels instead of one long undivided list. Children are laid
    // out in an inner column.
    //
    // PluginSettings reloads persisted values by calling loadValue() on each of
    // its DIRECT children whenever pluginService appears or plugin data changes.
    // Nesting settings inside a card makes them grandchildren, so we forward
    // that call down: without this, components that only self-load in their own
    // Component.onCompleted (SelectionSetting, ListSettingWithInput) can miss
    // the load — pluginService isn't always ready that early — and then persist
    // their default over the stored value on the next edit.
    component Card: StyledRect {
        id: card

        property string title: ""
        default property alias content: cardContent.children

        function loadValue() {
            _cascadeLoad(cardContent)
        }

        function _cascadeLoad(item) {
            const kids = item.children
            for (let i = 0; i < kids.length; i++) {
                const c = kids[i]
                if (!c)
                    continue
                if (c.loadValue !== undefined)
                    c.loadValue()
                else if (c.children !== undefined)
                    _cascadeLoad(c)
            }
        }

        width: parent.width
        height: cardColumn.implicitHeight + Theme.spacingL * 2
        radius: Theme.cornerRadius
        color: Theme.surfaceContainerHigh
        border.width: 0

        Column {
            id: cardColumn
            anchors.top: parent.top
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.margins: Theme.spacingL
            spacing: Theme.spacingM

            StyledText {
                width: parent.width
                text: card.title
                font.pixelSize: Theme.fontSizeLarge
                font.weight: Font.Bold
                color: Theme.surfaceText
                visible: card.title !== ""
            }

            Column {
                id: cardContent
                width: parent.width
                spacing: Theme.spacingM
            }
        }
    }

    function fetchAiModels() {
        Proc.runCommand("whisperer.aiModels",
                        ["curl", "-sS", "--max-time", "20", "https://openrouter.ai/api/v1/models"],
                        (out, code) => {
                            if (code !== 0)
                                return
                            try {
                                const models = (JSON.parse(out).data || [])
                                    .filter(m => m && m.id && !m.id.startsWith("~")
                                                 && m.architecture
                                                 && (m.architecture.input_modalities || []).indexOf("audio") !== -1
                                                 && (m.architecture.output_modalities || ["text"]).indexOf("text") !== -1)
                                    .map(m => ({ label: m.name || m.id, value: m.id }))
                                    .sort((a, b) => a.label.localeCompare(b.label))
                                if (models.length > 0) {
                                    aiModelOptions = disambiguate(models)
                                    aiModelsLive = true
                                }
                            } catch (e) {
                                console.warn("Whisperer: failed to parse OpenRouter model list:", e)
                            }
                        },
                        50, 25000)
    }

    property var installedFiles: []
    // name → percent; -1 means "just started" (grace period before the
    // orphan check, since curl takes a moment to appear)
    property var downloadPercent: ({})
    property var cancelling: ({})
    property string activeModelPath: ""
    property string downloadError: ""

    function modelFile(name) {
        return "ggml-" + name + ".bin"
    }

    function modelFullPath(name) {
        return modelsDir + "/" + modelFile(name)
    }

    // pgrep/pkill pattern for a model's download that can't match the
    // probing process itself: first char wrapped in a bracket class
    function downloadProbe(name) {
        const base = modelFile(name) + ".part"
        return ("[" + base[0] + "]" + base.slice(1)).replace(/\./g, "\\.")
    }

    function isInstalled(name) {
        return installedFiles.indexOf(modelFile(name)) !== -1
    }

    function isDownloading(name) {
        return downloadPercent[name] !== undefined
    }

    function shownPercent(name) {
        return Math.max(0, downloadPercent[name] !== undefined ? downloadPercent[name] : 0)
    }

    function refresh() {
        activeModelPath = PluginService.loadPluginData(pluginId, "modelPath", modelFullPath("base.en"))
        Proc.runCommand("whisperer.scanModels",
                        ["sh", "-c", "ls '" + modelsDir + "' 2>/dev/null; true"],
                        (out, code) => {
                            const files = out.trim().split("\n").filter(f => f.length > 0)
                            installedFiles = files.filter(f => f.endsWith(".bin"))
                            // Resume progress tracking for downloads already in
                            // flight (e.g. the settings page was closed and reopened)
                            const updated = Object.assign({}, downloadPercent)
                            let changed = false
                            for (const f of files.filter(f => f.endsWith(".bin.part"))) {
                                const name = f.replace("ggml-", "").replace(".bin.part", "")
                                if (updated[name] === undefined && catalog.some(m => m.name === name)) {
                                    updated[name] = 0
                                    changed = true
                                }
                            }
                            if (changed)
                                downloadPercent = updated
                        })
    }

    function formatDownloadError(name, code, out) {
        const line = (out || "").trim().split("\n").find(l => l.indexOf("size-mismatch:") === 0)
        if (code === 3 && line) {
            const parts = line.split(":")
            const actual = parts[1] || "?"
            const expected = parts[2] || "?"
            return name + " download rejected: got " + actual + " bytes, expected " + expected + " bytes (upstream model file may have changed)"
        }
        return code === 3
            ? name + " download was corrupted (size mismatch) — please retry"
            : "Download of " + name + " failed"
    }

    function downloadModel(model) {
        downloadError = ""
        const updated = Object.assign({}, downloadPercent)
        updated[model.name] = -1
        downloadPercent = updated

        const path = modelFullPath(model.name)
        Proc.runCommand("whisperer.download." + model.name,
                        ["sh", "-c",
                         // Reject a truncated/garbage download (e.g. a 200 that
                         // returns an error page) before it lands as a real model
                         // and whisper fails later with a cryptic error. Remove
                         // .part synchronously so closing Settings cannot orphan it.
                         "mkdir -p \"$(dirname \"$1\")\" && curl -L -sS -f --connect-timeout 15 --speed-limit 1024 --speed-time 30 -o \"$1.part\" \"$2\" && " +
                         "actual=$(stat -c %s \"$1.part\" 2>/dev/null || echo 0) && " +
                         "if [ -n \"$3\" ] && [ \"$actual\" != \"$3\" ]; then echo \"size-mismatch:$actual:$3\"; rm -f \"$1.part\"; exit 3; fi && " +
                         "mv \"$1.part\" \"$1\"",
                         "_", path, hfBase + modelFile(model.name), String(model.bytes || "")],
                        (out, code) => {
                            const done = Object.assign({}, downloadPercent)
                            delete done[model.name]
                            downloadPercent = done
                            const wasCancelled = cancelling[model.name] === true
                            const c = Object.assign({}, cancelling)
                            delete c[model.name]
                            cancelling = c
                            if (code === 0) {
                                if (typeof ToastService !== "undefined")
                                    ToastService.showInfo(model.name + " downloaded")
                            } else if (!wasCancelled) {
                                Proc.runCommand("whisperer.cleanupPart." + model.name,
                                                ["rm", "-f", path + ".part"], () => {})
                                const msg = formatDownloadError(model.name, code, out)
                                downloadError = msg
                                if (typeof ToastService !== "undefined")
                                    ToastService.showError(msg)
                            }
                            refresh()
                        },
                        50, Proc.noTimeout)
    }

    function cancelDownload(model) {
        const c = Object.assign({}, cancelling)
        c[model.name] = true
        cancelling = c
        // Keep the literal ".part" path out of sh's argv so pkill -f cannot
        // match and kill this cleanup shell before rm -f runs.
        Proc.runCommand("whisperer.cancel." + model.name,
                        ["sh", "-c", "pkill -f \"$2\"; rm -f \"$1.part\"",
                         "_", modelFullPath(model.name), downloadProbe(model.name)],
                        (out, code) => {
                            const done = Object.assign({}, downloadPercent)
                            delete done[model.name]
                            downloadPercent = done
                            refresh()
                        })
    }

    function deleteModel(model) {
        if (modelFullPath(model.name) === activeModelPath) {
            if (typeof ToastService !== "undefined")
                ToastService.showError("Select a different model before deleting the active one")
            return
        }
        Proc.runCommand("whisperer.delete." + model.name,
                        ["rm", "-f", modelFullPath(model.name)],
                        () => refresh())
    }

    function selectModel(model) {
        if (currentBackend === "whisper-server") {
            serverLoadModel(model)
            return
        }
        PluginService.savePluginData(pluginId, "modelPath", modelFullPath(model.name))
        activeModelPath = modelFullPath(model.name)
    }

    // whisper-server model swap: POST /load blocks until the new model is
    // loaded, so a 200 means it's live — only then is the choice persisted
    // (modelPath is shared with the whisper.cpp backend). This changes only
    // the running server; its service and startup default belong to the user.
    // A failed load leaves the previous selection here.
    function serverLoadModel(model) {
        const path = modelFullPath(model.name)
        const url = PluginService.loadPluginData(pluginId, "serverUrl", "http://127.0.0.1:8910")
        Proc.runCommand("whisperer.settings.serverLoad",
                        ["curl", "-sf", "--max-time", "300",
                         "--form-string", "model=" + path, url + "/load"],
                        (out, code) => {
                            if (code === 0) {
                                PluginService.savePluginData(pluginId, "modelPath", path)
                                activeModelPath = path
                                if (typeof ToastService !== "undefined")
                                    ToastService.showInfo(model.name + " loaded into whisper-server")
                            } else if (typeof ToastService !== "undefined") {
                                ToastService.showError("whisper-server didn't load " + model.name + " — is the server running?")
                            }
                            detectBackends()
                        }, 0, 310000)
    }

    // ── faster-whisper model manager ────────────────────────────────────────
    // faster-whisper (whisper-ctranslate2) caches its own models by name, but we
    // manage explicit copies under fwDir so they can be downloaded, selected and
    // deleted like the whisper.cpp files. The transcriber prefers fwDir/<name>
    // via --model_directory, falling back to the tool's own fetch when absent.
    readonly property string fwDir: home + "/.local/share/whisperer/faster-whisper"
    readonly property string fwHfBase: "https://huggingface.co/Systran/faster-whisper-"

    // model.bin bytes drive the progress bar; the other files are a few MB and
    // download first. Sizes are the current Systran repo blobs.
    readonly property var fwCatalog: [
        { name: "tiny.en",   desc: "Fastest, English",            mb: 75,   bytes: 75537502 },
        { name: "tiny",      desc: "Fastest, multilingual",       mb: 75,   bytes: 75538270 },
        { name: "base.en",   desc: "Balanced, English (default)", mb: 145,  bytes: 145216508 },
        { name: "base",      desc: "Balanced, multilingual",      mb: 145,  bytes: 145217532 },
        { name: "small.en",  desc: "More accurate, English",      mb: 484,  bytes: 483545366 },
        { name: "small",     desc: "More accurate, multilingual", mb: 484,  bytes: 483546902 },
        { name: "medium.en", desc: "Most accurate, English",      mb: 1528, bytes: 1527904330 },
        { name: "medium",    desc: "Most accurate, multilingual", mb: 1528, bytes: 1527906378 },
        { name: "large-v3",  desc: "Highest accuracy, slow",      mb: 3087, bytes: 3087284237 }
    ]

    property var fwInstalled: []          // model names with a local model.bin
    property var fwDownloadPercent: ({})  // name → percent; -1 = just started
    property var fwCancelling: ({})
    property string fwSelected: "base.en" // mirrors the ctModel setting

    function fwModelDir(name) {
        return fwDir + "/" + name
    }

    // pgrep/pkill pattern matching this download's shell + curls (their args
    // carry the "<name>.part" tmp path) but never the probe itself; the ".part"
    // suffix is a terminator so "base" can't match "base.en"
    function fwProbe(name) {
        const base = "faster-whisper/" + name + ".part"
        return ("[" + base[0] + "]" + base.slice(1)).replace(/\./g, "\\.")
    }

    function fwIsInstalled(name) {
        return fwInstalled.indexOf(name) !== -1
    }

    function fwIsDownloading(name) {
        return fwDownloadPercent[name] !== undefined
    }

    function fwShownPercent(name) {
        return Math.max(0, fwDownloadPercent[name] !== undefined ? fwDownloadPercent[name] : 0)
    }

    function fwRefresh() {
        fwSelected = PluginService.loadPluginData(pluginId, "ctModel", "base.en")
        Proc.runCommand("whisperer.fw.scan",
                        ["sh", "-c",
                         "for d in '" + fwDir + "'/*/; do [ -f \"$d/model.bin\" ] && basename \"$d\"; done 2>/dev/null; "
                         + "for d in '" + fwDir + "'/*.part; do [ -d \"$d\" ] && echo \"PART:$(basename \"$d\" .part)\"; done 2>/dev/null; true"],
                        (out, code) => {
                            const installed = []
                            const parts = []
                            for (const line of (out || "").trim().split("\n")) {
                                if (line.length === 0)
                                    continue
                                if (line.indexOf("PART:") === 0)
                                    parts.push(line.slice(5))
                                else
                                    installed.push(line)
                            }
                            fwInstalled = installed
                            const updated = Object.assign({}, fwDownloadPercent)
                            let changed = false
                            for (const name of parts) {
                                if (updated[name] === undefined && fwCatalog.some(m => m.name === name)) {
                                    updated[name] = 0
                                    changed = true
                                }
                            }
                            if (changed)
                                fwDownloadPercent = updated
                        })
    }

    function fwDownload(model) {
        const updated = Object.assign({}, fwDownloadPercent)
        updated[model.name] = -1
        fwDownloadPercent = updated

        const dir = fwModelDir(model.name)
        const tmp = dir + ".part"
        const base = fwHfBase + model.name + "/resolve/main"
        // Pull the runtime files into a .part dir, then atomically swap in. The
        // small required files come first; model.bin is last so the progress bar
        // tracks the dominant download. vocabulary is .txt or .json depending on
        // the model; preprocessor_config.json exists only for some.
        const script =
              'tmp="$1"; base="$2"; dir="$3"; rm -rf "$tmp"; mkdir -p "$tmp" || exit 1; '
            + 'for f in config.json tokenizer.json model.bin; do '
            +   'curl -L -sS -f -o "$tmp/$f" "$base/$f" || { rm -rf "$tmp"; exit 1; }; done; '
            + 'curl -L -sS -f -o "$tmp/vocabulary.txt" "$base/vocabulary.txt" '
            +   '|| curl -L -sS -f -o "$tmp/vocabulary.json" "$base/vocabulary.json" '
            +   '|| { rm -rf "$tmp"; exit 1; }; '
            + 'curl -L -sS -f -o "$tmp/preprocessor_config.json" "$base/preprocessor_config.json" 2>/dev/null || true; '
            + 'rm -rf "$dir"; mv "$tmp" "$dir"'
        Proc.runCommand("whisperer.fw.download." + model.name,
                        ["sh", "-c", script, "whisperer", tmp, base, dir],
                        (out, code) => {
                            const done = Object.assign({}, fwDownloadPercent)
                            delete done[model.name]
                            fwDownloadPercent = done
                            const wasCancelled = fwCancelling[model.name] === true
                            const c = Object.assign({}, fwCancelling)
                            delete c[model.name]
                            fwCancelling = c
                            if (code === 0) {
                                if (typeof ToastService !== "undefined")
                                    ToastService.showInfo(model.name + " downloaded")
                            } else if (!wasCancelled) {
                                if (typeof ToastService !== "undefined")
                                    ToastService.showError("Download of " + model.name + " failed")
                            }
                            fwRefresh()
                        },
                        50, Proc.noTimeout)
    }

    function fwCancel(model) {
        const c = Object.assign({}, fwCancelling)
        c[model.name] = true
        fwCancelling = c
        // Keep the literal ".part" path out of sh's argv so pkill -f cannot
        // match and kill this cleanup shell before rm -rf runs.
        Proc.runCommand("whisperer.fw.cancel." + model.name,
                        ["sh", "-c", "pkill -f \"$2\"; rm -rf \"$1.part\"",
                         "_", fwModelDir(model.name), fwProbe(model.name)],
                        (out, code) => {
                            const done = Object.assign({}, fwDownloadPercent)
                            delete done[model.name]
                            fwDownloadPercent = done
                            fwRefresh()
                        })
    }

    function fwDelete(model) {
        Proc.runCommand("whisperer.fw.delete." + model.name,
                        ["rm", "-rf", fwModelDir(model.name)],
                        () => fwRefresh())
    }

    function fwSelect(model) {
        PluginService.savePluginData(pluginId, "ctModel", model.name)
        fwSelected = model.name
    }

    // ── Parakeet (sherpa-onnx) model manager ────────────────────────────────
    readonly property string pkDir: home + "/.local/share/whisperer/parakeet"
    readonly property string pkReleaseBase: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/"
    // bytes is the release tarball size (progress bar + truncation check).
    readonly property var pkCatalog: [
        { name: "parakeet-tdt-0.6b-v3", desc: "Multilingual (25 European languages), int8", mb: 466, bytes: 488251891, archive: "sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8" }
    ]
    property var pkInstalled: []
    property var pkDownloadPercent: ({})
    property var pkCancelling: ({})
    property string pkSelected: "parakeet-tdt-0.6b-v3"

    function pkModelDir(name) {
        return pkDir + "/" + name
    }

    // Match the exact cache location, not the same model in another cache.
    // Bracket the leading slash so the regex does not match itself in argv.
    function pkProbe(name) {
        const part = pkModelDir(name) + ".part"
        return "(^| )[/]" + part.slice(1).replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + "(/| |$)"
    }

    function pkIsInstalled(name) {
        return pkInstalled.indexOf(name) !== -1
    }

    function pkIsDownloading(name) {
        return pkDownloadPercent[name] !== undefined
    }

    function pkShownPercent(name) {
        return Math.max(0, pkDownloadPercent[name] !== undefined ? pkDownloadPercent[name] : 0)
    }

    function pkRefresh() {
        pkSelected = PluginService.loadPluginData(pluginId, "parakeetModel", "parakeet-tdt-0.6b-v3")
        Proc.runCommand("whisperer.pk.scan",
                        ["sh", "-c",
                         Parakeet.modelCheck +
                         'for d in "$1"/*; do case "$d" in *.part) continue;; esac; ' +
                         '[ -d "$d" ] && valid_model "$d" && basename "$d"; done 2>/dev/null; ' +
                         'for d in "$1"/*.part; do [ -d "$d" ] && echo "PART:$(basename "$d" .part)"; done 2>/dev/null; true',
                         "sh", pkDir],
                        (out, code) => {
                            const installed = []
                            const parts = []
                            for (const line of (out || "").trim().split("\n")) {
                                if (line.length === 0)
                                    continue
                                if (line.indexOf("PART:") === 0)
                                    parts.push(line.slice(5))
                                else
                                    installed.push(line)
                            }
                            pkInstalled = installed
                            const updated = Object.assign({}, pkDownloadPercent)
                            let changed = false
                            for (const name of parts) {
                                if (updated[name] === undefined && pkCatalog.some(m => m.name === name)) {
                                    updated[name] = 0
                                    changed = true
                                }
                            }
                            if (changed)
                                pkDownloadPercent = updated
                        })
    }

    function pkDownload(model) {
        downloadError = ""
        const updated = Object.assign({}, pkDownloadPercent)
        updated[model.name] = -1
        pkDownloadPercent = updated

        const dir = pkModelDir(model.name)
        const tmp = dir + ".part"
        const url = pkReleaseBase + model.archive + ".tar.bz2"
        const script = Parakeet.modelCheck
            + 'tmp="$1"; url="$2"; dir="$3"; expected="$4"; '
            + 'rm -rf "$tmp"; mkdir -p "$tmp" || exit 1; '
            + 'curl -L -sS -f --connect-timeout 15 --speed-limit 1024 --speed-time 30 -o "$tmp/model.tar.bz2" "$url" || { rm -rf "$tmp"; exit 1; }; '
            + 'actual=$(stat -c %s "$tmp/model.tar.bz2" 2>/dev/null || echo 0); '
            + 'if [ -n "$expected" ] && [ "$actual" != "$expected" ]; then echo "size-mismatch:$actual:$expected"; rm -rf "$tmp"; exit 3; fi; '
            + 'tar xjf "$tmp/model.tar.bz2" -C "$tmp" --strip-components=1 || { rm -rf "$tmp"; exit 1; }; '
            + 'rm -f "$tmp/model.tar.bz2"; '
            + 'valid_model "$tmp" || { rm -rf "$tmp"; exit 1; }; '
            + 'rm -rf "$dir"; mv "$tmp" "$dir"'
        Proc.runCommand("whisperer.pk.download." + model.name,
                        ["sh", "-c", script, "whisperer", tmp, url, dir, String(model.bytes || "")],
                        (out, code) => {
                            const done = Object.assign({}, pkDownloadPercent)
                            delete done[model.name]
                            pkDownloadPercent = done
                            const wasCancelled = pkCancelling[model.name] === true
                            const c = Object.assign({}, pkCancelling)
                            delete c[model.name]
                            pkCancelling = c
                            if (code === 0) {
                                if (typeof ToastService !== "undefined")
                                    ToastService.showInfo(model.name + " downloaded")
                            } else if (!wasCancelled) {
                                Proc.runCommand("whisperer.pk.cleanupPart." + model.name,
                                                ["rm", "-rf", tmp], () => {})
                                const msg = formatDownloadError(model.name, code, out)
                                downloadError = msg
                                if (typeof ToastService !== "undefined")
                                    ToastService.showError(msg)
                            }
                            pkRefresh()
                        },
                        50, Proc.noTimeout)
    }

    function pkCancel(model) {
        const c = Object.assign({}, pkCancelling)
        c[model.name] = true
        pkCancelling = c
        // Keep the literal ".part" path out of sh's argv so pkill -f cannot
        // match and kill this cleanup shell before rm -rf runs.
        Proc.runCommand("whisperer.pk.cancel." + model.name,
                        ["sh", "-c", 'pkill -f "$2"; rm -rf "$1.part"',
                         "_", pkModelDir(model.name), pkProbe(model.name)],
                        (out, code) => {
                            const done = Object.assign({}, pkDownloadPercent)
                            delete done[model.name]
                            pkDownloadPercent = done
                            pkRefresh()
                        })
    }

    function pkDelete(model) {
        Proc.runCommand("whisperer.pk.delete." + model.name,
                        ["rm", "-rf", pkModelDir(model.name)],
                        () => pkRefresh())
    }

    function pkSelect(model) {
        PluginService.savePluginData(pluginId, "parakeetModel", model.name)
        pkSelected = model.name
    }

    // Filters out non-conversational Gemini variants (TTS, embeddings, image
    // generation, live/native-audio, etc.) that can't do audio->text dictation
    readonly property var googleModelExclude: /(tts|embedding|live|native-audio|image|imagen|veo|aqa|learnlm|robotics|gemma)/

    property string googleFetchKey: ""

    Process {
        id: googleModelFetch
        environment: ({ "AI_API_KEY": settingsRoot.googleFetchKey })
        command: ["sh", "-c",
                  "curl -sS --max-time 20 -H \"x-goog-api-key: $AI_API_KEY\" " +
                  "'https://generativelanguage.googleapis.com/v1beta/models?pageSize=200'"]
        stdout: StdioCollector {
            id: googleModelsOut
            waitForEnd: true
        }
        onExited: exitCode => {
            if (exitCode !== 0)
                return
            try {
                const models = (JSON.parse(googleModelsOut.text).models || [])
                    .filter(m => m && m.name && m.name.startsWith("models/gemini")
                                 && (m.supportedGenerationMethods || []).indexOf("generateContent") !== -1
                                 && !settingsRoot.googleModelExclude.test(m.name))
                    .map(m => ({ label: m.name.replace("models/", ""), value: m.name.replace("models/", "") }))
                    .sort((a, b) => a.label.localeCompare(b.label))
                if (models.length > 0) {
                    settingsRoot.googleModelOptions = settingsRoot.disambiguate(models)
                    settingsRoot.googleModelsLive = true
                }
            } catch (e) {
                console.warn("Whisperer: failed to parse Gemini model list:", e)
            }
        }
    }

    function fetchGoogleModels() {
        if (googleModelFetch.running)
            return
        Proc.runCommand("whisperer.key.googleFetch",
                        ["secret-tool", "lookup", "service", "whisperer", "key", "googleApiKey"],
                        (out, code) => {
                            let key = code === 0 ? out.replace(/\n+$/, "") : ""
                            if (key.length === 0)
                                key = PluginService.loadPluginData(pluginId, "googleApiKey", "").trim()
                            if (key.length > 0 && !googleModelFetch.running) {
                                googleFetchKey = key
                                googleModelFetch.running = true
                            }
                        })
    }

    // Pick up a freshly pasted Google key without reopening the page, and
    // re-probe the engines so an edited server URL reflects immediately.
    Connections {
        target: PluginService
        function onPluginDataChanged(pluginId) {
            if (pluginId !== settingsRoot.pluginId)
                return
            settingsRoot.loadModelWarningState()
            settingsRoot.detectBackends()
            if (!settingsRoot.googleModelsLive)
                settingsRoot.fetchGoogleModels()
        }
    }

    Component.onCompleted: {
        refresh()
        fwRefresh()
        pkRefresh()
        loadModelWarningState()
        fetchAiModels()
        fetchGoogleModels()
    }

    Timer {
        id: progressTimer
        interval: 500
        repeat: true
        running: Object.keys(settingsRoot.downloadPercent).length > 0
        onTriggered: {
            for (const name of Object.keys(settingsRoot.downloadPercent)) {
                const entry = settingsRoot.catalog.find(m => m.name === name)
                if (!entry)
                    continue
                if (settingsRoot.downloadPercent[name] === -1) {
                    // grace tick: curl may not have spawned yet
                    const updated = Object.assign({}, settingsRoot.downloadPercent)
                    updated[name] = 0
                    settingsRoot.downloadPercent = updated
                    continue
                }
                const basePath = settingsRoot.modelFullPath(name)
                const partPath = basePath + ".part"
                // Keep the literal ".part" path out of sh's argv so pgrep -fc
                // never matches this polling shell and masks an orphaned file.
                Proc.runCommand("whisperer.progress." + name,
                                ["sh", "-c",
                                 "stat -c %s \"$1.part\" 2>/dev/null || echo 0; " +
                                 "pgrep -fc \"$2\" 2>/dev/null || echo 0",
                                 "_", basePath, settingsRoot.downloadProbe(name)],
                                (out, code) => {
                                    if (settingsRoot.downloadPercent[name] === undefined)
                                        return
                                    const lines = out.trim().split("\n")
                                    const size = parseInt(lines[0] || "0") || 0
                                    const alive = (parseInt(lines[1] || "0") || 0) > 0
                                    if (!alive) {
                                        // Orphaned .part (e.g. shell restarted
                                        // mid-download): clean up unless the file
                                        // actually landed between ticks
                                        const done = Object.assign({}, settingsRoot.downloadPercent)
                                        delete done[name]
                                        settingsRoot.downloadPercent = done
                                        Proc.runCommand("whisperer.orphan." + name,
                                                        ["sh", "-c",
                                                         "rm -f '" + partPath + "'; test -f '" + settingsRoot.modelFullPath(name) + "' && echo ok || echo gone"],
                                                        (res, rc) => {
                                                            if (res.trim() !== "ok" && typeof ToastService !== "undefined")
                                                                ToastService.showError(name + " download was interrupted")
                                                            settingsRoot.refresh()
                                                        })
                                        return
                                    }
                                    const updated = Object.assign({}, settingsRoot.downloadPercent)
                                    updated[name] = Math.min(99, Math.round(size / entry.bytes * 100))
                                    settingsRoot.downloadPercent = updated
                                })
            }
        }
    }

    // faster-whisper's counterpart of progressTimer: polls the in-flight
    // model.bin size in the .part dir. The download shell carries the ".part"
    // path in its args, so fwProbe matches it for the whole run — no false
    // orphan during the brief gaps between the small-file curls.
    Timer {
        id: fwProgressTimer
        interval: 500
        repeat: true
        running: Object.keys(settingsRoot.fwDownloadPercent).length > 0
        onTriggered: {
            for (const name of Object.keys(settingsRoot.fwDownloadPercent)) {
                const entry = settingsRoot.fwCatalog.find(m => m.name === name)
                if (!entry)
                    continue
                if (settingsRoot.fwDownloadPercent[name] === -1) {
                    // grace tick: the download shell may not have spawned yet
                    const updated = Object.assign({}, settingsRoot.fwDownloadPercent)
                    updated[name] = 0
                    settingsRoot.fwDownloadPercent = updated
                    continue
                }
                const modelDir = settingsRoot.fwModelDir(name)
                // Keep the literal ".part" path out of sh's argv so pgrep -fc
                // never matches this polling shell and masks an orphaned dir.
                Proc.runCommand("whisperer.fw.progress." + name,
                                ["sh", "-c",
                                 "stat -c %s \"$1.part/model.bin\" 2>/dev/null || echo 0; " +
                                 "pgrep -fc \"$2\" 2>/dev/null || echo 0",
                                 "_", modelDir, settingsRoot.fwProbe(name)],
                                (out, code) => {
                                    if (settingsRoot.fwDownloadPercent[name] === undefined)
                                        return
                                    const lines = out.trim().split("\n")
                                    const size = parseInt(lines[0] || "0") || 0
                                    const alive = (parseInt(lines[1] || "0") || 0) > 0
                                    if (!alive) {
                                        // Orphaned .part (shell died mid-download):
                                        // clean up unless the model actually landed
                                        const done = Object.assign({}, settingsRoot.fwDownloadPercent)
                                        delete done[name]
                                        settingsRoot.fwDownloadPercent = done
                                        Proc.runCommand("whisperer.fw.orphan." + name,
                                                        ["sh", "-c",
                                                         "rm -rf '" + settingsRoot.fwModelDir(name) + ".part'; test -f '" + settingsRoot.fwModelDir(name) + "/model.bin' && echo ok || echo gone"],
                                                        (res, rc) => {
                                                            if (res.trim() !== "ok" && typeof ToastService !== "undefined")
                                                                ToastService.showError(name + " download was interrupted")
                                                            settingsRoot.fwRefresh()
                                                        })
                                        return
                                    }
                                    const updated = Object.assign({}, settingsRoot.fwDownloadPercent)
                                    updated[name] = Math.min(99, Math.round(size / entry.bytes * 100))
                                    settingsRoot.fwDownloadPercent = updated
                                })
            }
        }
    }

    // Parakeet's counterpart of progressTimer: polls the in-flight release
    // tarball size in the .part dir. The download shell carries the ".part"
    // path in its args, so pkProbe matches it for the whole run — no false
    // orphan during extraction (the archive is removed only after tar runs).
    Timer {
        id: pkProgressTimer
        interval: 500
        repeat: true
        running: Object.keys(settingsRoot.pkDownloadPercent).length > 0
        onTriggered: {
            for (const name of Object.keys(settingsRoot.pkDownloadPercent)) {
                const entry = settingsRoot.pkCatalog.find(m => m.name === name)
                if (!entry)
                    continue
                if (settingsRoot.pkDownloadPercent[name] === -1) {
                    const updated = Object.assign({}, settingsRoot.pkDownloadPercent)
                    updated[name] = 0
                    settingsRoot.pkDownloadPercent = updated
                    continue
                }
                const modelDir = settingsRoot.pkModelDir(name)
                Proc.runCommand("whisperer.pk.progress." + name,
                                ["sh", "-c",
                                 "stat -c %s \"$1.part/model.tar.bz2\" 2>/dev/null || echo 0; " +
                                 "pgrep -fc \"$2\" 2>/dev/null || echo 0",
                                 "_", modelDir, settingsRoot.pkProbe(name)],
                                (out, code) => {
                                    if (settingsRoot.pkDownloadPercent[name] === undefined)
                                        return
                                    const lines = out.trim().split("\n")
                                    const size = parseInt(lines[0] || "0") || 0
                                    const alive = (parseInt(lines[1] || "0") || 0) > 0
                                    if (!alive) {
                                        const done = Object.assign({}, settingsRoot.pkDownloadPercent)
                                        delete done[name]
                                        settingsRoot.pkDownloadPercent = done
                                        Proc.runCommand("whisperer.pk.orphan." + name,
                                                        ["sh", "-c",
                                                         Parakeet.modelCheck +
                                                         'rm -rf "$1.part"; valid_model "$1" && echo ok || echo gone',
                                                         "_", modelDir],
                                                        (res, rc) => {
                                                            if (res.trim() !== "ok" && typeof ToastService !== "undefined")
                                                                ToastService.showError(name + " download was interrupted")
                                                            settingsRoot.pkRefresh()
                                                        })
                                        return
                                    }
                                    const prev = settingsRoot.pkDownloadPercent[name] || 0
                                    const pct = size > 0 ? Math.round(size / entry.bytes * 100) : prev
                                    const updated = Object.assign({}, settingsRoot.pkDownloadPercent)
                                    updated[name] = Math.min(99, Math.max(prev, pct))
                                    settingsRoot.pkDownloadPercent = updated
                                })
            }
        }
    }

    readonly property var pages: [
        { key: "dictation", title: "Recording & local transcription", icon: "mic", hint: "Microphone and output for both modes; Whisper and Parakeet settings" },
        { key: "ai", title: "Cloud AI transcription", icon: "auto_awesome", hint: "OpenRouter or Google, API keys, model and style" },
        { key: "vocabulary", title: "Vocabulary", icon: "menu_book", hint: "Custom words and voice snippets" },
        { key: "advanced", title: "Advanced", icon: "tune", hint: "Existing servers, engine status and performance" }
    ]
    property string page: ""

    function navigate(key) {
        const previous = page
        page = key
        if (key) {
            pageBack.forceActiveFocus()
        } else {
            const index = pages.findIndex(entry => entry.key === previous)
            if (index >= 0)
                pageRows.itemAt(index)?.focusEntry()
        }
    }

    // Keep the existing plugin host and its scrolling; only switch visible
    // cards. Hidden controls still participate in PluginSettings.loadValue.
    component NavRow: T.Button {
        id: row
        required property string iconName
        property string hint: ""
        width: parent.width
        implicitHeight: Math.max(44, labels.implicitHeight + 20)
        focusPolicy: Qt.StrongFocus
        hoverEnabled: true
        Accessible.description: hint
        background: Rectangle {
            radius: Theme.cornerRadius
            color: row.down || row.hovered || row.visualFocus ? Theme.surfaceContainerHighest : Theme.surfaceContainerHigh
        }
        contentItem: Item {
            DIcon {
                id: leadingIcon
                name: row.iconName
                size: Theme.iconSize
                color: Theme.primary
                anchors.left: parent.left
                anchors.leftMargin: Theme.spacingM
                anchors.verticalCenter: parent.verticalCenter
            }
            Column {
                id: labels
                anchors.left: leadingIcon.right
                anchors.leftMargin: Theme.spacingM
                anchors.right: trailingIcon.left
                anchors.rightMargin: Theme.spacingS
                anchors.verticalCenter: parent.verticalCenter
                StyledText {
                    width: parent.width
                    text: row.text
                    font.pixelSize: Theme.fontSizeMedium
                    color: Theme.surfaceText
                    wrapMode: Text.Wrap
                }
                StyledText {
                    width: parent.width
                    visible: row.hint !== ""
                    text: row.hint
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.surfaceVariantText
                    wrapMode: Text.Wrap
                }
            }
            DIcon {
                id: trailingIcon
                name: "chevron_right"
                visible: row.hint !== ""
                size: Theme.iconSizeSmall
                color: Theme.surfaceVariantText
                anchors.right: parent.right
                anchors.rightMargin: Theme.spacingM
                anchors.verticalCenter: parent.verticalCenter
            }
        }
    }

    Column {
        width: parent.width
        visible: settingsRoot.page === ""
        spacing: 2

        Repeater {
            id: pageRows
            model: settingsRoot.pages
            delegate: Column {
                id: pageEntry
                required property var modelData
                width: parent.width
                function focusEntry() { entryButton.forceActiveFocus() }

                StyledText {
                    width: parent.width
                    visible: pageEntry.modelData.key === "advanced"
                    height: implicitHeight + Theme.spacingL
                    verticalAlignment: Text.AlignBottom
                    text: "More"
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.surfaceVariantText
                }
                NavRow {
                    id: entryButton
                    text: pageEntry.modelData.title
                    hint: pageEntry.modelData.hint
                    iconName: pageEntry.modelData.icon
                    onClicked: settingsRoot.navigate(pageEntry.modelData.key)
                }
            }
        }
    }

    NavRow {
        id: pageBack
        visible: settingsRoot.page !== ""
        text: settingsRoot.pages.find(entry => entry.key === settingsRoot.page)?.title ?? ""
        iconName: "arrow_back"
        Accessible.name: "Back to Whisperer — " + text
        onClicked: settingsRoot.navigate("")
    }

    Card {
        visible: settingsRoot.page === "dictation"
        title: "Engine & model"

        BackendSelect {
            settingKey: "backend"
            defaultValue: "whisper.cpp"
        }

        WhisperCppModels {
            visible: settingsRoot.currentBackend === "whisper.cpp"
                     || settingsRoot.currentBackend === "whisper-server"
        }

        FasterWhisperModels {
            visible: settingsRoot.currentBackend === "faster-whisper"
        }

        ParakeetModels {
            visible: settingsRoot.currentBackend === "parakeet"
                     || settingsRoot.currentBackend === "parakeet-server"
        }
    }

    Card {
        visible: settingsRoot.page === "dictation"
        title: "Transcript formatting"

        ToggleSetting {
            visible: settingsRoot.currentBackend === "parakeet" || settingsRoot.currentBackend === "parakeet-server"
            settingKey: "parakeetRemoveHesitations"
            label: "Remove hesitation sounds"
            description: "Drop standalone sounds like “um”, “uh”, and “ehm” from Parakeet transcripts. Leaves words like “like” and “well” alone."
            defaultValue: false
        }

        ToggleSetting {
            visible: settingsRoot.currentBackend === "parakeet" || settingsRoot.currentBackend === "parakeet-server"
            settingKey: "parakeetFormatEnglishNumbers"
            label: "Format spoken English numbers as digits"
            description: "Use for English dictation. Converts phrases like “thirteen point zero” to “13.0” and leaves existing digits alone."
            defaultValue: false
        }

        // English-only (.en) model paired with a non-English language or the
        // translate toggle: warn, because it silently produces garbage.
        StyledRect {
            visible: settingsRoot.englishOnlyMismatch
            width: parent.width
            height: warnText.implicitHeight + Theme.spacingM * 2
            radius: Theme.cornerRadius
            color: Qt.alpha(Theme.warning, 0.15)

            DIcon {
                id: warnIcon
                name: "warning"
                size: Theme.iconSize - 4
                color: Theme.warning
                anchors.left: parent.left
                anchors.leftMargin: Theme.spacingM
                anchors.verticalCenter: parent.verticalCenter
            }

            StyledText {
                id: warnText
                anchors.left: warnIcon.right
                anchors.leftMargin: Theme.spacingS
                anchors.right: parent.right
                anchors.rightMargin: Theme.spacingM
                anchors.verticalCenter: parent.verticalCenter
                wrapMode: Text.WordWrap
                text: "“" + settingsRoot.selectedLocalModel + "” is English-only. Non-English speech and translate-to-English need a multilingual model — pick one without “.en” (e.g. small)."
                font.pixelSize: Theme.fontSizeSmall
                color: Theme.surfaceText
            }
        }

        StyledText {
            visible: settingsRoot.parakeetSelected
            width: parent.width
            text: "Parakeet detects the spoken language automatically."
            font.pixelSize: Theme.fontSizeSmall
            color: Theme.surfaceVariantText
            wrapMode: Text.WordWrap
        }

        SelectionSetting {
            visible: !settingsRoot.parakeetSelected
            settingKey: "language"
            label: "Language"
            description: "Anything other than English requires a multilingual Whisper model (e.g. small)."
            options: [
                {label: "English", value: "en"},
                {label: "Auto-detect", value: "auto"},
                {label: "Spanish", value: "es"},
                {label: "French", value: "fr"},
                {label: "German", value: "de"}
            ]
            defaultValue: "en"
        }

        ToggleSetting {
            settingKey: "translateToEnglish"
            label: "Translate to English"
            description: settingsRoot.parakeetSelected
                         ? "Applies to cloud AI transcription only. Parakeet keeps the spoken language."
                         : "Translate to English in local Whisper and cloud AI transcription."
            defaultValue: false
        }
    }

    Card {
        visible: settingsRoot.page === "dictation"
        title: "Recording"

        ToggleSetting {
            settingKey: "autoStopEnabled"
            label: "Auto-stop on silence"
            description: "Stop dictation automatically after a stretch of silence. Only arms once you've actually said something, so it won't cut off a slow start. When off, recording keeps going until you stop it — click the recording overlay, right-click the pill, hit Stop in the popout, or trigger your keybind again (5 minute cap either way)."
            defaultValue: false
        }

        SliderSetting {
            settingKey: "autoStopSeconds"
            label: "Silence before auto-stop"
            description: "How long a pause has to last before dictation stops — raise it if you like to think mid-sentence"
            minimum: 1
            maximum: 15
            defaultValue: 3
            unit: "s"
        }

        ToggleSetting {
            settingKey: "cancelBackgroundMusic"
            label: "Cancel background music"
            description: "Dictate over music playing on speakers. When PipeWire echo cancellation is available it removes the speaker audio from the recording before transcription; otherwise it just pauses your media players while you record. Off by default, and if anything fails it falls back to the plain microphone."
            defaultValue: false
        }
    }

    Card {
        visible: settingsRoot.page === "dictation"
        title: "Output & feedback"

        ToggleSetting {
            settingKey: "typeText"
            label: "Type at cursor"
            description: "Type the transcript into the focused window using wtype"
            defaultValue: true
        }

        ToggleSetting {
            settingKey: "copyText"
            label: "Copy to clipboard"
            description: "Also copy the transcript to the clipboard"
            defaultValue: true
        }

        ToggleSetting {
            settingKey: "soundCues"
            label: "Sound cues"
            description: "Play a soft chime when recording starts, finishes, or fails"
            defaultValue: true
        }

        SelectionSetting {
            settingKey: "overlayPosition"
            label: "Overlay position"
            description: "Screen edge where the recording overlay pops up"
            options: [
                { label: "Bottom", value: "bottom" },
                { label: "Top", value: "top" }
            ]
            defaultValue: "bottom"
        }
    }

    Card {
        visible: settingsRoot.page === "ai"
        title: "Active provider"

        SelectionSetting {
            settingKey: "aiProvider"
            label: "Active provider"
            description: "Which provider AI dictation (toggleAi) uses"
            options: [
                { label: "OpenRouter", value: "openrouter" },
                { label: "Google (Gemini API)", value: "google" }
            ]
            defaultValue: "openrouter"
        }

        StyledText {
            width: parent.width
            text: "AI dictation sends audio to the active provider for transcription and cleanup. Configure either provider below."
            font.pixelSize: Theme.fontSizeSmall
            color: Theme.surfaceVariantText
            wrapMode: Text.WordWrap
        }

        // DTabBar draws its underline ~10px below its own height, outside
        // its layout bounds, so the column reserves no space for it. Wrap it
        // so the card leaves room for the underline plus a margin before the
        // provider fields below.
        Item {
            width: parent.width
            height: providerTabs.height + Theme.spacingL

            DTabBar {
                id: providerTabs
                width: Math.min(320, parent.width)
                model: [
                    { text: "OpenRouter", icon: "hub" },
                    { text: "Google", icon: "cloud" }
                ]
                Component.onCompleted: {
                    currentIndex = PluginService.loadPluginData(settingsRoot.pluginId, "aiProvider", "openrouter") === "google" ? 1 : 0
                }
                onTabClicked: index => currentIndex = index
            }
        }

        // OpenRouter provider tab
        Column {
            width: parent.width
            spacing: Theme.spacingM
            visible: providerTabs.currentIndex === 0

            SecretSetting {
                settingKey: "aiApiKey"
                label: "OpenRouter API key"
                description: "Create one at openrouter.ai/keys. Stored in your login keyring; sent only to openrouter.ai."
                placeholder: "sk-or-v1-…"
                defaultValue: ""
            }

            ModelSelect {
                settingKey: "aiModel"
                label: "Model"
                description: settingsRoot.aiModelsLive
                             ? "Audio-capable models from the OpenRouter catalog — click to search"
                             : "Known audio-capable models (couldn't fetch the live OpenRouter catalog)"
                options: settingsRoot.aiModelOptions
                defaultValue: "google/gemini-3.5-flash"
            }
        }

        // Google (Gemini API) provider tab
        Column {
            width: parent.width
            spacing: Theme.spacingM
            visible: providerTabs.currentIndex === 1

            SecretSetting {
                settingKey: "googleApiKey"
                label: "Google AI Studio API key"
                description: "Free tier available — create one at aistudio.google.com/apikey. Stored in your login keyring; sent only to generativelanguage.googleapis.com."
                placeholder: "AIza…"
                defaultValue: ""
            }

            ModelSelect {
                settingKey: "googleModel"
                label: "Model"
                description: settingsRoot.googleModelsLive
                             ? "Gemini models from your account's catalog — click to search"
                             : "Common Gemini models (the live catalog loads once an API key is set)"
                options: settingsRoot.googleModelOptions
                defaultValue: "gemini-2.5-flash"
            }
        }
    }

    Card {
        visible: settingsRoot.page === "ai"
        title: "Style"

        StringSetting {
            settingKey: "aiStyle"
            label: "Extra style instructions (optional)"
            description: "Appended to the cleanup prompt, e.g. \"British spelling\" or \"keep it casual, no em dashes\""
            placeholder: ""
            defaultValue: ""
        }
    }

    Card {
        visible: settingsRoot.page === "vocabulary"
        title: "Custom vocabulary"

        ListSettingWithInput {
            settingKey: "customWords"
            label: "Custom vocabulary"
            description: "Names, jargon, and unusual spellings the transcriber should know. Fed to whisper as an initial prompt — keep the list short (a few dozen words) for best effect."
            defaultValue: []
            fields: [
                {id: "word", label: "Word or phrase", placeholder: "DankMaterialShell", width: 280, required: true}
            ]
        }
    }

    Card {
        visible: settingsRoot.page === "vocabulary"
        title: "Voice snippets"

        ListSettingWithInput {
            settingKey: "snippets"
            label: "Voice snippets"
            description: "Speak a trigger phrase on its own and the full text is typed instead of the transcript. Works with both local and AI dictation; the whole dictation must match the trigger, ignoring case and punctuation. Use \\n in the text for a line break."
            defaultValue: []
            fields: [
                {id: "trigger", label: "Trigger phrase", placeholder: "sign off", width: 160, required: true},
                {id: "text", label: "Text to type", placeholder: "Best regards,\\nDaniel", width: 300, required: true}
            ]
        }
    }

    Card {
        visible: settingsRoot.page === "advanced"
        title: "Existing server connections"

        StringSetting {
            settingKey: "serverUrl"
            label: "Whisper server URL"
            description: "Base URL of the running whisper-server. CPU threads and GPU are set by the server's own startup flags — language, translate, vocabulary, and the model picked below still apply. After starting or stopping the server, rescan in Detected engines below."
            placeholder: "http://127.0.0.1:8910"
            defaultValue: "http://127.0.0.1:8910"
        }

        StringSetting {
            settingKey: "parakeetServerUrl"
            label: "Parakeet server URL"
            description: "Address of an existing sherpa-onnx offline WebSocket server. Whisperer is a client only; it does not start the server. Requires python3. After saving the address, rescan in Detected engines below, then select parakeet-server in Dictation."
            placeholder: "ws://127.0.0.1:6006"
            defaultValue: "ws://127.0.0.1:6006"
        }

        ToggleSetting {
            settingKey: "parakeetServerFallback"
            label: "Fall back to Whisper.cpp"
            description: "Use Whisper.cpp if parakeet-server is unreachable or fails during transcription. Set up Whisper.cpp and select a downloaded model in Recording & local transcription first."
            defaultValue: false
        }
    }

    Card {
        visible: settingsRoot.page === "advanced"
        title: ""

        BackendDetection {}
    }

    Card {
        visible: settingsRoot.page === "advanced" && settingsRoot.currentBackend !== "whisper-server"
                 && settingsRoot.currentBackend !== "parakeet-server"
        title: "Performance"

        ToggleSetting {
            visible: settingsRoot.currentBackend === "whisper.cpp" && settingsRoot.whisperGpuCapable
            settingKey: "whisperUseGpu"
            label: "Use GPU (Vulkan/CUDA)"
            description: "Offload transcription to the GPU. Integrated GPUs are often slower than the CPU, so benchmark before leaving it on. Off adds --no-gpu."
            defaultValue: false
        }

        SliderSetting {
            // Server backends fix their thread count when the server starts, so
            // the slider only applies to the CLI backends.
            visible: settingsRoot.currentBackend !== "whisper-server"
                     && settingsRoot.currentBackend !== "parakeet-server"
            settingKey: "transcribeThreads"
            label: "CPU threads"
            description: "CPU threads for local transcription (whisper.cpp -t / faster-whisper --threads / Parakeet --num-threads). Capped at this machine's " + settingsRoot.cpuThreads + " hardware threads."
            minimum: 1
            maximum: settingsRoot.cpuThreads
            defaultValue: Math.min(4, settingsRoot.cpuThreads)
            unit: ""
        }
    }
}
