//
//  InAppContents.swift
//  Reteno
//
//  Created by Oleh Mytsovda on 29.01.2024.
//

import Foundation

struct InAppContents: Decodable {
    
    let contents: [InAppContent]
    
    enum CodingKeys: String, CodingKey {
        case contents
    }
    
    init(contents: [InAppContent]) {
        self.contents = contents
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        contents = try container.decode([LossyDecodable<InAppContent>].self, forKey: .contents).compactMap(\.value)
    }
    
}

struct InAppContent: InApp {
    let id: String
    
    let messageInstanceId: Int
    let layoutType: LayoutType
    let layoutParams: LayoutParams?
    let model: String
    /// Personalisation prepared by the backend, only for a delivery.
    let personalisation: String?
    /// IID of the server delivery the content was requested for.
    let iid: String?
    
    var serverAssignedIid: String? { iid }
    
    enum CodingKeys: String, CodingKey {
        case messageInstanceId, layoutType, model, layoutParams, personalisation, iid, interactionId
    }
    
    init(
        messageInstanceId: Int,
        layoutType: LayoutType = .full,
        layoutParams: LayoutParams? = nil,
        model: String,
        personalisation: String? = nil,
        iid: String? = nil
    ) {
        self.messageInstanceId = messageInstanceId
        self.id = String(messageInstanceId)
        self.layoutType = layoutType
        self.layoutParams = layoutParams
        self.model = model
        self.personalisation = personalisation
        self.iid = iid
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.messageInstanceId = try container.decode(Int.self, forKey: .messageInstanceId)
        self.id = String(messageInstanceId)
        self.layoutType = LayoutType(rawValue: try container.decode(String.self, forKey: .layoutType)) ?? .full
        self.layoutParams = try? container.decodeIfPresent(LayoutParams.self, forKey: .layoutParams)
        
        self.model = try container.decode(JSONValue.self, forKey: .model).jsonString()
let iid: String? = (try? container.decodeIfPresent(String.self, forKey: .iid)) ?? nil
        let interactionId: String? = (try? container.decodeIfPresent(String.self, forKey: .interactionId)) ?? nil
        let rawIid = iid ?? interactionId
        self.iid = rawIid?.isEmpty == false ? rawIid : nil
        
        let personalisation: JSONValue? = (try? container.decodeIfPresent(JSONValue.self, forKey: .personalisation)) ?? nil
        self.personalisation = self.iid == nil || personalisation == .null ? nil : personalisation?.jsonString()
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(self.messageInstanceId, forKey: .messageInstanceId)
        try container.encode(self.layoutType, forKey: .layoutType)
        try container.encodeIfPresent(self.layoutParams, forKey: .layoutParams)
        try container.encodeIfPresent(self.iid, forKey: .iid)
        
        try container.encode(JSONValue(jsonString: model) ?? .object([:]), forKey: .model)
        if let personalisation, let value = JSONValue(jsonString: personalisation) {
            try container.encode(value, forKey: .personalisation)
        }
    }
    
}
    
/// Any JSON value, `null` included.
indirect enum JSONValue: Codable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
    
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }
    
    init?(jsonString: String) {
        guard let data = jsonString.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        
        self = value
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
    
    func jsonString() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
}
