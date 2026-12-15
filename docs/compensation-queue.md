# Очередь компенсации mpy6a

Документ описывает durable-очередь сессий, ожидающих компенсации: раскладку блоба, порядок, детерминированные сроки, тикер автора и
перенос очереди при изоляции хоста. Он не переписывает `designs/client-protocol.md`: расхождения собраны в
`designs/client-protocol-impl.md` (§15) и в `docs/client-protocol-acceptance.md`.

Код: `src/replay_queue.zig` (контейнер и блоб), `src/resources.zig` (постановка в очередь, перенос, dump/load),
`src/consensus_driver.zig` (записи `delay`/`repeat`, тикер), `src/index.zig` (тик, доставка, разрыв соединения).

## 1. Что это

Очередь — часть применённого состояния (`state.IndexState.replay_queue`), а не кэш и не runtime-структура. Её содержимое
целиком определяется применёнными записями лога: две реплики, применившие одни и те же записи, держат побайтово равные
очереди в одном и том же порядке. Часы при применении не читаются.

Сессия попадает в очередь, когда лог говорит «эта сессия больше не активна, но её данные нужно будет компенсировать».
Обратный путь только один: запись `compensate` вынимает голову и заводит сессию заново под новым id.

## 2. Блоб

Блоб — единственный формат хранения очереди. Заголовок фиксирован, дальше идёт length-prefixed `SessionData`:

| Смещение       | Поле                                           |
| -------------- | ---------------------------------------------- |
| `[0, 8)`       | `retry_time`: срок, LE `u64` (ключ порядка)    |
| `[8, 24)`      | `session_id`: id сессии в очереди, LE `u128`   |
| `[24, 24 + k)` | `uvarint(sd_len)` + сами байты `SessionData`   |

`SessionData` (см. `Controller.encodeSessionData`):

| Поле             | Кодирование                     |
| ---------------- | ------------------------------- |
| `original_id`    | LE `u128`, 16 байт              |
| имя компенсатора | `uvarint(len)` + байты имени    |
| `retry_count`    | LE `u32`                        |
| `data`           | `uvarint(len)` + хранимые байты |

Хранимые байты — это чанки сессии вместе с их собственными префиксами длины: то же представление, что уходит в
`CompensationDelivery.payload`.

Имя компенсатора лежит по смещению `24 + uvarintLen(sd_len) + 16`; `replay_queue.compensatorOf` читает его из блоба
двумя `uvarint`-чтениями, без декодирования `SessionData`. Так же `retryCountOf` читает счётчик повторов.

Владение: `push` копирует блоб, `pop` и `removeSessionId` передают владение вызывающему, `deinit` освобождает остаток,
`snapshotHandles` только заимствует. Ничто в очереди не перекодируется при переносе.

## 3. Порядок

Порядок — числовая пара `(retry_time, session_id)`, а не `memcmp` по little-endian байтам: `0x0102` численно меньше
`0x0201`, а побайтовое сравнение сказало бы обратное. При равных сроках порядок задаёт `session_id`; это делает очередь
детерминированной даже когда один `capture` ставит несколько сессий в очередь с одним сроком.

`retry_time` — абсолютное время в наносекундах (`nowRealtimeNs`), поэтому оно переносимо между репликами и между
перезапусками. Очередь не хранит монотонное время: тикер сравнивает срок с часами сам.

## 4. Как сессия попадает в очередь

Все пути идут через применённую запись; при применении сроки не вычисляются и часы не читаются.

| Источник           | Запись                                                             | Срок                                              | `attempted`      |
| ------------------ | ------------------------------------------------------------------ | ------------------------------------------------- | ---------------- |
| клиент, `Repeat`   | `repeat{ session_id, retry_time, attempted }`                      | `now + timeout_secs` на авторе                    | `false`          |
| истечение пульса   | `repeat{ session_id, retry_time, attempted }`                      | `now + compensation_delay` автора                 | `delivery_started` |
| сорванная доставка | `repeat{ session_id, retry_time, attempted }`                      | `now + compensation_delay` автора                 | `delivery.started` |
| разрыв соединения  | `repeat{ session_id, retry_time, attempted }`                      | `now + compensation_delay` автора                 | `false`          |
| отказ хоста        | `Capture{ lost_host_id, host_id, host_state_id, n, retry_time }`   | `now + compensation_delay` автора записи          | `false`          |
| перенос очереди    | `CaptureCompensate{ lost_host_id, host_id, host_state_id, n }`     | срок не пересчитывается (`moveQueue`)             | нет              |

Единственная операция перехода активной сессии в очередь — `repeat{ session_id, retry_time, attempted }`.
`attempted = true` увеличивает `retry_count` saturating на единицу и только он: `delay` счётчик не трогает,
`close` сессию в очередь не ставит.

