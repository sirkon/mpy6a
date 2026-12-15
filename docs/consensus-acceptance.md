# Приёмка драйвера консенсуса mpy6a

Документ фиксирует приёмку `designs/consensus-driver-impl.md`, фаза P9. Он не переписывает дизайн
(`designs/consensus-driver.md`) и не подменяет `designs/consensus-driver-impl.md`: расхождения перечислены здесь.

Область приёмки — драйвер `IndexLogic` и его формы в `src/state.zig`, `src/resources.zig`, `src/cluster_transport.zig`.
Клиентский протокол, канал «фронт ↔ индекс» и диспетчер `IndexInbox` в область не входят (impl §1, §16); строки
инвариантов, которые целиком лежат в этом канале, отмечены явным аргументом и открытым пунктом.

Прогон: `zig build test`, `zig build check`. Обе команды зелёные на момент приёмки.

## 1. Матрица отказов

| Инъекция                 | Тест                                                                  | Что проверяется                                                                                                              |
| ------------------------ | --------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------- |
| Смерть линка в полёте    | `a link death in flight rejects by delivery loss`                     | завершение отправки не голос; две потери надежды отклоняют позицию; повторная потеря не двоит счётчик; состояние не меняется |
| Смерть линка в полёте    | `a placement below the quorum is counted as delivery loss`            | при `1 + placed < q` позиция отклонена сразу, никто её не ждёт, в конверт она не попадёт                                     |
| Смерть линка в полёте    | `an explicit terminal verdict rejects the position`                   | явный отказ зеркала терминален, поздний `confirmed` его не перерешает                                                        |
| Смерть линка в полёте    | `a non-terminal update keeps the task alive`                          | `rejected_update_yourself` не терминален, задача живёт до подтверждения                                                      |
| Рестарт хоста            | `a host restart drops the old epoch's in-flight positions`            | позиция прошлой эпохи не переживает `restartFinalized`; запоздавшие события её не находят; новая операция принимается        |
| Рестарт хоста            | `host restart passes through all four branches`                       | самоизоляция, ожидание `CaptureFinish`, финализация и возврат к пользовательским операциям                                   |
| Полное кольцо            | `a full ring refuses before writing and keeps the accepted positions` | отказ до записи; `tail` и пул буферов не двигаются; принятые позиции остаются `none`; после решений кольцо открывается       |
| Полное кольцо            | `the ring boundary refuses with Backpressured and writes nothing`     | отказ не расходует номер среза и не трогает состояние                                                                        |
| Полное кольцо            | `a base that would need the reserve is deferred`                      | `Base`, которому нужен резерв под материальную запись, не пишется; операция получает `error.Backpressured`                   |
| Медленный кворум         | `a slow quorum holds the applied head`                                | голова не применяется до вердикта; счётчик ждущих растёт; после подтверждения применяются обе записи в порядке срезов        |
| Дубли и переупорядочение | `duplicate and reordered decisions converge`                          | решения в обратном порядке и повтор не двигают числа; применение идёт по порядку срезов                                      |
| Дубли и переупорядочение | `an envelope applies its bits in slice order`                         | биты конверта применяются разом и в порядке срезов; отказ в середине не обгоняет голову                                      |
| Дубли и переупорядочение | `random accept vote and loss scripts match the reference model`       | маска подтверждений идемпотентна; кворум собирается числами                                                                  |

Модель чисел отдельно проверена свойством `random accept vote and loss scripts match the reference model` в
`src/state.zig`: случайные голоса, потери и дубли совпадают с эталонной моделью.

## 2. Счётчики

Счётчики живут рядом с логом (`state.Counters`) и только в памяти; метрик и отдельной подсистемы нет. Они кумулятивны на
процесс и не откатываются при смене эпохи: это наблюдательные числа, а не состояние протокола.

| Поле                        | Смысл                                                                                                                                             |
| --------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------- |
| `positions_awaiting_quorum` | сколько принятых позиций реально встали ждать кворум: запись, оставшаяся `none` после `notePlaced` (в `dev` и для `Nop`/`Base` счётчик не растёт) |
| `rejected_by_explicit_vote` | сколько позиций получили терминальный явный отказ зеркала (`rejected_you_are_late`, `data_integrity_violated` и т.п.)                             |
| `rejected_by_delivery_loss` | сколько позиций отклонено из-за недостижимости кворума: при приёме (`1 + placed < q`) или потерей последней нужной задачи                         |

Числа пишутся в лог одним вызовом `IndexLogic.logCounters(logger)` (по записи на лог). Тест
`counters are emitted to the log` проводит реальные приём, явный отказ и две потери, а затем проверяет, что все три поля
доезжают до логгера. Вызов принадлежит батчевому циклу индекса; сам цикл подключён работой C7 клиентского протокола
(`index.zig:finishBatch`), поэтому шов вызывается из него, а не только из теста.

