//
//  InAppMessageContentRequest.swift
//  Reteno
//
//  Created by Oleh Mytsovda on 29.01.2024.
//

import Foundation

/// Server delivery whose content is requested: its IID and message instance.
struct InAppDeliveryContentKey: Equatable {
    let iid: String
    let messageInstanceId: Int
}

struct InAppMessageContentRequest: APIRequest {
    
    /// Number of deliveries one request in the `messages` form may carry.
    static let deliveriesLimit = 1...100
    
    var headers: [String: String]? = .init()
    var parameters: Parameters?
    
    let path: String = "v1/inapp/contents/request"
    let method: HTTPMethod = .post
    let encoding: any ParameterEncoding = JSONEncoding.default

    init(messageInstanceIds: [Int]) {
        let json = ["messageInstanceIds": messageInstanceIds]
        parameters = json
    }
    
    init?(deliveries: [InAppDeliveryContentKey]) {
        guard Self.deliveriesLimit.contains(deliveries.count) else { return nil }
        
        parameters = [
            "messages": deliveries.map { ["iid": $0.iid, "messageInstanceId": $0.messageInstanceId] as [String: Any] }
        ]
    }
    
}