`repeat` берёт `retry_time` из собственного тела записи. Применение идёт через `Controller.applyIndexOp` →
`enqueueRepeatedSession`, которая кодирует `SessionData`, кладёт блоб в очередь, снимает сессию из `sessions` и
`order` и очищает runtime-владельца. `attempted = true` увеличивает `retry_count` только при применении к активной
локальной сессии. Стоящий в очереди блоб `repeat` не трогает и его срок не меняет; срок головы двигает только
`delay`. Сессия живёт либо в карте и списке, либо блобом в очереди, но не в двух местах сразу — поэтому `close`
обрабатывает оба места.

При `Capture` активные сессии первых `n` позиций `source.order` ставятся в очередь `enqueueCapturedSessions` с
`attempted = false` и общим сроком из записи, не увеличивая `retry_count`. Неактивные блобы переносит
`capture_compensate` через `moveQueue` байт-в-байт, без пересчёта срока.

Отказ `unknown_session`/`foreign_index` — исход применения, а не ошибка: запись остаётся в логе, все реплики читают
одинаковый ответ, а клиент получает `CommitX` с `CommitError`. Ни очередь, ни срок стоящего в ней блоба такой исход
не меняют.

## 5. `delay`

`Op.delay{ retry_time }` не создаёт, не удаляет и не трогает активные сессии: он переставляет срок уже стоящей головы.

`ReplayQueue.delayHead(retry_time)`:

1. пустая очередь — тихий no-op (на реплике применять нечего);
2. `retry_time` меньше или равен текущему сроку головы — `CorruptInput`: планировщик двигает срок только вперёд;
3. голова вынимается, восемь байт `[0, 8)` перезаписываются, блоб возвращается в очередь.

`SessionData` не декодируется и не перекодируется, `retry_count` не меняется. Стоимость — `O(log n)` и ни одной
аллокации на скан.

## 6. Тикер

Тикер — локальный механизм автора лога `(h, i)`, а не консенсусная операция. Он не пишет сам: он возвращает план из
одной записи, который `index.zig` немедленно коммитит (`compensationTick`, `commitPlans`).

- Период фиксирован — 500 мс (`wheel_tick_ns`), ключом конфига не является. Резерв `messages.WheelTickIdx`.
- Помимо тика, проход взводится применением записи своего лога: после применения следующая голова рассматривается сразу,
  не дожидаясь тика (`frame.wheel_due` → `onWheelDue`).
- В одном проходе принимается не больше одного решения, потому что очередь меняется только применением.

Проход `IndexLogic.onWheelTicker(host, view)`:

1. голова due (`retry_time <= now`) и не удержана защитой §7.4 — иначе `null`;
2. имя компенсатора читается из блоба, `cid = compensatorIdOf(name)`;
3. `cid == 0` (имени нет в реестре) — `close{ session_id }`;
4. есть пригодное подключение (`view.has_suitable`) — `compensate{ new_id, original_id }`;
5. есть свободный `addr_idx` (`view.free_addr`) — `delay{ now + compensator_delay }` и только после успешной постановки
   `CompensationRequest` в слот фронта;
6. иначе — `delay{ now + compensation_delay }`.

`new_id` — срез будущей записи, а не выдуманное число: id минтуется при применении. При `Backpressured` запись не
поставлена, голова и очередь не изменились, `CompensationRequest` не отправляется.

Защита от повторного планирования: после успешной постановки запоминается `last: { position, session_id }`; новый план
не ставится, пока `last.session_id` — голова и `log.statusAt(last.position).status == .none`. Проверка диапазона
обязательна: `statusAt` утверждает `head <= pos < tail`, а не возвращает `null`.

## 7. Выход из очереди и обратный путь

Голова выходит из очереди только записью:

- `compensate` — блоб вынимается, декодируется и заводится активной сессией под `new_id`; ошибка — `CorruptInput`
  (запись применена ровно один раз, значит блоб обязан быть);
- `close` — терминальное удаление, когда исчерпан `compensation_max_attempts`;
- `capture_compensate` — блоб уезжает в очередь захватчика, не меняя ни байта.

Дальше сессией занимается машина доставки (`docs/client-protocol-acceptance.md` §2): успешная доставка оставляет сессию
активной и ждёт `CloseSession`/`Repeat`; сорванная попытка возвращает её в очередь записью
`repeat{ attempted = delivery.started }`.

## 8. Перенос очереди

Половины терминального среза разведены по месту хранения, а не по состоянию сессии:

| Команда             | Источник          | Действие применения                                |
| ------------------- | ----------------- | -------------------------------------------------- |
| `Capture`           | `st.order`        | кодирует `SessionData` в блобы со сроком из записи и `attempted = false`; снимает сессии из `sessions`/`order` |
| `CaptureCompensate` | `st.replay_queue` | переносит блобы побайтово, срок не пересчитывает   |
| `CaptureFinish`     | —                 | требует пустыми `order` **и** `replay_queue`       |

