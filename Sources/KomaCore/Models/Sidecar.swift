import Foundation

/// Current UTC timestamp formatted as `YYYY-MM-DDTHH:MM:SSZ`.
public func utcNowISO8601() -> String {
    Date().ISO8601Format(
        Date.ISO8601FormatStyle(timeZone: .gmt)
            .year()
            .month()
            .day()
            .time(includingFractionalSeconds: false)
            .timeZone(separator: .omitted)
    )
}

// MARK: - Sidecar & Library Enums

public enum CullingFlag: String, CaseIterable, Codable, Hashable, Sendable {
    case unflagged
    case pick
    case reject
}

public enum FolderSortBy: String, CaseIterable, Codable, Hashable, Sendable {
    case name
    case mtime
    case rating
}

public enum FlagFilter: String, CaseIterable, Codable, Hashable, Sendable {
    case all
    case pick
    case reject
    case unflagged
}

public enum FileTypeFilter: String, CaseIterable, Codable, Hashable, Sendable {
    case all
    case raw
    case raster
}

// MARK: - Sidecar Models

public struct AgentCullSuggestion: Codable, Equatable, Hashable, Sendable {
    public var sourceAgent: String
    public var suggestedFlag: CullingFlag?
    public var suggestedRating: Int?
    public var rationale: String
    public var createdAt: String

    enum CodingKeys: String, CodingKey, CaseIterable {
        case sourceAgent = "source_agent"
        case suggestedFlag = "suggested_flag"
        case suggestedRating = "suggested_rating"
        case rationale
        case createdAt = "created_at"
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        sourceAgent: String,
        suggestedFlag: CullingFlag? = nil,
        suggestedRating: Int? = nil,
        rationale: String = "",
        createdAt: String = utcNowISO8601()
    ) {
        self.sourceAgent = sourceAgent
        self.suggestedFlag = suggestedFlag
        self.suggestedRating = suggestedRating
        self.rationale = rationale
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "AgentCullSuggestion")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sourceAgent = try container.decode(String.self, forKey: .sourceAgent)
        self.suggestedFlag = try container.decodeIfPresent(CullingFlag.self, forKey: .suggestedFlag)
        self.suggestedRating = try container.decodeIfPresent(Int.self, forKey: .suggestedRating)
        self.rationale = try decodeOrDefault(String.self, forKey: .rationale, in: container, default: "")
        self.createdAt = try decodeOrDefault(String.self, forKey: .createdAt, in: container, default: utcNowISO8601())
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sourceAgent, forKey: .sourceAgent)
        try container.encode(suggestedFlag, forKey: .suggestedFlag)
        try container.encode(suggestedRating, forKey: .suggestedRating)
        try container.encode(rationale, forKey: .rationale)
        try container.encode(createdAt, forKey: .createdAt)
    }

    public func validate() throws {
        if let suggestedRating {
            try validateRange(suggestedRating, field: "agent_cull_suggestion.suggested_rating", min: 0, max: 5)
        }
    }
}

public struct CullingState: Codable, Equatable, Hashable, Sendable {
    public var rating: Int
    public var flag: CullingFlag
    public var agentCullSuggestion: AgentCullSuggestion?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case rating
        case flag
        case agentCullSuggestion = "agent_cull_suggestion"
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        rating: Int = 0,
        flag: CullingFlag = .unflagged,
        agentCullSuggestion: AgentCullSuggestion? = nil
    ) {
        self.rating = rating
        self.flag = flag
        self.agentCullSuggestion = agentCullSuggestion
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "CullingState")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.rating = try decodeOrDefault(Int.self, forKey: .rating, in: container, default: 0)
        self.flag = try decodeOrDefault(CullingFlag.self, forKey: .flag, in: container, default: .unflagged)
        self.agentCullSuggestion = try container.decodeIfPresent(AgentCullSuggestion.self, forKey: .agentCullSuggestion)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(rating, forKey: .rating)
        try container.encode(flag, forKey: .flag)
        try container.encode(agentCullSuggestion, forKey: .agentCullSuggestion)
    }

    public func validate() throws {
        try validateRange(rating, field: "culling.rating", min: 0, max: 5)
        try agentCullSuggestion?.validate()
    }
}

