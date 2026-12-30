import AppKit
import SwiftUI

/// v0.37 (PORT-169): Settings → Gateway → Diagnostics (screens ZN1 to ZN3). One switch, the
/// capture row, and a row for the record whenever recording is on or something is kept. The
/// size is asked for again every few seconds while the section is on screen.
struct DiagnosticsSection: View {
    @EnvironmentObject private var model: AppModel
    @State private var askingDelete = false

    private var recording: Binding<Bool> {
        Binding(get: { model.diagnosticsRecording }, set: { model.setDiagnostics($0) })
    }

    var body: some View {
        let row = DiagnosticsPresentation.recordRow(model.diagnostics)
        VStack(alignment: .leading, spacing: 6) {
            SettingsSection(DiagnosticsPresentation.sectionTitle, footnote: DiagnosticsPresentation.footnote) {
                SettingsRow(DiagnosticsPresentation.switchLabel, help: DiagnosticsPresentation.switchHelp) {
                    SettingsSwitch(DiagnosticsPresentation.switchLabel, isOn: recording)
                }
                .disabled(!model.diagnosticsReachable)
                SettingsDivider()
                SettingsRow(
                    DiagnosticsPresentation.captureLabel,
                    help: DiagnosticsPresentation.captureLine(last: model.diagnosticsLastCapture)
                ) {
                    Button {
                        model.captureAppState()
                    } label: {
                        Label(DiagnosticsPresentation.captureButton, systemImage: "camera")
                    }
                    .buttonStyle(SettingsButtonStyle(kind: .quiet))
                }
                if let row {
                    SettingsDivider()
                    SettingsRow(row.title, help: row.detail) {
                        if row.hasRecord {
                            HStack(spacing: 6) {
                                Button {
                                    model.saveDiagnosticsCopy()
                                } label: {
                                    Label(DiagnosticsPresentation.saveButton, systemImage: "square.and.arrow.down")
                                }
                                .buttonStyle(SettingsButtonStyle(kind: .quiet))
                                .disabled(model.diagnosticsSaving)
                                Button(DiagnosticsPresentation.deleteButton) { askingDelete = true }
                                    .buttonStyle(SettingsButtonStyle(kind: .quiet))
                                    .disabled(!model.diagnosticsReachable)
                            }
                        }
                    }
                }
                if let saved = model.diagnosticsSaved {
                    SettingsDivider()
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark").foregroundStyle(Theme.working)
                        Text(DiagnosticsPresentation.savedPrefix).foregroundStyle(Theme.text2)
                        Text(saved.lastPathComponent)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Theme.text2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        Button(DiagnosticsPresentation.showInFinder) {
                            NSWorkspace.shared.activateFileViewerSelecting([saved])
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.accent)
                    }
                    .scaledFont(12)
                    .settingsRowInsets()
                } else if let failed = model.diagnosticsSaveFailed {
                    SettingsDivider()
                    Text(failed).scaledFont(12).foregroundStyle(Theme.wait).settingsRowInsets()
                }
            }
            if model.diagnosticsOffered && !model.diagnosticsReachable {
                Label(DiagnosticsPresentation.unreachable, systemImage: "exclamationmark.circle")
                    .scaledFont(12)
                    .foregroundStyle(Theme.wait)
            }
        }
        .task {
            // Rule 4: the size updates while Settings is open.
            while !Task.isCancelled {
                model.refreshDiagnostics()
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
        .onDisappear { model.diagnosticsSaved = nil }
        .alert(DiagnosticsPresentation.deleteTitle, isPresented: $askingDelete) {
            Button("Cancel", role: .cancel) {}
            Button(DiagnosticsPresentation.deleteConfirm, role: .destructive) { model.deleteDiagnostics() }
        } message: {
            Text(DiagnosticsPresentation.deleteMessage(model.diagnostics))
        }
    }
}
