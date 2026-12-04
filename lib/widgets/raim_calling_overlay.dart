import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:raim_prototype/providers/chat_provider.dart' show RaimSleepScreen;
import 'package:raim_prototype/services/unity_ready_signal.dart';
import 'package:raim_prototype/theme/raim_colors.dart';

/// 「発信中」「おやすみ中」の暗い画面が出ているかどうか（スマホのみ。2026-12-02）。
///
/// 以前は会話の吹き出しが暗い画面より手前にあったので、アプリに戻ったときの
/// 「発信中」の画面に吹き出しが残って見えていた。暗い画面が出ている間は
/// 吹き出しを隠すので、その目印にする（入力欄はそのまま残す）。
class RaimDarkScreen {
  RaimDarkScreen._();

  /// 起動時の「発信中」（[RaimCallingOverlay]）が出ている
  static final ValueNotifier<bool> calling = ValueNotifier<bool>(false);

  /// 戻ったときの「発信中」・おやすみ中（[RaimSleepOverlay]）が出ている
  static final ValueNotifier<bool> sleep = ValueNotifier<bool>(false);

  /// [RaimSleepOverlay] が「発信中」（戻ったとき・寝ているライムを起こしている途中）を
  /// 出している。おやすみ中（寝顔）のときは false
  static final ValueNotifier<bool> sleepDialing = ValueNotifier<bool>(false);

  /// どれかが変わったら知らせる
  static final Listenable changes =
      Listenable.merge([calling, sleep, sleepDialing]);

  /// 暗い画面が出ていて、吹き出しを隠すとき true
  static bool get covering => calling.value || sleep.value;

  /// 「発信中」の画面で、ロゴ・上のバー・入力欄も隠すとき true（2026-12-04）。
  ///
  /// おやすみ中は入力欄に打ってライムを起こすので、入力欄と上のバーは残す
  static bool get dialing => calling.value || sleepDialing.value;

  /// build や dispose の途中で書き換えると、聞いている側の setState が
  /// 「組み立て中」とぶつかるので、その画面を描き終えてから書き換える。
  /// 書き換えが後回しになっている間に別の値が来ても、最後の値が残るようにする
  static final Map<ValueNotifier<bool>, bool> _latest = {};

  static void set(ValueNotifier<bool> target, bool value) {
    _latest[target] = value;
    final binding = SchedulerBinding.instance;
    if (binding.schedulerPhase == SchedulerPhase.idle) {
      target.value = value;
      return;
    }
    binding.addPostFrameCallback((_) {
      target.value = _latest[target] ?? target.value;
    });
    binding.ensureVisualUpdate();
  }
}

/// Unity の準備ができるまで、ライムに電話をかけているような画面を出す（スマホのみ）。
///
/// 以前は Unity の起動画面（Made with Unity）がそのまま見えていた。
/// Unity の起動画面は切ってあり、代わりにこの画面を Unity の上に重ねる。
/// この画面が出ている間は、ロゴ・上のバー・吹き出し・入力欄をすべて隠す
/// （[RaimDarkScreen.dialing]。2026-12-04。以前は上のバーと入力欄が手前に残っていた）。
///
/// Unity から準備完了が届いたら「つながりました」を少し見せてから消す。
/// 何かの理由で届かなくても、[timeout] たったら消す。
class RaimCallingOverlay extends StatefulWidget {
  const RaimCallingOverlay({super.key});

  static const Duration timeout = Duration(seconds: 10);

  @override
  State<RaimCallingOverlay> createState() => _RaimCallingOverlayState();
}

class _RaimCallingOverlayState extends State<RaimCallingOverlay> {
  static const Color _background = RaimColors.base;

  /// 「つながりました」を見せておく時間
  static const Duration _connectedHold = Duration(milliseconds: 700);
  static const Duration _fadeDuration = Duration(milliseconds: 400);

  Timer? _timeoutTimer;
  Timer? _holdTimer;

  bool _connected = false;
  bool _fading = false;
  bool _gone = false;

  @override
  void initState() {
    super.initState();
    if (UnityReadySignal.ready.value) {
      // もう Unity が起動している（ログアウト後に戻ってきたときなど）
      _gone = true;
      return;
    }
    UnityReadySignal.ready.addListener(_onReadyChanged);
    RaimDarkScreen.set(RaimDarkScreen.calling, true);
    // この画面は Unity と一緒に出る。合図が来ないままにならないよう保険を始める
    UnityReadySignal.startWaiting();
    _timeoutTimer =
        Timer(RaimCallingOverlay.timeout, () => _finish(connected: false));
  }

  @override
  void dispose() {
    UnityReadySignal.ready.removeListener(_onReadyChanged);
    _timeoutTimer?.cancel();
    _holdTimer?.cancel();
    RaimDarkScreen.set(RaimDarkScreen.calling, false);
    super.dispose();
  }

  void _onReadyChanged() {
    if (UnityReadySignal.ready.value) _finish(connected: true);
  }

