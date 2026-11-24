import Foundation

/// Failure while building an `HTTPBody`.
nonisolated
public enum HTTPBodyError: Error, Equatable, Sendable {
    /// A part name, filename, or content type contains an ASCII control character.
    case invalidMultipartHeader
    /// The boundary is empty, longer than 70 characters, or outside RFC 2046 `bchars`.
    case invalidBoundary
    /// The boundary occurs in a part name, filename, content type, or bytes.
    case boundaryCollision
}

/// One part of a `multipart/form-data` body.
///
/// `init(name:value:)` stores UTF-8 text and sets no filename or part content type.
nonisolated
public struct MultipartPart: Sendable, Equatable {
    public let name: String
    public let data: Data
    public let filename: String?
    public let contentType: String?

    public init(
        name: String,
        data: Data,
        filename: String? = nil,
        contentType: String? = nil
    ) {
        self.name = name
        self.data = data
        self.filename = filename
        self.contentType = contentType
    }

    /// UTF-8 text field. No filename and no part content type.
    public init(name: String, value: String) {
        self.init(name: name, data: Data(value.utf8))
    }
}

/// Request body bytes and an optional `Content-Type`.
///
/// `.json(Data)` is already-encoded bytes plus `application/json`.
/// Use `json(_:encoder:)` to encode an `Encodable` value.
/// `.formURLEncoded(Data)` is already-encoded
/// `application/x-www-form-urlencoded` bytes. Use `formURLEncoded(_:)` to
/// encode fields.
/// `.multipart(Data, boundary:)` is an encoded multipart body. Use
/// `multipart(_:boundary:)` to build one. The content type includes the
/// boundary.
/// `.raw` uses the given content type, or none.
nonisolated
public enum HTTPBody: Sendable {
    /// Encoded JSON. Content type is `application/json`.
    case json(Data)
    /// Encoded `application/x-www-form-urlencoded` bytes.
    case formURLEncoded(Data)
    /// Encoded `multipart/form-data` bytes. `boundary` is the delimiter token.
    case multipart(Data, boundary: String)
    /// Arbitrary bytes. `contentType` is used only when the request does not
    /// already have a `Content-Type` header.
    case raw(Data, contentType: String?)

    /// Encodes `value` and returns `.json`.
    public static func json(
        _ value: some Encodable,
        encoder: JSONEncoder = JSONEncoder()
    ) throws -> HTTPBody {
        .json(try encoder.encode(value))
    }

    /// Encodes `items` as `application/x-www-form-urlencoded`.
    ///
    /// Names and values use UTF-8. Unreserved characters are ASCII
    /// alphanumerics and `*`, `-`, `.`, `_`. Spaces are `+`. A `nil` value
    /// is an empty string. Order and repeated names are kept.
    public static func formURLEncoded(_ items: [URLQueryItem]) -> HTTPBody {
        .formURLEncoded(encodeForm(items))
    }

    /// Encodes `fields` as `application/x-www-form-urlencoded`.
    ///
    /// Encoding matches the `URLQueryItem` overload. Field order is not
    /// specified, and each name appears once.
    public static func formURLEncoded(_ fields: [String: String]) -> HTTPBody {
        formURLEncoded(fields.map { URLQueryItem(name: $0.key, value: $0.value) })
    }

    /// Builds a `multipart/form-data` body.
    ///
    /// Parts are written in order, separated by CRLF and `boundary`.
    /// A `nil` boundary chooses a token that does not occur in the parts.
    /// A non-ASCII `filename` also sends `filename*` (RFC 5987, UTF-8).
    ///
    /// Throws `HTTPBodyError.invalidMultipartHeader` when a name, filename,
    /// or part content type contains an ASCII control character.
    /// An explicit `boundary` throws `HTTPBodyError.invalidBoundary` or
    /// `HTTPBodyError.boundaryCollision`.
    public static func multipart(
        _ parts: [MultipartPart],
        boundary: String? = nil
    ) throws -> HTTPBody {
        for part in parts {
            try validateHeader(part.name)
            if let filename = part.filename {
                try validateHeader(filename)
            }
            if let contentType = part.contentType {
                try validateHeader(contentType)
            }
        }

        let resolved: String
        if let boundary {
            guard isValidBoundary(boundary) else {
                throw HTTPBodyError.invalidBoundary
            }
            guard !contains(boundary, in: parts) else {
                throw HTTPBodyError.boundaryCollision
            }
            resolved = boundary
        } else {
            resolved = makeBoundary(avoiding: parts)
        }

        let data = encodeMultipart(parts, boundary: resolved)
        return .multipart(data, boundary: resolved)
    }

