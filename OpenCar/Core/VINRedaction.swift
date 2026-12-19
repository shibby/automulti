/// Takes the vehicle's serial number out of adapter traffic before any of it leaves the phone.
///
/// A VIN is seventeen characters, and they are not equally sensitive. The first eleven say who built the
/// car, what it is, the model year and the plant: that is what makes a shared session worth anything, and
/// it is sent as `vin_prefix`. The last six are the serial number, and the serial is what turns "a 2019
/// Duster" into "this Duster". The full VIN goes to the server in exactly one field, `vehicle.vin`, where it
/// is keyed-hashed and dropped (see `docs/data-sharing.md` in the website repository); everywhere else the
/// serial must already be gone when the payload is written.
///
/// Traffic is where it hides. The VIN request is answered in hex, so the serial is in the raw reply even
/// though nobody typed it, and this app writes a VIN-derived tag into its own info lines. Two passes:
///
/// 1. Every reply to a VIN request (`0902`, `09 02`, UDS `22F190`) is replaced by `[redacted:vin]`. The line
///    and its timestamp stay, because "the car answered the VIN request, and when" is itself data.
/// 2. Belt and braces: the serial is searched for in every line as ASCII, as contiguous hex and as
///    space-separated hex, and masked with `*` or `XX`.
///
/// Pass 2 cannot see a serial that an ISO-TP reply split across two CAN frames, because the next frame's
/// header and sequence byte sit between its bytes. That is what pass 1 is for, and why pass 1 does not
/// depend on knowing the VIN: a car whose VIN failed the shape check still had its reply redacted.
///
/// Pure: no I/O, no globals, the same input gives the same output, so it can be tested on its own.
import Foundation

enum VINRedaction {
    static let redacted = "[redacted:vin]"

    /// Characters 12–17 of a seventeen-character VIN, uppercased. Nil for anything that is not that shape,
    /// in which case there is no serial to look for and only pass 1 applies.
    static func serial(of vin: String?) -> String? {
        guard let vin else { return nil }
        let v = vin.trimmingCharacters(in: .whitespaces).uppercased()
        guard v.count == 17, v.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return String(v.suffix(6))
    }

    /// The first eleven characters: maker, descriptor, check digit, model year, plant.
    static func prefix(of vin: String?) -> String? {
        guard let vin else { return nil }
        let v = vin.trimmingCharacters(in: .whitespaces).uppercased()
        guard v.count >= 11 else { return nil }
        return String(v.prefix(11))
    }

    /// Whether a transmitted command asks for the VIN. Spaces and case do not matter, and a trailing
    /// single hex digit is allowed because an ELM327 accepts an expected-reply count after the request
    /// (`09021`).
    static func isVINRequest(_ text: String) -> Bool {
        let n = normalised(text)
        for request in ["0902", "22F190"] where n.hasPrefix(request) {
            let rest = n.dropFirst(request.count)
            if rest.isEmpty { return true }
            if rest.count == 1, rest.allSatisfy(\.isHexDigit) { return true }
        }
        return false
    }

    /// Whether a received line looks like a VIN answer on its own: the positive reply to 09 02 (`49 02`)
    /// or to UDS 22 F190 (`62 F1 90`). Only used for replies whose request is not in the log — the log is
    /// a ring buffer, so on a long session the request can have scrolled off while its reply is still the
    /// first line. Not used anywhere else, because `4902` can turn up inside unrelated hex by chance.
    static func looksLikeVINReply(_ text: String) -> Bool {
        let n = normalised(text)
        return n.contains("4902") || n.contains("62F190")
    }

    /// Masks the VIN's serial (characters 12–17) wherever it appears in one free-text field — as ASCII, as
    /// contiguous hex and as space-separated hex. For the VAG module fields (`coding`, `system_name`, …)
    /// that are built outside the traffic log but can still carry the serial: a module's coding or declared
    /// name may embed it. Returns the text unchanged when the VIN is not a 17-character shape, so there is
    /// no serial to look for. The whole VIN itself never reaches a module field — it is dropped, not masked.
    static func maskSerial(in text: String, vin: String?) -> String {
        guard let serial = serial(of: vin) else { return text }
        return Masks(serial: serial).apply(to: text, freeText: false)
    }

