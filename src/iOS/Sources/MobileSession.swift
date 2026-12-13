import Foundation
import Observation
import Security

private struct SessionTokens: Codable, Sendable {
    let accessToken: String
    let refreshToken: String
    var personalSpaceID: UUID?
}

struct MobileSpace: Decodable, Identifiable {
    let id: UUID
    let kind: String
    let name: String?
    let mode: String?
    let role: String?
}

enum SessionError: Error {
    case invalidAddress, invalidResponse, rejected(Int), storage(OSStatus)
}

private actor SessionKeychain {
    private func query(for server: URL) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.financialmanager.mobile-session",
            kSecAttrAccount as String: server.absoluteString
        ]
    }

    func read(from server: URL) throws -> SessionTokens? {
        var attributes = query(for: server)
        attributes[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw SessionError.storage(status)
        }
        return try JSONDecoder().decode(SessionTokens.self, from: data)
    }

    func save(_ tokens: SessionTokens, for server: URL) throws {
        let key = query(for: server)
        let value = try JSONEncoder().encode(tokens)
        var status = SecItemUpdate(key as CFDictionary, [kSecValueData as String: value] as CFDictionary)
        if status == errSecItemNotFound {
            var item = key
            item[kSecValueData as String] = value
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SessionError.storage(status) }
    }

    func remove(from server: URL) throws {
        let status = SecItemDelete(query(for: server) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SessionError.storage(status)
        }
    }
}

