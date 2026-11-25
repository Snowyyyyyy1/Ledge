import AppKit
@preconcurrency import ScreenCaptureKit
import CoreMedia

/// Coalesces capture callbacks into the newest IOSurface before delivering it
/// to the main actor. ScreenCaptureKit invokes the output on its own queue, so
/// both the callback and the latest-frame mailbox must be synchronized.
final class SurfaceFrameSink: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var latest: SurfaceBox?
    private var deliveryScheduled = false
    private var disconnected = false
    private var handlerEpoch: UInt64 = 0
    private var stopDelivered = false
    private var lastCaptureActivityAt: TimeInterval?
    private var onFrame: (@MainActor (SurfaceBox) -> Void)?
    private var onStop: (@MainActor (String) -> Void)?

    func setHandler(
        onFrame: (@MainActor (SurfaceBox) -> Void)?,
        onStop: (@MainActor (String) -> Void)? = nil
    ) {
        lock.lock()
        guard !disconnected else {
            lock.unlock()
            return
        }
        handlerEpoch &+= 1
        stopDelivered = false
        self.onFrame = onFrame
        self.onStop = onStop
        lock.unlock()
    }

    func disconnect() {
        lock.lock()
        disconnected = true
        handlerEpoch &+= 1
        stopDelivered = true
        onFrame = nil
        onStop = nil
        latest = nil
        deliveryScheduled = false
        lastCaptureActivityAt = nil
        lock.unlock()
    }

    /// Activity is recorded on ScreenCaptureKit's sample-handler queue. The
    /// animation watchdog can therefore distinguish a stalled capture stream
    /// from a temporarily busy main actor.
    func captureActivityTimestamp() -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return lastCaptureActivityAt
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sampleBuffer, createIfNecessary: false
              ) as? [[SCStreamFrameInfo: Any]],
              let kind = ScreenCaptureFramePolicy.kind(
                status: attachments.first?[.status] as? NSNumber
              )
        else { return }

        if kind == .heartbeat {
            markCaptureActivity()
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              CVPixelBufferGetWidth(pixelBuffer) > 0,
              CVPixelBufferGetHeight(pixelBuffer) > 0,
              let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
        else { return }

        let box = SurfaceBox(surface: surface)
        lock.lock()
        guard !disconnected else {
            lock.unlock()
            return
        }
        latest = box
        lastCaptureActivityAt = CACurrentMediaTime()
        guard !deliveryScheduled else {
            lock.unlock()
            return
        }
        deliveryScheduled = true
        let hasHandler = onFrame != nil
        lock.unlock()

        guard hasHandler else {
            lock.lock()
            latest = nil
            deliveryScheduled = false
            lock.unlock()
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let delivery = takeLatest()
            if let surface = delivery.surface {
                delivery.callback?(surface)
            }
        }
    }

    private func markCaptureActivity() {
        lock.lock()
        guard !disconnected else {
            lock.unlock()
            return
        }
        lastCaptureActivityAt = CACurrentMediaTime()
        lock.unlock()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let message = error.localizedDescription
        lock.lock()
        guard !disconnected, !stopDelivered, let callback = onStop else {
            lock.unlock()
            return
        }
        stopDelivered = true
        let epoch = handlerEpoch
        lock.unlock()
        Task { @MainActor [weak self] in
            guard let self, self.isCallbackCurrent(epoch) else { return }
            callback(message)
        }
    }

    private func isCallbackCurrent(_ epoch: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !disconnected && handlerEpoch == epoch
    }

    private func takeLatest() -> (
        surface: SurfaceBox?,
        callback: (@MainActor (SurfaceBox) -> Void)?
    ) {
        lock.lock()
        let delivery = (latest, onFrame)
        latest = nil
        deliveryScheduled = false
        lock.unlock()
        return (surface: delivery.0, callback: delivery.1)
    }

}
