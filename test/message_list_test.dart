import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:raim_prototype/models/llm_response.dart';
import 'package:raim_prototype/models/message.dart';
import 'package:raim_prototype/providers/chat_provider.dart';
import 'package:raim_prototype/providers/voice_settings_provider.dart';
import 'package:raim_prototype/widgets/message_list.dart';

import 'review/support/fakes.dart';

class _ControlledServer extends FakeRaimServer {
  final sent = <String>[];
  late StreamController<LLMResponse> _reply;

  @override
  Stream<LLMResponse> sendMessage(
    String userInput, {
    List<Message> history = const [],
    List<Map<String, dynamic>>? images,
    String? requestId,
    String? threadId,
  }) {
    sent.add(userInput);
    _reply = StreamController<LLMResponse>();
    return _reply.stream;
  }

  void reply(Map<String, dynamic> json, {bool done = true}) {
    _reply.add(LLMResponse.fromJson(json));
    if (done) unawaited(_reply.close());
  }
}

Widget _host(ChatProvider chat, {ValueNotifier<double>? height}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider.value(value: chat),
      ChangeNotifierProvider(create: (_) => VoiceSettingsProvider()),
    ],
    child: MaterialApp(
      theme: ThemeData(splashFactory: NoSplash.splashFactory),
      home: Scaffold(
        body: height == null
            ? const MessageList()
            : ValueListenableBuilder<double>(
                valueListenable: height,
                child: const MessageList(),
                builder: (context, value, child) =>
                    SizedBox(height: value, child: child),
              ),
      ),
    ),
  );
}

ScrollPosition _position(WidgetTester tester) =>
    tester.widget<ListView>(find.byType(ListView)).controller!.position;

Future<void> _readOlderMessages(WidgetTester tester) async {
  await tester.drag(find.byType(ListView), const Offset(0, 330));
  await tester.pumpAndSettle();
  expect(_position(tester).extentAfter, greaterThan(120));
}

void main() {
  late _ControlledServer server;
  late ChatProvider chat;

  setUp(() {
    server = _ControlledServer();
    server.onThreadHistory = (id, _) async =>
        history(id, [for (var i = 0; i < 60; i++) '過去の発言 $i']);
    chat = ChatProvider(server, FakeUnity(), audioQueue: FakeAudioQueue());
    addTearDown(chat.dispose);
  });

  testWidgets('空の会話では何も出さない（話題の例のボタンも出さない）', (tester) async {
    await tester.pumpWidget(_host(chat));
    expect(find.text('ライムに話しかけてみて'), findsNothing);
    expect(find.byType(ActionChip), findsNothing);
    expect(find.byType(ListView), findsNothing);
  });

  testWidgets('自分の送信では末尾へ戻り、閲覧中の返答とエラーにはボタンが出る', (tester) async {
    await chat.switchThread('test-thread');
    await tester.pumpWidget(_host(chat));
    await tester.pumpAndSettle();
    await _readOlderMessages(tester);

    unawaited(chat.sendUserMessage('新しい質問'));
    await tester.pumpAndSettle();
    expect(_position(tester).extentAfter, closeTo(0, 0.5));

    await _readOlderMessages(tester);
    final readingOffset = _position(tester).pixels;
    server.reply({'type': 'text_chunk', 'text': '返事の途中'}, done: false);
    await tester.pumpAndSettle();
    expect(_position(tester).pixels, closeTo(readingOffset, 0.5));
    final newReply = find.text('新しい返事');
    expect(newReply, findsOneWidget);
    await tester.tap(newReply);
    await tester.pumpAndSettle();
    expect(_position(tester).extentAfter, closeTo(0, 0.5));
    expect(newReply, findsNothing);

    await _readOlderMessages(tester);
    final messageCount = chat.messages.length;
    server.reply({'type': 'error', 'text': 'SocketException'});
    await tester.pumpAndSettle();
    expect(chat.messages, hasLength(messageCount));
    expect(newReply, findsOneWidget);
  });

  testWidgets('リストが縮むときは末尾の閲覧と過去の閲覧をそれぞれ保つ', (tester) async {
    final height = ValueNotifier<double>(460);
    addTearDown(height.dispose);
    await chat.switchThread('test-thread');
    await tester.pumpWidget(_host(chat, height: height));
    await tester.pumpAndSettle();
    expect(_position(tester).extentAfter, closeTo(0, 0.5));

    height.value = 300;
    await tester.pumpAndSettle();
    expect(_position(tester).extentAfter, closeTo(0, 0.5));

    await _readOlderMessages(tester);
    final readingOffset = _position(tester).pixels;
    height.value = 220;
    await tester.pumpAndSettle();
    expect(_position(tester).pixels, closeTo(readingOffset, 0.5));
  });

  testWidgets('長さの違う発言でも、指で少しずつ上へスクロールできる（末尾へ引き戻さない）', (tester) async {
    // 2026-12-04 実機で会話をスクロールできなかった。ListView.builder は上へ進むたびに
    // 全体の長さの見積もりが変わり、そのたびに末尾へ戻していた
    server.onThreadHistory = (id, _) async => history(id, [
          for (var i = 0; i < 60; i++)
            i.isEven ? '短い $i' : '長い発言 $i ${'とても長い文章です。' * (1 + i % 7)}',
        ]);
    await chat.switchThread('test-thread');
    await tester.pumpWidget(_host(chat));
    await tester.pumpAndSettle();
    expect(_position(tester).extentAfter, closeTo(0, 0.5));

    final gesture =
        await tester.startGesture(tester.getCenter(find.byType(ListView)));
    for (var i = 0; i < 30; i++) {
      await gesture.moveBy(const Offset(0, 20));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await gesture.up();
    await tester.pumpAndSettle();
    expect(_position(tester).extentAfter, greaterThan(300));
  });
}
