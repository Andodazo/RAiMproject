import 'package:flutter_test/flutter_test.dart';
import 'package:raim_prototype/widgets/chat_time.dart';

void main() {
  // 端末の時刻で 2026-12-02(水) 10:05
  final now = DateTime(2026, 12, 2, 10, 5);

  test('時刻は 2桁の時:分', () {
    expect(ChatTime.time(DateTime(2026, 12, 2, 9, 3)), '09:03');
    expect(ChatTime.time(DateTime(2026, 12, 2, 23, 59)), '23:59');
  });

  test('履歴の UTC の時刻は端末の時刻に直して出す', () {
    final utc = DateTime.utc(2026, 12, 2, 1, 5);
    final local = utc.toLocal();
    final expected =
        '${local.hour.toString().padLeft(2, '0')}:'
        '${local.minute.toString().padLeft(2, '0')}';
    expect(ChatTime.time(utc), expected);
  });

  test('日付の区切り: 今日 / 昨日 / 今年 / 去年以前', () {
    expect(ChatTime.dateLabel(DateTime(2026, 12, 2, 0, 0), now: now), '今日');
    expect(ChatTime.dateLabel(DateTime(2026, 12, 1, 23, 59), now: now), '昨日');
    expect(
      ChatTime.dateLabel(DateTime(2026, 11, 28, 12), now: now),
      '11月28日(土)',
    );
    expect(
      ChatTime.dateLabel(DateTime(2025, 12, 3, 12), now: now),
      '2025年12月3日(水)',
    );
  });

  test('月初めの「昨日」は前の月の末日', () {
    final first = DateTime(2026, 12, 1, 8);
    expect(ChatTime.dateLabel(DateTime(2026, 11, 30, 22), now: first), '昨日');
  });

  test('区切りは先頭と、日付が変わった所だけ', () {
    final a = DateTime(2026, 12, 1, 23, 50);
    final b = DateTime(2026, 12, 1, 23, 58);
    final c = DateTime(2026, 12, 2, 0, 1);
    expect(ChatTime.needsSeparator(null, a), isTrue);
    expect(ChatTime.needsSeparator(a, b), isFalse);
    expect(ChatTime.needsSeparator(b, c), isTrue);
  });
}
