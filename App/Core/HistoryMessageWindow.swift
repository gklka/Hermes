/// Background history can populate distant cached pages. Only local paging may
/// extend the visible window backwards, otherwise its cursor skips the gap.
nonisolated enum HistoryMessageWindow {
    static func canInsert(timestamp: Int64, oldestLoaded: Int64?, historical: Bool) -> Bool {
        guard let oldestLoaded else { return !historical }
        return timestamp >= oldestLoaded
    }
}
