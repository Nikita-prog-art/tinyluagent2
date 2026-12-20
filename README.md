# tinyluagent2

Маленький агент на LuaJIT без LuaRocks-зависимостей. Рассчитан на запуск в Alpine-контейнере: внутри есть только LuaJIT (и libgcc как его зависимость), базовые библиотеки Alpine и OpenSSL, который уже присутствует в базовом образе. Агент общается с LLM через OpenAI-совместимый `~/projects/safeproxy` (`/v1/chat/completions`), по умолчанию запрашивая SSE-стрим (`stream=true`) с разбором `delta`, и умеет откатываться на обычный JSON-ответ. HTTP/HTTPS агент делает сам через LuaJIT FFI + libssl.

```
agent.lua                 CLI, REPL, subagent worker
lib/
  cdefs.lua               FFI-декларации libc + OpenSSL
  json.lua                JSON encoder/decoder
  http.lua                HTTP/1.1 + HTTPS (libssl, проверка сертификата и хоста)
  proc.lua                fork/exec, таймауты, фоновые процессы
  llm.lua                 вызов /chat/completions через safeproxy
  agent.lua               агентский цикл, handoff, уведомления
  tools.lua               тулы sh, handoff, create_subagent, send_message, интеграций
  subagent.lua            асинхронные сабагенты через файловый mailbox
  integrations.lua        загрузка/перезагрузка Lua-интеграций
  context.lua             загрузка AGENTS.md и --main-agent-load в системный промпт
  session.lua             сохранение, загрузка и архивация сессий main-агента
  prompts.lua             системные промпты
  util.lua                логи, файлы, state, время
integrations/telegram.lua Telegram-интеграция с pairing
tests/                    unit + e2e тесты и mock HTTP/HTTPS-сервер
Dockerfile
examples/agent-compose.yaml
```

## Требования

- LuaJIT 2.1 (в Alpine: `apk add --no-cache luajit`)
- `/bin/sh` (busybox в Alpine) для тула `sh`
- `gzip` (в busybox Alpine уже есть) для архивации старых сессий
- `libssl.so.3` + `libcrypto.so.3` и CA-сертификаты для HTTPS. В `alpine:3.20` они уже есть в базовом образе; в Dockerfile ничего дополнительно для TLS ставить не нужно.
- Для запуска LLM: работающий safeproxy и его base URL.

Внешние `curl`, `wget`, `python` и Lua-пакеты не используются.

## Быстрый старт

```sh
export OPENAI_BASE_URL=http://safeproxy:8787/v1
export OPENAI_API_KEY=unused                 # safeproxy игнорирует/заменяет ключ
export OPENAI_MODEL=deepseek-flash           # дефолт: deepseek-chat

# one-shot
luajit agent.lua -p 'посчитай файлы в проекте и скажи, сколько .lua'

# REPL (режим по умолчанию)
luajit agent.lua
> /help
> покажи список файлов
> /exit
```

Промпт для one-shot можно также передать через stdin: `luajit agent.lua -p - < task.txt`.

Основные опции:

| Опция | Назначение |
|---|---|
| `-p, --prompt TEXT` | one-shot; `-p -` читает stdin |
| `--model NAME` | модель (env `OPENAI_MODEL`, `AGENT_MODEL`) |
| `--base-url URL` | base URL (env `OPENAI_BASE_URL`) |
| `--api-key KEY` | Bearer token (env `OPENAI_API_KEY`) |
| `--llm-timeout-ms N` | таймаут LLM-запроса (env `AGENT_LLM_TIMEOUT_MS`) |
| `--llm-retries N` | число повторов неудачного LLM-запроса (env `AGENT_LLM_RETRIES`, дефолт 2) |
| `--llm-retry-delay-ms N` | базовая задержка между повторами (env `AGENT_LLM_RETRY_DELAY_MS`, дефолт 200) |
| `--stream` / `--no-stream` | включить/выключить SSE (env `AGENT_STREAM=0` выключает; по умолчанию включено) |
| `--max-iterations N` | лимит LLM-вызовов агентского цикла; после ожидания фоновых задач/сабагентов или handoff на последнем вызове разрешается ещё один вызов |
| `--enable-subagents` | добавить `create_subagent`, `send_message` |
| `--integrations` | добавить `integration_tool`, `integration_reload` |
| `--integration PATH` | загрузить интеграцию при старте (включает `--integrations`) |
| `--cwd DIR` | рабочая директория/workspace (по умолчанию текущая) |
| `--background-wait-ms N` | сколько one-shot ждёт фоновые `sh`-задачи (дефолт 60000) |
| `--subagent-wait-ms N` | сколько one-shot ждёт сабагентов (дефолт 600000) |
| `--log-level LEVEL` | `debug`, `info`, `warn`, `error` |
| `--log-file FILE` | писать логи в файл |
| `--system-prompt TEXT` / `--system-file FILE` | дополнительные инструкции к системному промпту |
| `--main-agent-load LIST` | файлы через запятую, читаются только главным агентом в этом порядке; после handoff перечитываются |
| `--resume` / `--no-resume` | возобновить сохранённую сессию (по умолчанию, если файл есть) или начать с чистого листа; старая сессия при `--no-resume` архивируется |

