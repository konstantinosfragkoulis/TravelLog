import Foundation
import os.log

enum WidgetSupport {

    static let appGroupIdentifier = "group.com.kfragkoulis.TravelLog"

    /// The app's selected per-app language, mirrored at app launch. The
    /// widget process can have a different preferred localization, so every
    /// preformatted timeline string must use this locale explicitly.
    static var appLanguageTag: String {
        AppLanguagePreference.mirroredTag(appGroupIdentifier: appGroupIdentifier)
            ?? AppLanguagePreference.currentTag()
    }

    static var appLocale: Locale {
        AppLanguagePreference.locale(for: appLanguageTag)
    }

    /// Resolve a widget-catalog resource for the mirrored app language even
    /// when the extension process itself follows the system language.
    static func localizedString(
        _ key: String,
        defaultValue: String,
        languageTag: String? = nil
    ) -> String {
        let tag = languageTag ?? appLanguageTag
        return AppLanguagePreference.localizedString(
            key: key,
            defaultValue: defaultValue,
            languageTag: tag)
    }

    static func localizedFormat(
        _ key: String,
        defaultValue: String,
        arguments: [CVarArg],
        languageTag: String? = nil
    ) -> String {
        let tag = languageTag ?? appLanguageTag
        let format = localizedString(
            key,
            defaultValue: defaultValue,
            languageTag: tag
        )
        return String(
            format: format,
            locale: AppLanguagePreference.locale(for: tag),
            arguments: arguments
        )
    }

    static func formatInteger(_ value: Int, locale: Locale? = nil) -> String {
        value.formatted(
            IntegerFormatStyle<Int>.number
                .locale(locale ?? appLocale)
                .grouping(.never)
        )
    }

    /// The app's last snapshot (`SharedWidgetSnapshot`), or nil when it has
    /// written none yet (a refresh can precede the app's first launch) or the
    /// file cannot be read. Providers then render their redacted
    /// placeholders and retry on `retryDate`; nil is never an empty history.
    /// Read afresh on every call: the file is small and the app replaces it
    /// in one rename, and a cached copy would outlive the app's next write
    /// when WidgetKit reuses this process.
    static func snapshot(for widget: String) -> SharedWidgetSnapshot? {
        guard let url = SharedWidgetSnapshot.fileURL(appGroupIdentifier: appGroupIdentifier) else {
            logger.error("\(widget, privacy: .public): no App Group container.")
            return nil
        }
        do {
            guard let snapshot = try SharedWidgetSnapshot.read(from: url) else {
                logger.info("\(widget, privacy: .public): the app has not written a snapshot yet.")
                return nil
            }
            return snapshot
        } catch {
            logReadFailure(widget, error)
            return nil
        }
    }

    private static let logger = Logger(subsystem: "com.travellog.app", category: "WidgetSnapshot")

    /// Soon-retry timeline date for a missing or unreadable snapshot, or a
    /// section the app could not read (the app's next write heals it, so
    /// don't wait the regular 6 hours to show real data): the redacted
    /// placeholder must not stand until the next midnight or 6-hour reload.
    static var retryDate: Date {
        Calendar.current.date(byAdding: .minute, value: 15, to: .now) ?? Date.now.addingTimeInterval(900)
    }

    /// The snapshot could not be read. The provider shows its redacted
    /// placeholder and retries on `retryDate`.
    static func logReadFailure(_ widget: String, _ error: any Error) {
        logger.error("\(widget, privacy: .public) read failed: \(String(describing: error), privacy: .private)")
    }

    /// Refresh date for day-granularity widgets (day counts / countdowns):
    /// the displayed value only changes at the local day boundary, so the
    /// reload is scheduled just past the next local midnight instead of a
    /// fixed hour offset — a fixed offset drifts against midnight and leaves
    /// the day number one-day stale for hours every day.
    /// A minute of slack keeps the render safely on the new day.
    static func nextDayBoundaryRefresh(after date: Date) -> Date {
        if let midnight = Calendar.current.nextDate(
            after: date,
            matching: DateComponents(hour: 0, minute: 0, second: 0),
            matchingPolicy: .nextTime
        ) {
            return midnight.addingTimeInterval(60)
        }
        return date.addingTimeInterval(12 * 3600)
    }
}

/// The app's `localizedRendererString` (Models/YearWrapped.swift), which
/// `DateRangeText` calls: the models are not in this target, so the same
/// lookup is declared here. Keep the two identical.
nonisolated func localizedRendererString(
    localized key: StaticString,
    defaultValue: String.LocalizationValue,
    bundle: LocalizedStringResource.BundleDescription?,
    locale: Locale
) -> String {
    let catalogBundle = bundle ?? .atURL(Bundle.main.bundleURL)
    return String(localized: LocalizedStringResource(
        key,
        defaultValue: defaultValue,
        locale: locale,
        bundle: catalogBundle
    ))
}
