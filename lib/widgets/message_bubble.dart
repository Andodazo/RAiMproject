//chat画面の一件分のメッセージを吹き出しとして表示する
import 'package:flutter/material.dart';
import 'package:raim_prototype/models/message.dart';
import 'package:raim_prototype/widgets/chat_time.dart';

class MessageBubble extends StatelessWidget {
  final Message message;

  /// 吹き出しの中に「感情: happy」を出すか（設定の「吹き出しに感情を出す」）。
  ///
  /// 以前は常に出していたが、確かめるためのもので普段は要らないので、
  /// 設定で切り替えられるようにした（既定は出さない）。
  final bool showEmotion;

  const MessageBubble({
    super.key,
    required this.message,
    this.showEmotion = false,
  });

  @override
  Widget build(BuildContext context) {
    //メッセージがユーザーの発言かどうかを判定
    final isUser = message.role == MessageRole.user;
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Column(
        // 時刻は吹き出しと同じ側の端に寄せる（自分は右下、ライムは左下）
        crossAxisAlignment: isUser
            ? CrossAxisAlignment.end
            : CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            margin: const EdgeInsets.only(top: 4, left: 8, right: 8),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: isUser ? Colors.blue[100] : Colors.grey[200],
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(message.text),
                if (showEmotion && message.emotion != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      '感情: ${message.emotion}',
                      style: TextStyle(fontSize: 10, color: Colors.grey[600]),
                    ),
                  ),
              ],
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
