import AVFoundation
import CoreGraphics
import CryptoKit
import ImageIO
import QuartzCore
import UniformTypeIdentifiers
import XCTest
@testable import AgentShelfMedia

final class VideoTextAnimationTests:XCTestCase {
    private func image()throws->CGImage {
        let bitmap=try XCTUnwrap(CGContext(data:nil,width:8,height:8,bitsPerComponent:8,bytesPerRow:32,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.setFillColor(CGColor(gray:1,alpha:1));bitmap.fill(CGRect(x:0,y:0,width:8,height:8))
        return try XCTUnwrap(bitmap.makeImage())
    }
    private func caption(_ animation:VideoTextAnimation?=nil,start:Double=2,end:Double=4)throws->VideoCaptionLayout {
        VideoCaptionLayout(id:"caption",start:start,end:end,frame:CGRect(x:10,y:20,width:200,height:40),
            image:try image(),backgroundColor:nil,animation:animation)
    }
    private func encoded(_ value:VideoRecipe)throws->Data {
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        return try encoder.encode(value)
    }
    private func recipe(animation:VideoTextAnimation?=nil)->VideoRecipe {
        VideoRecipe(clips:[VideoClip(id:"clip",assetID:"source",trimEnd:2)],
            texts:[VideoTextOverlay(id:"caption",text:"中文动画",start:0.2,end:1.8,fontSize:24,animation:animation)],
            width:320,height:240)
    }
    private func scale(_ layer:CALayer)throws->CAKeyframeAnimation {
        try XCTUnwrap(layer.animation(forKey:"timed-caption-scale") as? CAKeyframeAnimation)
    }
    private func numbers(_ values:[Any]?)throws->[Double] {
        try XCTUnwrap(values as? [NSNumber]).map(\.doubleValue)
    }

    func testOldRecipeEncodingAndDigestRemainUnchangedWithoutNewFields()throws {
        let json=Data(##"{"formatVersion":1,"clips":[{"id":"clip","assetID":"source","trimStart":0,"trimEnd":2,"speed":1,"rotation":0,"crop":{"x":0,"y":0,"width":1,"height":1},"contentMode":"fit","originalVolume":1,"fadeIn":0,"fadeOut":0}],"audioClips":[],"texts":[{"id":"caption","text":"中文旧配方","start":0.2,"end":1.8,"x":0.08,"y":0.78,"width":0.84,"fontSize":24,"colorHex":"#FFFFFF","alignment":"center"}],"width":320,"height":240,"frameRate":30,"coverTime":0,"duckMusic":true,"duckedMusicVolume":0.2,"duckOriginalAudio":false}"##.utf8)
        let decoded=try JSONDecoder().decode(VideoRecipe.self,from:json),output=try encoded(decoded)
        try decoded.validate()
        XCTAssertNil(decoded.clips[0].sourceKind);XCTAssertNil(decoded.clips[0].motion)
        XCTAssertEqual(decoded.clips[0].resolvedSourceKind,.video);XCTAssertNil(decoded.texts[0].animation)
        // Captured from the 0.2.11 model with JSONEncoder.sortedKeys. Foundation
        // JSONSerialization expands some NSNumber decimals differently.
        XCTAssertEqual(output.count,513)
        XCTAssertEqual(SHA256.hash(data:output).map{String(format:"%02x",$0)}.joined(),
            "7fe5ae250925514650e75088b53ba9ed08bb2e4b22d4be6ffca3f264f9eb2be3")
        let object=try XCTUnwrap(JSONSerialization.jsonObject(with:output) as? [String:Any])
        let clip=try XCTUnwrap((object["clips"] as? [[String:Any]])?.first)
        let text=try XCTUnwrap((object["texts"] as? [[String:Any]])?.first)
        XCTAssertNil(clip["sourceKind"]);XCTAssertNil(clip["motion"]);XCTAssertNil(text["animation"])
    }

    func testImageMotionAndCaptionAnimationRoundTripAsTypedFields()throws {
        for motion in VideoClipMotion.allCases {
            var value=recipe(animation:VideoTextAnimation(enter:.pop,exit:.pop,enterDuration:0.4,exitDuration:0.6))
            value.clips[0].sourceKind = .image;value.clips[0].motion=motion
            try value.validate()
            let decoded=try JSONDecoder().decode(VideoRecipe.self,from:encoded(value))
            XCTAssertEqual(decoded,value);XCTAssertEqual(decoded.clips[0].resolvedSourceKind,.image)
            XCTAssertEqual(decoded.clips[0].motion,motion)
        }
        let defaults=VideoTextAnimation()
        XCTAssertEqual(defaults.enter,.none);XCTAssertEqual(defaults.exit,.none)
        XCTAssertEqual(defaults.enterDuration,0.3);XCTAssertEqual(defaults.exitDuration,0.3)
    }

    func testImageClipsRequireFiniteExplicitBoundedDuration()throws {
        var value=recipe();value.clips[0].sourceKind = .image
        for end in [Double?.none,Double?.some(.infinity),Double?.some(.nan),Double?.some(0),Double?.some(86_400.01)] {
            value.clips[0].trimEnd=end
            XCTAssertThrowsError(try value.validate())
        }
        value.clips[0].trimEnd=3;value.clips[0].trimStart = -0.1
        XCTAssertThrowsError(try value.validate())
        value.clips[0].trimStart=1;value.clips[0].trimEnd=86_401
        XCTAssertNoThrow(try value.validate(),"The bound measures selected display duration")
        value.clips[0].sourceKind=nil;value.clips[0].trimStart=0;value.clips[0].trimEnd=nil
        XCTAssertNoThrow(try value.validate(),"Legacy video duration can still come from its source")
    }

    func testOnlySelectedCaptionTransitionsRequireFinitePositiveBoundedDurations()throws {
        for invalid in [0,-0.1,10.01,Double.infinity,Double.nan] {
            XCTAssertThrowsError(try recipe(animation:VideoTextAnimation(enter:.pop,enterDuration:invalid)).validate())
            XCTAssertThrowsError(try recipe(animation:VideoTextAnimation(exit:.pop,exitDuration:invalid)).validate())
        }
        XCTAssertNoThrow(try recipe(animation:VideoTextAnimation(enter:.pop,exit:.pop,enterDuration:10,exitDuration:10)).validate())
        XCTAssertNoThrow(try recipe(animation:VideoTextAnimation(enterDuration:0,exitDuration:-1)).validate(),
            "Unused transition durations do not enable or alter an effect")
    }

    func testPopEnterAndExitShareOneScaleAnimationOnTheCaptionTimeline()throws {
        let caption=try caption(VideoTextAnimation(enter:.pop,exit:.pop)),layer=caption.makeLayer(),scale=try scale(layer)
        XCTAssertEqual(scale.keyPath,"transform.scale")
        XCTAssertEqual(try numbers(scale.values),[0.65,1.12,1,1,1.08,0.65])
        let times=try XCTUnwrap(scale.keyTimes).map(\.doubleValue)
        for (actual,expected) in zip(times,[0,0.0975,0.15,0.85,0.9025,1]) {XCTAssertEqual(actual,expected,accuracy:0.000_001)}
        XCTAssertEqual(times.count,6)
        XCTAssertEqual(scale.beginTime,AVCoreAnimationBeginTimeAtZero+2,accuracy:0.000_001)
        XCTAssertEqual(scale.duration,2);XCTAssertEqual(scale.fillMode,.both);XCTAssertFalse(scale.isRemovedOnCompletion)
        let opacity=try XCTUnwrap(layer.animation(forKey:"timed-caption") as? CAKeyframeAnimation)
        XCTAssertEqual(opacity.keyPath,"opacity");XCTAssertEqual(opacity.duration,scale.duration)
        XCTAssertEqual(opacity.beginTime,scale.beginTime);XCTAssertEqual(layer.frame,caption.frame)
        XCTAssertEqual(layer.opacity,0)
    }

    func testShortCuesCompressTransitionsWithoutOverlappingOrInvalidKeyTimes()throws {
        for length in [0.04,0.000_001] {
            for animation in [VideoTextAnimation(enter:.pop,exit:.pop),VideoTextAnimation(enter:.pop),VideoTextAnimation(exit:.pop)] {
                let caption=try caption(animation,start:0,end:length),layer=caption.makeLayer()
                guard let scale=layer.animation(forKey:"timed-caption-scale") as? CAKeyframeAnimation else {
                    // CoreAnimation can elide both animations for a cue shorter
                    // than one media tick; it cannot occupy an encoded frame.
                    XCTAssertLessThan(length,1.0/60_000)
                    XCTAssertNil(layer.animation(forKey:"timed-caption"))
                    XCTAssertTrue(layer.animationKeys()?.isEmpty ?? true)
                    XCTAssertEqual(layer.opacity,0)
                    continue
                }
                let times=try XCTUnwrap(scale.keyTimes).map(\.doubleValue),values=try numbers(scale.values)
                XCTAssertEqual(times.first,0);XCTAssertEqual(times.last,1)
                XCTAssertTrue(times.allSatisfy{$0.isFinite && (0...1).contains($0)})
                XCTAssertTrue(zip(times,times.dropFirst()).allSatisfy{a,b in a<b})
                XCTAssertEqual(times.count,values.count);XCTAssertEqual(scale.duration,length)
                if animation.enter == .pop && animation.exit == .pop {
                    XCTAssertEqual(times.count,5);XCTAssertEqual(times[2],0.5,accuracy:0.000_001)
                    XCTAssertEqual(values,[0.65,1.12,1,1.08,0.65])
                }
            }
        }
    }

    func testNoEffectPreservesTheLegacyOpacityOnlyLayer()throws {
        let legacy=try caption().makeLayer(),none=try caption(VideoTextAnimation()).makeLayer()
        XCTAssertEqual(legacy.animationKeys(),["timed-caption"]);XCTAssertEqual(none.animationKeys(),legacy.animationKeys())
        let oldOpacity=try XCTUnwrap(legacy.animation(forKey:"timed-caption") as? CAKeyframeAnimation)
        let noEffect=try XCTUnwrap(none.animation(forKey:"timed-caption") as? CAKeyframeAnimation)
        XCTAssertEqual(try numbers(oldOpacity.values),try numbers(noEffect.values));XCTAssertEqual(oldOpacity.keyTimes,noEffect.keyTimes)
        XCTAssertEqual(oldOpacity.beginTime,noEffect.beginTime);XCTAssertEqual(oldOpacity.duration,noEffect.duration)
        XCTAssertTrue(CATransform3DIsIdentity(none.transform));XCTAssertEqual(legacy.frame,none.frame)
    }

    func testAnimationOnlyPreviewUpdateKeepsBitmapCompositionAudioAndResourceLease()throws {
        let value=recipe(),captions=try VideoCaptionRenderer.layout(recipe:value,duration:2)
        var lease:VideoTemporaryResourceLease?=try VideoTemporaryResourceLease()
        weak var weakLease=lease
        let directory=try XCTUnwrap(lease?.directory)
        var base:VideoPreviewComposition?=VideoPreviewComposition(asset:AVMutableComposition(),videoComposition:AVMutableVideoComposition(),
            audioMix:AVMutableAudioMix(),duration:2,recipe:value,captions:captions,resourceLease:lease)
        lease=nil
        var edited=value;edited.texts[0].animation=VideoTextAnimation(enter:.pop,exit:.pop)
        var updated:VideoPreviewComposition?=try XCTUnwrap(base).updatingCaptions(recipe:edited)
        XCTAssertTrue(base?.asset === updated?.asset);XCTAssertTrue(base?.videoComposition === updated?.videoComposition)
        XCTAssertTrue(base?.audioMix === updated?.audioMix);XCTAssertTrue(base?.resourceLease === updated?.resourceLease)
        XCTAssertTrue(base?.captions.first?.image === updated?.captions.first?.image)
        XCTAssertNotEqual(base?.id,updated?.id);XCTAssertEqual(updated?.captions.first?.animation,edited.texts[0].animation)
        base=nil
        XCTAssertNotNil(weakLease);XCTAssertTrue(FileManager.default.fileExists(atPath:directory.path))
        let layer=try XCTUnwrap(updated?.captions.first).makeLayer()
        XCTAssertNotNil(layer.animation(forKey:"timed-caption-scale"))
        updated=nil
        XCTAssertNil(weakLease);XCTAssertFalse(FileManager.default.fileExists(atPath:directory.path))
    }

    func testEncodedMovieActuallyShowsPopInReboundSteadyAndPopOut()async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-TextPop-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:root)}
        let bitmap=try XCTUnwrap(CGContext(data:nil,width:320,height:180,bitsPerComponent:8,bytesPerRow:320*4,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.setFillColor(CGColor(gray:0,alpha:1));bitmap.fill(CGRect(x:0,y:0,width:320,height:180))
        let original=root.appendingPathComponent("black.png"),image=try XCTUnwrap(bitmap.makeImage())
        let destination=try XCTUnwrap(CGImageDestinationCreateWithURL(original as CFURL,UTType.png.identifier as CFString,1,nil))
        CGImageDestinationAddImage(destination,image,nil);XCTAssertTrue(CGImageDestinationFinalize(destination))
        let originalHash=SHA256.hash(data:try Data(contentsOf:original))
        let text=VideoTextOverlay(text:"POP 中文",start:0.2,end:1.8,x:0.2,y:0.2,width:0.6,fontSize:26,
            colorHex:"#FF0000",backgroundHex:"#00FF00",animation:VideoTextAnimation(enter:.pop,exit:.pop,enterDuration:0.4,exitDuration:0.4))
        let value=VideoRecipe(clips:[VideoClip(assetID:"still",trimEnd:2,sourceKind:.image)],texts:[text],
            width:320,height:180,frameRate:30)
        let movie=try await VideoRenderer(timeout:60).export(recipe:value,assets:["still":original],to:root.appendingPathComponent("pop.mp4"))
        let generator=AVAssetImageGenerator(asset:AVURLAsset(url:movie))
        generator.requestedTimeToleranceBefore = .zero;generator.requestedTimeToleranceAfter = .zero
        func greenWidth(frame:Int64)async throws->Int {
            let frame=try await generator.image(at:CMTime(value:frame,timescale:30)).image
            var bytes=[UInt8](repeating:0,count:frame.width*frame.height*4)
            return try bytes.withUnsafeMutableBytes{raw in
                let context=try XCTUnwrap(CGContext(data:raw.baseAddress,width:frame.width,height:frame.height,bitsPerComponent:8,
                    bytesPerRow:frame.width*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(frame,in:CGRect(x:0,y:0,width:frame.width,height:frame.height))
                let pixels=raw.bindMemory(to:UInt8.self)
                var left=frame.width,right = -1
                for y in 0..<frame.height {for x in 0..<frame.width {
                    let offset=(y*frame.width+x)*4
                    if pixels[offset]<90 && pixels[offset+1]>130 && pixels[offset+2]<90 {left=min(left,x);right=max(right,x)}
                }}
                return max(0,right-left+1)
            }
        }
        let early=try await greenWidth(frame:7),rebound=try await greenWidth(frame:14),steady=try await greenWidth(frame:27)
        let exitRebound=try await greenWidth(frame:46),leaving=try await greenWidth(frame:53),after=try await greenWidth(frame:57)
        XCTAssertGreaterThan(steady,150)
        XCTAssertLessThan(Double(early),Double(steady)*0.82,"Encoded pop starts smaller than its steady rectangle")
        XCTAssertGreaterThan(Double(rebound),Double(steady)*1.06,"Encoded entrance must visibly overshoot, not only fade")
        XCTAssertGreaterThan(Double(exitRebound),Double(steady)*1.03,"Encoded exit first grows before shrinking")
        XCTAssertLessThan(Double(leaving),Double(steady)*0.9,"Encoded exit shrinks before disappearing")
        XCTAssertEqual(after,0,"No caption may remain after its end time")
        XCTAssertEqual(SHA256.hash(data:try Data(contentsOf:original)),originalHash)
    }
}
