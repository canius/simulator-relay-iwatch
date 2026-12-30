import Foundation
import SimRelayCore
import SimRelayWire

enum ClientError: Error {
    case unavailable(String)
    case timeout
    case api(APIError)
}

struct Client {
    let port: UInt16

    func call<T: Decodable>(_ method: String, _ path: String, _ query: [String: String?] = [:], timeout: Double = 40) throws -> T {
        var url = URLComponents(string: "http://localhost:\(port)\(path)")!
        let items = query.compactMap { key, value in value.map { URLQueryItem(name: key, value: $0) } }
        if !items.isEmpty { url.queryItems = items }
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var request = URLRequest(url: url.url!, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("cli", forHTTPHeaderField: RelayWire.clientHeader)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        var result: Result<(Data, Int), Error> = .failure(ClientError.timeout)
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { data, response, error in
            if let error { result = .failure(error) } else {
                result = .success((data ?? Data(), (response as? HTTPURLResponse)?.statusCode ?? 0))
            }
            done.signal()
        }.resume()
        done.wait()
        switch result {
        case .success((let data, let status)):
            if status == 200, let value = try? JSONDecoder().decode(T.self, from: data) { return value }
            if let error = try? JSONDecoder().decode(APIError.self, from: data) { throw ClientError.api(error) }
            throw ClientError.unavailable("port \(port) is used by another service or an incompatible relay; run sim-relay install")
        case .failure(let error as URLError) where error.code == .timedOut:
            throw ClientError.timeout
        case .failure(let error as URLError) where error.code == .cannotConnectToHost:
            throw ClientError.unavailable("relay is not running; run sim-relay install or sim-relay serve")
        case .failure(let error):
            throw ClientError.unavailable("relay connection failed: \(error.localizedDescription)")
        }
    }
}
