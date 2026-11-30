# Настройка HTTP-авторизации

[English](authorization.md) · **Русский** · [Оглавление](README.ru.md)

Для исходящих подключений используется `LimbHTTPClient`, для входящей авторизации — `LimbHTTPServer`. В примерах указаны демонстрационные домены. Подставьте адреса, учётные данные, локальный аккаунт и политику своего приложения.

## Фиксированный bearer-токен

Используйте фиксированный токен, когда приложение уже получило его. Клиент отправляет токен через HTTPS или HTTP к числовому loopback-адресу. Передайте значение из своего хранилища. Фиксированный токен и `authorizationCoordinator` выбираются по отдельности.


```swift
import Foundation
import Limb
import LimbHTTPClient

func connectWithToken(endpoint: URL, token: String) async throws -> Client {
    try await Client.connect(http: .init(endpoint), options: .init(bearerToken: token))
}
```

## Адаптеры встроенного OAuth

Приложение передаёт `OAuthAuthoritySelector` для доверия к метаданным и выбора регистрации, `OAuthBrowser` для браузера и обратного вызова, а также политику субъекта. Пример показывает предварительную регистрацию и точные списки разрешённых адресов. Заполните их адресами метаданных и конечных точек, одобренными приложением. Аргументы transport destination и provenance позволяют уточнить политику, например проверить ожидаемого издателя или отклонить редирект на другой адрес. Браузерный адаптер открывает URL авторизации, принимает обратный вызов на зарегистрированном redirect URI, возвращает полный URL и освобождает слушатель при завершении, отмене или дедлайне. На платформах Apple подключите свою систему входа к замыканию ниже.


```swift
import Foundation
import Limb
import LimbHTTPClient

struct AppBrowser: OAuthBrowser {
    let openAndAwaitCallback: @Sendable (URL, URL, ContinuousClock.Instant) async throws -> URL

    func authorize(url: URL, redirectURI: URL, deadline: ContinuousClock.Instant) async throws -> URL {
        try await openAndAwaitCallback(url, redirectURI, deadline)
    }
}

struct PreRegisteredAuthority: OAuthAuthoritySelector {
    let appRegistration: OAuthRegistration
    let account: String
    let discoveryURLs: Set<String>
    let endpoints: Set<String>

    func select(
        resource: String, profile: OAuthProfile, candidates: [OAuthAuthorityCandidate],
        deadline: ContinuousClock.Instant
    ) async throws -> OAuthAuthority {
        guard candidates.contains(where: { $0.authority == appRegistration.authority && $0.isAvailable }) else {
            throw OAuthError.authoritySelectionFailed
        }
        return appRegistration.authority
    }

    func registration(
        for authority: OAuthAuthority, accountKey: String, deadline: ContinuousClock.Instant
    ) async throws -> OAuthRegistration {
        guard authority == appRegistration.authority, accountKey == account else {
            throw OAuthError.registrationUnavailable
        }
        return appRegistration
    }

    func trustDiscovery(
        destination: OAuthTransportDestination, originalURI: String, provenance: OAuthDiscoveryProvenance,
        purpose: OAuthEndpointPurpose, expectedAuthority: String?, deadline: ContinuousClock.Instant
    ) async throws -> Bool {
        discoveryURLs.contains(originalURI)
    }

    func trustVerifiedEndpoint(
        destination: OAuthTransportDestination, originalURI: String, purpose: OAuthEndpointPurpose,
        authority: OAuthAuthority, deadline: ContinuousClock.Instant
    ) async throws -> Bool {
        authority == appRegistration.authority && endpoints.contains(originalURI)
    }
}

struct AppSubjectVerifier: OAuthSubjectVerifier {
    let check: @Sendable (OAuthGrantForSubjectVerification, OAuthAuthority, String, ContinuousClock.Instant)
        async throws -> OAuthSubjectDecision

    func verify(
        _ grant: OAuthGrantForSubjectVerification, authority: OAuthAuthority, accountKey: String,
        deadline: ContinuousClock.Instant
    ) async throws -> OAuthSubjectDecision {
        try await check(grant, authority, accountKey, deadline)
    }
}
```

