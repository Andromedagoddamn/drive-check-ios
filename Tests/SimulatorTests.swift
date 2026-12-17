import UniformTypeIdentifiers
import XCTest
import UIKit
@testable import DriveCheck

final class SimulatorTests: XCTestCase {
    @MainActor func testPasteboard() throws {
        for phase in [Phase.passed, .damaged, .disconnected, .cancelled] {
            var report = Report(device: "sim", full: false, target: 256*mib)
            report.mark(phase)
            let saved = try JSONDecoder().decode(Report.self, from: JSONEncoder().encode(report))
            saved.copyToPasteboard()
            XCTAssertEqual(UIPasteboard.general.string, report.log)
        }
    }
    func testReadback() throws {
        let root = FileManager.default.temporaryDirectory
        let engine = Engine(stopped: { false }, update: { _ in })
        let report = engine.run(Report(device: "sim", full: true, target: 2*mib), root: root)
        XCTAssertEqual(report.phase, .waiting)
        let dir = root.appending(path: report.folder)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(engine.run(report, root: root, verify: true).phase, .passed)
        let file = try FileHandle(forWritingTo: dir.appending(path: "block-0.bin"))
        try file.write(contentsOf: Data(repeating: 0, count: 128))
        try file.close()
        XCTAssertEqual(engine.run(report, root: root, verify: true).phase, .damaged)
        var unplug = engine
        unplug.checkIO = { throw DiskError(ENODEV) }
        XCTAssertEqual(unplug.run(report, root: root, verify: true).phase, .disconnected)
    }
}

extension SimulatorTests {
    func testInternalFolderIsRejected() {
        XCTAssertThrowsError(try ExternalVolume(FileManager.default.temporaryDirectory, writing: true)) {
            XCTAssertEqual($0 as? ExternalVolume.Problem, .internalDisk)
        }
    }

    @MainActor func testSwitchingDrivesInvalidatesConfirmation() {
        let model = Model()
        model.reset()
        model.drives = ["A", "B"].map {
            DriveChoice(id: $0, name: $0, free: 500 * mib, url: nil, device: nil)
        }
        model.currentID = "A"
        model.prepareStart()
        model.currentID = "B"
        model.start()
        XCTAssertNotNil(model.issue)
        XCTAssertNil(model.report)
    }
}

extension SimulatorTests {
    @MainActor func testFolderPickerFallback() {
        var cancelled = false
        let picker = FolderPicker { url in cancelled = url == nil }
        let controller = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.makeCoordinator().documentPickerWasCancelled(controller)
        XCTAssertTrue(cancelled)
    }

    @MainActor func testEmptyDiscoveryCanRetry() async {
        let model = Model()
        model.report = nil
        await model.retryDiscovery()
        XCTAssertFalse(model.searching)
        XCTAssertNil(model.report)
        XCTAssertFalse(model.selecting)
    }
}

extension SimulatorTests {
    @MainActor func testUnknownCapacityDoesNotBlockPermissionRequest() {
        let model = Model()
        model.discoveryAvailable = true
        model.authorization = .notDetermined
        model.drives = [DriveChoice(id: "test", name: "USB", free: -1, url: nil, device: nil)]
        model.currentID = "test"
        XCTAssertEqual(model.target, 0)
        XCTAssertTrue(model.canRequestAccess)
        model.authorization = .denied
        XCTAssertFalse(model.canRequestAccess)
    }

    @MainActor func testBackgroundAndDiagnosticLimit() {
        let model = Model()
        for i in 0..<45 { model.recordConnection("event \(i)") }
        XCTAssertEqual(model.connectionEvents.count, 30)
        model.report = Report(device: "sim", full: false, target: mib)
        model.prepareForBackground()
        model.endGrace()
        XCTAssertFalse(model.stopping)
        model.enteredBackground()
        XCTAssertTrue(model.stopping)
    }
}

extension SimulatorTests {
    @MainActor func testFullPlanWithoutQuickLimit() {
        let model = Model()
        model.drives = [DriveChoice(id: "external", name: "USB", free: 16 * 1024 * mib, url: nil, device: nil)]
        model.currentID = "external"
        XCTAssertEqual(model.target, 16220 * mib)
    }

