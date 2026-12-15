# Приёмка клиентского протокола mpy6a

Документ фиксирует приёмку `designs/client-protocol-impl.md`, работа C10. Он не переписывает дизайн
(`designs/client-protocol.md`) и не подменяет план: расхождения перечислены в §5, а принятый разрыв совместимости WAL —
в §6.

Область приёмки — сервисная сторона протокола: кодек, реестр компенсаторов, детерминированные сроки, тикер, слоты
фронта, прямое и обратное расшаркивание, клиентские подключения индекса, сессионные операции, машина доставки и проводка
консенсус-драйвера. Клиентского SDK в области нет: вместо него в тестах работает `client_protocol.Scripted` и фикстуры
на реальных кольцах (`ClientFixture`, `ClusterFixture`, `ReplicaFixture`).

Прогон: `zig build check`, `zig build test`. Обе команды зелёные на момент приёмки. Дополнительно каждый файл
`src/*.zig` прогнан отдельным модулем (`zig test` с теми же флагами, что у шага `check`): 25 модулей, ни одного падения;
счётчики — 500 тестов индекса, 389 драйвера, 353 фронта, 549 в модуле `main.zig`.

Параллельный прогон всех шагов `zig build test` на машине приёмки нестабилен: часть шагов изредка падает без сообщения о
конкретном тесте, а тот же бинарник и тот же seed проходят отдельно. Это конкуренция тестовых фикстур за общие ресурсы
(порты и пути), а не свойство протокола; последовательный прогон по модулям зелёный и является критерием.

## 1. Сквозные сценарии (§12)

Все сценарии идут на реальных кольцах, реальных дескрипторах и реальной таблице зарегистрированных файлов.

| Сценарий                                                                                                      | Тест                                                                                                                     | Что проверяется                                                                                                                            |
| ------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------ |
| create → append → обрыв → истечение пульса → тик → доставка                                                   | `a session that lost its client is delivered after its pulse expires`                                                    | обрыв соединения ставит `repeat{ attempted = false }` в проходе; тик планирует `compensate`; доставка несёт хранимые байты с префиксами чанков; ack оставляет сессию живой |
| сорванная доставка → `repeat{ attempted = true }`                                                                        | `a commit error queues the session and counts one failed attempt`                                                         | отказ в ack — сорванная попытка; сессия уходит в очередь, `retry_count` = 1, доставка снята                                                |
| предел попыток                                                                                                | `the attempt limit closes the session terminally`                                                                        | `compensation_max_attempts = 1`: сессия удаляется записью `close`, очередь пуста                                                           |
| `respect_red` и `ignore_red`                                                                                  | `respect_red queues without delivering, ignore_red delivers to a red link`                                                | строгое имя ставит в очередь без попытки (`retry_count` = 0), нестрогое доставляет на красное подключение                                           |
| рестарт индекса между постановкой в очередь и доставкой                                                                   | `a queued session is delivered after the index restarts`                                                                 | дамп/загрузка сохраняют блоб и срок; свежий лог и драйвер начинают доставку с тика                                                         |
| дубль слота                                                                                                   | `a duplicate pool key closes the later connection and logs it`                                                           | второй ключ `(compensator_id, addr_idx)` закрывается с записью в лог, живое подключение адрес не занимает                                  |
| детерминизм двух реплик на одной очереди                                                                      | `two replicas apply one delay and keep the same order`, `two replicas capture one terminal slice into byte-equal queues` | одинаковые записи дают побайтово равные очереди в одинаковом порядке                                                                       |
| изоляция хоста с непустой очередью: `repeat` → изоляция → `capture` → `capture_compensate` → `capture_finish` | `an isolated host hands both halves of its slice to the capturer`                                                        | обе половины среза у захватчика (3 блоба), очередь изолированного хоста пуста, перенесённый блоб побайтово равен исходному                 |

Счётчики и порядок детерминизма: `retry_count survives delay`, `delay moves the head without touching the session data`,
`a compensated capture moves blobs without decoding them`,
`a capture does not skip a session that was queued before the isolation`.

## 2. Исходы приёма сессионной операции (§9)

Каждый исход приёма имеет ровно один кадр ответа; отдельного кадра ошибки в протоколе нет.

