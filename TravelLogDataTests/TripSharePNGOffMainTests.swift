//
//  TripSharePNGOffMainTests.swift
//  TravelLogDataTests
//
//  Share staging encodes its card images off the main actor. The bytes
//  must be the ones `pngData()` gave on the main actor, for opaque and
//  translucent drawings at the card's scale. Fictional drawing only.
//

import Foundation
import Testing
import UIKit
@testable import TravelLog

@MainActor
struct TripSharePNGOffMainTests {

    private static func drawing(opaque: Bool) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = TripShareCardContent.scale
        format.opaque = opaque
        return UIGraphicsImageRenderer(size: CGSize(width: 120, height: 150), format: format).image { context in
            UIColor.systemTeal.withAlphaComponent(opaque ? 1 : 0.5).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 150))
            UIColor(red: 1, green: 0.4, blue: 0.1, alpha: 0.6).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 10, y: 20, width: 90, height: 70))
            ("Placeville" as NSString).draw(
                at: CGPoint(x: 8, y: 110),
                withAttributes: [.font: UIFont.boldSystemFont(ofSize: 18), .foregroundColor: UIColor.white])
        }
    }

    @Test("the card's PNG off the main actor is the main actor's, byte for byte", arguments: [true, false])
    func sameBytes(opaque: Bool) async throws {
        let image = Self.drawing(opaque: opaque)
        let onMain = try #require(image.pngData())
        let offMain = try #require(await TripShareStaging.pngData(image))
        #expect(offMain == onMain)
    }
}
