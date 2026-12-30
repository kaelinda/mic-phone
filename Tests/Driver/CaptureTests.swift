// An independent AVFoundation client. It opens only the virtual input and
// computes statistics as samples arrive without writing audio to disk.
import AVFoundation
import Foundation

private let rate = 48_000
private let target = 2 * rate
private let uid = "local.micphone.input"

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("FAIL \(message)\n".utf8))
    exit(1)
}

private final class Meter: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let done = DispatchSemaphore(value: 0)
    private var origin: CMTime?
    private var frames = 0
    private var energy = 0.0
    private var sine = 0.0
    private var cosine = 0.0
    private var maxOffset = 0.0

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard frames < target else { return }
        guard let description = sample.formatDescription,
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              format.mFormatID == kAudioFormatLinearPCM, format.mSampleRate == Double(rate),
              format.mChannelsPerFrame == 1, format.mBytesPerFrame == 4,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              let data = sample.dataBuffer else { fail("expected 48 kHz mono Float32") }

        let pts = sample.presentationTimeStamp
        guard pts.isNumeric else { fail("missing presentation timestamp") }
        if origin == nil { origin = pts }
        let offset = CMTimeSubtract(pts, origin!).seconds * Double(rate) - Double(frames)
        maxOffset = max(maxOffset, abs(offset))

        let count = min(sample.numSamples, target - frames)
        var block = [Float](repeating: 0, count: count)
        let status = block.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
        }
        guard status == noErr else { fail("failed to copy audio samples") }
        for value in block {
            let x = Double(value)
            let angle = Double(frames % 48) * 2 * .pi / 48
            energy += x * x
            sine += x * sin(angle)
            cosine += x * cos(angle)
            frames += 1
        }
        if frames == target { done.signal() }
    }

    func verify(tone: Bool) {
        let rms = sqrt(energy / Double(frames))
        let purity = energy > 0 ? 2 * (sine * sine + cosine * cosine) / (Double(frames) * energy) : 0
        print(String(format: "AVFoundation frames=%d maxPTSOffset=%.3f frames RMS=%.6f purity1kHz=%.6f",
                     frames, maxOffset, rms, purity))
        guard frames == target, maxOffset < 1 else { fail("discontinuous samples") }
        guard tone ? (abs(rms - 0.2 / sqrt(2)) < 0.01 && purity > 0.98) : rms < 0.00001
        else { fail("unexpected audio signal") }
        print(tone ? "PASS 1 kHz" : "PASS silence")
    }
}

private func run() throws {
    guard CommandLine.arguments.count == 2, ["tone", "silence"].contains(CommandLine.arguments[1])
    else { fail("CaptureTests tone | silence") }
    guard let mic = AVCaptureDevice(uniqueID: uid), mic.uniqueID == uid, mic.hasMediaType(.audio)
    else { fail("Mic Phone unavailable") }
    let session = AVCaptureSession()
    let input = try AVCaptureDeviceInput(device: mic)
    guard session.canAddInput(input) else { fail("cannot open Mic Phone") }
    session.addInput(input)
    let output = AVCaptureAudioDataOutput()
    output.audioSettings = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false
    ]
    guard session.canAddOutput(output) else { fail("cannot set up audio capture") }
    session.addOutput(output)
    let meter = Meter()
    let queue = DispatchQueue(label: "MicPhone.CaptureTests")
    output.setSampleBufferDelegate(meter, queue: queue)
    session.startRunning()
    defer { session.stopRunning() }
    guard meter.done.wait(timeout: .now() + 7) == .success else { fail("timeout, check microphone permission") }
    queue.sync { meter.verify(tone: CommandLine.arguments[1] == "tone") }
}

do { try run() } catch { fail(error.localizedDescription) }
