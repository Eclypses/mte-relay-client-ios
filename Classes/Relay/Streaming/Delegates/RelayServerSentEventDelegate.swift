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

public protocol RelayServerSentEventDelegate: AnyObject {
    func relayServerSentEventDidReceiveResponse(from relayServerUrl: String, streamId: UUID, response: URLResponse)
    func relayServerSentEventDidReceiveData(from relayServerUrl: String, streamId: UUID, data: Data)
    func relayServerSentEventDidComplete(from relayServerUrl: String, streamId: UUID, response: URLResponse?)
    /// The stream failed after it opened, or the relay refused it. Data delivered before this is
    /// not the whole body. `error` is the `RelayClientError` a buffered call would have thrown.
    func relayServerSentEventDidFail(from relayServerUrl: String, streamId: UUID, error: RelayClientError)
}

public extension RelayServerSentEventDelegate {
    func relayServerSentEventDidReceiveResponse(from relayServerUrl: String, streamId: UUID, response: URLResponse) {}
    func relayServerSentEventDidReceiveData(from relayServerUrl: String, streamId: UUID, data: Data) {}
    func relayServerSentEventDidComplete(from relayServerUrl: String, streamId: UUID, response: URLResponse?) {}
    func relayServerSentEventDidFail(from relayServerUrl: String, streamId: UUID, error: RelayClientError) {}
}