    /// Both passes over a session's traffic. `vin` is what the vehicle reported, if anything.
    static func sanitize(_ lines: [SharePayload.TrafficLine], vin: String?) -> [SharePayload.TrafficLine] {
        var stream = Stream(vin: vin)
        return stream.apply(lines)
    }

    /// `sanitize` over a traffic file read in chunks: whether the last request asked for the VIN is carried
    /// from one chunk to the next, so a reply that starts a chunk is still redacted.
    struct Stream {
        private let masks: Masks?
        private var afterVINRequest = false
        private var seenTx = false

        init(vin: String?) { masks = VINRedaction.serial(of: vin).map(Masks.init) }

        mutating func apply(_ lines: [SharePayload.TrafficLine]) -> [SharePayload.TrafficLine] {
            lines.map { apply($0) }
        }

        mutating func apply(_ line: SharePayload.TrafficLine) -> SharePayload.TrafficLine {
            var out = line
            switch line.dir {
            case "tx":
                seenTx = true
                afterVINRequest = VINRedaction.isVINRequest(line.text)
            case "rx":
                // Every reply until the next request belongs to this request: a multi-ECU car answers once
                // per ECU, and an adapter may split one answer over several reads.
                if afterVINRequest || (!seenTx && VINRedaction.looksLikeVINReply(line.text)) {
                    out.text = VINRedaction.redacted
                    return out
                }
            default:
                break
            }
            if let masks { out.text = masks.apply(to: out.text, freeText: line.dir != "tx" && line.dir != "rx") }
            return out
        }
    }

    /// For decoded text (a reading's value or note): this car's serial masked as everywhere else, and any other
    /// seventeen-character VIN in the text (another car's, or this car's when its VIN is not known) keeps its
    /// first eleven characters and loses its serial. A run counts as a VIN only when it is exactly seventeen VIN
    /// characters with at least one letter a hex string cannot hold, so a raw hex value is not taken for one.
    static func maskVINs(in text: String, vin: String?, otherVIN: String? = nil) -> String {
        var t = maskSerial(in: text, vin: vin)
        if let other = otherVIN, other.uppercased() != vin?.uppercased() { t = maskSerial(in: t, vin: other) }
        let chars = Array(t)
        guard chars.count >= 17 else { return t }
        func upper(_ c: Character) -> Character? { c.isASCII ? c.uppercased().first : nil }
        func vinChar(_ c: Character) -> Bool { upper(c).map(isVINChar) ?? false }
        var out = chars
        var k = 0
        while k < chars.count {
            guard vinChar(chars[k]) else { k += 1; continue }
            var end = k
            while end < chars.count && vinChar(chars[end]) { end += 1 }
            if end - k == 17, chars[k..<end].contains(where: { c in
                guard let u = upper(c) else { return false }
                return u.isLetter && !u.isHexDigit
            }) {
                for i in (k + 11)..<end { out[i] = "*" }
            }
            k = end
        }
        return String(out)
    }

    /// Precompiled once per session rather than per line: a session can hold a hundred thousand lines.
    private struct Masks {
        let ascii: NSRegularExpression
        let hex: NSRegularExpression
        /// The app's own lines name an unnamed car by the last four characters of its VIN
        /// (`VehicleRecord.shortTag`). Four of the six serial digits is most of the serial, so in the
        /// app's own prose those go too. Not applied to tx/rx, where four digits in a row are often just
        /// a reading.
        let tail: NSRegularExpression

