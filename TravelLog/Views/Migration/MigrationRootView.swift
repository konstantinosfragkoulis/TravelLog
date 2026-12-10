//
//  MigrationRootView.swift
//  TravelLog
//
//  The app's only screen while the store is not active (plan 1.2): the
//  one-time update's progress, the iCloud check on a fresh install, the
//  space screen, and the failure screen with its actions. Nothing here reads
//  the store. A trip or backup file opened meanwhile waits in
//  `OpenedFileHold` and opens with the main tabs.
//

import SwiftUI

struct MigrationRootView: View {
    let coordinator: LaunchCoordinator

    /// When the iCloud check started; Continue Without iCloud Data appears
    /// after `probeContinueDelay`.
    @State private var probingSince: Date?
    @State private var showsContinueWithoutCloud = false
    @State private var confirmsContinueWithoutCloud = false

    static let probeContinueDelay: TimeInterval = 120

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemBackground))
            .onOpenURL { url in
                guard OpenedFile.kind(of: url) != .other else { return }
                OpenedFileHold.pending = url
            }
            .task(id: coordinator.state == .probingCloud) {
                guard coordinator.state == .probingCloud else {
                    probingSince = nil
                    showsContinueWithoutCloud = false
                    return
                }
                let since = probingSince ?? Date()
                probingSince = since
                let remaining = Self.probeContinueDelay - Date().timeIntervalSince(since)
                if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
                guard !Task.isCancelled else { return }
                showsContinueWithoutCloud = true
            }
    }

    @ViewBuilder
    private var content: some View {
        switch coordinator.state {
        case .probingCloud:
            MigrationStatusView(
                systemImage: "icloud",
                title: MigrationText.probingTitle,
                message: MigrationText.probingDetail,
                showsProgress: true
            ) {
                if showsContinueWithoutCloud {
                    Button(MigrationText.probingContinue) {
                        confirmsContinueWithoutCloud = true
                    }
                    .buttonStyle(.bordered)
                }
            }
            .alert(MigrationText.probingContinueConfirmTitle, isPresented: $confirmsContinueWithoutCloud) {
                Button(MigrationText.probingContinueConfirmButton, role: .destructive) {
                    coordinator.continueWithoutCloudData()
                }
                Button(MigrationText.cancel, role: .cancel) {}
            } message: {
                Text(MigrationText.probingContinueConfirmMessage)
            }
        case .failed(_, .diskSpace), .failed(_, .full):
            MigrationStatusView(
                systemImage: "externaldrive.badge.exclamationmark",
                title: MigrationText.spaceTitle,
                message: coordinator.failedOpeningUpdatedStore
                    ? MigrationText.spaceOpenMessage : MigrationText.spaceMessage(needed: neededSpace),
                showsProgress: false
            ) {
                if coordinator.showsFailureActions {
                    MigrationFailureActions(coordinator: coordinator)
                }
            }
        case .failed where coordinator.showsFailureActions:
            MigrationFailureView(coordinator: coordinator)
        case .resolving, .waitingForFirstUnlock, .pending, .failed, .deferredFailed, .active:
            // A retryable failure retries by itself: it reads as progress
            // until it has failed three times in a row.
            MigrationStatusView(
                systemImage: "suitcase.rolling",
                title: MigrationText.progressTitle,
                message: MigrationText.progressDetail,
                showsProgress: true
            ) {
                EmptyView()
            }
        }
    }

    /// The preflight's need (four times the family plus 50 MB), formatted.
    private var neededSpace: String {
        let record = (try? coordinator.environment.stateStore.load()) ?? nil
        let family = record?.source?.totalBytes ?? 0
        return ByteCountFormatter.string(fromByteCount: 4 * family + 50_000_000, countStyle: .file)
    }
}

/// The failure screen (plan 1.2): what happened and the actions.
struct MigrationFailureView: View {
    let coordinator: LaunchCoordinator

    var body: some View {
        MigrationStatusView(
            systemImage: "exclamationmark.triangle",
            title: title,
            message: message,
            showsProgress: false
        ) {
            MigrationFailureActions(coordinator: coordinator)
        }
    }

    private var code: MigrationFailureCode? {
        if case .failed(_, let code) = coordinator.state { return code }
        return nil
    }

    private var title: String {
        if code == .unsupportedLegacyVersion { return MigrationText.guardTitle }
        return coordinator.failedOpeningUpdatedStore ? MigrationText.openFailedTitle : MigrationText.failedTitle
    }

    private var message: String {
        switch code {
        case .unsupportedLegacyVersion: MigrationText.guardMessage
        case .storeMissingOrMismatched: MigrationText.storeMismatchMessage
        default: MigrationText.failedMessage
        }
    }
}

/// Try Again, Send Update Report, Save Pre-Update Backup and (unless the
/// source must never be left behind) Continue Without Older Trips.
struct MigrationFailureActions: View {
    let coordinator: LaunchCoordinator

    @State private var artifacts: MigrationUpdateArtifacts?
    @State private var confirmsContinueWithout = false

    var body: some View {
        VStack(spacing: 12) {
            Button {
                coordinator.retry()
            } label: {
                Text(MigrationText.retry).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            if let artifacts {
                ShareLink(item: artifacts.report, preview: SharePreview(MigrationUpdateReport.fileName)) {
                    Label(MigrationText.sendReport, systemImage: "doc.text")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                if let backup = artifacts.preUpdateBackupURL {
                    ShareLink(item: backup) {
                        Label(MigrationText.saveBackup, systemImage: "archivebox")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }

            if coordinator.canContinueWithoutOlderTrips {
                Button(role: .destructive) {
                    confirmsContinueWithout = true
                } label: {
                    Text(MigrationText.continueWithout).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderless)
                .padding(.top, 8)
            }
        }
        .task(id: coordinator.state) {
            artifacts = await Task.detached { MigrationReceiptStore.shared.artifacts() }.value
        }
        .alert(MigrationText.continueWithoutConfirmTitle, isPresented: $confirmsContinueWithout) {
            Button(MigrationText.continueWithoutConfirmButton, role: .destructive) {
                coordinator.continueWithoutOlderTrips()
            }
            Button(MigrationText.cancel, role: .cancel) {}
        } message: {
            Text(MigrationText.continueWithoutConfirmMessage)
        }
    }
}

/// Icon, title, message, an optional spinner and actions, centred.
struct MigrationStatusView<Actions: View>: View {
    let systemImage: String
    let title: String
    let message: String
    let showsProgress: Bool
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Image(systemName: systemImage)
                    .font(.system(size: 52, weight: .regular))
                    .foregroundStyle(.tint)
                    .symbolRenderingMode(.hierarchical)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text(message)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if showsProgress {
                    ProgressView()
                        .controlSize(.large)
                        .padding(.top, 4)
                }
                actions()
                    .padding(.top, 12)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 48)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center)
    }
}
