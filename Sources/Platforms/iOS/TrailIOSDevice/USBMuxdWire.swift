import Foundation
import TrailRuntime

/// The usbmuxd plist protocol: a 16-byte little-endian header (total length including the header,
/// protocol version 1, message type 8 = plist, tag) followed by an XML property list.
enum USBMuxdWire {
    static let headerLength = 16
    static let protocolVersion: UInt32 = 1
    static let plistMessageType: UInt32 = 8
    /// A hard ceiling so a corrupt length cannot make the client allocate without bound.
    static let maximumBodyLength = 4 * 1024 * 1024

    struct Header: Equatable {
        let length: UInt32
        let version: UInt32
        let message: UInt32
        let tag: UInt32

        var bodyLength: Int { Int(length) - USBMuxdWire.headerLength }
    }

    static func encode(_ body: [String: Any], tag: UInt32) throws -> Data {
        let xml = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)
        var data = Data()
        data.reserveCapacity(headerLength + xml.count)
        for field in [UInt32(headerLength + xml.count), protocolVersion, plistMessageType, tag] {
            withUnsafeBytes(of: field.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(xml)
        return data
    }

    static func decodeHeader(_ data: Data) throws -> Header {
        guard data.count == headerLength else {
            throw malformed("The usbmuxd header is not 16 bytes.")
        }
        func field(_ index: Int) -> UInt32 {
            let start = data.startIndex + index * 4
            return data.subdata(in: start ..< start + 4).withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
            }
        }
        let header = Header(length: field(0), version: field(1), message: field(2), tag: field(3))
        guard header.bodyLength >= 0, header.bodyLength <= maximumBodyLength else {
            throw malformed("The usbmuxd message length is out of range.")
        }
        return header
    }

    static func decodeBody(_ data: Data) throws -> [String: Any] {
        guard let body = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else {
            throw malformed("The usbmuxd message is not a property list dictionary.")
        }
        return body
    }

    private static func malformed(_ message: String) -> TrailError {
        TrailError(code: .hostTransportUnavailable, message: message)
    }
}
