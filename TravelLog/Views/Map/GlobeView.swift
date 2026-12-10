import SwiftUI
import UIKit

/// The visited countries on our own offline globe (NASA Earth imagery,
/// drawn by `GlobeRenderer`), with a flat Mercator map as its other style.
struct GlobeView: View {

    @Environment(\.colorScheme) private var colorScheme

    let visitedCountryCodes: Set<String>
    /// Nil fills the space offered (the full-screen globe): the map runs
    /// under the system bars, square-cornered, and the controls stay inside
    /// the safe area.
    var height: CGFloat? = 300
    /// Shared with the other presentation of the same globe, so the card and
    /// the full-screen view keep one style.
    @Binding var showGlobe: Bool
    /// Where a new globe starts.
    var startCamera: GlobeCamera?
    /// While true the globe is torn down (a stand-in stays), so a covered
    /// card never holds a second globe in memory.
    var isSuspended = false
    /// A single tap on the globe (double taps still zoom); nil keeps taps
    /// for the globe alone.
    var onExpand: (() -> Void)?
    var onCameraChange: ((GlobeCamera) -> Void)?

    @State private var countryPolygons: [CountryPolygonProvider.CountryPolygon] = []
    @State private var countries = GlobeCountries.empty
    @State private var isEarthShown = false

    /// The code set the current `countryPolygons` were filtered for. Gates
    /// the `.task(id:)` below: without it, every Stats re-appearance would
    /// re-await `polygons(for:)`, which re-kicks the FULL ~3.6 MB GeoJSON
    /// parse whenever the app has backgrounded in between (`releaseCache()`
    /// drops the memo on every `.background`), even though this view's
    /// already-filtered subset is still perfectly valid.
    /// The bundle data is immutable, so the only legitimate invalidation is
    /// a change to the code set — exactly what the task id captures.
    @State private var loadedCodes: Set<String>?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            // The background the globe draws, standing in until the Earth is in
            // and while suspended, so the swap reads as the globe resolving.
            LinearGradient(
                colors: [AppTheme.globeBackgroundTop, AppTheme.globeBackgroundBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: isFullScreen ? .all : [])
            .overlay {
                if !isSuspended && !isEarthShown {
                    ProgressView()
                }
            }

            if !isSuspended {
                GlobeMetalView(
                    style: showGlobe ? .globe : .flat,
                    appearance: appearance,
                    countries: countries,
                    startCamera: startCamera ?? .initial,
                    onTap: onExpand,
                    onCameraChange: { onCameraChange?($0) },
                    onReady: { isEarthShown = true }
                )
                .ignoresSafeArea(edges: isFullScreen ? .all : [])

                VStack(spacing: 8) {
                    if let onExpand {
                        Button(action: onExpand) {
                            Label(
                                String(localized: "stats.globe.expand", defaultValue: "Expand map", comment: "Button on the Stats countries globe that opens it full screen."),
                                systemImage: "arrow.up.left.and.arrow.down.right"
                            )
                            .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.glass)
                    }

                    Button {
                        showGlobe.toggle()
                    } label: {
                        Label("Map Style", systemImage: showGlobe ? "map.fill" : "globe.americas.fill")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.glass)
                }
                // One glass control shape, stacked from the corner's top line,
                // larger full screen to match the close button there.
                .buttonBorderShape(.circle)
                .controlSize(isFullScreen ? .large : .regular)
                .padding(12)
            }
        }
        .frame(height: height)
        // The card is rounded; the full-screen globe must not be clipped back
        // to the safe area it extends past.
        .clipShape(.rect(cornerRadius: AppTheme.thumbLarge), isEnabled: !isFullScreen)
        .onChange(of: isSuspended) { if isSuspended { isEarthShown = false } }
        // Bundle geometry is immutable, so IDs capture polygon membership changes.
        .task(id: countryPolygons.map(\.id)) {
            let polygons = countryPolygons
            let rings = await Task.detached(priority: .userInitiated) {
                GlobeCountries.rings(from: polygons)
            }.value
            guard !Task.isCancelled else { return }
            countries = GlobeCountries(generation: countries.generation + 1, rings: rings)
        }
        // Country polygons load asynchronously: this `.task` kicks off the
        // provider's lazy, memoized off-main parse (see
        // `CountryPolygonProvider`).
        .task(id: visitedCountryCodes) {
            // Re-appearance with an unchanged code set is a no-op — the
            // subset in @State is still valid even if the provider's memo
            // was released while backgrounded (see `loadedCodes`).
            if loadedCodes == visitedCountryCodes { return }
            let polygons = await CountryPolygonProvider.polygons(for: visitedCountryCodes)
            // The provider retries released parses for active callers.
            // Cancelled invocations return empty; do not store their result
            // or mark a superseded code set as loaded.
            guard !Task.isCancelled else { return }
            countryPolygons = polygons
            loadedCodes = visitedCountryCodes
        }
    }

    private var isFullScreen: Bool { height == nil }

    /// The accent resolved for this scheme: the fill and border colour.
    private var appearance: GlobeAppearance {
        let isDark = colorScheme == .dark
        let traits = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)
        let resolved = UIColor(Color.accentColor).resolvedColor(with: traits)
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return .standard(isDark: isDark, accent: SIMD3(Float(red), Float(green), Float(blue)))
    }
}

private extension View {
    /// `clipShape`, or nothing at all (not even a bounds clip) when disabled.
    @ViewBuilder
    func clipShape(_ shape: some Shape, isEnabled: Bool) -> some View {
        if isEnabled { clipShape(shape) } else { self }
    }
}
