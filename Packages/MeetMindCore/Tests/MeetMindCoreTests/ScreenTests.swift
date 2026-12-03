import AppKit
import Foundation
import Testing
@testable import MeetMindCore

/// Renders a slide-like image with a title and KPI text.
private func slide(_ title: String, _ lines: [String]) -> Data {
    let size = NSSize(width: 1280, height: 720)
    let image = NSImage(size: size)
    image.lockFocus()
    NSColor.white.setFill()
    NSRect(origin: .zero, size: size).fill()
    (title as NSString).draw(at: NSPoint(x: 80, y: 600), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 54), .foregroundColor: NSColor.black])
    for (i, line) in lines.enumerated() {
        (line as NSString).draw(at: NSPoint(x: 100, y: 480 - CGFloat(i) * 70), withAttributes: [.font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.darkGray])
    }
    image.unlockFocus()
    let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)!
    return ScreenSources.jpegData(cg)!
}

@Suite("Shared screen")
struct ScreenTests {
    @Test func changeDetectorAnalysesEachSlideOnceAfterItSettles() throws {
        // Same template, different text: must count as a new slide.
        let a = ImageHash.fingerprint(try #require(ScreenSources.cgImage(slide("Q3 results", ["Revenue up 12%"]))))
        let b = ImageHash.fingerprint(try #require(ScreenSources.cgImage(slide("Risks", ["Android failures", "Vendor contract", "Release 7.2"]))))
        print("SLIDE CHANGE \(ImageHash.changedFraction(a, b))")
        #expect(ImageHash.changedFraction(a, b) > 0.01)
        #expect(ImageHash.changedFraction(a, a) == 0)
        var d = ScreenChangeDetector()
        let t = Date()
        do { let r = d.shouldAnalyse(a, at: t); #expect(!r) }              // first frame: wait until stable
        do { let r = d.shouldAnalyse(a, at: t + 3); #expect(r) }           // stable → analyse
        do { let r = d.shouldAnalyse(a, at: t + 6); #expect(!r) }          // unchanged → skip
        do { let r = d.shouldAnalyse(b, at: t + 15); #expect(!r) }         // new slide, still settling
        do { let r = d.shouldAnalyse(b, at: t + 18); #expect(r) }          // settled → analyse
    }

    @Test func ocrReadsSlideText() {
        let text = ScreenSources.ocr(slide("Mobile banking KPIs", ["Failure rate 2.12%", "Android card payments"]))
        #expect(text.contains("2.12"))
        #expect(text.lowercased().contains("android"))
    }

    @Test(.enabled(if: integrationEnabled)) func visionModelDescribesTheSlide() async throws {
        let jpeg = slide("Mobile banking KPIs - October", ["Failure rate: 2.12% (September 1.03%)", "Top error code: E1043", "Most affected: Android card payments"])
        let ocr = ScreenSources.ocr(jpeg)
        let start = ContinuousClock.now
        let description = try await ScreenAnalyzer(client: OllamaClient(), model: "qwen3.5:9b").describe(jpeg: jpeg, ocrText: ocr)
        print("SCREEN (\(start.duration(to: .now))): \(description)")
        #expect(description.contains("2.12"))
        #expect(description.contains("E1043"))
    }

    @Test func onlyTeamsWindowsAreWatched() {
        #expect(ScreenSources.isTeams(bundleID: "com.microsoft.teams2", title: "Chat"))
        #expect(ScreenSources.isTeams(bundleID: "com.google.Chrome", title: "Meeting with Sara | Microsoft Teams"))
        #expect(!ScreenSources.isTeams(bundleID: "com.google.Chrome", title: "Gmail - Inbox"))
        #expect(!ScreenSources.isTeams(bundleID: "com.microsoft.Excel", title: "Teams budget.xlsx"))
        #expect(!ScreenSources.isTeams(bundleID: "com.apple.finder", title: "Microsoft Teams"))
        #expect(!ScreenSources.isTeams(bundleID: nil, title: "Microsoft Teams"))
        // The guest meeting window (browser) is preferred over the Teams app's chat window.
        let guest = ScreenSources.teamsScore(bundleID: "com.google.Chrome", title: "Meeting | Microsoft Teams", area: 1_000_000)
        let app = ScreenSources.teamsScore(bundleID: "com.microsoft.teams2", title: "Chat | Microsoft Teams", area: 4_000_000)
        #expect(guest > app)
    }
}
