import Foundation
import CoreGraphics
import JHCutCore

// MARK: - Shorts candidates (U3, 2026-10-31)

extension EditorModel {
    /// The selected clip when it is footage on the main video track.
    var shortsSelection: (Track, Clip, MediaAsset)? {
        guard let (track, clip) = selected, track.kind == .video, clip.title == nil, let id = clip.assetID,
              let asset = project.assets.first(where: { $0.id == id }), asset.kind == .video else { return nil }
        return (track, clip, asset)
    }

    var shortsAnalysisCoversSelection: Bool {
        guard let record = shortsAnalysis, record.projectID == project.id, let (_, clip, asset) = shortsSelection, asset.id == record.assetID else { return false }
        return record.signals.sourceStart <= clip.sourceStart && record.signals.sourceStart + record.signals.duration >= clip.sourceStart + clip.sourceDuration
    }

    /// Measures speech level, sound events and scene changes of the selected clip (read-only, cancellable).
    func analyzeShorts() {
        guard !busyDocument else { return }
        guard let (_, clip, asset) = shortsSelection else { error = UIL10n.text("쇼츠 후보는 메인 영상 트랙의 영상 클립을 선택한 뒤 찾습니다."); return }
        guard clip.sourceDuration.seconds <= SceneDetector.maximumSeconds else { error = UIL10n.text("쇼츠 후보는 한 번에 2시간까지 분석합니다. 클립을 나눈 뒤 분석하세요."); return }
        let url = asset.resolvedURL(relativeTo: mediaBaseURL), projectID = project.id
        pausePlayback(); stopAudition(); error = nil
        productivityBusy = true; productivityStatus = UIL10n.format("ui.shorts.progress", 0)
        let ticket = beginAsyncJob(.productivity)
        productivityTask = Task {
            defer { finishAsyncJob(ticket) }
            do {
                try validateAsyncJob(ticket)
                let identity = try await EditorSourceIdentity.capture(url)
                let signals = try await ShortsFinder.analyze(url: url, sourceStart: clip.sourceStart, duration: clip.sourceDuration) { [weak self] fraction in
                    Task { @MainActor in self?.acceptProductivityProgress(UIL10n.format("ui.shorts.progress", Int(fraction * 100)), ticket: ticket) }
                }
                try Task.checkCancellation()
                try await checkpointAsyncJob(ticket, "shorts.beforeApply")
                try await identity.validate(); try validateAsyncJob(ticket)
                guard project.id == projectID else { return }
                shortsAnalysis = ShortsAnalysisRecord(signals: signals, assetID: asset.id, projectID: projectID)
                message = UIL10n.text(signals.soundEvents.isEmpty ? "쇼츠 후보 분석 완료 · 소리 분류기는 사용할 수 없어 웃음·박수는 제외했습니다." : "쇼츠 후보 분석 완료 · 길이와 키워드를 바꿔도 다시 분석할 필요가 없습니다.")
                productivityStatus = message
            } catch {
                guard ownsAsyncJob(ticket) else { return }
                if Task.isCancelled { message = UIL10n.text("쇼츠 후보 분석 취소됨 · 프로젝트는 바뀌지 않았습니다.") }
                else { self.error = error.localizedDescription; message = UIL10n.text("쇼츠 후보 분석 실패 · 프로젝트는 바뀌지 않았습니다.") }
                productivityStatus = message
            }
        }
    }

    func shortsCandidates(options: ShortsOptions) -> Result<[ShortsCandidate], Error> {
        guard let record = shortsAnalysis, record.projectID == project.id, let (_, clip, asset) = shortsSelection, asset.id == record.assetID else {
            return .failure(ProjectError(UIL10n.text("먼저 쇼츠 후보를 분석하세요.")))
        }
        return Result { try ShortsFinder.candidates(project: project, clipID: clip.id, signals: record.signals, options: options) }
    }

    func transcriptShortCandidate(_ words: Set<TranscriptWordID>) throws -> ShortsCandidate {
        guard !busyDocument else { throw ProjectError(UIL10n.text("다른 작업이 끝난 뒤 다시 시도하세요.")) }
        let candidate = try ShortsFinder.transcriptCandidate(project: project, words: words)
        selectClip(candidate.clipID)
        return candidate
    }

    private func validateShortsSelection(_ candidates: [ShortsCandidate]) throws {
        guard let (_, clip, _) = shortsSelection, !candidates.isEmpty,
              candidates.allSatisfy({ $0.clipID == clip.id && $0.matches(project) }) else {
            throw ProjectError(UIL10n.text("쇼츠 후보를 만든 타임라인이 바뀌었습니다. 후보를 다시 선택하세요."))
        }
    }

    func nudgeShortsCandidate(_ candidate: ShortsCandidate, boundary: ShortsBoundary, forward: Bool) throws -> ShortsCandidate {
        try validateShortsSelection([candidate])
        return try ShortsFinder.nudged(candidate, project: project, boundary: boundary, forward: forward)
    }

    /// Preview the exact range which will be used to create the version.
    func previewShortsCandidate(_ candidate: ShortsCandidate) {
        guard !busyDocument, !isBuilding, plan != nil else { return }
        do {
            try validateShortsSelection([candidate])
            pausePlayback()
            stopAudition()
            loopStart = candidate.timelineStart.seconds
            loopEnd = candidate.timelineEnd.seconds
            loopEnabled = true
            seek(loopStart)
            togglePlay()
            // Normal play restarts at zero on the final frame. A one-frame review still starts at its in point.
            if playing && playhead < loopStart - frameStep / 2 { seek(loopStart) }
        } catch {
            self.error = UIL10n.message(error.localizedDescription)
        }
    }

