//
//  StoreSchemaSQL.swift
//  TravelLog
//
//  The store's SQL schema as an ordered list of migrations, applied by
//  `PRAGMA user_version`. A shipped migration is frozen: change the schema by
//  appending one. `StoreSchemaCheck` (DEBUG) verifies the tables match the
//  models' column lists.
//

import Foundation

nonisolated enum StoreSchemaSQL {
    /// Migration N moves the database from user_version N to N + 1.
    static let migrations: [String] = [
        // 1: the first SQLite schema (SwiftData V21 shape). Every table: "pk",
        // the immutable row identity behind PersistentIdentifier (AUTOINCREMENT,
        // never reused), and "id", the model's UUID: unique, but changeable.
        // No foreign keys: the context applies delete rules and logs them, and
        // a trip_id whose trip doesn't exist (yet) reads as no trip. TEXT
        // compares with the SWIFT collation (Swift String semantics).
        """
CREATE TABLE "hex_visit" (
    "pk" INTEGER PRIMARY KEY AUTOINCREMENT,
    "id" BLOB NOT NULL UNIQUE,
    "h3_index" TEXT NOT NULL COLLATE SWIFT,
    "first_visited" REAL NOT NULL,
    "last_visited" REAL NOT NULL,
    "visit_count" INTEGER NOT NULL,
    "locality" TEXT COLLATE SWIFT,
    "country" TEXT COLLATE SWIFT,
    "iso_country_code" TEXT COLLATE SWIFT,
    "center_latitude" REAL NOT NULL,
    "center_longitude" REAL NOT NULL
) STRICT;

CREATE TABLE "hidden_photo" (
    "pk" INTEGER PRIMARY KEY AUTOINCREMENT,
    "id" BLOB NOT NULL UNIQUE,
    "local_identifier" TEXT NOT NULL COLLATE SWIFT,
    "cloud_identifier" TEXT COLLATE SWIFT,
    "trip_id" BLOB NOT NULL,
    "hidden_at" REAL NOT NULL
) STRICT;

CREATE TABLE "home" (
    "pk" INTEGER PRIMARY KEY AUTOINCREMENT,
    "id" BLOB NOT NULL UNIQUE,
    "label" TEXT NOT NULL COLLATE SWIFT,
    "latitude" REAL NOT NULL,
    "longitude" REAL NOT NULL,
    "radius_km" REAL NOT NULL,
    "locality" TEXT COLLATE SWIFT,
    "administrative_area" TEXT COLLATE SWIFT,
    "country" TEXT COLLATE SWIFT,
    "iso_country_code" TEXT COLLATE SWIFT,
    "started_at" REAL NOT NULL,
    "ended_at" REAL
) STRICT;

CREATE TABLE "home_area_override" (
    "pk" INTEGER PRIMARY KEY AUTOINCREMENT,
    "id" BLOB NOT NULL UNIQUE,
    "kind_raw" TEXT NOT NULL COLLATE SWIFT,
    "center_latitude" REAL NOT NULL,
    "center_longitude" REAL NOT NULL,
    "radius_km" REAL NOT NULL,
    "home_id" BLOB,
    "source_trip_name" TEXT COLLATE SWIFT,
    "created_at" REAL NOT NULL
) STRICT;

CREATE TABLE "location_ping" (
    "pk" INTEGER PRIMARY KEY AUTOINCREMENT,
    "id" BLOB NOT NULL UNIQUE,
    "timestamp" REAL NOT NULL,
    "latitude" REAL NOT NULL,
    "longitude" REAL NOT NULL,
    "horizontal_accuracy" REAL NOT NULL,
    "altitude" REAL,
    "vertical_accuracy" REAL,
    "h3_index_res6" TEXT NOT NULL COLLATE SWIFT,
    "locality" TEXT COLLATE SWIFT,
    "sub_locality" TEXT COLLATE SWIFT,
    "administrative_area" TEXT COLLATE SWIFT,
    "country" TEXT COLLATE SWIFT,
    "iso_country_code" TEXT COLLATE SWIFT,
    "is_geocoded" INTEGER NOT NULL,
    "is_processed" INTEGER NOT NULL,
    "source_raw" TEXT NOT NULL COLLATE SWIFT
) STRICT;

CREATE TABLE "photo_import_state" (
    "pk" INTEGER PRIMARY KEY AUTOINCREMENT,
    "id" BLOB NOT NULL UNIQUE,
    "started_at" REAL NOT NULL,
    "completed_at" REAL,
    "status_raw" TEXT NOT NULL COLLATE SWIFT,
    "total_asset_count" INTEGER NOT NULL,
    "processed_asset_count" INTEGER NOT NULL,
    "accepted_ping_count" INTEGER NOT NULL,
    "watermark_creation_date" REAL,
    "watermark_local_identifier" TEXT COLLATE SWIFT,
    "last_error" TEXT COLLATE SWIFT,
    "last_updated" REAL NOT NULL,
    "cancel_requested" INTEGER NOT NULL,
    "origin_device_id" TEXT NOT NULL COLLATE SWIFT
) STRICT;

CREATE TABLE "pinned_photo" (
    "pk" INTEGER PRIMARY KEY AUTOINCREMENT,
    "id" BLOB NOT NULL UNIQUE,
    "local_identifier" TEXT NOT NULL COLLATE SWIFT,
    "cloud_identifier" TEXT COLLATE SWIFT,
    "trip_id" BLOB NOT NULL,
    "pinned_at" REAL NOT NULL
) STRICT;

CREATE TABLE "planned_trip" (
    "pk" INTEGER PRIMARY KEY AUTOINCREMENT,
    "id" BLOB NOT NULL UNIQUE,
    "event_external_identifier" TEXT COLLATE SWIFT,
    "event_local_identifier" TEXT NOT NULL COLLATE SWIFT,
    "title" TEXT NOT NULL COLLATE SWIFT,
    "start_date" REAL NOT NULL,
    "end_date" REAL NOT NULL,
    "is_all_day" INTEGER NOT NULL,
    "location_text" TEXT COLLATE SWIFT,
    "resolved_latitude" REAL,
    "resolved_longitude" REAL,
    "resolved_locality" TEXT COLLATE SWIFT,
    "resolved_country" TEXT COLLATE SWIFT,
    "resolved_iso_country_code" TEXT COLLATE SWIFT,
    "distance_from_home_km" REAL,
    "confidence_raw" TEXT NOT NULL COLLATE SWIFT,
    "signals_raw" TEXT NOT NULL COLLATE SWIFT,
    "status_raw" TEXT NOT NULL COLLATE SWIFT,
    "matched_trip_id" BLOB,
    "forecast_weather_data" BLOB,
    "created_at" REAL NOT NULL,
    "last_seen_at" REAL NOT NULL
) STRICT;

CREATE TABLE "routine_place" (
    "pk" INTEGER PRIMARY KEY AUTOINCREMENT,
    "id" BLOB NOT NULL UNIQUE,
    "label" TEXT NOT NULL COLLATE SWIFT,
    "latitude" REAL NOT NULL,
    "longitude" REAL NOT NULL,
    "radius_meters" REAL NOT NULL,
    "is_active" INTEGER NOT NULL,
    "started_at" REAL NOT NULL,
    "ended_at" REAL
) STRICT;

CREATE TABLE "stay" (
    "pk" INTEGER PRIMARY KEY AUTOINCREMENT,
    "id" BLOB NOT NULL UNIQUE,
    "start_time" REAL NOT NULL,
    "end_time" REAL NOT NULL,
    "duration_minutes" INTEGER NOT NULL,
    "centroid_latitude" REAL NOT NULL,
    "centroid_longitude" REAL NOT NULL,
    "locality" TEXT COLLATE SWIFT,
    "administrative_area" TEXT COLLATE SWIFT,
    "country" TEXT COLLATE SWIFT,
    "iso_country_code" TEXT COLLATE SWIFT,
    "sub_locality" TEXT COLLATE SWIFT,
    "metro_name" TEXT COLLATE SWIFT,
    "island_name" TEXT COLLATE SWIFT,
    "weather_data" BLOB,
    "avg_temperature_c" REAL,
    "weather_condition_raw" TEXT COLLATE SWIFT,
    "precipitation_mm" REAL,
    "day_key" REAL,
    "transit_from_previous_raw" TEXT COLLATE SWIFT,
    "distance_from_previous_km" REAL,
    "steps_walked" INTEGER,
    "is_airport" INTEGER NOT NULL,
    "h3_index_res6" TEXT NOT NULL COLLATE SWIFT,
    "ping_count" INTEGER NOT NULL,
    "distance_from_home_km" REAL NOT NULL,
    "category_raw" TEXT NOT NULL COLLATE SWIFT,
    "user_overridden" INTEGER NOT NULL,
    "temporary_home_id" BLOB,
    "temporary_home_revision" INTEGER,
    "continues_previous_trip" INTEGER NOT NULL,
    "trip_id" BLOB,
    "order_in_trip" INTEGER,
    "ping_ids_string" TEXT NOT NULL COLLATE SWIFT,
    "source_raw" TEXT NOT NULL COLLATE SWIFT,
    "time_zone_identifier" TEXT COLLATE SWIFT
) STRICT;

CREATE TABLE "temporary_home" (
    "pk" INTEGER PRIMARY KEY AUTOINCREMENT,
    "id" BLOB NOT NULL UNIQUE,
    "label" TEXT NOT NULL COLLATE SWIFT,
    "latitude" REAL NOT NULL,
    "longitude" REAL NOT NULL,
    "radius_km" REAL NOT NULL,
    "locality" TEXT COLLATE SWIFT,
    "administrative_area" TEXT COLLATE SWIFT,
    "country" TEXT COLLATE SWIFT,
    "iso_country_code" TEXT COLLATE SWIFT,
    "started_at" REAL NOT NULL,
    "ended_at" REAL,
    "time_zone_identifier" TEXT COLLATE SWIFT,
    "created_at" REAL NOT NULL,
    "modified_at" REAL NOT NULL,
    "removed_at" REAL,
    "coverage_revision" INTEGER NOT NULL,
    "kept_trip_ids" TEXT NOT NULL COLLATE SWIFT
) STRICT;

CREATE TABLE "trip" (
    "pk" INTEGER PRIMARY KEY AUTOINCREMENT,
    "id" BLOB NOT NULL UNIQUE,
    "start_date" REAL NOT NULL,
    "end_date" REAL,
    "is_complete" INTEGER NOT NULL,
    "custom_name" TEXT COLLATE SWIFT,
    "destination_summary" TEXT NOT NULL COLLATE SWIFT,
    "country_codes" TEXT NOT NULL COLLATE SWIFT,
    "ai_generated_title" TEXT COLLATE SWIFT,
    "title_source_revision" BLOB,
    "ai_generated_summary" TEXT COLLATE SWIFT,
    "summary_generated_at" REAL,
    "summary_generation_version" INTEGER,
    "summary_source_raw" TEXT COLLATE SWIFT,
    "classified_by_ai" INTEGER NOT NULL,
    "user_edited" INTEGER NOT NULL,
    "kept_by_temporary_home" INTEGER NOT NULL,
    "source_raw" TEXT NOT NULL COLLATE SWIFT
) STRICT;

CREATE TABLE "trip_title_variant" (
    "pk" INTEGER PRIMARY KEY AUTOINCREMENT,
    "id" BLOB NOT NULL UNIQUE,
    "language_tag" TEXT NOT NULL COLLATE SWIFT,
    "title" TEXT NOT NULL COLLATE SWIFT,
    "source_title" TEXT NOT NULL COLLATE SWIFT,
    "source_revision" BLOB,
    "generation_version" INTEGER NOT NULL,
    "updated_at" REAL NOT NULL,
    "trip_id" BLOB
) STRICT;

CREATE TABLE "visit" (
    "pk" INTEGER PRIMARY KEY AUTOINCREMENT,
    "id" BLOB NOT NULL UNIQUE,
    "arrival_date" REAL NOT NULL,
    "departure_date" REAL,
    "latitude" REAL NOT NULL,
    "longitude" REAL NOT NULL,
    "horizontal_accuracy" REAL NOT NULL,
    "received_at" REAL NOT NULL,
    "stay_id" BLOB,
    "is_processed" INTEGER NOT NULL
) STRICT;

CREATE TABLE "year_wrapped" (
    "pk" INTEGER PRIMARY KEY AUTOINCREMENT,
    "id" BLOB NOT NULL UNIQUE,
    "year" INTEGER NOT NULL,
    "generated_at" REAL NOT NULL,
    "viewed_at" REAL,
    "stats_data" BLOB,
    "year_narrative" TEXT COLLATE SWIFT,
    "year_narrative_source_raw" TEXT COLLATE SWIFT,
    "weather_coverage" REAL NOT NULL,
    "transit_coverage" REAL NOT NULL
) STRICT;

CREATE INDEX "location_ping_timestamp" ON "location_ping"("timestamp");
CREATE INDEX "stay_start_time" ON "stay"("start_time");
CREATE INDEX "stay_trip_id" ON "stay"("trip_id");
CREATE INDEX "trip_title_variant_trip_id" ON "trip_title_variant"("trip_id");
-- Natural keys: one row per H3 cell and per Wrapped year (the
-- deduplicators' merge keys), so two devices can't mint twins.
CREATE UNIQUE INDEX "hex_visit_h3_index" ON "hex_visit"("h3_index");
CREATE UNIQUE INDEX "year_wrapped_year" ON "year_wrapped"("year");
CREATE INDEX "visit_arrival_date" ON "visit"("arrival_date");
CREATE INDEX "visit_stay_id" ON "visit"("stay_id");
CREATE INDEX "planned_trip_start_date" ON "planned_trip"("start_date");
CREATE INDEX "hidden_photo_trip_id" ON "hidden_photo"("trip_id");
CREATE INDEX "pinned_photo_trip_id" ON "pinned_photo"("trip_id");
CREATE INDEX "trip_start_date" ON "trip"("start_date");

CREATE TABLE "change_log" (
    "seq" INTEGER PRIMARY KEY AUTOINCREMENT,
    "entity" TEXT NOT NULL,
    "pk" INTEGER NOT NULL,
    -- The row's UUID after the change; "previous_id" is set when it changed.
    "id" BLOB NOT NULL,
    "previous_id" BLOB,
    "op" INTEGER NOT NULL,
    "columns" INTEGER NOT NULL,
    "origin" INTEGER NOT NULL,
    "at" REAL NOT NULL
) STRICT;

-- Per-database facts: "store_id" (16 random bytes, the identity a change
-- token carries) and "pruned_through" (the newest change_log seq removed).
CREATE TABLE "store_meta" (
    "key" TEXT PRIMARY KEY NOT NULL,
    "value" ANY
) STRICT;
INSERT INTO "store_meta" ("key", "value") VALUES ('store_id', randomblob(16)), ('pruned_through', 0);
""",
        // 2: iCloud sync bookkeeping (StoreSync.swift). Every row gets its
        // delete/recreate generation; deleted rows leave a tombstone that
        // outlives change_log pruning. change_log op 4 marks a UUID a row
        // gave up (logged before the update that took the new one). The
        // record metadata and engine state are per iCloud account and zone.
        """
ALTER TABLE "hex_visit" ADD COLUMN "sync_generation" INTEGER NOT NULL DEFAULT 0;
ALTER TABLE "hidden_photo" ADD COLUMN "sync_generation" INTEGER NOT NULL DEFAULT 0;
ALTER TABLE "home" ADD COLUMN "sync_generation" INTEGER NOT NULL DEFAULT 0;
ALTER TABLE "home_area_override" ADD COLUMN "sync_generation" INTEGER NOT NULL DEFAULT 0;
ALTER TABLE "location_ping" ADD COLUMN "sync_generation" INTEGER NOT NULL DEFAULT 0;
ALTER TABLE "photo_import_state" ADD COLUMN "sync_generation" INTEGER NOT NULL DEFAULT 0;
ALTER TABLE "pinned_photo" ADD COLUMN "sync_generation" INTEGER NOT NULL DEFAULT 0;
ALTER TABLE "planned_trip" ADD COLUMN "sync_generation" INTEGER NOT NULL DEFAULT 0;
ALTER TABLE "routine_place" ADD COLUMN "sync_generation" INTEGER NOT NULL DEFAULT 0;
ALTER TABLE "stay" ADD COLUMN "sync_generation" INTEGER NOT NULL DEFAULT 0;
ALTER TABLE "temporary_home" ADD COLUMN "sync_generation" INTEGER NOT NULL DEFAULT 0;
ALTER TABLE "trip" ADD COLUMN "sync_generation" INTEGER NOT NULL DEFAULT 0;
ALTER TABLE "trip_title_variant" ADD COLUMN "sync_generation" INTEGER NOT NULL DEFAULT 0;
ALTER TABLE "visit" ADD COLUMN "sync_generation" INTEGER NOT NULL DEFAULT 0;
ALTER TABLE "year_wrapped" ADD COLUMN "sync_generation" INTEGER NOT NULL DEFAULT 0;

CREATE TABLE "sync_tombstone" (
    "entity" TEXT NOT NULL,
    "id" BLOB NOT NULL,
    "deleted_at" REAL NOT NULL,
    "generation" INTEGER NOT NULL,
    PRIMARY KEY ("entity", "id")
) STRICT, WITHOUT ROWID;

CREATE TABLE "sync_record_metadata" (
    "user_record_name" TEXT NOT NULL,
    "zone_name" TEXT NOT NULL,
    "record_name" TEXT NOT NULL,
    "entity" TEXT NOT NULL,
    "row_id" BLOB NOT NULL,
    "system_fields" BLOB NOT NULL,
    "unknown_payload" BLOB,
    "server_generation" INTEGER NOT NULL,
    "blocked_payload" BLOB,
    -- JSON array of column names.
    "blocked_local_dirty" TEXT NOT NULL,
    PRIMARY KEY ("user_record_name", "zone_name", "record_name")
) STRICT, WITHOUT ROWID;
CREATE INDEX "sync_record_metadata_blocked" ON "sync_record_metadata"("user_record_name", "zone_name")
    WHERE "blocked_payload" IS NOT NULL;

-- "active" marks the scope that saved its state last: change_log is never
-- pruned past its outbox cursor.
CREATE TABLE "sync_state" (
    "user_record_name" TEXT NOT NULL,
    "zone_name" TEXT NOT NULL,
    "engine_state" BLOB,
    "outbox_cursor" INTEGER NOT NULL,
    "bookkeeping" BLOB,
    "active" INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY ("user_record_name", "zone_name")
) STRICT, WITHOUT ROWID;
""",
        // 3: partial indexes, no row changes. The ping work queues (rows not
        // yet geocoded or clustered) and the live reentry cursor (the newest
        // raw live ping) were full-table scans on every wake, pass and
        // launch. Fetches bind a Bool with `IS ?` and a source with
        // `IS ? COLLATE SWIFT`: SQLite uses a partial index for such a bound
        // term, re-planning the statement when the bound value decides it.
        // The cursor index is in the fetch's exact order (newest first, then
        // row order), so it stops at the first row.
        """
CREATE INDEX "location_ping_ungeocoded_timestamp" ON "location_ping"("timestamp")
    WHERE "is_geocoded" IS 0;
CREATE INDEX "location_ping_ungeocoded_h3_index_res6" ON "location_ping"("h3_index_res6")
    WHERE "is_geocoded" IS 0;
CREATE INDEX "location_ping_unprocessed_timestamp" ON "location_ping"("timestamp")
    WHERE "is_processed" IS 0;
CREATE INDEX "location_ping_live_newest" ON "location_ping"("timestamp" DESC, "pk")
    WHERE ("source_raw" IS 'liveSLC' COLLATE SWIFT) OR ("source_raw" IS 'foregroundStream' COLLATE SWIFT);
""",
    ]

    static var currentVersion: Int { migrations.count }
}
