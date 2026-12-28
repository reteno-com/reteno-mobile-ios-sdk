//
//  BaseBEDateFormatter.swift
//  Reteno
//
//  Created by Serhii Prykhodko on 13.09.2022.
//

import Foundation

extension DateFormatter {

    static let baseBEDateFormatter = ISO8601DateFormatter()
    
    static var scheduleDateFormatter: DateFormatter {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
        
        return dateFormatter
    }
    
}
    
extension DateFormatter {
    
    /// UTC with whole seconds, e.g. `2026-11-20T10:15:30Z`.
    static let inAppUTCDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        
        return formatter
    }()
    
    fileprivate static let fractionalSecondsISO8601Formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        
        return formatter
    }()
    
}
    
extension Date {
    
    init?(iso8601String: String) {
        let string = iso8601String.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let date = DateFormatter.inAppUTCDateFormatter.date(from: string)
                ?? DateFormatter.fractionalSecondsISO8601Formatter.date(from: string)
        else { return nil }
        
        self = date
    }
    
}