Проверка субъекта использует выданные данные, издателя, ресурс, срок действия и опциональный ID token для установления аккаунта. Реализуйте её через механизм проверки провайдера и верните `.verified(issuer:subject:)` либо `.reject`. Политика `.requireVerifier` требует эту проверку. Выбирайте `.acceptUnverified`, если приложению не нужна проверенная идентичность субъекта. Координатор хранит данные в памяти. Используйте его для одного endpoint, ресурса, профиля и аккаунта.

## Поиск метаданных, согласие, refresh и дополнительные права

Укажите ожидаемую ревизию сервера в `OAuthProviderSettings.profile` и параметрах согласования клиента. Мартовский профиль 2025 ищет сервер авторизации на том же origin и при необходимости использует legacy defaults. Июньский профиль ожидает метаданные ресурса в bearer challenge. Ноябрьский и modern-профили могут искать метаданные по пути ресурса. Для точной legacy-сессии задайте `legacyVersion`. Идентификатор ресурса должен совпадать с объявленным сервером и может отличаться от адреса подключения.

Пример обрабатывает восстанавливаемый 401 при подключении и после получения согласия повторяет подключение с оставшимся бюджетом времени. Если подходят несколько bearer challenges, выберите нужный по политике приложения и передайте его `selector`. `nil` выбирает единственный подходящий challenge. `.authorize(scopes: nil)` использует правила профиля. Если приложение задаёт права явно, передайте набор строк. `.refresh` применяется после подходящего challenge при наличии refresh token. После изменения учётных данных приложение решает, можно ли повторить исходную операцию. Пример явно разрешает повторы чтения каталога для MCP `2025-11-25` и `2026-07-28`. Политики `.disabled`, `.once` и `.twice` допускают ноль, один или два повтора после применимого ответа о недостаточных правах.


```swift
import Foundation
import Limb
import LimbHTTPClient

func makeOAuth(
    endpoint: URL, accountKey: String, selector: any OAuthAuthoritySelector,
    browser: any OAuthBrowser, verifier: any OAuthSubjectVerifier
) throws -> HTTPAuthorizationCoordinator {
    let settings = try OAuthProviderSettings(
        endpoint: endpoint.absoluteString, resourceIdentifier: endpoint.absoluteString,
        profile: .r2026_07_28, accountKey: accountKey,
        timeout: .seconds(90), maxConcurrentFlows: 2
    )
    return try HTTPAuthorizationCoordinator.oauth(
        settings: settings, authoritySelector: selector, browser: browser,
        subjectPolicy: .requireVerifier(verifier)
    )
}

func connectAfterConsent(endpoint: URL, coordinator: HTTPAuthorizationCoordinator) async throws -> Client {
    let deadline = ContinuousClock.now + .seconds(90)
    let target = HTTPServerEndpoint(endpoint)
    let initial = HTTPClientOptions(
        timeout: .seconds(10), authorizationCoordinator: coordinator,
        authorizationProfile: .r2026_07_28
    )
    do {
        return try await Client.connect(http: target, options: initial)
    } catch let failure as HTTPAuthorizationFailure where failure.status == 401 && failure.recovery != nil {
        _ = try await coordinator.authorize(
            failure, selector: nil, action: .authorize(scopes: nil), deadline: deadline
        )
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw HTTPAuthorizationError.timeout }
        var retry = initial
        retry.timeout = remaining
        return try await Client.connect(http: target, options: retry)
    }
}

func refreshCredential(
    for failure: HTTPAuthorizationFailure, using coordinator: HTTPAuthorizationCoordinator
) async throws {
    _ = try await coordinator.authorize(
        failure, selector: nil, action: .refresh, deadline: .now + .seconds(15)
    )
}

func listWithAdditionalScopes(
    client: Client, coordinator: HTTPAuthorizationCoordinator
) async throws -> ClientResult<ClientPage<ToolDefinition>> {
    try await coordinator.performWithOAuthScopeStepUp(policy: .once, deadline: .now + .seconds(45)) { deadline in
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw HTTPAuthorizationError.timeout }
        return try await client.listTools(options: .init(timeout: remaining))
    }
}
```

