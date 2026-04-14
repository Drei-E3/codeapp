//
//  RemoteTerminalEscapeSequenceInterceptor.swift
//  Code
//
//  Scans terminal output from a remote (SSH) session for a Code App specific
//  OSC escape sequence that can request the app to open a folder as a
//  workspace. This enables a `padcode .` style workflow for SSH sessions
//  (similar to VSCode's `code .`).
//
//  Emit the sequence from the remote shell, e.g. in `~/.bashrc`:
//
//      padcode() {
//          local target="${1:-.}"
//          local abs
//          abs=$(cd "$target" 2>/dev/null && pwd) || return 1
//          printf '\033]1338;openFolder=%s\007' "$abs"
//      }
//
//  Format: ESC ] 1338 ; openFolder = <absolute_path> BEL
//  (Terminator may also be ESC \ — the OSC String Terminator.)
//

import Foundation

final class RemoteTerminalEscapeSequenceInterceptor {
    /// Called on the main thread whenever the app detects an `openFolder=<path>`
    /// request in the intercepted data.
    var onOpenFolder: ((String) -> Void)?

    private var buffer: [UInt8] = []
    private let maxBuffer = 16 * 1024

    // ESC ] 1 3 3 8 ;
    private let oscPrefix: [UInt8] = [0x1b, 0x5d, 0x31, 0x33, 0x33, 0x38, 0x3b]
    private let esc: UInt8 = 0x1b
    private let bel: UInt8 = 0x07
    private let backslash: UInt8 = 0x5c

    /// Feed raw terminal bytes into the interceptor. The data is otherwise
    /// unmodified — callers should still forward the original bytes to the
    /// terminal for display.
    func feed(data: Data) {
        buffer.append(contentsOf: data)

        // Bound buffer growth in case we never see a terminator.
        if buffer.count > maxBuffer {
            buffer.removeFirst(buffer.count - maxBuffer)
        }

        extractCompletedSequences()
        trimBuffer()
    }

    private func extractCompletedSequences() {
        while let startIdx = findPrefix() {
            // Drop anything before the prefix.
            if startIdx > 0 {
                buffer.removeSubrange(0..<startIdx)
            }
            let payloadStart = oscPrefix.count
            guard let (endIdx, terminatorLen) = findTerminator(from: payloadStart) else {
                // Incomplete sequence; wait for more bytes.
                return
            }
            let payloadBytes = Array(buffer[payloadStart..<endIdx])
            buffer.removeSubrange(0..<(endIdx + terminatorLen))

            if let payload = String(bytes: payloadBytes, encoding: .utf8) {
                parsePayload(payload)
            }
        }
    }

    private func findPrefix() -> Int? {
        let n = buffer.count
        let m = oscPrefix.count
        guard n >= m else { return nil }
        outer: for i in 0...(n - m) {
            for j in 0..<m where buffer[i + j] != oscPrefix[j] {
                continue outer
            }
            return i
        }
        return nil
    }

    /// Returns the terminator start index and its length (1 for BEL, 2 for ESC \).
    private func findTerminator(from start: Int) -> (Int, Int)? {
        var i = start
        while i < buffer.count {
            if buffer[i] == bel {
                return (i, 1)
            }
            if buffer[i] == esc, i + 1 < buffer.count, buffer[i + 1] == backslash {
                return (i, 2)
            }
            i += 1
        }
        return nil
    }

    /// Truncate the buffer to bound memory once no full prefix is present.
    /// Keeps any trailing partial prefix so subsequent feeds can complete it.
    private func trimBuffer() {
        guard !buffer.isEmpty else { return }
        if findPrefix() != nil { return }

        // No complete prefix. Keep only bytes that could still begin one.
        // The longest possible partial prefix length is oscPrefix.count - 1.
        let keep = min(buffer.count, oscPrefix.count - 1)
        if buffer.count > keep {
            buffer.removeFirst(buffer.count - keep)
        }
    }

    private func parsePayload(_ payload: String) {
        // Format: key=value ; additional parameters ignored for forward-compat.
        let firstSegment = payload.split(separator: ";", maxSplits: 1).first.map(String.init) ?? payload
        guard let eqIdx = firstSegment.firstIndex(of: "=") else { return }
        let key = String(firstSegment[..<eqIdx])
        let value = String(firstSegment[firstSegment.index(after: eqIdx)...])
        guard !value.isEmpty else { return }

        switch key {
        case "openFolder":
            DispatchQueue.main.async { [weak self] in
                self?.onOpenFolder?(value)
            }
        default:
            break
        }
    }
}