## 3. Инварианты I1-I24

| #   | Покрытие                                                                                                                                                                                                                                                                                                                 |
| --- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| I1  | Аргумент: у `IndexLogic` нет ручки приёма чужой записи, `decodeLogBody` только читает; репликация чужой записи и голос — в `index.zig` (`onRecordFrame`, `voteOnRecord`, `publish`). `two competing isolations do not gather two quorums`, `a client create is recorded through the driver and applied on every replica` |
| I2  | `an explicit terminal verdict rejects the position`, `a non-terminal update keeps the task alive`, `a placement below the quorum is counted as delivery loss`, `a link death in flight rejects by delivery loss`; `Nop`/`Base` решаются по типу в `commitMutation`                                                       |
| I3  | `duplicate and reordered decisions converge`, `an envelope applies its bits in slice order`, `a slow quorum holds the applied head`                                                                                                                                                                                      |
| I4  | `a slow quorum holds the applied head`, `a full ring refuses before writing and keeps the accepted positions` (носитель покрывает применённый префикс и открывает кольцо)                                                                                                                                                |
| I5  | `the ring boundary refuses with Backpressured and writes nothing`, `a full ring refuses before writing and keeps the accepted positions`, `a base that would need the reserve is deferred`                                                                                                                               |
| I6  | `duplicate and reordered decisions converge`, `an envelope applies its bits in slice order`, `a slow quorum holds the applied head`                                                                                                                                                                                      |
| I7  | `an applied slice is never above S_final`; аргумент: `advanceApply` держит `Isolate` до `states[host].state >= S_final`                                                                                                                                                                                                  |
| I8  | `an operation on a session of another epoch is refused before the log`, `an applied slice is never above S_final`, `the epoch rises exactly once`                                                                                                                                                                        |
| I9  | Аргумент: `admit` отказывает неизвестному и чужоэпоховому `session_id` до лога. Переходы `ExpectOp → ExpectConsensus → ExpectAcceptedFlush` — клиентский диспетчер, вне области P9 (§16)                                                                                                                                 |
| I10 | `each session is captured exactly once in order`, `competing capture commands do not make two quorums`, `a rejected command does not move the position`                                                                                                                                                                  |
| I11 | `a full ring refuses before writing and keeps the accepted positions`: носитель строится в конце батча без клиентского трафика                                                                                                                                                                                           |
| I12 | `compensation resumes on the wheel ticker`, `a refused op can be retried in the same session`                                                                                                                                                                                                                            |
| I13 | `two competing isolations do not gather two quorums`, `the epoch rises exactly once`, `an applied slice is never above S_final`                                                                                                                                                                                          |
| I14 | `a slow quorum holds the applied head`; аргумент: `advanceApply` применяет мутирующую запись только при известном вердикте преемника                                                                                                                                                                                     |
| I15 | `a base appears under a continuous stream`, `the horizon is monotone`, `a base that would need the reserve is deferred`, `chain history survives until capture finish and the horizons`                                                                                                                                  |
| I16 | `chain history survives until capture finish and the horizons`, `truncation never cuts an undecided isolation`, `dump and load roundtrip every new section`, `a snapshot without the new tail is rejected as corrupt`                                                                                                    |
| I17 | Аргумент: `classify(session, terminal)` — чистая функция терминального среза; `each session is captured exactly once in order`                                                                                                                                                                                           |
| I18 | Аргумент: событие смены владельца удалено (§15), захват ставит активные сессии в очередь записью `capture` с `retry_time` и `attempted = false`; `a live capture lands in the capturer's queue with the record's due time`, `a capture never bumps retry_count even when delivery started`                                                                      |
| I19 | `a foreign log tail replay skips slices at or below applied`, `truncation never cuts an undecided isolation`, `a cold start equals continuous operation`                                                                                                                                                                 |
| I20 | `a full ring refuses before writing and keeps the accepted positions`, `the ring boundary refuses with Backpressured and writes nothing`                                                                                                                                                                                 |
| I21 | `ring keeps tail minus head at most N`, `a bit is set once`, `none never enters an envelope`, `an envelope applies its bits in slice order`                                                                                                                                                                              |
| I22 | `random accept vote and loss scripts match the reference model`, `a link death in flight rejects by delivery loss`, `a placement below the quorum is counted as delivery loss`                                                                                                                                           |
| I23 | `duplicate and reordered decisions converge`, `an envelope applies its bits in slice order`; аргумент: `envelopeCount`/`envelopeBits` читают статусы один раз при построении конверта                                                                                                                                    |
| I24 | Аргумент: клиентский ответ в этой работе не кодируется (impl §1, §16), поэтому ответ не может обогнать flush; переходы сессии и `onFlush` принадлежат каналу «фронт ↔ индекс»                                                                                                                                            |

