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

actor Settings {
    
    static let relayVersion = "5.3.0"
    
    static let licCompanyName: String = "Eclypses Inc"
    static let licCompanyKey: String = "+ANh061NxNxBxphOu2fUzruw"
    static var clientId = ""

    /// How much of a file to hold in memory at once while streaming it.
    ///
    /// Not the DATA frame size -- that comes from the relay's `maxFrameBytes`, and a frame
    /// larger than it is refused 481 `frame_too_large`. This only bounds the read buffer and
    /// the bound-stream pipe, so it is a memory decision rather than a protocol one. It was
    /// a public setting; the relay's bound made every value above ~64 KB inert and every
    /// value below it merely slower, so there was nothing left for a caller to tune.
    static let streamBufferSize = 1024 * 1024
    static let defaultPairPoolSize = 5

    static var pairPoolSize = defaultPairPoolSize
}


