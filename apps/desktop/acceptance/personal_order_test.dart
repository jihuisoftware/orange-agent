import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_order_panel.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/extensions_panel.dart';
import 'package:orange_desktop/src/rust/api/extensions.dart';

import 'extension_flow.dart';

import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final cancelling = Platform.environment['ORANGE_CANCEL_RUNNING'] == '1';
  final market = Platform.environment['ORANGE_MARKET_TEST'] == '1';
  final compare = Platform.environment['ORANGE_COMPARE'];
  final fault = compare != null && jsonDecode(compare)['orderFaults'] == true;
  final invited = compare != null && jsonDecode(compare)['invited'] == true;
  final streaming = Platform.environment['ORANGE_STREAM_TEXT'] == '1';
  final fromTool = extensionPort != null;
  final tmp = Directory(Platform.environment['ORANGE_ORDER_WORK']!);
  late host.HostView session;
  setUpAll(() async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_ORDER_BRIDGE']!,
      ),
    );
    session = await host.initializeHost(
      applicationDataDirectory: '${tmp.path}/host',
    );
  });
  tearDownAll(() async {
    await host.closeHost(handle: session.handle);
    RustLib.dispose();
  });
  testWidgets(
    streaming
        ? 'personal live prefixes before commit, new pairing and exact final bytes'
        : cancelling
        ? 'personal task cancellation requires a fresh review and waits for release'
        : 'personal order requires two decisions and reopens the original receipt after a new login',
    (t) async {
      t.view.physicalSize = const Size(1100, 1700);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      const channel = MethodChannel('orange_agent/platform');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'openPersonalJobLogin');
        final launch = call.arguments as String;
        expect(launch.contains('ot1.'), isFalse);
        expect(launch.contains('oy1.'), isFalse);
        expect(launch.contains('oz1.'), isFalse);
        expect(launch.contains('of1.'), isFalse);
        final pending = File('${tmp.path}/url.pending')
          ..writeAsStringSync(launch, flush: true);
        pending.renameSync('${tmp.path}/url');
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      Finder key(String k) => find.byKey(ValueKey(k));
      String lastRead = '';
      String readStatus() {
        final panel = find.byType(PersonalOrderPanel);
        if (!streaming || panel.evaluate().length != 1) return 'off';
        final status = t.state<PersonalOrderPanelState>(panel).streamDiagnostic;
        if (status != lastRead) {
          lastRead = status;
          debugPrint('STREAM_READ $status');
        }
        return status;
      }

      Future<void> waitFor(Finder finder) async {
        final end = DateTime.now().add(const Duration(seconds: 24));
        while (finder.evaluate().isEmpty) {
          final status = readStatus();
          if (DateTime.now().isAfter(end)) {
            if (streaming) {
              fail('Missing order control $finder (read $status)');
            }
            final errors = t
                .widgetList<SelectableText>(find.byType(SelectableText))
                .map((v) => v.data ?? '')
                .where(
                  (s) =>
                      s.startsWith('所选地区') ||
                      s.startsWith('原报价') ||
                      s.startsWith('当前无法') ||
                      s.startsWith('设备列表'),
                );
            fail(
              'Missing order control $finder (busy=${find.byType(LinearProgressIndicator).evaluate().isNotEmpty}, notices=$errors)',
            );
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await t.pump(const Duration(milliseconds: 40));
        }
      }

      Future<void> tap(String label) async {
        final f = find.text(label);
        await waitFor(f);
        await t.ensureVisible(f);
        await t.tap(f);
        await t.pump();
      }

      Future<File> file(String name) async {
        final f = File('${tmp.path}/$name');
        await t.runAsync(() async {
          final end = DateTime.now().add(const Duration(seconds: 70));
          while (!f.existsSync()) {
            if (DateTime.now().isAfter(end)) {
              fail('Local driver did not respond');
            }
            await Future<void>.delayed(const Duration(milliseconds: 35));
          }
        });
        return f;
      }

      Future<void> signedIn({bool cancel = false, bool stream = false}) async {
        await waitFor(key('order-ca'));
        await t.pumpAndSettle();
        await t.enterText(
          key('order-ca'),
          File('${tmp.path}/ca.pem').readAsStringSync(),
        );
        await t.pump();
        await tap(
          stream
              ? '登录并授权实时预览'
              : cancel
              ? '登录并授权取消任务'
              : '登录并授权个人下单',
        );
        await waitFor(key('order-proof'));
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        final confirmation = await file('confirmation');
        final data = jsonDecode(confirmation.readAsStringSync());
        confirmation.deleteSync();
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await waitFor(key('order-proof'));
        expect(
          find.byWidgetPredicate(
            (w) =>
                w is SelectableText &&
                (w.data ?? '').contains(data['grant'] as String),
          ),
          findsOneWidget,
        );
        await t.enterText(key('order-proof'), data['proof'] as String);
        await t.pump();
        if (stream) {
          await tap('确认配对并查看进度');
          return;
        }
        if (cancel) {
          await tap('完成配对并核对状态');
          await waitFor(key('order-cancel-confirm'));
          await t.pumpAndSettle();
          return;
        }
        await tap('完成下单配对');
        if (fromTool) {
          await waitFor(find.text('下单授权已就绪。在本页调用工具，再选择需要发送的文字。'));
          await t.pumpAndSettle();
          return;
        }
        await waitFor(key('order-prompt'));
        await waitFor(find.textContaining('qwen-05b'));
        await t.pumpAndSettle();
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: fromTool
                  ? ExtensionsPanel(gateway: ChatGateway(session.handle))
                  : PersonalOrderPanel(handle: session.handle),
            ),
          ),
        ),
      );
      await tap(fromTool ? '测试积分市场 · 先登录再选段' : '个人远程文本任务');
      await signedIn();
      Future<String> choose({bool again = false}) async {
        final excerpt = cancelling
            ? List.generate(150, (i) => i + 1).join(', ')
            : 'orange orchard';
        final task = cancelling
            ? 'Continue this sequence to 10000. Write one number per line. Do not skip numbers or summarize. Start directly with 151.'
            : streaming
            ? 'Write a short story of about 250 words about an orange tree in a garden. Include the place below. Give only the story.'
            : 'Say a short greeting.';
        await selectToolText(t, excerpt, task, 'market', installed: again);
        await waitFor(key('order-prompt'));
        final field = t.widget<TextField>(key('order-prompt'));
        expect(field.readOnly, isTrue);
        final exact = t.widget<SelectableText>(key('compute-exact')).data!;
        expect(field.controller!.text, exact);
        expect(exact, isNot(contains(privateMarker)));
        return exact;
      }

      final exact = fromTool ? await choose() : null;
      if (market) {
        await tap('查看共享邀请与额度');
        if (invited) {
          await waitFor(find.textContaining('仅限受邀设备'));
          expect(find.textContaining('本机开发市场'), findsNothing);
          expect(find.textContaining('剩余 4 次'), findsOneWidget);
        } else {
          await waitFor(find.textContaining('本机开发市场'));
        }
        await waitFor(find.textContaining('剩余 5 次'));
      }
      await tap('推理设备地区');
      await t.pumpAndSettle();
      await t.tap(find.text('美国').last);
      await t.pumpAndSettle();
      if (!fromTool) {
        await t.enterText(
          key('order-prompt'),
          streaming
              ? 'Write a short story of about 200 words about an orange tree in a garden. Give only the story.'
              : cancelling
              ? 'Continue the following sequence all the way to 10000, number by number. '
                    'Use one number per line. Do not skip numbers or summarize. Start directly with 151.\n'
                    '${List.generate(150, (i) => i + 1).join("\n")}\n'
              : 'Say a short greeting.',
        );
      }
      await t.enterText(
        key('order-limit'),
        (cancelling || streaming) ? '512' : '32',
      );
      await t.enterText(
        key('order-ceiling'),
        (cancelling || streaming) ? '4990' : '990',
      );
      Future<void> checkFailure(String expected) async {
        await waitFor(find.textContaining(expected, findRichText: true));
        await waitFor(
          find.byWidgetPredicate(
            (w) =>
                w is FilledButton &&
                w.key == const ValueKey('order-preview') &&
                w.onPressed != null,
          ),
        );
        expect(key('order-upload'), findsNothing);
        expect(key('order-submit'), findsNothing);
        expect(key('order-recover-original'), findsNothing);
        expect(
          t.widget<TextField>(key('order-prompt')).controller!.text,
          'Say a short greeting.',
        );
      }

      await tap('核对上传内容');
      if (fault) {
        await checkFailure('本次未上传文本，未冻结积分');
        await tap('核对上传内容');
      }
      await waitFor(key('order-upload'));
      if (fromTool) {
        expect(t.widget<SelectableText>(key('order-exact-input')).data, exact);
      }
      expect(key('order-submit'), findsNothing);
      Future<void> selectOffer(String id) async {
        final button = key('order-offer-$id');
        await waitFor(button);
        await t.ensureVisible(button);
        await t.pumpAndSettle();
        await t.tap(button);
        await t.pumpAndSettle();
      }

      if (compare != null) {
        expect(find.text('设备 second-device'), findsOneWidget);
        final options = jsonDecode(compare);
        for (final version in [options['primary'], options['secondary']]) {
          expect(key('offer-allowance-$version'), findsOneWidget);
        }
        expect(find.text('设备 desktop-device'), findsOneWidget);
        expect(t.widget<FilledButton>(key('order-upload')).onPressed, isNull);
        await selectOffer(jsonDecode(compare)['secondary']);
      }
      File('${tmp.path}/before-upload').createSync();
      await file('no-upload');
      await tap('同意上传并询价');
      if (compare != null) {
        final choices = jsonDecode(compare);
        await waitFor(key('order-prompt'));
        expect(key('order-submit'), findsNothing);
        expect(find.textContaining('原报价已失效', findRichText: true), findsWidgets);
        File('${tmp.path}/stale-blocked').createSync();
        await file('renewed-offers');
        await waitFor(
          find.byWidgetPredicate(
            (w) =>
                w is FilledButton &&
                w.key == const ValueKey('order-preview') &&
                w.onPressed != null,
          ),
        );
        await t.pumpAndSettle();
        await tap('核对上传内容');
        await selectOffer(choices['secondary']);
        await tap('同意上传并询价');
        if (fault) {
          await checkFailure('报价服务暂不可用（503）。文本可能已上传，未提交订单，未冻结积分');
          await tap('核对上传内容');
          await waitFor(key('order-upload'));
          expect(t.widget<FilledButton>(key('order-upload')).onPressed, isNull);
          await selectOffer(choices['secondary']);
          await tap('同意上传并询价');
        }
        await waitFor(key('order-submit'));
        expect(find.text('价格版本 ${choices['secondary']}'), findsOneWidget);
        File('${tmp.path}/first-quote').createSync();
        await file('quote-not-held');
        if (fromTool) {
          String currentId() => t
              .widget<PersonalOrderPanel>(find.byType(PersonalOrderPanel))
              .extensionInput!
              .transferId;
          final id = currentId();
          await t.runAsync(
            () =>
                discardExtensionCompute(handle: session.handle, transferId: id),
          );
          await tap('确认冻结并提交');
          await waitFor(find.textContaining('工具选段已失效', findRichText: true));
          expect(find.text('服务端订单回执'), findsNothing);
          File('${tmp.path}/extension-blocked').createSync();
          await file('extension-empty');
          await tap('撤回选段，返回工具结果');
          expect(await choose(again: true), exact);
          expect(currentId(), isNot(id));
          await tap('核对上传内容');
        } else {
          await tap('放弃报价，重新选机');
        }
        await waitFor(key('order-upload'));
        expect(key('order-submit'), findsNothing);
        expect(t.widget<FilledButton>(key('order-upload')).onPressed, isNull);
        await selectOffer(choices['primary']);
        await tap('同意上传并询价');
        await waitFor(key('order-submit'));
        expect(find.text('价格版本 ${choices['primary']}'), findsOneWidget);
        debugPrint(
          invited
              ? 'VERIFIED two private offers and fresh consent after withdrawal'
              : 'VERIFIED two offers and fresh consent after delisting',
        );
      }
      await waitFor(key('order-submit'));
      File('${tmp.path}/reviewed').createSync();
      final reviewed = jsonDecode((await file('terms')).readAsStringSync());
      expect(find.text('最高冻结 ${reviewed["max"]} 开发微积分'), findsOneWidget);
      final breakdown = t.widget<Text>(key('order-cost-breakdown')).data!;
      expect(breakdown, endsWith('= ${reviewed["max"]} 开发微积分'));
      if (compare != null && market && !streaming && !cancelling) {
        final remaining = 1000 - int.parse(reviewed['max'] as String);
        expect(find.text('按本次报价冻结后，预算预计剩余 $remaining 开发微积分。'), findsOneWidget);
        debugPrint(
          'OFFER_COST estimated=2 checkedAgainstQuote=true budgetVerified=true',
        );
      }
      expect(
        find.text(
          market
              ? '赠送 ${reviewed["max"]}  ·  供给收益 0  ·  购买 0'
              : '赠送 100  ·  供给收益 80  ·  购买 ${reviewed["purchased"]}',
        ),
        findsOneWidget,
      );
      await tap('确认冻结并提交');
      if (fault) {
        await waitFor(
          find.textContaining('提交结果待核对。请只读查询原编号', findRichText: true),
        );
        await waitFor(
          find.byWidgetPredicate(
            (w) =>
                w is OutlinedButton &&
                w.key == const ValueKey('order-recover-original') &&
                w.onPressed != null,
          ),
        );
        expect(find.text('服务端订单回执'), findsNothing);
        expect(key('order-submit'), findsNothing);
        await tap('只读查询原订单');
        await waitFor(find.text('服务端订单回执'));
        expect(key('order-recover-original'), findsNothing);
        debugPrint(
          'ORDER_RECOVERY preflight=true review=true reselected=true submit=unconfirmed readOnly=true',
        );
      }
      await waitFor(find.text('服务端订单回执'));
      if (fromTool) {
        await tap('断开配对');
        await waitFor(find.textContaining('服务确认撤销'));
        expect(key('compute-exact'), findsNothing);
        expect(find.text('服务端订单回执'), findsOneWidget);
      }
      File('${tmp.path}/submitted').createSync();
      if (streaming) {
        await waitFor(
          find.byWidgetPredicate(
            (w) =>
                w is OutlinedButton &&
                w.key == const ValueKey('order-view-stream') &&
                w.onPressed != null,
          ),
        );
        await tap('查看实时进度');
        await signedIn(stream: true);
        final provisional = key('stream-temporary');
        final committed = key('stream-committed');
        await waitFor(provisional);
        final first = t.widget<SelectableText>(provisional).data!;
        expect(first.isNotEmpty, isTrue);
        expect(committed, findsNothing);
        await waitFor(
          find.byWidgetPredicate(
            (w) =>
                w is SelectableText &&
                w.key == const ValueKey('stream-temporary') &&
                w.data!.startsWith(first) &&
                w.data!.length > first.length,
          ),
        );
        final second = t.widget<SelectableText>(provisional).data!;
        File('${tmp.path}/prefixes').createSync();
        await file('still-running');
        await tap('重新连接原任务');
        await waitFor(key('order-ca'));
        expect(provisional, findsNothing);
        expect(committed, findsNothing);
        final offline = Platform.environment['ORANGE_SETTLE_WHILE_AWAY'] == '1';
        if (offline) {
          File('${tmp.path}/away').createSync();
          await file('settled');
          expect(provisional, findsNothing);
          expect(committed, findsNothing);
          expect(key('order-ca'), findsOneWidget);
        }
        await signedIn(stream: true);
        String? resumed;
        if (!offline) {
          await waitFor(provisional);
          resumed = t.widget<SelectableText>(provisional).data!;
          expect(resumed.startsWith(second), isTrue);
          File('${tmp.path}/resumed').createSync();
        }
        if (Platform.environment['ORANGE_REPAIR_AFTER_LIMIT'] == '1') {
          await waitFor(find.textContaining('已停止自动核对'));
          expect(readStatus(), contains('commit-busy-exhausted'));
          expect(provisional, findsNothing);
          expect(committed, findsNothing);
          await t.pump(const Duration(seconds: 2));
          expect(readStatus(), contains('commit-busy-exhausted'));
          await signedIn(stream: true);
          debugPrint('STREAM_MANUAL staleCleared=true pairedAgain=true');
        }
        await waitFor(committed);
        expect(readStatus(), startsWith('state=committed '));
        final delivered = jsonDecode(
          (await file('settled')).readAsStringSync(),
        );
        final answer = t.widget<SelectableText>(committed).data!;
        expect(
          answer.startsWith(resumed ?? second) && answer.length > second.length,
          isTrue,
        );
        expect(provisional, findsNothing);
        final digest = await t.runAsync(() async {
          final hash = await Process.start('/usr/bin/shasum', ['-a', '256']);
          hash.stdin.add(utf8.encode(answer));
          await hash.stdin.close();
          final raw = await hash.stdout.transform(utf8.decoder).join();
          expect(await hash.exitCode, 0);
          return raw.split(' ').first;
        });
        expect(digest, delivered['digest']);
        expect(find.text('提交编号 ${delivered["commit"]}'), findsOneWidget);
        debugPrint(
          resumed == null
              ? 'LIVE_OFFLINE_BYTES ${utf8.encode(first).length} ${utf8.encode(second).length} ${utf8.encode(answer).length}'
              : 'LIVE_PREFIX_BYTES ${utf8.encode(first).length} ${utf8.encode(second).length} ${utf8.encode(resumed).length} ${utf8.encode(answer).length}',
        );
        File('${tmp.path}/withdraw').createSync();
        await file('revoked');
        await t.pump(const Duration(seconds: 11));
        await waitFor(find.text('登录并授权个人下单'));
        expect(provisional, findsNothing);
        expect(committed, findsNothing);
        await t.pumpWidget(const SizedBox.shrink());
        await t.pumpAndSettle();
        debugPrint(
          'VERIFIED live prefixes before commit, reconnected original, final digest and revocation',
        );
        return;
      }
      if (cancelling) {
        // A receipt is visible before the post-submit account refresh ends.
        await waitFor(
          find.byWidgetPredicate(
            (widget) =>
                widget is OutlinedButton &&
                widget.key == const ValueKey('order-cancel-review') &&
                widget.onPressed != null,
          ),
        );
        await tap('核对并取消任务');
        await waitFor(key('order-ca'));
        expect(key('order-prompt'), findsNothing);
        await signedIn(cancel: true);
        expect(find.textContaining('推理中 · 未结算'), findsOneWidget);
        File('${tmp.path}/cancel-reviewed').createSync();
        await file('confirm-allowed');
        await tap('确认取消此任务');
        await waitFor(find.textContaining('正在取消，等待执行设备完成清理'));
        expect(key('order-cancel-confirm'), findsNothing);
        expect(find.text('取消已确认，未扣费。'), findsNothing);
        expect(key('order-unused-hold'), findsNothing);
        File('${tmp.path}/cancel-pending').createSync();
        await file('released');
        await t.pump(const Duration(seconds: 4));
        await waitFor(find.text('取消已确认，未扣费。'));
        final uncharged = '原冻结额中未计费 ${reviewed["max"]} 开发微积分。';
        expect(t.widget<Text>(key('order-unused-hold')).data, uncharged);
        expect(find.textContaining('已取消 · 已结算'), findsOneWidget);
        await tap('退出取消流程并断开授权');
        await file('session-ended');
        await signedIn();
        await tap('只读查询');
        await waitFor(find.textContaining('已取消 · 已结算'));
        expect(find.textContaining('实际费用 0'), findsOneWidget);
        expect(t.widget<Text>(key('order-unused-hold')).data, uncharged);
        debugPrint(
          'CANCEL_HOLD pendingHidden=true matchedOriginal=true reopened=true',
        );
        expect(key('order-cancel-review'), findsNothing);
        expect(key('order-view-answer'), findsNothing);
        await tap('断开下单授权');
        await file('revoked');
        await t.pumpWidget(const SizedBox.shrink());
        await t.pumpAndSettle();
        debugPrint(
          'VERIFIED running to cancelling to cancelled after cleanup and original order recovery',
        );
        return;
      }
      final delivered = jsonDecode((await file('settled')).readAsStringSync());
      await tap('断开下单授权');
      await waitFor(key('order-ca'));
      await file('session-ended');
      expect(find.text('服务端订单回执'), findsNothing);
      await signedIn();
      if (fromTool) {
        expect(key('order-prompt'), findsNothing);
      } else {
        expect(
          t.widget<TextField>(key('order-prompt')).controller!.text,
          isEmpty,
        );
      }
      if (compare != null && market && !fromTool) {
        await tap('查找本机全部订单');
        await waitFor(find.text('只读查询'));
        await t.enterText(
          key('order-history-query'),
          delivered['job'] as String,
        );
        await t.pump();
        expect(find.text('只读查询'), findsNothing);
        await tap('查找记录');
        await waitFor(find.text('只读查询'));
        expect(find.text('服务端订单回执'), findsNothing);
        expect(
          t.widget<TextField>(key('order-history-query')).controller!.text,
          delivered['job'],
        );
        final match = find.ancestor(
          of: find.text('只读查询'),
          matching: find.byType(ListTile),
        );
        expect(match, findsOneWidget);
        expect(
          (t.widget<ListTile>(match).title! as Text).data,
          delivered['job'],
        );
        debugPrint('ORDER_HISTORY jobMatched=true autoReceipt=false');
      }
      await tap('只读查询');
      await waitFor(find.text('服务端订单回执'));
      expect(find.textContaining('成功 · 已结算'), findsOneWidget);
      expect(
        find.textContaining('实际费用 ${delivered["charge"]}'),
        findsOneWidget,
      );
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is SelectableText &&
              (w.data ?? '').startsWith('作业编号 ${delivered["job"]}\n'),
        ),
        findsOneWidget,
      );
      if (market) {
        final difference =
            BigInt.parse(reviewed['max'] as String) -
            BigInt.parse(delivered['charge'].toString());
        expect(
          t.widget<Text>(key('order-unused-hold')).data,
          '原冻结额中未计费 $difference 开发微积分。',
        );
        debugPrint('OFFER_RECEIPT originalHold=true uncharged=$difference');
        await tap('核对计量与复核状态');
        await waitFor(find.text('服务端与本机计算一致'));
        expect(find.text('已与下单时批准的设备和费率核对。'), findsOneWidget);
        expect(
          find.textContaining('实际结算 ${delivered["charge"]}'),
          findsOneWidget,
        );
        final breakdownCard = find.byKey(const ValueKey('delivery-bill'));
        expect(breakdownCard, findsOneWidget);
        expect(
          find.descendant(
            of: breakdownCard,
            matching: find.text('分账合计与实际结算一致。'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: breakdownCard,
            matching: find.text(difference.toString()),
          ),
          findsWidgets,
        );
        debugPrint('BILL_UI verified=true split=true uncharged=$difference');
        final quality = Platform.environment['ORANGE_QUALITY'] == '1';
        if (quality) {
          await tap('回答质量');
          await t.pumpAndSettle();
        }
        await tap('发起订单复核');
        await tap('确认本次操作');
        if (quality) {
          await waitFor(find.text('撤回复核'));
          expect(find.text('接受核对结果'), findsNothing);
          expect(find.textContaining('回答质量', findRichText: true), findsWidgets);
          debugPrint(
            'VERIFIED quality review requested and not closed by the requester',
          );
        } else {
          await waitFor(find.text('接受核对结果'));
          await tap('接受核对结果');
          await tap('确认本次操作');
          await waitFor(find.text('已接受核对结果。'));
          debugPrint('VERIFIED local market approval, bill and review closure');
        }
      }
      final reading = Platform.environment['ORANGE_READ_REPLY'] == '1';
      if (reading) {
        await tap('切换到只读模式查看回复');
        await waitFor(key('order-ca'));
        expect(key('order-prompt'), findsNothing);
        await t.enterText(
          key('order-ca'),
          File('${tmp.path}/ca.pem').readAsStringSync(),
        );
        await t.pump();
        await tap('登录并授权读取回复');
        await waitFor(key('order-proof'));
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        final confirmation = await file('confirmation');
        final proof = jsonDecode(confirmation.readAsStringSync());
        confirmation.deleteSync();
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await t.pump();
        expect(
          find.byWidgetPredicate(
            (w) =>
                w is SelectableText &&
                (w.data ?? '').contains(proof['grant'] as String),
          ),
          findsOneWidget,
        );
        expect(key('order-answer'), findsNothing);
        await t.enterText(key('order-proof'), proof['proof'] as String);
        await t.pump();
        await tap('确认配对并读取回复');
        await waitFor(key('order-answer'));
        final text = t.widget<SelectableText>(key('order-answer')).data!;
        final digest = await t.runAsync(() async {
          final hash = await Process.start('/usr/bin/shasum', ['-a', '256']);
          hash.stdin.add(utf8.encode(text));
          await hash.stdin.close();
          final raw = await hash.stdout.transform(utf8.decoder).join();
          expect(await hash.exitCode, 0);
          return raw.split(' ').first;
        });
        expect(digest, delivered['digest']);
        expect(find.text('提交编号 ${delivered["commit"]}'), findsOneWidget);
      }
      File('${tmp.path}/withdraw').createSync();
      await file('revoked');
      await t.pump(const Duration(seconds: 11));
      await waitFor(find.text('登录并授权个人下单'));
      if (reading) {
        expect(key('order-answer'), findsNothing);
        expect(find.textContaining('授权或原始输入已失效'), findsOneWidget);
        debugPrint('VERIFIED exact committed text and revoked view');
      }
      expect(find.text('服务端订单回执'), findsNothing);
      expect(key('order-prompt'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    },
    timeout: const Timeout(Duration(minutes: 4)),
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
