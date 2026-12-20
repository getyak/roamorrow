"""Exercise the chat upload encoder on macOS. No microphone, network or account."""

import math
from pathlib import Path
import struct
import subprocess
import tempfile
import wave


root = Path(__file__).resolve().parents[2] / "apps/ios/SoloCompass"
media = (root / "Services/CompanionMediaService.swift").read_text()
model = (root / "Views/CompanionHome/CompanionMediaModels.swift").read_text()


def declaration(source, header):
    start = source.index(header)
    return source[start:source.index("\n}", start) + 2]


with tempfile.TemporaryDirectory() as tmp:
    out = Path(tmp)
    probe = out / "Probe.swift"
    probe.write_text(
        "import Foundation\nimport AVFoundation\n"
        + declaration(model, "enum CompanionVoiceFailure:") + "\n"
        + declaration(media, "enum CompanionVoiceUpload {") + """
@main struct Probe {
    static func main() async throws {
        let data = try await CompanionVoiceUpload.convert(URL(fileURLWithPath: CommandLine.arguments[1]))
        let url = URL(fileURLWithPath: CommandLine.arguments[2])
        try data.write(to: url)
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        precondition(format.sampleRate == 16000 && format.channelCount == 1)
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000)!
        try file.read(into: input)
        // Lossy codecs may add priming frames and trailing padding.
        precondition(abs(Int(input.frameLength) - 32122) < 4096)
        let audio = UnsafeBufferPointer(start: input.floatChannelData![0], count: Int(input.frameLength))
        precondition(audio.contains { abs($0) > 0.01 })
    }
}
""")
    subprocess.run(["swiftc", "-parse-as-library", "-strict-concurrency=complete", "-swift-version", "5",
                    probe, "-o", out / "probe"], check=True)
    # End in the middle of a converter buffer to exercise the final AAC packet.
    with wave.open(str(out / "input.wav"), "wb") as stream:
        stream.setparams((1, 2, 44100, 0, "NONE", ""))
        stream.writeframes(b"".join(struct.pack("<h", round(4000 * math.sin(2 * math.pi * 440 * i / 44100)))
                                    for i in range(44100 * 2 + 337)))
    subprocess.run(["afconvert", "-f", "m4af", "-d", "aac", out / "input.wav", out / "input.m4a"], check=True)
    for ext in ("m4a", "wav"):
        original = out / ("input." + ext)
        before = original.read_bytes()
        result = out / "voice.m4a"
        subprocess.run([out / "probe", original, result], check=True)
        assert original.read_bytes() == before
        assert result.read_bytes()[4:12] == b"ftypM4A "
        assert result.stat().st_size < 64000
        print(ext, "converted to 16 kHz mono AAC, original preserved")
