//// The MIT License (MIT)
//
// Copyright (c) Eclypses, Inc.
//
// All rights reserved.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.


import Foundation
import RelayWire

struct PairingResponse: Codable {
    let pairId: String
    var encoderSecret: String
    var encoderNonce: String
    var decoderSecret: String
    var decoderNonce: String
}


/// What verifying the relay yields.
///
/// The client id is now a 40-byte token carrying a 16-byte client id, an issued-at and a
/// MAC the relay checks. There is no separate routing token any more: section 11 makes
/// `X-MTE-Relay-Route` the client id hex, derived from this token and stable for the
/// client's life, so there is one thing to hold rather than two.
struct RelayAuthResult {
    let token: RelayWire.Token
    /// What the relay says it accepts and enforces. Mandatory in frame v2.
    let discovery: RelayWire.Discovery
}
