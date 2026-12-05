//
//  MigrationStageVerifier.swift
//  TravelLog
//
//  Checks what SwiftData's lightweight migration did to the working copy:
//  the pre-manifest (source schema) against the post-manifest (V21), given
//  the stage changes LegacyStoreKit computed from the two models. Pure.
//  Ships in the migration release only.
//

import Foundation

nonisolated enum MigrationStageVerifier {
    struct Report: Sendable, Equatable {
        var mismatches: [MigrationMismatch] = []
        /// Entity name -> rows, per manifest.
        var preCounts: [String: Int] = [:]
        var postCounts: [String: Int] = [:]

        var isVerified: Bool { mismatches.isEmpty }
    }

    /// Every V14...V21 stage is additive, so anything else fails closed:
    /// - the post-manifest is V21 and the pre-manifest at the version the
    ///   changes were computed for (the caller passes `stageChanges(from: pre)`);
    /// - no change removes, renames or retypes anything;
    /// - every pre entity survives with the same row count, rows matched by
    ///   `_pk` (lightweight migration keeps Z_PK; the manifests prove it);
    /// - every pre attribute and to-one relationship is bit-equal after;
    /// - every added attribute holds its V21 default (`uniformUnspecified`:
    ///   one value shared by every row), an added to-one relationship nil;
    /// - an added entity is empty, and the post model has nothing else new.
    static func verify(
        pre: LegacyManifest, post: LegacyManifest, changes: [LegacyStoreGateway.EntityChange]
    ) throws(MigrationCheckError) -> Report {
        var report = Report()
        var mismatches: [MigrationMismatch] = []
        func mismatch(_ entity: String, _ column: String, _ count: Int = 1) {
            mismatches.append(MigrationMismatch(entity: entity, column: column, count: count))
        }
        for entity in pre.summary.entities { report.preCounts[entity.name] = entity.rowCount }
        for entity in post.summary.entities { report.postCounts[entity.name] = entity.rowCount }

        if post.schemaVersion != .latest { mismatch("store", "_schema") }

        var addedEntities = Set<String>()
        var addedAttributes: [String: [String: LegacyStoreGateway.Default]] = [:]
        var addedRelationships: [String: Set<String>] = [:]
        for change in changes {
            switch change {
            case .entityAdded(let entity): addedEntities.insert(entity)
            case .attributeAdded(let entity, let attribute, _, let defaultValue):
                addedAttributes[entity, default: [:]][attribute] = defaultValue
            case .relationshipAdded(let entity, let relationship):
                addedRelationships[entity, default: []].insert(relationship)
            case .entityRemoved(let entity): mismatch(entity, "_change")
            case .attributeRemoved(let entity, let attribute): mismatch(entity, attribute)
            case .attributeRenamed(let entity, let from, _): mismatch(entity, from)
            case .attributeChanged(let entity, let attribute): mismatch(entity, attribute)
            case .relationshipRemoved(let entity, let relationship): mismatch(entity, relationship)
            }
        }

        for entity in [pre.summary.entities, post.summary.entities].joined() where entity.rowCount != entity.rawCount {
            mismatch(entity.name, "_count")
        }

        for postEntity in post.summary.entities where pre.summary.entity(named: postEntity.name) == nil {
            if !addedEntities.contains(postEntity.name) { mismatch(postEntity.name, "_entity") }
            if postEntity.rowCount != 0 { mismatch(postEntity.name, "_count", postEntity.rowCount) }
            // The stream, not only the summary, must be empty.
            if let rows = try post.rowCursor(named: postEntity.name) {
                var streamed = 0
                while try rows.next() != nil { streamed += 1 }
                if streamed != 0 { mismatch(postEntity.name, "_row.extra", streamed) }
            }
        }
        for added in addedEntities where pre.summary.entity(named: added) != nil || post.summary.entity(named: added) == nil {
            mismatch(added, "_entity")
        }

        for preEntity in pre.summary.entities {
            guard let postEntity = post.summary.entity(named: preEntity.name) else {
                mismatch(preEntity.name, "_entity")
                continue
            }
            if preEntity.rowCount != postEntity.rowCount {
                mismatch(preEntity.name, "_count", abs(preEntity.rowCount - postEntity.rowCount))
            }
            let plan = columnPlan(
                pre: preEntity, post: postEntity,
                added: addedAttributes[preEntity.name] ?? [:],
                addedRelationships: addedRelationships[preEntity.name] ?? [],
                mismatch: { mismatch(preEntity.name, $0) })
            let streamed = try compareRows(of: preEntity.name, pre: pre, post: post, plan: plan, mismatch: mismatch)
            // Every declared row must be in the file: a truncated stream is
            // not a shorter manifest.
            if streamed.pre != preEntity.rowCount || streamed.post != postEntity.rowCount {
                mismatch(preEntity.name, "_count", abs(streamed.pre - preEntity.rowCount) + abs(streamed.post - postEntity.rowCount))
            }
        }
        report.mismatches = MigrationMismatch.folded(mismatches)
        return report
    }

    /// Which row keys to compare and what an added key must hold.
    private struct ColumnPlan {
        var shared: [String] = []
        var constant: [String: LegacyStoreGateway.Value] = [:]
        var uniform: [String] = []
    }

    private static func columnPlan(
        pre: LegacyStoreGateway.EntityManifest, post: LegacyStoreGateway.EntityManifest,
        added: [String: LegacyStoreGateway.Default], addedRelationships: Set<String>,
        mismatch: (String) -> Void
    ) -> ColumnPlan {
        var plan = ColumnPlan()
        let postAttributes = Dictionary(post.attributes.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let preNames = Set(pre.attributes.map(\.name))
        for attribute in pre.attributes {
            guard let after = postAttributes[attribute.name] else { mismatch(attribute.name); continue }
            if after.type != attribute.type || after.isOptional != attribute.isOptional { mismatch(attribute.name) }
            plan.shared.append(attribute.name)
        }
        for attribute in post.attributes where !preNames.contains(attribute.name) {
            switch added[attribute.name] {
            case .value(let value)?: plan.constant[attribute.name] = value
            case .uniformUnspecified?: plan.uniform.append(attribute.name)
            case nil: mismatch(attribute.name)
            }
        }
        for name in added.keys where postAttributes[name] == nil || preNames.contains(name) { mismatch(name) }

        let preToOne = Set(pre.relationships.filter { !$0.isToMany }.map(\.name))
        let postToOne = Set(post.relationships.filter { !$0.isToMany }.map(\.name))
        let preRelationships = Set(pre.relationships.map(\.name))
        for name in preToOne {
            if postToOne.contains(name) { plan.shared.append(name) } else { mismatch(name) }
        }
        for relationship in post.relationships where !preRelationships.contains(relationship.name) {
            guard addedRelationships.contains(relationship.name) else { mismatch(relationship.name); continue }
            if !relationship.isToMany { plan.constant[relationship.name] = .null }
        }
        for relationship in pre.relationships where !post.relationships.contains(where: { $0.name == relationship.name }) {
            mismatch(relationship.name)
        }
        return plan
    }

    private static func compareRows(
        of name: String, pre: LegacyManifest, post: LegacyManifest, plan: ColumnPlan,
        mismatch: (String, String, Int) -> Void
    ) throws(MigrationCheckError) -> (pre: Int, post: Int) {
        guard let before = try pre.rowCursor(named: name), let after = try post.rowCursor(named: name) else { return (0, 0) }
        var streamed = (pre: 0, post: 0)
        var counts: [String: Int] = [:]
        var uniformValues: [String: LegacyStoreGateway.Value] = [:]
        var preRow = try before.next()
        var postRow = try after.next()
        while preRow != nil || postRow != nil {
            guard let old = preRow, let new = postRow, old.pk == new.pk else {
                // Rows present on one side only (matched by `_pk`).
                if let old = preRow, postRow == nil || old.pk < postRow!.pk {
                    counts["_row.missing", default: 0] += 1
                    streamed.pre += 1
                    preRow = try before.next()
                } else {
                    counts["_row.extra", default: 0] += 1
                    streamed.post += 1
                    postRow = try after.next()
                }
                continue
            }
            streamed.pre += 1
            streamed.post += 1
            for key in plan.shared where old.values[key] == nil || !same(old.values[key], new.values[key]) {
                counts[key, default: 0] += 1
            }
            for (key, expected) in plan.constant where !same(new.values[key], expected) {
                counts[key, default: 0] += 1
            }
            for key in plan.uniform {
                guard let value = new.values[key] else { counts[key, default: 0] += 1; continue }
                if let first = uniformValues[key] {
                    if !same(first, value) { counts[key, default: 0] += 1 }
                } else {
                    uniformValues[key] = value
                }
            }
            preRow = try before.next()
            postRow = try after.next()
        }
        for (column, count) in counts { mismatch(name, column, count) }
        return streamed
    }

    /// Bit-exact: a string by its UTF-8 bytes (Swift's `==` equates
    /// canonically equivalent spellings); doubles and dates already compare
    /// by bit pattern.
    static func same(_ a: LegacyStoreGateway.Value?, _ b: LegacyStoreGateway.Value?) -> Bool {
        if case .string(let x)? = a, case .string(let y)? = b { return x.utf8.elementsEqual(y.utf8) }
        return a == b
    }
}