`Controller.moveQueue(source, dest, count)` отказывает до первого переноса, если в источнике меньше `count`
(`CorruptInput`), затем `pop` головы источника → `push` в приёмник. Порядок сохраняется сам: он задан блобом.

Практическое следствие: переставленный список `conns` в конфиге меняет дайджест реестра, а перенос очереди — нет.
Перенос не зависит от `policy`/`backpressure` и не читает часы.

## 9. Долговечность

- `dumpIndexState` пишет секцию очереди в порядке `(retry_time, session_id)`, блобами как есть; `loadIndexState`
  отвергает секцию не в порядке очереди и отсутствующий хвост (`CorruptInput`).
- Снапшот и клон состояния (`cloneIndexState`) копируют очередь целиком; runtime-состояние (включая `state`) в дамп не
  входит.
- Перезапуск между постановкой в очередь и доставкой проверен тестом `a queued session is delivered after the index restarts`: дамп
  снимается после `repeat`, грузится в свежий набор, срок сохраняется, а доставка начинается с тика.

## 10. Чего очередь не делает

- Не хранит активные сессии: `repeat` и `capture` всегда снимают их из `sessions`/`order`.
- Не читает часы при применении и не пересчитывает срок при переносе.
- Не перекодирует блоб: `delay`, `capture_compensate` и `moveQueue` двигают байты.
- Не сканирует активные сессии и не владеет привязкой к соединению: постановку по разрыву соединения делает проход
  `drainClientConns` в `index.zig`, а по истечении пульса — колесо пульса. `CloseConn` и обрыв подключения
  переводят активные сессии этого соединения в очередь записью `repeat{ attempted = false }` в следующем проходе
  цикла; закрытие сокета само записей в лог не ставит. Teardown при остановке записей не ставит.
- Не является консенсусной операцией: тикер возвращает план, запись ставит драйвер.

## 11. Тесты

| Что                             | Тест                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| ------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| блоб и порядок                  | `blobOrder compares numerically, not byte-lexicographically`, `blobOrder breaks time ties by the session id`                                                                                                                                                                                                                                                                                                                                                              |
| владение и выборка              | `queue drains in tuple order and keeps ownership one-way`, `peek does not disturb the queue`                                                                                                                                                                                                                                                                                                                                                                              |
| имя и счётчик без декодирования | `compensatorOf and retryCountOf read without decoding`                                                                                                                                                                                                                                                                                                                                                                                                                    |
| `delay`                         | `delay moves the head without touching the session data`, `delay on an empty queue is a no-op`, `delay at or below the head time is corruption`                                                                                                                                                                                                                                                                                                                           |
| постановка в очередь и `attempted` | `repeat queues with the record's due time, not with now`, `repeat bumps retry_count only when the record says so`, `repeat leaves a queued blob and unknown or foreign sessions alone`, `a client repeat carries attempted false and leaves retry_count alone`, `a pulse expiry carries attempted from delivery_started`, `retry_count survives delay`                                                                                                                                                                                                                                                                                                                |
| доставка и разрыв               | `a delivery without a connection settles unstarted and never closes`, `a backpressured delivery settlement stays failed and retries`, `a commit error queues the session and counts one failed attempt`, `a closed connection repeats its active session with attempted false`, `a connection break queues at most one repeat per pass`, `a backpressured broken-owner repeat keeps the owner for the next pass`, `a live delivery is the only transition source on a broken connection`, `a snapshot session without an owner is not scanned on a connection break`, `teardown at stop places no repeat records`                                                                                                                                                                                                      |
| детерминизм                     | `two replicas apply one delay and keep the same order`, `two replicas capture one terminal slice into byte-equal queues`                                                                                                                                                                                                                                                                                                                                                  |
| перенос очереди                 | `a compensated capture moves blobs without decoding them`, `a capture does not skip a session that was queued before the isolation`, `an isolated host hands both halves of its slice to the capturer`, `a capture never bumps retry_count even when delivery started`                                                                                                                                                                                                     |
| тикер                           | `compensation resumes on the wheel ticker`, `the ticker asks for an address before it compensates`, `the ticker delays the head when the name has no free address`, `backpressure leaves the queue and the head untouched and asks for nothing`, `a second pass before the record applies plans nothing`, `an applied delay wakes the ticker without waiting for the tick`, `a head without a known compensator is closed`, `the ticker plans at most one record per pass` |
| дамп и загрузка                 | `dump and load preserve the queue order`, `an out-of-order queue section is rejected`, `dump and load round trip the whole data set`, `a queued session is delivered after the index restarts`                                                                                                                                                                                                                                                                                                                                           |
