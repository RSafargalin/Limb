# Схемы, JSON и тестирование

[English](schema-and-testing.md) · **Русский** · [Оглавление](README.ru.md)

## Swift-типы с @Schema

`@Schema` поддерживает структуры и перечисления со строковыми raw values. Типы `String`, `Bool`, `Int`, `Int64`, `Double`, `JSONValue`, массивы, optional и словари со строковыми ключами уже работают со схемами. Используйте их в полях и результатах инструментов. Комментарии свойств становятся описаниями. Опциональные свойства и свойства со значением по умолчанию можно опустить. Пропуск позволяет применить default Swift. Явный JSON null интерпретируется согласно объявленному типу.


```swift
import Limb

@Schema
enum DistanceUnit: String {
    case kilometers
    case miles
}

@Schema
struct Route {
    /// Human-readable destination.
    let destination: String
    let unit: DistanceUnit = .kilometers
    let stops: [String]
    let notes: String?
}

func decodeRoute(_ text: String) throws -> Route {
    let value = try JSON.parse(text)
    let schema = try JSONSchema(.object(Route.jsonSchema))
    if let violation = schema.validate(value) { throw violation }
    let route = try Route(json: value)
    print(try route.jsonValue(maxDepth: 16))
    return route
}
```

`T.jsonSchema` возвращает полный документ, `T(json:)` декодирует значение. `jsonValue(maxDepth:)` ограничивает глубину массивов и объектов. Собственная реализация `SchemaRepresentable` предоставляет `jsonSchema(in:)`, `init(json:)` и `jsonValue`. Для вложенных типов используйте тот же `SchemaBuilder`. `named` и `finish` собирают повторно используемые определения и ссылки.

## Ручная JSON Schema

Скомпилируйте схему один раз, затем вызывайте `validate`. Метод возвращает `nil` при совпадении или `SchemaViolation` с путём и причиной. Диалект по умолчанию — 2020-12. Для draft-07 укажите `"$schema"`. Например, 2020-12 использует `prefixItems` и `dependentRequired`, а draft-07 поддерживает массив схем в `items` и `dependencies`. `format` сохраняется как аннотация. Неподдерживаемое проверочное ключевое слово или шаблон приводит к ошибке компиляции схемы. Ошибка компиляции схемы, отказ при проверке значения и ошибка инструмента имеют разные исходы.


```swift
import Limb

func compileCatalogSchema() throws -> JSONSchema {
    let documents: [String: JSONValue] = [
        "https://example.com/schemas/city.json": [
            "$id": "https://example.com/schemas/city.json",
            "type": "string", "minLength": 1, "maxLength": 80,
            "pattern": "^[A-Za-z ]+$",
        ],
    ]
    let arguments: JSONValue = [
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "type": "object",
        "properties": ["city": ["$ref": "https://example.com/schemas/city.json"]],
        "required": ["city"],
        "additionalProperties": false,
    ]
    var limits = JSONSchema.Limits()
    limits.maxSubschemas = 2_000
    let schema = try JSONSchema(arguments, registeredSchemas: documents, limits: limits)
    if let violation = schema.validate(["city": "Paris"]) { throw violation }
    return schema
}
```

