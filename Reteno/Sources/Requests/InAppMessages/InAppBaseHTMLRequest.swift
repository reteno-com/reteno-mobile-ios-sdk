//
//  InAppBaseHTMLRequest.swift
//  Reteno
//
//  Created by Anna Sahaidak on 25.01.2023.
//

import Foundation

struct InAppBaseHTMLRequest: APIRequest {
    
    /// The CDN answers a gzip `HEAD` with `Content-Encoding: gzip` and no body, so gzip isn't asked for.
    var headers: [String: String]? = ["Accept-Encoding": "identity"]
var parameters: Parameters?
    
    let path: String
    let method = HTTPMethod.head
    let encoding: any ParameterEncoding = URLEncoding.default

}
