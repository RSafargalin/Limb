# Справочник параметров

[English](configuration.md) · **Русский** · [Оглавление](README.ru.md)

Параметры Limb 0.1.1. КиБ и МиБ используют степени 1024. Настройте объекты перед созданием сервера или подключением клиента.

## ServerConfiguration

Настройте параметры до создания сервера. В именованном инициализаторе можно также использовать замыкание `configure:`. Отрицательный TTL становится нулём для запроса свежих данных. `CachePolicy` принимает `.public` или `.private`.

| Параметр | По умолчанию | Назначение |
| --- | --- | --- |
| `info` | обязателен | Данные Implementation |
| `instructions` | nil | Инструкции при согласовании или discovery |
| `supportedVersions` | ProtocolVersion.all | Разрешённые ревизии MCP |
| `budgets` | .local | Лимиты ядра |
| `execution` | .concurrent | .serial запускает один обработчик за раз |
| `listCache` | 0 ms, .public | Свежесть discovery и списков каталогов |
| `resourceCache` | 0 ms, .private | Свежесть чтения ресурса по умолчанию |
| `pageSize` | nil | Элементов на страницу. При nil страница одна, значения ниже единицы становятся единицей |
| `parseOptions` | JSONParseOptions() | Лимиты входящего JSON |
| `schemaResources` | [:] | Документы схем по абсолютному URI |
| `maxToolOutputDepth` | 128 | Глубина массивов и объектов в типизированном результате |
| `requestStateLifetimeSeconds` | 900 с | Срок действия запечатанного modern-состояния |
| `maxRequestStateBytes` | 1 МиБ | Максимальный размер состояния до запечатывания |
| `requestStateSealer` | nil | Ключ процесса или переданный sealer |
| `clientRequestTimeoutSeconds` | 900 с | Дедлайн обратного legacy-запроса |
| `shutdownGraceSeconds` | 5 с | Время завершения активных запросов после EOF в stdio |
| `outputDrainSeconds` | 5 с | Интервал без прогресса записи при освобождении вывода stdio |
| `diagnostics` | standardErrorDiagnostics | Sendable-обработчик диагностики |

Передайте не менее 32 байт на ключ из хранилища приложения. `keyID` выбирает текущий ключ, `previous` позволяет открыть состояния при ротации. Для одного процесса оставьте `requestStateSealer` пустым или задайте `AEADRequestStateSealer.ephemeral()`. Собственный `RequestStateSealer` реализует `seal` и `open`. Неположительные таймауты legacy-ввода отключают отправку, а неположительные интервалы grace или drain сразу прекращают ожидание.

```swift
import Limb

func configuredServer(key: [UInt8], oldKey: [UInt8]) -> Server {
    var options = ServerConfiguration(info: .init(
        name: "catalog", title: "City Catalog", version: "1.0.0",
        description: "A local city catalog", websiteURL: "https://example.com/catalog",
        icons: [.init(src: "https://example.com/catalog.png", sizes: ["64x64"], theme: .light)]
    ))
    options.instructions = "Read the catalog overview first."
    options.supportedVersions = [.v2026_07_28, .v2025_11_25]
    options.execution = .serial
    options.pageSize = 20
    options.listCache = .init(ttlMilliseconds: 5_000, scope: .public)
    options.resourceCache = .init(ttlMilliseconds: 2_000, scope: .private)
    options.parseOptions = .init(maxDepth: 48, maxNodes: 20_000)
    options.schemaResources = [
        "https://example.com/schemas/city.json": ["type": "string", "minLength": 1],
    ]
    options.maxToolOutputDepth = 32
    options.requestStateLifetimeSeconds = 300
    options.maxRequestStateBytes = 64 * 1024
    options.requestStateSealer = AEADRequestStateSealer(
        key: key, keyID: "current", previous: ["previous": oldKey]
    )
    options.clientRequestTimeoutSeconds = 120
    options.shutdownGraceSeconds = 3
    options.outputDrainSeconds = 2
    options.diagnostics = { ServerConfiguration.standardErrorDiagnostics("[catalog] " + $0) }

    options.budgets = ServerBudgets(
        maxConcurrentHandlers: 16, maxQueuedRequests: 64, maxQueuedBytes: 8 * 1024 * 1024,
        maxFrameBytes: 2 * 1024 * 1024, maxResponseBytes: 4 * 1024 * 1024, maxBatchItems: 16,
        maxOutboundBytes: 8 * 1024 * 1024, maxSubscriptions: 8,
        maxSubscribedResources: 256, maxSubscribedResourceBytes: 64 * 1024,
        maxInputResponses: 16, maxRequestIDBytes: 1024
    )
    return Server(configuration: options)
}
```


