import Foundation

/// How bright the scene is, worked out from the camera's own exposure settings.
enum LightLevel: Int, Codable, Sendable, Comparable {
    case dark, low, good

    static func < (a: LightLevel, b: LightLevel) -> Bool { a.rawValue < b.rawValue }

    /// Rough scene brightness in lux. A dim living room is about 50, an office about 300–500.
    static func lux(aperture: Double, exposure: Double, iso: Double) -> Double? {
        guard aperture > 0, exposure > 0, iso > 0 else { return nil }
        // Exposure value at ISO 100, then the usual light-meter formula (lux = 2.5 × 2^EV).
        return 2.5 * (aperture * aperture / exposure) * (100 / iso)
    }

    init(lux: Double?) {
        // Below about 80 lux the camera needs slow shutter speeds or grainy settings.
        guard let lux else { self = .good; return }
        self = lux < 25 ? .dark : (lux < 80 ? .low : .good)
    }

    var hint: String? {
        switch self {
        case .dark: "Too dark for a good scan — add light"
        case .low: "More light would help"
        case .good: nil
        }
    }
}

/// One thing that may hurt the model, and what to do about it.
struct ScanIssue: Codable, Sendable, Equatable, Identifiable {
    enum Kind: String, Codable, Sendable {
        case light, tooBright, gap, height, blur, plain, fewPhotos
    }

    var kind: Kind
    /// Warnings are worth fixing before building. The rest are tips.
    var isWarning: Bool
    var title: String
    var advice: String

    var id: String { kind.rawValue + title }
}

/// What the check found. Saved with the scan as `scan-check.json`.
struct ScanReport: Codable, Sendable, Equatable {
    var photosChecked: Int
    /// Warnings first.
    var issues: [ScanIssue]

    var hasWarnings: Bool { issues.contains(where: \.isWarning) }

    /// - Parameters:
    ///   - skippedBlurry: photos the app already threw away for being blurry.
    ///   - coverage: missed angles and heights, from `CoverageCheck`.
    init(photos: [PhotoStats], skippedBlurry: Int = 0, light: LightLevel = .good, coverage: [ScanIssue] = []) {
        photosChecked = photos.count
        var found = coverage

        switch light {
        case .dark:
            found.append(.init(kind: .light, isWarning: true, title: "It was too dark",
                               advice: "Turn on more lights or move near a window. Dark photos are grainy and lose detail."))
        case .low:
            found.append(.init(kind: .light, isWarning: false, title: "The light was a bit low",
                               advice: "More soft, even light gives sharper textures."))
        case .good: break
        }

        let blurry = photos.filter(\.isBlurry).count + skippedBlurry
        let taken = photos.count + skippedBlurry
        if blurry >= 3, Double(blurry) >= 0.15 * Double(taken) {
            found.append(.init(kind: .blur, isWarning: true, title: "\(blurry) of \(taken) photos looked blurry",
                               advice: "Move more slowly, and keep the subject still. More light helps too."))
        }
        if share(of: photos, where: \.isPlain) > 0.5 {
            found.append(.init(kind: .plain, isWarning: true, title: "Very little surface detail",
                               advice: "Plain, shiny or see-through surfaces are hard to scan. For an object, a patterned mat under it can help."))
        }
        if share(of: photos, where: \.isTooBright) > 0.3 {
            found.append(.init(kind: .tooBright, isWarning: true, title: "Parts of the photos are pure white",
                               advice: "Avoid direct sun, spotlights and bright windows behind the subject."))
        }
        issues = found.filter(\.isWarning) + found.filter { !$0.isWarning }
    }

    func save(to folder: ScanFolder) {
        // The report is only advice, so a failed save must not stop the scan.
        try? JSONEncoder().encode(self).write(to: folder.scanCheck, options: .atomic)
    }

    static func load(from folder: ScanFolder) -> ScanReport? {
        (try? Data(contentsOf: folder.scanCheck)).flatMap { try? JSONDecoder().decode(ScanReport.self, from: $0) }
    }
}

private func share(of photos: [PhotoStats], where test: (PhotoStats) -> Bool) -> Double {
    photos.isEmpty ? 0 : Double(photos.filter(test).count) / Double(photos.count)
}

/// Finds missed angles and heights.
/// Angles are in degrees from where the scan started, growing toward the scanner's right.
enum CoverageCheck {
    /// A hole this wide shows up in the model.
    static let gapDegrees = 45.0

    struct Gap: Equatable, Sendable {
        var middle: Double
        var width: Double
    }

