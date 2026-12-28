//
//  InAppMessageWebViewController.swift
//  
//
//  Created by Anna Sahaidak on 18.01.2023.
//

import UIKit
import WebKit

protocol InAppScriptMessageHandler: AnyObject {
    
    func inAppMessageWebViewController(
        _ viewController: InAppMessageWebViewController,
        didReceive scriptMessage: InAppScriptMessage,
        in message: InApp
    )
    
    func inAppMessageWebViewController(
        _ viewController: InAppMessageWebViewController,
        didFailWith description: String,
        in message: InApp
    )
    
}

class InAppMessageWebViewController: UIViewController {
    private static let placeholderRegex = try? NSRegularExpression(pattern: #"\$\{(documentModel|personalisation)\}"#)
    
    weak var delegate: InAppScriptMessageHandler?
    
    private let message: InApp
    let webView: WKWebView
    private var isTornDown = false
    /// The web content process died: the page is blank and can't close itself anymore.
    private(set) var isRendererTerminated = false

    // MARK: Init
    
    init(with message: InApp, delegate: InAppScriptMessageHandler? = nil) {
        self.message = message
        self.delegate = delegate
        self.webView = InAppWebViewPool.shared.dequeueWebView()
        
        super.init(nibName: nil, bundle: nil)
        
        view.backgroundColor = .clear
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    // MARK: Lifecycle
    
    override func viewDidLoad() {
        super.viewDidLoad()
        guard let htmlContent = FileStorage.shared.getBaseHtmlContent() else {
            Logger.log("Reteno: No base HTML file found", eventType: .error)
            // Reported on the next run loop: the view loads from `init`, before the caller keeps a reference.
            DispatchQueue.main.async { [weak self] in
                self?.reportFailure("No base HTML file found")
            }
            return
        }
        
        webView.layout(in: view)
        webView.scrollView.bounces = false
        webView.navigationDelegate = self
        webView.configuration.userContentController.add(self, name: "retenoHandler")
        
        webView.loadHTMLString(Self.html(from: htmlContent, for: message), baseURL: nil)
    }
    
    /// Both values land inside a `<script>`, so they are escaped: a `</script>` in a text can't close it.
    static func html(from template: String, for message: InApp) -> String {
        let model = message.serverAssignedIid == nil ? InAppPersonalisation().apply(to: message.model) : message.model
        let values = [
            "documentModel": scriptSafe(model),
            "personalisation": scriptSafe(message.personalisation ?? "{}")
        ]

        guard let regex = placeholderRegex else { return template }
        
        let template = template as NSString
        var result = ""
        var location = 0
        for match in regex.matches(in: template as String, range: NSRange(location: 0, length: template.length)) {
            result += template.substring(with: NSRange(location: location, length: match.range.location - location))
            result += values[template.substring(with: match.range(at: 1))] ?? ""
            location = match.range.upperBound
        }
        result += template.substring(from: location)
        
        return result
    }
    
    private static func scriptSafe(_ json: String) -> String {
        json
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: ">", with: "\\u003e")
    }
    
    func suspendMedia() {
        webView.setAllMediaPlaybackSuspended(true)
    }
    
    func tearDown() {
        guard !isTornDown else { return }
        
        isTornDown = true
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "retenoHandler")
    }
    
    private func reportFailure(_ description: String) {
        guard !isTornDown else { return }
        
        delegate?.inAppMessageWebViewController(self, didFailWith: description, in: message)
    }
    
func disableScrolling() {
        webView.scrollView.isScrollEnabled = false
        webView.allowsBackForwardNavigationGestures = false
    }
    
    func addGestureRecognizer(_ gestureRecognizer: UIGestureRecognizer) {
        webView.addGestureRecognizer(gestureRecognizer)
    }
}

extension InAppMessageWebViewController: WKNavigationDelegate {
    
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if navigationAction.navigationType == .linkActivated,
           let url = navigationAction.request.url {
            let payload = InAppScriptMessageURLPayload(url: url.absoluteString)
            let scriptMessage = InAppScriptMessage(type: .openURL, payload: payload)
            delegate?.inAppMessageWebViewController(self, didReceive: scriptMessage, in: message)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
    
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Logger.log("Load finished", eventType: .info)
    }
    
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Logger.log(error.localizedDescription, eventType: .error)
        ErrorLogger.shared.capture(error: error)
        reportFailure("Failed loading in-app page: \(error.localizedDescription)")
    }
    
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Logger.log(error.localizedDescription, eventType: .error)
        ErrorLogger.shared.capture(error: error)
        reportFailure("Failed loading in-app page: \(error.localizedDescription)")
    }
    
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Logger.log("In-app renderer process terminated", eventType: .error)
        isRendererTerminated = true
reportFailure("In-app renderer process terminated")
    }
    
}

// MARK: WKScriptMessageHandler

extension InAppMessageWebViewController: WKScriptMessageHandler {
    
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard
            message.name == "retenoHandler",
            let body = message.body as? String,
            let bodyData = body.data(using: .utf8)
        else {
            Logger.log("Received message\nname: \(message.name);\nbody: \(message.body)", eventType: .debug)
            ErrorLogger.shared.captureWarningEvent(
                message: "Couldn't parse script message [\(message.body)]",
                tags: ["reteno.in_app_message_id": self.message.id]
            )
            reportFailure("Couldn't parse script message [\(message.body)]")
            
            return
        }
        
        do {
            let scriptMessage = try JSONDecoder().decode(InAppScriptMessage.self, from: bodyData)
            
            delegate?.inAppMessageWebViewController(self, didReceive: scriptMessage, in: self.message)
            Logger.log("Received message: \(scriptMessage)", eventType: .debug)
        } catch {
            Logger.log(error, eventType: .error)
            ErrorLogger.shared.capture(error: error)
            reportFailure(error.localizedDescription)
        }
    }
    
}