    @MainActor func testMovedFolderCallback() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DriveCheck-test")
        var chosen: URL?
        let picker = FolderPicker(moveFolder: folder) { chosen = $0 }
        let controller = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.makeCoordinator().documentPicker(controller, didPickDocumentsAt: [folder])
        XCTAssertEqual(chosen, folder)
    }
}

extension SimulatorTests {
    @MainActor func testFolderDropGuards() {
        let model = Model()
        model.report = nil
        XCTAssertTrue(model.acceptsFolder)
        model.rejectDrop(code: nil)
        XCTAssertNotNil(model.issue)
        XCTAssertNil(model.selection)
        model.report = Report(device: "sim", full: true, target: mib)
        XCTAssertFalse(model.acceptsFolder)
        model.report?.phase = .waiting
        XCTAssertTrue(model.acceptsFolder)
        model.report?.directFile = "DCIM/100APPLE/IMG_0001.bin"
        XCTAssertFalse(model.acceptsFolder)
    }
}

import SwiftUI

extension SimulatorTests {
    @MainActor func testCancelPendingRereadPreservesSuccess() {
        let model = Model()
        var passed = Report(device: "sim", full: true, target: mib)
        passed.volumeID = "test"
        passed.verified = mib
        passed.written = mib
        passed.mark(.passed)
        model.history = [passed]
        model.report = passed
        model.requestReread()
        XCTAssertTrue(model.pendingReread)
        XCTAssertEqual(model.history.first?.phase, .passed)
        model.stop()
        XCTAssertEqual(model.report?.phase, .passed)
        XCTAssertEqual(model.report?.events, passed.events)
    }

    @MainActor func testBalanceLayoutEvidence() throws {
        #if !DRIVECHECK_SNAPSHOTS
        guard ProcessInfo.processInfo.environment["DRIVECHECK_SNAPSHOTS"] == "1" else {
            throw XCTSkip("Layout evidence is opt-in")
        }
        #endif
        for width: CGFloat in [320, 744] {
            for scheme in [ColorScheme.light, .dark] {
                for size in [DynamicTypeSize.large, .accessibility5] {
                    for phase in [Phase.writing, .reading] {
                        var r = Report(device: "sim", full: true, target: 16 * 1024 * mib)
                        r.driveName = "USB · Архив фотографий и видео"
                        r.volumeSize = 32 * 1024 * mib
                        r.phase = phase
                        r.written = phase == .writing ? 707 * mib : r.target
                        r.writeTime = Double(r.written) / Double(mib) / 5
                        var trace = WriteTrace()
                        for sample in 1...40 {
                            trace.record(bytes: r.written * (sample * 10 + (sample % 4) * 2) / 400, time: r.writeTime * Double(sample) / 40)
                        }
                        r.trace = trace
                        if phase == .reading {
                            r.read = 256 * mib
                            r.verified = r.read
                            r.readTime = 10
                            var readTrace = WriteTrace()
                            for sample in 1...20 {
                                readTrace.record(bytes: r.read * (sample * 10 + (sample % 4) * 2) / 200,
                                                 time: Double(sample) / 2)
                            }
                            r.readTrace = readTrace
                        }
                        let view = Balance(report: r, stopping: false)
                            .padding(16)
                            .fixedSize(horizontal: false, vertical: true)
                            .background(Color(uiColor: .systemBackground))
                            .environment(\.colorScheme, scheme)
                            .environment(\.dynamicTypeSize, size)
                            .environment(\.horizontalSizeClass, width < 600 ? .compact : .regular)
                        let renderer = ImageRenderer(content: view)
                        renderer.proposedSize = ProposedViewSize(width: width, height: nil)
                        let image = try XCTUnwrap(renderer.uiImage)
                        XCTAssertLessThanOrEqual(image.size.width, width + 1)
                        XCTAssertGreaterThan(image.size.height, 100)
                        let shot = XCTAttachment(image: image)
                        shot.name = "Balance-\(phase.rawValue)-\(Int(width))-\(scheme)-\(size)"
                        shot.lifetime = .keepAlways
                        add(shot)
                    }
                }
            }
        }
    }
}
