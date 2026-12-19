import SwiftUI

/// Shared by onboarding, the recorder and the menu bar so recovery is available
/// even when the main window is closed.
struct PermissionActions: View {
    @EnvironmentObject private var model: RecorderViewModel
    @State private var showingHelp = false
    let size: GlassPillSize

    var body: some View {
        VStack(spacing: 12) {
            if size != .large && model.hasSoughtPermission {
                Text(model.permissionGuidance)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            GlassPillButton(
                model.permissionActionTitle,
                emphasis: .primaryNeutral,
                size: size,
                isLoading: model.isCheckingPermission
            ) {
                if model.hasSoughtPermission && model.permissionStatus != .checkFailed {
                    model.openSystemSettings()
                } else {
                    model.allowAccess()
                }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(model.isCheckingPermission || model.isReopening)

            if model.hasSoughtPermission {
                HStack(spacing: 16) {
                    if model.permissionStatus == .checkFailed {
                        Button("Open System Settings") { model.openSystemSettings() }
                    } else {
                        Button("Check again") { model.allowAccess() }
                    }
                    Button("Need help?") { showingHelp = true }
                        .popover(isPresented: $showingHelp) { help }
                }
                .buttonStyle(.link)
                .disabled(model.isCheckingPermission || model.isReopening)
            }
        }
    }

    private var help: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Can’t find \(PermissionKind.appName)?")
                .font(.headline)
            Text("Reopen \(PermissionKind.screenCapture.settingsSectionName). If this copy is missing, click + below the upper list and select the app shown in Finder.")
            Button("Show this app in Finder") {
                showingHelp = false
                model.revealAppInFinder()
            }
            Divider()
            Text("Already switched on?")
                .font(.headline)
            Text("Check that the switch is for \(PermissionKind.appName). Choose Check again. If access still hasn’t changed, reopen this copy.")
            Button("Quit and reopen") {
                showingHelp = false
                Task { await model.reopenForPermission() }
            }
            .disabled(!model.canReopenForPermission)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 320)
    }
}
