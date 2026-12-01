<h1 align="center">
  <img alt="Limb" src="./assets/limb-logo-black-1200.png#gh-light-mode-only" width="360">
  <img alt="Limb" src="./assets/limb-logo-white-1200.png#gh-dark-mode-only" width="360">
</h1>

[English](README.md) · **Русский**

[![Релиз](https://img.shields.io/github/v/release/RSafargalin/Limb)](https://github.com/RSafargalin/Limb/releases)
[![Версии Swift](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FRSafargalin%2FLimb%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/RSafargalin/Limb)
[![Платформы](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FRSafargalin%2FLimb%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/RSafargalin/Limb)

**Limb — Swift SDK для разработки MCP-серверов и клиентов.**

[Быстрый старт](docs/quick-start.ru.md) · [Документация](docs/README.ru.md) · [План релизов](#план-релизов)

## Почему Limb

Limb — высокоуровневый декларативный Swift-фреймворк для MCP.

| Направление | Limb 0.1.1 | Официальный Swift SDK 0.12.1 |
| --- | --- | --- |
| **Инструменты** | Макросы `@Tool` и `@Schema` автоматически создают JSON Schema. Limb проверяет по ней аргументы. Схему также можно задать вручную. | Разработчик сам описывает JSON Schema и проверяет аргументы. |
| **stdio** | MCP-сервер и клиент. Клиент доступен на macOS. Он сам запускает MCP-сервер при подключении и останавливает его при закрытии. | MCP-сервер и клиент. За запуск и остановку MCP-сервера отвечает приложение. |
| **Streamable HTTP** | MCP-сервер и клиент. Для локального запуска сервера не нужен отдельный веб-сервер. | MCP-сервер и клиент. Сервер можно встроить в веб-приложение. |
| **Авторизация** | Встроенный OAuth для клиента. Приложение решает, когда получить токен и повторить запрос. На сервере можно проверять токены и задавать правила доступа к операциям MCP. | Встроенный OAuth для клиента. После настройки SDK сам получает токен и повторяет запрос. На сервере можно настроить проверку токенов. |
| **Тестирование** | Модуль `LimbTesting` с готовым `TestClient` для in-memory тестирования MCP-сервера. | In-memory тестирование MCP-сервера со стандартным клиентом и `InMemoryTransport`. |
| **Модульность** | `Limb` — основной модуль. HTTP-клиент (`LimbHTTPClient`), HTTP-сервер (`LimbHTTPServer`) и модуль для тестов (`LimbTesting`) подключаются отдельно. | Клиент, сервер и транспорты входят в один модуль `MCP`. |

[Макрос @Tool](docs/server.ru.md#инструменты-через-макрос) · [Макрос @Schema](docs/schema-and-testing.ru.md#swift-типы-с-schema) · [Тестирование](docs/schema-and-testing.ru.md#limbtesting) · [OAuth в Limb](docs/authorization.ru.md#адаптеры-встроенного-oauth)

[Транспорты Limb](docs/transports.ru.md) · [Транспорты Swift SDK 0.12.1](https://github.com/modelcontextprotocol/swift-sdk/blob/0.12.1/README.md#transports)

<details>
<summary>Один инструмент на обоих SDK</summary>

Инструмент `greet` принимает `{"person": {"name": "Ada"}}` и возвращает `Hello, Ada!`.

**Limb**

```swift
import Limb

@Schema
struct Person {
    let name: String
}

/// Greets a person.
@Tool("greet")
struct Greet {
    func call(person: Person) -> String {
        "Hello, \(person.name)!"
    }
}

func makeServer() throws -> Server {
    try Server(name: "greeter", version: "1.0.0") {
        Greet()
    }
}
```

**Официальный Swift SDK 0.12.1**

```swift
import MCP

func makeServer() async -> Server {
    let server = Server(
        name: "greeter", version: "1.0.0",
        capabilities: .init(tools: .init())
    )

    await server.withMethodHandler(ListTools.self) { _ in
        .init(tools: [
            Tool(
                name: "greet",
                description: "Greets a person.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "person": [
                            "type": "object",
                            "properties": ["name": ["type": "string"]],
                            "required": ["name"],
                        ],
                    ],
                    "required": ["person"],
                ]
            ),
        ])
    }

    await server.withMethodHandler(CallTool.self) { params in
        guard params.name == "greet" else {
            throw MCPError.invalidParams("Unknown tool: \(params.name)")
        }
        guard let name = params.arguments?["person"]?.objectValue?["name"]?.stringValue else {
            throw MCPError.invalidParams("Expected person.name to be a string")
        }

        return .init(content: [.text(text: "Hello, \(name)!", annotations: nil, _meta: nil)], isError: false)
    }

    return server
}
```

</details>

## Требования SDK

- Swift 6.2 или новее.
- macOS 15+, iOS 18+, iPadOS 18+, tvOS 18+ или visionOS 2+.
- Клиент stdio доступен на macOS.

Для watchOS 11+ доступна сборка JSON и MCP в памяти. Сетевые ограничения Apple Watch исключают полную поддержку HTTP-транспорта. [Документация Apple о сети на watchOS](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)

## Поддержка MCP

- **Modern** — `2026-07-28`.
- **Legacy** — `2025-11-25`, `2025-06-18` и `2025-03-26`.

Сервер и клиент Limb поддерживают все четыре ревизии по stdio и Streamable HTTP. [Возможности по ревизиям](docs/transports.ru.md#ревизии-mcp)

### MCP Conformance

Для Limb `0.1.0` проверили сервер и клиент Streamable HTTP на ревизиях `2026-07-28` и `2025-11-25`. Среди сценариев — вызовы инструментов, ресурсы, промпты, SSE и авторизация.

Подтвердили результаты всех **234 запусков обязательных сценариев** с обоими JSON-кодеками. Для 198 запусков хватило отчёта MCP Conformance, для остальных 36 понадобились дополнительные проверки. Повторный прогон дал тот же результат. [Набор тестов MCP Conformance](https://github.com/modelcontextprotocol/conformance)

## План релизов

| Версия | Что планируется |
| --- | --- |
| **0.2.0** | Доработка отмены запросов и восстановления соединений. Воспроизводимые проверки релиза. |
| **0.3.0** | HTTP-адаптер для веб-сервисов на Swift и пример запуска MCP-сервера по HTTPS. |
| **0.4.0** | Клиент сможет использовать ваш транспорт и подключаться к серверу в одном процессе. |

[Задачи по релизам в GitHub Project](https://github.com/users/RSafargalin/projects/1)

## Документация

[Руководство по Limb](docs/README.ru.md) · [Ревизии MCP](docs/transports.ru.md#ревизии-mcp) · [Справочник параметров](docs/configuration.ru.md)

[Как помочь проекту](CONTRIBUTING.md) · [Лицензия Apache 2.0](LICENSE)