    /// Every stretch of at least `minimum` degrees without a photo, widest first.
    static func gaps(in angles: [Double], minimum: Double = gapDegrees) -> [Gap] {
        let sorted = angles.map { ($0.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) }.sorted()
        guard let first = sorted.first else { return [Gap(middle: 180, width: 360)] }
        return zip(sorted, sorted.dropFirst() + [first + 360])
            .map { Gap(middle: (($0 + $1) / 2).truncatingRemainder(dividingBy: 360), width: $1 - $0) }
            .filter { $0.width >= minimum }
            .sorted { $0.width > $1.width }
    }

    /// Plain words for a direction, seen from where the scan started.
    static func place(_ degrees: Double) -> String {
        switch degrees {
        case 45..<135: "the side to the right of where you started"
        case 135..<225: "the far side from where you started"
        case 225..<315: "the side to the left of where you started"
        default: "the side where you started"
        }
    }

    private static func gapIssue(_ gaps: [Gap]) -> ScanIssue? {
        guard let widest = gaps.first else { return nil }
        let others = gaps.count > 1 ? " There are \(gaps.count) gaps in total." : ""
        return .init(kind: .gap, isWarning: true, title: "Missed: \(place(widest.middle))",
                     advice: "About \(Int(widest.width.rounded()))° has no photos, so that part may have holes.\(others)")
    }

    private static func angles(_ cells: [CoverageTracker.Cell], ring: Int) -> [Double] {
        cells.filter { $0.ring == ring }.map { (Double($0.slice) + 0.5) * 360 / Double(CoverageTracker.slices) }
    }

    private static func share(_ cells: [CoverageTracker.Cell], ring: Int) -> Double {
        Double(Set(cells.filter { $0.ring == ring }.map(\.slice)).count) / Double(CoverageTracker.slices)
    }

    /// Helper walks around a person. `cells` = spots that have a saved photo.
    static func helper(_ cells: [CoverageTracker.Cell]) -> [ScanIssue] {
        var issues = [gapIssue(gaps(in: angles(cells, ring: 1)))].compactMap { $0 }
        if share(cells, ring: 0) < 0.5 {
            issues.append(.init(kind: .height, isWarning: true, title: "Few photos from low down",
                                advice: "Crouch and walk around once more to catch the legs, chin and under the arms."))
        }
        if share(cells, ring: 2) < 0.5 {
            issues.append(.init(kind: .height, isWarning: true, title: "Few photos from up high",
                                advice: "Hold the phone above your head and walk around once more to catch the hair and shoulders."))
        }
        return issues
    }

    /// Person turns on a chair. Angles come from the timer, so they only show stopped spins and
    /// skipped photos. `fullTurn` is what the photos themselves say (`SpinTurn`); nil = can't tell.
    static func spin(_ cells: [CoverageTracker.Cell], fullTurn: Bool? = nil) -> [ScanIssue] {
        var issues: [ScanIssue] = []
        let missing = gaps(in: angles(cells, ring: 1)).reduce(0) { $0 + $1.width }
        if missing > 0 {
            issues.append(.init(kind: .gap, isWarning: true, title: "Part of the turn is missing",
                                advice: "About \(Int(missing.rounded()))° of the spin has no usable photos. Spin again at the same height to fill it in."))
        } else if fullTurn == false {
            issues.append(.init(kind: .gap, isWarning: true, title: "You may not have turned all the way",
                                advice: "The last photos don't seem to reach your front again. Spin again at the same height, a little faster, until you face the phone. If you're sure you did, you can ignore this."))
        }
        if share(cells, ring: 2) < 0.5 {
            issues.append(.init(kind: .height, isWarning: false, title: "No full raised spin",
                                advice: "Without one, the top of the head may have a hole."))
        }
        return issues
    }

    /// Object scan. `lapDone` is Apple's own check that a full lap was captured; when it says yes, trust it.
    static func object(angles: [Double], heights: [Double], photoCount: Int, lapDone: Bool, flipped: Bool) -> [ScanIssue] {
        var issues: [ScanIssue] = []
        if !lapDone {
            // Without motion data there is no way to say where the gap is.
            let gap = angles.isEmpty ? nil : gapIssue(gaps(in: angles))
            issues.append(gap ?? .init(kind: .gap, isWarning: true, title: "The lap isn't finished",
                                       advice: "Keep walking until the ring around the object is full."))
        }
        if photoCount < 20 {
            issues.append(.init(kind: .fewPhotos, isWarning: true, title: "Only \(photoCount) photos",
                                advice: "Aim for at least 20. More photos give a cleaner model."))
        }
        let sorted = heights.sorted()
        if !flipped, sorted.count >= 10, sorted[sorted.count * 9 / 10] - sorted[sorted.count / 10] < 15 {
            issues.append(.init(kind: .height, isWarning: false, title: "All photos are from one height",
                                advice: "Add a lap from lower or higher to catch the top and the undersides."))
        }
        return issues
    }
}
