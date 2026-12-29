import XCTest
@testable import MusePad

final class WidgetHTTPTests: XCTestCase {
    func testBoundedCredentialFreeProfile() throws {
        let endpoint = try WidgetDestination("https://forecast.example.org/sun?q=day", allowed: ["forecast.example.org"])
        let request = String(decoding: WidgetHTTP.request(endpoint), as: UTF8.self)
        XCTAssertTrue(request.hasPrefix("GET /sun?q=day HTTP/1.1\r\nHost: forecast.example.org\r\n"))
        XCTAssertFalse(request.lowercased().contains("cookie"))
        XCTAssertFalse(request.lowercased().contains("authorization"))
        let first = "HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=UTF-8\r\n"
        let accepted = first + "Content-Length: 2\r\n\r\n[]"
        XCTAssertEqual(try WidgetHTTP(received: Data(accepted.utf8)).bytes, Data("[]".utf8))
        let chunked = first + "Transfer-Encoding: chunked\r\n\r\n1\r\n[\r\n1\r\n]\r\n0\r\n\r\n"
        XCTAssertEqual(try WidgetHTTP(received: Data(chunked.utf8)).bytes, Data("[]".utf8))
        for wrong in [
            accepted.replacingOccurrences(of: "200", with: "302"),
            accepted.replacingOccurrences(of: "json", with: "javascript"),
            first + "Content-Length: 3\r\n\r\n[]",
            first + "Content-Length: 2\r\nContent-Length: 2\r\n\r\n[]",
            first + "Upgrade: websocket\r\n\r\n[]",
            first + "Location: /other\r\n\r\n[]",
            first + "Content-Encoding: gzip\r\n\r\n[]",
            String(chunked.dropLast()), chunked + "junk",
            first + "\r\n" + String(repeating: "x", count: WidgetHTTP.limit + 1)
        ] {
            XCTAssertThrowsError(try WidgetHTTP(received: Data(wrong.utf8)))
        }
    }
}
