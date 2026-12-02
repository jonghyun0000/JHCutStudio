import Foundation
import JHCutCore

// MARK: - Voice cleanup (U7, 2026-10-31)

extension EditorModel {
    /// A clip whose sound can be cleaned: footage with sound on a picture track, or an audio clip.
    var voiceCleanupSelection: (Track, Clip, MediaAsset)? {
        guard let (track, clip) = selected, clip.title == nil, let id = clip.assetID, let asset = project.assets.first(where: { $0.id == id }),
              asset.supported, asset.kind == .audio || (asset.kind == .video && asset.hasAudio) else { return nil }
        return (track, clip, asset)
    }

    var voiceCleanupProblem: String? {
        guard VoiceIsolation.isAvailable else { return UIL10n.text("이 Mac에서는 음성 분리 기능을 쓸 수 없습니다.") }
        guard let (track, clip, _) = voiceCleanupSelection else { return UIL10n.text("소리가 있는 영상 또는 오디오 클립을 선택하세요.") }
        guard !track.isLocked else { return UIL10n.text("잠긴 트랙입니다. 잠금을 해제하세요.") }
        guard clip.sourceDuration.seconds <= VoiceIsolation.maximumSeconds else { return UIL10n.text("음성 정리는 한 번에 20분까지 합니다. 클립을 나눈 뒤 실행하세요.") }
        if track.kind != .audio, project.sequence.tracks.flatMap(\.clips).contains(where: { $0.connection?.parentID == clip.id && $0.title == nil }) {
            return UIL10n.text("이미 분리된 오디오가 있습니다. 분리된 오디오 클립을 선택한 뒤 실행하세요.")
        }
        return nil
    }

    /// Makes a cleaned copy of the selected clip's sound (background noise removed by Apple's on-device voice isolation)
    /// and uses it in place of the original sound in one Undo step. The source file is never changed.
    func cleanVoice(options: VoiceCleanupOptions) {
        guard !busyDocument else { return }
        if let problem = voiceCleanupProblem { error = problem; return }
        guard let (track, clip, asset) = voiceCleanupSelection else { return }
        let url = asset.resolvedURL(relativeTo: mediaBaseURL), snapshot = project, folder = generatedMediaRoot
        pausePlayback(); stopAudition(); error = nil
        productivityBusy = true; productivityStatus = UIL10n.format("ui.voice.progress", 0)
        let ticket = beginAsyncJob(.productivity)
        productivityTask = Task {
            defer { finishAsyncJob(ticket) }
            let destination = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-voice-" + UUID().uuidString + ".mov")
            var applied = false
            defer { if !applied { GeneratedMediaRegistry.discard(destination) } }
            do {
                try validateAsyncJob(ticket)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let identity = try await EditorSourceIdentity.capture(url)
                let report = try await VoiceIsolation.process(url: url, sourceStart: clip.sourceStart, duration: clip.sourceDuration, destination: destination, options: options) { [weak self] fraction in
                    Task { @MainActor in self?.acceptProductivityProgress(UIL10n.format("ui.voice.progress", Int(fraction * 100)), ticket: ticket) }
                }
                try Task.checkCancellation()
                let record = try await GeneratedMediaRegistry.register(file: destination, purpose: .voiceCleanup, projectID: snapshot.id, jobID: ticket.id,
                                                                       sourceName: asset.name, sourceSHA256: asset.contentHash,
                                                                       sourceStart: clip.sourceStart.seconds, sourceDuration: clip.sourceDuration.seconds)
                var cleaned = try await MediaImporter.inspect(url: destination)
                guard cleaned.supported else { throw ProjectError(cleaned.issue ?? UIL10n.text("정리한 소리 파일을 읽지 못했습니다.")) }
                cleaned.name = asset.name + " · 음성 정리"; cleaned.contentHash = record.sha256
                try await checkpointAsyncJob(ticket, "voice.beforeApply")
                try await identity.validate(); try validateAsyncJob(ticket)
                guard project == snapshot else { throw ProjectError(UIL10n.text("작업 중 프로젝트가 바뀌었습니다. 다시 시도하세요.")) }
                // The cleaned file keeps the source's timeline, so the clip keeps its own source times.
                let command: EditCommand
                if track.kind == .audio {
                    var value = clip; value.assetID = cleaned.id
                    command = .batch([.addAsset(cleaned), .updateClip(trackID: track.id, clip: value)])
                } else {
                    var scratch = EditorHistory(project: snapshot)
                    try scratch.apply(.addAsset(cleaned))
                    try scratch.apply(.separateAudio(trackID: track.id, clipID: clip.id))
                    var sequence = scratch.project.sequence
                    guard let ti = sequence.tracks.firstIndex(where: { $0.clips.contains { $0.connection?.parentID == clip.id && $0.title == nil } }),
                          let ci = sequence.tracks[ti].clips.firstIndex(where: { $0.connection?.parentID == clip.id && $0.title == nil }) else { throw ProjectError(UIL10n.text("분리한 소리를 찾지 못했습니다.")) }
                    sequence.tracks[ti].clips[ci].assetID = cleaned.id
                    sequence.tracks[ti].clips[ci].name = clip.name + " · " + UIL10n.text("음성 정리")
                    command = .batch([.addAsset(cleaned), .replaceSequence(sequence)])
                }
                guard perform(command) else { return }
                applied = true
                message = UIL10n.format("ui.voice.done", Double(report.delaySamples) / report.sampleRate * 1000, report.gainDB)
                productivityStatus = message
            } catch {
                guard ownsAsyncJob(ticket) else { return }
                if Task.isCancelled || error is CancellationError { message = UIL10n.text("음성 정리 취소됨 · 프로젝트와 파일은 바뀌지 않았습니다.") }
                else { self.error = error.localizedDescription; message = UIL10n.text("음성 정리 실패 · 프로젝트는 바뀌지 않았습니다.") }
                productivityStatus = message
            }
        }
    }
}