  void _finish({required bool connected}) {
    if (!mounted || _connected || _fading || _gone) return;
    _timeoutTimer?.cancel();
    setState(() => _connected = connected);
    _holdTimer = Timer(connected ? _connectedHold : Duration.zero, () {
      if (!mounted) return;
      setState(() => _fading = true);
      // 暗い画面が消え始めたら、吹き出しも一緒に戻す
      RaimDarkScreen.set(RaimDarkScreen.calling, false);
    });
  }

  void _onFadeEnd() {
    if (!_fading || !mounted) return;
    setState(() => _gone = true);
  }

  @override
  Widget build(BuildContext context) {
    if (_gone) return const SizedBox.shrink();

    return IgnorePointer(
      child: AnimatedOpacity(
        opacity: _fading ? 0 : 1,
        duration: _fadeDuration,
        onEnd: _onFadeEnd,
        child: ColoredBox(
          color: _background,
          child: Align(
            alignment: const Alignment(0, -0.2),
            child: RaimCallingCard(connected: _connected),
          ),
        ),
      ),
    );
  }
}

/// サーバーにつながらないときの、おやすみ画面（スマホのみ。2026-11-13）。
///
/// 以前は吹き出しの Zzz と3Dの寝ポーズしかなく、2Dモードや3Dの見え方によっては
/// つながっているのか分からなかった。
/// - [RaimSleepScreen.sleeping]：寝顔と「おやすみ中… 話しかけたら起こすね」。輪は止める
/// - [RaimSleepScreen.waking]：寝ているときに話しかけたので「発信中…」。輪が広がる
/// - 起こしてつながったら「つながりました」を少し見せてから消す
///
/// キャラの上に重ねる。入力欄はこの画面より手前にある。会話の吹き出しは
/// この画面が出ている間は隠す（[RaimDarkScreen]。以前は手前に残っていた）。
/// つなぎ直しているだけのときは出さない（入力欄の一言とぐるぐるだけ）。
class RaimSleepOverlay extends StatefulWidget {
  const RaimSleepOverlay({super.key, required this.screen});

  final RaimSleepScreen screen;

  @override
  State<RaimSleepOverlay> createState() => _RaimSleepOverlayState();
}

class _RaimSleepOverlayState extends State<RaimSleepOverlay> {
  static const Color _background = RaimColors.base;
  static const Duration _connectedHold = Duration(milliseconds: 700);
  static const Duration _fadeDuration = Duration(milliseconds: 400);

  /// 最後に出していた画面（消えていく間も同じ絵を出しておく）
  RaimSleepScreen _shown = RaimSleepScreen.none;
  bool _connected = false;
  bool _visible = false;
  Timer? _holdTimer;

  @override
  void initState() {
    super.initState();
    _show(widget.screen);
  }

  @override
  void didUpdateWidget(RaimSleepOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.screen == widget.screen) return;
    if (widget.screen != RaimSleepScreen.none) {
      _show(widget.screen);
      return;
    }
    // 起こしている途中でつながった：「つながりました」を見せてから消す
    if (oldWidget.screen == RaimSleepScreen.waking) {
      _holdTimer?.cancel();
      setState(() => _connected = true);
      _holdTimer = Timer(_connectedHold, () {
        if (mounted) _hide();
      });
      return;
    }
    // 寝ていたけれど裏のつなぎ直しでつながった：そのまま消す
    _hide();
  }

  /// 暗い画面を消し始める。吹き出しも一緒に戻す
  void _hide() {
    setState(() => _visible = false);
    RaimDarkScreen.set(RaimDarkScreen.sleep, false);
    RaimDarkScreen.set(RaimDarkScreen.sleepDialing, false);
  }

  void _show(RaimSleepScreen screen) {
    _holdTimer?.cancel();
    if (screen == RaimSleepScreen.none) return;
    _shown = screen;
    _connected = false;
    _visible = true;
    RaimDarkScreen.set(RaimDarkScreen.sleep, true);
    RaimDarkScreen.set(
        RaimDarkScreen.sleepDialing, screen == RaimSleepScreen.waking);
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _holdTimer?.cancel();
    RaimDarkScreen.set(RaimDarkScreen.sleep, false);
    RaimDarkScreen.set(RaimDarkScreen.sleepDialing, false);
    super.dispose();
  }

  void _onFadeEnd() {
    if (_visible || !mounted) return;
    setState(() => _shown = RaimSleepScreen.none);
  }

  @override
  Widget build(BuildContext context) {
    if (_shown == RaimSleepScreen.none) return const SizedBox.shrink();
    return IgnorePointer(
      child: AnimatedOpacity(
        opacity: _visible ? 1 : 0,
        duration: _fadeDuration,
        onEnd: _onFadeEnd,
        child: ColoredBox(
          color: _background,
          child: Align(
            alignment: const Alignment(0, -0.2),
            child: RaimCallingCard(
              connected: _connected,
              sleeping: _shown == RaimSleepScreen.sleeping && !_connected,
            ),
          ),
        ),
      ),
    );
  }
}