`--cwd` должен указывать на существующий непустой путь каталога; остальные опции и `--main-agent-load` проверяются до архивации старой сессии при `--no-resume`.

## LLM: SSE и ретраи

Запрос к `/chat/completions` по умолчанию уходит с `stream=true` и `stream_options.include_usage=true`. Ответ `text/event-stream` разбирается по SSE: `delta.content`, `delta.reasoning_content` и `delta.tool_calls` (аргументы и имя склеиваются по `index`), а текст ответа печатается в stdout по мере поступления. Стрим должен корректно завершиться `[DONE]`; ответ с `finish_reason=length` считается ошибкой обрезки. SSE-событие с объектом `error` или без валидного `choices[]` (например, `choices: [null]`) считается ошибкой API, а не пустым успешным ответом. Если сервер вернул обычный `application/json` (например, не поддерживает stream), агент разбирает и его. `--no-stream` или `AGENT_STREAM=0` отключает SSE. Потоковый вывод между итерациями LLM разделяется переводом строки.

При ошибке соединения/чтения, обрыве SSE до `[DONE]`, ошибке SSE/JSON-ответа API или HTTP 408/409/425/429/5xx LLM-запрос повторяется: по умолчанию 2 повтора (3 попытки), задержка `200ms * number_of_attempt`, максимум 5 секунд, настраивается `--llm-retries` / `--llm-retry-delay-ms`. HTTP 4xx (кроме перечисленных) и неретраибельные транспортные ошибки (невалидный URL, ошибка проверки TLS-сертификата и т.п.) не повторяются. Если SSE оборвался после частичного ответа, недоделанная попытка откатывается (не попадает в историю и не остаётся в stdout), затем запрос заново отправляется в safeproxy: при выводе в терминал/файл очищается уже напечатанный фрагмент, при выводе в pipe попытка буферизуется до успешного завершения. Таймаут `--llm-timeout-ms` ограничивает весь HTTP-запрос целиком, а не отдельные `read`/`write` операции.

Системный промпт содержит роль, рабочую директорию и загруженные контекстные файлы (см. ниже); описания тулов передаются отдельно в `tools`. Состав и описания тулов фиксируются на старте сессии, а история сообщений только дописывается — префикс запроса остаётся стабильным для prompt caching (включая случай `integration_reload`).

## Контекстные файлы: AGENTS.md и --main-agent-load

- Каждый агент при старте читает `AGENTS.md` из своей рабочей директории (`workspace`; у сабагента с `cwd` — из его `cwd`). Если файла нет, он пропускается. Это работает и для главного агента, и для сабагентов.
- `--main-agent-load=file1,file2,...` (или `--main-agent-load file1,file2,...`) читает перечисленные файлы **только главный агент**, в указанном порядке. Пути считаются от workspace; отсутствующий файл — ошибка старта (код 2). Сабагенты эти файлы не получают.
- Содержимое добавляется в системный промпт после базового промпта: сначала `AGENTS.md`, затем файлы из `--main-agent-load` по порядку, каждый блоком `## File: <path>`.
- После `handoff(file_path)` контекстные файлы перечитываются с диска и системный промпт пересобирается с актуальным содержимым (главный агент — AGENTS.md и `--main-agent-load`, сабагент — свой AGENTS.md).

## Тулы

### `sh`

```json
{"command": "ls -la", "wait_ms": 10000, "run_in_background": false}
```

