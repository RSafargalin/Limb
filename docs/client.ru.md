# Использование MCP-клиента

[English](client.md) · **Русский** · [Оглавление](README.ru.md)

Создайте `Client` с помощью [примера подключения](transports.ru.md). Функции ниже принимают открытый клиент. Владелец вызывает `await client.close()` после использования. Имена инструментов и ресурсов взяты из [руководства по серверу](server.ru.md) и [HTTP-примера](../Examples/LimbHTTPServerExample/main.swift).

## Сервер и каталоги

`protocolVersion` — согласованная ревизия. `serverInfo` и `serverCapabilities` содержат данные сервера, когда они доступны. Методы списка возвращают `ClientPage` в `ClientResult.value`. Передавайте `nextCursor` в тот же метод до получения `nil`. Списки ресурсов, шаблонов и промптов принимают тот же параметр `cursor`. `ClientResult.raw` сохраняет поля ответа, `metadata` даёт `_meta`, а `cache` — подсказки кэша, когда они доступны. Нулевой TTL требует свежего запроса. У modern MRTR-продолжений значения на проводе можно прочитать из `raw`.


```swift
import Limb

func discoverCatalog(on client: Client) async throws {
    print(client.protocolVersion, client.serverInfo?.name ?? "")
    print(client.serverCapabilities as Any)

    var cursor: String?
    repeat {
        let page = try await client.listTools(cursor: cursor)
        print(page.value.items.map(\.name))
        if let cache = page.cache {
            print(cache.ttlMilliseconds, cache.scope)
        }
        cursor = page.value.nextCursor
    } while cursor != nil

    let resources = try await client.listResources()
    let templates = try await client.listResourceTemplates()
    let prompts = try await client.listPrompts()
    print(resources.value.items.map(\.uri))
    print(templates.value.items.map(\.uriTemplate))
    print(prompts.value.items.map(\.name))
}
```

## Вызовы инструментов и типизированные результаты

Вызов по имени принимает JSON-аргументы и возвращает результат протокола. Ошибка выполнения отражается в `value.isError`. Передача `ToolDefinition` из каталога также проверяет успешный результат по объявленной схеме. Перегрузка принимает `JSONObject` или типизированный аргумент `JSONEncodable` с результатом `JSONDecodable`. Типизированные аргументы и результаты также доступны при вызове по имени. Аргументы должны кодироваться в JSON-объект. При отсутствии структурированного результата типизированная перегрузка может прочитать единственный текстовый блок с JSON или использовать обработчик `extracting:`. При ошибке инструмента `TypedToolResult.output` остаётся пустым.


```swift
import Limb

@Schema
struct CityArguments {
    let city: String
}

@Schema
struct CityOutput {
    let city: String
    let wordCount: Int
}

func callTools(on client: Client) async throws {
    let echo = try await client.callTool("echo", arguments: ["text": "Hello"])
    print(echo.value.isError, echo.value.content)
    print(echo.metadata as Any)

    let catalog = try await client.listTools()
    if let definition = catalog.value.items.first(where: { $0.name == "city_summary" }) {
        let reply = try await client.callTool(
            definition, arguments: CityArguments(city: "New York"), decoding: CityOutput.self
        )
        if let value = reply.value.output { print(value.wordCount) }
    }
}

func readTagline(from client: Client, city: String) async throws -> String? {
    let reply = try await client.callTool(
        "tagline", arguments: CityArguments(city: city), decoding: String.self,
        extracting: { result throws(JSONDecodingError) in
            guard result.content.count == 1, case .text(let text, _, _) = result.content[0] else {
                throw JSONDecodingError("expected one plain-text block")
            }
            return .string(text)
        }
    )
    return reply.value.output
}
```

Функция `readTagline` рассчитана на инструмент `tagline`, который возвращает один блок обычного текста.