Вызовите `await coordinator.invalidate()`, чтобы сбросить текущий доступ. Когда координатор больше не используется клиентами, вызовите `await coordinator.close()`. Каждый `Client` закрывается после окончания работы с соединением.

## Варианты регистрации

Для предварительно зарегистрированного public client используйте `.none`. Для confidential client выберите `.clientSecretBasic` или `.clientSecretPost` согласно настройке token endpoint. Получите секрет из хранилища приложения и передайте его как `Secret`. `OAuthAuthority.issuer` использует проверенный идентификатор издателя, `.legacyOrigin` доступен для явно доверенного legacy origin.


```swift
import Foundation
import LimbHTTPClient

func publicRegistration() throws -> OAuthRegistration {
    try OAuthRegistration(
        id: "planner-web", authority: .issuer("https://login.example.com"),
        clientID: "trip-planner", authentication: .none,
        redirectURI: "http://127.0.0.1:8765/callback"
    )
}

func confidentialRegistration(secret: Secret, useFormBody: Bool = false) throws -> OAuthRegistration {
    let authentication: OAuthClientAuthentication = useFormBody ? .clientSecretPost(secret) : .clientSecretBasic(secret)
    return try OAuthRegistration(
        id: "planner-backend", authority: .issuer("https://login.example.com"),
        clientID: "trip-planner-backend", authentication: authentication,
        redirectURI: "https://app.example.com/oauth/callback"
    )
}

func metadataDocument(endpoint: String) throws -> (OAuthProviderSettings, Data) {
    let document = try OAuthClientIDMetadataDocument(
        clientID: "https://app.example.com/oauth/client.json",
        clientName: "Trip Planner", redirectURI: "http://127.0.0.1:8765/callback"
    )
    let settings = try OAuthProviderSettings(
        endpoint: endpoint, resourceIdentifier: endpoint, profile: .r2026_07_28,
        accountKey: "local-profile", clientMetadataDocument: document
    )
    return (settings, try JSONEncoder().encode(document))
}
```

Client metadata document использует HTTPS URL в качестве client ID. Отдавайте сериализованный документ точно по этому адресу, а обработку callback настройте в приложении. На MCP `2025-11-25` и `2026-07-28` встроенный клиент может использовать документ, если предварительная регистрация отсутствует и издатель объявил поддержку. Политики браузера, доверия и субъекта остаются у приложения.

## Собственный провайдер учётных данных

Если приложение уже реализует вход и обновление, реализуйте `HTTPAuthorizationProvider` и передайте его координатору. `initialCredential` получает токен из приложения. `recover` получает выбранный challenge и явное действие. Верните `AuthorizationCandidate(credential:requestedScopes:grantedScopes:)` с запрошенными и полученными scopes. Хост управляет ресурсами провайдера и освобождает их в `close`.


```swift
import Limb
import LimbHTTPClient

struct AppProvider: HTTPAuthorizationProvider {
    let lookup: @Sendable (CredentialRequest) async throws -> BearerCredential?
    let recoverGrant: @Sendable (AuthorizationRecoveryContext, AuthorizationAction, ContinuousClock.Instant)
        async throws -> AuthorizationCandidate
    let release: @Sendable () async -> Void

    func initialCredential(for request: CredentialRequest) async throws -> BearerCredential? {
        try await lookup(request)
    }

    func recover(
        _ context: AuthorizationRecoveryContext, action: AuthorizationAction, deadline: ContinuousClock.Instant
    ) async throws -> AuthorizationCandidate {
        try await recoverGrant(context, action, deadline)
    }

    func close() async { await release() }
}

func makeProviderCoordinator(
    endpoint: String, resource: String, profile: OAuthProfile, provider: AppProvider
) throws -> HTTPAuthorizationCoordinator {
    let binding = try HTTPAuthorizationBinding(endpoint: endpoint, resourceIdentifier: resource, profile: profile)
    return HTTPAuthorizationCoordinator(binding: binding, provider: provider, timeout: .seconds(30))
}
```

