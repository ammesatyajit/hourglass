//
//  HeatmapRenderProofTests.swift
//  HourglassTests
//
//  OFFSCREEN render proofs for the contribution heatmap / profile card —
//  PNGs via SwiftUI `ImageRenderer`, no app launch, no window. SYNTHETIC
//  data and FICTIONAL names only (never real contacts).
//
//  Gated: these tests XCTSkip unless the HEATMAP_PROOF_DIR environment
//  variable names an output directory. Pass it through xcodebuild with
//  the TEST_RUNNER_ prefix:
//
//      TEST_RUNNER_HEATMAP_PROOF_DIR=/path/to/out \
//      xcodebuild test … -only-testing:HourglassTests/HeatmapRenderProofTests
//
//  Normal test runs therefore stay hermetic and write nothing.
//

import XCTest
import SwiftUI
import AppKit
@testable import Hourglass

@MainActor
final class HeatmapRenderProofTests: XCTestCase {

    // MARK: - Gate

    private func proofDirectory() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["HEATMAP_PROOF_DIR"],
              !path.isEmpty else {
            throw XCTSkip("HEATMAP_PROOF_DIR not set — render proofs are opt-in.")
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - Synthetic data (deterministic, fictional)

    /// SplitMix64 — deterministic across runs/machines.
    private struct SeededRandom {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func int(_ bound: Int) -> Int { Int(next() % UInt64(max(1, bound))) }
    }

    /// ~2.5 years of plausible texting: weekday rhythm, quiet stretches,
    /// occasional 100+ message spike days.
    private func syntheticSeries(calendar: Calendar, seed: UInt64) -> [DailyCount] {
        var rng = SeededRandom(state: seed)
        var comps = DateComponents()
        comps.year = 2024; comps.month = 3; comps.day = 4; comps.hour = 12
        let start = calendar.date(from: comps)!
        let startIdx = ContributionGrid.dayIndex(for: start, calendar: calendar)

        var out: [DailyCount] = []
        var quietUntil = -1
        for offset in 0..<990 {
            if offset < quietUntil { continue }
            // Occasional multi-week dormancy — gives the grid honest gaps.
            if rng.int(100) < 2 { quietUntil = offset + 10 + rng.int(25); continue }
            // ~62% of days have any activity.
            if rng.int(100) < 38 { continue }
            var total = 1 + rng.int(22)
            if rng.int(100) < 4 { total += 90 + rng.int(160) } // spike day
            let sent = total == 0 ? 0 : rng.int(total + 1)
            out.append(DailyCount(
                dayIndex: startIdx + Int32(offset),
                sent: Int32(sent),
                received: Int32(total - sent)
            ))
        }
        return out
    }

    // MARK: - PNG plumbing

    private func writePNG<V: View>(
        _ view: V,
        width: CGFloat,
        colorScheme: ColorScheme,
        to url: URL
    ) throws {
        // Dynamic NSColors (textBackgroundColor etc.) resolve against the
        // app appearance, not just the SwiftUI environment — flip both.
        let previous = NSApp.appearance
        NSApp.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        defer { NSApp.appearance = previous }

        let content = view
            .frame(width: width)
            .environment(\.colorScheme, colorScheme)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            XCTFail("ImageRenderer produced no image for \(url.lastPathComponent)")
            return
        }
        try png.write(to: url)
        XCTAssertGreaterThan(png.count, 10_000, "\(url.lastPathComponent) suspiciously small")
    }

    // MARK: - Proofs

    /// Bare component, light + dark — year view with a forced tooltip so
    /// the hover treatment is visible in a static render.
    func testRenderComponentLightAndDark() throws {
        let dir = try proofDirectory()
        let cal = Calendar.current
        let days = syntheticSeries(calendar: cal, seed: 0xFAB1E)
        let tooltipIdx = days[days.count / 2].dayIndex
        let year = cal.component(
            .year,
            from: ContributionGrid.date(forDayIndex: tooltipIdx, calendar: cal)
        )

        let view = ContributionHeatmap(
            grid: .build(days: days, year: year, calendar: cal),
            forcedTooltipDayIndex: tooltipIdx
        )
        .padding(Space.xl)
        .padding(.bottom, Space.xxl) // room for the tooltip card
        .background(Color.chromeBackground)

        try writePNG(view, width: 880, colorScheme: .light,
                     to: dir.appendingPathComponent("heatmap_component_light.png"))
        try writePNG(view, width: 880, colorScheme: .dark,
                     to: dir.appendingPathComponent("heatmap_component_dark.png"))
    }

    /// The profile card — full `ContactProfileCard` as the Overview
    /// leaderboard's row popover presents it. Fictional person, synthetic
    /// history.
    func testRenderProfilePopup() throws {
        let dir = try proofDirectory()
        let cal = Calendar.current
        let days = syntheticSeries(calendar: cal, seed: 0xC0FFEE)

        let card = ContactProfileCard(
            displayName: "Avery Parker",
            avatarData: nil,
            days: days,
            calendar: cal,
            onSearch: {},
            onClose: {},
            initialYear: 2025,
            forcedTooltipDayIndex: days[days.count / 3].dayIndex
        )
        try writePNG(card, width: 920, colorScheme: .dark,
                     to: dir.appendingPathComponent("heatmap_profile_popup.png"))
        try writePNG(card, width: 920, colorScheme: .light,
                     to: dir.appendingPathComponent("heatmap_profile_popup_light.png"))
    }

    /// The loading + empty states of the card — the two shapes a popover
    /// can present in before the all-time aggregate lands (spinner) and
    /// for a person with no 1:1 history (honest empty note). Pure render
    /// smoke: both must produce a non-trivial image without data.
    func testRenderProfileCardLoadingAndEmptyStates() throws {
        let dir = try proofDirectory()
        let cal = Calendar.current

        let loading = ContactProfileCard(
            displayName: "Avery Parker",
            avatarData: nil,
            days: [],
            calendar: cal,
            isLoading: true,
            onSearch: {},
            onClose: {}
        )
        try writePNG(loading, width: 920, colorScheme: .dark,
                     to: dir.appendingPathComponent("heatmap_profile_loading.png"))

        let empty = ContactProfileCard(
            displayName: "Jordan Blake",
            avatarData: nil,
            days: [],
            calendar: cal,
            isLoading: false,
            onSearch: {},
            onClose: {}
        )
        try writePNG(empty, width: 920, colorScheme: .light,
                     to: dir.appendingPathComponent("heatmap_profile_empty.png"))
    }
}