Ошибка JSON-RPC от сервера приходит как `MCPError`. Неверная форма или несоответствие результата схеме дают `ClientResponseError`. Дедлайны, отмена и другие локальные отказы дают `ClientError`. Если ошибка содержит `ClientDelivery`, значение `.notSent` подтверждает, что запрос не отправлен, а `.unknown` оставляет исход неопределённым. Учитывайте это при решении о повторе операции.

## Ресурсы, промпты и автодополнение

`readResource` передаёт URI подключённому серверу. `getPrompt` принимает строковые аргументы. `complete` ссылается на имя промпта или URI шаблона и возвращает варианты, опциональное общее число и `hasMore`. Параметр `context:` передаёт уже заполненные аргументы начиная с MCP `2025-06-18`.


```swift
import Limb

func exploreCity(on client: Client) async throws {
    let overview = try await client.readResource("demo://catalog/overview")
    let binary = try await client.readResource("demo://catalog/binary")
    for content in overview.value + binary.value {
        switch content {
        case .text(let uri, _, let text, _): print(uri, text)
        case .blob(let uri, _, let base64, _): print(uri, Base64.decode(base64)?.count ?? 0)
        }
    }
    let city = try await client.readResource("demo://city/Paris")
    print(city.value)

    let prompt = try await client.getPrompt("plan_trip", arguments: ["city": "Paris"])
    print(prompt.value.messages)
    let promptSuggestions = try await client.complete(.prompt(name: "plan_trip"), argument: "city", value: "P")
    let resourceSuggestions = try await client.complete(
        .resource(uri: "demo://city/{city}"), argument: "city", value: "P",
        context: ["country": "France"]
    )
    print(promptSuggestions.value.values, resourceSuggestions.value.values)
}
```

## Дедлайны, прогресс и логирование

`ClientRequestOptions.timeout` покрывает операцию от очереди до декодирования, включая раунды modern-ввода. Быстрый обработчик `onProgress` получает упорядоченные события. При отставании промежуточные значения могут пропускаться. Отменяйте Swift-задачу, выполняющую запрос. `logMessages(bufferSize:)` сохраняет в буфере самые новые сообщения. Используйте `logLevel` для отдельного modern-запроса и `setLogLevel` для legacy-сессии. В общем канале stdio логи не связываются с конкретным вызовом.

