//
//  NewInteraction.swift
//  Reteno
//
//  Created by Oleh Mytsovda on 29.01.2024.
//

import Foundation

enum NewInteractionStatus: String, Codable {
    case opened = "OPENED", clicked = "CLICKED", failed = "FAILED"
}

/// In-app event: OPENED and FAILED go to `POST v1/interaction`, CLICKED to `PUT v1/interactions/{iid}/status`.
struct NewInteraction: Codable, Equatable {
    
    struct Action: Codable, Equatable {
        let type: String
        let targetComponentId: String?
        let url: String?
        
        init(type: String, targetComponentId: String?, url: String? = nil) {
            self.type = type
            self.targetComponentId = targetComponentId
            self.url = url
        }
        
        func toJSON() -> [String: Any] {
            var json: [String: Any] = ["type": type]
            json["targetComponentId"] = targetComponentId
            json["url"] = url
            
            return json
        }
    }
    
    let id: String
    let time: Date
    let messageInstanceId: Int
    let status: NewInteractionStatus
    let statusDescription: String?
    let action: Action?
    /// `true` when `id` is the IID the backend assigned to a server delivery.
    let serverAssignedIid: Bool
    
    init(
        id: String = UUID().uuidString,
        time: Date,
        messageInstanceId: Int,
        status: NewInteractionStatus,
        statusDescription: String?,
        action: Action? = nil,
        serverAssignedIid: Bool = false
    ) {
        self.id = id
        self.time = Date(timeIntervalSince1970: time.timeIntervalSince1970.rounded(.down))
        self.messageInstanceId = messageInstanceId
        self.status = status
        self.statusDescription = statusDescription
        self.action = action
        self.serverAssignedIid = serverAssignedIid
    }
    
    func toJSON() -> [String: Any] {
        var json: [String: Any] = [:]
        
        json["iid"] = id
        json["time"] = DateFormatter.inAppUTCDateFormatter.string(from: time)
        json["messageInstanceId"] = messageInstanceId
        json["status"] = status.rawValue
        
        if let statusDescription = statusDescription {
            json["statusDescription"] = statusDescription
        }
        if serverAssignedIid {
            json["serverAssignedIid"] = true
        }
 
        return json
    }
    
}
