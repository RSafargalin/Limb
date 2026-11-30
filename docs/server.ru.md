# Создание MCP-сервера

[English](server.md) · **Русский** · [Оглавление](README.ru.md)

Импортируйте `Limb`. Один настроенный `Server` можно использовать со [stdio или Streamable HTTP](transports.ru.md).

## Инструменты через макрос

`@Tool` выводит типы и схемы аргументов из `call`, превращает комментарии в описания и создаёт реализацию `MCPTool`. В хранимых свойствах можно передавать зависимости. По умолчанию имя инструмента берётся из имени типа в snake case. `contextParameter` указывает параметр контекста, объявленный через псевдоним типа. Для `ToolContext` макрос распознаёт тип напрямую.


```swift
import Limb

typealias CityRequest = ToolContext

@Schema
struct CitySummary {
    let city: String
    let wordCount: Int
}

@Tool(
    "city_summary", title: "City summary",
    readOnly: true, destructive: false, idempotent: true, openWorld: false,
    contextParameter: "request"
)
struct CitySummaryTool {
    func call(city: String, countWords: Bool = true, request: CityRequest) -> CitySummary {
        request.log(.info, "Summarizing a city", logger: "catalog")
        let count = countWords ? city.split(separator: " ").count : 0
        return CitySummary(city: city, wordCount: count)
    }
}

func makeServer() throws -> Server {
    try Server(name: "catalog", version: "1.0.0", title: "City catalog",
               instructions: "Use city_summary to count words in a city name.") {
        CitySummaryTool()
    }
}
```

Аннотации описывают поведение для клиента. `readOnly` указывает, меняет ли инструмент состояние, `destructive` — может ли изменение уничтожить данные, `idempotent` — возникают ли дополнительные эффекты при повторе, `openWorld` — взаимодействует ли инструмент с внешней средой. Правила доступа задавайте в политике приложения. Для инструмента, изолированного глобальным актором, укажите атрибут на самом типе, например `@MainActor @Tool`.

## Ручные определения

Используйте `ToolDefinition` для явного задания схемы, метаданных и обработчика. Повторно используемую ручную реализацию можно оформить как `Sendable`-тип с соответствием `MCPTool`, свойством `static var definition: ToolDefinition` и методом `call(arguments:context:)`. Сервер компилирует схемы при регистрации, проверяет входные аргументы до вызова обработчика и валидирует успешный структурированный результат по объявленной схеме.


```swift
import Limb

func registerEcho(on server: Server) throws {
    let definition = ToolDefinition(
        name: "echo", title: "Echo", description: "Return the supplied text.",
        inputSchema: [
            "type": "object",
            "properties": ["text": ["type": "string"]],
            "required": ["text"],
            "additionalProperties": false,
        ],
        outputSchema: [
            "type": "object",
            "properties": ["echo": ["type": "string"]],
            "required": ["echo"],
        ],
        annotations: .init(readOnlyHint: true, idempotentHint: true),
        icons: [.init(src: "https://example.com/echo.png", mimeType: "image/png", sizes: ["64x64"])],
        meta: ["example.com/category": "demo"]
    )
    try server.register(tool: definition) { arguments, _ in
        let text: String = try arguments.required("text")
        guard !text.isEmpty else { return .error("Supply non-empty text.") }
        return .structured(["echo": .string(text)])
    }
    try server.register(method: "example/status") { _, _ in ["status": "ready"] }
}
```

Верните `.error(...)` или выбросьте `ToolError` при ошибке выполнения инструмента. Клиент получит `ToolResult.isError` и сможет прочитать содержимое. Для метода приложения используйте `register(method:handler:)` и собственное имя. Такой метод можно вызвать внешним JSON-RPC-клиентом или через `TestClient.request`. Имена встроенных методов MCP зарезервированы.

## Ресурсы, шаблоны, промпты и автодополнение

