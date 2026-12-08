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
