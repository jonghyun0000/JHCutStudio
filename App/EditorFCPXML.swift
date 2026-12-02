import AppKit
import Foundation
import UniformTypeIdentifiers
import JHCutCore

// MARK: - FCPXML export (U10, 2026-11-01)

extension EditorModel {
    /// Asks where to save, then writes the active sequence for another editor.
    func exportFCPXML() {
        guard !busyDocument else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "fcpxml") ?? .xml]
        panel.nameFieldStringValue = project.name + ".fcpxml"
        panel.message = UIL10n.text("다른 편집기(Final Cut Pro 등)에서 이어서 작업할 파일입니다. 영상 파일은 복사되지 않고 지금 위치를 가리킵니다.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        writeFCPXML(to: url)
    }

    /// Writes the sequence as it is now; the project and media files are not changed.
    func writeFCPXML(to url: URL) {
        guard !busyDocument else { return }
        let snapshot = project, baseURL = mediaBaseURL
        error = nil; fcpxmlResult = nil
        productivityBusy = true; productivityStatus = UIL10n.text("FCPXML 만드는 중…")
        let ticket = beginAsyncJob(.productivity)
        productivityTask = Task {
            defer { finishAsyncJob(ticket) }
            do {
                try validateAsyncJob(ticket)
                var starts: [UUID: MediaTime] = [:]
                let used = Set(snapshot.sequence.tracks.flatMap(\.clips).compactMap(\.assetID))
                for asset in snapshot.assets where used.contains(asset.id) && asset.kind != .image {
                    try Task.checkCancellation()
                    if let start = await FCPXMLExporter.timecodeStart(of: asset.resolvedURL(relativeTo: baseURL)) { starts[asset.id] = start }
                }
                let result = try FCPXMLExporter.export(project: snapshot, documentURL: baseURL, timecodeStarts: starts)
                try validateAsyncJob(ticket)
                try result.xml.write(to: url, atomically: true, encoding: .utf8)
                fcpxmlResult = result
                message = result.losses.isEmpty ? UIL10n.format("ui.fcpxml.done", result.clipCount) : UIL10n.format("ui.fcpxml.doneWithLosses", result.clipCount, result.losses.count)
                productivityStatus = message
            } catch {
                guard ownsAsyncJob(ticket) else { return }
                if Task.isCancelled || error is CancellationError { message = UIL10n.text("FCPXML 내보내기 취소됨.") }
                else { self.error = error.localizedDescription; message = UIL10n.text("FCPXML 내보내기 실패.") }
                productivityStatus = message
            }
        }
    }
}
