// 課題4: 返事を途中まで流したあとでエラーになると、途中の文が正しい返事のように残り、
//        声も鳴り続ける
//
//   flutter test test/review/item4_partial_reply_error_test.dart

import 'package:flutter_test/flutter_test.dart';
import 'package:raim_prototype/models/message.dart';
import 'package:raim_prototype/providers/chat_provider.dart';

import 'support/fakes.dart';

const _sendErrorText = 'うまく届かなかったみたい…。';

List<String> assistantTexts(ChatProvider chat) => chat.messages
    .where((m) => m.role == MessageRole.assistant)
    .map((m) => m.text)
    .toList();

void main() {
  late FakeUnity unity;
  late FakeAudioQueue audio;

  setUp(() {
    unity = FakeUnity();
    audio = FakeAudioQueue();
  });

  ChatProvider build(List<Map<String, dynamic>> script) {
    final chat = ChatProvider(ScriptedLlm(script), unity, audioQueue: audio);
    addTearDown(chat.dispose);
    return chat;
  }

  test('途中の文（吹き出しが分かれた前の分も）を消し、エラーだけを残す', () async {
    final chat = build([
      {'type': 'metadata', 'emotion': 'happy'},
      {'type': 'text_chunk', 'text': '前半の文。'},
      {'type': 'bubble_break'},
      {'type': 'text_chunk', 'text': '後半の文。'},
      {'type': 'error', 'text': 'うまく返事を作れませんでした'},
    ]);

    await chat.sendUserMessage('こんにちは');

    final texts = assistantTexts(chat);
    expect(texts.any((t) => t.contains('前半の文')), isFalse,
        reason: '吹き出しが分かれた前の分の途中の文が残っている');
    expect(texts.any((t) => t.contains('後半の文')), isFalse, reason: '途中の文が残っている');
    expect(texts, [_sendErrorText], reason: 'エラーの知らせだけが残るはず');
    expect(chat.messages.last.isError, isTrue);
    expect(chat.messages.first.text, 'こんにちは', reason: '送った発言まで消えている');
    expect(chat.isLoading, isFalse);
  });

  test('途中の文を消したら、声を止めて Unity に失敗を知らせる', () async {
    final chat = build([
      {'type': 'text_chunk', 'text': '前半の文。'},
      {'type': 'bubble_break'},
      {'type': 'error', 'text': 'うまく返事を作れませんでした'},
    ]);

    final resetsBefore = audio.resetCount;
    await chat.sendUserMessage('こんにちは');

    expect(audio.resetCount, greaterThan(resetsBefore), reason: '声を止めていない（音声キューを reset していない）');
    expect(unity.errors, isNotEmpty, reason: 'Unity（Windows の吹き出し）に失敗を知らせていない');
  });

  test('本文が来る前のエラーも、利用者向けの文を出す', () async {
    final chat = build([
      {'type': 'error', 'text': '接続を新しくしました'},
    ]);

    await chat.sendUserMessage('こんにちは');

    expect(assistantTexts(chat), [_sendErrorText]);
    expect(unity.errors, [_sendErrorText]);
    expect(chat.messages.first.text, 'こんにちは');
  });

  test('前の返事の文は、次の返事のエラーで消さない', () async {
    final chat = ChatProvider(
      ScriptedLlm.sequence([
        [
          {'type': 'text_chunk', 'text': '1回目の返事。'},
          {'type': 'chat_end'},
        ],
        [
          {'type': 'text_chunk', 'text': '2回目の途中。'},
          {'type': 'error', 'text': '失敗しました'},
        ],
      ]),
      unity,
      audioQueue: audio,
    );
    addTearDown(chat.dispose);

    await chat.sendUserMessage('1回目');
    await chat.sendUserMessage('2回目');

    expect(chat.messages.map((m) => m.text), ['1回目', '1回目の返事。', '2回目', _sendErrorText],
        reason: '消すのは失敗した返事の途中の文だけ');
  });

  test('通信に失敗した発言を再送し、古いエラーは再送できなくする', () async {
    final llm = ScriptedLlm.sequence([
      [
        {'type': 'error', 'text': 'SocketException: offline'},
      ],
      [
        {'type': 'text_chunk', 'text': '届いたよ。'},
        {'type': 'chat_end'},
      ],
    ]);
    final chat = ChatProvider(llm, unity, audioQueue: audio);
    addTearDown(chat.dispose);

    await chat.sendUserMessage('こんにちは');
    final error = chat.messages.last;
    expect(error.isError, isTrue);
    expect(chat.canRetry(error), isTrue);

    await chat.retryMessage(error);
    await chat.retryMessage(error);

    expect(llm.calls, 2);
    expect(
      chat.messages.where((m) => m.role == MessageRole.user).map((m) => m.text),
      ['こんにちは'],
    );
    expect(chat.messages.last.text, '届いたよ。');
    expect(chat.messages.last.isError, isFalse);
    expect(chat.canRetry(error), isFalse);
  });

  test('別の発言を送ると古いエラーの再送を無効にする', () async {
    final chat = build([{'type': 'error', 'text': 'SocketException'}]);
    await chat.sendUserMessage('先の発言');
    final firstError = chat.messages.last;
    await chat.sendUserMessage('次の発言');

    final errors = chat.messages.where((message) => message.isError).toList();
    expect(errors, hasLength(2));
    expect(errors.first.canRetry, isFalse);
    expect(chat.canRetry(firstError), isFalse);
    expect(chat.canRetry(errors.last), isTrue);
  });
}
