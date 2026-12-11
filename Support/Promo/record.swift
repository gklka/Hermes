// Records an app's windows (none of the desktop or other apps, no pointer) in a part of the
// screen, at the display's resolution, to a ProRes movie. Used by record.py.
//
//     record <pid> <x> <y> <width> <height> <seconds> <out.mov>   (points, top-left origin)
import AVFoundation
import AppKit
import ScreenCaptureKit

let args = CommandLine.arguments
guard args.count == 8, let pid = Int32(args[1]), let x = Double(args[2]), let y = Double(args[3]),
      let w = Double(args[4]), let h = Double(args[5]), let seconds = Double(args[6]) else {
    FileHandle.standardError.write(Data("usage: record <pid> <x> <y> <width> <height> <seconds> <out.mov>\n".utf8))
    exit(1)
}
let output = URL(fileURLWithPath: args[7])
try? FileManager.default.removeItem(at: output)

final class Recorder: NSObject, SCStreamOutput {
    let writer: AVAssetWriter
    let input: AVAssetWriterInput
    var started = false

    init(width: Int, height: Int) throws {
        writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.proRes422HQ, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        writer.startWriting()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
        if !started {
            writer.startSession(atSourceTime: buffer.presentationTimeStamp)
            started = true
        }
        if input.isReadyForMoreMediaData { input.append(buffer) }
    }
}

let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
guard let app = content.applications.first(where: { $0.processID == pid }) else { fatalError("No app with pid \(pid)") }
let area = CGRect(x: x, y: y, width: w, height: h)
guard let display = content.displays.first(where: { $0.frame.intersects(area) }) ?? content.displays.first else { fatalError("No display") }
let screen = NSScreen.screens.first { $0.frame.width == display.frame.width && $0.frame.height == display.frame.height }
let scale = screen?.backingScaleFactor ?? 2

// All of the app's windows, also the ones that open while recording (sheets, panels, popovers).
let filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
let config = SCStreamConfiguration()
config.sourceRect = area.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
config.width = Int(w * scale)
config.height = Int(h * scale)
config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
config.showsCursor = false
config.pixelFormat = kCVPixelFormatType_32BGRA
config.backgroundColor = .black
config.queueDepth = 8

let recorder = try Recorder(width: config.width, height: config.height)
let stream = SCStream(filter: filter, configuration: config, delegate: nil)
try stream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: DispatchQueue(label: "record"))
try await stream.startCapture()
print("recording", terminator: "\n")
fflush(stdout)
try await Task.sleep(for: .seconds(seconds))
try await stream.stopCapture()
recorder.input.markAsFinished()
await recorder.writer.finishWriting()
print("saved \(output.path) \(config.width)x\(config.height)")
