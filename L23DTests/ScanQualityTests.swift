import CoreGraphics
import Foundation
import ImageIO
import simd
import Testing
import UniformTypeIdentifiers
@testable import L23D

struct PhotoCheckTests {
    private static let width = 800, height = 600

    /// Random gray tiles, optionally smeared sideways and with camera-like noise.
    private func photo(smear: Int = 0, noise: Int = 0) -> [UInt8] {
        var random = SeededRandom(state: 7)
        let tiles = (0..<4096).map { _ in Int.random(in: 40...210, using: &random) }
        let w = Self.width, h = Self.height
        var row = [Int](repeating: 0, count: w)
        var pixels = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w { row[x] = tiles[(y / 25) * 64 + x / 25] }
            for x in 0..<w {
                let span = max(0, x - smear)...min(w - 1, x + smear)
                let value = row[span].reduce(0, +) / span.count
                let grain = noise > 0 ? Int.random(in: -noise...noise, using: &random) : 0
                pixels[y * w + x] = UInt8(max(0, min(255, value + grain)))
            }
        }
        return pixels
    }

    private func stats(_ pixels: [UInt8]) throws -> PhotoStats {
        try #require(PhotoCheck.stats(gray: pixels, width: Self.width, height: Self.height))
    }

    @Test(arguments: [0, 6]) func motionBlurIsCaught(noise: Int) throws {
        let sharp = try stats(photo(noise: noise))
        // Only one direction is smeared, like a phone that moved sideways.
        let smeared = try stats(photo(smear: 6, noise: noise))
        #expect(!sharp.isBlurry)
        #expect(smeared.isBlurry)
    }

    @Test func plainAndBrightPhotos() throws {
        let gray = try stats([UInt8](repeating: 128, count: Self.width * Self.height))
        #expect(gray.isPlain)
        #expect(!gray.isBlurry, "no edges means blur is unknown, not bad")
        let white = try stats([UInt8](repeating: 255, count: Self.width * Self.height))
        #expect(white.isTooBright)
        #expect(white.blownOut == 1)
        let tiles = try stats(photo())
        #expect(!tiles.isPlain)
    }

    @Test func inspectorReadsPhotosAndSkipsBrokenOnes() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "check-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, smear) in [("1.png", 0), ("2.png", 8)] {
            let png = try #require(PersonFrameStore.png(gray: photo(smear: smear), width: Self.width, height: Self.height))
            try png.write(to: folder.appending(path: name))
        }
        try Data("half a photo".utf8).write(to: folder.appending(path: "3.png"))
        let inspector = PhotoInspector()
        let results = await inspector.check(folder)
        #expect(results.map(\.isBlurry) == [false, true])
        #expect(await inspector.check(folder) == results)
    }
}

private struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state ^ (state >> 31)
    }
}

struct CoverageCheckTests {
    private func ring(_ ring: Int, _ slices: some Sequence<Int>) -> [CoverageTracker.Cell] {
        slices.map { .init(ring: ring, slice: $0) }
    }

    @Test func gapsAreFoundAcrossZero() {
        #expect(CoverageCheck.gaps(in: Array(stride(from: 0.0, to: 360, by: 12))).isEmpty)
        #expect(CoverageCheck.gaps(in: Array(stride(from: 30.0, through: 330, by: 10))) == [.init(middle: 0, width: 60)])
        #expect(CoverageCheck.gaps(in: []) == [.init(middle: 180, width: 360)])
        #expect(CoverageCheck.gaps(in: [-10, 350, 710]).first?.width == 360, "same direction, three ways to write it")
    }

    @Test func completeHelperScanIsClean() {
        #expect(CoverageCheck.helper(ring(0, 0..<30) + ring(1, 0..<30) + ring(2, 0..<30)).isEmpty)
    }

    @Test func helperGapNamesTheSide() throws {
        // Slices 5–9 missing: 60–120° = to the right.
        let cells = ring(0, 0..<30) + ring(1, (0..<30).filter { !(5..<10).contains($0) }) + ring(2, 0..<30)
        let issue = try #require(CoverageCheck.helper(cells).first)
        #expect(issue.kind == .gap && issue.isWarning)
        #expect(issue.title.contains("right"))
    }

    /// "Right" in the wording must match the direction the tracker counts in.
    @Test func trackerCountsTowardTheRight() {
        let tracker = CoverageTracker(center: [0, 1, 0], startCamera: [0, 1, 1.5])
        // The camera at +z looks toward -z, so its right is +x.
        guard case .cell(let cell) = tracker.placement(of: [1.5, 1, 0]) else { Issue.record("no cell"); return }
        #expect(CoverageCheck.place((Double(cell.slice) + 0.5) * 12).contains("right"))
    }

    @Test func missingHeightsAreReported() {
        let issues = CoverageCheck.helper(ring(1, 0..<30))
        #expect(issues.map(\.kind) == [.height, .height])
    }

