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

struct StoredHost: Codable {
    let hostUrlB64: String
    let clientId: String

    /// The pair ids this client last held on the relay.
    ///
    /// Kept so the next launch can hand them back. Frame v2 keeps the client id across
    /// launches -- it is the route header for the client's life -- and each launch pairs a
    /// fresh pool, so without this the previous run's pairs are unnameable and sit on the
    /// relay until they age out, counting against `maxPairsPerClient` the whole time. That is
    /// roughly forty launches to 490 `pair_limit`, measured.
    ///
    /// Not secret: a pair id travels in the clear in the drop list. The MTE state is not kept
    /// and could not be resumed if it were; these are only ever used to ask the relay to
    /// delete them.
    ///
    /// Optional so a record written before this field still decodes. A failed decode would
    /// throw the client id away, which is the opposite of what this is for.
    let pairIds: [String]?
}
