@main
struct HistoryMessageWindowTests {
    static func main() {
        var loaded = Array(151...200).map(Int64.init)
        // A prefetched archive page arrives before the intermediate local page.
        for timestamp in (1...100).map(Int64.init) {
            if HistoryMessageWindow.canInsert(timestamp: timestamp, oldestLoaded: loaded.first, historical: true) {
                loaded.append(timestamp)
                loaded.sort()
            }
        }
        precondition(loaded.first == 151)
        // The next local request must still read the missing middle, not jump below 1.
        let next = (101...150).map(Int64.init).filter { $0 < loaded.first! }
        precondition(next.count == 50)
        precondition(!HistoryMessageWindow.canInsert(timestamp: 100, oldestLoaded: nil, historical: true))
        precondition(HistoryMessageWindow.canInsert(timestamp: 201, oldestLoaded: 151, historical: false))
        print("History window checks passed: background pages cannot skip undisplayed messages.")
    }
}