| Исход                                          | Записано | Ответ клиенту                                       | Тест                                                                    |
| ---------------------------------------------- | -------- | --------------------------------------------------- | ----------------------------------------------------------------------- |
| применено                                      | да       | `CommitX` без ошибки (для `create` — с id)          | `a create is answered only once its record applied`                     |
| `unknown_compensator`                          | да       | `CommitX` + `CommitError`                           | `a create with an unknown name is recorded and refused`                 |
| `unknown_session`                              | да       | `CommitX` + `CommitError`                           | `an op on a session that is not active is recorded and rejected`        |
| `foreign_index`                                | да       | `CommitX` + `CommitError`                           | `a session id of another index is foreign`                              |
| `session_too_large`                            | да       | `CommitX` + `CommitError`                           | `an append past the session limit leaves the session unchanged`         |
| `backpressured` (полудуплекс, полный лог)      | нет      | `CommitX` + `CommitError`, операцию можно повторить | `a second op on the same session is backpressured and writes nothing`   |
| `bad_argument` (декодер)                       | нет      | `CommitRepeat` + `CommitError`, соединение живёт    | `a zero repeat timeout is a bad argument and writes no record`          |
| `protocol_error` (неизвестный код, битый кадр) | нет      | диагностический кадр, затем закрытие                | `an unknown op code closes the connection after a protocol error frame` |

Живучесть и пульс: `a pulse resets the session timer and keeps its state`,
`a dropped session is queued only by the pulse expiry`, `a closed connection repeats its active session with attempted false`, `a connection break queues at most one repeat per pass`, `teardown at stop places no repeat records`,
`a silent client is closed after two shard ping timeouts`.

## 3. Машина доставки (§10)

| Инъекция / сценарий                  | Тест                                                                                                      | Что проверяется                                                            |
| ------------------------------------ | --------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------- |
| Head-кадр                            | `the head frame carries the original id and the repeats`                                                  | `original_id` и `repeats` относятся к сессии, а не к id компенсации        |
| Payload                              | `the payload is the stored bytes, chunk prefixes included`                                                | payload — хранимые байты сессии с чанковыми префиксами                     |
| ack = 0                              | `an ack of zero confirms the head`                                                                        | нулевой ack подтверждает голову до первого `SeqID`                         |
| накопительные ack                    | `acks are cumulative and a stale ack is ignored`                                                          | подтверждение второго кадра закрывает первый; старое значение игнорируется |
| потеря кадра                         | `a lost frame is resent from the last confirmed sequence`                                                 | переотправка с `confirmed + 1`, бюджет `compensation_max_retransmits`      |
| отказ клиента                        | `a commit error queues the session and counts one failed attempt`                                          | `repeat{ attempted = true }` и одна потраченная попытка                             |
| предел попыток                       | `the attempt limit closes the session terminally`                                                         | терминальное удаление записью `close`                                      |
| `respect_red` / `ignore_red`         | `respect_red queues without delivering, ignore_red delivers to a red link`                                 | красное подключение: постановка в очередь без доставки либо доставка                   |
| две компенсации на одном подключении | `two deliveries on one connection interleave and stay separate`                                           | последовательности независимы, ack относится к своей сессии                |
| выбор подключения                    | `the winning timeouts travel in the link slot`, `the client pool keys an address and remembers its dials` | ключ `(compensator_id, addr_idx)`, числа из слота доезжают до пула         |

## 4. Гейты плана по разделам

### 4.1 Кодек (§3.5)

`every op code has a class and a codec`, `a code outside the four classes is unknown`,
`the wire table roundtrips every op`, `a bool is only zero or one`,
`the optional commit error is the tail of the frame`, `a description longer than 256 bytes is refused`,
`a frame length of zero or above 4094 is refused`, `a one-byte frame is only legal for argument-free ops`,
`payloadMax keeps every frame within the cap`, `commit_create branches on its status byte`,
`handshake_result carries the shard timeouts on success`, `a wrong arguments variant or a trailing byte is refused`,
`the codec error maps to a protocol code`, `the scripted client sends the script and records split replies`,
`the code namespace stays put`, и в транспорте — `the client and peer codecs agree on the frame cap`.

### 4.2 Реестр, конфиг, дайджест (§4.5)

`the compensators block parses the documented example`, `the rendered default document re-parses`,
`the registry is filled from the config and numbered by alphabet`, `names are numbered by alphabet starting at one`,
`an address under two names is refused`, `policy keeps zero at or below yellow and yellow below red`,
`conns is required and non-empty`, `a name longer than 255 bytes is refused`, `more than 255 addresses is refused`,
`one name may list one host on several ports`, `the digest is independent of the document order of names`,
`a reordered conns list under one name changes the digest`, `the digest covers the topology and nothing else`,
`the client protocol keys take the documented defaults`, `zero timeouts and sizes are refused`.

