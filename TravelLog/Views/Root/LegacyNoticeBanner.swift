//
//  LegacyNoticeBanner.swift
//  TravelLog
//
//  Notices about the move from the previous app version, shown above the main
//  tabs: an older Travel Log changed trips after this device updated (another
//  device still on it, or this one after a downgrade), iCloud held other
//  versions of trips this device updated (resolved only by its action), and
//  the one-time "update your other devices" notice. The old-zone monitor and the launch coordinator
//  raise them; the user dismisses them. Both states persist on this device, so
//  a notice survives relaunches until dismissed, and a dismissed notice comes
//  back only for a new occurrence.
//

import SwiftUI

@MainActor @Observable
final class LegacyNoticeCenter {
    /// In display priority order.
    enum Notice: String, CaseIterable, Sendable {
        /// The old CloudKit zone changed, or this device's legacy store did.
        case oldAppActivity
        /// iCloud replaced migrated rows with other versions; the action
        /// ("Use iCloud Versions") resolves it, dismissing does not.
        case iCloudVersionsDiffer
        /// Once after the update, when iCloud sync is on.
        case otherDevices
    }

    static let shared = LegacyNoticeCenter(defaults: .standard)

    private let defaults: UserDefaults
    private var raised: [Notice: String] = [:]
    private var dismissed: [Notice: String] = [:]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        for notice in Notice.allCases {
            raised[notice] = defaults.string(forKey: Self.raisedKey(notice))
            dismissed[notice] = defaults.string(forKey: Self.dismissedKey(notice))
        }
    }

    /// The notice to show, if any.
    var current: Notice? {
        Notice.allCases.first { notice in
            guard let occurrence = raised[notice] else { return false }
            return occurrence != dismissed[notice]
        }
    }

    /// Shows `notice` unless this `occurrence` was already dismissed. Pass a
    /// value that changes only with something new to report (for the monitor,
    /// the time of the newest change it saw); the one-time notice keeps the default.
    func raise(_ notice: Notice, occurrence: String = "once") {
        guard raised[notice] != occurrence else { return }
        raised[notice] = occurrence
        defaults.set(occurrence, forKey: Self.raisedKey(notice))
    }

    func dismiss(_ notice: Notice) {
        guard let occurrence = raised[notice] else { return }
        dismissed[notice] = occurrence
        defaults.set(occurrence, forKey: Self.dismissedKey(notice))
    }

    /// Takes `notice` down without counting it as dismissed (its cause went
    /// away, such as an account change for the old-zone monitor).
    func withdraw(_ notice: Notice) {
        raised[notice] = nil
        defaults.removeObject(forKey: Self.raisedKey(notice))
    }

    private static func raisedKey(_ notice: Notice) -> String { "legacyNotice.\(notice.rawValue).raised_v1" }
    private static func dismissedKey(_ notice: Notice) -> String { "legacyNotice.\(notice.rawValue).dismissed_v1" }
}

/// The strip itself, styled like the other root banners.
struct LegacyNoticeBanner: View {
    let notice: LegacyNoticeCenter.Notice
    /// The notice's action, for notices that have one.
    var onAction: (() -> Void)?
    let onDismiss: () -> Void
    @State private var confirming = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: iconName)
                .font(.title2)
                .foregroundStyle(iconColor)
                .frame(width: 28, height: 28)
                .padding(.top, 2)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.bold())
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let actionTitle, onAction != nil {
                    Button(actionTitle) { confirming = true }
                        .font(.caption.bold())
                        .padding(.top, 2)
                }
            }
            .accessibilityElement(children: .contain)
            .confirmationDialog(actionTitle ?? "", isPresented: $confirming, titleVisibility: .visible) {
                if let actionTitle, let onAction {
                    Button(actionTitle, action: onAction)
                }
            } message: {
                Text(MigrationText.iCloudVersionsDifferConfirm)
            }

            Spacer(minLength: 0)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private var iconName: String {
        switch notice {
        case .oldAppActivity: "exclamationmark.icloud.fill"
        case .iCloudVersionsDiffer: "arrow.triangle.2.circlepath.icloud"
        case .otherDevices: "ipad.and.iphone"
        }
    }

    private var actionTitle: String? {
        switch notice {
        case .iCloudVersionsDiffer: MigrationText.iCloudVersionsDifferAction
        case .oldAppActivity, .otherDevices: nil
        }
    }

    private var iconColor: Color {
        switch notice {
        case .oldAppActivity, .iCloudVersionsDiffer: AppTheme.attention
        case .otherDevices: AppTheme.accent
        }
    }

    private var title: String {
        switch notice {
        case .oldAppActivity: MigrationText.oldAppWarningTitle
        case .iCloudVersionsDiffer: MigrationText.iCloudVersionsDifferTitle
        case .otherDevices: MigrationText.otherDevicesTitle
        }
    }

    private var message: String {
        switch notice {
        case .oldAppActivity: MigrationText.oldAppWarningMessage
        case .iCloudVersionsDiffer: MigrationText.iCloudVersionsDifferMessage
        case .otherDevices: MigrationText.otherDevicesMessage
        }
    }
}
