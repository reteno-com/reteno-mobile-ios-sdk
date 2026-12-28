//
//  InAppMessageLists.swift
//  Reteno
//
//  Created by Oleh Mytsovda on 29.01.2024.
//

import Foundation

struct InAppMessageLists: Codable {
    let messages: [Message]

    enum CodingKeys: String, CodingKey {
        case messages
    }

    init(messages: [Message]) {
        self.messages = messages
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let entries = try container.decode([LossyDecodable<Message>].self, forKey: .messages)
        self.messages = entries.compactMap(\.value)

        let droppedCount = entries.count - messages.count
        if droppedCount > 0 {
            Logger.log("Dropped \(droppedCount) in-app message(s) that couldn't be decoded", eventType: .warning)
        }
    }
}

/// Element that decodes to `nil` instead of failing its whole array.
struct LossyDecodable<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

protocol ConditionalValue: Codable, Encodable { }

struct Message: Codable {
    static let defaultPriority = 10

    let messageId: Int
    let messageInstanceId: Int
    
    let displayRules: DisplayRules

    /// Interaction id of a server delivery (a message a workflow sent to this customer); `nil` for a regular message.
    let iid: String?
    /// Time after which a server delivery is no longer available.
    let expiresAt: Date?
    let priority: Int?
    /// Display rules use something the SDK can't evaluate.
    let hasUnsupportedRules: Bool

    var isServerDelivery: Bool { iid != nil }

    var effectivePriority: Int {
        priority ?? Self.defaultPriority
    }

    /// Identifies the message among presenters: a delivery and a regular message may share `messageId`.
    var presentationKey: String {
        iid.map { "iid:\($0)" } ?? "message:\(messageId)"
    }

    /// Stable string describing the rules the message is shown by, used to detect a changed delivery.
    var rulesFingerprint: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let rules = (try? encoder.encode(displayRules)).flatMap { String(data: $0, encoding: .utf8) } ?? ""

        return "\(messageId)|\(messageInstanceId)|\(hasUnsupportedRules)|\(rules)"
    }

    struct DisplayRules: Codable {
        static let supportedKeys: Set<String> = [
            CodingKeys.frequency.rawValue,
            CodingKeys.async.rawValue,
            CodingKeys.targeting.rawValue,
            CodingKeys.schedule.rawValue
        ]

        let frequency: Frequency
        let async: Async
        let targeting: Targeting
        let schedule: Schedule
        
        enum CodingKeys: String, CodingKey {
            case frequency = "FREQUENCY", async = "ASYNC", targeting = "TARGETING", schedule = "SCHEDULE"
        }

        /// Whether the SDK can evaluate the rules exactly as the backend defined them.
        var isFullySupported: Bool {
            if async.segment.enabled, async.segment.segmentId == nil {
                return false
            }

            if schedule.enabled,
               schedule.predicates.contains(where: { $0.isActive && ($0.name == nil || $0.params == nil) }) {
                return false
            }

            guard targeting.enabled else { return true }

            guard let schema = targeting.schema else { return false }

            if schema.exclude.groups?.contains(where: { $0?.conditions?.isNotEmpty == true }) == true {
                return false
            }

            let conditions = schema.include.groups.flatMap { $0?.conditions ?? [] }
            var eventConditionsCount = 0
            var timeConditionsCount = 0
            for condition in conditions {
                guard !condition.hasUnknownOperator else { return false }

                switch (condition.operand.name, condition.operator) {
                case (.event, nil):
                    guard let values = condition.values as? [Condition.EventValue], values.isNotEmpty else { return false }
                    eventConditionsCount += 1

                case (.user, .timeSpentInApp):
                    guard let values = condition.values as? [Condition.Value], values.isNotEmpty,
                          values.allSatisfy({ ($0.unit == .seconds || $0.unit == .minute) && $0.amount != nil })
                    else { return false }
                    timeConditionsCount += 1

                default:
                    return false
                }
            }

            return eventConditionsCount <= 1 && timeConditionsCount <= 1
        }
    }

    enum CodingKeys: String, CodingKey {
        case messageId, messageInstanceId, displayRules, iid, interactionId, expiresAt, priority, hasUnsupportedRules
    }

    init(
        messageId: Int,
        messageInstanceId: Int,
        displayRules: DisplayRules,
        iid: String? = nil,
        expiresAt: Date? = nil,
        priority: Int? = nil,
        hasUnsupportedRules: Bool = false
    ) {
        self.messageId = messageId
        self.messageInstanceId = messageInstanceId
        self.displayRules = displayRules
        self.iid = iid
        self.expiresAt = expiresAt
        self.priority = priority
        self.hasUnsupportedRules = hasUnsupportedRules || !displayRules.isFullySupported
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        messageId = try container.decode(Int.self, forKey: .messageId)
        messageInstanceId = try container.decode(Int.self, forKey: .messageInstanceId)
        displayRules = try container.decode(DisplayRules.self, forKey: .displayRules)

        let rawIid: String? = Self.decodeOptional(String.self, .iid, in: container)
            ?? Self.decodeOptional(String.self, .interactionId, in: container)
        let trimmedIid = rawIid?.trimmingCharacters(in: .whitespacesAndNewlines)
        iid = trimmedIid?.isEmpty == false ? trimmedIid : nil

        let rawExpiry: String? = Self.decodeOptional(String.self, .expiresAt, in: container)
        expiresAt = rawExpiry.flatMap { Date(iso8601String: $0) }
        priority = Self.decodeOptional(Int.self, .priority, in: container)

        let rulesKeys = (try? container.nestedContainer(keyedBy: JSONCodingKeys.self, forKey: .displayRules))?.allKeys ?? []
        let hasUnknownRules = rulesKeys.contains { !DisplayRules.supportedKeys.contains($0.stringValue) }
        let storedFlag = Self.decodeOptional(Bool.self, .hasUnsupportedRules, in: container) ?? false
        hasUnsupportedRules = storedFlag || hasUnknownRules || !displayRules.isFullySupported
    }

    private static func decodeOptional<T: Decodable>(
        _ type: T.Type,
        _ key: CodingKeys,
        in container: KeyedDecodingContainer<CodingKeys>
    ) -> T? {
        do {
            return try container.decodeIfPresent(type, forKey: key)
        } catch {
            return nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(messageId, forKey: .messageId)
        try container.encode(messageInstanceId, forKey: .messageInstanceId)
        try container.encode(displayRules, forKey: .displayRules)
        try container.encodeIfPresent(iid, forKey: .iid)
        try container.encodeIfPresent(expiresAt.map { DateFormatter.inAppUTCDateFormatter.string(from: $0) }, forKey: .expiresAt)
        try container.encodeIfPresent(priority, forKey: .priority)
        try container.encode(hasUnsupportedRules, forKey: .hasUnsupportedRules)
    }
}

