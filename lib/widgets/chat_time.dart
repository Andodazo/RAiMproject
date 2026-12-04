// 吹き出しの下に出す時刻と、日付の区切りの文字を作る。
//
// 以前は吹き出しに時刻が無く、履歴を遡ってもいつの会話か分からなかった。
// Message.timestamp は前から持っているので、表示だけを足す。
//
// 履歴の時刻はサーバーから UTC で届く（DateTime.tryParse で isUtc の DateTime になる）。
// そのまま時と分を読むと 9時間ずれるので、必ず toLocal() してから使う。
import 'package:flutter/material.dart';
import 'package:raim_prototype/theme/raim_colors.dart';

class ChatTime {
  ChatTime._();

  static const List<String> _weekdays = ['月', '火', '水', '木', '金', '土', '日'];

  /// 吹き出しの下の時刻。例: 14:05
  static String time(DateTime timestamp) {
    final t = timestamp.toLocal();
    return '${t.hour.toString().padLeft(2, '0')}:'
        '${t.minute.toString().padLeft(2, '0')}';
  }

  /// 同じ日（端末の時刻で）かどうか
  static bool sameDay(DateTime a, DateTime b) {
    final x = a.toLocal();
    final y = b.toLocal();
    return x.year == y.year && x.month == y.month && x.day == y.day;
  }

  /// 日付の区切りの文字。今日 / 昨日 / 11月28日(金) / 2025年12月3日(水)
  ///
  /// [now] はテストで日付を固定するため。
  static String dateLabel(DateTime timestamp, {DateTime? now}) {
    final t = timestamp.toLocal();
    final today = (now ?? DateTime.now()).toLocal();
    if (sameDay(t, today)) return '今日';
    // 日数の差は時と分を落として数える（夏時間の無い日本でも、引き算のずれを避ける）
    final yesterday = DateTime(today.year, today.month, today.day - 1);
    if (sameDay(t, yesterday)) return '昨日';
    final weekday = _weekdays[t.weekday - 1];
    if (t.year == today.year) return '${t.month}月${t.day}日($weekday)';
    return '${t.year}年${t.month}月${t.day}日($weekday)';
  }

  /// 発言の上に日付の区切りを出すか。
  ///
  /// 一覧の先頭（[previous] が null）か、1つ前の発言と日付が違うときに出す。
  static bool needsSeparator(DateTime? previous, DateTime current) {
    if (previous == null) return true;
    return !sameDay(previous, current);
  }
}

/// 中央寄せの日付の区切り
class ChatDateSeparator extends StatelessWidget {
  const ChatDateSeparator({
    super.key,
    required this.timestamp,
    // 3D の背景に溶けて読みにくかったので、半透明の暗い帯を敷く（2026-12-04）
    this.color = RaimColors.textSub,
    this.background = RaimColors.glass,
    this.fontSize = 11.5,
  });

  final DateTime timestamp;
  final Color color;
  final Color background;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
          decoration: BoxDecoration(
            color: background,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            ChatTime.dateLabel(timestamp),
            style: TextStyle(color: color, fontSize: fontSize),
          ),
        ),
      ),
    );
  }
}
