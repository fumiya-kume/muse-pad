import Foundation
import XCTest
@testable import MusePad

final class LinkPairingDeliveryTests: XCTestCase {
    /// Simulate an immediate VM answer behind both protected network statuses.
    /// Use notification capacity after the three ATT header bytes.
    private func minimumMTU(_ result: LinkPeer.Outcome, grace: Duration) throws {
        var peer = LinkPeer()
        let phone = UUID()
        XCTAssertTrue(peer.bind(phone, subscription: true))
        let start = ContinuousClock().now
        var time = start
        let payloads = [Data(repeating: 31, count: 204), Data(repeating: 32, count: 203),
                        Data(repeating: 33, count: 194)]
        for bytes in payloads { try peer.enqueue(bytes, maximum: 23 - 3) }
        peer.finish(result, at: start)
        let limit = try XCTUnwrap(peer.endsAt)
        XCTAssertFalse(peer.bind(phone, subscription: false))
        XCTAssertThrowsError(try peer.enqueue(Data([1]), maximum: 20))
        var received = [Data]()
        var phoneBuffer = LinkFragments()
        let count = peer.queue.count
        XCTAssertEqual(count, 36)
        for index in 0..<count {
            let head = try XCTUnwrap(peer.queue.first)
            XCTAssertLessThanOrEqual(head.count, 20)
            XCTAssertEqual(peer.endsAt, limit)
            if index == 8 || index == count - 1 {
                XCTAssertFalse(peer.offer(now: { time }) { packet in
                    XCTAssertEqual(packet, head)
                    return false
                })
                XCTAssertEqual(peer.queue.first, head)
                XCTAssertEqual(peer.endsAt, limit)
                time = time.advanced(by: .milliseconds(400))
            }
            XCTAssertTrue(peer.offer(now: { time }) { packet in
                XCTAssertEqual(packet, head)
                if let bytes = phoneBuffer.consume(packet) { received.append(bytes) }
                return true
            })
            if index < count - 1 {
                XCTAssertEqual(peer.endsAt, limit)
                time = time.advanced(by: LinkPeer.spacing)
            }
        }
        XCTAssertGreaterThan(time, start.advanced(by: grace))
        XCTAssertEqual(received, payloads)
        XCTAssertTrue(peer.queue.isEmpty)
        XCTAssertEqual(peer.endsAt, time.advanced(by: grace))
        XCTAssertFalse(peer.offer { _ in XCTFail(); return true })
        XCTAssertEqual(peer.endsAt, time.advanced(by: grace))
    }

    func testFastVMSuccessWaitsForLastAcceptedFragment() throws {
        try minimumMTU(.success, grace: .milliseconds(1_500))
    }

    func testFastVMOrStorageRefusalWaitsForLastAcceptedFragment() throws {
        try minimumMTU(.rejected("auth_failed"), grace: .milliseconds(500))
        try minimumMTU(.rejected("error_storage"), grace: .milliseconds(500))
    }

    func testAlreadyAcceptedAndInvalidRecordCleanup() throws {
        var peer = LinkPeer()
        XCTAssertTrue(peer.bind(UUID(), subscription: true))
        try peer.enqueue(Data(repeating: 7, count: 100), maximum: 20)
        peer.discardPending()
        let failure = Data("error_pairing_decrypt".utf8)
        try peer.enqueue(failure, maximum: 160)
        XCTAssertTrue(peer.offer { packet in XCTAssertEqual(packet, failure); return true })
        let now = ContinuousClock().now
        peer.finish(.invalidRecord("failed"), at: now)
        XCTAssertEqual(peer.endsAt, now.advanced(by: .milliseconds(300)))
        XCTAssertEqual(peer.outcome?.failure, "failed")
    }

    func testBlockedLateSubscriptionHasBoundAndCannotLeakOnDisconnect() throws {
        var peer = LinkPeer()
        let first = UUID(), second = UUID()
        XCTAssertTrue(peer.bind(first, subscription: false))
        let fragments = try LinkFragments.split(Data(repeating: 22, count: 28), maximum: 20)
        XCTAssertNil(peer.add(fragments[0], from: first))
        try peer.enqueue(Data(repeating: 1, count: 28), maximum: 20)
        let start = ContinuousClock().now
        peer.finish(.success, at: start)
        let limit = try XCTUnwrap(peer.endsAt)
        XCTAssertLessThanOrEqual(limit, start.advanced(by: .seconds(6)))
        XCTAssertFalse(peer.offer { _ in XCTFail(); return true })
        XCTAssertFalse(peer.bind(second, subscription: true))
        XCTAssertTrue(peer.bind(first, subscription: true))
        for _ in 0..<10 { XCTAssertFalse(peer.offer { _ in false }) }
        XCTAssertEqual(peer.endsAt, limit)
        XCTAssertFalse(peer.drop(second))
        XCTAssertTrue(peer.drop(first))
        XCTAssertNil(peer.endsAt)
        XCTAssertNil(peer.outcome)
        XCTAssertTrue(peer.bind(second, subscription: true))
        XCTAssertNil(peer.add(fragments[1], from: second))
        XCTAssertFalse(peer.offer { _ in XCTFail(); return true })
        try peer.enqueue(Data([5]), maximum: 20)
        XCTAssertTrue(peer.offer { packet in XCTAssertEqual(packet, Data([5])); return true })
    }
}
