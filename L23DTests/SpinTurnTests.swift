import CoreGraphics
import Foundation
import Testing
@testable import L23D

struct SpinTurnTests {
    /// A simple "seated person": wide from the front, knees big and low when they point at the phone,
    /// out to one side when turned, and hidden behind the body from the back. Face or hair on top.
    private func drawn(degrees: Double, mask: Bool) -> CGImage {
        let angle = degrees * .pi / 180
        let c = CGContext(
            data: nil, width: 240, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        func fill(_ rect: CGRect, _ r: Double, _ g: Double, _ b: Double) {
            c.setFillColor(mask ? CGColor(red: 1, green: 1, blue: 1, alpha: 1) : CGColor(red: r, green: g, blue: b, alpha: 1))
            c.fillEllipse(in: rect)
        }
        c.setFillColor(mask ? CGColor(red: 0, green: 0, blue: 0, alpha: 1) : CGColor(red: 0.5, green: 0.5, blue: 0.45, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: 240, height: 320))
        let width = 60 + 50 * abs(cos(angle)), knees = 120 + 60 * sin(angle)
        let near = 75 + 25 * cos(angle) // things closer to the phone look bigger
        fill(CGRect(x: knees - near / 2, y: 130 - near, width: near, height: near), 0.2, 0.2, 0.2)
        fill(CGRect(x: 120 - width / 2, y: 90, width: width, height: 140), 0.1, 0.2, 0.7)
        let face = (1 + cos(angle)) / 2
        fill(CGRect(x: 95, y: 220, width: 50, height: 70), 0.1 + 0.7 * face, 0.1 + 0.5 * face, 0.1 + 0.4 * face)
        return c.makeImage()!
    }

    /// Saves a spin the way the app does and returns what the check says.
    private func check(_ turns: [Double], photos: Int = 40) throws -> Bool? {
        let folder = ScanFolder(root: FileManager.default.temporaryDirectory.appending(path: "spin-\(UUID().uuidString)"))
        try folder.create()
        try FileManager.default.createDirectory(at: folder.root.appending(path: "Masks"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder.root) }
        var frames: [PersonCaptureManifest.Frame] = []
        for turn in turns {
            for i in 0..<photos {
                let degrees = turn * Double(i) / Double(photos - 1)
                let index = frames.count + 1
                let frame = PersonCaptureManifest.Frame(
                    index: index, image: "Images/\(index).png", mask: "Masks/\(index).png", depth: nil,
                    depthWidth: 0, depthHeight: 0, cameraTransform: nil, ring: 1, slice: i * 30 / photos
                )
                try #require(ImageCoding.png(drawn(degrees: degrees, mask: false))).write(to: folder.root.appending(path: frame.image))
                try #require(ImageCoding.png(drawn(degrees: degrees, mask: true))).write(to: folder.root.appending(path: frame.mask!))
                frames.append(frame)
            }
        }
        return SpinTurn.isFull(frames, in: folder)
    }

    @Test(arguments: [340.0, 360, 400]) func fullTurnsPass(turn: Double) throws {
        #expect(try check([turn]) == true)
    }

    @Test(arguments: [90.0, 180, 270]) func shortTurnsAreCaught(turn: Double) throws {
        #expect(try check([turn]) == false)
    }

    @Test func oneFullSpinIsEnough() throws {
        #expect(try check([180, 360]) == true)
    }

    @Test func noAnswerWithoutEnoughToGoOn() throws {
        #expect(try check([360], photos: 10) == nil, "too few photos")
        #expect(try check([0]) == nil, "nothing changed at all")
        #expect(SpinTurn.isFull([], in: ScanFolder(root: URL(filePath: "/nowhere"))) == nil)
    }

    @Test func oneOddPhotoDoesNotCount() {
        // Half a turn, but one photo happens to look like the first.
        var curve = (0..<40).map { sin(Double($0) / 39 * .pi / 2) }
        curve[30] = 0.1
        #expect(SpinTurn.isFull(differences: curve) == false)
    }

    @Test func spinsAreSplitWhereTheTimerStartsOver() {
        let frames = [(1, 0), (1, 5), (1, 29), (1, 0), (1, 12), (2, 0), (2, 20)].enumerated().map { i, cell in
            PersonCaptureManifest.Frame(index: i, image: "Images/a.jpg", mask: nil, depth: nil, depthWidth: 0, depthHeight: 0,
                                        cameraTransform: nil, ring: cell.0, slice: cell.1)
        }
        #expect(SpinTurn.spins(in: frames).map(\.count) == [3, 2], "raised spins are left out")
    }
}