private final class SessionRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
@Observable
final class MobileSession {
    private(set) var server: URL?
    private(set) var ledgerScope: LedgerScope?
    private(set) var busy = false
    private(set) var message: String?
    private var tokens: SessionTokens?
    @ObservationIgnored private var restoration: Task<Void, Never>?
    private let keychain = SessionKeychain()
    private let http: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 10
        return URLSession(configuration: configuration, delegate: SessionRedirectDelegate(), delegateQueue: nil)
    }()

    func restore(address: String) async {
        guard !busy, server == nil else { return }
        message = nil
        busy = true
        let task = Task {
            defer {
                restoration = nil
                busy = false
            }
            await restoreSavedSession(address: address)
        }
        restoration = task
        await task.value
    }

    private func restoreSavedSession(address: String) async {
        do {
            let origin = try Self.origin(address)
            guard let saved = try await keychain.read(from: origin) else { return }
            // A previously verified space can open its local data while the server is unreachable.
            activate(saved, at: origin)
            do {
                var current = saved
                do {
                    current.personalSpaceID = try await personalSpace(at: origin, with: current)
                } catch SessionError.rejected(401) {
                    current = try await exchange(at: origin, path: "/api/v1/mobile/sessions/refresh",
                                                 fields: ["refreshToken": saved.refreshToken])
                    current.personalSpaceID = saved.personalSpaceID
                    try await keychain.save(current, for: origin)
                    activate(current, at: origin)
                    current.personalSpaceID = try await personalSpace(at: origin, with: current)
                }
                try await keychain.save(current, for: origin)
                activate(current, at: origin)
            } catch SessionError.rejected(401) {
                try await clearLocalSession(at: origin)
                message = "Сессия истекла. Войдите снова."
            }
        } catch {
            message = Self.message(for: error)
        }
    }

    func signIn(address: String, login: String, password: String, invitation: String?) async {
        guard !busy else { return }
        message = nil
        busy = true
        defer { busy = false }
        do {
            let origin = try Self.origin(address)
            var issued: SessionTokens
            if let invitation {
                issued = try await exchange(at: origin, path: "/api/v1/mobile/invitations/accept",
                                            fields: ["code": invitation.trimmingCharacters(in: .whitespacesAndNewlines), "password": password],
                                            expected: 201)
            } else {
                issued = try await exchange(at: origin, path: "/api/v1/mobile/sessions",
                                            fields: ["login": login, "password": password])
            }
            // An accepted invitation is consumed even if the space check needs a retry.
            try await keychain.save(issued, for: origin)
            issued.personalSpaceID = try await personalSpace(at: origin, with: issued)
            try await keychain.save(issued, for: origin)
            activate(issued, at: origin)
        } catch SessionError.rejected(401) {
            message = invitation == nil ? "Проверьте имя пользователя и пароль." : "Приглашение недействительно или уже использовано."
        } catch {
            message = Self.message(for: error)
        }
    }

    func signOut() async {
        await restoration?.value
        guard !busy, let origin = server, let current = tokens else { return }
        message = nil
        busy = true
        defer { busy = false }
        do {
            try await clearLocalSession(at: origin)
        } catch {
            message = Self.message(for: error)
            return
        }
        do {
            _ = try await request(at: origin, path: "/api/v1/mobile/sessions/logout",
                                  fields: ["refreshToken": current.refreshToken], expected: 204)
        } catch {
            message = "Вы вышли на этом устройстве. Сервер не подтвердил завершение сессии."
        }
    }

    private func activate(_ tokens: SessionTokens, at origin: URL) {
        guard let spaceID = tokens.personalSpaceID else { return }
        self.tokens = tokens
        ledgerScope = LedgerScope(origin: origin, spaceID: spaceID)
        server = origin
    }

    private func clearLocalSession(at origin: URL) async throws {
        try await keychain.remove(from: origin)
        tokens = nil
        ledgerScope = nil
        server = nil
    }

    func ledgerRequest(_ scope: LedgerScope, resource: String, body: Data? = nil, query: [URLQueryItem] = []) async throws -> Data {
        await restoration?.value
        guard ledgerScope == scope else { throw CancellationError() }
        return try await authorizedRequest(path: "/api/v1/spaces/\(scope.spaceID.uuidString)/\(resource)", body: body, query: query)
    }

    func authorizedRequest(path: String, body: Data? = nil, query: [URLQueryItem] = [],
                           contentType: String = "application/json") async throws -> Data {
        await restoration?.value
        try Task.checkCancellation()
        guard !busy, let current = tokens, let scope = ledgerScope else { throw CancellationError() }
        do {
            return try await request(at: scope.origin, path: path, bearer: current.accessToken,
                                     expected: 200, alternate: body == nil ? nil : 201, body: body, query: query, contentType: contentType)
        } catch SessionError.rejected(401) {
            try Task.checkCancellation()
            guard ledgerScope == scope, !busy else { throw CancellationError() }
            busy = true
            defer { busy = false }
            do {
                var refreshed = try await exchange(at: scope.origin, path: "/api/v1/mobile/sessions/refresh",
                                                   fields: ["refreshToken": current.refreshToken])
                // Once rotated, persist the replacement even if the next request fails.
                refreshed.personalSpaceID = scope.spaceID
                try await keychain.save(refreshed, for: scope.origin)
                tokens = refreshed
                guard try await personalSpace(at: scope.origin, with: refreshed) == scope.spaceID else {
                    throw SessionError.rejected(401)
                }
                return try await request(at: scope.origin, path: path, bearer: refreshed.accessToken,
                                         expected: 200, alternate: body == nil ? nil : 201, body: body, query: query, contentType: contentType)
            } catch SessionError.rejected(401) {
                try await clearLocalSession(at: scope.origin)
                message = "Сессия истекла. Войдите снова."
                throw SessionError.rejected(401)
            }
        }
    }

    private func personalSpace(at origin: URL, with tokens: SessionTokens) async throws -> UUID {
        let data = try await request(at: origin, path: "/api/v1/spaces", bearer: tokens.accessToken, expected: 200)
        let spaces = try JSONDecoder().decode([MobileSpace].self, from: data)
        guard let space = spaces.first(where: { $0.kind == "personal" }) else { throw SessionError.invalidResponse }
        return space.id
    }

    private func exchange(at origin: URL, path: String, fields: [String: String], expected: Int = 200) async throws -> SessionTokens {
        let data = try await request(at: origin, path: path, fields: fields, expected: expected)
        return try JSONDecoder().decode(SessionTokens.self, from: data)
    }

    private func request(at origin: URL, path: String, fields: [String: String]? = nil,
                         bearer: String? = nil, expected: Int, alternate: Int? = nil, body: Data? = nil,
                         query: [URLQueryItem] = [], contentType: String = "application/json") async throws -> Data {
        #if DEBUG && targetEnvironment(simulator)
        let fault = ProcessInfo.processInfo.environment["FM_UI_LEDGER_FAULT"]
        if fault == "slow-offline" {
            if path == "/api/v1/spaces" { try await Task.sleep(for: .seconds(45)) }
            throw URLError(.notConnectedToInternet)
        }
        if fault == "offline" { throw URLError(.notConnectedToInternet) }
        #endif
        var endpoint = URLComponents(url: origin, resolvingAgainstBaseURL: false)!
        endpoint.path = path
        if !query.isEmpty { endpoint.queryItems = query }
        guard let url = endpoint.url else { throw SessionError.invalidAddress }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let payload = try fields.map({ try JSONEncoder().encode($0) }) ?? body {
            request.httpMethod = "POST"
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.httpBody = payload
        }
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await http.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw SessionError.invalidResponse }
        guard response.statusCode == expected || response.statusCode == alternate else {
            throw SessionError.rejected(response.statusCode)
        }
        #if DEBUG && targetEnvironment(simulator)
        if fault == "drop-response", body != nil, path.hasSuffix("/operations") {
            throw URLError(.networkConnectionLost)
        }
        #endif
        return data
    }

    private static func origin(_ address: String) throws -> URL {
        guard var parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              ["", "/"].contains(parts.path) else { throw SessionError.invalidAddress }
        parts.scheme = "https"
        parts.host = host.lowercased()
        parts.path = ""
        if parts.port == 443 { parts.port = nil }
        guard let url = parts.url else { throw SessionError.invalidAddress }
        return url
    }

    private static func message(for error: Error) -> String {
        switch error {
        case SessionError.invalidAddress: "Введите адрес HTTPS без пути."
        case SessionError.rejected(429): "Слишком много попыток. Попробуйте через минуту."
        case SessionError.rejected(400): "Проверьте введённые данные."
        case SessionError.storage: "Не удалось получить доступ к защищённому хранилищу. Разблокируйте устройство и повторите."
        default: "Не удалось завершить запрос. Проверьте подключение и повторите."
        }
    }
}
