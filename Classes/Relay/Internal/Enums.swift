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

enum RelayConstants {
    /// The code a control-plane call reports when no HTTP response came back at all.
    ///
    /// Deliberately not a number. This was "503", and the repair logic reads the code back
    /// out of the error text as a relay status, so a phone with no network was treated as a
    /// relay answering 503 -- the registry's retry-same -- rather than as a failure to reach
    /// it. Five other numeric codes beside it were never used.
    static let RC_NO_RESPONSE = "no-response"
}

// RelayHeaderNames and the x-mte-relay-* constants that lived here are gone. They named
// the previous generation's per-request headers -- pair id, client id, encode type -- all
// of which moved inside the encrypted frame. Nothing had referenced them for a while.

enum RelayMethod {
    static let HEAD = "HEAD"
    static let GET = "GET"
    static let POST = "POST"
}

// The control-plane routes now come from RelayWire's `Discovery`, so there is one
// spelling of each across all three implementations rather than one per client.
