# План рефакторинга: удаление динамических колбеков из `io_uring`-контура

## Цель

Убрать из проактивного цикла исполнения Индекса все динамические колбеки (`*const fn` с
`?*anyopaque`), заменив их на явные машины состояний и прямую передачу директив между модулями.

**Индикатор готовности:** полное отсутствие полей и параметров типа `*const fn` и `?*anyopaque` в
`wal.zig`, `consensus_driver.zig`, `snapshot.zig` и `index.zig`, а также удаление костылей
жизненного цикла слотов (`holdRetiredSlot` / `releaseHeldSlot`).

---

## 1. Удаление `consensus_driver.TickerView` (`WheelView`)

### Проблема

`consensus_driver.IndexLogic.onWheelTicker` принимает vtable `TickerView` из трёх указателей на
функции (`has_suitable`, `free_addr`, `request_addr`) и `ctx: *anyopaque`, чтобы изнутри
планировщика опрашивать пул соединений Индекса и отправлять `CompensationRequest` через `MSG_RING`.

### Целевой дизайн

Разделить инспекцию головы очереди компенсации и планирование записи в лог:

1. В `consensus_driver.zig` удалить структуру `TickerView`.
2. Добавить метод инспекции головы очереди `peekDueHead(self: *Self, host: u8) ?DueHead` (возвращает
   `compensator_id: u16` и `session_id: u128`, если голова очереди созрела по времени и готова к
   обработке).
3. Изменить сигнатуру `onWheelTicker` так, чтобы она принимала булев флаг доступности соединения
   вместо vtable:
   ```zig
   pub fn onWheelTicker(self: *Self, host: u8, has_suitable_conn: bool) !?PlanList
   ```
4. В `index.zig` (`compensationTick`) перенести оркестрацию на верхний уровень:
   ```zig
   fn compensationTick(frame: *Frame) void {
       const logic = frame.logic orelse return;
       const host = wheelHost(frame);

       const head = logic.peekDueHead(host) orelse return;
       const has_conn = suitableConn(frame, head.compensator_id);
       if (!has_conn) {
           if (freeAddress(frame, head.compensator_id)) |addr_idx| {
               requestAddress(frame, head.compensator_id, addr_idx);
           }
       }

       const planned = logic.onWheelTicker(host, has_conn) catch |err| {
           switch (err) {
               error.Backpressured => {},
               else => frame.logger.logger.err("wheel ticker planning failed", .{
                   .ring_idx = frame.ring_idx,
                   .err = @errorName(err),
               }),
           }
           return;
       };
       const plans = planned orelse return;
       commitPlans(frame, host, plans.slice());
       answerReady(frame);
   }
   ```

### Что удаляется

- `consensus_driver.TickerView`
- `index.WheelView` и обёртки `hasSuitable`, `freeAddr`, `requestAddr` с
  `@ptrCast(@alignCast(ctx))`.

---

## 2. Удаление `wal.FlushSink` и `WalFlushSink`

### Проблема

`WalWriteFile` сам владеет логикой отправки SQE и ретайринга слотов `RingSlots` через vtable
`FlushSink` (`room`, `submit`, `ctx: ?*anyopaque`). Из-за этого в `index.zig` появился костыль
`holdRetiredSlot` / `releaseHeldSlot` со слотом `.idle`, предотвращающий двойной `slots.del()` при
завершении `wal_flush`.

### Целевой дизайн

`WalWriteFile` становится чистым конечным автоматом над кольцом буферов батареи и ничего не знает о
`zigring.StreamSQ`, `slots.RingSlots` и `zigring.CQE`.

1. В `wal.zig` ввести описание операции сброса и результат её выполнения:
   ```zig
   pub const FlushOp = struct {
       ordinal: u64,
       offset: u64,
       data: []const u8,
   };

   pub const FlushDone = union(enum) {
       ok: u64,
       err: std.os.linux.E,
   };
   ```