        init(serial: String) {
            let escaped = NSRegularExpression.escapedPattern(for: serial)
            ascii = try! NSRegularExpression(pattern: escaped, options: [.caseInsensitive])
            // Each ASCII character as two hex digits, with at most one space between pairs, so one pattern
            // matches "313233343536" and "31 32 33 34 35 36" alike.
            let pairs = serial.utf8.map { String(format: "%02X", $0) }
            hex = try! NSRegularExpression(pattern: pairs.joined(separator: " ?"), options: [.caseInsensitive])
            let tailText = NSRegularExpression.escapedPattern(for: String(serial.suffix(4)))
            tail = try! NSRegularExpression(pattern: tailText, options: [.caseInsensitive])
        }

        func apply(to text: String, freeText: Bool) -> String {
            // Hex first: masking the ASCII form first could break up a hex run that happened to contain it.
            var s = replace(hex, in: text) { match in
                String(match.map { $0 == " " ? " " : "X" })
            }
            s = replace(ascii, in: s) { String(repeating: "*", count: $0.count) }
            if freeText { s = replace(tail, in: s) { String(repeating: "*", count: $0.count) } }
            return s
        }

        private func replace(_ re: NSRegularExpression, in text: String,
                             with make: (String) -> String) -> String {
            let ns = text as NSString
            let matches = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { return text }
            let out = NSMutableString(string: text)
            // Back to front, so earlier ranges stay valid as later ones are rewritten.
            for m in matches.reversed() {
                out.replaceCharacters(in: m.range, with: make(ns.substring(with: m.range)))
            }
            return out as String
        }
    }

    private static func normalised(_ text: String) -> String {
        text.uppercased().filter { !$0.isWhitespace }
    }

    // MARK: - VIN tokens (share v2)
    //
    // In the v2 payload a VIN is never dropped wholesale where it can be split reliably: the first eleven
    // characters (maker, model, chassis code, model year, plant) travel in clear as a token, and the serial
    // (12–17) is never sent — the server swaps `[vin:<first 11>]` for `<first 11>:<keyed hash>`. Where a VIN
    // cannot be split reliably (raw capture, coding bytes, free traffic text) the old whole-VIN redaction
    // stays (`sanitize` / `maskSerial`), so the serial never leaves even as a prefix. See `docs/data-sharing.md`
    // ("VIN kuralı, v2") and the desktop's `share_sanitize.py`.

    /// The VIN character set (ISO 3779 excludes I, O and Q), seventeen long, uppercased. Nil otherwise.
    static func validVIN(_ text: String?) -> String? {
        guard let text else { return nil }
        let v = text.trimmingCharacters(in: .whitespaces).uppercased()
        guard v.count == 17 else { return nil }
        return v.allSatisfy { isVINChar($0) } ? v : nil
    }

    private static func isVINChar(_ c: Character) -> Bool {
        guard c.isASCII, let a = c.asciiValue else { return false }
        if a >= 0x30 && a <= 0x39 { return true }               // 0-9
        guard a >= 0x41 && a <= 0x5A else { return false }      // A-Z
        return a != 0x49 && a != 0x4F && a != 0x51              // not I, O, Q
    }

    /// The token that stands in for a VIN found in a field that can be split reliably. `found` is the VIN read
    /// out of the value (see `vinFromBytesText`); `carVIN` is what the car reported this session.
    /// - not a VIN                → `[redacted:vin]`
    /// - this car's VIN           → `[vin:<first 11>]`      (server appends the keyed hash of the serial)
    /// - another car's VIN        → `[vin:<first 11>:other]`  (serial dropped, never hashed)
    static func vinToken(found: String?, carVIN: String?) -> String {
        guard let v = validVIN(found) else { return redacted }
        let prefix = String(v.prefix(11))
        if let car = validVIN(carVIN), v == car { return "[vin:\(prefix)]" }
        return "[vin:\(prefix):other]"
    }

