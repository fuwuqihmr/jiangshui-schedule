import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  ROOT,
  loadSwiftFiles,
  stripSwift
} from '../tools/check-ios.mjs';

const files = loadSwiftFiles(ROOT);
const source = files['Jiangshui/Services/CalendarService.swift'] || '';
const code = stripSwift(source);

function functionBody(name) {
  const match = new RegExp('func\\s+' + name + '\\s*\\(').exec(code);
  assert.ok(match, '无法定位函数 ' + name);
  const open = code.indexOf('{', match.index);
  assert.ok(open >= 0, '函数 ' + name + ' 缺少函数体');
  let depth = 0;
  for (let index = open; index < code.length; index++) {
    if (code[index] === '{') depth++;
    else if (code[index] === '}') {
      depth--;
      if (depth === 0) return source.slice(open, index + 1);
    }
  }
  assert.fail('函数 ' + name + ' 花括号不配平');
}

test('日历权限映射：3=FullAccess 才 granted，1/2/4 归 denied，无 5', () => {
  const body = functionBody('permissionState');
  assert.match(body, /let\s+raw\s*=\s*EKEventStore\.authorizationStatus\s*\(\s*for\s*:\s*\.event\s*\)\s*\.rawValue/);
  assert.match(body, /if\s+raw\s*==\s*3\s*\{\s*return\s*"granted"\s*\}/);
  assert.match(body, /if\s+raw\s*==\s*1\s*\|\|\s*raw\s*==\s*2\s*\|\|\s*raw\s*==\s*4\s*\{\s*return\s*"denied"\s*\}/);
  assert.doesNotMatch(body, /raw\s*==\s*3\s*\|\|\s*raw\s*==\s*4/);
  assert.doesNotMatch(code, /raw\s*==\s*5/);
  assert.equal((body.match(/return\s*"granted"/g) || []).length, 1);
  assert.equal((body.match(/return\s*"denied"/g) || []).length, 1);
  assert.match(body, /defaults\.bool\s*\(\s*forKey\s*:\s*askedKey\s*\)\s*\?\s*"denied"\s*:\s*"prompt"/);
});

test('日历 authorized()/denied()：authorized 只认 3，denied 认 1||2||4', () => {
  const authorized = functionBody('authorized');
  assert.match(authorized, /return\s+raw\s*==\s*3\b/);
  assert.doesNotMatch(authorized, /\|\||raw\s*==\s*4/);
  const denied = functionBody('denied');
  assert.match(denied, /return\s+raw\s*==\s*1\s*\|\|\s*raw\s*==\s*2\s*\|\|\s*raw\s*==\s*4\b/);
  assert.doesNotMatch(denied, /raw\s*==\s*3/);
});

