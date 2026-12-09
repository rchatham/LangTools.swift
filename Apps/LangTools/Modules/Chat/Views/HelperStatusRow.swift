//
//  HelperStatusRow.swift
//  Chat
//
//  Shows whether the LangTools Helper is running, with a button to launch or install it.
//

#if os(macOS)
import SwiftUI
import AppKit

/// One line of helper status for Settings, with the action that fits it.
public struct HelperStatusRow: View {
    @ObservedObject private var launcher: HelperLauncher

    public init(launcher: HelperLauncher = .shared) {
        self.launcher = launcher
    }

    public var body: some View {
        HStack(spacing: 6) {
            Image(systemName: iconName)
                .foregroundColor(iconColor)
            Text(statusText)
                .foregroundColor(.secondary)
            Spacer()
            if launcher.isLaunching {
                ProgressView().controlSize(.small)
            }
            actionButton
            Button {
                Task { await launcher.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(launcher.isLaunching)
            .help("Check the helper again")
            .accessibilityIdentifier("settings.helperStatus.refresh")
        }
        .font(.caption)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.helperStatus")
        .task { await launcher.refresh() }
    }

    @ViewBuilder
    private var actionButton: some View {
        switch launcher.availability {
        case .stopped:
            Button(launcher.isLaunching ? "Launching…" : "Launch Helper") {
                Task { await launcher.launch() }
            }
            .buttonStyle(.bordered)
            .disabled(launcher.isLaunching)
            .accessibilityIdentifier("settings.helperStatus.launch")
        case .notInstalled:
            Button("Install…") { launcher.prompt = .install }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("settings.helperStatus.install")
        case .running, .unknown, .portInUse:
            EmptyView()
        }
    }

    private var statusText: String {
        switch launcher.availability {
        case .unknown: return "Checking for the \(HelperIdentity.appName)…"
        case .running: return "\(HelperIdentity.appName) is running"
        case .portInUse: return "Another program is using \(HelperLauncher.helperAddress())"
        case .stopped: return "\(HelperIdentity.appName) isn't running"
        case .notInstalled: return "\(HelperIdentity.appName) isn't installed"
        }
    }

    private var iconName: String {
        switch launcher.availability {
        case .unknown: return "circle.dotted"
        case .running: return "checkmark.circle.fill"
        case .stopped: return "pause.circle"
        case .notInstalled, .portInUse: return "exclamationmark.triangle.fill"
        }
    }

    private var iconColor: Color {
        switch launcher.availability {
        case .running: return .green
        case .notInstalled, .portInUse: return .orange
        case .unknown, .stopped: return .secondary
        }
    }
}

/// Asks to launch or install the helper, and reports a launch that didn't work.
private struct HelperLaunchPresentation: ViewModifier {
    @ObservedObject private var launcher = HelperLauncher.shared

    func body(content: Content) -> some View {
        content
            .alert("\(HelperIdentity.appName) isn't running", isPresented: presenting(.launch)) {
                Button("Launch") { Task { await launcher.launch() } }
                Button("Not Now", role: .cancel) { launcher.declinePrompt() }
            } message: {
                Text("Codex account sign-in and worker subagents need the helper. It runs in the menu bar.")
            }
            .alert("\(HelperIdentity.appName) isn't installed", isPresented: presenting(.install)) {
                Button("Copy Build Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(HelperIdentity.buildCommand, forType: .string)
                }
                Button("Open Instructions") { NSWorkspace.shared.open(HelperIdentity.instructionsURL) }
                Button("Not Now", role: .cancel) { launcher.declinePrompt() }
            } message: {
                Text("This copy of LangTools was built without the helper. From a checkout of the repository, build and open it with:\n\n\(HelperIdentity.buildCommand)")
            }
            .alert("\(HelperIdentity.appName) didn't start", isPresented: presentingFailure) {
                Button("OK", role: .cancel) { launcher.prompt = nil }
            } message: {
                Text(failureMessage)
            }
    }

    /// Presents while `prompt` is this one. The buttons clear it; this only catches
    /// the system dismissing the alert.
    private func presenting(_ prompt: HelperPrompt) -> Binding<Bool> {
        Binding(
            get: { launcher.prompt == prompt },
            set: { presented in
                if presented == false, launcher.prompt == prompt { launcher.prompt = nil }
            }
        )
    }

    private var presentingFailure: Binding<Bool> {
        Binding(
            get: { if case .failed = launcher.prompt { return true } else { return false } },
            set: { presented in
                if presented == false, case .failed = launcher.prompt { launcher.prompt = nil }
            }
        )
    }

    private var failureMessage: String {
        if case .failed(let message) = launcher.prompt { return message }
        return ""
    }
}

public extension View {
    /// Presents the app's questions about launching or installing the LangTools Helper.
    func helperLaunchPresentation() -> some View {
        modifier(HelperLaunchPresentation())
    }
}
#endif
