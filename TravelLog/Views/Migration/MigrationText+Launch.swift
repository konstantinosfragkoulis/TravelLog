//
//  MigrationText+Launch.swift
//  TravelLog
//
//  The launch screens' text that WP8's `MigrationText` does not carry: the
//  confirmation before starting without the trips saved in iCloud.
//

import Foundation

extension MigrationText {
    static var probingContinueConfirmTitle: String {
        String(localized: "migration.probing.continue.confirm.title", defaultValue: "Continue Without iCloud Data?",
               comment: "Title of the confirmation before starting Travel Log without the trips an earlier version saved in iCloud, while iCloud can't be reached.")
    }

    static var probingContinueConfirmMessage: String {
        String(localized: "migration.probing.continue.confirm.message", defaultValue: "Travel Log will start with no trips. Trips an earlier version saved in iCloud aren't deleted.",
               comment: "Message of the confirmation before starting without the trips an earlier version saved in iCloud: the app starts empty; nothing in iCloud is deleted.")
    }

    static var probingContinueConfirmButton: String {
        String(localized: "migration.probing.continue.confirm.button", defaultValue: "Start Without Them",
               comment: "Destructive button that confirms starting Travel Log without the trips saved in iCloud by an earlier version.")
    }

    static var cancel: String {
        String(localized: "common.cancel", defaultValue: "Cancel", comment: "Generic cancel button.")
    }
}
