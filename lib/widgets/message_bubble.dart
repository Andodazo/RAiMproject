//chat画面の一件分のメッセージを吹き出しとして表示する
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:raim_prototype/models/message.dart';
import 'package:raim_prototype/theme/raim_colors.dart';
import 'package:raim_prototype/widgets/chat_time.dart';

class MessageBubble extends StatelessWidget {
  // 色は RaimColors にまとめた（2026-12-04）。以前は Flutter の初期の色に近い
  // 薄い黄緑（#C7EF53）と白で、アプリの他の所と色がそろっていなかった
  static const assistantBackgroundColor = RaimColors.assistantBubble;
  static const errorBorderColor = RaimColors.warn;

  /// 吹き出しの角の丸み。しっぽ側（自分は右下、ライムは左下）だけ小さくする
  static const double _radius = 20;
  static const double _tailRadius = 6;

  /// 届いてからこの時間内に出た吹き出しだけ、ふわっと出す。
  /// 履歴やスクロールで戻ってきた吹き出しまで動くと落ち着かないため
  static const Duration _appearWindow = Duration(seconds: 3);

  final Message message;
  final VoidCallback? onRetry;

  /// 吹き出しの中に「感情: happy」を出すか（設定の「吹き出しに感情を出す」）。
  ///
  /// 以前は常に出していたが、確かめるためのもので普段は要らないので、
  /// 設定で切り替えられるようにした（既定は出さない）。
  final bool showEmotion;

  const MessageBubble({
    super.key,
    required this.message,
    this.showEmotion = false,
    this.onRetry,
  });

  static Future<void> copyText(BuildContext context, String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!context.mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text('コピーしました'),
          duration: Duration(seconds: 1),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    //メッセージがユーザーの発言かどうかを判定
    final isUser = message.role == MessageRole.user;
    final maxWidth = MediaQuery.sizeOf(context).width * 0.8;
    // 自分の発言とエラーは暗い半透明の地に白い文字、ライムはライム色に黒い文字
    final background = message.isError
        ? RaimColors.glass
        : isUser
        ? RaimColors.userBubble
        : assistantBackgroundColor;
    final textColor = message.isError || isUser
        ? RaimColors.text
        : RaimColors.onAssistantBubble;
    final border = message.isError
        ? Border.all(color: errorBorderColor)
        : isUser
        ? Border.all(color: RaimColors.userBubbleEdge)
        : null;
    final fresh =
        DateTime.now().difference(message.timestamp).abs() < _appearWindow;
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Column(
        // 時刻は吹き出しと同じ側の端に寄せる（自分は右下、ライムは左下）
        crossAxisAlignment: isUser
            ? CrossAxisAlignment.end
            : CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          BubbleAppear(
            animate: fresh,
            child: GestureDetector(
            onLongPress: message.text.trim().isEmpty
                ? null
                : () => copyText(context, message.text),
            child: Container(
              constraints: BoxConstraints(maxWidth: maxWidth),
              margin: const EdgeInsets.only(top: 4, left: 8, right: 8),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: background,
                borderRadius: BorderRadius.only(
                  topLeft: const Radius.circular(_radius),
                  topRight: const Radius.circular(_radius),
                  bottomLeft: Radius.circular(isUser ? _radius : _tailRadius),
                  bottomRight: Radius.circular(isUser ? _tailRadius : _radius),
                ),
                border: border,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    message.text,
                    style: TextStyle(color: textColor, height: 1.5),
                  ),
                  if (showEmotion && message.emotion != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '感情: ${message.emotion}',
                        style: TextStyle(
                          fontSize: 10,
                          color: textColor.withValues(alpha: 0.6),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          ),
          if (message.canRetry)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: OutlinedButton(
                onPressed: onRetry,
                style: OutlinedButton.styleFrom(
                  foregroundColor: RaimColors.text,
                  disabledForegroundColor: RaimColors.textFaint,
                  backgroundColor: RaimColors.glass,
                  side: const BorderSide(color: RaimColors.warn),
                ),
                child: const Text('もう一度送る'),
              ),
            ),
          // 送った時刻。以前は無く、いつの会話か分からなかった
          Padding(
            padding: const EdgeInsets.only(
              top: 2,
              bottom: 4,
              left: 12,
              right: 12,
            ),
            child: Text(
              ChatTime.time(message.timestamp),
              // 3D の背景の上でも読めるよう、薄い影を付ける
              style: const TextStyle(
                fontSize: 10,
                color: RaimColors.textSub,
                shadows: [Shadow(color: Color(0xCC000000), blurRadius: 3)],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 吹き出しを下からふわっと出す（0.2秒。2026-12-04）。
///
/// [animate] が false のとき（履歴、スクロールで戻ってきた吹き出し）はそのまま出す。
class BubbleAppear extends StatelessWidget {
  const BubbleAppear({super.key, required this.animate, required this.child});

  final bool animate;
  final Widget child;

  static const Duration duration = Duration(milliseconds: 200);

  @override
  Widget build(BuildContext context) {
    if (!animate) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: duration,
      curve: Curves.easeOutCubic,
      child: child,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(
          offset: Offset(0, (1 - t) * 8),
          child: child,
        ),
      ),
    );
  }
}
