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
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            GlassPillButton(
                model.permissionStatus == .checkFailed ? "Check again" : "Open System Settings",
                emphasis: .primaryNeutral,
                size: size,
                isLoading: model.isCheckingPermission
            ) {
                if model.permissionStatus == .checkFailed {
                    model.checkAgain()
                } else {
                    model.openSystemSettings()
                }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(model.isCheckingPermission || model.isReopening)

            HStack(spacing: 16) {
                if model.permissionStatus != .checkFailed {
                    Button("Check again") { model.checkAgain() }
                        .disabled(model.isCheckingPermission || model.isReopening)
                }
                Button("Can’t find the app?") { showingHelp = true }
                    .popover(isPresented: $showingHelp) {
                        help
                    }
            }
            .buttonStyle(.link)
        }
    }

    private var help: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Can’t find \(PermissionKind.appName)?")
                .font(.headline)
            Text("Reopen \(PermissionKind.screenCapture.settingsSectionName). If this copy is missing, click + below the upper list and select the app shown in Finder.")
            if model.permissionStatus == .checkFailed {
                Button("Open System Settings") {
                    showingHelp = false
                    model.openSettingsAfterFailedCheck()
                }
            }
            Button("Show this app in Finder") {
                showingHelp = false
                model.revealAppInFinder()
            }
            Divider()
            Text("Already switched on?")
                .font(.headline)
            Text("Choose Check again. If access still hasn’t changed, reopen this copy to refresh its permissions.")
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
