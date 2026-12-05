//
//  TravelLogApp.swift
//  TravelLog
//
//  Created by Konstantinos Fragkoulis on 26/3/26.
//

import SwiftUI
import TipKit
import os.log

@main
struct TravelLogApp: App {
 
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
 
    @State private var coordinator = LaunchCoordinator.shared

    init() {
        // Before anything can touch the store (idempotent; the delegate's
        // didFinishLaunching calls it too).
        LaunchCoordinator.shared.bootstrap()
        do {
            try Tips.configure([.displayFrequency(.daily)])
        } catch {
            Logger(subsystem: "com.travellog.app", category: "Tips")
                .error("TipKit configuration failed: \(error.localizedDescription)")
        }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if coordinator.isActive {
                    RootView()
                } else {
                    // The one-time move from the SwiftData store, or why it
                    // can't go on. Files and links opened meanwhile wait.
                    MigrationRootView(coordinator: coordinator)
                }
            }
            // SwiftUI otherwise inherits a region-combined Locale that
            // can lose an explicit pt-BR/pt-PT or zh script selection.
            .environment(\.locale, AppLanguagePreference.currentLocale())
        }
        .modelContainer(AppDelegate.modelContainer)
    }
}