- `command` выполняется через `/bin/sh` в workspace.
- Foreground-команда ждёт завершения до `wait_ms` (по умолчанию 10000 мс). Если она не успела завершиться, процесс **не убивается**: задача переходит в background, тул возвращает `job_<id>`, pid, уже накопленный вывод и пути к логам `.agent/jobs/<id>.out` / `.err`; по завершении придёт уведомление.
- Результат завершившейся foreground-команды содержит stdout/stderr и строку статуса, например `[exit 0]` или `[exit 7]`.
- При `run_in_background=true` тул сразу возвращает `job_<id>`, pid и пути к логам `.agent/jobs/<id>.out` / `.err`; `wait_ms` в этом режиме игнорируется.
- Если stdout/stderr превышает лимит `AGENT_OUTPUT_LIMIT_BYTES` (по умолчанию 200000 байт), в ответе остаётся хвост вывода, а полный вывод сохраняется в файле: результат содержит `output_truncated: true`, пути `stdout_path`/`stderr_path` и смещения `*_offset` (конец уже полученных данных — оттуда начинаются новые данные при дописывании) и `*_returned_start` (начало показанного фрагмента в файле). Для фоновой задачи, переведённой из foreground по таймауту, уведомление дополнительно содержит `*_new_data_offset` — смещение новых данных относительно уже полученных ранее. Модель может дочитать файл через `sh` с нужного offset. Полные логи завершившейся foreground-задачи с превышением лимита не удаляются.
- По завершении фоновой задачи (в том числе переведённой из foreground по таймауту) в следующем ходе агента появляется уведомление с output и кодом возврата. В one-shot агент дожидается фоновых задач (до `--background-wait-ms`), чтобы модель могла использовать результат; если после ожидания модель создала новые задачи, ожидание повторяется. Таймаут помечает уже ожидавшиеся задачи пропущенными, чтобы не ждать их повторно; пропущенные задачи не учитываются при повторном ожидании.

### Батч тул-коллов

Если модель в одном ответе вернула несколько `tool_calls` (в JSON или SSE, где они склеиваются по `index`), агент выполняет их последовательно в одном ходе и отправляет все tool-результаты с соответствующими `tool_call_id` одним следующим запросом.

### `handoff`

```json
{"file_path": "handoff.md"}
```

- Handoff-файл модель пишет сама обычными тулами (например, через `sh`), отдельного вызова суммаризации нет.
- `handoff(file_path)` выполняется после текущего батча тулов: читает файл (`file_path` относительно workspace или абсолютный путь) и заменяет историю на системный промпт + содержимое файла одним `user`-сообщением.
- После этого контекстные файлы (`AGENTS.md`, `--main-agent-load`) перечитываются с диска.
- Если файл не найден, пуст или не читается, история не заменяется, а в переписку добавляется `[Handoff failed: ...]`.
- В REPL есть также `/handoff FILE`.
- Перед применением handoff старый `session.json` архивируется, а новая история сразу сохраняется в `session.json`, не дожидаясь следующего успешного ответа LLM (см. «Перезапуск и reload»).
- Когда в ответе LLM `usage.total_tokens` достигает 256000, агент добавляет в переписку user-уведомление `[Context usage reached ... It is time to start preparing for handoff.]` и продолжает ход. Повторно уведомление не добавляется, пока `total_tokens` не опустится ниже порога (например, после handoff) и снова не достигнет его. Для сабагентов действует так же.

## Сабагенты

`--enable-subagents` добавляет:

- `create_subagent(task, fork=false, cwd=...)` — запускает асинхронного сабагента отдельным процессом LuaJIT и сразу возвращает `subagent_id`. `cwd` задаёт рабочую директорию сабагента (абсолютный путь или путь относительно workspace родителя; по умолчанию — workspace родителя). Она же попадает в `Working directory:` системного промпта сабагента и используется тулом `sh`.
- `send_message(subagent_id, message)` — ставит сообщение в очередь сабагента и сразу возвращает подтверждение с номером сообщения; ответ придёт позже автоматическим уведомлением. Если сабагент в этот момент занят, новое сообщение подмешивается в его текущий turn как `user`-сообщение после завершения текущего батча тулов (перед следующим запросом к LLM). Если сабагент уже заканчивает turn без тулов, сообщение обрабатывается следующим turn.

Особенности:

