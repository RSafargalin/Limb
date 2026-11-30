# Выбор и настройка транспорта

[English](transports.md) · **Русский** · [Оглавление](README.ru.md)

## Ревизии MCP

Сервер и клиенты согласуют одну ревизию для соединения или профиля обмена. Учитывайте возможности сервера и выбранную ревизию. Ревизии 2025 года используют `initialize` и `notifications/initialized`. Профиль 2026 года использует `server/discover` и метаданные запроса.

| Возможность | 2025-03-26 | 2025-06-18 | 2025-11-25 | 2026-07-28 |
| --- | --- | --- | --- | --- |
| Пакеты JSON-RPC на сервере | Да | — | — | — |
| Структурированный результат на проводе | Текстовый fallback | Объекты | Объекты | Любое JSON-значение |
| Ввод со стороны клиента | Обратные JSON-RPC sampling и roots | Также формы | Также URL elicitation и уведомления о завершении | MRTR с формами, URL, sampling и roots |
| Подписки | Legacy-методы | Legacy-методы | Legacy-методы | `subscriptions/listen` |
| Уровень логирования | На сессию | На сессию | На сессию | На запрос |
| Подсказки кэша и `x-mcp-header` | — | — | — | Подсказки кэша и сопоставление modern HTTP-заголовков |

Используйте `client.protocolVersion` и `RevisionProfile.profile(for:)` для выбора поведения клиента. [Ввод, логирование и подписки](client.ru.md)

## stdio