/// ライムの顔のまわりに輪が広がり、「発信中...」と出る部品。
///
/// スマホの起動待ち（縦並び）と、Windows の入力小窓（横並び）で使う。
/// [sleeping] なら寝顔で輪を止めた、おやすみ中の形になる。
class RaimCallingCard extends StatefulWidget {
  const RaimCallingCard({
    super.key,
    required this.connected,
    this.sleeping = false,
    this.horizontal = false,
    this.faceSize = 120,
    this.showTitle = true,
  });

  /// false なら「RAiM」の文字を出さない（Windows の入力窓の細い列に出すとき）
  final bool showTitle;

  /// true なら「つながりました」を出す
  final bool connected;

  /// true なら寝顔にして輪を止め、「おやすみ中…」を出す（サーバーにつながらないとき。2026-11-13）
  final bool sleeping;

  /// true なら顔と文字を横に並べる（Windows の小窓用）
  final bool horizontal;

  /// 顔の円の直径。輪はこの2倍まで広がる。
  final double faceSize;

  static const Color accent = RaimColors.lime;

  @override
  State<RaimCallingCard> createState() => _RaimCallingCardState();
}

class _RaimCallingCardState extends State<RaimCallingCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  );

  @override
  void initState() {
    super.initState();
    if (!widget.sleeping) _pulse.repeat();
  }

  @override
  void didUpdateWidget(RaimCallingCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sleeping == widget.sleeping) return;
    // 寝ている間は輪を止める。起こしたら（発信中）また広げる
    if (widget.sleeping) {
      _pulse
        ..stop()
        ..value = 0;
    } else {
      _pulse.repeat();
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final faceSize = widget.faceSize;
    // 横並びの小窓では、文字も少し小さくする
    final scale = widget.horizontal ? 0.75 : 1.0;

    final face = SizedBox(
      width: faceSize * 2,
      height: faceSize * 2,
      child: AnimatedBuilder(
        animation: _pulse,
        builder: (context, child) => CustomPaint(
          painter: widget.sleeping
              ? null
              : _RingsPainter(
                  progress: _pulse.value,
                  innerRadius: faceSize / 2,
                  color: RaimCallingCard.accent,
                ),
          child: child,
        ),
        child: Center(child: _buildFace(faceSize)),
      ),
    );

    final texts = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: widget.horizontal
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.center,
      children: [
        if (widget.showTitle) ...[
          Text(
            'RAiM',
            style: TextStyle(
              color: RaimColors.text,
              fontSize: 28 * scale,
              fontWeight: FontWeight.w600,
              letterSpacing: 4 * scale,
            ),
          ),
          SizedBox(height: 8 * scale),
        ],
        AnimatedBuilder(
          animation: _pulse,
          builder: (context, _) => Text(
            _statusText(),
            style: TextStyle(
              color: widget.connected ? RaimCallingCard.accent : RaimColors.textSub,
              fontSize: 15 * scale,
              letterSpacing: 1,
            ),
          ),
        ),
        if (widget.sleeping) ...[
          SizedBox(height: 4 * scale),
          Text(
            '話しかけたら起こすね',
            style: TextStyle(
              color: RaimColors.textFaint,
              fontSize: 13 * scale,
            ),
          ),
        ],
      ],
    );

    if (widget.horizontal) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [face, const SizedBox(width: 4), texts],
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [face, const SizedBox(height: 16), texts],
    );
  }

  Widget _buildFace(double size) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: RaimColors.panelHigh,
        // 寝ている間は縁の色も落とす
        border: Border.all(
          color: widget.sleeping
              ? RaimCallingCard.accent.withValues(alpha: 0.35)
              : RaimCallingCard.accent,
          width: 2,
        ),
      ),
      child: ClipOval(
        child: Image.asset(
          widget.sleeping
              ? 'assets/images/raim_sleep_face.png'
              : 'assets/images/raim_call_face.png',
          fit: BoxFit.cover,
        ),
      ),
    );
  }

  String _statusText() {
    if (widget.connected) return 'つながりました';
    if (widget.sleeping) return 'おやすみ中…';
    // 「発信中.」「発信中..」「発信中...」を順に出す
    final dots = (_pulse.value * 3).floor() % 3 + 1;
    return '発信中${'.' * dots}';
  }
}

/// 顔の周りに広がっていく輪（着信・発信の画面によくある波紋）
class _RingsPainter extends CustomPainter {
  _RingsPainter({
    required this.progress,
    required this.innerRadius,
    required this.color,
  });

  final double progress;
  final double innerRadius;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final maxRadius = size.shortestSide / 2;
    // 2本の輪を半周期ずらして出す
    for (final offset in const [0.0, 0.5]) {
      final t = (progress + offset) % 1.0;
      final radius = innerRadius + (maxRadius - innerRadius) * t;
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = color.withValues(alpha: (1 - t) * 0.5);
      canvas.drawCircle(center, radius, paint);
    }
  }

  @override
  bool shouldRepaint(_RingsPainter oldDelegate) =>
      oldDelegate.progress != progress;
}
