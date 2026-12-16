import XCTest
import Mte
@testable import Relay
@testable import RelayWire

/// The MKE chunk margin, checked against the real encoder.
///
/// `RelayFrameWriter.maxChunkBytes` reserves a fixed 512 bytes for the MKE header and MAC
/// rather than asking MTE. A margin that is too large only wastes a few bytes per frame; one
/// that is too small is a real failure, and a late one: the frame's size is checked after the
/// encode, so an oversized DATA frame is refused with the encoder already one operation ahead
/// of the relay's decoder. These tests are what make the fixed margin safe to keep -- if an
/// MTE release ever grows its overhead past it, they fail here instead of in an upload.
final class MkeChunkMarginTests: XCTestCase {

    /// Frame bounds worth covering: a small relay, the 65536 the live relays advertise, and
    /// a large one.
    private let frameSizes = [4_096, 65_536, 1 << 20]

    override func setUp() async throws {
        // Constructing Relay puts the MTE licence in place, which the encoder requires.
        _ = try await Relay(httpClient: NoopRelayHTTPClient())
    }

    /// An instantiated MKE encoder, set up the way `PairDropListTests` does it offline.
    private func makeEncoder() throws -> MteMkeEnc {
        let encoder = try MteMkeEnc()
        var entropy = [UInt8](repeating: 0xA5,
                              count: MteBase.getDrbgsEntropyMinBytes(encoder.getDrbg()))
        encoder.setEntropy(&entropy)
        encoder.setNonce(1)
        XCTAssertEqual(mte_status_success, encoder.instantiate("margin-test"))
        return encoder
    }

    /// A full-size chunk, encoded for real, builds a frame the relay would accept.
    func testFullChunkFrameFitsMaxFrameBytes() throws {
        let encoder = try makeEncoder()
        for maxFrameBytes in frameSizes {
            let writer = RelayFrameWriter(mteType: .mke, maxFrameBytes: maxFrameBytes)
            let app = [UInt8](repeating: 0x5A, count: writer.maxChunkBytes)

            for end in [false, true] {
                let (plaintext, flags) = writer.dataPlaintext(app, end: end)
                let result = encoder.encode(plaintext)
                XCTAssertEqual(mte_status_success, result.status)
                let encoded = Array(result.encoded)

                let frame = try writer.dataFrame(encoded: encoded, flags: flags)
                XCTAssertLessThanOrEqual(frame.count, maxFrameBytes,
                                         "maxFrameBytes \(maxFrameBytes), end \(end)")
                print("MKE overhead: \(encoded.count - plaintext.count) bytes " +
                      "(margin 512, maxFrameBytes \(maxFrameBytes))")
            }
        }
    }

    /// MTE's own sizing agrees: the buffer it asks for a full chunk still fits the frame.
    func testBuffBytesForFullChunkFitsMaxFrameBytes() throws {
        let encoder = try makeEncoder()
        for maxFrameBytes in frameSizes {
            let writer = RelayFrameWriter(mteType: .mke, maxFrameBytes: maxFrameBytes)
            // The plaintext is the chunk plus the bound flags byte.
            let needed = encoder.getBuffBytes(writer.maxChunkBytes + 1)
            XCTAssertLessThanOrEqual(Envelope.size + needed, maxFrameBytes,
                                     "maxFrameBytes \(maxFrameBytes)")
        }
    }
}
