//
//  InAppMessageStatus.swift
//  Reteno
//
//  Created by Oleh Mytsovda on 25.03.2024.
//

import Foundation

public enum InAppMessageStatus {
    case inAppShouldBeDisplayed
    case inAppIsDisplayed
    case inAppShouldBeClosed(action: InAppMessageAction)
    case inAppIsClosed(action: InAppMessageAction)
    case inAppReceivedError(error: String)
}

/// What closed the in-app. A click or a link alone doesn't close it.
public struct InAppMessageAction {
    public let isCloseButtonClicked: Bool
    /// Always `false`: a click doesn't close the in-app.
    public let isButtonClicked: Bool
    /// Always `false`: a link doesn't close the in-app. Use `Reteno.addLinkHandler` to receive links.
    public let isOpenUrlClicked: Bool

    init(
        isCloseButtonClicked: Bool = false,
        isButtonClicked: Bool = false,
        isOpenUrlClicked: Bool = false
    ) {
        self.isCloseButtonClicked = isCloseButtonClicked
        self.isButtonClicked = isButtonClicked
        self.isOpenUrlClicked = isOpenUrlClicked
    }
}