public struct Snapshot: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var createdAt: String
    public var recipe: EditRecipe

    enum CodingKeys: String, CodingKey, CaseIterable {
        case id
        case name
        case createdAt = "created_at"
        case recipe
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        id: String,
        name: String,
        createdAt: String = utcNowISO8601(),
        recipe: EditRecipe
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.recipe = recipe
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "Snapshot")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.createdAt = try decodeOrDefault(String.self, forKey: .createdAt, in: container, default: utcNowISO8601())
        self.recipe = try container.decode(EditRecipe.self, forKey: .recipe)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(recipe, forKey: .recipe)
    }

    public func validate() throws {
        try recipe.validate()
    }
}

public struct EditProposal: Codable, Equatable, Hashable, Sendable {
    public var proposalId: String
    public var sourceAgent: String
    public var title: String
    public var rationale: String
    public var createdAt: String
    public var baseRecipeHash: String
    public var proposedRecipe: EditRecipe
    public var changedFields: [String]
    public var batchId: String?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case proposalId = "proposal_id"
        case sourceAgent = "source_agent"
        case title
        case rationale
        case createdAt = "created_at"
        case baseRecipeHash = "base_recipe_hash"
        case proposedRecipe = "proposed_recipe"
        case changedFields = "changed_fields"
        case batchId = "batch_id"
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        proposalId: String,
        sourceAgent: String,
        title: String,
        rationale: String,
        createdAt: String = utcNowISO8601(),
        baseRecipeHash: String,
        proposedRecipe: EditRecipe,
        changedFields: [String] = [],
        batchId: String? = nil
    ) {
        self.proposalId = proposalId
        self.sourceAgent = sourceAgent
        self.title = title
        self.rationale = rationale
        self.createdAt = createdAt
        self.baseRecipeHash = baseRecipeHash
        self.proposedRecipe = proposedRecipe
        self.changedFields = changedFields
        self.batchId = batchId
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "EditProposal")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.proposalId = try container.decode(String.self, forKey: .proposalId)
        self.sourceAgent = try container.decode(String.self, forKey: .sourceAgent)
        self.title = try container.decode(String.self, forKey: .title)
        self.rationale = try container.decode(String.self, forKey: .rationale)
        self.createdAt = try decodeOrDefault(String.self, forKey: .createdAt, in: container, default: utcNowISO8601())
        self.baseRecipeHash = try container.decode(String.self, forKey: .baseRecipeHash)
        self.proposedRecipe = try container.decode(EditRecipe.self, forKey: .proposedRecipe)
        self.changedFields = try decodeOrDefault([String].self, forKey: .changedFields, in: container, default: [])
        self.batchId = try container.decodeIfPresent(String.self, forKey: .batchId)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(proposalId, forKey: .proposalId)
        try container.encode(sourceAgent, forKey: .sourceAgent)
        try container.encode(title, forKey: .title)
        try container.encode(rationale, forKey: .rationale)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(baseRecipeHash, forKey: .baseRecipeHash)
        try container.encode(proposedRecipe, forKey: .proposedRecipe)
        try container.encode(changedFields, forKey: .changedFields)
        try container.encode(batchId, forKey: .batchId)
    }

    public func validate() throws {
        try proposedRecipe.validate()
    }
}

public struct Sidecar: Codable, Equatable, Hashable, Sendable {
    public var schemaVersion: String
    public var sourceFile: String
    public var culling: CullingState
    public var activeRecipe: EditRecipe
    public var snapshots: [Snapshot]
    public var pendingProposals: [EditProposal]

    enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion = "schema_version"
        case sourceFile = "source_file"
        case culling
        case activeRecipe = "active_recipe"
        case snapshots
        case pendingProposals = "pending_proposals"
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        schemaVersion: String = "1.0",
        sourceFile: String,
        culling: CullingState = CullingState(),
        activeRecipe: EditRecipe = EditRecipe(),
        snapshots: [Snapshot] = [],
        pendingProposals: [EditProposal] = []
    ) {
        self.schemaVersion = schemaVersion
        self.sourceFile = sourceFile
        self.culling = culling
        self.activeRecipe = activeRecipe
        self.snapshots = snapshots
        self.pendingProposals = pendingProposals
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "Sidecar")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try decodeOrDefault(String.self, forKey: .schemaVersion, in: container, default: "1.0")
        self.sourceFile = try container.decode(String.self, forKey: .sourceFile)
        self.culling = try decodeOrDefault(CullingState.self, forKey: .culling, in: container, default: CullingState())
        self.activeRecipe = try decodeOrDefault(EditRecipe.self, forKey: .activeRecipe, in: container, default: EditRecipe())
        self.snapshots = try decodeOrDefault([Snapshot].self, forKey: .snapshots, in: container, default: [])
        self.pendingProposals = try decodeOrDefault([EditProposal].self, forKey: .pendingProposals, in: container, default: [])
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(sourceFile, forKey: .sourceFile)
        try container.encode(culling, forKey: .culling)
        try container.encode(activeRecipe, forKey: .activeRecipe)
        try container.encode(snapshots, forKey: .snapshots)
        try container.encode(pendingProposals, forKey: .pendingProposals)
    }

    public func validate() throws {
        try culling.validate()
        try activeRecipe.validate()
        for snapshot in snapshots {
            try snapshot.validate()
        }
        for proposal in pendingProposals {
            try proposal.validate()
        }
    }
}