    /// Finds a VIN inside one field's value, without ever reading hex digits as if they were VIN letters.
    /// - a bare 17-char VIN                 → itself
    /// - only hex digits and spaces         → strip an optional leading `62F190`, decode the hex as ASCII,
    ///                                        then look for a VIN in the decoded text (never in the digits)
    /// - anything else                      → the first VIN in the upper-cased text
    static func vinFromBytesText(_ text: String) -> String? {
        if let v = validVIN(text) { return v }
        let noSpace = text.filter { !$0.isWhitespace }
        if !noSpace.isEmpty, noSpace.allSatisfy({ $0.isHexDigit && $0.isASCII }) {
            var hex = noSpace.uppercased()
            for lead in ["62F190", "22F190"] where hex.hasPrefix(lead) { hex = String(hex.dropFirst(lead.count)); break }
            guard hex.count % 2 == 0 else { return nil }
            var ascii = ""
            var i = hex.startIndex
            while i < hex.endIndex {
                let j = hex.index(i, offsetBy: 2)
                guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
                ascii.append(Character(UnicodeScalar(b)))
                i = j
            }
            return firstVIN(in: ascii.uppercased())
        }
        return firstVIN(in: text.uppercased())
    }

    /// The first run of seventeen VIN characters in `text` (already upper-cased), or nil.
    private static func firstVIN(in text: String) -> String? {
        let chars = Array(text)
        guard chars.count >= 17 else { return nil }
        var run = 0, start = 0
        for (k, c) in chars.enumerated() {
            if isVINChar(c) {
                if run == 0 { start = k }
                run += 1
                if run == 17 { return String(chars[start..<start + 17]) }
            } else {
                run = 0
            }
        }
        return nil
    }

    /// A key whose own name marks the value as holding a VIN answer: `vin` (any case) or a raw F190 read.
    private static func isVINKey(_ key: String) -> Bool {
        let k = key.uppercased()
        if k == "VIN" { return true }
        return k == "F190" || k == "22F190" || k == "62F190"
    }

    private static let f190ValueKeys: Set<String> =
        ["hex", "value_hex", "old_hex", "new_hex", "readback_hex", "raw", "text", "data"]

    /// Walks a decoded JSON structure and replaces every VIN that sits in a field it can locate reliably with
    /// a `vinToken`: a `vin` key, a raw F190 answer key, or a value key (`hex`, `raw`, …) inside a record whose
    /// `did` / `id_hex` is F190. Everything else is returned unchanged; the serial masking (`maskSerial`) still
    /// runs over the result for the belt-and-braces pass, as v1 does for traffic.
    static func scrubVINFields(_ value: JSONValue, carVIN: String?) -> JSONValue {
        switch value {
        case .array(let items):
            return .array(items.map { scrubVINFields($0, carVIN: carVIN) })
        case .object(let obj):
            let did = (obj["did"]?.string ?? obj["id_hex"]?.string).map { $0.uppercased().filter { !$0.isWhitespace } }
            let didIsF190 = did == "F190" || did == "22F190" || did == "62F190"
            var out = JSONValue.JSONObject()
            for (key, v) in obj.pairs {
                if case .string(let s) = v, !s.isEmpty,
                   isVINKey(key) || (didIsF190 && f190ValueKeys.contains(key.lowercased())) {
                    out[key] = .string(vinToken(found: vinFromBytesText(s), carVIN: carVIN))
                } else {
                    out[key] = scrubVINFields(v, carVIN: carVIN)
                }
            }
            return .object(out)
        default:
            return value
        }
    }
}

/// Text a control unit stored about the people around the car, kept out of what is shared.
///
/// A fault's snapshot (UDS 19 04, and VW's 19 06) is the unit's own record of the moment the fault was set, and
/// on an infotainment or telematics unit that record is often text: the name of the phone that was paired, a
/// Wi-Fi network, a Bluetooth or network address. A real BMW G20 head unit stored "<owner> iPhone'u" and the
/// phone's MAC address that way (2026-12-13). Those describe the owner, not the car, so:
///
/// - in the shared module results, every run of four or more text bytes in a snapshot is masked (`XX`), the
///   bytes around them kept;
/// - in the traffic, the replies to a snapshot request are replaced by `[redacted:snapshot]`. The ISO-TP frames
///   split the text, so it cannot be found and masked there.
enum PrivateText {
    static let redactedSnapshot = "[redacted:snapshot]"

