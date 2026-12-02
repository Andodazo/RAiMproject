//chat画面の一件分のメッセージを吹き出しとして表示する
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:raim_prototype/models/message.dart';
import 'package:raim_prototype/widgets/chat_time.dart';

class MessageBubble extends StatelessWidget {
  static const assistantBackgroundColor = Color(0xFFC7EF53);
  static const errorBorderColor = Color(0xFFF3A3A3);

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
    final background = message.isError
        ? const Color(0xFFFFEEEE)
        : isUser
        ? const Color(0xE6FFFFFF)
        : assistantBackgroundColor;
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Column(
        // 時刻は吹き出しと同じ側の端に寄せる（自分は右下、ライムは左下）
        crossAxisAlignment: isUser
            ? CrossAxisAlignment.end
            : CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          GestureDetector(
            onLongPress: message.text.trim().isEmpty
                ? null
                : () => copyText(context, message.text),
            child: Container(
              constraints: BoxConstraints(maxWidth: maxWidth),
              margin: const EdgeInsets.only(top: 4, left: 8, right: 8),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: background,
                borderRadius: BorderRadius.circular(12),
                border: message.isError
                    ? Border.all(color: errorBorderColor)
                    : null,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    message.text,
                    style: const TextStyle(color: Colors.black),
                  ),
                  if (showEmotion && message.emotion != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '感情: ${message.emotion}',
                        style: const TextStyle(
                          fontSize: 10,
                          color: Colors.black54,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (message.canRetry)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: OutlinedButton(
                onPressed: onRetry,
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.white,
                  disabledForegroundColor: Colors.white54,
                  side: const BorderSide(color: Colors.white38),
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
              style: const TextStyle(fontSize: 10, color: Colors.white60),
            ),
          ),
        ],
      ),
    );
  }
}
