import AVFoundation
import CoreMedia
import XCTest
@testable import AgentShelfMedia

final class VideoEnvelopeTimingTests:XCTestCase {
    private let tick=1.0/60_000
    private func points(start:CMTime,duration:CMTime,volume:Double=1,fadeIn:Double=0,fadeOut:Double=0,
                        ducking:[ClosedRange<Double>]=[],duckFactor:Double=1)->[(time:CMTime,volume:Double)] {
        VideoRenderer.timedEnvelope(start:start,duration:duration,volume:volume,fadeIn:fadeIn,fadeOut:fadeOut,
            ducking:ducking,duckFactor:duckFactor).map{($0.time,$0.volume)}
    }

    /// Exercise AVFoundation itself: a Swift-only ordering assertion would not
    /// catch the Objective-C exception raised for overlapping opacity ramps.
    private func assertNativeRamps(_ points:[(time:CMTime,volume:Double)],start:CMTime,duration:CMTime,
                                   file:StaticString=#filePath,line:UInt=#line)throws {
        let first=try XCTUnwrap(points.first,file:file,line:line),last=try XCTUnwrap(points.last,file:file,line:line)
        XCTAssertEqual(first.time,start,file:file,line:line)
        XCTAssertEqual(last.time,start+duration,file:file,line:line)
        XCTAssertGreaterThanOrEqual(points.count,2,file:file,line:line)
        XCTAssertTrue(points.allSatisfy{$0.time.isNumeric && $0.volume.isFinite && (0...1).contains($0.volume)},file:file,line:line)
        let opacity=AVMutableVideoCompositionLayerInstruction(),audio=AVMutableAudioMixInputParameters()
        opacity.setOpacity(Float(first.volume),at:first.time)
        audio.setVolume(Float(first.volume),at:first.time)
        var expected:[CMTimeRange]=[]
        for (a,b) in zip(points,points.dropFirst()) {
            XCTAssertGreaterThan(b.time,a.time,"Distinct Double values must not survive as the same CMTime",file:file,line:line)
            guard b.time>a.time else{continue}
            let range=CMTimeRange(start:a.time,end:b.time)
            expected.append(range)
            opacity.setOpacityRamp(fromStartOpacity:Float(a.volume),toEndOpacity:Float(b.volume),timeRange:range)
            audio.setVolumeRamp(fromStartVolume:Float(a.volume),toEndVolume:Float(b.volume),timeRange:range)
        }
        var opacityRanges:[CMTimeRange]=[],audioRanges:[CMTimeRange]=[]
        for range in expected {
            let query=range.start+CMTimeMultiplyByRatio(range.duration,multiplier:1,divisor:2)
            var a:Float=0,b:Float=0,actual=CMTimeRange.invalid
            XCTAssertTrue(opacity.getOpacityRamp(for:query,startOpacity:&a,endOpacity:&b,timeRange:&actual),file:file,line:line)
            XCTAssertTrue(actual.isValid && actual.duration.isNumeric && actual.duration > .zero,file:file,line:line)
            XCTAssertTrue(CMTimeRangeContainsTime(actual,time:query),file:file,line:line)
            if opacityRanges.last != actual{opacityRanges.append(actual)}
            actual = .invalid
            XCTAssertTrue(audio.getVolumeRamp(for:query,startVolume:&a,endVolume:&b,timeRange:&actual),file:file,line:line)
            XCTAssertTrue(actual.isValid && actual.duration.isNumeric && actual.duration > .zero,file:file,line:line)
            XCTAssertTrue(CMTimeRangeContainsTime(actual,time:query),file:file,line:line)
            if audioRanges.last != actual{audioRanges.append(actual)}
        }
        for ranges in [opacityRanges,audioRanges] {
            XCTAssertFalse(ranges.isEmpty,file:file,line:line)
            for (a,b) in zip(ranges,ranges.dropFirst()) {
                XCTAssertLessThanOrEqual(a.end,b.start,"The actual stored native ramps must not overlap",file:file,line:line)
            }
        }
    }

