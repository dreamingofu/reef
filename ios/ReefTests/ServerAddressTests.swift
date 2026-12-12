import Testing
@testable import Reef

struct ServerAddressTests {
    @Test func theDefaultIsTheTailnetServer() {
        #expect(ServerAddress.default.text == "http://100.78.71.110:5274")
    }

    @Test(arguments: [
        ("http://100.78.71.110:5274", "http://100.78.71.110:5274"),
        ("  HTTP://phone.tail.ts.net:5274/ ", "http://phone.tail.ts.net:5274"),
        ("https://reef.example/sub//", "https://reef.example/sub"),
    ])
    func validAddressesAreNormalised(input: String, expected: String) {
        #expect(ServerAddress(input)?.text == expected)
    }

    @Test(arguments: [
        "",
        "100.78.71.110:5274",
        "ftp://reef.example",
        "http://user:secret@reef.example",
        "http://user@reef.example",
        "http://reef.example/?token=1",
        "http://reef.example/#x",
        "http://",
    ])
    func invalidAddressesAreRefused(input: String) {
        #expect(ServerAddress(input) == nil)
    }
}