Фиксированный ресурс имеет стабильный URI. Шаблон принимает `{name}` или `{+name}`. Каждая переменная указывается один раз. Форма с плюсом допускает необработанный слеш. Значения переменных декодируются из URI. Пример использует их как текст. Перед преобразованием в путь файловой системы проверьте полученное значение. Обработчик автодополнения получает имя и текущий ввод, а также уже заполненные аргументы. В modern-профиле `CachePolicy` задаёт подсказку кэша в миллисекундах.


```swift
import Limb

func registerCatalog(on server: Server) throws {
    let uri = "demo://catalog/overview"
    try server.register(
        resource: .init(uri: uri, name: "overview", title: "Catalog overview",
                        description: "A short description of the catalog.",
                        mimeType: "text/plain", annotations: .init(audience: [.user], priority: 0.8)),
        cache: .init(ttlMilliseconds: 30_000, scope: .public)
    ) { request, _ in
        [.text(uri: request.uri, mimeType: "text/plain", text: "Three cities")]
    }

    try server.register(
        resource: .init(uri: "demo://catalog/binary", name: "example-bytes",
                        mimeType: "application/octet-stream", size: 3)
    ) { request, _ in
        [.blob(uri: request.uri, mimeType: "application/octet-stream", bytes: [0x4C, 0x4D, 0x42] as [UInt8])]
    }

    let suggestCity: CompletionHandler = { request, _ in
        guard request.argumentName == "city" else { return .init() }
        let cities = request.resolvedArguments["country"] == "France" ? ["Paris"] : ["Paris", "Prague", "Rome"]
        let values = cities.filter { $0.hasPrefix(request.value) }
        return .init(values: values, total: values.count, hasMore: false)
    }

    try server.register(
        resourceTemplate: .init(uriTemplate: "demo://city/{city}", name: "city", mimeType: "text/plain"),
        cache: .init(ttlMilliseconds: 5_000, scope: .private),
        complete: suggestCity
    ) { request, _ in
        let city = request.variables["city"] ?? ""
        return [.text(uri: request.uri, text: "City: \(city)")]
    }

    try server.register(
        prompt: .init(name: "plan_trip", description: "Start a trip plan.",
                      arguments: [.init(name: "city", description: "Destination city", required: true)]),
        complete: suggestCity
    ) { arguments, _ in
        .init(description: "Trip planning", messages: [
            .user("Plan a trip to \(arguments["city", default: "Paris"])."),
        ])
    }
}

func removeCatalogEntries(from server: Server) {
    server.removeTool(named: "echo")
    server.removeResource(uri: "demo://catalog/overview")
    server.removePrompt(named: "plan_trip")
}

func announceUpdatedOverview(on server: Server) {
    server.notifyResourceUpdated(uri: "demo://catalog/overview")
}
```

В исполняемом сервере вызовите `try makeServer()`, затем `try registerEcho(on: server)` и `try registerCatalog(on: server)` перед запуском транспорта. При регистрации или удалении записи обновляется каталог, и подписанные клиенты могут получить уведомление. После изменения значения ресурса опубликуйте уведомление. Клиент сможет прочитать URI заново. [Рабочий пример обновления](../Examples/LimbHTTPServerExample/main.swift)

## Блоки содержимого

Инструмент может вернуть текст, структурированные данные, один или несколько `ContentBlock` либо полный `ToolResult`. Вложенный ресурс передаёт содержимое в ответе. Ссылка на ресурс позволяет клиенту прочитать его отдельно. Для прежних ревизий Limb по возможности использует совместимое представление, например текст для ссылок на ресурсы. В аннотациях содержимого можно указать `audience`, `priority` и, в применимых ревизиях, `lastModified`.


```swift
import Limb

func mediaResult(png: [UInt8], wav: [UInt8]) -> ToolResult {
    let overview = ResourceDefinition(uri: "demo://catalog/overview", name: "overview")
    return ToolResult(content: [
        .text("Tour preview", annotations: .init(audience: [.user], priority: 0.8)),
        .image(bytes: png, mimeType: "image/png"),
        .audio(bytes: wav, mimeType: "audio/wav"),
        .resourceLink(overview),
        .resource(.text(uri: overview.uri, mimeType: "text/plain", text: "Three cities")),
    ], meta: ["example.com/version": 1])
}
```