struct Frequency: Codable {
    let type: String
    let enabled: Bool

    let predicates: [Predicate]
    
    struct Predicate: Codable {
        let name: PredicateName
        let isActive: Bool
        
        let params: FrequencyBaseParams?
        
        enum CodingKeys: String, CodingKey {
            case name, isActive, params
        }
        
        init(from decoder: Decoder) throws {
            let container: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
            self.name = try container.decode(PredicateName.self, forKey: Frequency.Predicate.CodingKeys.name)
            self.isActive = try container.decode(Bool.self, forKey: Frequency.Predicate.CodingKeys.isActive)
            if name == .timesPerTimeUnit {
                self.params = try? container.decode(FrequencyPerUnitParams.self, forKey: .params)
            } else {
                self.params = try? container.decode(FrequencyParams.self, forKey: .params)
            }
        }
        
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(isActive, forKey: .isActive)
            if name == .timesPerTimeUnit {
                try? container.encode(params as? FrequencyPerUnitParams, forKey: .params)
            } else {
                try? container.encode(params as? FrequencyParams, forKey: .params)
            }
        }
    }
}

struct Async: Codable {
    let segment: Segment

    struct Segment: Codable {
        let enabled: Bool
        let segmentId: Int?
    }

    enum CodingKeys: String, CodingKey {
        case segment = "IS_IN_SEGMENT"
    }
}

struct Targeting: Codable {
    let schema: Schema?

    let type: String
    let enabled: Bool
    
    struct Schema: Codable {
        let exclude: Exclude
        let include: Include
        
        struct Exclude: Codable {
            let relation: String
            /// Not evaluated by the SDK.
            let groups: [Include.Group?]?
        }

        struct Include: Codable {
            let groups: [Group?]
            let relation: String
            
            struct Group: Codable {
                let relation: String
                let conditions: [Condition]?
            }
        }
    }
}

struct Schedule: Codable {
    let enabled: Bool
    let predicates: [SchedulePredicate]
    
    struct SchedulePredicate: Codable {
        let name: PredicateName?
        let isActive: Bool
        let params: ScheduleParams?
        
        enum CodingKeys: String, CodingKey {
            case name, isActive, params
        }
        
