import Testing
@testable import PasteMacCore

@Test func retentionSliderUsesDaysWeeksAndMonthsWithinTheirRanges() {
    let expected: [UInt16] = [1, 2, 3, 4, 5, 6, 7, 14, 21, 28, 30, 60, 90, 120, 150, 180, 210, 240, 270, 300, 330, 365, 366]
    #expect(RetentionSliderScale.stops.map(\.days) == expected)
    for days in expected {
        let stop = RetentionSliderScale.stop(for: days)
        #expect(RetentionSliderScale.stop(at: stop.position).days == days)
    }

    #expect(RetentionSliderScale.stop(at: 1.0 / 6).label == "2 天")
    #expect(RetentionSliderScale.stop(at: 2.0 / 6).label == "3 天")
    #expect(RetentionSliderScale.stop(at: 1.25).label == "2 周")
    #expect(RetentionSliderScale.stop(at: 2 + 2.0 / 11).label == "3 个月")

    for (position, days) in [0: 1, 1: 7, 2: 30, 3: 365, 4: 366] {
        #expect(RetentionSliderScale.stop(for: UInt16(days)).position == Double(position))
    }
    #expect(RetentionSliderScale.stop(at: 3.49).label == "1 年")
    #expect(RetentionSliderScale.stop(at: 4).label == "永久")
}