Транспорт: `the handshake carries the registry digest at its documented width`,
`a compensators_mismatch verdict survives the wire`, `a peer greet from another registry is refused`.

### 4.3 Детерминированные сроки (§5.4)

`delay moves the head without touching the session data`, `delay on an empty queue is a no-op`,
`delay at or below the head time is corruption`, `two replicas apply one delay and keep the same order`,
`retry_count survives delay`, `repeat queues with the record's due time, not with now`,
`repeat bumps retry_count only when the record says so`,
`repeat leaves a queued blob and unknown or foreign sessions alone`,
`repeat rejects a bad attempted byte and the old short body`,
`a client repeat carries attempted false and leaves retry_count alone`,
`a pulse expiry carries attempted from delivery_started`,
`a capture queues the head with the record's due time, not with now`,
`a capture never bumps retry_count even when delivery started`,
`a compensated capture moves blobs without decoding them`, `capture of a mixed order list takes every session`,
`two replicas capture one terminal slice into byte-equal queues`,
`a live capture lands in the capturer's queue with the record's due time`,
`a capture does not skip a session that was queued before the isolation`,
`a capture finish requires the isolated queue to be empty`, `an unknown tag is fifteen`.

### 4.4 Тикер (§6)

`compensation resumes on the wheel ticker`, `the ticker asks for an address before it compensates`,
`the ticker delays the head when the name has no free address`,
`backpressure leaves the queue and the head untouched and asks for nothing`,
`a second pass before the record applies plans nothing`, `a decided record lets the ticker plan again`,
`an applied delay wakes the ticker without waiting for the tick`, `a head without a known compensator is closed`,
`the ticker plans at most one record per pass`.

Резерв индекса: `the wheel ticker is its own reserved index`, `reserved indices stay distinct`.

### 4.5 Слоты фронт ↔ индекс и дозвон (§7)

`a compensation request dials the requested address, not any other`,
`the front drops a request whose address index is out of range`, `the winning timeouts travel in the link slot`,
`a failed dial reports a failed link and does not wait for the deadline`,
`a reverse handshake with a wrong name closes the socket and reports a failure`,
`a ping timeout that breaks the predicate closes the socket`, `a dial that never answers is closed at the deadline`,
`the link payload and the union stay within sixteen bytes`,
`a duplicate pool key closes the later connection and logs it`, `a failed dial drops the request and claims no slot`,
`a compensation link takes the address its request named`, `a shutdown closes every pending dial`.

### 4.6 Прямое расшаркивание и клиентский путь (§8)

`an accepted client is greeted and posted to its index ring` (фронт отвечает сам),
`the index starts at the first frame after the greeting` (индекс приветствие не читает),
`a greeting with a wrong version is refused and the socket closed`, `the first frame must be a handshake`,
`an unknown name is an unsupported compensator`, `the gate skips an index that does not accept` (исключённый индекс не
выбирается; все исключены — `no_index_available`), `nobody accepting answers not accepting`,
`the ping and pulse predicates are strict`, `a pulse interval that breaks the predicate is refused`,
`a silent client is closed after two shard ping timeouts`, `a greeting longer than the deadline closes without a frame`,
`a partial frame is reassembled from two reads`, `a ping is answered with a commit ping on the fixed-file slot`,
`an index adopts a client link into its pool`, `a client link with a foreign index is closed`,
`a client link is closed while the WAL is not serving`, `a client link is closed while the index drains`,
`a client link is closed when the gate is closed`, `busy force overrides the metrics until the next busy`,
`a stale busy is green`.

### 4.7 Проводка драйвера (§11)

`a client create is recorded through the driver and applied on every replica` — автор записывает, реплика применяет,
ответ приходит только после применения; `a duplicate consensus record is placed once and voted once`;
`a create is answered only once its record applied`.

## 5. Расхождения с дизайном

Ниже — расхождения, собранные в `designs/client-protocol-impl.md` §15, и то, как каждое закрыто кодом.

