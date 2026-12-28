//
//  FileStorage.swift
//  Reteno
//
//  Created by George Farafonov on 16.02.2026.
//

import Foundation
import UIKit

internal final class FileStorage {
    static var shared: FileStorage = .init()
    
    private let baseFileName: String = "index.html"
    private var cachedBaseHTML: String?
    
    func configure() {
        moveBaseHtmlIfNeeded()
    }
    
    func getBaseHtmlURL() -> URL? {
        let url = FileManager.default.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask)[0].appendingPathComponent(baseFileName)
        if FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        return nil
    }
    
    /// Page shipped with the SDK, used until the first download succeeds. Refresh it from the production CDN only.
    static var bundledBaseHtmlURL: URL? {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let sdkBundle = Bundle(for: FileStorage.self)
        let bundle = sdkBundle.url(forResource: "Reteno", withExtension: "bundle").flatMap(Bundle.init(url:)) ?? sdkBundle
        #endif
        
        return bundle.url(forResource: "InAppBase", withExtension: "html")
    }
    
    func getBaseHtmlContent() -> String? {
        if let cached = cachedBaseHTML {
            return cached
        }
        guard let url = getBaseHtmlURL() ?? Self.bundledBaseHtmlURL else { return nil }
        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            cachedBaseHTML = content
            return content
        } catch {
            ErrorLogger.shared.capture(error: error)
            Logger.log(error.localizedDescription, eventType: .error)
            return nil
        }
    }
    
    func invalidateBaseHtmlCache() {
        cachedBaseHTML = nil
    }
    
    func baseHtmlDirectory() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }
    
    func saveBaseHtml(_ fileURL: URL, completion: @escaping (Result<Bool, Error>) -> Void) {
        let fileManager = FileManager.default
        let documentDirectory = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let localURL = documentDirectory.appendingPathComponent(baseFileName)
        do {
            if !fileManager.fileExists(atPath: documentDirectory.path) {
                try fileManager.createDirectory(at: documentDirectory, withIntermediateDirectories: true)
            }
            if fileManager.fileExists(atPath: localURL.path) {
                try fileManager.removeItem(at: localURL)
            }
            try fileManager.moveItem(at: fileURL, to: localURL)
            invalidateBaseHtmlCache()
            completion(.success(true))
        } catch {
            ErrorLogger.shared.capture(error: error)
            Logger.log("Failed to move file: \(error.localizedDescription)", eventType: .error)
            completion(.failure(error))
        }
    }
    
    func baseHTMLExists() -> Bool {
        let fileManager = FileManager.default
        guard let documentsURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return false }
        let fileURL = documentsURL.appendingPathComponent("index.html")
        return fileManager.fileExists(atPath: fileURL.path)
    }
    
    private func moveBaseHtmlIfNeeded() {
        let sourceUrl = FileManager.default.urls(for: .documentDirectory,
                                              in: .userDomainMask)[0].appendingPathComponent(baseFileName)
        
        guard FileManager.default.fileExists(atPath: sourceUrl.path) else { return }
        
        
        let destinationUrl = FileManager.default.urls(for: .applicationSupportDirectory,
                                                      in: .userDomainMask)[0].appendingPathComponent(baseFileName)
        do {
            try FileManager.default.moveItem(at: sourceUrl, to: destinationUrl)
            Logger.log("Reteno: Base HTML Moved to application support", eventType: .info)
        } catch {
            Logger.log("Reteno: Failed to move Base HTML to application support: \(error.localizedDescription)", eventType: .error)
        }
    }
}
