import KeyboardWtfCore
import SwiftUI

struct SettingsView: View {
    let environment: AppEnvironment?
    @State private var apiKey = ""
    @State private var keyStatus = "Not configured"
    @State private var jarvisStatus = "Not tested"
    var body: some View {
        if let environment {
            TabView {
                Form {
                    TextField("Assistant name", text: Binding(get: { environment.settings.settings.assistantName }, set: { environment.settings.settings.assistantName = $0 }))
                    Picker("Default delivery", selection: Binding(get: { environment.settings.settings.deliveryMode }, set: { environment.settings.settings.deliveryMode = $0 })) { Text("Type into focused app").tag(DeliveryMode.typeIntoFocusedApp); Text("Copy to clipboard").tag(DeliveryMode.copyToClipboard); Text("Ask each time").tag(DeliveryMode.askEachTime) }
                    Toggle("Auto-execute routine actions", isOn: Binding(get: { environment.settings.settings.autoExecuteRoutineActions }, set: { environment.settings.settings.autoExecuteRoutineActions = $0 }))
                    Toggle("Enable local wake phrase", isOn: Binding(get: { environment.settings.settings.wakePhraseEnabled }, set: { environment.settings.settings.wakePhraseEnabled = $0 })).disabled(true)
                    HStack {
                        Button("Start Orisis") { Task { await environment.coordinator.start(mode: .jarvis) } }
                        Button("Cancel Orisis") { Task { await environment.coordinator.cancel() } }
                        Spacer()
                        Text("Use these to test without a hotkey.").font(.caption).foregroundStyle(.secondary)
                    }
                    Divider()
                    LaunchAtLoginControl(settings: environment.settings, manager: environment.launchAtLogin)
                }.padding().tabItem { Label("General", systemImage: "gear") }
                Form {
                    Picker("Primary provider", selection: Binding(get: { environment.settings.settings.provider }, set: { environment.settings.settings.provider = $0; keyStatus = isConfigured(environment) ? "Configured — restart app to apply provider" : "Not configured" })) {
                        ForEach(AIProvider.allCases, id: \.self) { provider in Text(provider.displayName).tag(provider) }
                    }
                    SecureField("\(environment.settings.settings.provider.displayName) API key", text: $apiKey)
                    HStack { Text(keyStatus).foregroundStyle(.secondary); Spacer(); Button("Save") { saveKey(environment) }; Button("Test Connection") { keyStatus = "Testing…"; Task { do { try await environment.testSelectedProviderConnection(); keyStatus = "Connection succeeded" } catch { keyStatus = error.localizedDescription } } }; Button("Delete", role: .destructive) { deleteKey(environment) } }
                    HStack { Text(jarvisStatus).foregroundStyle(.secondary); Spacer(); Button("Test Orisis Voice") { jarvisStatus = "Testing \(environment.settings.settings.provider.displayName) Live voice…"; Task { do { let bytes = try await environment.testJarvisVoiceConnection(); jarvisStatus = "Live voice succeeded (\(bytes) audio bytes received)" } catch { jarvisStatus = error.localizedDescription } } } }
                    Divider()
                    if environment.settings.settings.provider == .gemini {
                        TextField("Gemini Live model", text: Binding(get: { environment.settings.settings.geminiRealtimeModel }, set: { environment.settings.settings.geminiRealtimeModel = $0 }))
                        TextField("Gemini text/vision model", text: Binding(get: { environment.settings.settings.geminiResponsesModel }, set: { environment.settings.settings.geminiResponsesModel = $0 }))
                    } else {
                        TextField("OpenAI Realtime model", text: Binding(get: { environment.settings.settings.realtimeModel }, set: { environment.settings.settings.realtimeModel = $0 }))
                        TextField("OpenAI Responses model", text: Binding(get: { environment.settings.settings.responsesModel }, set: { environment.settings.settings.responsesModel = $0 }))
                        TextField("OpenAI reasoning model", text: Binding(get: { environment.settings.settings.reasoningModel }, set: { environment.settings.settings.reasoningModel = $0 }))
                    }
                    Text("Gemini is the default provider. Keys are stored in the macOS Keychain and are never shown after saving. Restart ORISIS after changing provider so its live transport is rebuilt.").font(.caption).foregroundStyle(.secondary)
                }.padding().tabItem { Label("AI Provider", systemImage: "key") }
                Form {
                    TextField("Dictation", text: Binding(get: { environment.settings.settings.dictationShortcut }, set: { environment.settings.settings.dictationShortcut = $0 }))
                    TextField("Smart Writing", text: Binding(get: { environment.settings.settings.smartWritingShortcut }, set: { environment.settings.settings.smartWritingShortcut = $0 }))
                    TextField("Orisis", text: Binding(get: { environment.settings.settings.jarvisShortcut }, set: { environment.settings.settings.jarvisShortcut = $0 }))
                    TextField("Cancel", text: Binding(get: { environment.settings.settings.cancelShortcut }, set: { environment.settings.settings.cancelShortcut = $0 }))
                    TextField("Open Settings", text: Binding(get: { environment.settings.settings.settingsShortcut }, set: { environment.settings.settings.settingsShortcut = $0 }))
                    HStack { Text("Stop speaking"); Spacer(); Text("Control + Option + Command + X").foregroundStyle(.secondary) }
                    HStack { Button("Apply hotkeys") { do { try environment.hotkeys.register(environment.settings.settings) } catch { keyStatus = error.localizedDescription } }; Spacer(); Text("Use Control + Option combinations.").font(.caption).foregroundStyle(.secondary) }
                }.padding().tabItem { Label("Hotkeys", systemImage: "command") }
                DataSettingsView(environment: environment).tabItem { Label("Data", systemImage: "externaldrive") }
                BrowserHelperSettingsView(environment: environment).tabItem { Label("Browser", systemImage: "globe") }
                PermissionSettingsView(center: environment.permissionCenter).tabItem { Label("Permissions", systemImage: "checkmark.shield") }
            }.frame(width: 720, height: 520).onAppear { keyStatus = isConfigured(environment) ? "Configured" : "Not configured" }
        } else { Text("keyboard.wtf could not start its local storage.").padding() }
    }
    @MainActor private func saveKey(_ environment: AppEnvironment) { do { try environment.credentials.save(apiKey: apiKey, for: environment.settings.settings.provider); apiKey = ""; keyStatus = "Configured" } catch { keyStatus = "Could not save key" } }
    @MainActor private func deleteKey(_ environment: AppEnvironment) { do { try environment.credentials.delete(for: environment.settings.settings.provider); apiKey = ""; keyStatus = "Not configured" } catch { keyStatus = "Could not delete key" } }
    @MainActor private func isConfigured(_ environment: AppEnvironment) -> Bool { do { return try environment.credentials.apiKey(for: environment.settings.settings.provider)?.isEmpty == false } catch { return false } }
}

