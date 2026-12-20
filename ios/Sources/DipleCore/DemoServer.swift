/// The developer's public Audiobookshelf, holding free recordings, for trying the app without a
/// server of one's own.
public enum DemoServer {
    public static let address = "https://demoabs.hexhiker.com"
    /// A key for a guest account on the demo server. It is public on purpose: the account can
    /// only listen. While this is empty the app does not offer the demo server.
    public static let apiKey = ""

    public static var isOffered: Bool { !apiKey.isEmpty }
}