public struct FolderState: Codable, Equatable, Hashable, Sendable {
    public var schemaVersion: String
    public var sortBy: FolderSortBy
    public var sortDesc: Bool
    public var minRating: Int
    public var flagFilter: FlagFilter
    public var fileTypeFilter: FileTypeFilter

    enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion = "schema_version"
        case sortBy = "sort_by"
        case sortDesc = "sort_desc"
        case minRating = "min_rating"
        case flagFilter = "flag_filter"
        case fileTypeFilter = "file_type_filter"
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        schemaVersion: String = "1.0",
        sortBy: FolderSortBy = .name,
        sortDesc: Bool = false,
        minRating: Int = 0,
        flagFilter: FlagFilter = .all,
        fileTypeFilter: FileTypeFilter = .all
    ) {
        self.schemaVersion = schemaVersion
        self.sortBy = sortBy
        self.sortDesc = sortDesc
        self.minRating = minRating
        self.flagFilter = flagFilter
        self.fileTypeFilter = fileTypeFilter
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "FolderState")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try decodeOrDefault(String.self, forKey: .schemaVersion, in: container, default: "1.0")
        self.sortBy = try decodeOrDefault(FolderSortBy.self, forKey: .sortBy, in: container, default: .name)
        self.sortDesc = try decodeOrDefault(Bool.self, forKey: .sortDesc, in: container, default: false)
        self.minRating = try decodeOrDefault(Int.self, forKey: .minRating, in: container, default: 0)
        self.flagFilter = try decodeOrDefault(FlagFilter.self, forKey: .flagFilter, in: container, default: .all)
        self.fileTypeFilter = try decodeOrDefault(FileTypeFilter.self, forKey: .fileTypeFilter, in: container, default: .all)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(sortBy, forKey: .sortBy)
        try container.encode(sortDesc, forKey: .sortDesc)
        try container.encode(minRating, forKey: .minRating)
        try container.encode(flagFilter, forKey: .flagFilter)
        try container.encode(fileTypeFilter, forKey: .fileTypeFilter)
    }

    public func validate() throws {
        try validateRange(minRating, field: "folder_state.min_rating", min: 0, max: 5)
    }
}

public struct RecipePreset: Codable, Equatable, Hashable, Sendable {
    public var schemaVersion: String
    public var presetId: String
    public var name: String
    public var description: String
    public var author: String
    public var createdAt: String
    public var recipe: EditRecipe

    enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion = "schema_version"
        case presetId = "preset_id"
        case name
        case description
        case author
        case createdAt = "created_at"
        case recipe
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        schemaVersion: String = "1.0",
        presetId: String,
        name: String,
        description: String = "",
        author: String = "user",
        createdAt: String = utcNowISO8601(),
        recipe: EditRecipe
    ) {
        self.schemaVersion = schemaVersion
        self.presetId = presetId
        self.name = name
        self.description = description
        self.author = author
        self.createdAt = createdAt
        self.recipe = recipe
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "RecipePreset")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try decodeOrDefault(String.self, forKey: .schemaVersion, in: container, default: "1.0")
        self.presetId = try container.decode(String.self, forKey: .presetId)
        self.name = try container.decode(String.self, forKey: .name)
        self.description = try decodeOrDefault(String.self, forKey: .description, in: container, default: "")
        self.author = try decodeOrDefault(String.self, forKey: .author, in: container, default: "user")
        self.createdAt = try decodeOrDefault(String.self, forKey: .createdAt, in: container, default: utcNowISO8601())
        self.recipe = try container.decode(EditRecipe.self, forKey: .recipe)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(presetId, forKey: .presetId)
        try container.encode(name, forKey: .name)
        try container.encode(description, forKey: .description)
        try container.encode(author, forKey: .author)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(recipe, forKey: .recipe)
    }

    public func validate() throws {
        try recipe.validate()
    }
}