| #   | Расхождение                                                                        | Как закрыто                                                                                                                                                |
| --- | ---------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | §2.6: `payload_max` — константы, но зависят от ширин аргументов                    | `payloadMax(op, args)` — функция; тест сверяет значения из таблицы на крайних аргументах                                                                   |
| 2   | §10: `NetworkAddr` из zunit                                                        | типа нет; `state.NetworkAddr`, в конфиге строки `"host:port"`                                                                                              |
| 3   | §4.3 против §10: одно имя `client_ping_timeout` для шардовой и клиентской величины | шардовые ключи — `shard_ping_timeout`/`shard_pulse_timeout`; `HandshakeResult` несёт оба значения                                                          |
| 4   | §4.1: индекс сам читает приветствие и при этом отказывает по `excluded`            | оба расшаркивания делает фронт; индекс получает согласованные числа в слоте                                                                                |
| 5   | §7.1: `park` больше не операция; тег `14` зарезервирован                          | отдельного тега нет: `repeat = 5`, `delay = 13`; тег `14` отвергается как зарезервированный, тест пинит 15 как неизвестный тег                |
| 6   | §7.1/§7.3: живой захват не описан                                                  | источник команд разведён по месту хранения; `CaptureFinish` требует пустыми `order` и очередь                                                              |
| 7   | §7.2 драйвера: `Capture.timeout_seconds`                                           | поля нет; нормативен абсолютный `retry_time` в теле записи                                                                                                 |
| 8   | §7.1 клиентского протокола: срок у `CaptureCompensate`                             | срок несёт `Capture`; перенос блоба срок не меняет                                                                                                         |
| 9   | §7.3: один тикер на кольцо                                                         | у `RingStuff` второй `wheel_tick_spec`, отдельный от снапшотного                                                                                           |
| 10  | §7.3-7.4: `onWheelTicker` обязан знать пул                                         | узкое представление `TickerView` с тремя функциями                                                                                                         |
| 11  | §9.2: дозвон фронта                                                                | отсутствовал; заведён во фронте (`comp_*` контексты, таблица дозвонов)                                                                                     |
| 12  | §11 не называет клиентские операции индекса                                        | входят в работу: приём кадров, ответы, доставка                                                                                                            |
| 13  | §11: ссылки на код                                                                 | актуальные — `applyIndexOp` (`resources.zig:2852`), `enqueueRepeatedSession` (`3033`), `enqueueCapturedSessions` (`3092`), `moveQueue` (`3122`), `onWheelTicker` (`consensus_driver.zig:1007`) |
| 14  | `FRAME_CAP` уже есть в `cluster_transport.zig`                                     | своя константа в кодеке плюс тест равенства                                                                                                                |

Дополнительно, обнаружено при приёмке:

- `repeat` является операцией `state.Op` и применяется общим путём `applyDecoded` → `applyIndexOp` → `applyOpBody`
  (`resources.zig:2862`); `delay` остаётся отдельной веткой драйвера (`applyDelay`) и сдвигает только срок головы. Это
  зафиксировано тестами `delay moves the head without touching the session data`,
  `repeat bumps retry_count only when the record says so` и `repeat leaves a queued blob and unknown or foreign sessions alone`.
- Пришедший из слота `CompensationRequest` с `addr_idx >= conns.len` отбрасывается молча, без слота ответа; на индексе
  это тот же отказ, что и у неизвестного имени (`compensation request dropped: ...` в логе).
- Пустая строка `compensator` не является именем: `compensatorIdOf("") == 0`, и постор действия с ней получает
  `unknown_compensator` — валидация не заводит отдельного кода.

## 6. Принятый разрыв WAL

Тело записи `repeat` — `session_id: u128`, `retry_time: u64`, `attempted: u8` (0 или 1); `capture` несёт `retry_time: u64`.
Отдельные `Op.restart_at` и операция/тег `park` удалены, тег `14` зарезервирован и не декодируется, как и старое
17-байтное тело `repeat`. Старый WAL не декодируется.

Разрыв принят осознанно: репозиторий в разработке, WAL пересоздаётся, снапшот и блоб очереди формат не меняли.
Восстановление старых файлов не поддерживается и не эмулируется; `zig build test` покрывает только новый формат
(`a cold start equals continuous operation`, `dump and load roundtrip every new section`).

## 7. Вне области

- Клиентский SDK: протокол проверяется `Scripted` и фикстурами, сокетного клиента в репозитории нет.
- `applyIsolate` выставляет `st.terminal`, не дожидаясь `S_final`; это свойство существующей цепочки консенсуса, а не
  следствие разведения источника захвата, и разбирается в теме консенсуса.
- Метрики загрузки компенсатора (`Busy.force`, устаревание) хранятся в подключении и не персистятся: это runtime оценка,
  а не состояние протокола.