## Защита слушателя

Выберите идентификатор ресурса и [запустите слушатель](transports.ru.md#http). Для локального примера ниже используйте порт `8080` в соответствии с опубликованным ресурсом. `HTTPResourceVerifier` обращается к доверенному проверяющему токены. Функция создания `VerifiedAccess` принимает уже проверенных издателя, субъекта, срок действия, аудиторию и scopes. `VerifiedPrincipal` идентифицирует стабильного субъекта для ресурса. `MCPOperationPolicy` получает проверенный доступ и разрешённую к рассмотрению операцию. Через `authorizeTransport` задайте правила открытия и возобновления потоков, удаления сессий и обратных ответов. При отсутствии доступа верните запрет либо `.insufficientScope(required:)`.


```swift
import Foundation
import Limb
import LimbHTTPServer

struct AppTokenVerifier: HTTPResourceVerifier {
    let check: @Sendable (BearerCredential, ResourceVerificationContext) async throws -> VerifiedAccess?

    func verify(_ credential: BearerCredential, context: ResourceVerificationContext) async throws -> VerificationResult {
        if let access = try await check(credential, context) { return .valid(access) }
        return .invalidToken
    }
}

struct CatalogAccess: MCPOperationPolicy {
    func authorize(_ operation: VerifiedOperation, access: VerifiedAccess) async throws -> OperationDecision {
        let required: String
        switch (operation.method, operation.resolvedNameOrURI) {
        case ("tools/call", "add-entry"): required = "catalog.write"
        case ("tools/call", "city_summary"), ("tools/call", "find-city"),
             ("server/discover", _), ("initialize", _), ("notifications/initialized", _),
             ("tools/list", _), ("resources/read", _), ("resources/list", _),
             ("resources/templates/list", _), ("prompts/list", _), ("prompts/get", _),
             ("completion/complete", _):
            required = "catalog.read"
        default: return .deny
        }
        return access.scopes.contains(required) ? .allow : .insufficientScope(required: [required])
    }

    func authorizeTransport(_ action: VerifiedTransportAction, access: VerifiedAccess) async throws -> OperationDecision {
        if let operation = action.originatingOperation {
            return try await authorize(operation, access: access)
        }
        return access.scopes.contains("catalog.read") ? .allow : .deny
    }
}

func protectedListener(server: Server, verifier: AppTokenVerifier, metadataURL: String? = nil) throws -> HTTPServer {
    let resource = "http://127.0.0.1:8080/mcp"
    let publication = try ProtectedResourcePublication(
        resourceIdentifier: resource, authorizationServers: ["https://login.example.com"],
        challengeMetadataURL: metadataURL
    )
    var options = HTTPServerConfiguration()
    options.authorization = try ResourceAuthorizationConfiguration(
        resource: resource, publication: publication, verifier: verifier, policy: CatalogAccess(),
        maxConcurrentAdmissions: 8, admissionTimeout: .seconds(2)
    )
    return try HTTPServer(server: server, configuration: options)
}

func verifiedAccess(
    issuer: String, subject: String, resource: String, audiences: Set<String>,
    expiresAt: Date, scopes: Set<String>, tenant: String? = nil, claims: JSONValue? = nil
) throws -> VerifiedAccess {
    let principal = try VerifiedPrincipal(
        verifierNamespace: "catalog-issuer", issuer: issuer, resource: resource,
        tenant: tenant, subject: subject
    )
    return try VerifiedAccess(
        issuer: issuer, audiences: audiences, expiresAt: expiresAt,
        principal: principal, scopes: scopes, claims: claims
    )
}
```

Для профилей после `2025-03-26` передайте `ProtectedResourcePublication`. Идентификатор должен совпасть с `resource`, а путь метаданных отличаться от MCP endpoint. При необходимости передайте `challengeMetadataURL`, который обслуживает приложение. `maxConcurrentAdmissions` и `admissionTimeout` ограничивают работу проверки токена и политики. В обработчике инструмента используйте `context.access?.principal` и `context.access?.grantedScopes`, если результат зависит от проверенного вызывающего.
