//
//  StoreSwiftUI.swift
//  TravelLog
//
//  SwiftUI and actor glue in SwiftData's shape: `@Query`, the
//  `\.modelContext` environment value, `.modelContainer(_:)` and `ModelActor`.
//

import Foundation
import SwiftUI

// MARK: - ModelActor

/// An actor that owns a context. Conformers declare
/// `nonisolated let modelContainer` and `let modelContext` and set both in
/// `init(modelContainer:)`.
nonisolated protocol ModelActor: Actor {
    nonisolated var modelContainer: ModelContainer { get }
    var modelContext: ModelContext { get }
}

// MARK: - Environment

private nonisolated struct ModelContextKey: EnvironmentKey {
    static var defaultValue: ModelContext { ModelContainer.placeholderContext }
}

extension EnvironmentValues {
    nonisolated var modelContext: ModelContext {
        get { self[ModelContextKey.self] }
        set { self[ModelContextKey.self] = newValue }
    }
}

nonisolated extension ModelContainer {
    /// An empty in-memory store for views shown without a container.
    nonisolated(unsafe) static let placeholderContext: ModelContext = {
        // An in-memory open of the bundled schema cannot fail short of OOM.
        let container = try! ModelContainer(for: Schema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return ModelContext(container)
    }()
}

extension View {
    /// Gives the view hierarchy the container's main context.
    @MainActor func modelContainer(_ container: ModelContainer) -> some View {
        environment(\.modelContext, container.mainContext)
    }
}

extension Scene {
    /// Gives the scene's views the container's main context.
    @MainActor func modelContainer(_ container: ModelContainer) -> some Scene {
        environment(\.modelContext, container.mainContext)
    }
}

// MARK: - @Query

/// A live fetch for a view: refetches when its entity changes (any context's
/// save, or an insert or delete in the main context).
@MainActor @propertyWrapper
struct Query<Element: PersistentModel>: DynamicProperty {
    @Environment(\.modelContext) private var modelContext
    @State private var cache = QueryCache<Element>()
    private let descriptor: FetchDescriptor<Element>

    init(_ descriptor: FetchDescriptor<Element>, animation: Animation? = nil) {
        self.descriptor = descriptor
    }

    init(filter: Predicate<Element>? = nil, sort: [SortDescriptor<Element>] = [], animation: Animation? = nil) {
        self.descriptor = FetchDescriptor(predicate: filter, sortBy: sort)
    }

    init<Value: Comparable>(
        filter: Predicate<Element>? = nil, sort keyPath: KeyPath<Element, Value> & Sendable, order: SortOrder = .forward,
        animation: Animation? = nil
    ) {
        self.descriptor = FetchDescriptor(predicate: filter, sortBy: [SortDescriptor(keyPath, order: order)])
    }

    init<Value: Comparable>(
        filter: Predicate<Element>? = nil, sort keyPath: KeyPath<Element, Value?> & Sendable, order: SortOrder = .forward,
        animation: Animation? = nil
    ) {
        self.descriptor = FetchDescriptor(predicate: filter, sortBy: [SortDescriptor(keyPath, order: order)])
    }

    var wrappedValue: [Element] {
        cache.results(in: modelContext, descriptor: descriptor)
    }
}

@MainActor
final class QueryCache<Element: PersistentModel> {
    private var generation = -1
    private weak var context: ModelContext?
    /// The descriptor the results are for (a view can rebuild its query).
    private var fingerprint = ""
    private var results: [Element] = []

    func results(in context: ModelContext, descriptor: FetchDescriptor<Element>) -> [Element] {
        // Reading the generation registers the view with Observation.
        let current = context.container.generations.value(for: Element.entityName)
        let key = String(reflecting: descriptor)
        guard current != generation || self.context !== context || key != fingerprint else { return results }
        do {
            results = try context.fetch(descriptor)
            generation = current
            self.context = context
            fingerprint = key
        } catch {
            // Not cached: the next read tries again.
            results = []
            generation = -1
        }
        return results
    }
}
