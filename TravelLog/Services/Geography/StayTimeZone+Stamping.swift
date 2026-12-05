//
//  StayTimeZone+Stamping.swift
//  TravelLog
//
//  The zone stamped on a new stay. Apart from `StayTimeZone.swift` because it
//  reads `DataSource`, which the widget extension does not compile.
//

import Foundation

nonisolated extension StayTimeZone {

    /// The identifier to stamp on a new stay.
    ///
    /// - Live observations (`liveSLC`, `foregroundStream`, and the records
    ///   derived from them): the device was physically at the stay, so its
    ///   zone is the stay's zone — exact, DST included. Clustering can run
    ///   hours after capture, on the far side of a flight, so a device zone
    ///   implausible for the stay's place at its start falls back to the
    ///   solar offset below.
    /// - Imported history (photos, Timeline, GPX, JSON without the field):
    ///   nothing records the zone, so derive a fixed offset from longitude.
    ///   Solar time is within an hour or two of the political zone almost
    ///   everywhere, which only matters when a boundary lands inside that
    ///   window around local midnight — and is always closer than the
    ///   importing device's zone for far-away places.
    ///
    /// `isoCountryCode` is the stay's geocoded country, which puts the stay
    /// on its side of the date line (`solarHours`). Without it the side is
    /// unknown, so a device zone plausible on either side is kept.
    static func identifier(
        for source: DataSource,
        longitude: Double,
        isoCountryCode: String?,
        at date: Date,
        deviceZone: TimeZone = .current
    ) -> String {
        guard source.isLiveObservation else {
            return approximateZone(forLongitude: longitude, isoCountryCode: isoCountryCode, at: date).identifier
        }
        guard longitude.isFinite else { return deviceZone.identifier }
        let solar = solarHours(forLongitude: longitude, isoCountryCode: isoCountryCode, at: date)
        let deviceHours = Double(deviceZone.secondsFromGMT(for: date)) / 3600
        var gap = abs(deviceHours - solar)
        if countryCode(isoCountryCode) == nil {
            gap = gap.truncatingRemainder(dividingBy: 24)
            gap = min(gap, 24 - gap)
        }
        return gap <= maxLiveSolarGapHours
            ? deviceZone.identifier
            : zone(forSolarHours: solar).identifier
    }
}
