import AVFoundation
import XCTest

@MainActor
final class VideoEditorPlaybackTests: XCTestCase {
    /// Rebuilds coalesce on the main queue. Wait for the work enqueued by this edit.
    private func drainEdits() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testVisualEditsKeepTracksAndTimingEditsFollowUndoAndRedo() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = try await RecordingMediaFixture.mixedMovie(in: directory)
        let snapshot = try VideoSourceSnapshot.prepare(url: movie, deleteOnClose: false, workspaceRoot: directory)
        let prepared = try await PreparedVideoSource.load(snapshot)
        let asset = try XCTUnwrap(prepared.asset)
        let document = VideoEditorDocument(prepared: prepared, asset: asset)
        defer {
            if let folder = document.projectDirectory { try? FileManager.default.removeItem(at: folder) }
        }
        let playback = VideoEditorPlayback(document: document)
        defer { playback.tearDown() }
        playback.onError = { XCTFail($0) }
        XCTAssertTrue(playback.player.currentItem?.asset === asset)

        func checkDuration(_ expected: Double, line: UInt = #line) async throws {
            let current = try XCTUnwrap(playback.player.currentItem)
            let duration = try await current.asset.load(.duration)
            XCTAssertEqual(duration.seconds, expected, accuracy: 0.00001, line: line)
        }

        document.edit(.timing) { $0.cuts = [VideoCutSegment(startTime: 0.5, endTime: 0.75)] }
        await drainEdits()
        let cut = try XCTUnwrap(playback.player.currentItem)
        try await checkDuration(1.75)
        let composition = try XCTUnwrap(cut.videoComposition)
        playback.previewScale = 1
        document.edit(.render) { $0.muted.toggle() }
        await drainEdits()
        XCTAssertTrue(playback.player.currentItem === cut)
        XCTAssertFalse(cut.videoComposition === composition)
        XCTAssertEqual(playback.player.isMuted, document.project.muted)
        let audio = try await cut.asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 2)

        // The segment is mutable. Even a render-only notification must not reuse stale tracks.
        document.edit(.render) { $0.cuts[0].endTime = 1 }
        await drainEdits()
        let changed = try XCTUnwrap(playback.player.currentItem)
        XCTAssertFalse(changed === cut)
        try await checkDuration(1.5)
        document.undo()
        await drainEdits()
        try await checkDuration(1.75)
        document.redo()
        await drainEdits()
        try await checkDuration(1.5)
        document.edit(.timing) { $0.cuts.removeAll() }
        await drainEdits()
        XCTAssertTrue(playback.player.currentItem?.asset === asset)

        document.edit(.timing) { $0.freezes = [VideoFreezeSegment(atTime: 1, holdDuration: 0.5)] }
        playback.tearDown()
        await drainEdits()
        XCTAssertNil(playback.player.currentItem)
        playback.rebuild(forceItem: true)
        XCTAssertNil(playback.player.currentItem)
    }
}
