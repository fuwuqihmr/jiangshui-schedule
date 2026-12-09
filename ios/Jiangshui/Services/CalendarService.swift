// 【这个文件干什么】把课表写成系统日历事件，也能删掉之前写入的事件；网页点“同步/移除/检查权限”时用到。
// 【它和谁配合】iOS EventKit 与网页 calendar 按钮；App 只当“抄写员”，不会反过来改课表。
// 【注意】iOS 事件 ID 是字符串，Android 是数据库行号；JSON 字段形状保持一致。
// 【颜色】iOS 事件不能单独设色；考试写红色子日历，实验课写蓝色子日历，普通课留在基础日历。
import Foundation
import EventKit
import UIKit
/// Port of android/app/src/main/java/cn/local/tomorrow/CalendarSync.java.
/// Android talks to a system calendar provider; iOS uses EventKit. The JSON shape and CALENDAR_*
/// codes are preserved. eventIds are EKEvent.eventIdentifier strings, not Android row ids.
/// 系统日历同步器：检查权限、创建“江水课表”日历、按事件去重写入/删除。
final class CalendarService: CalendarSyncing {
    // 在系统日历里新建的日历名字；用户会在日历 App 的账户列表里看到它。
    static let calendarName = "江水课表"
    // 考试/实验课各自一个日历；iOS 事件颜色跟随所在日历，不能给单条事件设色。
    static let examCalendarName = "江水课表·考试"
    static let labCalendarName = "江水课表·实验"
    // 课程时间统一按北京时间解释，避免手机时区变化后课程漂移。
    static let timeZoneName = "Asia/Shanghai"
    // 一次最多写 5000 条课程；超过就拒绝，防止网页传异常数据把系统日历塞爆。
    static let eventLimit = 5000
    // EventKit 的入口对象，所有日历/事件操作都通过它完成。
    private let store = EKEventStore()
    private let defaults: UserDefaults
    // UserDefaults 键：记录是否弹过权限框、上次写入的事件 ID、日历 ID 和同步统计。
    private let askedKey = "calendar-sync.permissionAsked"
    private let idsKey = "calendar-sync.eventIds"
    private let calendarIdKey = "calendar-sync.calendarId"
    private let lastSyncKey = "calendar-sync.lastSyncAt"
    private let lastCountKey = "calendar-sync.lastEventCount"
    private let lastSemesterKey = "calendar-sync.lastSemesterId"
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }
    // MARK: - Status
    /// 返回日历状态：EventKit 是否可用、目标日历是否可写、权限、上次同步时间、事件数、学期和日历 ID。
    /// 注意：available 只表示“系统有 EventKit”，不表示“已经建好日历”；后者看 writable 和 calendarId。
    func status() -> JSONObject {
        let permission = permissionState()
        let calendar = permission == "granted" ? findCalendar() : nil
        return ["available": true,
                "writable": calendar?.allowsContentModifications ?? false,
                "permission": permission,
                "lastSyncAt": textOrNull(defaults.string(forKey: lastSyncKey)),
                "lastEventCount": defaults.integer(forKey: lastCountKey),
                "lastSemesterId": textOrNull(defaults.string(forKey: lastSemesterKey)),
                "calendarId": textOrNull(calendar?.calendarIdentifier)]
    }
    /// 构造 Android 同款错误对象 {ok:false, code, message}，网页按 code 做判断。
    func error(code: String, message: String) -> JSONObject {
        return ["ok": false, "code": code, "message": message]
    }
    // MARK: - Sync
    /// 同步课表：先校验最多 5000 条和每条字段，再申请权限、找/建日历。
    /// 然后删掉上次写入的旧事件，逐条写入新事件；中途失败会尽量回滚已写部分。
    /// 成功返回 written/deleted/failed/skipped/calendarId/lastSyncAt/lastEventCount。
    func sync(payload: JSONObject) async throws -> JSONObject {
        let eventsValue = payload["events"]
        guard let rows = JSONCompat.array(eventsValue),
              rows.count <= CalendarService.eventLimit else {
            return error(code: "CALENDAR_INVALID_EVENT", message: "写入数据无效或课程数量过多")
        }
        var parsed: [RawEvent] = []
        for row in rows {
            guard let object = JSONCompat.object(row) else {
                return error(code: "CALENDAR_INVALID_EVENT", message: "写入数据中有无效课程")
            }
            let title = object.optString("title").trimmingCharacters(in: .whitespacesAndNewlines)
            let location = object.optString("location").trimmingCharacters(
                in: .whitespacesAndNewlines)
            let description = object.optString("description").trimmingCharacters(
                in: .whitespacesAndNewlines)
            let start = object.optInt64("startMillis", Int64.min)
            let end = object.optInt64("endMillis", Int64.min)
            let key = object.optString("key")
            var category = "base"
            if object.optBool("exam") { category = "exam" }
            else if object.optBool("lab") || key.contains("/lab-") { category = "lab" }
            if title.isEmpty || javaLength(title) > 200 || javaLength(location) > 200 ||
                javaLength(description) > 1000 || start == Int64.min || end <= start {
                return error(code: "CALENDAR_INVALID_EVENT", message: "写入数据中有无效课程")
            }
            parsed.append(RawEvent(title: title, location: location, notes: description,
                                   start: start, end: end, category: category))
        }
        let semesterId = payload.optString("semesterId")
        guard await ensureAccess(writeMessage: "需要日历权限才能写入，请在系统设置中允许") else {
            return error(code: "CALENDAR_PERMISSION_DENIED", message: "需要日历权限才能写入，请在系统设置中允许")
        }
        guard let calendar = ensureCalendar() else {
            // 没有任何可尝试的源才算“无系统日历”；有源但建不出来按“不可写”处理，和 Android 一致。
            if candidateSources().isEmpty {
                return error(code: "CALENDAR_UNAVAILABLE", message: "本机没有可用的系统日历应用")
            }
            return error(code: "CALENDAR_NOT_WRITABLE", message: "系统日历当前不可写，请换一个本地日历账户")
        }
        guard calendar.allowsContentModifications else {
            CalendarService.logFailure("not-writable")
            return error(code: "CALENDAR_NOT_WRITABLE", message: "系统日历当前不可写，请换一个本地日历账户")
        }
        // 只有本次确有考试/实验课时才建类别日历；失败会回退 base，不阻断同步。
        let wantsExam = parsed.contains { $0.category == "exam" }
        let wantsLab = parsed.contains { $0.category == "lab" }
        let examCalendar = wantsExam ? categoryCalendar("exam", base: calendar) : nil
        let labCalendar = wantsLab ? categoryCalendar("lab", base: calendar) : nil
        let oldIds = savedEventIds()
        let removal = removeEvents(oldIds)
        if removal.failed > 0 {
            saveEventIds(removal.remaining)
            CalendarService.logFailure("remove-old")
            return errorWithCounts(code: "CALENDAR_WRITE_FAILED",
                                   message: "清理旧事件失败：成功 " + String(removal.success) + " 条，失败 " +
                                       String(removal.failed) + " 条，请稍后重试",
                                   written: 0, deleted: removal.success, failed: removal.failed,
                                   extra: ["remainingEventIds": removal.remaining.count])
        }
        var writtenIds: [String] = []
        for event in parsed {
            let target: EKCalendar
            if event.category == "exam" { target = examCalendar ?? calendar }
            else if event.category == "lab" { target = labCalendar ?? calendar }
            else { target = calendar }
            guard let stored = makeEvent(event, calendar: target) else {
                _ = removeEvents(writtenIds)
                CalendarService.logFailure("write")
                return error(code: "CALENDAR_WRITE_FAILED", message: "写入系统日历失败，请稍后重试")
            }
            writtenIds.append(stored)
        }
        let syncAt = CalendarService.timestamp()
        defaults.set(writtenIds, forKey: idsKey)
        defaults.set(calendar.calendarIdentifier, forKey: calendarIdKey)
        defaults.set(syncAt, forKey: lastSyncKey)
        defaults.set(writtenIds.count, forKey: lastCountKey)
        defaults.set(semesterId, forKey: lastSemesterKey)
        _ = defaults.synchronize()
        CalendarService.log("calendar-sync sync written=" + String(writtenIds.count) +
                            " deleted=" + String(removal.success))
        return ["ok": true, "written": writtenIds.count, "deleted": removal.success,
                "failed": 0, "skipped": 0,
                "calendarId": calendar.calendarIdentifier, "lastSyncAt": syncAt,
                "lastEventCount": writtenIds.count]
    }
    /// 移除上次同步写入的所有事件；部分失败会保留失败的事件 ID，方便下次重试。
    func remove() async throws -> JSONObject {
        guard await ensureAccess(writeMessage: "需要日历权限才能移除，请在系统设置中允许") else {
            return error(code: "CALENDAR_PERMISSION_DENIED", message: "需要日历权限才能移除，请在系统设置中允许")
        }
        let ids = savedEventIds()
        let result = removeEvents(ids)
        let calendarId = textOrNull(findCalendar()?.calendarIdentifier)
        if result.failed > 0 {
            saveEventIds(result.remaining)
            defaults.set(result.remaining.count, forKey: lastCountKey)
            CalendarService.logFailure("remove")
            var value = errorWithCounts(code: "CALENDAR_WRITE_FAILED",
                                        message: "移除部分失败：成功 " + String(result.success) + " 条，失败 " +
                                            String(result.failed) + " 条，请稍后重试",
                                        written: 0, deleted: result.success, failed: result.failed,
                                        extra: ["removed": result.success,
                                                "remaining": result.failed])
            value["calendarId"] = calendarId
            return value
        }
        saveEventIds([])
        defaults.removeObject(forKey: lastSyncKey)
        defaults.set(0, forKey: lastCountKey)
        defaults.removeObject(forKey: lastSemesterKey)
        _ = defaults.synchronize()
        CalendarService.log("calendar-sync remove removed=" + String(result.success) +
                            " failed=" + String(result.failed))
        return ["ok": true, "removed": result.success, "failed": 0, "calendarId": calendarId,
                "lastSyncAt": NSNull(), "lastEventCount": 0]
    }
    // MARK: - Permission
    /// 把 EventKit 的数字权限状态翻译成网页认识的 granted/denied/prompt。
    /// 0 是“还没问过”；如果问过但仍是 0，就按 denied 处理，避免网页反复弹框。
    /// 4 是 iOS 17 的“只写权限”，本 App 需要读日历才能找回专用日历，因此按 denied 引导去设置。
    private func permissionState() -> String {
        let raw = EKEventStore.authorizationStatus(for: .event).rawValue
        // EKAuthorizationStatus: 0 notDetermined, 1 restricted, 2 denied,
        // 3 fullAccess/authorized, 4 writeOnly.
        if raw == 3 { return "granted" }
        if raw == 1 || raw == 2 || raw == 4 { return "denied" }
        return defaults.bool(forKey: askedKey) ? "denied" : "prompt"
    }
    /// 是否已拿到日历读写权限；只有 3=fullAccess/authorized 才算。
    private func authorized() -> Bool {
        let raw = EKEventStore.authorizationStatus(for: .event).rawValue
        return raw == 3
    }

    /// 是否被用户拒绝、受系统限制或只有只写权限；1=restricted，2=denied，4=writeOnly。
    private func denied() -> Bool {
        let raw = EKEventStore.authorizationStatus(for: .event).rawValue
        return raw == 1 || raw == 2 || raw == 4
    }

    /// 确保有日历权限：已授权直接放行，已拒绝返回 false，没问过才弹系统框。
    /// iOS 17 起使用 requestFullAccessToEvents；更早系统继续用 requestAccess(to:)。
    /// 这里用 continuation 把老式回调包成 async/await，调用方可以直接 await。
    private func ensureAccess(writeMessage: String) async -> Bool {
        if authorized() { return true }
        if denied() {
            CalendarService.logFailure("permission-denied")
            return false
        }
        defaults.set(true, forKey: askedKey)
        let granted: Bool = await withCheckedContinuation { continuation in
            if #available(iOS 17.0, *) {
                store.requestFullAccessToEvents { granted, _ in
                    continuation.resume(returning: granted)
                }
            } else {
                store.requestAccess(to: .event) { granted, _ in
                    continuation.resume(returning: granted)
                }
            }
        }
        if granted == false { CalendarService.logFailure("permission-not-granted") }
        return granted
    }
    // MARK: - Calendars / events
    /// 找本 App 的“江水课表”日历：先按保存的 calendarIdentifier 找回，再按名字找。
    /// 不再限定 .local：现代 iPhone 常常只有 iCloud/Exchange 源，空的本地日历会被系统隐藏。
    private func findCalendar() -> EKCalendar? {
        if let identifier = defaults.string(forKey: calendarIdKey), identifier.isEmpty == false,
           let saved = store.calendar(withIdentifier: identifier) {
            return saved
        }
        let calendars = store.calendars(for: .event)
        for calendar in calendars where calendar.title == CalendarService.calendarName {
            defaults.set(calendar.calendarIdentifier, forKey: calendarIdKey)
            return calendar
        }
        return nil
    }
    /// 找已有日历，找不到就按候选源顺序新建；没有可用源或全部保存失败返回 nil。
    /// 候选源：默认源优先；有 calDAV/Exchange 时 local 只兜底；旧 local 日历会先尝试迁移到远程源。
    /// 这样既不会写进用户已有日历，也不会因为 local 源被系统隐藏而永远建不出来。
    private func ensureCalendar() -> EKCalendar? {
        let existing = findCalendar()
        let migrate = (existing.map { $0.source.sourceType == .local } ?? false) &&
            store.sources.contains { $0.sourceType == .calDAV || $0.sourceType == .exchange }
        if let existing = existing, migrate == false {
            CalendarService.log("calendar-sync existing source=" +
                                CalendarService.sourceLabel(existing.source) +
                                " writable=" + String(existing.allowsContentModifications))
            return existing
        }
        let sources = migrate
            ? candidateSources().filter { $0.sourceType != .local }
            : candidateSources()
        if sources.isEmpty {
            if migrate { return existing }
            CalendarService.logFailure("no-source")
            return nil
        }
        for (index, source) in sources.enumerated() {
            let calendar = EKCalendar(for: .event, eventStore: store)
            calendar.title = CalendarService.calendarName
            calendar.source = source
            do {
                try store.saveCalendar(calendar, commit: true)
                defaults.set(calendar.calendarIdentifier, forKey: calendarIdKey)
                _ = defaults.synchronize()
                CalendarService.log("calendar-sync created source=" +
                                    CalendarService.sourceLabel(source) +
                                    " fallback=" + String(index > 0))
                return calendar
            } catch {
                CalendarService.log("calendar-sync create-failed source=" +
                                    CalendarService.sourceLabel(source) +
                                    " fallback=" + String(index > 0))
            }
        }
        if let existing = existing {
            CalendarService.log("calendar-sync keep-local")
            return existing
        }
        CalendarService.logFailure("create-failed")
        return nil
    }
    /// 计算可以尝试建日历的源：默认源优先，远程源（iCloud/Exchange）优先于 local。
    /// 跳过只读的“订阅日历”和“生日日历”；按 sourceIdentifier 去重，避免重复尝试同一个源。
    private func candidateSources() -> [EKSource] {
        let sources = store.sources
        let hasRemote = sources.contains { $0.sourceType == .calDAV || $0.sourceType == .exchange }
        var result: [EKSource] = []
        var seen = Set<String>()
        func add(_ source: EKSource?) {
            guard let source = source else { return }
            let type = source.sourceType
            if type == .subscribed || type == .birthdays { return }
            if seen.contains(source.sourceIdentifier) { return }
            seen.insert(source.sourceIdentifier)
            result.append(source)
        }
        if let defaultSource = store.defaultCalendarForNewEvents?.source {
            // 有远程源时，默认源若是 local，可能正是被隐藏的源；把 local 留到最后兜底。
            if hasRemote == false || defaultSource.sourceType != .local { add(defaultSource) }
        }
        let order: [EKSourceType] = hasRemote ? [.calDAV, .exchange, .mobileMe, .local] : [.local]
        for type in order {
            for source in sources where source.sourceType == type { add(source) }
        }
        return result
    }
    /// 按需创建/复用考试或实验日历；失败返回 nil，调用方回退基础日历。
    private func categoryCalendar(_ kind: String, base: EKCalendar) -> EKCalendar? {
        let name: String
        if kind == "exam" { name = CalendarService.examCalendarName }
        else { name = CalendarService.labCalendarName }
        let idKey = calendarIdKey + "." + kind
        if let identifier = defaults.string(forKey: idKey), identifier.isEmpty == false,
           let saved = store.calendar(withIdentifier: identifier),
           saved.calendarIdentifier != base.calendarIdentifier {
            return prepareCategory(saved, kind: kind, idKey: idKey)
        }
        for calendar in store.calendars(for: .event) where calendar.title == name {
            if calendar.calendarIdentifier != base.calendarIdentifier {
                return prepareCategory(calendar, kind: kind, idKey: idKey)
            }
        }
        let calendar = EKCalendar(for: .event, eventStore: store)
        calendar.title = name
        calendar.source = base.source
        calendar.cgColor = categoryColor(kind)
        do {
            try store.saveCalendar(calendar, commit: true)
            guard calendar.allowsContentModifications else {
                CalendarService.log("calendar-sync category-fallback kind=" + kind)
                return nil
            }
            defaults.set(calendar.calendarIdentifier, forKey: idKey)
            _ = defaults.synchronize()
            CalendarService.log("calendar-sync category ready kind=" + kind)
            return calendar
        } catch {
            CalendarService.log("calendar-sync category-fallback kind=" + kind)
            return nil
        }
    }
    /// 复用已有类别日历时重新设色；只读或保存失败就回退，不让整次同步失败。
    private func prepareCategory(_ calendar: EKCalendar, kind: String,
                                 idKey: String) -> EKCalendar? {
        guard calendar.allowsContentModifications else {
            CalendarService.log("calendar-sync category-fallback kind=" + kind)
            return nil
        }
        calendar.cgColor = categoryColor(kind)
        do {
            try store.saveCalendar(calendar, commit: true)
            defaults.set(calendar.calendarIdentifier, forKey: idKey)
            _ = defaults.synchronize()
            CalendarService.log("calendar-sync category ready kind=" + kind)
            return calendar
        } catch {
            CalendarService.log("calendar-sync category-fallback kind=" + kind)
            return nil
        }
    }
    /// systemRed/systemBlue 在 iOS 15 可用；EventKit 只接受 CGColor。
    private func categoryColor(_ kind: String) -> CGColor {
        return kind == "exam" ? UIColor.systemRed.cgColor : UIColor.systemBlue.cgColor
    }
    /// 把一条课程写进系统日历，成功返回事件 ID；失败返回 nil，由上层决定回滚。
    private func makeEvent(_ raw: RawEvent, calendar: EKCalendar) -> String? {
        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = raw.title
        event.location = raw.location
        event.notes = raw.notes
        event.startDate = Date(timeIntervalSince1970: Double(raw.start) / 1000)
        event.endDate = Date(timeIntervalSince1970: Double(raw.end) / 1000)
        event.timeZone = TimeZone(identifier: CalendarService.timeZoneName)
        do {
            try store.save(event, span: .thisEvent, commit: true)
            return event.eventIdentifier
        } catch {
            return nil
        }
    }

    /// 按事件 ID 批量删除；已经不存在的算“删成功”，和 Android 的宽容语义一致。
    /// 返回成功数、失败数和仍需重试的 ID。
    private func removeEvents(_ ids: [String]) -> (success: Int, failed: Int, remaining: [String]) {
        var success = 0
        var failed = 0
        var remaining: [String] = []
        for identifier in ids {
            guard let event = store.event(withIdentifier: identifier) else {
                // Already gone counts as removed, matching Android's "deleted 0 rows is fine".
                success += 1
                continue
            }
            do {
                try store.remove(event, span: .thisEvent, commit: true)
                success += 1
            } catch {
                failed += 1
                remaining.append(identifier)
            }
        }
        return (success: success, failed: failed, remaining: remaining)
    }
    /// 从 UserDefaults 读上次写入的事件 ID 列表；没有就返回空数组。
    private func savedEventIds() -> [String] {
        guard let array = defaults.array(forKey: idsKey) else { return [] }
        return array.compactMap { $0 as? String }
    }
    /// 记住本次写入的事件 ID，下次同步时先删这些旧事件，避免重复。
    private func saveEventIds(_ ids: [String]) {
        defaults.set(ids, forKey: idsKey)
    }

    /// 在错误对象上附加 written/deleted/failed 等计数，方便网页显示“成功几条、失败几条”。
    private func errorWithCounts(code: String, message: String, written: Int,
                                 deleted: Int, failed: Int,
                                 extra: [String: Int]) -> JSONObject {
        var value = error(code: code, message: message)
        value["written"] = written
        value["deleted"] = deleted
        value["failed"] = failed
        for (key, number) in extra { value[key] = number }
        return value
    }

    /// 把可选字符串转成 JSON 值：有值用字符串，没值用 NSNull（JSON 的 null）。
    private func textOrNull(_ value: String?) -> Any {
        if let value = value { return value }
        return NSNull()
    }

    /// 按 Java 的规则数长度（UTF-16 单元），保证和 Android 的 200/1000 字符限制一致。
    private func javaLength(_ value: String) -> Int {
        // Java String.length() counts UTF-16 units; keep validation identical for emoji and CJK.
        return value.utf16.count
    }

    /// 生成带毫秒的 ISO8601 时间字符串，例如 2026-10-27T14:05:33.123Z。
    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
    // MARK: - Diagnostics
    /// 给日历源起一个短名字，只用于日志；不写用户日历标题、课程名或账号。
    private static func sourceLabel(_ source: EKSource) -> String {
        switch source.sourceType {
        case .local: return "local"
        case .exchange: return "exchange"
        case .calDAV: return "caldav"
        case .mobileMe: return "mobileme"
        case .subscribed: return "subscribed"
        case .birthdays: return "birthdays"
        @unknown default: return "other"
        }
    }

    /// 失败时写两条：一条给人看的原因，一条符合 Diagnostics 白名单的 import-error，方便导出。
    private static func logFailure(_ reason: String) {
        log("calendar-sync failed reason=" + reason)
        log("import-error kind=other http-status=0")
    }

    /// 追加写 Application Support/applog.txt；文件或目录不存在时先创建。
    /// 任何写日志失败都静默忽略，绝不影响日历同步本身。
    private static func log(_ line: String) {
        let manager = FileManager.default
        guard let base = manager.urls(for: .applicationSupportDirectory,
                                      in: .userDomainMask).first else { return }
        let url = base.appendingPathComponent("applog.txt")
        do {
            try manager.createDirectory(at: base, withIntermediateDirectories: true,
                                        attributes: nil)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "MM-dd HH:mm:ss"
            let text = formatter.string(from: Date()) + " " + line + "\n"
            guard let data = text.data(using: .utf8) else { return }
            if manager.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                handle.write(data)
            } else {
                try data.write(to: url, options: .atomic)
            }
        } catch {}
    }
    /// 校验通过后的一条课程，字段已经转成写入 EventKit 需要的格式。
    private struct RawEvent {
        var title: String
        var location: String
        var notes: String
        var start: Int64
        var end: Int64
        var category: String
    }
}