- `fork=true` копирует в историю сабагента завершённую часть текущего диалога родителя (без system-сообщения и без незавершённого tool-call, внутри которого вызван `create_subagent`). Fork разрешён только когда интеграции выключены; при `--integrations`/`--integration` вызов возвращает ошибку и воркер не создаётся.
- Сабагенты получают тулы `sh`, `handoff` и `send_message`. Они не получают `integration_tool` / `integration_reload`, не наследуют загруженные интеграции и не могут создавать своих сабагентов.
- Сабагент знает id родителя (`Parent agent id: ...` в системном промпте) и может через `send_message(subagent_id=<id родителя>, message=...)` отправить родителю асинхронное сообщение. Оно приходит родителю уведомлением `[Message from subagent <id>]`; сабагент может писать только своему родителю.
- Из окружения воркера дополнительно вычищаются `TELEGRAM_*`-переменные.
- По умолчанию сабагент работает в том же workspace, что и родитель; `cwd` позволяет задать другой рабочий каталог. Контекст каждого хранится в `.agent/subagents/<id>/history.json`.
- Ответы и сообщения сабагентов приходят родителю автоматическим уведомлением. В one-shot родитель после финального ответа дожидается активных сабагентов и делает ещё один вызов LLM; в REPL уведомление запускает новый ход, когда ответ готов.
- Воркер завершается по idle-таймауту или если родительский процесс исчез; состояние сохраняется и переживает перезапуск воркера при следующем `send_message`. Флаг `handoff_notified` тоже сохраняется в `worker_state.json` и восстанавливается при рестарте. Перед ответом воркер дожидается своих фоновых `sh`-задач (в пределах `background_wait_ms`), а перед выходом убивает оставшиеся. Активный pid воркера хранится в `worker.pid`; при recovery живой старый воркер усыновляется (с обновлением `parent_pid` в config), второй воркер на тот же сабагент не запускается. Переход в idle-выход и `send_message` синхронизированы lock-файлом; lock-fd открывается с `O_CLOEXEC`, а дочерние процессы закрывают унаследованные fd > 2 перед `exec`, поэтому воркер не наследует чужой lock. Повреждённые JSON-файлы mailbox (`notify/`, `responses/`, `inbox/`) не роняют процессы: они превращаются в уведомление/ответ с ошибкой.
- У `send_message` нет таймаута ожидания: он только пишет сообщение в mailbox (inbox сабагента или notify родителя). Ограничения по времени — у воркера (`--llm-timeout-ms`) и у one-shot ожидания (`--subagent-wait-ms`, `--subagent-idle-ms`).

## Интеграции

Интеграции работают **только в REPL**. Если запустить `-p` вместе с `--integrations` или `--integration`, агент сразу завершается с ошибкой на старте.

- `--integrations` включает тулы `integration_tool` и `integration_reload`, но не загружает интеграции.
- `--integration=PATH` (или `--integration PATH`) загружает интеграцию при старте и делает `reload`, `tool` доступными.
- `integration_reload(path)` загружает новую интеграцию или перезапускает уже загруженную (по имени/пути). Путь может быть файлом `.lua` или директорией с `integration.lua` / `init.lua`.
- `integration_tool(integration_name, tool_name, arguments)` вызывает тул интеграции. `arguments` — объект; дополнительные поля верхнего уровня тоже сливаются в аргументы. Описание `integration_tool` со списком загруженных интеграций фиксируется на старте вместе с остальными описаниями тулов, чтобы префикс контекста не менялся и работало кеширование. После `integration_reload` актуальный список приходит как результат этого тула.

Интеграция — обычный Lua-файл, возвращающий таблицу:

```lua
local M = {}

M.name = "mail"
M.description = "My mail integration"

M.tools = {
  send = {
    description = "Send a message",
    parameters = {
      type = "object",
      properties = {
        to = { type = "string" },
        text = { type = "string" },
      },
      required = { "to", "text" },
    },
    run = function(args, ctx)
      -- ctx.http, ctx.json, ctx.env, ctx.log, ctx.warn, ctx.sleep,
      -- ctx.state_dir, ctx.state_path, ctx.read_json, ctx.write_json,
      -- ctx.emit, ctx.random_int, ctx.now_ms, ctx.wall_time
      return { ok = true }
    end,
  },
}

M.commands = {
  status = {
    description = "Show integration status",
    run = function(arg, ctx) return "ok" end,
  },
}

function M.init(ctx) return true end
function M.poll(ctx) end          -- вызывается из REPL-цикла
function M.stop(ctx) end

return M
```