## 4. Сверка документов (11.1-11.15)

Сверены `docs/consensus.md`, `docs/consensus-network-protocol.md`, `docs/shard-arch-hld.md`. Сами документы в этой фазе
не правятся: расхождения собраны здесь.

| #   | Состояние   | Что именно                                                                                                                                                                                                                                                                            |
| --- | ----------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | закрыто     | `CommitEnvelope` несёт `start_state_idx` и явный `no_of_decisions`; `0` означает отсутствие конверта; хвостовые биты нулевые и игнорируются                                                                                                                                           |
| 2   | расхождение | `docs/consensus.md` всё ещё описывает `Capture(hostStateIdx, offset, head, seconds)` и `Isolate(hostStateIdx)`; канон — `Isolate{host_id, lost_host_state_id}` и `Capture{lost_host_id, host_id, host_state_id, n}` без `offset` и `timeout_seconds` (поле снято и с провода)         |
| 3   | расхождение | `docs/shard-arch-hld.md:55-61` и `docs/consensus.md:58` описывают `SessionID` как `host: u8 \| epoch: u56 \| index: u64`; канон `src/state.zig` — `host: u8 \| index_id: u16 \| epoch: u40 \| index: u64`                                                                             |
| 4   | расхождение | `docs/shard-arch-hld.md:121-124` называет четыре состояния сессии; в коде их три: `ExpectOp`, `ExpectConsensus`, `ExpectAcceptedFlush`                                                                                                                                                |
| 5   | расхождение | `docs/consensus-network-protocol.md` описывает `Ack`/`Nack` как отдельные операции; в коде голос это `Decision`-фрейм с `state_id` и `DecisionKind`, вердикт едет в конверте                                                                                                          |
| 6   | закрыто     | `CaptureFinish` и `CaptureFinalize` — одна операция; канон имени `CaptureFinish`                                                                                                                                                                                                      |
| 7   | закрыто     | `OP_BASE = 0x2B`, `BasePayload.frontier[F]`, ключи `ring_ops_exponent`, `base_interval`, `isolation_window_ms`, `compensation_delay`                                                                                                                                                  |
| 8   | закрыто     | Отложенное применение: `decided_head`, `applied_head`, `pending` (глубина один)                                                                                                                                                                                                       |
| 9   | закрыто     | Реестр изоляций `state.IsolationRegistry` на лог, в снапшоте и при восстановлении                                                                                                                                                                                                     |
| 10  | принято     | Отдельного `DecisionKind` для конкурирующей команды цепочки нет: конкурирующая и уже рассматриваемая изоляции дают `rejected_already_isolated`, конкурирующая команда захвата — `rejected_you_are_late`. Различать причину кворуму не нужно, а новый вид расширил бы кодек без выгоды |
| 11  | расхождение | `docs/consensus.md` не описывает `Base`, отложенное применение, реестр изоляций и хранение истории цепочек                                                                                                                                                                            |
| 12  | закрыто     | `error.Backpressured` (отказ приёма, номер среза не израсходован) отделён от транспортного `error.Backpressure`                                                                                                                                                                       |
| 13  | закрыто     | `OpStatus`, кольцо статусов с `head`/`tail`, маска подтверждений и `hopes` живут рядом со статусом                                                                                                                                                                                    |
| 14  | открыто     | `frame_send` (`src/slots.zig`) не несёт позицию операции; драйвер получает `position` аргументом события. Поле в слоте ещё не добавлено                                                                                                                                               |
| 15  | закрыто     | Режим выводится из `config.cluster`; отдельного ключа нет; в `dev` статус всегда `committed`, конвертов и задач довоза нет                                                                                                                                                            |
| 16  | расхождение | Payload-ы `docs/consensus-network-protocol.md` не совпадают с `cluster_transport`: `Isolate{HostID}` вместо `{host_id, lost_host_state_id}`, `Compensate{HostID, Count}` вместо `{new_id, original_id}`, `Create` с `SessionID` вместо `compensator + payload`                        |
| 17  | расхождение | `docs/consensus-network-protocol.md` не описывает `Capture`, `CaptureCompensate`, `CaptureFinish`, `Base`, `Nop`, `Decision`, `CommitEnvelope`, разбор кадра через `FrameView`, greet/reply и `ring_ops_exponent`                                                                     |
| 18  | расхождение | `docs/consensus.md` не описывает `Compensate`, а команду повтора называет `RestartIn`/`Restart`; канон — `repeat{session_id, retry_time, attempted}` и `compensate{new_id, original_id}`                                                                                                    |

