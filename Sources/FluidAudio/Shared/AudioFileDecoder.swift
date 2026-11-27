@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import os

/// Decodes the first audio track of a file to Float32 PCM at the track's own
/// sample rate and channel count, through `AVAssetReader`.
///
/// Files are not read with `AVAudioFile` because AudioToolbox misreads some
/// MP4/M4A files: it keeps only the low 32 bits of a version-1 edit list's
/// segment duration. With a large movie timescale (ffmpeg and yt-dlp write
/// 11 289 600 = 44 100 × 256) any file longer than ~6 min 20 s wraps around,
/// and `AVAudioFile.length` reports a fraction of the audio — a 13 min video
/// reads as 37.7 s — with no error. `AVAssetReader` applies the edit list
/// correctly, and it also opens movie containers (mov, mp4 with video) that
/// `AVAudioFile` does not.
final class AudioFileDecoder {
    /// Format of every buffer `next()` returns: Float32, deinterleaved, at the
    /// track's sample rate and channel count.
    let format: AVAudioFormat

    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private var pending: CMSampleBuffer?

    init(url: URL) throws {
        let asset = AVURLAsset(url: url)
        let track = try Self.firstAudioTrack(of: asset, url: url)
        reader = try AVAssetReader(asset: asset)
        // No sample-rate or channel keys: the track keeps its own, so the
        // caller's AVAudioConverter does all resampling and downmixing.
        output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: true,
                AVLinearPCMIsBigEndianKey: false,
            ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else {
            throw AudioFileDecoderError.readFailed(url, reader.error)
        }
        // The decoded format is only known from the first buffer.
        guard let first = output.copyNextSampleBuffer() else {
            throw reader.status == .failed
                ? AudioFileDecoderError.readFailed(url, reader.error) : AudioFileDecoderError.noAudio(url)
        }
        guard let description = CMSampleBufferGetFormatDescription(first) else {
            throw AudioConverterError.sampleBufferFormatMissing
        }
        format = AVAudioFormat(cmAudioFormatDescription: description)
        pending = first
    }

    /// The next decoded chunk, or nil at the end of the track.
    func next() throws -> AVAudioPCMBuffer? {
        while true {
            guard let sampleBuffer = pending ?? output.copyNextSampleBuffer() else {
                if reader.status == .failed { throw AudioFileDecoderError.readFailed(nil, reader.error) }
                return nil
            }
            pending = nil
            let frames = CMSampleBufferGetNumSamples(sampleBuffer)
            guard frames > 0 else { continue }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
                throw AudioConverterError.failedToCreateBuffer
            }
            buffer.frameLength = AVAudioFrameCount(frames)
            let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
            guard status == noErr else { throw AudioConverterError.sampleBufferCopyFailed(status) }
            return buffer
        }
    }

    /// Loads the asset's tracks synchronously. The completion handler runs on a
    /// dispatch queue, not the Swift concurrency pool, so waiting is safe from
    /// any caller.
    private static func firstAudioTrack(of asset: AVURLAsset, url: URL) throws -> AVAssetTrack {
        let result = OSAllocatedUnfairLock<Result<[AVAssetTrack], Error>?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        asset.loadTracks(withMediaType: .audio) { tracks, error in
            nonisolated(unsafe) let tracks = tracks
            result.withLock {
                $0 = tracks.map { .success($0) } ?? .failure(AudioFileDecoderError.readFailed(url, error))
            }
            done.signal()
        }
        done.wait()
        guard let track = try result.withLock({ $0 })?.get().first else {
            throw AudioFileDecoderError.noAudio(url)
        }
        return track
    }
}

enum AudioFileDecoderError: LocalizedError {
    case noAudio(URL)
    case readFailed(URL?, Error?)

    var errorDescription: String? {
        switch self {
        case .noAudio(let url):
            return "No audio track in \(url.lastPathComponent)"
        case .readFailed(let url, let error):
            let name = url.map { " \($0.lastPathComponent)" } ?? ""
            return "Failed to read audio\(name): \(error?.localizedDescription ?? "unknown error")"
        }
    }
}