`M.poll(ctx)` вызывается в REPL-цикле (интеграция сама решает, когда делать сетевые запросы; Telegram троттлит polling внутри). `ctx.emit({...})` ставит входящее сообщение в очередь REPL; такие сообщения содержат метаданные источника и попадают к LLM как пользовательский ход. Команды из `M.commands` доступны в REPL как `/status`, а также общие `/help`, `/handoff FILE`, `/reset`, `/integrations`, `/exit`.

Интеграция — доверенный код и загружается как обычный Lua-файл в глобальном окружении процесса: ей доступны стандартные библиотеки, включая `io`, `os` и `require`. Ограниченной песочницы у интеграций нет.

## Telegram-интеграция и pairing

Файл: `integrations/telegram.lua`.

```sh
export TELEGRAM_BOT_TOKEN='123456:abc...'
luajit agent.lua --integration=integrations/telegram.lua
```

Что умеет:

- `send_message` доступен как `integration_tool("telegram", "send_message", {...})` с полями `chat_id`, `text`, опциональными `parse_mode`, `reply_to_message_id`, `disable_notification`.
- Polling делает сама интеграция (`M.poll`, `getUpdates` без long-poll, интервал `TELEGRAM_POLL_INTERVAL_MS`, по умолчанию 750 мс). Входящие сообщения из paired-чатов ставятся в очередь REPL.
- Модель получает метаданные вида `[Telegram message] chat_id: 777 ... text: ...` и должна отвечать через `integration_tool` / `send_message` с этим `chat_id`.
- Отправлять сообщения через `send_message` можно только в paired-чаты (аварийный обход: `TELEGRAM_ALLOW_ANY_CHAT=1`).

### Pairing

1. Неизвестный чат пишет боту. Бот присылает в этот Telegram-чат одноразовый код вида `Pairing code: 123456` (код живёт `TELEGRAM_PAIR_TTL_SECONDS`, по умолчанию 600 секунд; повторная отправка ограничена `TELEGRAM_PAIR_THROTTLE_MS`).
2. Оператор в REPL вводит `/pair 123456`.
3. Интеграция сохраняет чат в `.agent/integrations/telegram/state.json` и отправляет в Telegram подтверждение. После этого сообщения чата попадают агенту.
4. `/pairs` показывает paired-чаты, `/unpair <chat_id>` отвязывает чат.

Не paired-чаты не допускаются к агенту; их сообщения используются только для выдачи pairing-кода. Состояние (paired-чаты, pending-коды, offset) переживает перезапуск.

Переменные Telegram:

| Переменная | Дефолт |
|---|---|
| `TELEGRAM_BOT_TOKEN` | обязательна |
| `TELEGRAM_API_BASE` | `https://api.telegram.org` (удобно для тестового mock) |
| `TELEGRAM_POLL_INTERVAL_MS` | `750` |
| `TELEGRAM_TIMEOUT_MS` | `15000` |
| `TELEGRAM_CONNECT_TIMEOUT_MS` | `5000` |
| `TELEGRAM_PAIR_TTL_SECONDS` | `600` |
| `TELEGRAM_PAIR_THROTTLE_MS` | `30000` |
| `TELEGRAM_ALLOW_ANY_CHAT` | не задана; `1` разрешает send в любой чат |

## State и файлы

Всё состояние лежит в `<workspace>/.agent` (или в `AGENT_STATE_DIR`):

```
.agent/
  session.json                 текущая история и session_id main-агента
  archives/                    старые сессии: session-<session_id>-<ms>.json.gz (сжатый session.json)
  tmp/                         временные файлы (shell-скрипты и т.п.)
  jobs/                        stdout/stderr фоновых sh-задач
  subagents/<id>/              mailbox (inbox/responses/notify), config, history.json, worker_state.json, parent_state.json, worker.pid, lock, worker.log
  integrations/<name>/         состояние интеграций (у Telegram — state.json)
```

## Перезапуск и reload

