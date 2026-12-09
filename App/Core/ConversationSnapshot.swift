/// Keep changes delivered while a local chat-list snapshot was being read.
nonisolated enum ConversationSnapshot {
    static func merge<Value>(_ snapshot: [String: Value], current: [String: Value],
                             changes: [String: UInt64], since revision: UInt64) -> [String: Value] {
        var merged = snapshot
        for (id, changed) in changes where changed > revision {
            // A nil current value is a removal, which a stale snapshot must not resurrect.
            merged[id] = current[id]
        }
        return merged
    }
}
