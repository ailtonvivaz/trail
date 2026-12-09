/// Installation names shared by the CLI, daemon and Desktop.
/// The product rename (F0-13) is applied: these are the only installation names.
public enum TrailProduct {
    public static let dataFolderName = "Trail"
    public static let xdgFolderName = "trail"
    static let homeEnvironmentKeyLiteral: StaticString = "TRAIL_HOME"
    public static let homeEnvironmentKey = homeEnvironmentKeyLiteral.description
    public static let commandName = "trail"
    public static let daemonName = "traild"
    public static let formulaName = commandName
}