private struct DataSettingsView: View {
    let environment: AppEnvironment
    @State private var receipts = [ActionReceipt]()
    @State private var memories = [MemoryItem]()
    @State private var workflows = [Workflow]()
    @State private var status = "Loading…"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Local data").font(.headline)
                Spacer()
                Button("Refresh") { Task { await refresh() } }
                Button("Clear memories", role: .destructive) { Task { try? await environment.memoryStore.clear(); await refresh() } }
            }
            Text("History, memories, and workflows stay on this Mac. API keys remain in Keychain.")
                .font(.caption).foregroundStyle(.secondary)
            List {
                Section("Memories") {
                    if memories.isEmpty { Text("No saved memories.").foregroundStyle(.secondary) }
                    ForEach(memories) { item in
                        HStack {
                            VStack(alignment: .leading) { Text(item.key); Text(item.value).font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            Button("Forget", role: .destructive) { Task { _ = try? await environment.memoryStore.forget(key: item.key); await refresh() } }
                        }
                    }
                }
                Section("Workflows") {
                    if workflows.isEmpty { Text("No saved workflows.").foregroundStyle(.secondary) }
                    ForEach(workflows) { workflow in
                        HStack {
                            VStack(alignment: .leading) { Text(workflow.name); Text(workflow.triggers.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            Button("Delete", role: .destructive) { Task { _ = try? await environment.workflowStore.delete(name: workflow.name); await refresh() } }
                        }
                    }
                }
                Section("Recent actions") {
                    if receipts.isEmpty { Text("No action receipts yet.").foregroundStyle(.secondary) }
                    ForEach(receipts) { receipt in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack { Text(receipt.toolName.rawValue); Spacer(); Text(receipt.success ? "Succeeded" : "Failed").foregroundStyle(receipt.success ? .green : .red) }
                            Text(receipt.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
            }
            Text(status).font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .task { await refresh() }
    }

    @MainActor private func refresh() async {
        do {
            async let loadedReceipts = environment.receiptStore.recent(limit: 30)
            async let loadedMemories = environment.memoryStore.search("")
            async let loadedWorkflows = environment.workflowStore.all()
            receipts = await loadedReceipts
            memories = try await loadedMemories
            workflows = try await loadedWorkflows
            status = "Updated just now"
        } catch { status = "Could not load local data: \(error.localizedDescription)" }
    }
}

private struct LaunchAtLoginControl: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var manager: LaunchAtLoginManager
    @State private var error: String?

    var body: some View {
        Toggle("Launch keyboard.wtf at login", isOn: Binding(
            get: { settings.settings.launchAtLogin },
            set: { enabled in
                settings.settings.launchAtLogin = enabled
                error = manager.setEnabled(enabled)
            }
        ))
        HStack {
            Text(error ?? manager.detail).font(.caption).foregroundStyle(error == nil ? Color.secondary : Color.red)
            Spacer()
            Button("Refresh") { manager.refresh() }
        }
    }
}

private struct BrowserHelperSettingsView: View {
    let environment: AppEnvironment
    @State private var statusText = "Checking…"
    @State private var helperPath = ""
    @State private var error: String?

    var body: some View {
        Form {
            Toggle(
                "Enable browser automation",
                isOn: Binding(
                    get: { environment.settings.settings.browserAutomationEnabled },
                    set: { environment.settings.settings.browserAutomationEnabled = $0 }
                )
            )
            Text(statusText).foregroundStyle(.secondary)
            if !helperPath.isEmpty {
                Text("Helper folder: \(helperPath)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let error {
                Text(error).foregroundStyle(.red).font(.caption)
            }
            HStack {
                Button("Install / Reconnect Helper") { reconnect() }
                Button("Reveal Helper Folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([BrowserNativeHostInstaller.installedExtensionDirectory])
                }
                Button("Refresh Status") { refresh() }
                Spacer()
            }
            Text("1. Click Install / Reconnect Helper.\n2. Open Chrome → chrome://extensions → enable Developer mode.\n3. Load unpacked and choose the revealed helper folder.\n4. Keep a normal http(s) tab open so the helper can heartbeat.\n5. Version must stay \(BrowserHelperProtocol.version).")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Browser automation reuses your existing Chrome window and profile. It never claims success from planner text alone, pauses before checkout/submit/payment, and does not bypass CAPTCHA or login walls.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .onAppear(perform: refresh)
    }

    private func reconnect() {
        do {
            _ = try BrowserNativeHostInstaller.register()
            helperPath = BrowserNativeHostInstaller.installedExtensionDirectory.path
            error = nil
            refresh()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func refresh() {
        helperPath = BrowserNativeHostInstaller.installedExtensionDirectory.path
        let status = environment.browserCoordinator.helperStatus
        if status.commandChannelReady {
            statusText = "Connected · helper \(status.serviceWorkerVersion) · tab \(status.tabId.map(String.init) ?? "—")"
        } else if status.connected {
            statusText = status.lastError.isEmpty ? "Helper connected, waiting for a fresh http(s) tab…" : status.lastError
        } else if BrowserNativeHostInstaller.isRegistered {
            statusText = "Native host registered. Load the unpacked Chrome Helper and open a normal webpage."
        } else {
            statusText = "Native host is not registered yet."
        }
    }
}

private struct PermissionSettingsView: View {
    @ObservedObject var center: PermissionCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Permissions")
                .font(.title2.weight(.semibold))
            Text("Every local rebuild creates a new ad-hoc signature. System Settings can still show an old keyboard.wtf row as allowed while this running copy is not trusted yet.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !center.runningAppPath.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("This running copy")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(center.runningAppPath)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            }

            List(center.records) { record in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(record.kind.rawValue).textCase(.uppercase)
                        Text(record.detail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(statusLabel(record.status))
                        .foregroundStyle(record.status == .authorized ? .green : .orange)
                }
            }
            .frame(minHeight: 240)

            if !center.accessibilityHint.isEmpty {
                Text(center.accessibilityHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("Refresh") { center.refresh() }
                Button("Request Accessibility") { _ = center.requestAccessibilityAccess() }
                Button("Request Screen Recording") { _ = center.requestScreenRecordingAccess() }
                Button("Request Microphone") { center.requestMicrophoneAccess() }
                Spacer()
                Button("Accessibility Settings") { center.openAccessibilitySettings() }
                Button("Screen Recording Settings") { center.openScreenRecordingSettings() }
            }
        }
        .padding()
        .onAppear { center.refresh() }
    }

    private func statusLabel(_ status: PermissionStatus) -> String {
        switch status {
        case .authorized: return "allowed"
        case .denied: return "not trusted yet"
        case .notDetermined: return "not asked"
        case .restricted: return "restricted"
        case .unavailable: return "unavailable"
        case .unknown: return "unknown"
        }
    }
}
