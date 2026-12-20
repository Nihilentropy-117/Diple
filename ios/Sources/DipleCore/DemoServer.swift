/// The developer's public Audiobookshelf, holding free recordings, for trying the app without a
/// server of one's own.
public enum DemoServer {
    public static let address = "https://demoabs.hexhiker.com"
    /// A key for a guest account on the demo server. It is public on purpose: the account can
    /// only listen. While this is empty the app does not offer the demo server.
    public static let apiKey = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJrZXlJZCI6IjNmZDkxY2VjLWQ5YTMtNDk0Ny1iOTIxLWFkZmNmMGUyMTE3MiIsIm5hbWUiOiJEZW1vIiwidHlwZSI6ImFwaSIsImlhdCI6MTc5NzgwMzE4NH0.IpfpV9m_624HVJZfbbX7CGWNALuLTOpsOeVA3yjic3w"

    public static var isOffered: Bool { !apiKey.isEmpty }
}
