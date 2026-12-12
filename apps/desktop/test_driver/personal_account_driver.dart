import 'dart:convert';
import 'dart:io';

import 'package:flutter_driver/flutter_driver.dart';

Future<void> main() async {
  final dir = Directory(Platform.environment['ORANGE_TEST_ACCOUNT_DIRECTORY']!);
  final file = File('${dir.path}/driver-input.json');
  final fixture = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
  await file.delete();
  final ca = await File('${dir.path}/ca.pem').readAsString();
  final d = await FlutterDriver.connect(
    printCommunication: false,
    logCommunicationToFile: false,
  );
  const wait = Duration(seconds: 20);
  Future<void> tap(SerializableFinder finder) async {
    await d.scrollIntoView(finder, alignment: .5, timeout: wait);
    await d.tap(finder, timeout: wait);
  }

  Future<void> type(String field, String value) async {
    await tap(find.byValueKey(field));
    await d.enterText(value, timeout: wait);
  }

  var attached = false;
  try {
    attached = await d.requestData('wait-ready', timeout: wait) == 'ready';
    if (!attached) {
      throw StateError('Native fixture did not initialize');
    }
    Future<void> jump(String section) async {
      await d.tap(find.text('快速导航'), timeout: wait);
      await d.tap(find.byValueKey('navigate-$section'), timeout: wait);
    }

    await jump('task');
    final task = find.byValueKey('personal-task-prompt');
    await d.tap(task, timeout: wait);
    const draft = '切换页面保留的本地草稿';
    await d.enterText(draft, timeout: wait);
    await jump('diagnostics');
    await d.tap(find.text('预览本机诊断'), timeout: wait);
    await d.waitFor(find.text('本机诊断预览'), timeout: wait);
    await d.waitFor(find.text('另存为 JSON'), timeout: wait);
    await d.tap(find.text('关闭'), timeout: wait);
    await d.waitForAbsent(find.text('本机诊断预览'), timeout: wait);
    stdout.writeln('PERSONAL_DIAGNOSTIC_PREVIEW_CLOSED');
    await jump('account');
    await jump('task');
    await d.waitFor(find.text(draft), timeout: wait);
    await jump('account');
    await d.tap(find.text('个人平台账户'), timeout: wait);
    stdout.writeln('PERSONAL_NAVIGATION_DRAFT_PRESERVED');
    await tap(find.text('本机开发证书'));
    await type('personal-account-ca', ca);
    await type('personal-account-key', fixture['wallet'] as String);
    await tap(find.text('读取账户'));
    final amount = find.text('可用（微积分）　赠送 9007199254740993 · 收益 0 · 购买 0');
    await d.waitFor(amount, timeout: wait);
    await File('${dir.path}/read-complete').writeAsString('ok');
    final deadline = DateTime.now().add(wait);
    while (!await File('${dir.path}/revoked').exists()) {
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('Withdrawal unconfirmed');
      }
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    await d.waitFor(find.text('密钥已失效，请在用户 Web 核对有效期或重新登记。'), timeout: wait);
    await d.waitForAbsent(amount, timeout: wait);
    await type('personal-account-key', fixture['budgets'] as String);
    await tap(find.byValueKey('personal-account-scope'));
    await d.tap(find.text('个人预算'), timeout: wait);
    await tap(find.text('读取账户'));
    await d.waitFor(find.text('desktop-budget-one'), timeout: wait);
    await d.waitFor(find.text('desktop-budget-two'), timeout: wait);
    final closureFile = File('${dir.path}/budget-closure.json');
    if (!await closureFile.exists()) {
      await File('${dir.path}/panel-budget-read').writeAsString('ok');
      await d.waitFor(find.text('密钥已失效，请在用户 Web 核对有效期或重新登记。'), timeout: wait);
      await d.waitForAbsent(find.text('desktop-budget-one'), timeout: wait);
      await d.waitForAbsent(find.text('desktop-budget-two'), timeout: wait);
    } else {
      await tap(find.text('清除密钥和结果'));
      await d.waitForAbsent(find.text('desktop-budget-one'), timeout: wait);
      final facts =
          jsonDecode(await closureFile.readAsString()) as Map<String, dynamic>;
      await type('personal-account-key', fixture['budgets'] as String);
      await tap(find.text('读取账户'));
      await tap(find.byValueKey('budget-closure-a'));
      await d.waitFor(find.text('关闭编号 ${facts['closed_id']}'), timeout: wait);
      await d.waitFor(find.text('已关闭预算'), timeout: wait);
      await tap(find.byValueKey('budget-closure-b'));
      final receipt = find.text('关闭编号 ${facts['pending_id']}');
      await d.waitFor(receipt, timeout: wait);
      await d.waitFor(
        find.text('未结束作业 1 笔 · 冻结 0 微积分 · 已消费 0 微积分'),
        timeout: wait,
      );
      await File('${dir.path}/budget-read-complete')
          .writeAsString('shown', flush: true);
      await d.waitFor(find.text('密钥已失效，请在用户 Web 核对有效期或重新登记。'), timeout: wait);
      await d.waitForAbsent(receipt, timeout: wait);
      await d.waitForAbsent(find.text('desktop-budget-one'), timeout: wait);
    }
    stdout.writeln('NATIVE_ACCOUNT_WINDOW_CONFIRMED');
  } finally {
    try {
      if (attached) {
        await d.requestData('close-fixture', timeout: wait);
      }
    } finally {
      await d.close();
    }
  }
}