        enum PredicateName: String, Codable {
            case showAfter = "SHOW_AFTER", hideAfter = "HIDE_AFTER",
                 specificDaysAndTime = "SPECIFIC_DAYS_AND_TIME"
        }
        
        init(from decoder: Decoder) throws {
            let container: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
            self.name = try? container.decode(PredicateName.self, forKey: .name)
            self.isActive = try container.decode(Bool.self, forKey: .isActive)
            
            switch name {
            case .showAfter, .hideAfter:
                self.params = try? container.decode(DateParams.self, forKey: .params)
            case .specificDaysAndTime:
                self.params = try? container.decode(SpecificDate.self, forKey: .params)
            default:
                self.params = nil
            }
        }
        
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try? container.encode(name, forKey: .name)
            try container.encode(isActive, forKey: .isActive)
            
            if name == .showAfter || name == .hideAfter {
                try? container.encode(params as? DateParams, forKey: .params)
            } else if name == .specificDaysAndTime {
                try? container.encode(params as? SpecificDate, forKey: .params)
            }
        }
        
        struct DateParams: ScheduleParams {
            let date: String
            let timeZone: String?
        }
        
        struct SpecificDate: ScheduleParams {
            let days: [String]
            let timeZone: String?
            let time: SpecificTime
            
            struct SpecificTime: Codable {
                let from: Time
                let to: Time
                
                struct Time: Codable {
                    let hours: String
                    let minutes: String
                }
            }
        }
    }
}

struct Condition: Codable {
    struct Operand: Codable {
        let name: OperandName?
        
        enum OperandName: String, Codable {
            case user = "USER", event = "EVENT"
        }
    }

    let operand: Operand
    let `operator`: ConditionOperator?
                                
    let values: [ConditionalValue]?
    /// The condition has an operator the SDK doesn't know.
    let hasUnknownOperator: Bool
    
    enum CodingKeys: String, CodingKey {
        case operand, `operator` = "operator", values
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.operand = try container.decode(Condition.Operand.self, forKey: .operand)
        self.operator = try? container.decode(Condition.ConditionOperator.self, forKey: .operator)
        let rawOperator = try? container.decodeIfPresent(String.self, forKey: .operator)
        self.hasUnknownOperator = rawOperator != nil && self.operator == nil
        if operand.name == .user {
            self.values = try? container.decodeIfPresent([Condition.Value].self, forKey: .values)
        } else if operand.name == .event {
            self.values = try? container.decodeIfPresent([Condition.EventValue].self, forKey: .values)
        } else {
            self.values = []
        }
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(self.operand, forKey: .operand)
        try? container.encode(self.operator, forKey: .operator)
        if operand.name == .user {
            try? container.encode(values as? [Condition.Value], forKey: .values)
        } else if operand.name == .event {
            try? container.encode(values as? [Condition.EventValue], forKey: .values)
        }
    }
    
    struct Value: ConditionalValue {
        let unit: UnitValue
        let amount: Int?
    }
    
    struct EventValue: ConditionalValue {
        let event: String
        let parameters: EventParameters
        
        struct EventParameters: Codable {
            let relation: String
            let values: [Parameters]
            
            struct Parameters: Codable {
                let name: String
                let `operator`: ParametersOperator?
                let value: [String]
                
                enum ParametersOperator: String, Codable {
                    case contains = "CONTAINS", equals = "EQUALS", doesNotEqual = "DOES_NOT_EQUAL", startsWith = "STARTS_WITH", containsOneOf = "CONTAINS_ONE_OF", endsWith = "ENDS_WITH", regex = "REG_EX"
                }
            }
        }
    }
    
    enum ConditionOperator: String, Codable {
        case timeSpentInApp = "TIME_SPENT_IN_APP", newUser = "NEW_USER"
    }
}

protocol FrequencyBaseParams: Codable, Encodable {}
protocol ScheduleParams: Codable, Encodable {
    var timeZone: String? { get }
}

struct FrequencyParams: FrequencyBaseParams {
    let unit: UnitValue
    let amount: Int
}

struct FrequencyPerUnitParams: FrequencyBaseParams {
    let unit: UnitValue
    let count: Int
}

enum PredicateName: String, Codable {
    case noLimit = "NO_LIMIT", oncePerApp = "ONCE_PER_APP",
         oncePerSession = "ONCE_PER_SESSION", minInterval = "MIN_INTERVAL",
         timesPerTimeUnit = "TIMES_PER_TIME_UNIT", unknown
}

enum UnitValue: String ,Codable {
    case seconds = "SECOND", minute = "MINUTE", hour = "HOUR", day = "DAY", week = "WEEK"
}