    @Test func stoppedSpinIsReported() throws {
        let issue = try #require(CoverageCheck.spin(ring(1, 0..<15)).first)
        #expect(issue.kind == .gap && issue.isWarning)
        #expect(CoverageCheck.spin(ring(1, 0..<30)).map(\.isWarning) == [false])
        #expect(CoverageCheck.spin(ring(1, 0..<30) + ring(2, 0..<30)).isEmpty)
    }

    @Test func shortTurnIsReported() throws {
        let whole = ring(1, 0..<30) + ring(2, 0..<30)
        let issue = try #require(CoverageCheck.spin(whole, fullTurn: false).first)
        #expect(issue.isWarning && issue.title.contains("all the way"))
        #expect(CoverageCheck.spin(whole, fullTurn: true).isEmpty)
        #expect(CoverageCheck.spin(whole, fullTurn: nil).isEmpty, "no guess when it can't tell")
        #expect(CoverageCheck.spin(ring(1, 0..<15), fullTurn: false).filter { $0.kind == .gap }.count == 1, "one warning, not two")
    }

    @Test func objectLaps() {
        let half = (0..<18).map { Double($0) * 10 }
        let unfinished = CoverageCheck.object(angles: half, heights: [], photoCount: 40, lapDone: false, flipped: false)
        #expect(unfinished.first?.title.contains("left") == true)
        // Apple says the lap is complete: motion-sensor drift must not cause a false alarm.
        #expect(CoverageCheck.object(angles: half, heights: [], photoCount: 40, lapDone: true, flipped: false).isEmpty)
        // No motion data: still says the lap isn't finished.
        #expect(CoverageCheck.object(angles: [], heights: [], photoCount: 40, lapDone: false, flipped: false).first?.kind == .gap)
        let flat = [Double](repeating: 20, count: 30)
        #expect(CoverageCheck.object(angles: half, heights: flat, photoCount: 40, lapDone: true, flipped: false).map(\.kind) == [.height])
        #expect(CoverageCheck.object(angles: half, heights: flat, photoCount: 40, lapDone: true, flipped: true).isEmpty)
        #expect(CoverageCheck.object(angles: half, heights: [], photoCount: 12, lapDone: true, flipped: false).map(\.kind) == [.fewPhotos])
    }

    @Test func facingDirection() {
        #expect(OrbitTracker.direction(facing: [1, 0, 0]).side == 0)
        #expect(abs(OrbitTracker.direction(facing: [0, 1, 0]).side! - 90) < 1e-9)
        #expect(abs(OrbitTracker.direction(facing: simd_normalize([1, 0, -1])).height - 45) < 1e-9)
        #expect(OrbitTracker.direction(facing: [0, 0, -1]).side == nil, "straight down has no side")
    }
}

struct ScanReportTests {
    private let sharp = PhotoStats(blur: 0.2, detail: 0.04, blownOut: 0)
    private let blurry = PhotoStats(blur: 0.8, detail: 0.04, blownOut: 0)

    @Test func goodScanHasNoIssues() {
        // A couple of blurry photos out of many is normal.
        let report = ScanReport(photos: Array(repeating: sharp, count: 40) + [blurry, blurry])
        #expect(report.issues.isEmpty && !report.hasWarnings)
        #expect(report.photosChecked == 42)
    }

    @Test func blurCountsSkippedPhotosToo() {
        let report = ScanReport(photos: Array(repeating: sharp, count: 30), skippedBlurry: 10)
        #expect(report.issues.map(\.kind) == [.blur])
        #expect(report.issues[0].title == "10 of 40 photos looked blurry")
    }

    @Test func warningsComeBeforeTips() {
        let report = ScanReport(photos: Array(repeating: blurry, count: 10), light: .low)
        #expect(report.issues.map(\.isWarning) == [true, false])
        #expect(ScanReport(photos: [sharp], light: .dark).hasWarnings)
    }

    @Test func lightFromCameraSettings() throws {
        // f/1.78, 1/60 s, ISO 800: a dim living room.
        let dim = try #require(LightLevel.lux(aperture: 1.78, exposure: 1.0 / 60, iso: 800))
        #expect((50...70).contains(dim))
        #expect(LightLevel(lux: dim) == .low)
        #expect(LightLevel(lux: LightLevel.lux(aperture: 1.78, exposure: 1.0 / 30, iso: 3200)) == .dark)
        #expect(LightLevel(lux: LightLevel.lux(aperture: 1.78, exposure: 1.0 / 120, iso: 100)) == .good)
        #expect(LightLevel(lux: nil) == .good, "no reading must not cause a warning")
    }

    @Test func savedReportIsClearedByANewCapture() throws {
        let folder = ScanStore.folder(for: UUID(), base: FileManager.default.temporaryDirectory.appending(path: "report-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: folder.root.deletingLastPathComponent()) }
        try folder.create()
        let report = ScanReport(photos: [sharp], light: .low)
        report.save(to: folder)
        #expect(ScanReport.load(from: folder) == report)
        try folder.resetCapture()
        #expect(ScanReport.load(from: folder) == nil)
    }
}