- `integration_reload(path)` перезагружает только интеграцию: для уже загруженного модуля по тому же пути старый модуль останавливается до выполнения top-level кода нового (файл сначала компилируется, затем stop старого, затем исполняется chunk и `init` нового); для нового пути с тем же именем старый модуль также останавливается до `init` нового. История и системный промпт агента не меняются. Описания тулов в запросе остаются прежними (стабильный префикс для кеширования), а новый список интеграций возвращается результатом `integration_reload`. Top-level код интеграции должен быть без побочных эффектов (ресурсы выделяйте в `init`, освобождайте в `stop`).
- `/reset` очищает историю текущего REPL, оставляя system prompt; это не перезапуск процесса.
- Контекстные файлы (`AGENTS.md`, `--main-agent-load`) перечитываются после `handoff`; без handoff изменения на диске подхватываются только новым процессом.
- Горячей перезагрузки `agent.lua`/`lib/*` нет: изменения кода подхватываются только новым процессом.
- Сессия main-агента сохраняется в `.agent/session.json` после каждого успешного хода, а также после `/handoff` и `/reset`; при следующем запуске история и `session_id` восстанавливаются автоматически. Системный промпт при возобновлении пересобирается из текущих опций и контекстных файлов. При загрузке строго проверяется формат сообщений (допустимые роли, `content`, `tool_call_id`, массив `tool_calls` с `id`/`type`, порядок tool-result после assistant tool-call, отсутствие управляющих символов в `session_id`, что `messages` — массив); повреждённый/неподдерживаемый `session.json` архивируется, а не затирается молча.
- Перед заменой старой сессии (`handoff`, `/reset`, запуск с `--no-resume`) текущий `session.json` сжимается gzip в `.agent/archives/session-<session_id>-<ms>.json.gz`. Gzip пишет полный поток сразу в файл (без лимита на stdout), затем архив проверяется через `gzip -t`; только после успешной проверки он переименовывается в финальное имя, а при `--no-resume` удаляется старый `session.json`. Если архивация, проверка или удаление старого файла не удались, handoff/reset/запуск с `--no-resume` завершаются ошибкой, а старая история не заменяется. Временные файлы архивации (`*.tmp`, `*.err`) и `proc.run` удаляются после операции.
- Telegram pairing/offset лежат в `.agent/integrations/telegram/state.json` и сохраняются. История сабагентов остаётся в `.agent/subagents/<id>/history.json`; при возобновлении main-сессии сабагенты того же `parent_id` подхватываются из `.agent/subagents/`, так что `send_message` по старому id снова работает, а недоставленные ответы/сообщения приходят уведомлениями (доставленное фиксируется в `parent_state.json`, чтобы не дублироваться). Перед подтверждением уведомлений сессия с ними сохраняется, поэтому падение не теряет уведомление (в худшем случае возможен повтор). Незавершённые inbox-сообщения перезапускают воркер, если живой воркер не найден; живой старый воркер усыновляется. Если main запущен с `--no-resume` (новый `parent_id`), старые сабагенты не подключаются. Активные воркеры старого процесса завершаются, когда исчезает родитель.
- При штатном выходе фоновые `sh`-задачи убиваются, их stdout/stderr остаются в `.agent/jobs/`. Вывод фоновых задач и уведомления (фоновые задачи, ответы/сообщения сабагентов) ограничиваются `AGENT_OUTPUT_LIMIT_BYTES` (по умолчанию 200000 байт); для вывода `sh` при обрезке сохраняются полные файлы и metadata с путём/offset (см. `sh`). Невалидный UTF-8 заменяется при санитизации перед JSON/обрезкой. `proc.spawn` резолвит относительные stdin/stdout/stderr пути относительно cwd родителя до `fork`, поэтому `cwd` ребёнка не меняет, куда они пишутся; ошибка `chdir` попадает в stderr.

## Docker

```sh
docker build -t tinyluagent2:local .

# REPL; workspace монтируется, чтобы файлы и .agent сохранялись
docker run --rm -it --network safeproxy_agents \
  -v "$PWD":/workspace -w /workspace \
  -e OPENAI_BASE_URL=http://safeproxy:8787/v1 \
  -e OPENAI_API_KEY=unused \
  tinyluagent2:local

# one-shot
docker run --rm --network safeproxy_agents \
  -v "$PWD":/workspace -w /workspace \
  -e OPENAI_BASE_URL=http://safeproxy:8787/v1 \
  -e OPENAI_API_KEY=unused \
  tinyluagent2:local -p 'проверь проект'
```

Пример compose рядом с safeproxy: `examples/agent-compose.yaml`; проект монтируется в `/workspace` (как `..:/workspace`), поэтому рабочая директория и `.agent` сохраняются между запусками. Сеть `safeproxy_agents` из safeproxy — internal, в неё агент попадает без доступа в интернет. Для Telegram нужно подключить контейнер ещё и к bridge-сети с egress (в примере закомментирована `egress`).

