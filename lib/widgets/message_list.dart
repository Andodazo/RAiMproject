//ユーザー入力後を含む、会話履歴を画面に表示・更新する処理
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:provider/provider.dart';
import 'package:raim_prototype/providers/chat_provider.dart';
import 'package:raim_prototype/providers/voice_settings_provider.dart';
import 'package:raim_prototype/widgets/chat_time.dart';
import 'package:raim_prototype/widgets/message_bubble.dart';
import 'package:raim_prototype/widgets/planner_card_view.dart';
import 'package:raim_prototype/models/message.dart';
import 'package:raim_prototype/services/raim_log.dart';
import 'package:raim_prototype/theme/raim_colors.dart';

class MessageList extends StatefulWidget {
  const MessageList({super.key});

  @override
  State<MessageList> createState() => _MessageListState();
}

class _MessageListState extends State<MessageList> {
  final ScrollController _scrollController = ScrollController();
  static const double _followThreshold = 120;

  List<Message> _previousMessages = const [];
  String? _threadId;
  int? _seenUserSend;
  bool _followLatest = true;
  bool _hasNewReply = false;
  bool _followScheduled = false;
  bool _forceFollow = false;

  /// 指で動かしている（はじいて流れている間も含む）か。
  ///
  /// 以前はこの間も、全体の長さの見積もりが変わるたび（ListView.builder は
  /// 上へ進むと見積もりが変わる）に末尾へ引き戻していて、実機で会話を
  /// スクロールできなかった（2026-12-04）。動かしている間は追いかけない。
  bool _userScrolling = false;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_handleScroll);
  }

  bool get _isNearBottom {
    if (!_scrollController.hasClients) return true;

    final position = _scrollController.position;
    return position.hasContentDimensions &&
        position.extentAfter <= _followThreshold;
  }

  void _handleScroll() {
    // 指で動かしている間は、末尾近くでも「最新を追う」に戻さない
    if (_userScrolling) return;
    _followLatest = _isNearBottom;
    if (_followLatest && _hasNewReply) {
      setState(() => _hasNewReply = false);
    }
  }

  // レイアウト後の末尾へ移動する。入力欄の伸縮などで表示範囲が
  // 変わった場合も、最新を見ていたときは新しい末尾へ追従する。
  void _scheduleFollow({bool force = false}) {
    _forceFollow = _forceFollow || force;
    if (_followScheduled) return;
    _followScheduled = true;
    final binding = WidgetsBinding.instance;
    binding.addPostFrameCallback((_) {
      final shouldFollow =
          _forceFollow || (_followLatest && !_userScrolling);
      _forceFollow = false;
      _followScheduled = false;
      if (!mounted || !shouldFollow || !_scrollController.hasClients) return;
      final position = _scrollController.position;
      if (!position.hasContentDimensions) return;
      _followLatest = true;
      if (position.pixels != position.maxScrollExtent) {
        position.jumpTo(position.maxScrollExtent);
      }
    });
    binding.ensureVisualUpdate();
  }

  /// 前の会話のカードで開いた発言（focusSerial）。処理したものは繰り返さない
  int _handledFocus = 0;
  final GlobalKey _focusKey = GlobalKey();

  /// 開いた発言まで送る。ListView.builder は画面外の行を作らないので、
  /// まず位置の見当で飛んでから、行ができたら ensureVisible で合わせる
  void _scheduleFocus(int rawIndex, int itemCount) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final position = _scrollController.position;
      final ratio = itemCount <= 1 ? 0.0 : rawIndex / (itemCount - 1);
      if (_followLatest) return;
      _scrollController.jumpTo(
        (position.maxScrollExtent * ratio).clamp(0.0, position.maxScrollExtent),
      );
      _followLatest = false;
      _ensureFocusVisible(3);
    });
  }

  void _ensureFocusVisible(int triesLeft) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _followLatest) return;
      final focusContext = _focusKey.currentContext;
      if (focusContext != null) {
        Scrollable.ensureVisible(focusContext, alignment: 0.3);
        _followLatest = false;
      } else if (triesLeft > 0) {
        _ensureFocusVisible(triesLeft - 1);
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    _scrollController.removeListener(_handleScroll);
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 吹き出しに「感情: …」を出すか（設定で切り替える）
    final showEmotion =
        context.select<VoiceSettingsProvider, bool>((s) => s.showEmotion);
    //chatproviderの状態変化を監視
    return Consumer<ChatProvider>(
      builder: (context, provider, child) {
        //会話履歴の取得(ユーザー・AIどちらとも)
        final messages = provider.messages;

        // ============================================================
        // tool_call 表示用の状態
        // ============================================================
        // RAiM v2.2 では、検索などの外部ツール実行中に tool_call が届く。
        // ChatProvider 側で _toolStatus に入れた文を、ここで一時表示する。
        //
        // 例: 「ラーメンの歴史を検索しています」
        //
        // toolStatus は通常の Message ではないため、
        // ListView の itemCount と index を手動で調整する。
        final hasToolStatus = provider.toolStatus != null && provider.toolStatus!.isNotEmpty;
        // 追加: Tool状態を表示する位置
        final toolStatusIndex = messages.length;
        // metadata受信中だけ考え中表示を追加する
        final showThinking = provider.isThinking;
        // 考え中表示を追加する位置
        final thinkingIndex = messages.length + (hasToolStatus ? 1 : 0);
        final latest = messages.lastOrNull;
        final previousLatest = _previousMessages.lastOrNull;
        final threadChanged = _threadId != provider.currentThreadId &&
            !messages.contains(_previousMessages.firstOrNull);
        final sentByUser =
            _seenUserSend != null && _seenUserSend != provider.userSendSerial;
        final hasReply = latest != null &&
            latest.role == MessageRole.assistant &&
            (latest.text.isNotEmpty || latest.plannerCard != null) &&
            (latest.timestamp != previousLatest?.timestamp ||
                latest.text != previousLatest?.text) &&
            !_previousMessages.contains(latest);
        _threadId = provider.currentThreadId;
        _seenUserSend = provider.userSendSerial;
        _previousMessages = messages;

        if (messages.isEmpty &&
            !hasToolStatus &&
            !provider.isLoading &&
            !provider.hasMoreHistory) {
          _followLatest = true;
          _hasNewReply = false;
          // 空の会話では何も出さず、入力欄の「何でも話してね」だけを見せる。
          // 話題の例のボタンを置いていたが、ライムの体に重なり、
          // 上のバーと見た目もそろわず安っぽく見えたので外した（2026-12-04）
          return const SizedBox.shrink();
        }

        // 過去メッセージの遡り。
        //
        // サーバーは1回の応答で一定量しか返さない（WebSocket の送信上限のため）。
        // 続きがある場合は先頭に「もっと見る」を置く。
        //
        // スクロール位置を監視する自動読み込みにすると、
        // 差し込み後に表示位置が飛ぶ扱いが要る。明示的なボタンの方が
        // 挙動が読みやすいのでこちらにしている。
        final showLoadOlder = provider.hasMoreHistory;
        final loadOlderOffset = showLoadOlder ? 1 : 0;

        final itemCount = loadOlderOffset +
            messages.length +
            (hasToolStatus ? 1 : 0) +
            (showThinking ? 1 : 0);
        final focusIndex = provider.focusIndex;
        final focusChanged = provider.focusSerial != _handledFocus;
        if (focusChanged && focusIndex != null) {
          _handledFocus = provider.focusSerial;
        }
        if (sentByUser) {
          _hasNewReply = false;
          _scheduleFollow(force: true);
        } else if (focusChanged && focusIndex != null) {
          _followLatest = false;
          _hasNewReply = false;
          _scheduleFocus(focusIndex + loadOlderOffset, itemCount);
        } else if (threadChanged) {
          _hasNewReply = false;
          _scheduleFollow(force: true);
        } else if (_followLatest) {
          _scheduleFollow();
        } else if (hasReply) {
          _hasNewReply = true;
        }

        final list = ListView.builder(
          controller: _scrollController,
          padding: const EdgeInsets.all(8),
          itemCount: itemCount,
          itemBuilder: (context, rawIndex) {
            // 先頭の「もっと見る」
            if (showLoadOlder && rawIndex == 0) {
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Center(
                  child: provider.isLoadingOlder
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            color: RaimColors.lime,
                            strokeWidth: 2,
                          ),
                        )
                      : TextButton(
                          onPressed: () => provider.loadOlderMessages(),
                          child: const Text(
                            'もっと見る',
                            style: TextStyle(
                              color: RaimColors.lime,
                              fontSize: 13,
                            ),
                          ),
                        ),
                ),
              );
            }

            // 以降は「もっと見る」の分だけ添字をずらす
            final index = rawIndex - loadOlderOffset;
            // ============================================================
            // tool_call の状態表示
            // ============================================================
            // 検索などの外部処理中だけ表示する。
            // chat_end が来て ChatProvider 側で toolStatus が null になると消える。
            if (hasToolStatus && index == toolStatusIndex) {
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    provider.toolStatus!,
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.7),
                      fontSize: 13,
                    ),
                  ),
                ),
              );
            }
            // 考え中は、ライムの吹き出しの中で点が動く形にする。
            // 以前は吹き出しの外に「考え中…」と文字で出していたが、
            // 返事が届くと同じ場所に吹き出しが現れるので、吹き出しの形で待つ方が自然。
            if (showThinking && index == thinkingIndex) {
              return const ThinkingBubble();
            }

            final message = messages[index];

            // 日付が変わる所（と一覧の先頭）に「今日」「昨日」「11月28日(金)」の区切りを入れる。
            // 以前は区切りが無く、遡るといつの会話か分からなかった
            final showDate = ChatTime.needsSeparator(
                index > 0 ? messages[index - 1].timestamp : null,
                message.timestamp);
            Widget withDate(Widget child) => showDate
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ChatDateSeparator(timestamp: message.timestamp),
                      child,
                    ],
                  )
                : child;

            // 予定のカード（入れたよ・予定に入れる？）。時刻は付けない（直前の返事に付いている）
            final plannerCard = message.plannerCard;
            if (plannerCard != null) {
              return withDate(PlannerCardView(card: plannerCard));
            }

            // MessageBubble と同じ判定方法に変更
            final isUser = message.role == MessageRole.user;

            // Messageモデル内の画像パスプロパティ名に合わせる
            final hasImages = message.selectedImagePaths != null && message.selectedImagePaths!.isNotEmpty;

            final focused = focusIndex == index;
            return withDate(Container(
              key: focused ? _focusKey : null,
              decoration: focused
                  ? BoxDecoration(
                      border: Border.all(color: RaimColors.lime.withValues(alpha: 0.6)),
                      borderRadius: BorderRadius.circular(14),
                    )
                  : null,
              child: Column(
              crossAxisAlignment: isUser ? CrossAxisAlignment.end : CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                // 画像データがある場合、プレビューと同じ見た目のContainerを表示
                if (hasImages)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                    child: Wrap(
                      spacing: 12, // プレビューの隙間と同じ
                      runSpacing: 8,
                      children: message.selectedImagePaths!.map<Widget>((imagePath) {
                        return Container(
                          width: 130,  // チャット欄で見やすいようにプレビューより少し大きめに
                          height: 130,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(12), // プレビューと共通の丸み
                            border: Border.all(
                              color: RaimColors.textFaint, // プレビューと共通のガラス風の白い細枠
                              width: 1.5,
                            ),
                            //FileImageでの描画に統一
                            image: DecorationImage(
                              image: FileImage(File(imagePath)),
                              fit: BoxFit.cover, // プレビューと同じく全体をカバー
                              // 履歴の画像は端末のローカルパスを指している。
                              // 再インストール後・別端末・元画像を消したあとは
                              // 読み込めず、例外がログに出て枠だけが残っていた。
                              onError: (error, stackTrace) {
                                RaimLog.d('[MessageList] 画像を表示できません');
                              },
                            ),
                          ),
                          child: _MissingImageHint(path: imagePath),
                        );
                      }).toList(),
                    ),
                  ),          
                  //各メッセージを吹き出し表示。※ユーザーなら右・AIなら左の処理はmessage_bubbleが担当
                  MessageBubble(
                    message: message,
                    showEmotion: showEmotion,
                    onRetry: provider.canRetry(message)
                        ? () => provider.retryMessage(message)
                        : null,
                  ),
              ],
              ),
            ));
          },
        );
        return Stack(
          fit: StackFit.expand,
          children: [
            NotificationListener<UserScrollNotification>(
              onNotification: (notification) {
                if (notification.depth != 0) return false;
                if (notification.direction == ScrollDirection.idle) {
                  // 指を離して止まった。末尾近くならまた最新を追う
                  _userScrolling = false;
                  _handleScroll();
                } else {
                  _userScrolling = true;
                  _followLatest = false;
                }
                return false;
              },
              child: NotificationListener<ScrollMetricsNotification>(
                onNotification: (notification) {
                  if (notification.depth == 0 &&
                      _followLatest &&
                      !_userScrolling) {
                    _scheduleFollow();
                  }
                  return false;
                },
                child: list,
              ),
            ),
            if (_hasNewReply)
              Positioned(
                right: 12,
                bottom: 8,
                child: FilledButton.tonalIcon(
                  onPressed: () {
                    setState(() => _hasNewReply = false);
                    _scheduleFollow(force: true);
                  },
                  icon: const Icon(Icons.arrow_downward, size: 16),
                  label: const Text('新しい返事'),
                ),
              ),
          ],
        );
      },
    );
  }
}

    /// 考え中の吹き出し。ライムの吹き出し（MessageBubble）と同じ形で、中の点が順に光る。
    class ThinkingBubble extends StatelessWidget {
      const ThinkingBubble({super.key});

      @override
      Widget build(BuildContext context) {
        return Semantics(
          label: '考え中',
          child: Align(
            alignment: Alignment.centerLeft,
            child: Container(
              // MessageBubble のライム側と同じ余白・色・角丸
              margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 8),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
              constraints: BoxConstraints(
                maxWidth: MediaQuery.sizeOf(context).width * 0.8,
              ),
              decoration: BoxDecoration(
                color: MessageBubble.assistantBackgroundColor,
                borderRadius: const BorderRadius.only(
                  topLeft: Radius.circular(20),
                  topRight: Radius.circular(20),
                  bottomLeft: Radius.circular(6),
                  bottomRight: Radius.circular(20),
                ),
              ),
              child: const ThinkingIndicator(color: RaimColors.onLime),
            ),
          ),
        );
      }
    }

    // 「考え中」の3つの点を表示するウィジェット
    class ThinkingIndicator extends StatefulWidget {
      const ThinkingIndicator({super.key, this.color = RaimColors.text});

      /// 点の色
      final Color color;

      @override
      State<ThinkingIndicator> createState() => _ThinkingIndicatorState();
    }

    // アニメーションの状態を管理するクラス
    class _ThinkingIndicatorState extends State<ThinkingIndicator>
        with SingleTickerProviderStateMixin {
      late final AnimationController _controller;

      @override
      void initState() {
        super.initState();

        // 900ミリ秒ごとにアニメーションを繰り返す
        _controller = AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 900),
        )..repeat();
      }

      @override
      void dispose() {
        // 画面破棄時にアニメーションを停止する
        _controller.dispose();
        super.dispose();
      }

      @override
      Widget build(BuildContext context) {
        return AnimatedBuilder(
          animation: _controller,
          builder: (context, child) {
            // 現在明るくする点の番号を計算する
            final activeIndex = (_controller.value * 3).floor();

            return Row(
              mainAxisSize: MainAxisSize.min,
              children: List.generate(3, (index) {
                return AnimatedOpacity(
                  duration: const Duration(milliseconds: 150),

                  // 現在の点だけ明るくする
                  opacity: activeIndex == index ? 1.0 : 0.3,

                  child: Container(
                    width: 7,
                    height: 7,
                    margin: const EdgeInsets.symmetric(horizontal: 3),

                    // 丸い点を作る
                    decoration: BoxDecoration(
                      color: widget.color,
                      shape: BoxShape.circle,
                    ),
                  ),
                );
              }),
            );
          },
        );
      }
    }

/// 画像ファイルが見つからないときだけ見えるヒント。
///
/// DecorationImage が描けた場合はその下に隠れるので、
/// 読み込めたときは何も見えない。
class _MissingImageHint extends StatelessWidget {
  const _MissingImageHint({required this.path});

  final String path;

  @override
  Widget build(BuildContext context) {
    if (File(path).existsSync()) return const SizedBox.shrink();

    return const Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.image_not_supported_outlined,
              color: RaimColors.textFaint, size: 28),
          SizedBox(height: 6),
          Text(
            '画像は端末に残っていません',
            textAlign: TextAlign.center,
            style: TextStyle(color: RaimColors.textFaint, fontSize: 10),
          ),
        ],
      ),
    );
  }
}