## ServerBudgets

Значения показаны для `.local` / `.network`. Выберите профиль, затем измените нужные свойства. Отрицательные значения становятся нулём. Для concurrent-сервера эффективный лимит обработчиков не меньше единицы.

| Параметр | По умолчанию | Назначение |
| --- | --- | --- |
| `maxConcurrentHandlers` | 32 / 64 | Активные обработчики |
| `maxQueuedRequests` | 64 / 256 | Количество ожидающих запросов |
| `maxQueuedBytes` | 64 / 128 МиБ | Байты ожидающих запросов |
| `maxFrameBytes` | 16 / 4 МиБ | Максимальный входящий кадр |
| `maxResponseBytes` | 16 / 16 МиБ | Максимальный ответ или подтверждение |
| `maxBatchItems` | 64 / 32 | Элементы на пакет мартовской ревизии |
| `maxOutboundBytes` | 64 / 32 МиБ | Выходная очередь и отдельный бюджет пакетных ответов |
| `maxSubscriptions` | 16 / 16 | Потоки modern-подписок на соединение |
| `maxSubscribedResources` | 10,000 / 10,000 | Число URI в подписках |
| `maxSubscribedResourceBytes` | 1 / 1 МиБ | Суммарный размер URI в подписках |
| `maxInputResponses` | 64 / 64 | Элементы modern inputResponses |
| `maxRequestIDBytes` | 8 / 8 КиБ | Байты закодированного ID без кавычек строки |


## HTTPServerConfiguration

