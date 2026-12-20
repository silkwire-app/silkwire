// Appended to an unchanged SilkwireApp.swift copy by the test runner. No routing copied.
extension RoomColumn {
    func roundOneMeasure(y: CGFloat?, viewport: CGFloat, current: Bool = true) {
        updateReadPosition(end: y.map { TranscriptEndMeasurement(y: $0, drawsNewest: true, content: current ? RoomScroll.signal(roomMessages) : 0) }, viewport: viewport)
    }
}