    func testMeetingFadesAtNonzeroOffsetHaveNonOverlappingNativeRamps()throws {
        let start=CMTime(value:96_000,timescale:60_000),duration=CMTime(value:48_000,timescale:60_000)
        let curve=points(start:start,duration:duration,fadeIn:0.3,fadeOut:0.5)
        // Old Double Set kept 1.90000000000000013 and 1.90000000000000036.
        XCTAssertEqual(curve.count,3)
        XCTAssertEqual(curve.first?.volume ?? -1,0,accuracy:0.000_001)
        XCTAssertEqual(curve.last?.volume ?? -1,0,accuracy:0.000_001)
        XCTAssertEqual(curve[1].volume,1,accuracy:0.000_001)
        try assertNativeRamps(curve,start:start,duration:duration)

        // This is a strict positive overlap, independently of whether a
        // particular AVFoundation build tolerates a one-tick collision.
        let trickyStart=CMTime(value:100_532,timescale:60_000)
        let trickyDuration=CMTime(value:211_337,timescale:60_000)
        let fadeIn=4.19781666666666631-trickyStart.seconds
        let old=VideoRenderer.envelope(start:trickyStart.seconds,duration:trickyDuration.seconds,
            volume:1,fadeIn:fadeIn,fadeOut:1,ducking:[],duckFactor:1)
        let oldRanges=zip(old,old.dropFirst()).map{pair in
            let a=pair.0,b=pair.1
            return CMTimeRange(start:CMTime(seconds:a.time,preferredTimescale:60_000),
                duration:CMTime(seconds:b.time-a.time,preferredTimescale:60_000))
        }
        XCTAssertTrue(zip(oldRanges,oldRanges.dropFirst()).contains{pair in pair.0.end>pair.1.start},
            "The old conversion produces end 251869/60000 followed by start 251868/60000")
        let safe=points(start:trickyStart,duration:trickyDuration,fadeIn:fadeIn,fadeOut:1)
        try assertNativeRamps(safe,start:trickyStart,duration:trickyDuration)

        // The old first ramp started one tick before the exact initial opacity
        // setting. AVFoundation rejects that overlap with an ObjC exception.
        let exactStart=CMTime(value:59,timescale:60_000)
        let oldFirst=try XCTUnwrap(VideoRenderer.envelope(start:exactStart.seconds,duration:duration.seconds,
            volume:1,fadeIn:0.3,fadeOut:0.5,ducking:[],duckFactor:1).first)
        let oldRampStart=CMTime(seconds:oldFirst.time,preferredTimescale:60_000)
        XCTAssertEqual(oldRampStart,CMTime(value:58,timescale:60_000))
        XCTAssertLessThan(oldRampStart,exactStart)
        let exactCurve=points(start:exactStart,duration:duration,fadeIn:0.3,fadeOut:0.5)
        try assertNativeRamps(exactCurve,start:exactStart,duration:duration)
    }

    func testOneTickAndSubTickFadesStayRepresentableAndTinyFadesAreDisabled()throws {
        let start=CMTime(value:123_456,timescale:60_000)
        for duration in [CMTime(value:1,timescale:60_000),CMTime(value:12_000,timescale:60_000)] {
            let curve=points(start:start,duration:duration,volume:0.7,fadeIn:tick/4,fadeOut:tick/3)
            XCTAssertEqual(curve.count,2)
            XCTAssertTrue(curve.allSatisfy{abs($0.volume-0.7)<0.000_001},"Sub-tick fades are disabled, not rounded into a black first or last frame")
            try assertNativeRamps(curve,start:start,duration:duration)
        }
        let duration=CMTime(value:2,timescale:60_000)
        let curve=points(start:start,duration:duration,fadeIn:tick,fadeOut:tick)
        XCTAssertEqual(curve.count,3)
        XCTAssertEqual(curve[1].time,start+CMTime(value:1,timescale:60_000))
        XCTAssertEqual(curve[1].volume,1,accuracy:0.000_001)
        try assertNativeRamps(curve,start:start,duration:duration)
    }

    func testExactEndpointsSurviveAnUnrelatedStartTimescale()throws {
        let start=CMTime(value:1,timescale:7),duration=CMTime(value:48_000,timescale:60_000)
        let curve=points(start:start,duration:duration,volume:0.8,fadeIn:0.3,fadeOut:0.5)
        XCTAssertEqual(CMTimeCompare(try XCTUnwrap(curve.first).time,start),0)
        XCTAssertEqual(CMTimeCompare(try XCTUnwrap(curve.last).time,start+duration),0)
        try assertNativeRamps(curve,start:start,duration:duration)
    }

    func testCoincidentDuckingBoundariesMergeOnTheTimelineTick()throws {
        let start=CMTime(value:96_000,timescale:60_000),duration=CMTime(value:120_000,timescale:60_000)
        let almost=1e-11
        let curve=points(start:start,duration:duration,volume:0.8,fadeIn:0.3,fadeOut:0.5,
            ducking:[2...2.6,(2+almost)...(2.6+almost),2.6...3.3],duckFactor:0.25)
        for boundary in [2.0,2.6] {
            XCTAssertEqual(curve.filter{abs($0.time.seconds-boundary)<tick/2}.count,1)
        }
        let ducked=try XCTUnwrap(curve.first{abs($0.time.seconds-2)<tick/2})
        XCTAssertEqual(ducked.volume,0.2,accuracy:0.000_001)
        try assertNativeRamps(curve,start:start,duration:duration)
    }

    func testLongTimelineRetainsTheExactLastTick()throws {
        let start=CMTime(value:5_183_400_001,timescale:60_000),duration=CMTime(value:599_999,timescale:60_000)
        let curve=points(start:start,duration:duration,fadeIn:0.3,fadeOut:duration.seconds-0.3,
            ducking:[(start.seconds+0.3)...(start.seconds+0.300_000_000_01)],duckFactor:0.4)
        XCTAssertEqual(try XCTUnwrap(curve.last).time,CMTime(value:86_400,timescale:1))
        try assertNativeRamps(curve,start:start,duration:duration)
    }
}