Передайте параметры в `HTTPServer(server:configuration:)`. `start(port:)` по умолчанию получает ноль и выбирает свободный порт. [Примеры](transports.ru.md#http)

| Параметр | По умолчанию | Назначение |
| --- | --- | --- |
| `path` | /mcp | Точный путь MCP |
| `allowedOrigins` | [] | Точные разрешённые значения Origin |
| `limits` | HTTPServerLimits() | Ёмкость, таймауты и воспроизведение |
| `authorization` | nil | Проверяющий токены и политика авторизации |
| `enableLegacyPostSSE` | false | Legacy SSE конкретного запроса |
| `enableLegacyBackgroundSSE` | false | Отдельный legacy GET-поток |
| `enableLegacyReplay` | false | ID событий и ограниченное воспроизведение в памяти |


## HTTPServerLimits

Лимиты трафика, количества и времени должны быть положительными. При включённом воспроизведении бюджет слушателя должен быть не меньше бюджета сессии, а бюджет сессии — не меньше бюджета потока. Лимит курсора должен вмещать ID события Limb.

В `maxLegacyReplayBytesPerStream` заложите максимальную допустимую запись SSE и накладные расходы на её хранение. Limb учитывает HTTP-кадрирование, служебные данные потока, механизма записи и журнала, а также округление размера выделяемой памяти на платформе. Максимальная запись ограничена размером события и лимитами очередей потока и слушателя. Бюджета, равного размеру записи, может не хватить. Возьмите бюджеты воспроизведения по умолчанию за отправную точку и проверяйте свои лимиты, создавая `HTTPServer` с включённым воспроизведением на целевой платформе. Если лимиты не проходят проверку, инициализатор выбрасывает `HTTPServerFailure.invalidConfiguration`.

| Параметр | По умолчанию | Назначение |
| --- | --- | --- |
| `maxConnections` | 128 | TCP-соединения |
| `maxActiveRequests` | 64 | Принятые HTTP-запросы |
| `maxHeaderBytes` | 16 КиБ | Байты заголовочной части |
| `maxHeaderCount` | 100 | Число заголовков на запрос |
| `maxBodyBytes` | 1 МиБ | Байты тела на запрос |
| `maxBufferedBodyBytes` | 8 МиБ | Байты буферов тел на слушатель |
| `headerReadTimeout` | 10 с | Время чтения заголовочной части |
| `bodyReadTimeout` | 30 с | Время чтения тела |
| `responseWriteTimeout` | 30 с | Время записи ответа |
| `requestTimeout` | 60 с | Бюджет выполнения запроса |
| `shutdownTimeout` | 5 с | Бюджет завершения слушателя |
| `maxSSEEventBytes` | 1 МиБ | Полное SSE-событие с кадрированием |
| `maxQueuedSSEBytes` | 2 МиБ | Байты SSE в очереди на поток |
| `maxBufferedSSEBytes` | 8 МиБ | Байты SSE в очереди на слушатель |
| `maxSubscriptions` | 32 | Общий лимит modern-подписок и legacy GET-потоков |
| `subscriptionLifetime` | 300 с | Срок modern-подписки или legacy GET-потока |
| `maxLegacySessions` | 64 | Предварительные и активные legacy-сессии |
| `legacySessionIdleTimeout` | 300 с | Пауза между принятыми legacy-обменами |
| `maxLegacyRequestIDsPerSession` | 4,096 | Удерживаемые уникальные ID на сессию |
| `maxBufferedLegacyRequestIDBytes` | 1 МиБ | Байты удерживаемых legacy ID на слушатель |
| `maxLegacyReplayStreams` | 128 | Активные и сохранённые потоки воспроизведения на слушатель |
| `maxLegacyReplayStreamsPerSession` | 32 | Активные и сохранённые потоки воспроизведения на сессию |
| `maxLegacyReplayFramesPerStream` | 256 | Сохранённые кадры на поток |
| `maxLegacyReplayBytesPerStream` | 2 МиБ | Байты воспроизведения на поток |
| `maxLegacyReplayBytesPerSession` | 4 МиБ | Байты воспроизведения на сессию |
| `maxBufferedLegacyReplayBytes` | 16 МиБ | Воспроизведение и удерживаемый вывод на слушатель |
| `legacyReplayRetention` | 60 с | Окно возобновления после завершения |
| `maxLegacyEventIDBytes` | 256 | Максимальный размер ID события в байтах |

```swift
import LimbHTTPServer

func limitedHTTP() -> HTTPServerConfiguration {
    var limits = HTTPServerLimits(
        maxConnections: 50, maxActiveRequests: 20, maxHeaderBytes: 16 * 1024, maxHeaderCount: 64,
        maxBodyBytes: 512 * 1024, maxBufferedBodyBytes: 4 * 1024 * 1024,
        headerReadTimeout: .seconds(5), bodyReadTimeout: .seconds(12),
        responseWriteTimeout: .seconds(15), requestTimeout: .seconds(25), shutdownTimeout: .seconds(5),
        maxSSEEventBytes: 512 * 1024, maxQueuedSSEBytes: 1024 * 1024,
        maxBufferedSSEBytes: 4 * 1024 * 1024, maxSubscriptions: 16,
        subscriptionLifetime: .seconds(120), maxLegacySessions: 32,
        legacySessionIdleTimeout: .seconds(120), maxLegacyRequestIDsPerSession: 2048,
        maxBufferedLegacyRequestIDBytes: 512 * 1024
    )
    limits.legacyReplayRetention = .seconds(30)
    limits.maxLegacyReplayStreams = 64
    limits.maxLegacyReplayStreamsPerSession = 8
    limits.maxLegacyReplayFramesPerStream = 128
    limits.maxLegacyReplayBytesPerStream = 2 * 1024 * 1024
    limits.maxLegacyReplayBytesPerSession = 4 * 1024 * 1024
    limits.maxBufferedLegacyReplayBytes = 16 * 1024 * 1024
    limits.maxLegacyEventIDBytes = 256
    var options = HTTPServerConfiguration(
        path: "/catalog", allowedOrigins: ["https://app.example.com"],
        limits: limits, enableLegacyPostSSE: true
    )
    options.enableLegacyBackgroundSSE = true
    options.enableLegacyReplay = true
    return options
}
```


## StdioServer

Передайте `StdioServer` в `Client.connect(stdio:options:)` на macOS. Серверный `StdioTransport()` использует stdin, stdout и защиту stdout. Для своих дескрипторов задайте `input`, `output` и `protectsStandardOutput`. [Примеры](transports.ru.md#stdio)

| Параметр | По умолчанию | Назначение |
| --- | --- | --- |
| `executable` | обязателен | Абсолютный путь к исполняемому файлу |
| `arguments` | [] | Аргументы процесса |
| `workingDirectory` | nil | Рабочий каталог приложения |
| `environment` | nil | Наследует окружение или заменяет его переданным словарём |


## StdioClientOptions

[Пример запуска и восстановления](transports.ru.md#stdio).

`timeout` и `legacyInputTimeout` должны быть больше нуля и не превышать `Int32.max` секунд. `discoveryTimeout`, `maxFrameBytes` и `maxPending` должны быть положительными. При включённом восстановлении задайте `backoff` от нуля до `Int32.max` секунд включительно. Если передаёте `inputHandlers`, оба его лимита ввода должны быть положительными. Заполните `clientInfo.name` и `clientInfo.version`. При явном выборе ревизии укажите поддерживаемую legacy-ревизию. Недопустимые значения приводят к ошибке `StdioNegotiationError.invalidConfiguration` до согласования.

| Параметр | По умолчанию | Назначение |
| --- | --- | --- |
| `clientInfo` | Limb 0.1.1 | Идентификатор и отображаемые данные клиента |
| `timeout` | 15 с | Бюджет запуска и согласования |
| `discoveryTimeout` | 5 с | Ожидание первого discovery без ответа |
| `maxFrameBytes` | 8 МиБ | Предел входящего и исходящего кадра |
| `maxPending` | 128 | Лимит ожидающей работы клиента |
| `inputHandlers` | nil | Обработчики ввода на стороне клиента |
| `legacyVersion` | nil | Точное legacy-рукопожатие |
| `legacyInputTimeout` | 60 с | Дедлайн входящего legacy-ввода |
| `recovery` | nil | Перезапуск через StdioRecoveryOptions(backoff:). Пауза по умолчанию 100 мс |


## HTTPClientOptions

Передайте `HTTPServerEndpoint(url)` в `Client.connect(http:options:)`. Выберите фиксированный bearer-токен или координатор. Для согласования используйте явную legacy-ревизию или переход с discovery. [Подключение](transports.ru.md#http) · [Авторизация](authorization.ru.md)

`timeout` должен быть больше нуля и не превышать `Int32.max` секунд. Укажите `maxPending` от 1 до `Int.max / 2` включительно и положительные значения для `maxFrameBytes` и `maxBufferedBytes`. Если передаёте `inputHandlers`, оба его лимита ввода должны быть положительными. Заполните `clientInfo.name` и `clientInfo.version`. Если задаёте `legacyVersion`, выберите поддерживаемую legacy-ревизию и оставьте `negotiateLegacy` выключенным. Недопустимые значения приводят к ошибке `HTTPClientConnectionError.invalidOptions` до согласования.

| Параметр | По умолчанию | Назначение |
| --- | --- | --- |
| `clientInfo` | Limb 0.1.1 | Идентификатор при согласовании и в метаданных |
| `timeout` | 15 с | Дедлайн discovery или legacy-рукопожатия |
| `maxPending` | 128 | Лимит ожидающей работы клиента |
| `maxFrameBytes` | 8 МиБ | Предел кадра и элемента ответа |
| `maxBufferedBytes` | 64 МиБ | Бюджет буферов HTTP-ответа |
| `inputHandlers` | nil | Обработчики запросов ввода |
| `bearerToken` | nil | Фиксированный токен для подключения |
| `authorizationCoordinator` | nil | Координатор endpoint, ресурса и локального аккаунта |
| `authorizationProfile` | nil | При наличии координатора используется его профиль. Требуется совпадение с ревизией |
| `legacyVersion` | nil | Точное legacy-рукопожатие |
| `negotiateLegacy` | false | Переход с modern discovery при применимом отказе |


## ClientRequestOptions

Передайте параметры в операцию каталога, инструмента, ресурса, промпта или автодополнения. [Дедлайн, прогресс и логирование](client.ru.md#дедлайны-прогресс-и-логирование)

| Параметр | По умолчанию | Назначение |
| --- | --- | --- |
| `timeout` | 60 с | Общий бюджет операции |
| `logLevel` | nil | Запрошенный уровень логов для modern-обмена |
| `onProgress` | nil | Sendable-обработчик прогресса |


## ClientInputHandlers

[Обработчики ввода приложения](client.ru.md#обработчики-ввода).

| Параметр | По умолчанию | Назначение |
| --- | --- | --- |
| `elicitForm` | nil | Запрашивает значения формы |
| `elicitURL` | nil | Запрашивает решение о взаимодействии по URL |
| `sample` | nil | Запрашивает результат у модели приложения |
| `roots` | nil | Предоставляет разрешённые приложением roots |
| `maxInputRounds` | 10 | Максимум раундов modern-продолжения |
| `maxInputsPerRound` | 16 | Максимум запросов ввода в одном modern-раунде |


## ClientSubscriptionFilter

`subscribe(filter:timeout:bufferSize:)` по умолчанию использует 15 секунд для открытия и буфер на 32 события. Legacy HTTP принимает 1–128 событий, как и сырой `backgroundEvents(bufferSize:)` со значением 32 по умолчанию. Потоки логов и завершений elicitation также используют 32 события. [Пример подписки](client.ru.md#подписки)

| Параметр | По умолчанию | Назначение |
| --- | --- | --- |
| `toolsListChanged` | false | Изменения каталога инструментов |
| `promptsListChanged` | false | Изменения каталога промптов |
| `resourcesListChanged` | false | Изменения каталога ресурсов |
| `resourceSubscriptions` | [] | Конкретные URI ресурсов для отслеживания |


## OAuthProviderSettings

Координатор принимает выбор издателя, браузер и политику субъекта. Собственный координатор принимает привязку, провайдер и таймаут. Серверная авторизация принимает ресурс, публикацию, проверяющий компонент, политику, число проверок и дедлайн. `ProtectedResourcePublication.challengeMetadataURL` по умолчанию равен `nil`. [Примеры режимов авторизации](authorization.ru.md)

| Параметр | По умолчанию | Назначение |
| --- | --- | --- |
| `endpoint` | обязателен | Фактический URL подключения MCP |
| `resourceIdentifier` | обязателен | Точный идентификатор OAuth-ресурса |
| `profile` | обязателен | Профиль MCP OAuth |
| `accountKey` | обязателен | Стабильный ключ аккаунта в приложении |
| `timeout` | 60 с | Бюджет OAuth-обмена |
| `maxConcurrentFlows` | 4 | Лимит операций от 1 до 32 |
| `clientMetadataDocument` | nil | Публичный документ метаданных с HTTPS client ID |


## JSONParseOptions

Передайте параметры в `JSON.parse` или `ServerConfiguration.parseOptions`. Публичный парсер с `FoundationJSON` может принять повторяющиеся ключи. [Пример JSON](schema-and-testing.ru.md#json-значения-и-кодеки)

| Параметр | По умолчанию | Назначение |
| --- | --- | --- |
| `maxDepth` | 128 | Глубина массивов и объектов, потолок 256 |
| `maxNodes` | 1,000,000 | JSON-значения во входном документе |
| `rejectDuplicateKeys` | true | Отклонять повторные ключи с парсером Limb |


## JSONSchema.Limits

Задавайте эти лимиты при компиляции отдельной `JSONSchema`. Регистрация инструментов использует штатные лимиты компилятора схем.

| Параметр | По умолчанию | Назначение |
| --- | --- | --- |
| `maxDepth` | 32 | Глубина схем с учётом ссылок |
| `maxSubschemas` | 10,000 | Скомпилированные подсхемы |
| `maxValidationRecursion` | 4,096 | Глубина вложенных шагов валидации |
| `maxEvaluations` | 10,000,000 | Вычисления и структурные сравнения на проверку |
| `maxPatternStates` | 10,000 | Число состояний на скомпилированный шаблон |
| `maxPatternSteps` | 100,000,000 | Шаги сопоставления на проверку |

```swift
import Limb

func boundedSchema(_ document: JSONValue) throws -> JSONSchema {
    var limits = JSONSchema.Limits()
    limits.maxDepth = 16
    limits.maxSubschemas = 2_000
    limits.maxValidationRecursion = 512
    limits.maxEvaluations = 200_000
    limits.maxPatternStates = 1_000
    limits.maxPatternSteps = 200_000
    return try JSONSchema(document, limits: limits)
}
```

## Остальные параметры

- Все аргументы `@Tool`, поля `ToolDefinition` и общие параметры ресурсов, промптов, подсказок, блоков и аннотаций показаны в [главе сервера](server.ru.md).
- `HTTPServer.start(port:)` выбирает порт, `StdioTransport(input:output:)` задаёт дескрипторы. Для своего транспорта `LineFramer` принимает `maxFrameBytes` и `initialCapacity` (64 КиБ), `OutboundQueue` принимает `budgetBytes` и `urgentReserveBytes` (1 МиБ), `Connection.close(graceSeconds:)` может переопределить grace. [Транспорты](transports.ru.md)
- `TestClient` по умолчанию включает modern с пустыми capabilities. `next` и `response` ждут до 5 секунд, `isSilent` — 150 мс, `close` даёт одну секунду. [Примеры тестов](schema-and-testing.ru.md#limbtesting)
