<h1 align="center">
  <img alt="Limb" src="./assets/limb-logo-black-1200.png#gh-light-mode-only" width="360">
  <img alt="Limb" src="./assets/limb-logo-white-1200.png#gh-dark-mode-only" width="360">
</h1>

[English](README.md) · **Русский**

Limb — Swift-пакет для создания серверов и клиентов [Model Context Protocol](https://modelcontextprotocol.io/).
Сервер и клиент поддерживают обмен через стандартный ввод и вывод (stdio) и Streamable HTTP. Клиент stdio доступен на macOS.

## Возможности

- Регистрация инструментов, ресурсов, шаблонов URI и промптов.
- Описание инструментов через `@Tool` или вручную через `ToolDefinition`.
- Генерация JSON Schema из Swift-типов с `@Schema` и проверка аргументов перед вызовом обработчика.
- Вызов инструментов, чтение ресурсов, получение промптов и вариантов автодополнения из Swift-клиента.
- Подписки, уведомления, прогресс и отмена в пределах возможностей используемой ревизии MCP.
- Вызовы сервера в памяти через `LimbTesting` для тестов вашего приложения.

| Транспорт | Ревизии MCP |
| --- | --- |
| stdio | `2026-07-28`, `2025-11-25`, `2025-06-18`, `2025-03-26` |
| Streamable HTTP | `2026-07-28`, `2025-11-25`, `2025-06-18`, `2025-03-26` |

В руководстве есть примеры для каждой возможности и справочник параметров. [Документация Limb 0.1.1](docs/README.ru.md)

- [Сервер и каталоги](docs/server.ru.md) · [Клиентские операции и ввод](docs/client.ru.md)
- [Транспорты и SSE](docs/transports.ru.md) · [OAuth и авторизация сервера](docs/authorization.ru.md)
- [Схемы и тестирование](docs/schema-and-testing.ru.md) · [Параметры по умолчанию](docs/configuration.ru.md)

## Требования

Локальный пример ниже рассчитан на macOS 15 или новее. Для сборки нужен Swift 6.2 или новее.

## Установка

Добавьте Limb в зависимости вашего пакета и подключите продукт `Limb` к нужной цели.
Ниже целиком манифест `Package.swift` для примера `EchoServer`.

```swift
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "EchoServer",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/RSafargalin/Limb.git", exact: "0.1.1"),
    ],
    targets: [
        .executableTarget(
            name: "EchoServer",
            dependencies: [.product(name: "Limb", package: "Limb")]
        ),
    ]
)
```

## Пример stdio-сервера

В каталоге с `Package.swift` создайте файл `Sources/EchoServer/EchoServer.swift`.

```swift
import Limb

/// Возвращает переданный текст.
@Tool(readOnly: true)
struct Echo {
    func call(text: String) -> String {
        text
    }
}

@main
struct EchoServer {
    static func main() async throws {
        let server = try Server(name: "echo-server", version: "1.0.0") {
            Echo()
        }
        await server.run()
    }
}
```

Из каталога пакета выполните `swift build`. Команда `swift build --show-bin-path`
выведет путь к каталогу, в котором находится бинарник `EchoServer`.

Для MCP-клиента, который использует конфигурацию `mcpServers`, добавьте запись
и подставьте абсолютный путь к бинарнику.

```json
{
  "mcpServers": {
    "echo": {
      "command": "/absolute/path/to/EchoServer"
    }
  }
}
```

После подключения вызовите инструмент `echo` с аргументом `{"text":"Привет"}`.
Сервер вернёт переданный текст.

В Swift-клиенте на macOS откройте тот же сервер по абсолютному пути к бинарнику.
Этот код можно вызвать из асинхронной функции в отдельной цели, которая подключает `Limb`.

```swift
import Limb

func runEcho(executable: String) async throws {
    let client = try await Client.connect(stdio: StdioServer(executable: executable))
    do {
        let result = try await client.callTool("echo", arguments: ["text": "Привет"])
        print(result.value.content)
    } catch {
        await client.close()
        throw error
    }
    await client.close()
}
```

## Streamable HTTP

Для Streamable HTTP добавьте `LimbHTTPClient` или `LimbHTTPServer` в зависимости соответствующей цели.

Пример HTTP-сервера входит в репозиторий. Запустите его из каталога Limb.

```sh
swift run LimbHTTPServerExample
```

Сервер слушает `127.0.0.1`, выбирает свободный порт и выводит URL вида `http://127.0.0.1:<port>/mcp`. Для остановки закройте стандартный ввод нажатием Ctrl-D. [Исходный код примера HTTP-сервера](Examples/LimbHTTPServerExample/main.swift)

Добавьте `.product(name: "Limb", package: "Limb")` и `.product(name: "LimbHTTPClient", package: "Limb")` в зависимости исполняемой цели клиента. Передайте URL, выведенный сервером, первым аргументом программы.

```swift
import Foundation
import Limb
import LimbHTTPClient

@main
struct EchoClient {
    static func main() async throws {
        guard CommandLine.arguments.count == 2,
              let url = URL(string: CommandLine.arguments[1]) else {
            print("Usage: EchoClient <server-url>")
            return
        }
        let client = try await Client.connect(http: HTTPServerEndpoint(url))
        do {
            let result = try await client.callTool("echo", arguments: ["text": "Привет"])
            print(result.value.content)
        } catch {
            await client.close()
            throw error
        }
        await client.close()
    }
}
```

По умолчанию клиент использует `2026-07-28`. Для старого сервера задайте, например, `HTTPClientOptions(legacyVersion: .v2025_11_25)` в аргументе `options` метода `connect`. Автоматический переход к старому протоколу после отклонения discovery включается явно через `negotiateLegacy`.

`HTTPServer` слушает IPv4 loopback. Настройка `allowedOrigins` управляет разрешёнными значениями заголовка `Origin`. Потоки legacy SSE и воспроизведение событий включаются отдельными настройками `HTTPServerConfiguration`. Воспроизведение ограничено по объёму и времени. События хранятся в памяти. Клиент может возобновлять поддерживаемые legacy SSE-потоки при наличии идентификаторов событий.

### Авторизация

HTTP-клиент принимает фиксированный bearer-токен через HTTPS или HTTP на числовом loopback-адресе. Для встроенного OAuth подключите `HTTPAuthorizationCoordinator` через `HTTPClientOptions` с профилем нужной ревизии MCP. Приложение подключает браузер, выбирает доверенный сервер авторизации и настраивает проверку субъекта. Координатор хранит учётные данные в памяти. На стороне сервера приложение настраивает проверку токенов и политику доступа.

Поиск метаданных следует правилам выбранного профиля. На MCP `2025-11-25` и `2026-07-28` метод `performWithOAuthScopeStepUp` позволяет явно включить повтор операции после запроса дополнительных прав. Используйте его для операций, которые допускают повтор.

## Вклад в проект

Сборка из исходников, оформление баг-репортов и порядок подачи изменений описаны
в [CONTRIBUTING.md](CONTRIBUTING.md).

## Лицензия

Limb распространяется по лицензии [Apache License 2.0](LICENSE).