`await server.run()` обслуживает стандартные ввод и вывод. Транспорт `StdioTransport()` перенаправляет посторонний вывод в stderr на время работы. Для явно заданных дескрипторов `protectsStandardOutput` изначально равен `false`. Включайте защиту, когда вывод идёт в дескриптор 1 и процесс управляет им. EOF или отмена запускает штатное завершение. Параметры `shutdownGraceSeconds` и `outputDrainSeconds` задаются в [ServerConfiguration](configuration.ru.md#serverconfiguration).


```swift
import Limb

func serveStdio(_ server: Server, input: Int32, output: Int32) async {
    var transport = StdioTransport(input: input, output: output)
    transport.protectsStandardOutput = false
    await server.run(transport)
}
```

Для Swift-клиента на macOS укажите абсолютный путь к доверенному исполняемому файлу. Передайте аргументы конкретной программы или `[]`. `workingDirectory: nil` сохраняет рабочий каталог приложения. `environment: nil` наследует его окружение. Переданный словарь заменяет окружение. `legacyVersion: nil` начинает с discovery и допускает legacy-согласование. Чтобы использовать точное legacy-рукопожатие, укажите `.v2025_11_25`, `.v2025_06_18` или `.v2025_03_26`.


```swift
import Limb

func openStdio(
    executable: String, directory: String,
    environment: [String: String]? = nil, handlers: ClientInputHandlers? = nil
) async throws -> Client {
    let program = StdioServer(
        executable: executable, arguments: ["--stdio"],
        workingDirectory: directory, environment: environment
    )
    let options = StdioClientOptions(
        clientInfo: .init(name: "trip-planner", version: "1.0.0"),
        timeout: .seconds(15), discoveryTimeout: .seconds(2),
        maxFrameBytes: 4 * 1024 * 1024, maxPending: 32,
        inputHandlers: handlers, legacyVersion: nil, legacyInputTimeout: .seconds(90),
        recovery: .init(backoff: .milliseconds(200))
    )
    return try await Client.connect(stdio: program, options: options)
}
```

С настройкой `recovery` клиент может один раз перезапустить неожиданно завершившийся процесс и восстановить подписки при совпадении ревизии. После разрыва перечитайте данные. Уже начатые вызовы могут завершиться ошибкой и автоматически не повторяются. Владелец вызывает `await client.close()` для освобождения дочернего процесса и ресурсов.

## HTTP

Подключите `LimbHTTPServer` для слушателя и `LimbHTTPClient` для клиента. Слушатель работает на `127.0.0.1`. Укажите порт явно или передайте `0` для выбора свободного порта системой. `path` задаёт путь MCP, `allowedOrigins` задаёт точные значения `Origin` для браузерных клиентов. Пустой набор разрешает запросы без заголовка `Origin`. Перед освобождением слушателя вызовите `stop()`. Для повторного запуска создайте новый `HTTPServer`. [Лимиты слушателя](configuration.ru.md#httpserverlimits)


```swift
import Foundation
import Limb
import LimbHTTPServer

func serveHTTP(_ server: Server) async throws {
    let configuration = HTTPServerConfiguration(
        path: "/mcp", allowedOrigins: ["https://app.example.com"],
        limits: .init(maxConnections: 64, maxActiveRequests: 32)
    )
    let listener = try HTTPServer(server: server, configuration: configuration)
    let port = try await listener.start(port: 0)
    print("http://127.0.0.1:\(port)/mcp")
    while readLine() != nil {}
    await listener.stop()
}
```

По умолчанию HTTP использует modern MCP. `negotiateLegacy` добавляет переход на legacy после применимого отказа discovery. `legacyVersion` сразу выбирает конкретный прежний профиль. Выберите один режим. При подключении координатора авторизации согласуйте endpoint, ресурс и профиль, как показано в [руководстве по авторизации](authorization.ru.md). Клиент может подключаться по HTTPS и по локальному HTTP-адресу слушателя.


```swift
import Foundation
import Limb
import LimbHTTPClient

func openHTTP(url: URL, handlers: ClientInputHandlers? = nil) async throws -> Client {
    var options = HTTPClientOptions(
        clientInfo: .init(name: "trip-planner", version: "1.0.0"),
        timeout: .seconds(12), maxPending: 32, maxFrameBytes: 2 * 1024 * 1024,
        maxBufferedBytes: 16 * 1024 * 1024, inputHandlers: handlers
    )
    options.negotiateLegacy = true
    return try await Client.connect(http: HTTPServerEndpoint(url), options: options)
}

func openNovemberHTTP(url: URL) async throws -> Client {
    try await Client.connect(http: .init(url), options: .init(legacyVersion: .v2025_11_25))
}
```

## Legacy SSE

Legacy POST SSE доставляет прогресс, логи, применимые обратные запросы и финальный ответ в потоке вызова. Отдельный legacy GET доставляет фоновые уведомления. `enableLegacyPostSSE` и `enableLegacyBackgroundSSE` включаются независимо. Фоновые события можно читать через типизированный `Client.subscribe` или как `HTTPBackgroundEvent` в примере ниже. `backgroundEvents` резервирует legacy-поток. Поток возвращает события или terminal-ошибку. Используйте один итератор и вызовите отмену при досрочном выходе.

Воспроизведение добавляет идентификаторы событий к включённым потокам и хранит окно ограниченного размера. Совместимый клиент может продолжить чтение через `Last-Event-ID`, пока действуют сессия и окно воспроизведения. События хранятся в памяти. Повтор операции с неизвестным исходом требует отдельного решения приложения. Пакетные запросы мартовской ревизии MCP и формат согласованного legacy-ответа сохраняются. [Лимиты воспроизведения](configuration.ru.md#httpserverlimits)


```swift
import Limb
import LimbHTTPClient
import LimbHTTPServer

func legacyListener(for server: Server) throws -> HTTPServer {
    var options = HTTPServerConfiguration(enableLegacyPostSSE: true)
    options.enableLegacyBackgroundSSE = true
    options.enableLegacyReplay = true
    options.limits.legacyReplayRetention = .seconds(45)
    options.limits.maxLegacyReplayFramesPerStream = 128
    return try HTTPServer(server: server, configuration: options)
}

func observeLegacy(on client: Client) async throws {
    let stream = try await client.backgroundEvents(bufferSize: 16)
    do {
        for try await event in stream {
            print(event.method, event.params)
            break
        }
    } catch {
        await stream.cancel()
        throw error
    }
    await stream.cancel()
}
```

## x-mcp-header

В modern HTTP укажите `"x-mcp-header"` на именованном свойстве входной схемы инструмента. Значение аннотации — допустимый суффикс заголовка. Limb зеркалирует поддерживаемые строки, целые числа и логические значения в `Mcp-Param-<suffix>`. Swift-клиент строит заголовки по каталогу и фактическим аргументам. Для отсутствующего опционального аргумента заголовок не нужен. Сервер сверяет заголовки с телом до вызова обработчика. Недопустимое или двусмысленное сопоставление делает определение недоступным в HTTP-каталоге. Аннотация применяется к modern HTTP.


```swift
import Limb

func registerHeaderTool(on server: Server) throws {
    try server.register(tool: .init(name: "find-city", inputSchema: [
        "type": "object",
        "properties": [
            "city": ["type": "string", "x-mcp-header": "City"],
            "limit": ["type": "integer", "x-mcp-header": "Limit"],
            "exact": ["type": "boolean", "x-mcp-header": "Exact"],
        ],
        "required": ["city"],
    ])) { arguments, _ in
        let city: String = try arguments.required("city")
        return .text(city)
    }
}

func findCity(on client: Client) async throws -> ToolResult {
    try await client.callTool(
        "find-city", arguments: ["city": "Paris", "limit": 5, "exact": true]
    ).value
}
```

## Собственный транспорт

Низкоуровневый API сервера разделяет приём целых JSON-кадров UTF-8 и запись ответов. Используйте `Server.connect(to:)` или передайте аутентифицированного приложением `authenticatedPrincipal` для привязки request state. `FrameSink` принимает целый кадр без ожидания, умеет снять из очереди данные отменённого запроса и сообщает о противодавлении через `waitForCapacity()`. `OutboundQueue` реализует этот контракт. В примере для записи используется отдельный блокирующий поток. Приложение передаёт `writeFrame`, который записывает целый кадр в формате адаптера и возвращается после записи. Адаптер отвечает за ошибки ввода-вывода и завершение writer.


```swift
import Foundation
import Limb

func openCustomConnection(
    server: Server, principal: String? = nil,
    writeFrame: @escaping @Sendable ([UInt8]) -> Void
) -> (Connection, OutboundQueue) {
    let queue = OutboundQueue(budgetBytes: 2 * 1024 * 1024, urgentReserveBytes: 128 * 1024)
    let connection = server.connect(to: queue, authenticatedPrincipal: principal)
    Thread.detachNewThread {
        while let batch = queue.take() {
            for frame in batch { writeFrame(frame) }
            queue.didWrite()
        }
    }
    return (connection, queue)
}

func feed(_ bytes: [UInt8], to connection: Connection, framer: inout LineFramer) {
    var offset = 0
    while offset < bytes.count && !connection.hasOverflowed {
        offset += framer.append(bytes[offset...])
        while let event = framer.next() {
            switch event {
            case .frame(let range): connection.receive(Array(framer.buffer[range]))
            case .oversized:
                if !connection.receivedOversizedFrame() { return }
            }
            if connection.hasOverflowed { return }
        }
    }
}

func closeCustomConnection(_ connection: Connection, queue: OutboundQueue) async {
    await connection.close(graceSeconds: 2)
    queue.close()
}
```

Создайте отдельный `LineFramer(maxFrameBytes:initialCapacity:)` для каждого входного потока с разделением по строкам. После каждого добавления вычитайте `next()` и сохраняйте неполный кадр между чтениями. Обрабатывайте `receivedOversizedFrame()` и закрывайте переполненное соединение. Передавайте кадры в соединение без разделителей. Для другого формата кадрирования подавайте готовые сообщения непосредственно в `receive`.

## Кадры JSON-RPC

`Frame` собирает полные сообщения JSON-RPC для адаптера или тестового клиента. `IncomingMessage.classify` определяет тип разобранного конверта. Сохраняйте целый или строковый `RequestID` для корреляции ответа. `InvalidMessage` описывает ошибку конверта и признаки уведомления, ответа или неоднозначного сообщения. При обычной работе `Server` и `Client` сами выполняют кадрирование и корреляцию.

```swift
import Limb

func sampleFrames() throws -> [[UInt8]] {
    let id = RequestID("guide-1")
    let request = Frame.request(id: id, method: "example/status")
    let incoming = try IncomingMessage.classify(JSON.parse(request))
    guard case .request(let receivedID, _, _) = incoming, receivedID == id else {
        throw MCPError.invalidRequest("Expected the status request.")
    }

    let result = Frame.result(id: id) { writer in
        let payload: JSONObject = ["status": "ready"]
        writer.write(payload)
    }
    let error = Frame.error(id: id, .methodNotFound("example/unknown"))
    let notification = Frame.notification(method: "notifications/tools/list_changed")
    return [request, result, error, notification]
}
```