2. В `WalWriteFile`:
   - Добавить поле `inflight_count: u32 = 0`.
   - Заменить `driveFlush()` / `submitFlush()` на метод выдачи намерения:
     ```zig
     pub fn nextFlush(self: *Self) ?FlushOp {
         if (self.faulted or self.flush_in_flight) return null;
         if (!self.isFilled(self.flushed_upto)) {
             self.flush_pending = false;
             return null;
         }
         const count = self.flushRun();
         std.debug.assert(count != 0);
         self.flush_in_flight = true;
         self.flush_pending = false;
         self.inflight_count = count;
         const data = self.runData(self.flushed_upto, count);
         return .{
             .ordinal = self.flushed_upto,
             .offset = self.flushed_upto * @as(u64, self.lba),
             .data = data,
         };
     }
     ```
   - Заменить `flushResult(cqe: zigring.CQE)` на `onFlushDone(self: *Self, res: FlushDone) void`:
     ```zig
     pub fn onFlushDone(self: *Self, res: FlushDone) void {
         std.debug.assert(self.flush_in_flight);
         const count = self.inflight_count;
         self.inflight_count = 0;
         switch (res) {
             .err => |errno| self.fault(errno),
             .ok => |wrote| {
                 if (wrote != @as(u64, count) * self.lba) {
                     self.fault(.IO);
                     return;
                 }
                 for (0..count) |_| self.retireOne();
                 self.flush_in_flight = false;
             },
         }
     }
     ```
   - Для pre-check перед `write()` в `WalWriteFile.write` заменить `flushRoom()` на проверку того,
     потребует ли запись запуска нового сброса
     (`pub fn wouldFlush(self: *const Self, data_len: usize) bool`), чтобы вызывающий код на кольце
     мог заранее проверить `slots.hasFree()` и `stream.hasRoom()`.
3. В `index.zig` (и `snapshot.zig`) вынести постановку SQE в явный хелпер
   `pumpWalFlush(frame, writer)`:
   ```zig
   pub fn pumpWalFlush(frame: *Frame, writer: *wal.WalWriteFile) void {
       const op = writer.nextFlush() orelse return;
       const task_idx = frame.ring.slots.add(.{ .wal_flush = .{ .writer = writer } }) catch {
           writer.parkFlush();
           return;
       };
       frame.ring.sqstream.pushWriteOffset(
           res_handle.borrow(&writer.fd),
           task_idx,
           op.offset,
           op.data.ptr,
           op.data.len,
           .{},
           std.os.linux.RWF.DSYNC,
       ) orelse {
           frame.ring.slots.del(task_idx);
           writer.parkFlush();
           return;
       };
       frame.ring.sqstream.commit() catch {
           frame.ring.slots.del(task_idx);
           writer.fault(.IO);
       };
   }
   ```
4. В `index.zig` упростить `onWalFlush`:
   ```zig
   fn onWalFlush(frame: *Frame, writer: *wal.WalWriteFile, res: wal.FlushDone) void {
       writer.onFlushDone(res);
       pumpWalFlush(frame, writer);
       frame.snap.onFlush(frame.host(), writer);
       frame.snap.onWriterFault(frame.host(), writer);
   }
   ```

### Что удаляется

- `wal.FlushSink`, `wal.WalFlushSink`, `wal.TestSink`
- Поля `sink`, `stream`, `ring_sink` в `wal.WalWriteFile`
- `index.walCQE`, `index.holdRetiredSlot`, `index.releaseHeldSlot`, `index.ParkOnceSink`,
  `index.J2FileSink`
- Костыльный тег `.idle` в `slots.TaskCtx` (если нигде больше не используется).

---

## 3. Удаление `wal.ReadSink`

### Проблема

`FileReadProcess` принимает `ReadSink` (`apply: *const fn(ctx: ?*anyopaque, ...)`) и вызывает его из
глубины `parse()`, что связывает парсинг фреймов в блоке с бизнес-логикой реплея через стирание
типов.

### Целевой дизайн

Перевести `FileReadProcess` в модель пошагового парсера (pull-итератора), возвращающего очередную
запись из загруженного блока, а чтение блоков с диска оставить снаружи в `snapshot.zig` /
`index.zig`.

