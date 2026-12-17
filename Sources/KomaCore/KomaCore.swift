public enum KomaCoreVersion {
    public static let current = "0.2.0"

    /// Monotonically incremented whenever `EditRecipe` or sidecar schema adds new fields.
    /// - Revision 1: Milestones 1–6 base schema
    /// - Revision 2: Milestone 7 perspective fields in `GeometrySettings`
    public static let recipeSchemaRevision = 2
}
