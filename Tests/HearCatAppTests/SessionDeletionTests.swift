import Foundation
import HearCatKit
import Testing

@testable import HearCatApp

@MainActor
struct SessionDeletionTests {
    private func session(_ id: String, folder: String? = nil) -> SessionInfo {
        SessionInfo(
            id: id, directory: URL(fileURLWithPath: "/tmp/").appendingPathComponent(id),
            startDate: .distantPast, name: "", folder: folder)
    }

    @Test func グループの最後の録音でも元の一覧に戻る() {
        let item = session("会議/1", folder: "会議")
        for scope in [AppModel.DeletionScope.entireSession, .recordingsOnly] {
            #expect(MainWindow.selectionAfterDeletion(
                [item.id], deleted: [item], scope: scope, folders: ["別", "会議"])
                == [MainWindow.groupSelectionTag("会議")])
        }
    }

    @Test func 失敗した場合や別の録音を表示中なら選択を変えない() {
        let item = session("A/1", folder: "A")
        for scope in [AppModel.DeletionScope.entireSession, .recordingsOnly] {
            #expect(MainWindow.selectionAfterDeletion(
                [item.id], deleted: [], scope: scope, folders: ["A"]) == [item.id])
            #expect(MainWindow.selectionAfterDeletion(
                ["B/2"], deleted: [item], scope: scope, folders: ["A", "B"]) == ["B/2"])
        }
    }

    @Test func 未分類やグループが消えた場合はセッションが残るときだけ選択を保つ() {
        for item in [session("1"), session("A/1", folder: "A")] {
            #expect(MainWindow.selectionAfterDeletion(
                [item.id], deleted: [item], scope: .entireSession, folders: []).isEmpty)
            #expect(MainWindow.selectionAfterDeletion(
                [item.id], deleted: [item], scope: .recordingsOnly, folders: []) == [item.id])
        }
    }

    @Test func 一括削除では削除できたセッションだけ選択から外す() {
        let item = session("A/1", folder: "A")
        let selection: Set<String> = [item.id, "B/2"]
        #expect(MainWindow.selectionAfterDeletion(
            selection, deleted: [item], scope: .entireSession, folders: ["A", "B"]) == ["B/2"])
        #expect(MainWindow.selectionAfterDeletion(
            selection, deleted: [item], scope: .recordingsOnly, folders: ["A", "B"]) == selection)
    }

    @Test func 確認中に二件目の詳細へ移っても表示中のグループに戻る() {
        let first = session("A/1", folder: "A")
        let second = session("B/2", folder: "B")
        #expect(MainWindow.selectionAfterDeletion(
            [second.id], deleted: [first, second], scope: .entireSession, folders: ["A", "B"])
            == [MainWindow.groupSelectionTag("B")])
    }

    @Test func 空ファイルや旧形式の録音が残っていれば再度削除できる() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let item = SessionInfo(id: "A/1", directory: dir, startDate: .distantPast, name: "", folder: "A")
        try Data([1]).write(to: dir.appendingPathComponent(dir.lastPathComponent + ".m4a"))
        try Data().write(to: dir.appendingPathComponent("audio.m4a"))
        try Data([2]).write(to: dir.appendingPathComponent("transcript.md"))
        #expect(SessionStore.deleteRecordings(of: item) == 1)
        #expect(item.hasRecordings)
        #expect(SessionStore.deleteRecordings(of: item) == 0)
        #expect(!item.hasRecordings)
        #expect(item.transcriptURL != nil)
    }
}