1. В `wal.zig` определить структуру декодированной записи:
   ```zig
   pub const Record = struct {
       state_idx: u128,
       op: []const u8,
   };
   ```
2. В `FileReadProcess`:
   - Добавить поле `parse_pos: usize = 0` и `parse_limit: usize = 0` (сбрасываются в `consume()` при
     загрузке нового блока).
   - Убрать `sink: ReadSink` из `FileReadProcess` и `WalReadFile.beginRead`.
   - Заменить `parse()` + `deliver()` на метод `nextRecord(self: *Self) !?Record`:
     ```zig
     pub fn nextRecord(self: *Self) !?Record {
         while (self.parse_pos < self.parse_limit) {
             const record = decodeRecord(self.buf[self.parse_pos..self.parse_limit]) catch {
                 if (self.avail != BLOCK or !closedBlock(self.buf[0..self.avail])) {
                     self.done = true;
                 }
                 self.parse_pos = self.parse_limit;
                 return null;
             };
             self.parse_pos += record.len;
             switch (self.task) {
                 .read_all => {},
                 .seek_then_read => |target| if (record.state_idx < target) continue,
             }
             return .{ .state_idx = record.state_idx, .op = record.op };
         }
         return null;
     }
     ```
   - Убрать `FileReadProcess.Io`, `arm()`, `ringRead()`, `onCQE()`, `drive()`, `pread()` из
     `wal.zig` — `FileReadProcess` оперирует только методами `advance() -> ?Request`,
     `consume(got: usize)` и `nextRecord() -> !?Record`.
3. В `snapshot.zig` и `index.zig` (`onWalRead`) цикл чтения управляет `StreamSQ` и `RingSlots`
   напрямую, вычитывая все записи из блока через `while (try process.nextRecord()) |rec| { ... }`
   перед вызовом `process.advance()`.

### Что удаляется

- `wal.ReadSink`
- `wal.FileReadProcess.Io`, `arm`, `ringRead`, `onCQE`, `drive`, `pread`
- `index.Replay` (тестовый адаптер в `index.zig`).

---

## 4. Удаление тестового хука `persist_hook` из `WalWriteFile`

### Проблема

В `WalWriteFile` присутствует поле
`persist_hook: ?*const fn (writer: *Self, header: *BufferHeader) void = null`, используемое только в
тестах (`PublishLog`).

### Целевой дизайн

1. В `wal.zig` сделать `PublishLog` обычной структурой с методом
   `pub fn record(self: *PublishLog, header: *const BufferHeader) void`.
2. В `WalWriteFile` заменить `persist_hook` на `publish_log: ?*PublishLog = null`.
3. В `persistHeader`:
   ```zig
   if (self.publish_log) |log| log.record(header);
   ```

## Порядок выполнения работ

1. **Шаг 1 (`consensus_driver.zig` + `index.zig`):** Выпилить `TickerView` и `WheelView`, перевести
   `compensationTick` на `peekDueHead` + `onWheelTicker(host, has_conn)`. Прогнать тесты
   `consensus_driver` и `index`.
2. **Шаг 2 (`wal.zig` + `snapshot.zig` + `index.zig`):** Перевести `WalWriteFile` на `nextFlush()` /
   `onFlushDone()` / `wouldFlush()`. Внедрить `pumpWalFlush`, удалить `FlushSink`, `WalFlushSink`,
   `holdRetiredSlot`, `releaseHeldSlot` и `walCQE`. Заменить `persist_hook` на `publish_log`.
   Прогнать тесты `wal`, `snapshot`, `index`.
3. **Шаг 3 (`wal.zig` + `snapshot.zig` + `index.zig`):** Перевести `FileReadProcess` на
   `nextRecord()`, перенести постановку `pushReadOffset` в `snapshot.zig` / `index.zig`, удалить
   `ReadSink` и остатки `walCQE`. Прогнать весь набор тестов.
4. **Финальная проверка:** Выполнить поиск по кодовой базе (`*const fn`, `anyopaque`) в `src/` и
   убедиться, что в runtime-коде не осталось ни одного динамического колбека.
