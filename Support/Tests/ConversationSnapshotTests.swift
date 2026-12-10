@main
struct ConversationSnapshotTests {
    static func main() {
        let snapshot = ["updated": "stale", "removed": "old", "unchanged": "snapshot"]
        let current = ["updated": "new preview", "inserted": "new chat", "unchanged": "old cache", "gone": "old cache"]
        let result = ConversationSnapshot.merge(snapshot, current: current,
            changes: ["updated": 6, "removed": 7, "inserted": 8, "unchanged": 2], since: 5)
        precondition(result["updated"] == "new preview")
        precondition(result["removed"] == nil)
        precondition(result["inserted"] == "new chat")
        precondition(result["unchanged"] == "snapshot")
        precondition(result["gone"] == nil)
        print("Chat-list snapshot checks passed: concurrent updates, additions and removals are preserved.")
    }
}