    public var data: Data {
        switch self {
        case .json(let data), .formURLEncoded(let data), .raw(let data, _):
            data
        case .multipart(let data, _):
            data
        }
    }

    public var contentType: String? {
        switch self {
        case .json:
            "application/json"
        case .formURLEncoded:
            "application/x-www-form-urlencoded"
        case .multipart(_, let boundary):
            "multipart/form-data; boundary=\(boundary)"
        case .raw(_, let contentType):
            contentType
        }
    }

    /// WHATWG `application/x-www-form-urlencoded`: UTF-8, space as `+`.
    private static func encodeForm(_ items: [URLQueryItem]) -> Data {
        let encoded = items.map { item in
            "\(formEscape(item.name))=\(formEscape(item.value ?? ""))"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }

    private static func formEscape(_ string: String) -> String {
        var result = ""
        result.reserveCapacity(string.utf8.count)
        for byte in string.utf8 {
            if isFormUnreserved(byte) {
                result.append(Character(UnicodeScalar(byte)))
            } else if byte == 0x20 {
                result.append("+")
            } else {
                result.append(contentsOf: String(format: "%%%02X", Int(byte)))
            }
        }
        return result
    }

    private static func isFormUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
            return true
        case 0x2A, 0x2D, 0x2E, 0x5F:
            return true
        default:
            return false
        }
    }

    private static func encodeMultipart(
        _ parts: [MultipartPart],
        boundary: String
    ) -> Data {
        var body = Data()
        let crlf = Data("\r\n".utf8)

        for part in parts {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data(disposition(for: part).utf8))
            body.append(crlf)
            if let contentType = part.contentType {
                body.append(Data("Content-Type: \(contentType)\r\n".utf8))
            }
            body.append(crlf)
            body.append(part.data)
            body.append(crlf)
        }

        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }

    private static func disposition(for part: MultipartPart) -> String {
        var value = "Content-Disposition: form-data; name=\(quoted(part.name))"
        if let filename = part.filename {
            value += "; filename=\(quoted(filename))"
            if filename.unicodeScalars.contains(where: { $0.value > 127 }) {
                value += "; filename*=\(filenameStar(filename))"
            }
        }
        return value
    }

    private static func quoted(_ value: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(value.count)
        for character in value {
            if character == "\\" || character == "\"" {
                escaped.append("\\")
            }
            escaped.append(character)
        }
        return "\"\(escaped)\""
    }

    /// RFC 5987 `filename*` parameter, UTF-8.
    private static func filenameStar(_ filename: String) -> String {
        var encoded = "UTF-8''"
        for byte in filename.utf8 {
            if isFilenameStarUnreserved(byte) {
                encoded.append(Character(UnicodeScalar(byte)))
            } else {
                encoded.append(contentsOf: String(format: "%%%02X", Int(byte)))
            }
        }
        return encoded
    }

    private static func isFilenameStarUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
            return true
        case 0x21, 0x23, 0x24, 0x26, 0x2B, 0x2D, 0x2E, 0x5E, 0x5F, 0x60, 0x7C, 0x7E:
            return true
        default:
            return false
        }
    }

    private static func validateHeader(_ value: String) throws {
        let hasControl = value.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F
        }
        if hasControl {
            throw HTTPBodyError.invalidMultipartHeader
        }
    }

    private static func isValidBoundary(_ boundary: String) -> Bool {
        let bytes = Array(boundary.utf8)
        guard bytes.count == boundary.unicodeScalars.count else { return false }
        guard (1...70).contains(bytes.count) else { return false }
        return bytes.allSatisfy(isBoundaryByte)
    }

    private static func isBoundaryByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
            return true
        case 0x27, 0x28, 0x29, 0x2B, 0x5F, 0x2C, 0x2D, 0x2E, 0x2F, 0x3A, 0x3D, 0x3F:
            return true
        default:
            return false
        }
    }

    private static func contains(
        _ boundary: String,
        in parts: [MultipartPart]
    ) -> Bool {
        let marker = Data(boundary.utf8)
        for part in parts {
            if part.data.range(of: marker) != nil { return true }
            if part.name.contains(boundary) { return true }
            if part.filename?.contains(boundary) == true { return true }
            if part.contentType?.contains(boundary) == true { return true }
        }
        return false
    }

    private static func makeBoundary(avoiding parts: [MultipartPart]) -> String {
        var attempts = 0
        var boundary = "NetworkKit.\(UUID().uuidString)"
        while contains(boundary, in: parts) {
            attempts += 1
            boundary = "NetworkKit.\(UUID().uuidString).\(attempts)"
        }
        return boundary
    }
}