Важно: в образе нет исходников тестов, но рантайм-файлы (`agent.lua`, `lib/`, `integrations/`) лежат в `/app`. При запуске из другого workspace указывайте `--cwd`.

## HTTPS

`lib/http.lua` реализует HTTP/1.1 поверх libc-сокетов и HTTPS поверх OpenSSL через LuaJIT FFI:

- SNI + `SSL_set1_host` для проверки имени;
- `SSL_CTX_set_default_verify_paths` (учитывает `SSL_CERT_FILE`/`SSL_CERT_DIR`);
- проверка результата `SSL_get_verify_result`;
- поддержка `Content-Length` и `Transfer-Encoding: chunked`;
- общий дедлайн запроса (`timeout_ms`) на connect, TLS handshake, отправку и чтение; отдельные connect timeout и оставшееся время используются для каждого poll/recv.

Клиент не использует `curl`/`wget` и не отключает проверку сертификатов.

## Тесты

```sh
make test                # luajit tests/run.lua
make test-docker         # сборка образа и запуск тестов внутри Alpine
```

Что покрыто:

- JSON: экранирование, unicode/surrogates, массивы/объекты, ошибки, отклонение non-finite чисел при decode.
- Util: UTF-8-безопасные truncate/санитизация, dirname, хвостовое чтение файлов, `mkdir_p` не считает файл директорией.
- Процессы: exit code, stdout/stderr, timeout с kill process group, cwd/env, фон, режим файлов, ограничение чтения большого вывода, относительные redirect-пути, устранение наследования lock-fd.
- HTTP: GET/POST, заголовки, chunked, HTTP-ошибки, общий дедлайн при медленном drip-ответе, fcntl O_NONBLOCK, разбор URL, инкрементальные body-chunks.
- LLM: SSE content/tool-call deltas, fallback на JSON, ретраи 5xx, SSE `error`/`choices:[null]`, ретрай оборванного partial SSE без дублирования deltas, отсутствие ретрая для 400.
- HTTPS: локальный TLS mock-сервер, проверка сертификата и отказ при недоверенном CA.
- Сессии: строгая валидация схемы сообщений/session_id, архивация >200 КБ с проверкой `gzip -t` и очисткой временных файлов.
- Тулы: `sh` foreground/background, переход foreground-задачи в фон по `wait_ms`, игнорирование `wait_ms` в фоне, уведомления о завершении, сохранение полного вывода и path/offset при обрезке, пропущенные `wait_skipped` задачи.
- Сабагенты: повреждённые JSON mailbox не роняют родителя/воркера.
- Интеграции: загрузка в полном Lua-окружении, описание, вызов, reload (включая порядок stop до top-level нового модуля), Telegram pairing/poll/send_message, persistence состояния.
- E2E: one-shot, SSE-вывод, откат partial SSE при retry (файл и pipe) и разделение итераций, `sh`, `handoff` и архивация сессий, handoff-уведомление без потери non-stream ответа и на последней итерации, ожидание фоновых задач/handoff на последней итерации с дополнительным вызовом, сохранение handoff-истории до следующего LLM-вызова, фоновый `sh` (включая несколько волн ожидания), батч tool-calls, асинхронные сабагенты, `cwd` сабагента, `send_message`, подмешивание сообщений, `AGENTS.md`/`--main-agent-load`, `fork`, recovery сабагентов (включая усыновление живого воркера), фоновые задачи сабагента, `--no-resume`, валидация `--cwd`/опций до архивации, повреждённый `session.json`, UTF-8 в выводе shell, reload интеграции и Telegram.

Для точечного запуска: `TEST_FILTER='telegram pairing' luajit tests/run.lua`, логи: `AGENT_LOG_LEVEL=debug`.

## Ограничения

- SSE-текст выводится инкрементально, но tool-call/финальный ответ всё равно собирается полностью перед выполнением тула.
- `send_message` не ждёт ответа: ответ сабагента (или сообщение сабагента родителю) приходит отдельным уведомлением.
- `fork=true` копирует только историю диалога (не файлы и не состояние процессов) и запрещён при включённых интеграциях.
- Интеграции — доверенный код без песочницы.
- Интеграции доступны только в REPL-режиме; в one-shot это ошибка старта.
- TLS-клиент проверяет сертификаты; опции «insecure» нет.
