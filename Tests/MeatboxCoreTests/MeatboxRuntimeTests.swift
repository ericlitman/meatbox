import MeatboxCore
import Testing

@Test(arguments: [
    (MeatboxRuntime.defaultEndpoint, "http://127.0.0.1:7420"),
    ("https://inbox.example.com", "https://inbox.example.com"),
    ("https://[::1]:443/", "https://[::1]:443/"),
    ("ftp://localhost:7420", nil),
    ("http://:7420", nil),
    ("http://localhost:0", nil),
    ("http://localhost:65536", nil),
    ("http://localhost:7420/path", nil),
    ("http://user@localhost:7420", nil),
])
func endpointURL(address: String, expected: String?) {
    #expect(MeatboxRuntime.endpointURL(address)?.absoluteString == expected)
}