Обе функции ниже вызывают `count` из готового HTTP-примера. Из корня репозитория запустите `swift run LimbHTTPServerExample` и передайте напечатанный URL в `openHTTP(url:)`. Если вы используете [инструмент из руководства по серверу](server.ru.md#прогресс-логи-отмена-и-контекст), зарегистрируйте `CountSteps()` и укажите `"count_steps"` в обоих вызовах. [Пример HTTP-подключения](transports.ru.md#http)

```swift
import Limb

func runCountingTool(on client: Client) async throws {
    var options = ClientRequestOptions(timeout: .seconds(10), onProgress: { update in
        print(update.progress, update.total as Any, update.message ?? "")
    })
    if client.protocolVersion == .v2026_07_28 {
        options.logLevel = .info
    } else {
        try await client.setLogLevel(.info)
    }

    let messages = await client.logMessages(bufferSize: 16)
    let logging = Task {
        for await event in messages {
            print(event.level, event.logger ?? "", event.data)
        }
    }
    defer { logging.cancel() }

    let result = try await client.callTool("count", arguments: ["steps": 3], options: options)
    print(result.value.content)
}

func startCount(on client: Client) -> Task<ClientResult<ToolResult>, Error> {
    Task { try await client.callTool("count", arguments: ["steps": 10]) }
}

func stopCount(_ task: Task<ClientResult<ToolResult>, Error>) async {
    task.cancel()
    switch await task.result {
    case .success(let response): print(response.value.content)
    case .failure(let error): print(error)
    }
}
```

## Подписки

Сервер может подтвердить часть запрошенного `ClientSubscriptionFilter`. Используйте один итератор. Таймаут действует на открытие подписки. При выходе из цикла вызовите отмену, чтобы освободить подписку. Если получатель отстаёт, после сохранённой части потока возможна ошибка `ClientSubscriptionError.bufferOverflow`.


```swift
import Limb

func observeOneChange(on client: Client) async throws {
    let subscription = try await client.subscribe(
        filter: .init(
            toolsListChanged: true, promptsListChanged: true, resourcesListChanged: true,
            resourceSubscriptions: ["demo://counter"]
        ),
        timeout: .seconds(5), bufferSize: 16
    )
    print(subscription.confirmedFilter)
    do {
        var events = subscription.makeAsyncIterator()
        if let next = try await events.next() {
            switch next {
            case .resourceUpdated(let uri), .resourceInvalidated(let uri):
                print(try await client.readResource(uri).value)
            case .toolsListChanged, .promptsListChanged, .resourcesListChanged:
                print("Refresh the changed catalog")
            case .interrupted:
                print("Wait for reconnection, then refresh")
            case .resubscribed(let filter):
                print("Active again", filter)
            }
        }
    } catch {
        await subscription.cancel()
        throw error
    }
    await subscription.cancel()
}
```

В [HTTP-примере](../Examples/LimbHTTPServerExample/main.swift) подпишитесь на `demo://counter` и вызовите `increment-counter` из другой задачи или другого клиента. Для legacy HTTP включите фоновый SSE на слушателе и используйте сервер с сессиями. При восстановлении stdio события `interrupted` и `resubscribed` позволяют приложению сбросить кэш и перечитать данные.

## Обработчики ввода

Передайте `ClientInputHandlers` как `inputHandlers:` в `StdioClientOptions` или `HTTPClientOptions`. Приложение показывает пользователю информацию о сервере и запросе, позволяет принять ввод или отказаться. `elicitForm` возвращает значения по схеме формы. `elicitURL` возвращает решение пользователя без содержимого формы. `sample` делегирует запрос модели приложения при наличии разрешения, `roots` раскрывает только каталоги, выбранные для этого сервера. Обработчики могут вызываться параллельно. Контекст содержит сведения о сервере, метод, раунд, ключ запроса, опциональный legacy ID и дедлайн.


```swift
import Limb

func inputHandlers(
    presentForm: @escaping @Sendable (ElicitRequest, ClientInputContext) async throws -> ElicitResult,
    requestVisit: @escaping @Sendable (ElicitRequest, ClientInputContext) async throws -> ElicitResult,
    runSampling: @escaping @Sendable (SamplingRequest, ClientInputContext) async throws -> SamplingResult,
    approvedRoots: [Root]
) -> ClientInputHandlers {
    ClientInputHandlers(
        elicitForm: presentForm, elicitURL: requestVisit, sample: runSampling,
        roots: { _ in approvedRoots },
        maxInputRounds: 4, maxInputsPerRound: 8
    )
}

func deterministicInputForTests() -> ClientInputHandlers {
    ClientInputHandlers(
        elicitForm: { _, _ in .init(action: .accept, content: ["city": "Paris"]) },
        elicitURL: { _, _ in .init(action: .decline) },
        sample: { _, _ in
            .init(role: .assistant, content: ["type": "text", "text": "A short trip plan."],
                  model: "test-model", stopReason: "endTurn")
        },
        roots: { _ in [.init(uri: "file:///approved/workspace", name: "Workspace")] }
    )
}

func observeCompletedVisits(on client: Client) -> Task<Void, Never> {
    Task {
        for await id in await client.elicitationCompletions(bufferSize: 8) {
            print("Completed visit", id)
        }
    }
}
```

`nil` оставляет современный запрос дополнительного ввода приложению как `ClientResponseError.inputRequired`. Пустой `ClientInputHandlers()` разрешает modern-продолжения, передающие только состояние. `maxInputRounds` и `maxInputsPerRound` ограничивают автоматическое продолжение. `elicitationCompletions` получает ID завершения в legacy `2025-11-25`. Сохраните возвращаемую задачу и отмените её, когда наблюдение больше не нужно.
