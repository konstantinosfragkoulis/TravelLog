//
//  RememberedCountriesPicker.swift
//  TravelLog
//

import SwiftUI

/// The checklist of countries visited before Travel Log existed (see
/// `RememberedCountriesStorage`). Countries Travel Log has tracked come
/// first and tick too: a country visited both before and with Travel Log
/// counts once, and is no first visit. Every other country follows.
struct RememberedCountriesPicker: View {

    /// ISO codes the app knows from tracked or imported trips: listed first,
    /// so "I had been here before" is one tap.
    let trackedCodes: Set<String>

    @Environment(\.dismiss) private var dismiss
    @State private var searchQuery: String = ""
    @State private var selectableMemo = SearchMemo<ListSearchKey<String>, [(code: String, name: String)]>()
    @State private var indexMemo = SearchMemo<ListSearchKey<String>, ListSearchIndex<String>>()

    private let storage = RememberedCountriesStorage.shared

    /// Every ISO 3166-1 alpha-2 region with a localized name, minus the
    /// tracked set, alphabetized by display name. Computed once per tracked
    /// set and app language.
    private var selectableCountries: [(code: String, name: String)] {
        let key = ListSearchKey(entries: trackedCodes.sorted(), languageTag: AppLanguagePreference.currentTag())
        return selectableMemo.value(for: key) {
            let locale = AppLanguagePreference.currentLocale()
            return Locale.Region.isoRegions
                .map(\.identifier)
                .filter { RememberedCountriesStorage.isValidCode($0) && !trackedCodes.contains($0) }
                .compactMap { code in
                    locale.localizedString(forRegionCode: code).map { (code, $0) }
                }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    /// Codes in either section that match the query (one index over both),
    /// nil when not searching.
    private var matchingCodes: Set<String>? {
        guard !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let codes = selectableCountries.map(\.code) + trackedCodes.sorted()
        let languageTag = AppLanguagePreference.currentTag()
        let index = indexMemo.value(for: ListSearchKey(entries: codes, languageTag: languageTag)) {
            Self.searchIndex(codes: codes, languageTag: languageTag)
        }
        return Set(index.matching(searchQuery))
    }

    var body: some View {
        let matches = matchingCodes
        let filteredCountries: [(code: String, name: String)] = matches.map { codes in
            selectableCountries.filter { codes.contains($0.code) }
        } ?? selectableCountries
        // Tracked countries by name, filtered by the same query, so a search
        // for a country finds it whichever section it is in.
        let locale = AppLanguagePreference.currentLocale()
        let shownTracked = trackedCodes
            .filter { matches?.contains($0) ?? true }
            .map { (code: $0, name: locale.localizedString(forRegionCode: $0) ?? $0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        NavigationStack {
            List {
                if let matches, matches.isEmpty {
                    ContentUnavailableView.search(text: searchQuery.trimmingCharacters(in: .whitespacesAndNewlines))
                } else {
                    if matches == nil {
                        // What to do, first: the one question this list answers.
                        Section {
                            Text(BeforeTravelLogText.intro)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .listRowBackground(Color.clear)
                                .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
                        }
                    }
                    if !shownTracked.isEmpty {
                        Section {
                            ForEach(shownTracked, id: \.code) { entry in
                                row(code: entry.code, name: entry.name)
                            }
                        } header: {
                            Text(String(localized: "remembered-countries.tracked.header", defaultValue: "Visited with Travel Log", comment: "Before Travel Log list section header: countries Travel Log has tracked, which the user can also mark as visited before."))
                        }
                    }

                    Section {
                        ForEach(filteredCountries, id: \.code) { entry in
                            row(code: entry.code, name: entry.name)
                        }
                    } header: {
                        Text(String(localized: "before-travel-log.others.header", defaultValue: "Other Countries", comment: "Before Travel Log list section header: every country not yet visited with Travel Log."))
                    }
                }
            }
            .navigationTitle(BeforeTravelLogText.title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchQuery, prompt: Text("Search countries"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }
}

extension RememberedCountriesPicker {
    /// One country that ticks: a checkmark while it counts as visited before.
    func row(code: String, name: String) -> some View {
        let selected = storage.contains(code)
        return Button {
            storage.toggle(code)
        } label: {
            HStack {
                FlagView(iso: code, size: .regular)
                Text(name)
                    .foregroundStyle(.primary)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                        .fontWeight(.semibold)
                        .accessibilityHidden(true)
                }
            }
        }
        // VoiceOver reads "Country name, selected" rather than the decorations.
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    #if DEBUG
    /// True when `query` finds `code` through the country search both
    /// country pickers use (see `searchIndex(codes:languageTag:)`).
    nonisolated static func matchesSearch(
        code: String,
        query: String,
        languageTag: String = AppLanguagePreference.currentTag()
    ) -> Bool {
        !searchIndex(codes: [code], languageTag: languageTag).matching(query).isEmpty
    }
    #endif

    /// One document per ISO code: the code, English and app-language names
    /// and curated aliases as countries, `countryCodes = [code]`. Country
    /// names in other supported languages ("Grèce"), region words ("europe")
    /// and small typos ("Grece") find it.
    nonisolated static func searchIndex(codes: [String], languageTag: String) -> ListSearchIndex<String> {
        ListSearchIndex(entries: codes, languageTag: languageTag) { code in
            ([], TripSearch.countryAliases(for: [code], languageTag: languageTag), [code])
        }
    }
}

/// The words of "Before Travel Log", the countries visited before the app:
/// one name on the Stats row, the list and the first-visits sheet.
enum BeforeTravelLogText {
    static var title: String {
        String(localized: "before-travel-log.title", defaultValue: "Before Travel Log", comment: "Name of the list of countries the user visited before using the app: Stats row title and list title.")
    }

    static var intro: String {
        String(localized: "before-travel-log.intro", defaultValue: "Tick every country you visited before you started using Travel Log, even ones you have been back to since. They count toward your passport and the globe, and never as first visits.", comment: "Text at the top of the Before Travel Log list, saying what to tick and what ticking does.")
    }
}
