import Foundation

/// Upstream publishes Silero 6.3 as TorchScript. Its pinned ZIP stores the 16 kHz
/// tensors as uncompressed F32. Copy those bytes into transcribe.cpp's GGUF layout
/// without loading Python, unpickling data or executing the model archive.
enum Silero63 {
    static let source =
        "https://raw.githubusercontent.com/snakers4/silero-vad/63d4a2a7bfce8cd9bb39ed8fa0afcb5236d73e01/src/silero_vad/data/silero_vad.jit"
    static let downloadSize: Int64 = 2_241_404
    static let sourceHash = "07b3e9d41c520f59db3ca3f38fb944eb87e641bc3108ba14254f062b3fd9b24a"

    static func convert(_ file: URL) throws {
        guard try FileIdentity(file).size == downloadSize, try checksum(file) == sourceHash else {
            throw Issue(localized("Файл Silero VAD 6.3 не прошёл проверку."))
        }
        let archive = try Data(contentsOf: file)
        guard archive.count == downloadSize else { throw Issue(localized("Файл модели изменился.")) }
        // Entries silero_vad/data/2...16 from the exact archive above, in GGML
        // dimension order. The installer verifies the resulting GGUF hash too.
        let entries: [(name: String, start: Int, shape: [Int])] = [
            ("frontend.stft_basis", 192, [256, 258]),
            ("enc.0.conv.weight", 264512, [3, 129, 128]), ("enc.0.conv.bias", 462784, [128]),
            ("enc.1.conv.weight", 463424, [3, 128, 64]), ("enc.1.conv.bias", 561856, [64]),
            ("enc.2.conv.weight", 562240, [3, 64, 64]), ("enc.2.conv.bias", 611520, [64]),
            ("enc.3.conv.weight", 611904, [3, 64, 128]), ("enc.3.conv.bias", 710336, [128]),
            ("lstm.weight_ih", 710976, [128, 512]), ("lstm.weight_hh", 973248, [128, 512]),
            ("lstm.bias_ih", 1_235_520, [512]), ("lstm.bias_hh", 1_237_696, [512]),
            ("head.weight", 1_239_872, [128]), ("head.bias", 1_240_512, [1]),
        ]
        var output = Data("GGUF".utf8)
        func u32(_ value: Int) {
            withUnsafeBytes(of: UInt32(value).littleEndian) { output.append(contentsOf: $0) }
        }
        func u64(_ value: Int) {
            withUnsafeBytes(of: UInt64(value).littleEndian) { output.append(contentsOf: $0) }
        }
        func string(_ value: String) {
            u64(value.utf8.count)
            output.append(contentsOf: value.utf8)
        }
        func align() { output.append(Data(count: (32 - output.count % 32) % 32)) }
        let strings = [
            ("general.architecture", "silero_vad"), ("general.name", "Silero VAD v6.3"),
            ("general.basename", "silero-vad"), ("general.version", "v6.3"),
            ("general.size_label", "309K"), ("general.author", "Silero Team"),
            ("general.organization", "snakers4"), ("general.license", "mit"), ("general.license.name", "MIT"),
            ("general.license.link", "https://github.com/snakers4/silero-vad/blob/master/LICENSE"),
            ("general.repo_url", "https://github.com/snakers4/silero-vad"),
            ("general.source.url", "https://github.com/snakers4/silero-vad/tree/v6.3"),
            (
                "general.description",
                "Silero VAD 16 kHz voice activity detector (STFT, 4-layer conv encoder, LSTM cell, sigmoid head): one speech probability per 32 ms frame."
            ),
        ]
        let frontend = [
            ("stt.frontend.sample_rate", 16000), ("stt.frontend.n_fft", 256), ("stt.frontend.hop_length", 128),
            ("stt.vad.frame_samples", 512), ("stt.silero_vad.context_samples", 64),
            ("stt.silero_vad.reflect_pad", 64),
        ]
        func metadata(_ key: String, _ value: String) {
            string(key)
            u32(8)
            string(value)
        }
        func number(_ key: String, _ value: Int) {
            string(key)
            u32(4)
            u32(value)
        }
        u32(3)
        u64(entries.count)
        u64(30)
        for (key, value) in strings { metadata(key, value) }
        number("general.file_type", 0)
        string("general.tags")
        u32(9)
        u32(8)
        u64(1)
        string("voice-activity-detection")
        metadata("stt.variant", "silero-vad-v6.3")
        metadata("stt.silero_vad.source_sha256", sourceHash)
        for (key, value) in frontend { number(key, value) }
        for (key, values) in [("encoder_channels", [129, 128, 64, 64, 128]), ("encoder_strides", [1, 2, 2, 1])] {
            string("stt.silero_vad." + key)
            u32(9)
            u32(5)
            u64(values.count)
            values.forEach(u32)
        }
        number("stt.silero_vad.lstm_hidden", 128)
        for key in ["streaming", "translate", "lang_detect", "speaker_diarization"] {
            string("stt.capability." + key)
            u32(7)
            output.append(key == "streaming" ? 1 : 0)
        }
        var offset = 0
        for entry in entries {
            string(entry.name)
            u32(entry.shape.count)
            entry.shape.forEach(u64)
            u32(0)
            u64(offset)
            offset += entry.shape.reduce(4, *)
        }
        align()
        for entry in entries {
            output.append(archive[entry.start..<(entry.start + entry.shape.reduce(4, *))])
        }
        align()
        try Task.checkCancellation()
        try output.write(to: file, options: .atomic)
    }
}