    static func shortName(_ index: Int, _ candidate: ShortsCandidate) -> String {
        func clock(_ t: Double) -> String { String(format: "%d:%02d", Int(t) / 60, Int(t) % 60) }
        return UIL10n.format("ui.shorts.name", index, clock(candidate.timelineStart.seconds), clock(candidate.timelineEnd.seconds))
    }

    /// Builds the vertical versions; with `paths`, the main footage follows the subject found in each candidate's range.
    func shortSequences(_ chosen: [ShortsCandidate], width: Int, height: Int, paths: [ReframePath]? = nil) throws -> [JHCutCore.Sequence] {
        try validateShortsSelection(chosen)
        let existing = (project.derivedSequences ?? []).count + 1
        var sequences: [JHCutCore.Sequence] = []
        for (offset, candidate) in chosen.enumerated() {
            var sequence = try ShortsFinder.shortSequence(project: project, candidate: candidate, name: Self.shortName(existing + offset, candidate), width: width, height: height)
            if let paths, offset < paths.count {
                for ti in sequence.tracks.indices where sequence.tracks[ti].kind == .video {
                    for ci in sequence.tracks[ti].clips.indices {
                        let clip = sequence.tracks[ti].clips[ci]
                        guard clip.title == nil, clip.transform.fill, (clip.keyframes ?? []).isEmpty else { continue }
                        let result = ReframeAnalyzer.keyframes(for: clip, path: paths[offset], canvas: CGSize(width: width, height: height), smoothing: reframeSmoothing)
                        sequence.tracks[ti].clips[ci].transform = result.base
                        sequence.tracks[ti].clips[ci].keyframes = result.keyframes.isEmpty ? nil : result.keyframes
                    }
                }
            }
            sequences.append(sequence)
        }
        return sequences
    }

    private func addShorts(_ sequences: [JHCutCore.Sequence]) -> Bool {
        var commands: [EditCommand] = sequences.map { .addIndependentSequence($0) }
        if sequences.count > 1 { commands.append(.activateDerivedSequence(sequences[0].id)) }
        pausePlayback(); loopEnabled = false
        guard perform(.batch(commands)) else { return false }
        selectedClipID = nil; selectedClipIDs = []; seek(0)
        message = UIL10n.format("ui.shorts.created", sequences.count)
        return true
    }

    /// Makes one independent vertical (1080×1920) version per chosen candidate in one Undo step and opens the first.
    @discardableResult
    func createShorts(_ chosen: [ShortsCandidate], width: Int = 1080, height: Int = 1920) -> Bool {
        guard !busyDocument else { error = UIL10n.text("다른 작업이 끝난 뒤 다시 시도하세요."); return false }
        guard !chosen.isEmpty else { error = UIL10n.text("만들 쇼츠 후보를 먼저 선택하세요."); return false }
        do {
            return addShorts(try shortSequences(chosen.sorted { $0.timelineStart < $1.timelineStart }, width: width, height: height))
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// Same as `createShorts`, but first finds the subject in each candidate so the vertical crop follows it.
    func createShortsFollowingSubject(_ chosen: [ShortsCandidate], width: Int = 1080, height: Int = 1920) {
        guard !busyDocument else { error = UIL10n.text("다른 작업이 끝난 뒤 다시 시도하세요."); return }
        guard !chosen.isEmpty else { error = UIL10n.text("만들 쇼츠 후보를 먼저 선택하세요."); return }
        guard let (_, _, asset) = shortsSelection else { error = UIL10n.text("쇼츠 후보는 메인 영상 트랙의 영상 클립을 선택한 뒤 찾습니다."); return }
        do { try validateShortsSelection(chosen) }
        catch { self.error = UIL10n.message(error.localizedDescription); return }
        let ordered = chosen.sorted { $0.timelineStart < $1.timelineStart }
        let url = asset.resolvedURL(relativeTo: mediaBaseURL), snapshot = project
        pausePlayback(); stopAudition(); error = nil
        productivityBusy = true; productivityStatus = UIL10n.format("ui.reframe.progress", 0)
        let ticket = beginAsyncJob(.productivity)
        productivityTask = Task {
            defer { finishAsyncJob(ticket) }
            do {
                try validateAsyncJob(ticket)
                let identity = try await EditorSourceIdentity.capture(url)
                var paths: [ReframePath] = []
                for (index, candidate) in ordered.enumerated() {
                    let path = try await ReframeAnalyzer.analyze(url: url, sourceStart: candidate.sourceStart, duration: candidate.sourceEnd - candidate.sourceStart) { [weak self] fraction in
                        let overall = (Double(index) + fraction) / Double(ordered.count)
                        Task { @MainActor in self?.acceptProductivityProgress(UIL10n.format("ui.reframe.progress", Int(overall * 100)), ticket: ticket) }
                    }
                    paths.append(path)
                }
                try Task.checkCancellation()
                try await checkpointAsyncJob(ticket, "shortsReframe.beforeApply")
                try await identity.validate(); try validateAsyncJob(ticket)
                guard project == snapshot else { throw ProjectError(UIL10n.text("분석 중 프로젝트가 바뀌었습니다. 다시 시도하세요.")) }
                let sequences = try shortSequences(ordered, width: width, height: height, paths: paths)
                _ = addShorts(sequences)
                productivityStatus = message
            } catch {
                guard ownsAsyncJob(ticket) else { return }
                if Task.isCancelled { message = UIL10n.text("쇼츠 만들기 취소됨 · 프로젝트는 바뀌지 않았습니다.") }
                else { self.error = error.localizedDescription; message = UIL10n.text("쇼츠 만들기 실패 · 프로젝트는 바뀌지 않았습니다.") }
                productivityStatus = message
            }
        }
    }
}