test('findCalendar：先按保存的 calendarIdentifier 找回，再按名称扫描，不限 local 源', () => {
  const body = functionBody('findCalendar');
  const saved = body.search(/defaults\.string\s*\(\s*forKey\s*:\s*calendarIdKey\s*\)/);
  const lookup = body.search(/store\.calendar\s*\(\s*withIdentifier\s*:\s*identifier\s*\)/);
  const scan = body.search(/store\.calendars\s*\(\s*for\s*:\s*\.event\s*\)/);
  assert.ok(saved >= 0, '缺少读取已保存 calendarIdentifier');
  assert.ok(lookup >= 0, '缺少 store.calendar(withIdentifier:)');
  assert.ok(scan >= 0, '缺少按标题扫描日历');
  assert.ok(saved < lookup && lookup < scan, '必须先按 identifier 找回，再按名称扫描');
  assert.match(body, /identifier\.isEmpty\s*==\s*false/);
  assert.match(body, /calendar\.title\s*==\s*CalendarService\.calendarName/);
  assert.match(body, /defaults\.set\s*\(\s*calendar\.calendarIdentifier\s*,\s*forKey\s*:\s*calendarIdKey\s*\)/);
  assert.doesNotMatch(body, /source\.sourceType\s*==\s*\.local/, 'findCalendar 不能限定 local 源');
  assert.doesNotMatch(body, /ensureCalendar\s*\(/);
});

test('ensureCalendar：已有日历优先复用，local 可迁移到非 local 候选源，只创建自己的日历', () => {
  const body = functionBody('ensureCalendar');
  assert.match(body, /let\s+existing\s*=\s*findCalendar\s*\(\s*\)/);
  assert.match(body, /existing\.map\s*\{\s*\$0\.source\.sourceType\s*==\s*\.local\s*\}/);
  assert.match(body, /store\.sources\.contains\s*\{\s*\$0\.sourceType\s*==\s*\.calDAV\s*\|\|\s*\$0\.sourceType\s*==\s*\.exchange\s*\}/);
  assert.match(body, /let\s+sources\s*=\s*migrate\s*\?\s*candidateSources\s*\(\s*\)\.filter\s*\{\s*\$0\.sourceType\s*!=\s*\.local\s*\}\s*:\s*candidateSources\s*\(\s*\)/);
  assert.match(body, /if\s+let\s+existing\s*=\s*existing\s*,\s*migrate\s*==\s*false\s*\{/);
  assert.match(body, /let\s+calendar\s*=\s*EKCalendar\s*\(\s*for\s*:\s*\.event\s*,\s*eventStore\s*:\s*store\s*\)/);
  assert.match(body, /calendar\.title\s*=\s*CalendarService\.calendarName/);
  assert.match(body, /calendar\.source\s*=\s*source/);
  assert.match(body, /saveCalendar\s*\(\s*calendar\s*,\s*commit\s*:\s*true\s*\)/);
  assert.match(body, /defaults\.set\s*\(\s*calendar\.calendarIdentifier\s*,\s*forKey\s*:\s*calendarIdKey\s*\)/);
});

test('日历 status：available 恒 true、writable 由 allowsContentModifications 决定；错误码与上限齐全', () => {
  const body = functionBody('status');
  assert.match(body, /let\s+permission\s*=\s*permissionState\s*\(\s*\)/);
  assert.match(body, /let\s+calendar\s*=\s*permission\s*==\s*"granted"\s*\?\s*findCalendar\s*\(\s*\)\s*:\s*nil/);
  assert.match(body, /"available"\s*:\s*true/);
  assert.doesNotMatch(body, /"available"\s*:\s*false/);
  assert.match(body, /"writable"\s*:\s*calendar\?\.allowsContentModifications\s*\?\?\s*false/);
  for (const codeName of ['CALENDAR_PERMISSION_DENIED', 'CALENDAR_UNAVAILABLE', 'CALENDAR_NOT_WRITABLE', 'CALENDAR_WRITE_FAILED']) {
    assert.ok(source.includes('"' + codeName + '"'), '缺少错误码 ' + codeName);
  }
  assert.match(code, /static\s+let\s+eventLimit\s*=\s*5000/);
  assert.match(code, /javaLength\s*\(\s*title\s*\)\s*>\s*200/);
  assert.match(code, /javaLength\s*\(\s*location\s*\)\s*>\s*200/);
  assert.match(code, /javaLength\s*\(\s*description\s*\)\s*>\s*1000/);
});

test('日历分色：exam 优先、lab 其次、base 兜底，RawEvent 携带分类', () => {
  const body = functionBody('sync');
  assert.match(source, /static let calendarName = "江水课表"/);
  assert.match(source, /static let examCalendarName = "江水课表·考试"/);
  assert.match(source, /static let labCalendarName = "江水课表·实验"/);
  assert.match(body, /var category = "base"/);
  const examAt = body.indexOf('if object.optBool("exam") { category = "exam" }');
  const labAt = body.indexOf('else if object.optBool("lab") || key.contains("/lab-") { category = "lab" }');
  assert.ok(examAt >= 0, '缺少考试分类识别');
  assert.ok(labAt >= 0, '缺少实验分类识别');
  assert.ok(examAt < labAt, '考试必须优先于实验分类');
  assert.match(body, /RawEvent\([\s\S]{0,240}?category\s*:\s*category\s*\)/);
});

test('日历分色：考试/实验各自独立日历，复用 base.source 并把颜色设在 EKCalendar', () => {
  const sync = functionBody('sync');
  assert.match(sync, /let wantsExam = parsed\.contains \{ \$0\.category == "exam" \}/);
  assert.match(sync, /let wantsLab = parsed\.contains \{ \$0\.category == "lab" \}/);
  assert.ok(sync.includes('categoryCalendar("exam", base: calendar)'), '未按考试事件创建考试日历');
  assert.ok(sync.includes('categoryCalendar("lab", base: calendar)'), '未按实验事件创建实验日历');
  assert.match(sync, /if event\.category == "exam" \{ target = examCalendar \?\? calendar \}/);
  assert.match(sync, /else if event\.category == "lab" \{ target = labCalendar \?\? calendar \}/);
  assert.match(sync, /else \{ target = calendar \}/);

  const category = functionBody('categoryCalendar');
  assert.equal(category.length > 0, true, '缺少 categoryCalendar');
  assert.match(category, /if kind == "exam" \{ name = CalendarService\.examCalendarName \}/);
  assert.match(category, /else \{ name = CalendarService\.labCalendarName \}/);
  assert.ok(category.includes('let idKey = calendarIdKey + "." + kind'), '类别日历未按 kind 存 ID');
  assert.match(category, /store\.calendar\(withIdentifier: identifier\)/);
  assert.match(category, /saved\.calendarIdentifier != base\.calendarIdentifier/);
  assert.match(category, /for calendar in store\.calendars\(for: \.event\) where calendar\.title == name/);
  assert.match(category, /calendar\.calendarIdentifier != base\.calendarIdentifier/);
  assert.match(category, /EKCalendar\(for: \.event, eventStore: store\)/);
  assert.match(category, /calendar\.title = name/);
  assert.match(category, /calendar\.source = base\.source/);
  assert.match(category, /calendar\.cgColor = categoryColor\(kind\)/);
  assert.match(category, /saveCalendar\(calendar, commit: true\)/);
});

test('日历分色：颜色映射 exam=systemRed、实验=systemBlue，不直接给 EKEvent 设色', () => {
  const color = functionBody('categoryColor');
  assert.match(color, /return kind == "exam" \? UIColor\.systemRed\.cgColor : UIColor\.systemBlue\.cgColor/);
  const assignments = code.match(/\.cgColor\s*=/g) || [];
  assert.equal(assignments.length, 2, '只允许在新建/复用类别日历时各设置一次颜色');
  assert.doesNotMatch(code, /(?:event|raw|stored)\.cgColor\s*=/);
  const makeEvent = functionBody('makeEvent');
  assert.ok(makeEvent.length > 0, '缺少 makeEvent');
  assert.doesNotMatch(makeEvent, /cgColor|UIColor/);
  assert.doesNotMatch(functionBody('ensureCalendar'), /cgColor/);
  assert.doesNotMatch(functionBody('findCalendar'), /cgColor/);
});

test('日历分色：子日历不可写或异常时记录 category-fallback 并回退基础日历', () => {
  const category = functionBody('categoryCalendar');
  assert.ok((category.match(/calendar-sync category-fallback kind=/g) || []).length >= 2, '新建失败的两条路径都应记录回退');
  assert.ok((category.match(/return nil/g) || []).length >= 2, '失败应返回 nil 让调用方回退');
  assert.match(category, /guard calendar\.allowsContentModifications else/);
  const prepare = functionBody('prepareCategory');
  assert.match(prepare, /guard calendar\.allowsContentModifications else/);
  assert.match(prepare, /calendar-sync category-fallback kind=/);
  assert.match(functionBody('sync'), /examCalendar \?\? calendar/);
  assert.match(functionBody('sync'), /labCalendar \?\? calendar/);
  assert.doesNotMatch(functionBody('sync'), /guard let (?:examCalendar|labCalendar)/);
});

test('日历分色：eventIds 单数组一次保存全部类别，remove 覆盖全部', () => {
  assert.equal((source.match(/calendar-sync\.eventIds/g) || []).length, 1, '只允许一个 eventIds 键');
  assert.match(source, /private let idsKey = "calendar-sync\.eventIds"/);
  assert.doesNotMatch(source, /idsKey\s*\+\s*"\."|calendar-sync\.eventIds\./);
  assert.match(code, /defaults\.set\(writtenIds, forKey: idsKey\)/);
  assert.match(functionBody('savedEventIds'), /defaults\.array\(forKey: idsKey\)/);
  assert.match(functionBody('savedEventIds'), /compactMap \{ \$0 as\? String \}/);
  const remove = functionBody('remove');
  assert.match(remove, /let ids = savedEventIds\(\)/);
  assert.match(remove, /let result = removeEvents\(ids\)/);
  assert.match(remove, /saveEventIds\(\[\]\)/);
  assert.doesNotMatch(remove, /category|examCalendar|labCalendar/);
});

test('日历分色：分色逻辑只在 CalendarService.swift，基础日历不被改色改名', () => {
  for (const [relative, text] of Object.entries(files)) {
    if (relative === 'Jiangshui/Services/CalendarService.swift') continue;
    assert.doesNotMatch(stripSwift(text), /examCalendarName|labCalendarName|categoryCalendar\s*\(|categoryColor\s*\(/, '分色逻辑越界到 ' + relative);
  }
  assert.doesNotMatch(functionBody('ensureCalendar'), /cgColor/);
  assert.doesNotMatch(functionBody('findCalendar'), /cgColor/);
  assert.doesNotMatch(code, /calendar\.title = CalendarService\.(?:exam|lab)CalendarName/);
});
