# Быстрый старт

[English](quick-start.md) · **Русский** · [README проекта](../README.ru.md) · [Документация](README.ru.md)

Соберите MCP-сервер на Limb 0.1.1 и вызовите инструмент `echo` по stdio. Для примера нужны Swift 6.2 или новее, macOS 15 или новее и MCP-клиент с разделом `mcpServers` в настройках.

## Подключите Limb

Создайте папку `EchoServer` и сохраните в ней файл `Package.swift`.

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

## Соберите сервер

В папке с `Package.swift` создайте файл `Sources/EchoServer/EchoServer.swift`.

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

Выполните команды в папке `EchoServer`. Вторая команда покажет каталог с исполняемым файлом `EchoServer`.

```sh
swift build
swift build --show-bin-path
```

## Вызовите инструмент

В настройках MCP-клиента добавьте запись `echo` в раздел `mcpServers`. В поле `command` укажите полный путь к собранному `EchoServer`. [Настройка Claude Desktop](https://modelcontextprotocol.io/docs/develop/build-server#testing-your-server-with-claude-for-desktop)

```json
{
  "mcpServers": {
    "echo": {
      "command": "/absolute/path/to/EchoServer"
    }
  }
}
```

После подключения вызовите инструмент `echo` с аргументами `{"text": "Привет"}`. Сервер вернёт `Привет`.

[Подключение по stdio из Swift](transports.ru.md#stdio) · [Пример сервера Streamable HTTP](../Examples/LimbHTTPServerExample/main.swift)
