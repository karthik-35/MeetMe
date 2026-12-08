import Testing
import AVFoundation
import CoreMedia
@testable import MeetMe

@Suite("Synthetic audio conversion")
struct AudioConversionTests {
    private func sampleBuffer(level: Float, frames: AVAudioFrameCount = 4_800) throws -> CMSampleBuffer {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                               sampleRate: 48_000, channels: 2, interleaved: false))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        pcm.frameLength = frames
        let channels = try #require(pcm.floatChannelData)
        for channel in 0..<2 {
            for frame in 0..<Int(frames) { channels[channel][frame] = level }
        }
        var description: CMAudioFormatDescription?
        #expect(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
            asbd: format.streamDescription, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &description) == noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                       presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        #expect(CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil,
            dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: description, sampleCount: Int(frames),
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr)
        let result = try #require(sample)
        #expect(CMSampleBufferSetDataBufferFromAudioBufferList(result,
            blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0, bufferList: pcm.audioBufferList) == noErr)
        #expect(CMSampleBufferSetDataReady(result) == noErr)
        return result
    }

    @Test("48 kHz stereo resamples to 16 kHz mono across consecutive buffers")
    func resampling() throws {
        let capture = AudioCapture(chunkDurationSeconds: 4)
        let input = try sampleBuffer(level: 0.25)
        var samples: [Float] = []
        // Normal converter priming and buffered output introduce a short startup
        // delay. Check sustained throughput separately from that initial delay.
        for _ in 0..<100 {
            samples += try #require(capture.convertToWhisperFormat(input))
        }
        #expect(samples.count > 159_600 && samples.count <= 160_000,
                "First ten seconds permit at most 25 ms of converter startup delay")
        let firstCount = samples.count
        for _ in 0..<100 {
            samples += try #require(capture.convertToWhisperFormat(input))
        }
        let additionalFrames = samples.count - firstCount
        #expect(abs(additionalFrames - 160_000) <= 128,
                "Startup delay must not accumulate or drop buffers during continued input")
        let settled = samples.dropFirst(100)
        #expect(!settled.isEmpty)
        let mean = settled.reduce(0, +) / Float(settled.count)
        #expect(abs(mean - 0.25) < 0.01)
        #expect(samples.allSatisfy { $0.isFinite })
    }

    @Test("Silent input remains silent")
    func silence() throws {
        let capture = AudioCapture(chunkDurationSeconds: 4)
        let converted = try #require(capture.convertToWhisperFormat(sampleBuffer(level: 0)))
        #expect(!converted.isEmpty)
        #expect(converted.allSatisfy { abs($0) < 0.0001 })
    }
}