Зарегистрируйте документы, на которые ссылается схема, под их абсолютными URI. Ссылки разрешаются в памяти. Для схем инструментов, передаваемых в `Server.register`, укажите тот же словарь в `ServerConfiguration.schemaResources`. [Лимиты компиляции и проверки](configuration.ru.md#jsonschemalimits)

## JSON-значения и кодеки

`JSONObject.required` декодирует обязательное поле, `optional` обрабатывает отсутствующее поле или null. Объекты и массивы можно собирать литералами `JSONValue`, а результат в UTF-8 — с помощью `JSONWriter`. `JSONNumber.description` даёт десятичное представление. `doubleValue` возвращает приближение в двоичном формате. Для двоичных ресурсов и блоков содержимого можно использовать обычный или URL-safe `Base64`.


```swift
import Limb

func jsonExample() throws -> [UInt8] {
    let value = try JSON.parse(
        #"{"id":9007199254740993,"notes":null,"items":["Paris","Rome"]}"#,
        options: .init(maxDepth: 16, maxNodes: 500, rejectDuplicateKeys: true)
    )
    let object = try JSONObject(json: value)
    guard let id = object["id"]?.numberValue else {
        throw JSONDecodingError("expected a number", path: ["id"])
    }
    let notes: String? = try object.optional("notes")
    let items: [String] = try object.required("items")
    print(id.description, id.doubleValue as Any, notes as Any)

    var writer = JSONWriter(capacity: 128)
    writer.beginObject()
    writer.field("id", id)
    writer.field("items", items)
    writer.field("notes", notes)
    writer.endObject()
    return writer.bytes
}

func binaryText(_ bytes: [UInt8]) -> String {
    let token = Base64.encode(bytes, urlSafe: true)
    assert(Base64.decode(token) == bytes)
    return token
}
```

По умолчанию сборка использует кодек Limb. Включите trait `FoundationJSON` в зависимости SwiftPM, чтобы выбрать Foundation для публичного JSON-парсера и кодирования строк. `JSON.codec` показывает активный кодек. Парсер Foundation принимает некоторые отклонения от строгого JSON, включая повторяющиеся ключи и завершающие запятые. Обмен по протоколу может использовать более строгий разбор там, где он требуется.


```swift
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "CodecExample",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/RSafargalin/Limb.git", exact: "0.1.1", traits: ["FoundationJSON"]),
    ],
    targets: [
        .executableTarget(name: "CodecExample", dependencies: [.product(name: "Limb", package: "Limb")]),
    ]
)
```

## LimbTesting

Добавьте `.product(name: "LimbTesting", package: "Limb")` в тестовую цель. `TestClient` проверяет сервер в памяти. При `modern: true` он добавляет метаданные запросов и опциональные `capabilities`. Для legacy-профиля используйте `initialize(version:capabilities:)`. `request` объединяет `post` и `response(to:timeout:)`. При отправке можно задать `id` или `meta`, через `next(timeout:)` получить следующий кадр, через `received` прочитать сохранённые сообщения и через `isSilent(for:)` проверить отсутствие вывода. `send` отправляет сырые данные, `notify` отправляет уведомление JSON-RPC. Завершите тестовую сессию через `close(graceSeconds:)`.


```swift
import Limb
import LimbTesting
import Testing

@Test func echoReturnsWhatWasSent() async throws {
    let server = Server(name: "test-echo", version: "1")
    try server.register(tool: .init(name: "echo", inputSchema: [
        "type": "object",
        "properties": ["text": ["type": "string"]],
        "required": ["text"],
    ])) { arguments, _ in
        .text(try arguments.required("text"))
    }

    let peer = TestClient(server)
    do {
        let id = peer.post("tools/call", ["name": "echo", "arguments": ["text": "Hello"]])
        let message = try await peer.response(to: id, timeout: .seconds(2))
        let text = message["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue
        #expect(text == "Hello")
        #expect(peer.received.isEmpty)
        peer.clearReceived()
    } catch {
        await peer.close()
        throw error
    }
    await peer.close()
}

@Test func aLegacyPeerCanListTools() async throws {
    let server = Server(name: "legacy", version: "1")
    try server.register(tool: .init(name: "ping-catalog")) { _, _ in .text("Ready") }
    let peer = TestClient(server, modern: false)
    do {
        let setup = try await peer.initialize(version: .v2025_11_25, capabilities: [:])
        #expect(setup["result"]?["protocolVersion"]?.stringValue == "2025-11-25")
        let list = try await peer.request("tools/list")
        let names = list["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue }
        #expect(names == ["ping-catalog"])
        #expect(await peer.isSilent(for: .milliseconds(30)))
    } catch {
        await peer.close(graceSeconds: 0)
        throw error
    }
    await peer.close(graceSeconds: 0)
}
```

Добавьте транспортные проверки для сценариев, которые зависят от pipe, сокетов, реального противодавления или переподключения.