Дополнительные расхождения, уже принятые реализацией (impl §15): захват ставит сессии в очередь, а не активирует их; события
смены владельца нет; `Capture.timeout_seconds` удалён в пользу `compensation_delay`; `VERSION` и `SNAPSHOT_VERSION`
остались `1`.

## 5. Найдено и исправлено при приёмке

- **`Capture.timeout_seconds` снят с провода.** Поле осталось от ранней редакции: `LogOp.capture` его не несёт, задержка
  берётся из `compensation_delay`. `CapturePayload`, кодек и ожидаемые длины (22 байта) приведены к impl §15.
- **Покрытие статусного кольца.** `buildCarrier` раньше отказывался строить носитель при `status.head <= applied_head`.
  В непрерывном потоке это оставляло применённый, но не доставленный префикс в кольце навсегда: `status.head` не
  двигался, и после `N` позиций лог упирался в `error.Backpressured`. Теперь носитель покрывает ровно применённый и ещё
  не доставленный префикс (`min(envelopeCount, applied_head - head + 1)`); тест
  `a full ring refuses before writing and keeps the accepted positions` проверяет, что после решений и одного носителя
  кольцо снова принимает запись.
- **`Base` пишется драйвером.** `onMutation` планирует `Base` перед материальной записью, когда истёк `base_interval`;
  `PlanSeq` из двух записей проверяет обе позиции на границу `голова + N - 2`. `Base` в резерв не попадает, потому что
  конверта не несёт; материальная запись получает `error.Backpressured`.
- **`Base` в `dev`.** `applyPlan` устанавливает карту горизонтов и в `dev`-пути, иначе `dev` и `cluster` расходились бы
  по `horizon()` и снапшоту.
- **Монотонность горизонта.** `installBase` игнорирует `Base` со срезом не выше уже установленного; тест
  `the horizon is monotone` проверяет это на уровне `horizon()`.
- **Компенсация и `Base`.** `onWheelTicker` теперь возвращает `PlanSeq`: если перед `Compensate` нужен `Base`, `new_id`
  считается как следующий срез после `Base`, а вызывающий пишет обе записи.
- **`Log.base_seq`.** Планировщику нужен курсор последнего запланированного `Base`, иначе при неразрешённой голове
  `Base` планировался бы каждый батч. Курсор не снапшотится и выводится из `log.base.slice` при установке.

## 6. Открытые пункты

Это не блокеры драйверной части P9, а границы, которые видны приёмке и относятся к следующим темам. Первый пункт закрыт
работой C7 клиентского протокола, остальные открыты:

- **Закрыто (C7).** `src/index.zig` создаёт `IndexLogic` в `run`, разбирает консенсусные кадры через `FrameView` и ведёт
  батчевый цикл: `onRecordFrame`/`onDecisionFrame` — приём, `finishBatch` — применение и носитель. Запись едет по
  проводу собственным телом лога, поэтому срок, вычисленный автором, не пересчитывается на репликах; оп-код
  `OP_DELAY` (`0x2C`) добавлен для записи сдвига срока головы, `repeat` едет телом записи, а `0x2D` остаётся
  незанятым. `Op`-пейлоады
  `cluster_transport` для остальных видов записей остаются неиспользуемыми: тело записи — её канон.
- Переходы состояний сессии (`ExpectOp → ExpectConsensus → ExpectAcceptedFlush`), `onFlush` и клиентский ответ не
  реализованы: это клиентский протокол и диспетчер `IndexInbox` (impl §1, §16).
- `frame_send` несёт `record: ?slots.PlacedRecord` (пункт 11.14): завершение отправки записи приходит в драйвер как
  `onSendDone`, потеря — как `onLostTask`.
- `onMutation` не прикладывает разрешённый конверт к материальной записи: биты уезжают только в носителях `Nop`. Это
  оптимизация доставки, а не корректность; после исправления покрытия кольцо не застревает.
- Правило «зависимость выше фронтьера — сначала новый `Base`» не реализовано: в `LogOp` нет поля зависимости, и драйвер
  не различает такие записи. Частота `Base` пишется по `base_interval`, `Base` не несёт конверта.
- Инициатор изоляции по `isolation_window_ms` не реализован: команду по-прежнему ставит только планировщик. Репликация
  записей и голосов теперь есть (`index.zig`), но довоза решений за отставшую реплику и догона через `OP_DELIVER_LOG`
  нет: дыра в позициях только логируется (`consensus record gap`).
