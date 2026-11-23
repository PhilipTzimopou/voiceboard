import AVFoundation
import CoreMedia

/// Ηχογραφεί από το μικρόφωνο σε 16 kHz, μονοφωνικό, 16-bit, και φτιάχνει WAV.
/// Ανοίγει μόνο το μικρόφωνο που διάλεξες, με AVCaptureSession. Το AVAudioEngine έδενε την ηχογράφηση
/// με την προεπιλογή του συστήματος (είσοδος και έξοδος μαζί): με Bluetooth ακουστικά άνοιγε το δικό τους
/// μικρόφωνο, αγνοούσε την επιλογή σου και συχνά δεν έδινε καθόλου ήχο.
final class Recorder: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    struct Recording {
        let wav: Data
        let duration: Double
        let peak: Float
    }

    var onLevel: (Float) -> Void = { _ in }
    /// Κάθε νέο κομμάτι ήχου (16 kHz, 16-bit), στο νήμα του ήχου. Το χρησιμοποιεί η αποστολή σε κομμάτια.
    var onSamples: ([Int16]) -> Void = { _ in }

    private var session: AVCaptureSession?
    private var errorObserver: NSObjectProtocol?
    private let queue = DispatchQueue(label: "com.philiptzimopou.voiceboard.recorder")
    private var samples: [Int16] = []
    private var peak: Float = 0
    private let lock = NSLock()
    private let sampleRate = 16_000.0

    /// deviceUID: το μικρόφωνο που διάλεξες στις Ρυθμίσεις· nil = η προεπιλογή του συστήματος.
    func start(deviceUID: String?) throws {
        stopSession()
        lock.lock(); samples.removeAll(keepingCapacity: true); peak = 0; lock.unlock()

        var device = deviceUID.flatMap { AVCaptureDevice(uniqueID: $0) }
        if device == nil {
            if deviceUID != nil { Log.write("Δεν βρέθηκε το μικρόφωνο που διάλεξες, χρησιμοποιώ την προεπιλογή") }
            device = AVCaptureDevice.default(for: .audio)
        }
        guard let device else { throw VoiceError("Δεν βρέθηκε μικρόφωνο") }

        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw VoiceError("Δεν άνοιξε το μικρόφωνο «\(device.localizedName)»") }
        session.addInput(input)

        // Το AVCaptureAudioDataOutput κάνει τη μετατροπή: ό,τι format κι αν έχει το μικρόφωνο, παίρνουμε 16 kHz, 16-bit.
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw VoiceError("Δεν στήθηκε η μετατροπή ήχου") }
        session.addOutput(output)

        errorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            Log.write("Σφάλμα μικροφώνου «\(device.localizedName)»: \(error?.localizedDescription ?? "άγνωστο")")
        }
        self.session = session
        session.startRunning()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Int16>.size
        guard count > 0 else { return }
        var chunk = [Int16](repeating: 0, count: count)
        let status = chunk.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else { return }

        var sum: Float = 0
        for sample in chunk { let value = Float(sample) / 32768; sum += value * value }
        let level = (sum / Float(count)).squareRoot()

        lock.lock()
        samples.append(contentsOf: chunk)
        onSamples(chunk)
        peak = max(peak, level)
        lock.unlock()
        DispatchQueue.main.async { self.onLevel(level) }
    }

    private func stopSession() {
        if let errorObserver { NotificationCenter.default.removeObserver(errorObserver) }
        errorObserver = nil
        session?.stopRunning()
        session = nil
    }

    func stop() -> Recording {
        stopSession()
        lock.lock()
        let captured = samples
        let capturedPeak = peak
        samples.removeAll()
        lock.unlock()
        return Recording(wav: Self.wav(from: captured, sampleRate: Int(sampleRate)),
                         duration: Double(captured.count) / sampleRate,
                         peak: capturedPeak)
    }

    func cancel() { _ = stop() }

    /// Πόσα δείγματα έχουν έρθει από το μικρόφωνο σε αυτή την ηχογράφηση (0 = το μικρόφωνο δεν δίνει ήχο).
    var capturedSamples: Int { lock.lock(); defer { lock.unlock() }; return samples.count }

    static func wav(from samples: [Int16], sampleRate: Int = 16_000) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            data.append(Data(bytes: &little, count: MemoryLayout<T>.size))
        }
        let byteCount = samples.count * 2
        data.append("RIFF".data(using: .ascii)!)
        append(UInt32(36 + byteCount))
        data.append("WAVEfmt ".data(using: .ascii)!)
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate * 2))
        append(UInt16(2)); append(UInt16(16))
        data.append("data".data(using: .ascii)!)
        append(UInt32(byteCount))
        samples.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
        return data
    }
}
