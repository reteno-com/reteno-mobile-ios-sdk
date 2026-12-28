//
//  InAppIdentity.swift
//  Reteno
//

import Foundation

/// Identity in-app state belongs to. The multi-account profile is part of `deviceId`.
struct InAppIdentity: Codable, Hashable {
    
    let apiKey: String
    let deviceId: String
    let externalUserId: String?
    
    init(apiKey: String, deviceId: String, externalUserId: String?) {
        self.apiKey = apiKey
        self.deviceId = deviceId
        let trimmedExternalUserId = externalUserId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.externalUserId = trimmedExternalUserId?.isEmpty == false ? trimmedExternalUserId : nil
    }
    
    static var current: InAppIdentity {
        InAppIdentity(
            apiKey: ApiKeyHelper.getApiKey(),
            deviceId: DeviceIdHelper.deviceId() ?? "",
            externalUserId: ExternalUserIdHelper.getId()
        )
    }
    
    var requestIdentity: RequestIdentity {
        RequestIdentity(deviceId: deviceId, externalUserId: externalUserId)
    }
    
    var isComplete: Bool {
        !apiKey.isEmpty && !deviceId.isEmpty
    }
    
}

/// Tracks the identity the backend confirmed the device under. In-apps are fetched only for a confirmed one.
struct InAppIdentityRegistry {
    
    private let storage: KeyValueStorage
    
    init(storage: KeyValueStorage = StorageBuilder.build()) {
        self.storage = storage
    }
    
    var confirmedIdentity: InAppIdentity? {
        storage.getInAppIdentity(forKey: .inAppConfirmedIdentity)
    }
    
    func isConfirmed(_ identity: InAppIdentity) -> Bool {
        identity.isComplete && confirmedIdentity == identity
    }
    
    @discardableResult
    func confirmRegistration(deviceId: String, externalUserId: String?, current: InAppIdentity = .current) -> Bool {
        guard deviceId == current.deviceId else { return false }
        
        let identity = InAppIdentity(apiKey: current.apiKey, deviceId: deviceId, externalUserId: externalUserId)
        let wasConfirmed = isConfirmed(current)
        storage.setInAppIdentity(identity, forKey: .inAppConfirmedIdentity)
        
        return !wasConfirmed && identity == current
    }
    
}

extension Reteno {
    
    static let inAppIdentityConfirmed: Notification.Name = .init("com.reteno.inAppIdentityConfirmed")
    
}