    private static let snapshotRequest = try! NSRegularExpression(pattern: "19(04|06)[0-9A-F]{8}$")

    /// Whether a transmitted line asks for a fault snapshot or extended data (`19 04` / `19 06` + DTC + record).
    static func isSnapshotRequest(_ text: String) -> Bool {
        let n = text.uppercased().filter { $0.isHexDigit }
        return snapshotRequest.firstMatch(in: n, range: NSRange(location: 0, length: (n as NSString).length)) != nil
    }

    /// Bytes as hex (space-separated or contiguous) with every run of 4+ text bytes (printable ASCII or UTF-8)
    /// replaced by `XX`. Anything that is not hex bytes is returned unchanged.
    static func maskTextRuns(_ hex: String) -> String {
        let spaced = hex.contains(" ")
        let tokens: [String]
        if spaced {
            tokens = hex.split(separator: " ").map(String.init)
        } else {
            guard hex.count % 2 == 0 else { return hex }
            var t: [String] = []
            var i = hex.startIndex
            while i < hex.endIndex { let j = hex.index(i, offsetBy: 2); t.append(String(hex[i..<j])); i = j }
            tokens = t
        }
        var bytes: [UInt8] = []
        for t in tokens {
            guard t.count == 2, let b = UInt8(t, radix: 16) else { return hex }
            bytes.append(b)
        }
        let mask = textRuns(bytes)
        let out = tokens.indices.map { mask[$0] ? "XX" : tokens[$0] }
        return out.joined(separator: spaced ? " " : "")
    }

    /// True for each byte inside a run of at least four text bytes with at least two letters or digits.
    static func textRuns(_ b: [UInt8]) -> [Bool] {
        var text = [Bool](repeating: false, count: b.count)
        var i = 0
        while i < b.count {
            let c = b[i]
            if c >= 0x20 && c <= 0x7E { text[i] = true; i += 1; continue }
            // A whole UTF-8 sequence (lead byte and its continuation bytes) counts as text.
            let n = c >= 0xC2 && c <= 0xDF ? 1 : c >= 0xE0 && c <= 0xEF ? 2 : c >= 0xF0 && c <= 0xF4 ? 3 : 0
            if n > 0, i + n < b.count, (1...n).allSatisfy({ b[i + $0] & 0xC0 == 0x80 }) {
                for k in 0...n { text[i + k] = true }
                i += n + 1
                continue
            }
            i += 1
        }
        var mask = [Bool](repeating: false, count: b.count)
        var start = 0
        while start < b.count {
            guard text[start] else { start += 1; continue }
            var end = start
            while end < b.count && text[end] { end += 1 }
            let alnum = b[start..<end].filter { ($0 >= 0x30 && $0 <= 0x39) || ($0 | 0x20 >= 0x61 && $0 | 0x20 <= 0x7A) }.count
            if end - start >= 4 && alnum >= 2 { for k in start..<end { mask[k] = true } }
            start = end
        }
        return mask
    }

    /// Replies to a snapshot request, until the next transmitted line, become `[redacted:snapshot]`.
    static func redactSnapshots(_ lines: [SharePayload.TrafficLine]) -> [SharePayload.TrafficLine] {
        var r = SnapshotRedactor()
        return r.apply(lines)
    }

    /// `redactSnapshots` over a traffic file read in chunks: a snapshot request at the end of one chunk still
    /// hides the replies that start the next.
    struct SnapshotRedactor {
        private var hide = false

        mutating func apply(_ lines: [SharePayload.TrafficLine]) -> [SharePayload.TrafficLine] {
            lines.map { line in
                var out = line
                if line.dir == "tx" { hide = PrivateText.isSnapshotRequest(line.text) } else if line.dir == "rx" && hide { out.text = PrivateText.redactedSnapshot }
                return out
            }
        }
    }
}