## Прогресс, логи, отмена и контекст

Прогресс привязывается к токену запроса клиента. Проверяйте отмену в длительных циклах и используйте отменяемый ввод-вывод. `RequestContext` также даёт `requestID`, `method`, `protocolVersion`, `profile`, `clientInfo`, `clientCapabilities`, `meta`, `access` и `isCancelled`. В авторизованном HTTP-обмене `access` содержит проверенного субъекта, выданные scopes и claims от серверной политики. Протокольные уведомления и диагностика stderr направляются отдельно.


```swift
import Limb

@Tool(readOnly: true)
struct CountSteps {
    func call(steps: Int, context: ToolContext) async throws -> String {
        guard (1...20).contains(steps) else { throw ToolError("Use 1 to 20 steps.") }
        for step in 1...steps {
            try Task.checkCancellation()
            context.progress(Double(step), total: Double(steps), message: "Step \(step)")
            try await Task.sleep(for: .milliseconds(50))
        }
        context.log(.info, "Count completed", logger: "counter")
        return "Counted \(steps)"
    }
}
```

Чтобы зарегистрировать инструмент, добавьте `CountSteps()` рядом с `CitySummaryTool()` в блоке `makeServer()`. Макрос задаёт имя `count_steps`. Передайте его в `client.callTool` вместе с аргументом `steps`. [Пример обработки прогресса на клиенте](client.ru.md#дедлайны-прогресс-и-логирование)

## Elicitation, sampling и roots

Формы доступны с MCP `2025-06-18`, URL-запросы — с `2025-11-25`, а sampling и roots — когда клиент объявляет поддержку. В `2026-07-28` sampling и roots помечены устаревшими и остаются доступны. Одни и те же серверные методы используют обратные JSON-RPC-запросы в legacy-сессиях и MRTR в modern-обмене. В modern-профиле `input` объединяет несколько запросов по ключам приложения. В legacy-запросе вызывайте отдельные методы последовательно.


```swift
import Limb

@Tool(readOnly: true)
struct AskDestination {
    func call(context: ToolContext) async throws -> String {
        let answer = try await context.elicit(
            "destination", message: "Where are you going?",
            schema: [
                "type": "object",
                "properties": ["city": ["type": "string", "title": "Destination"]],
                "required": ["city"],
            ]
        )
        guard answer.action == .accept,
              let city = answer.content?["city"]?.stringValue else { return "No destination selected." }
        return city
    }
}

func askForInput(context: RequestContext, url: String, elicitationID: String) async throws {
    let response = try await context.elicit(
        "browser", message: "Open the trip planner?", url: url, elicitationID: elicitationID
    )
    print(response.action)
    let summary = try await context.sample(
        "summary", SamplingRequest(
            prompt: "Summarize Paris in one line.", systemPrompt: "Write for a traveler.",
            maxTokens: 60, temperature: 0.2
        )
    )
    print(summary.text ?? "")
    print(try await context.roots("workspace").map(\.uri))
}

func requestIndependentInputs(context: RequestContext) async throws -> [String: InputResponse] {
    try await context.input([
        "workspace": .roots,
        "summary": .sample(.init(prompt: "Describe the catalog.", maxTokens: 60)),
    ])
}

func confirmVisit(on connection: Connection, elicitationID: String) -> Bool {
    connection.notifyElicitationComplete(elicitationID)
}
```

Клиент передаёт [обработчик каждого вида ввода](client.ru.md#обработчики-ввода). Ответ на форму различает `accept`, `decline` и `cancel`. Для URL-запроса приложение предоставляет свой адрес. В `2025-11-25` по окончании взаимодействия можно отправить уведомление о завершении. Для modern MRTR выбирайте стабильные ключи и выполняйте побочные действия после получения обязательного ввода. При продолжении Limb может вызвать обработчик повторно. [Время жизни состояния и ключи](configuration.ru.md#serverconfiguration)
