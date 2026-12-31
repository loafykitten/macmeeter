import Foundation
@testable import MixerRemote
import Testing

@Test func framesSurviveAnyWayTheyAreCut() throws {
    let frames: [Frame] = try [
        Frame(MacMessage.mix(.busyDemo, acknowledged: 7)),
        .meters(MeterFrame(layout: 0xDEAD_BEEF, levels: [0, 1, 240, 255])),
        Frame(MacMessage.levels([], acknowledged: 8)),
        .meters(MeterFrame(layout: 1, levels: []))
    ]
    let whole = frames.reduce(Data()) { $0 + $1.data }
    for size in [1, 3, 7, 1000, whole.count] {
        var reader = FrameReader()
        var read: [Frame] = []
        var rest = whole[...]
        while !rest.isEmpty {
            reader.append(Data(rest.prefix(size)))
            rest = rest.dropFirst(size)
            while let frame = try reader.next() {
                read.append(frame)
            }
        }
        #expect(read == frames)
    }
}

@Test func unknownKindsAreSkippedAndNonsenseIsRefused() throws {
    var reader = FrameReader()
    reader.append(Data([0, 0, 0, 2, 9, 1, 2]) + Frame.message(Data("{}".utf8)).data)
    #expect(try reader.next() == .message(Data("{}".utf8)))
    var other = FrameReader()
    other.append(Data("GET / HTTP/1.1\r\n".utf8))
    #expect(throws: FrameReader.Failure.notOurs) { try other.next() }
}

@Test func meterBytesFollowTheMacsScale() {
    #expect(MeterFrame.byte(for: 0) == 0)
    #expect(MeterFrame.byte(for: 0.0005) == 0)
    #expect(MeterFrame.position(of: MeterFrame.byte(for: 1)) == 1)
    #expect(abs(MeterFrame.position(of: MeterFrame.byte(for: 0.0316)) - 0.5) < 0.01)
    #expect(MeterFrame.byte(for: 1.01) == MeterFrame.clipped)
}

@Test func meterLayoutFollowsOrderAndNothingElse() {
    var mix = RemoteMix.demo
    let layout = mix.meterLayout
    mix.sources[0].name = "Other"
    mix.outputs[0].level = 3
    #expect(mix.meterLayout == layout)
    mix.sources.swapAt(0, 1)
    #expect(mix.meterLayout != layout)
}
