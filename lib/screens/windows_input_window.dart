// 修正: 更新済みの接続先制御を保持し、画像通知と不要機能削除の競合を解消した。
import 'dart:async';
import 'dart:io' show File, exit;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';
import 'package:raim_prototype/models/message.dart';
import 'package:raim_prototype/providers/camera_provider.dart';
import 'package:raim_prototype/providers/auth_provider.dart';
import 'package:raim_prototype/providers/chat_provider.dart';
import 'package:raim_prototype/providers/planner_controller.dart';
import 'package:raim_prototype/providers/voice_controller.dart';
import 'package:raim_prototype/providers/voice_settings_provider.dart';
import 'package:raim_prototype/services/lime_size.dart';
import 'package:raim_prototype/services/mascot_window_service.dart';
import 'package:raim_prototype/services/raim_server_service.dart';
import 'package:raim_prototype/services/wake_word_service.dart';
import 'package:raim_prototype/services/tray_service.dart';
import 'package:raim_prototype/services/unity_communicator.dart';
import 'package:raim_prototype/services/raim_log.dart';
import 'package:raim_prototype/services/passkey_registration.dart';
import 'package:raim_prototype/services/voice/delayed_send.dart';
import 'package:raim_prototype/models/planner_card.dart';
import 'package:raim_prototype/widgets/chat_time.dart';
import 'package:raim_prototype/widgets/memory_panel.dart';
import 'package:raim_prototype/widgets/message_bubble.dart';
import 'package:raim_prototype/widgets/planner_card_view.dart';
import 'package:raim_prototype/widgets/planner_panel.dart';
import 'package:raim_prototype/widgets/raim_calling_overlay.dart';
import 'package:raim_prototype/widgets/reconnecting_spinner.dart';
import 'package:raim_prototype/widgets/voice_settings_panel.dart';
import 'package:raim_prototype/widgets/account_settings_panel.dart';
import 'package:raim_prototype/config/raim_config.dart';
import 'package:raim_prototype/theme/raim_colors.dart';

/// Windows のデスクトップマスコット用の入力小窓。
///
/// 通常は入力バーだけの細い横長ウィンドウ。
/// ☰ を押すとパネルが下端を固定したまま上に伸びる。
///
/// Overlay を使わず Column を伸ばすだけにしてあるのは、
/// Overlay.insert したエントリが Navigator のルートより上に来てしまい、
/// PopupMenuButton や showDialog が裏に回る問題を避けるため。
/// 削除確認も行のインライン表示にしている。
class WindowsInputWindow extends StatefulWidget {
  const WindowsInputWindow({super.key});

  @override
  State<WindowsInputWindow> createState() => _WindowsInputWindowState();
}

enum _PanelMode {
  none,
  menu,
  log,
  credits,
  settings,
  accountSettings,
  memory,
  planner,
}

class _WindowsInputWindowState extends State<WindowsInputWindow>
        // 修正: 展示専用のライフサイクル監視を廃止した。
        with
        TrayListener {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();
  final _windowFocusNode = FocusNode();
  final _mascot = MascotWindowService.instance;

  StreamSubscription<Map<String, dynamic>>? _unitySub;

  /// 「ねえライム」で呼ばれたときの通知
  StreamSubscription<WakeWordDetection>? _wakeSub;

  /// 呼ばれたあとに聞き取れた一言
  StreamSubscription<String>? _utteranceSub;

  /// 聞き取った文を少し待ってから送る（設定「少し待ってから送る」）
  final DelayedSend _delayed = DelayedSend();

  _PanelMode _mode = _PanelMode.none;

  /// 「予定とメモ」を開いたときのタブ（メモのカードの「開く」ならメモ）
  PlannerTab _plannerTab = PlannerTab.schedule;

  /// 窓を伸ばしている最中の、これから開くパネル。
  _PanelMode? _pendingMode;

  /// パネル操作の通し番号。窓のリサイズを待つ間に次の操作が来たら、
  /// 古い方は結果を反映しない。
  int _modeSeq = 0;

  /// 削除確認を出しているスレッド
  String? _confirmingDeleteId;

  /// 前フレームで画像を選んでいたか（ウィンドウの高さ調整用）
  bool _hadImages = false;

  /// 画像の列を描くか。
  ///
  /// 窓が伸びきる前に描くと、バーだけの高さ（58px）に画像の列（54px）が
  /// 入りきらず RenderFlex overflow になる。伸ばし終えてから出す。
  bool _showImageStrip = false;

  /// この窓の中で最後にクリックされた時刻。
  ///
  /// パネルを開くと窓が上に伸びてライムに重なる。Unity はカーソルの位置で
  /// ライムへのクリックを判定しているので、重なった部分のクリックが
  /// 「ライムがクリックされた」として届き、窓が閉じてしまうことがある。
  /// 直前にこちらでクリックを受けていたら、Unity からの通知は無視する。
  DateTime? _lastLocalPointer;

  /// 入力バーを押した位置。ここから [_manualDragDistance] 以上動いたらドラッグとみなす。
  Offset? _barDragStart;

  /// 入力バーを手で動かし始めたとみなす距離(px)。
  // 修正: 以前は onPanStart ですぐ手動配置にしていた。マウスのパン判定は約2pxなので、
  // 入力欄をクリックしたときに手が少し動いただけで追従が切れていた。
  static const double _manualDragDistance = 8;
  static const Duration _localClickWindow = Duration(milliseconds: 800);

  // 修正: 展示用タイマーを削除し、画像上限の通知だけを小窓内で管理する。
  String? _imageLimitNote;
  String? _passkeyNote;
  bool _passkeyRegistered = false;

  /// 登録済みのときに「もう一度登録しますか？」を出しているか
  bool _confirmingPasskey = false;

  // ---- Unity の起動待ち（「発信中」の小窓） ----

  /// これだけ待ってもライムが来なければ「発信中」を消す。
  /// Unity は起動に数秒かかり、Flutter は Unity を起こす前に2秒待つので長めに取る。
  static const Duration _callingTimeout = Duration(seconds: 20);

  /// 「つながりました」を見せておく時間
  static const Duration _connectedHold = Duration(milliseconds: 700);

  Timer? _callingTimer;
  bool _callConnected = false;

  @override
  void initState() {
    super.initState();
    _loadPasskeyRegistrationState();
    // 修正: 展示用のアプリ復帰監視を削除した。
    trayManager.addListener(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _enterMascotMode());
  }

  Future<void> _loadPasskeyRegistrationState() async {
    final registered = await context
        .read<AuthProvider>()
        .hasRegisteredPasskey();
    if (mounted) setState(() => _passkeyRegistered = registered);
  }

  Future<void> _enterMascotMode() async {
    await _mascot.enterMascotMode();

    // 通常は main() で登録済み。_ready を見て二重登録はしないので、
    // ここで呼んでも無害。ログアウト→再ログインの経路で効く。
    await TrayService.instance.setup();

    if (mounted) {
      _listenUnity();
      _listenWakeWord();
      // 修正: 展示用の自動表示・無操作リセットを廃止し、通常の接続待ちだけを行う。
      await _startCallingIfNeeded();
    }
  }

  /// Unity がまだ来ていなければ、画面の中央に「発信中」の小窓を出す。
  ///
  /// 以前はログインすると窓が消え、ライムが出るまで数秒間なにも映らなかった。
  /// ログアウトして戻ってきたときなど、Unity がもう繋がっていれば出さない。
  Future<void> _startCallingIfNeeded() async {
    if (context.read<UnityCommunicator>().isUnityConnected) return;

    _callConnected = false;
    _callingTimer?.cancel();
    _callingTimer = Timer(_callingTimeout, _endCalling);
    await _mascot.showCalling();
  }

  /// Unity から最初の知らせが届いたら「つながりました」にして、少しして消す。
  void _onUnityArrived() {
    if (!mounted || !_mascot.calling.value || _callConnected) return;

    // 修正: 展示専用の接続後自動表示分岐を削除した。
    setState(() => _callConnected = true);
    _callingTimer?.cancel();
    _callingTimer = Timer(_connectedHold, _endCalling);
  }

  void _endCalling() {
    _callingTimer?.cancel();
    _callingTimer = null;
    _mascot.endCalling();
  }

  /// 「ねえライム」と呼ばれたら入力小窓を開く。
  ///
  /// ライムをクリックしたときと同じ動き。窓が開いてから話した内容は
  /// 聞き取り中に入力欄のプレースホルダへ出し、聞き取れたら送る。
  void _listenWakeWord() {
    final voice = context.read<VoiceController>();
    _wakeSub = voice.wakeEvents.listen((_) async {
      await _mascot.showAtCharacter();
      if (mounted && _mascot.isVisible) _focusNode.requestFocus();
    });
    _utteranceSub = voice.utterances.listen(_onUtterance);
  }

  /// 聞き取れた一言を送る。
  ///
  /// 入力欄に書きかけの文があるとき、応答の生成中のときは送らずに
  /// 入力欄へ足すだけにする。書きかけを消したり、送れずに
  /// 聞き取った内容が消えたりしないようにするため。
  void _onUtterance(String text) {
    if (!mounted) return;
    // 修正: 展示用の操作時刻更新を廃止した。

    final placed = placeUtterance(
      typed: _controller.text,
      heard: text,
      busy: context.read<ChatProvider>().isLoading,
    );
    _controller.value = TextEditingValue(
      text: placed.text,
      selection: TextSelection.collapsed(offset: placed.text.length),
    );
    final action = decideUtteranceAction(
      canSend: placed.send,
      mode: context.read<VoiceSettingsProvider>().sendMode,
    );
    switch (action) {
      case UtteranceAction.sendNow:
        _send();
      case UtteranceAction.sendLater:
        // 送信ボタンの周りに残り時間を出す。入力欄を触れば止まる
        _delayed.start(_sendAfterWaiting);
      case UtteranceAction.keep:
        _delayed.cancel();
        if (_mascot.isVisible) _focusNode.requestFocus();
    }
  }

  /// 待ち終わったら送る。その間にまた話し始めていたら送らない（文は残る）。
  void _sendAfterWaiting() {
    if (!mounted) return;
    if (context.read<VoiceController>().isTranscribing) return;
    _send();
  }

  // ------------------------------------------------------------
  // トレイ
  // ------------------------------------------------------------
  // 入力小窓を閉じるとタスクバーからも消えるため、
  // トレイが唯一の復帰口になる。

  @override
  void onTrayIconMouseDown() {
    // 左クリックで入力欄を開閉する
    if (_mascot.isVisible) {
      _closeWindow();
    } else {
      _mascot.showAtCharacter();
    }
  }

  @override
  void onTrayIconRightMouseDown() {
    final connected = context.read<UnityCommunicator>().isUnityConnected;
    TrayService.instance
        .refreshMenu(isUnityRunning: connected)
        .then((_) => trayManager.popUpContextMenu());
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case TrayService.keyShowInput:
        _mascot.showAtCharacter();
        _focusNode.requestFocus();
        break;

      case TrayService.keyShowLime:
        // Unity が落ちているときだけメニューに出る
        context.read<UnityCommunicator>().ensureUnityRunning();
        break;

      case TrayService.keyQuit:
        _quit();
        break;

      default:
        final size = TrayService.limeSizeOf(menuItem.key);
        if (size != null) unawaited(_setLimeSize(size));
    }
  }

  /// タスクトレイの「ライムの大きさ」で選ばれた
  Future<void> _setLimeSize(LimeSize size) async {
    RaimLog.d('[Tray] ライムの大きさ: ${size.label}');
    context.read<UnityCommunicator>().setMascotScale(size.scale);
    await LimeSizeSetting.set(size);
  }

  void _listenUnity() {
    final bridge = context.read<UnityCommunicator>();
    _unitySub = bridge.unityEvents.listen((event) async {
      // Unity は繋がるとすぐ、そのあとも2秒おきに位置を送ってくる。
      // 何か届いた時点で、ライムが出たとみなす
      _onUnityArrived();

      switch (event['type']) {
        case 'unity.clicked':
          // こちらの窓の中のクリックが、重なったライムへのクリックとして
          // 届いたもの。閉じずに無視する。
          // Unity からの通知の方が先に着くこともあるので、少しだけ待って
          // こちらのクリックが記録されるのを待ってから比べる。
          await Future<void>.delayed(const Duration(milliseconds: 60));
          if (!mounted) return;
          final last = _lastLocalPointer;
          if (_mascot.isVisible &&
              last != null &&
              DateTime.now().difference(last) < _localClickWindow) {
            RaimLog.d('[WindowsInputWindow] 小窓の中のクリックなので無視しました');
            break;
          }
          // ライムをクリックするたびに入力小窓を開閉する
          if (_mascot.isVisible) {
            await _closeWindow();
          } else {
            await _mascot.showAtCharacter();
            if (mounted && _mascot.isVisible) _focusNode.requestFocus();
          }
          break;

        case 'unity.moved':
          // 8765 は誰でも繋げるうえ、Unity のビルドが古いと
          // フィールドが欠けることもある。非 null キャストだと
          // listener の中で TypeError になり、以降のイベントが止まる。
          final x = (event['x'] as num?)?.toDouble();
          final y = (event['y'] as num?)?.toDouble();
          final width = (event['width'] as num?)?.toDouble();
          final height = (event['height'] as num?)?.toDouble();

          if (x == null || y == null || width == null || height == null) {
            RaimLog.w('[WindowsInputWindow] unity.moved の座標が不正なので無視します');
            break;
          }

          await _mascot.onUnityMoved(
            x: x,
            y: y,
            width: width,
            height: height,
            characterCenterX: (event['cx'] as num?)?.toDouble(),
            characterBottomY: (event['cy'] as num?)?.toDouble(),
            workArea: _readWorkArea(event),
          );
          break;
      }
    });
  }

  /// unity.moved に載っているモニタの作業領域を読む。
  /// 古い Unity ビルドでは無いので null になる。
  Rect? _readWorkArea(Map<String, dynamic> event) {
    final mx = (event['mx'] as num?)?.toDouble();
    final my = (event['my'] as num?)?.toDouble();
    final mw = (event['mw'] as num?)?.toDouble();
    final mh = (event['mh'] as num?)?.toDouble();

    if (mx == null || my == null || mw == null || mh == null) return null;
    if (mw <= 0 || mh <= 0) return null;

    return Rect.fromLTWH(mx, my, mw, mh);
  }

  @override
  void dispose() {
    // 修正: 展示用タイマー・ライフサイクル監視の後始末も廃止した。
    trayManager.removeListener(this);
    _callingTimer?.cancel();
    _logScroll.dispose();
    _unitySub?.cancel();
    _wakeSub?.cancel();
    _utteranceSub?.cancel();
    _delayed.dispose();
    _controller.dispose();
    _focusNode.dispose();
    _windowFocusNode.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------
  // パネルの開閉（ウィンドウごとリサイズする）
  // ------------------------------------------------------------

  Future<void> _setMode(_PanelMode mode) async {
    // 修正: 展示用の操作時刻更新を廃止した。
    // 伸ばしている最中に押された場合も、これから開こうとしている方と比べる
    if ((_pendingMode ?? _mode) == mode) mode = _PanelMode.none;
    final seq = ++_modeSeq;

    // 伸ばすときは窓を伸ばしてから中身を出し、縮めるときは中身を消してから
    // 窓を縮める。逆にすると、狭い窓に大きな中身が一瞬入って
    // RenderFlex overflow になる。
    if (mode == _PanelMode.none) {
      _pendingMode = null;
      setState(() {
        _mode = mode;
        _confirmingDeleteId = null;
        _confirmingPasskey = false;
      });
      await _mascot.collapse();
    } else {
      _pendingMode = mode;
      switch (mode) {
        case _PanelMode.log:
          await _mascot.expandLog();
        case _PanelMode.menu:
        case _PanelMode.credits:
        case _PanelMode.settings:
        case _PanelMode.accountSettings:
        case _PanelMode.memory:
        case _PanelMode.planner:
        case _PanelMode.none:
          await _mascot.expandPanel();
      }
      // 待っている間に別の操作（もう一度押す、Esc、閉じる）があれば、そちらが勝つ
      if (!mounted || seq != _modeSeq) return;
      _pendingMode = null;
      setState(() {
        _mode = mode;
        _confirmingDeleteId = null;
        _confirmingPasskey = false;
      });
      if (mode == _PanelMode.menu) {
        unawaited(context.read<ChatProvider>().loadThreads());
        // 小窓は起動直後（ログイン前）に作られるので、開くたびに読み直す
        unawaited(_loadPasskeyRegistrationState());
      }
    }

    // 窓の大きさを変えた直後に描き直されず、中身が消えたように見えることが
    // あるので、もう1フレーム描かせる。
    if (mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
    }
  }

  // ------------------------------------------------------------
  // 送信（chat_input.dart と同じ手順）
  // ------------------------------------------------------------

  void _send() {
    // 待っている途中に送信ボタンや Enter で送ったときなど、二重に送らない
    _delayed.cancel();
    if (context.read<ChatProvider>().isLoading) return;
    final text = _controller.text.trim();
    final camera = context.read<CameraProvider>();
    // 修正: 展示用の添付制限を削除し、通常の選択状態を送信する。
    final hasImage = camera.hasImage;

    if (text.isEmpty && !hasImage) return;
    // 修正: 展示用の操作時刻更新を廃止した。

    // sendUserMessage は async で、最初の await で制御が戻る。
    // その隙に clearImage() が走るため、参照のまま渡すと空になる。
    // selectedImagePaths は非 null なので null 判定は不要（常に真だった）
    final paths = List<String>.from(camera.selectedImagePaths);
    final pendingImages = List.of(camera.selectedImages);

    context.read<ChatProvider>().sendUserMessage(
      text,
      pendingImages: pendingImages,
      filePaths: paths,
    );

    _controller.clear();
    // 一時ファイルはアップロードサービスが読み終わってから削除する。
    camera.clearImage(deleteTemporaryFiles: false);
    // 修正: 送信後は上限通知を解除し、次の画像選択に備える。
    if (_imageLimitNote != null) setState(() => _imageLimitNote = null);
  }

  /// メニューの「パスキーを登録する」を押したとき。
  // 修正: 以前は登録済みでも、押すとすぐブラウザが開いていた。登録済みなら
  // 先にメニューの中で確かめる。
  void _onPasskeyTap() {
    if (_passkeyRegistered) {
      setState(() => _confirmingPasskey = true);
      return;
    }
    _registerPasskey();
  }

  Future<void> _registerPasskey() async {
    final auth = context.read<AuthProvider>();
    setState(() => _confirmingPasskey = false);
    await _setMode(_PanelMode.none);
    final restoreMascot = _mascot.isMascotMode;
    if (restoreMascot) {
      await _mascot.prepareForExternalAuthentication();
    }

    try {
      final result = await auth.startPasskeyRegistration();
      if (mounted) {
        setState(() {
          _passkeyRegistered =
              result == PasskeyRegistrationResult.registered ||
              _passkeyRegistered;
          _passkeyNote = result.userMessage;
        });
      }
    } catch (e) {
      RaimLog.e('[Passkey] 登録処理に失敗', e.runtimeType);
      if (mounted) {
        setState(
          () => _passkeyNote = PasskeyRegistrationResult.failed.userMessage,
        );
      }
    } finally {
      if (restoreMascot) {
        await _mascot.restoreAfterExternalAuthentication();
      }
    }
  }

  Future<void> _pickImage() async {
    // 修正: 画像上限の超過を、小窓の画像列と同じ領域に表示して知らせる。
    final rejected = await context.read<CameraProvider>().pickAndStoreImage(
      ImageSource.gallery,
    );
    if (!mounted) return;
    setState(
      () => _imageLimitNote = rejected == 0
          ? null
          : '画像は${RaimConfig.maxImageCount}枚までです。$rejected枚は追加しませんでした。',
    );
  }

  /// Unity を終了させてから自分も終わる。
  ///
  /// 二段構えにしてある:
  ///   1. app.quit を送って Unity 自身に終了してもらう
  ///      （Unity Editor や手動起動でも効く）
  ///   2. stop() で子プロセスを kill する
  ///      （Flutter が起動した場合の保険）
  Future<void> _quit() async {
    final bridge = context.read<UnityCommunicator>();

    try {
      bridge.sendAppQuit();
      // 送信が WebSocket に乗るのを待つ
      await Future.delayed(const Duration(milliseconds: 300));
      await bridge.stop();
      await TrayService.instance.destroy();
    } catch (_) {
      // 終了処理なので失敗しても構わない
    }

    exit(0);
  }

  // ------------------------------------------------------------
  // 見た目
  // ------------------------------------------------------------

  // 色は RaimColors にまとめた（2026-12-04）。窓の地は一番濃い地、中のパネルは一段明るく
  static const _bg = RaimColors.base;
  static const _bg2 = RaimColors.panel;
  static const _line = RaimColors.line;
  static const _text = RaimColors.text;
  static const _mut = RaimColors.textSub;
  static const _lime = RaimColors.lime;

  /// 画像を選ぶとサムネイル列のぶんウィンドウを高くする。
  /// build 中に window 操作はできないので次フレームで行う。
  void _syncImageStripHeight(bool hasImages) {
    if (_hadImages == hasImages) return;
    _hadImages = hasImages;

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!hasImages) {
        // 先に列を消してから縮める（逆だと一瞬はみ出す）
        if (mounted) setState(() => _showImageStrip = false);
        await _mascot.setHasImages(false);
        return;
      }
      await _mascot.setHasImages(true);
      // 待っている間に画像が外されていたら出さない
      if (mounted && _hadImages) setState(() => _showImageStrip = true);
    });
  }

  /// パネルを畳んでから隠す。
  /// 畳まずに隠すと、次に開いたときの高さと状態がずれる。
  Future<void> _closeWindow() async {
    // 伸ばしている途中のパネル操作を無効にする
    _modeSeq++;
    _pendingMode = null;
    if (_mode != _PanelMode.none) {
      setState(() {
        _mode = _PanelMode.none;
        _confirmingDeleteId = null;
      });
    }
    await _mascot.hide();
  }

  /// Esc で閉じる。ライムをもう一度クリックすれば開く。
  void _handleKey(KeyEvent event) {
    if (event is! KeyDownEvent) return;
    if (event.logicalKey != LogicalKeyboardKey.escape) return;

    if (_mode != _PanelMode.none) {
      _setMode(_PanelMode.none);
    } else {
      _closeWindow();
    }
  }

  @override
  Widget build(BuildContext context) {
    // 修正: 展示用の表示分岐を削除し、選択した画像に合わせて小窓の高さを変える。
    // 予定のカード（入れたよ・予定に入れる？）も、画像の列と同じ場所に出す
    final hasImages = context.watch<CameraProvider>().hasImage;
    final plannerCard = context.select<ChatProvider, PlannerCard?>(
      (chat) => chat.activePlannerCard,
    );
    // つながらないときは、同じ列におやすみのカードを出す（2026-11-13）
    final sleepScreen = context.select<ChatProvider, RaimSleepScreen>(
      (chat) => chat.sleepScreen,
    );
    _syncImageStripHeight(
      hasImages || plannerCard != null || sleepScreen != RaimSleepScreen.none,
    );

    // Unity の起動待ちの間は「発信中」を出す
    return ValueListenableBuilder<bool>(
      valueListenable: _mascot.calling,
      builder: (context, calling, child) => calling ? _buildCalling() : child!,
      child: _buildInputWindow(),
    );
  }

  Widget _buildCalling() {
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Container(
        decoration: BoxDecoration(
          color: _bg,
          borderRadius: BorderRadius.circular(11),
          border: Border.all(color: _line),
        ),
        alignment: Alignment.center,
        child: RaimCallingCard(
          connected: _callConnected,
          horizontal: true,
          faceSize: 56,
        ),
      ),
    );
  }

  Widget _buildInputWindow() {
    return Listener(
      onPointerDown: (_) => _lastLocalPointer = DateTime.now(),
      onPointerUp: (_) {
        _lastLocalPointer = DateTime.now();
        // 修正: 展示用の操作時刻更新を廃止した。
      },
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: KeyboardListener(
          focusNode: _windowFocusNode,
          onKeyEvent: _handleKey,
          child: Container(
            decoration: BoxDecoration(
              color: _bg,
              borderRadius: BorderRadius.circular(11),
              border: Border.all(color: _line),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.max,
              // パネルは上へ伸びるので、バーは常に下端に置く
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (_mode != _PanelMode.none)
                  Expanded(
                    child: switch (_mode) {
                      _PanelMode.menu => _buildMenu(),
                      _PanelMode.log => _buildLog(),
                      _PanelMode.credits => _buildCredits(),
                      _PanelMode.settings => _buildSettings(),
                      _PanelMode.accountSettings => _buildAccountSettings(),
                      _PanelMode.memory => _buildMemory(),
                      _PanelMode.planner => _buildPlanner(),
                      _PanelMode.none => const SizedBox.shrink(),
                    },
                  ),
                // つながらないとき：寝顔と「おやすみ中…」。話しかけたら「発信中…」（2026-11-13）。
                // 入力欄は使えるままにする（送ると起こす）
                if (_showImageStrip &&
                    context.read<ChatProvider>().sleepScreen != RaimSleepScreen.none)
                  SizedBox(
                    height: MascotWindowService.imageStripHeight,
                    child: Center(
                      child: RaimCallingCard(
                        connected: false,
                        sleeping: context.read<ChatProvider>().sleepScreen ==
                            RaimSleepScreen.sleeping,
                        horizontal: true,
                        faceSize: MascotWindowService.imageStripHeight / 2 - 2,
                        showTitle: false,
                      ),
                    ),
                  )
                // 修正: 入力中の文字があっても上限通知が見えるよう、プレースホルダに頼らず表示する。
                else if (_showImageStrip &&
                    !context.read<CameraProvider>().hasImage &&
                    context.read<ChatProvider>().activePlannerCard != null)
                  SizedBox(
                    height: MascotWindowService.imageStripHeight,
                    child: Center(
                      child: PlannerCardView(
                        card: context.read<ChatProvider>().activePlannerCard!,
                        compact: true,
                        textColor: _text,
                        mutedColor: _mut,
                        accentColor: _lime,
                        onOpenMemos: () {
                          // 朝のまとめのカードは予定タブ、メモのカードはメモタブ
                          final card = context.read<ChatProvider>().activePlannerCard;
                          final events = card?.showItems.any((i) => i.isEvent) ?? false;
                          setState(() => _plannerTab = events ? PlannerTab.schedule : PlannerTab.memo);
                          _setMode(_PanelMode.planner);
                        },
                        // 前の会話を開いたら、会話ログでその発言を見せる
                        onOpenedTalk: () => _setMode(_PanelMode.log),
                      ),
                    ),
                  )
                else if (_showImageStrip)
                  _imageLimitNote == null
                      ? const _SelectedImageStrip()
                      : SizedBox(
                          height: MascotWindowService.imageStripHeight,
                          child: Row(
                            children: [
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  _imageLimitNote!,
                                  style: const TextStyle(
                                    color: _lime,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: '通知を閉じる',
                                onPressed: () =>
                                    setState(() => _imageLimitNote = null),
                                icon: const Icon(
                                  Icons.close,
                                  color: _mut,
                                  size: 16,
                                ),
                              ),
                            ],
                          ),
                        ),
                // 入力バーをドラッグして、Unityへの自動追従を解除しながら
                // Flutter小窓を任意の位置へ移動できるようにする。
                GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onPanStart: (d) => _barDragStart = d.globalPosition,
                  onPanUpdate: (d) {
                    final start = _barDragStart;
                    if (start == null) return;
                    if ((d.globalPosition - start).distance <
                        _manualDragDistance) {
                      return;
                    }
                    _barDragStart = null;
                    _mascot.beginManualDrag();
                  },
                  onPanEnd: (_) => _barDragStart = null,
                  onPanCancel: () => _barDragStart = null,
                  child: _buildBar(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ---------- 入力バー ----------

  /// 入力欄のプレースホルダに出す状態表示。
  ///
  /// 何も起きていないときは null を返す（通常のヒント文に戻る）。
  String? _statusText(ChatProvider chat) {
    if (chat.isOffline) return null;

    // ツール実行中は、何を調べているかを出す。
    if (chat.isUsingTool) {
      final status = chat.toolStatus;
      if (status != null && status.isNotEmpty) return status;
      return '調べているよ…';
    }

    if (chat.isThinking) return '考えているよ…';

    return null;
  }

  String _hintText(ChatProvider chat) {
    return _statusText(chat) ?? chat.connectionNotice ?? '何でも話してね';
  }

  Widget _buildBar() {
    final chat = context.watch<ChatProvider>();
    final voice = context.watch<VoiceController>();

    // 高さを固定しない。
    //
    // 表示倍率が 100% 以外だとウィンドウの論理サイズが小数になり
    // （例: 58px を要求しても実際は 57.6px）、
    // 枠線ぶんを引いた値をそのまま指定すると 1px 未満だけはみ出す。
    // 中身に必要な高さ（約34px）はウィンドウ高より十分小さいので、
    // 固定せず Row の自然な高さに任せれば余白が緩衝材になる。
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Row(
        children: [
          _iconButton(
            Icons.menu,
            'メニュー',
            () => _setMode(_PanelMode.menu),
            active: _mode == _PanelMode.menu,
          ),
          Expanded(
            child: ValueListenableBuilder<String>(
              valueListenable: voice.heardText,
              builder: (context, heard, _) => TextField(
                controller: _controller,
                focusNode: _focusNode,
                // 送るのを待っている間に触ったり直したりしたら、送らずに止める
                onTap: () {
                  // 修正: 展示用の操作時刻更新を廃止した。
                  _delayed.cancel();
                },
                onChanged: (_) {
                  // 修正: 展示用の操作時刻更新を廃止した。
                  _delayed.cancel();
                },
                style: const TextStyle(color: _text, fontSize: 13),
                cursorColor: _lime,
                decoration: InputDecoration(
                  isDense: true,
                  // つなぎ直している間は、左にぐるぐるを出す（文字はプレースホルダ。2026-11-13）
                  prefixIcon: chat.showsReconnectingSpinner
                      ? const ReconnectingSpinner(
                          size: 12,
                          padding: EdgeInsets.only(left: 10, right: 2),
                        )
                      : null,
                  prefixIconConstraints: const BoxConstraints(
                    minWidth: 0,
                    minHeight: 0,
                  ),
                  // マスコットモードには状態表示の場所が無いため、
                  // プレースホルダを状態表示に兼用する。
                  // 「〇〇を調べています」はチャット画面（message_list）に
                  // しか出ておらず、Windows では何も出ていなかった。
                  hintText: voice.isTranscribing
                      ? (heard.isEmpty ? '聞いてるよ…' : _tail(heard))
                      : voice.sttNotice ??
                            (voice.sttError != null
                                ? '聞き取れませんでした（${voice.sttError}）'
                                : _hintText(chat)),
                  hintStyle: TextStyle(
                    color:
                        voice.isTranscribing ||
                            voice.sttNotice != null ||
                            _statusText(chat) != null
                        ? _lime
                        : voice.sttError != null
                        ? RaimColors.warn
                        : _mut,
                    fontSize: 13,
                  ),
                  filled: true,
                  fillColor: _bg2,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 11,
                    vertical: 9,
                  ),
                  border: _border(_line),
                  enabledBorder: _border(_line),
                  focusedBorder: _border(_lime),
                  disabledBorder: _border(_line),
                ),
                // 生成中は Enter でも送らない（ボタンは既に無効化済み）
                onSubmitted: (_) {
                  if (context.read<ChatProvider>().isLoading) return;
                  _send();
                },
              ),
            ),
          ),
          // 修正: 展示用の分岐を削除し、通常の画像選択を利用する。
          _iconButton(Icons.attach_file, '画像を送る', _pickImage),
          _buildTalkButton(voice),
          const SizedBox(width: 4),
          SizedBox(
            width: 32,
            height: 32,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Positioned.fill(
                  child: ElevatedButton(
                    onPressed: chat.isLoading ? null : _send,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: RaimColors.lime,
                      foregroundColor: RaimColors.onLime,
                      disabledBackgroundColor: RaimColors.panelHigh,
                      padding: EdgeInsets.zero,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    child: chat.isLoading
                        ? const SizedBox(
                            width: 13,
                            height: 13,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: _mut,
                            ),
                          )
                        : const Icon(Icons.send, size: 15),
                  ),
                ),
                // 聞き取った文を送るまでの残り時間。押せばすぐ送る
                ListenableBuilder(
                  listenable: _delayed,
                  builder: (context, _) => !_delayed.isPending
                      ? const SizedBox.shrink()
                      : IgnorePointer(
                          child: SizedBox(
                            width: 26,
                            height: 26,
                            child: TweenAnimationBuilder<double>(
                              key: ValueKey(_delayed.startedAt),
                              tween: Tween<double>(begin: 1.0, end: 0.0),
                              duration: _delayed.delay,
                              builder: (context, value, _) =>
                                  CircularProgressIndicator(
                                    value: value,
                                    strokeWidth: 2,
                                    color: RaimColors.onLime,
                                  ),
                            ),
                          ),
                        ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 長い文は末尾だけ見せる。話している最中は今の言葉が見えてほしいため。
  static String _tail(String text, {int max = 26}) =>
      text.length <= max ? text : '…${text.substring(text.length - max)}';

  /// マイクボタン。押すと聞き取りを始め、もう一度押すと話し終わりにする。
  Widget _buildTalkButton(VoiceController voice) {
    final talking = voice.isTranscribing;
    if (!talking && !context.watch<VoiceSettingsProvider>().manualMicEnabled) {
      return const SizedBox.shrink();
    }
    return _iconButton(
      talking ? Icons.stop_circle_outlined : Icons.mic_none,
      talking ? '話し終わり' : 'マイクで話しかける',
      talking || voice.canTalk ? () => voice.toggleTalk() : null,
      active: talking,
    );
  }

  OutlineInputBorder _border(Color color) => OutlineInputBorder(
    borderRadius: const BorderRadius.all(Radius.circular(8)),
    borderSide: BorderSide(color: color),
  );

  // バーだけの小窓では上下に収まらないため、ボタンから窓の内側へ出す。
  static Offset _barTooltipPosition(TooltipPositionContext context) {
    final target = context.target;
    final tip = context.tooltipSize;
    final window = context.overlaySize;
    final above = target.dy - context.verticalOffset - tip.height;
    final gap = context.targetSize.width / 2 + 4;
    final x = above >= 4
        ? target.dx - tip.width / 2
        : target.dx < window.width / 2
        ? target.dx + gap
        : target.dx - gap - tip.width;
    final y = above >= 4 ? above : target.dy - tip.height / 2;
    return Offset(
      x.clamp(0.0, window.width - tip.width).toDouble(),
      y.clamp(0.0, window.height - tip.height).toDouble(),
    );
  }

  Widget _iconButton(
    IconData icon,
    String tooltip,
    VoidCallback? onTap, {
    bool active = false,
  }) {
    return Tooltip(
      message: tooltip,
      positionDelegate: _barTooltipPosition,
      child: IconButton(
        icon: Icon(icon, size: 17),
        color: active ? _lime : _mut,
        disabledColor: RaimColors.textFaint,
        splashRadius: 17,
        constraints: const BoxConstraints.tightFor(width: 31, height: 31),
        padding: EdgeInsets.zero,
        onPressed: onTap,
      ),
    );
  }

  // ---------- ☰ パネル ----------

  Widget _buildMenu() {
    final chat = context.watch<ChatProvider>();

    // 修正: 展示専用メニューを削除した。
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        _sectionLabel('会話'),
        if (chat.isLoadingThreads)
          const Padding(
            padding: EdgeInsets.all(14),
            child: Center(
              child: SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2, color: _mut),
              ),
            ),
          )
        else if (chat.threadError != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Text(
              chat.threadError!,
              style: const TextStyle(color: RaimColors.warn, fontSize: 12),
            ),
          )
        else
          ...chat.threads.map(
            (t) => _threadRow(
              t.threadId,
              t.title,
              isCurrent: t.threadId == chat.currentThreadId,
            ),
          ),
        _menuRow(Icons.add, '新しい会話', () {
          context.read<ChatProvider>().startNewThread();
          _setMode(_PanelMode.none);
        }, color: _lime),
        const Divider(color: _line, height: 13),
        _menuRow(Icons.history, '会話ログを見る', () => _setMode(_PanelMode.log)),
        _menuRow(Icons.close, '入力欄を閉じる', _closeWindow),
        const Divider(color: _line, height: 13),
        _sectionLabel('アプリ'),
        _buildWakeWordRow(),
        _menuRow(
          Icons.settings_outlined,
          '設定',
          () => _setMode(_PanelMode.settings),
        ),
        _menuRow(
          Icons.event_note_outlined,
          '予定とメモ',
          () {
            setState(() => _plannerTab = PlannerTab.schedule);
            _setMode(_PanelMode.planner);
          },
        ),
        _menuRow(
          Icons.manage_accounts_outlined,
          'アカウント設定',
          () => _setMode(_PanelMode.accountSettings),
        ),
        _menuRow(
          Icons.psychology_outlined,
          'ライムが覚えていること',
          () => _setMode(_PanelMode.memory),
        ),
        _menuRow(
          Icons.record_voice_over,
          'クレジット表記',
          () => _setMode(_PanelMode.credits),
        ),
        _menuRow(Icons.key_rounded, 'パスキーを登録する', _onPasskeyTap),
        if (_confirmingPasskey)
          _buildPasskeyConfirm()
        // 修正: 以前は登録した直後の結果しか出さず、再起動すると消えていた。
        // 結果がないときは、登録済みかどうかを出す。
        else if ((_passkeyNote ?? (_passkeyRegistered ? '登録済み' : null))
            case final note?)
          Padding(
            padding: const EdgeInsets.fromLTRB(40, 0, 14, 6),
            child: Text(
              note,
              style: const TextStyle(color: _lime, fontSize: 10.5),
            ),
          ),
        _menuRow(Icons.logout_rounded, 'ログアウト', _logout),
        _menuRow(Icons.power_settings_new, '終了', _quit),
      ],
    );
  }

  Widget _buildPasskeyConfirm() {
    return Container(
      color: _bg2,
      padding: const EdgeInsets.fromLTRB(40, 2, 8, 2),
      child: Row(
        children: [
          const Expanded(
            child: Text(
              '登録済みです。もう一度登録しますか？',
              style: TextStyle(color: _text, fontSize: 12),
            ),
          ),
          TextButton(
            onPressed: () => setState(() => _confirmingPasskey = false),
            child: const Text(
              'やめる',
              style: TextStyle(color: _mut, fontSize: 12),
            ),
          ),
          TextButton(
            onPressed: _registerPasskey,
            child: const Text(
              '登録する',
              style: TextStyle(color: _lime, fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }

  Widget _threadRow(String id, String title, {required bool isCurrent}) {
    if (_confirmingDeleteId == id) {
      // Overlay を使わず、行そのものを確認表示に差し替える
      return Container(
        color: _bg2,
        padding: const EdgeInsets.fromLTRB(14, 2, 8, 2),
        child: Row(
          children: [
            const Expanded(
              child: Text(
                'この会話を削除しますか？',
                style: TextStyle(color: _text, fontSize: 12.5),
              ),
            ),
            TextButton(
              onPressed: () => setState(() => _confirmingDeleteId = null),
              child: const Text(
                'やめる',
                style: TextStyle(color: _mut, fontSize: 12),
              ),
            ),
            TextButton(
              onPressed: () {
                context.read<ChatProvider>().deleteThread(id);
                setState(() => _confirmingDeleteId = null);
              },
              child: const Text(
                '削除',
                style: TextStyle(color: RaimColors.warn, fontSize: 12),
              ),
            ),
          ],
        ),
      );
    }

    return InkWell(
      onTap: () {
        context.read<ChatProvider>().switchThread(id);
        _setMode(_PanelMode.none);
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Row(
          children: [
            Icon(
              isCurrent ? Icons.chat_bubble : Icons.chevron_right,
              size: 14,
              color: isCurrent ? _lime : _mut,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title.isEmpty ? '(無題)' : title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: isCurrent ? _lime : _text,
                  fontSize: 13,
                ),
              ),
            ),
            InkWell(
              onTap: () => setState(() => _confirmingDeleteId = id),
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                child: Icon(Icons.more_horiz, size: 15, color: _mut),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// ログアウトしてログイン画面へ戻す。
  ///
  /// `logoutForExit()` はトークンを消すだけで notifyListeners を呼ばないため
  /// 画面が変わらない。`logout()` の方は AuthStatus を unauthenticated にして
  /// 通知するので、SplashScreen の Consumer が LoginScreen へ切り替えてくれる。
  ///
  /// 入力小窓は枠なしで小さく、隠れていることもあるので、
  /// 先に通常ウィンドウへ戻してからログイン画面を出す。
  /// Unity はそのまま残す（再ログイン後もそのまま使える）。
  Future<void> _logout() async {
    final auth = context.read<AuthProvider>();
    final raimService = context.read<RaimServerService>();

    // 【追加】ウィンドウ操作や通信を待つ前に、状態を消す。
    context.read<ChatProvider>().resetForSignOut();
    unawaited(context.read<PlannerController>().resetForSignOut());
    context.read<CameraProvider>().clearImage();

    await _closeWindow();

    // 古いトークンで繋いだままにしない。
    // 切断待ちで止まる方が困るので短いタイムアウトを設ける。
    try {
      await raimService.disconnect().timeout(const Duration(seconds: 1));
    } catch (e) {
      RaimLog.d('[WindowsInputWindow] WebSocket切断待ちをスキップ: $e');
    }

    await _mascot.exitMascotMode();

    // 修正: 展示モードの解除通信を廃止した。

    await auth.logout();
  }

  // ---------- クレジット ----------

  Widget _buildCredits() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: _sectionLabel('クレジット表記')),
            IconButton(
              icon: const Icon(Icons.close, size: 15),
              color: _mut,
              splashRadius: 15,
              onPressed: () => _setMode(_PanelMode.menu),
            ),
          ],
        ),
        const Expanded(
          child: SingleChildScrollView(
            padding: EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // クレジット表記を増やしたい場合はここに追加
                Text(
                  '音声合成',
                  style: TextStyle(
                    color: _text,
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                SizedBox(height: 5),
                Text(
                  '・VOICEVOX: 春日部つむぎ',
                  style: TextStyle(color: _mut, fontSize: 12.5),
                ),
                // ライムの声（自作の声）は Style-Bert-VITS2 が AGPL-3.0 なので、ソースの場所も出す
                SizedBox(height: 3),
                Text(
                  '・ライムの声：Style-Bert-VITS2（litagin02、AGPL-3.0）',
                  style: TextStyle(color: _mut, fontSize: 12.5),
                ),
                SizedBox(height: 3),
                Text(
                  '・BERT：ku-nlp/deberta-v2-large-japanese-char-wwm（CC BY-SA 4.0）',
                  style: TextStyle(color: _mut, fontSize: 12.5),
                ),
                SizedBox(height: 3),
                Text(
                  '・読み：Open JTalk（名古屋工業大学）、NAIST Japanese Dictionary（奈良先端科学技術大学院大学）',
                  style: TextStyle(color: _mut, fontSize: 12.5),
                ),
                SizedBox(height: 3),
                Text(
                  '・声のソース：https://github.com/Andodazo/raim_aws/tree/main/raim_tts_sbv2_lambda',
                  style: TextStyle(color: _mut, fontSize: 12.5),
                ),
                Divider(height: 22, color: _line),
                Text(
                  '音声認識',
                  style: TextStyle(
                    color: _text,
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                SizedBox(height: 5),
                Text(
                  '・Vosk（Alpha Cephei、Apache License 2.0）',
                  style: TextStyle(color: _mut, fontSize: 12.5),
                ),
                Divider(height: 22, color: _line),
                Text(
                  '駅データ',
                  style: TextStyle(
                    color: _text,
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                SizedBox(height: 5),
                Text(
                  '・station_database（Seo-4d696b75、CC BY 4.0）',
                  style: TextStyle(color: _mut, fontSize: 12.5),
                ),
                Divider(height: 22, color: _line),
                Text(
                  'フォント',
                  style: TextStyle(
                    color: _text,
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                SizedBox(height: 5),
                Text(
                  '・Zen Maru Gothic（The Zen Maru Gothic Project Authors、SIL Open Font License 1.1）',
                  style: TextStyle(color: _mut, fontSize: 12.5),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _sectionLabel(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(14, 11, 14, 5),
    child: Text(
      text,
      style: const TextStyle(color: _mut, fontSize: 10.5, letterSpacing: 1),
    ),
  );

  /// 「ねえライム」で呼び出すかどうかの切り替え。
  ///
  /// 設定画面を開かずにその場で切れるように、☰ に直接置く。
  /// 文化祭で近くのスピーカーから動画の「ねえ、ライム」が流れるときなど、
  /// すぐ止めたい場面があるため。
  Widget _buildWakeWordRow() {
    final settings = context.watch<VoiceSettingsProvider>();
    final voice = context.watch<VoiceController>();
    final enabled = settings.wakeWordEnabled;

    final label = switch (voice.state) {
      VoiceState.starting => '「ねえライム」で呼ぶ: 準備中…',
      VoiceState.error => '「ねえライム」: ${voice.errorMessage ?? "起動できません"}',
      // 入力バーは高さに余裕が無いので、聞き取りの失敗はここに出す
      VoiceState.listening when voice.sttError != null =>
        '「ねえライム」: ON（前回: ${voice.sttError}）',
      VoiceState.off ||
      VoiceState.listening ||
      VoiceState.awake => '「ねえライム」で呼ぶ: ${enabled ? "ON" : "OFF"}',
    };

    final color = switch (voice.state) {
      VoiceState.error => RaimColors.warn,
      VoiceState.listening when voice.sttError != null => const Color(
        0xFFE06C6C,
      ),
      _ when enabled => _lime,
      _ => _text,
    };

    return _menuRow(
      enabled ? Icons.hearing : Icons.hearing_disabled,
      label,
      () => settings.setWakeWordEnabled(!enabled),
      color: color,
    );
  }

  Widget _menuRow(
    IconData icon,
    String label,
    VoidCallback onTap, {
    Color color = _text,
  }) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Row(
          children: [
            Icon(icon, size: 16, color: color == _text ? _mut : color),
            const SizedBox(width: 10),
            Text(label, style: TextStyle(color: color, fontSize: 13)),
          ],
        ),
      ),
    );
  }

  // ---------- 設定 ----------

  Widget _buildMemory() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: _sectionLabel('ライムが覚えていること')),
            IconButton(
              icon: const Icon(Icons.close, size: 15),
              color: _mut,
              splashRadius: 15,
              onPressed: () => _setMode(_PanelMode.menu),
            ),
          ],
        ),
        Expanded(
          child: MemoryPanel(
            service: context.read<RaimServerService>(),
            palette: const VoiceSettingsPalette(
              text: _text,
              muted: _mut,
              accent: _lime,
              error: RaimColors.warn,
              line: _line,
              surface: _bg2,
            ),
            fontScale: 0.95,
          ),
        ),
      ],
    );
  }

  /// 会話の記録に出す、予定のカードの1行
  static String _plannerLogText(PlannerCard card) {
    final item = card.item;
    if (card.type == PlannerCardType.talk) return '💬 ${card.talk?.label ?? '前の会話'}';
    if (card.type == PlannerCardType.show) {
      final first = card.showItems.first;
      if (first.isEvent) return '📅 今日の予定 ${card.showItems.length}件';
      return first.isList ? '📝 ${first.title}' : '📝 メモ ${card.showItems.length}件';
    }
    if (item != null && item.isTimer) return '⏱ ${card.title}（${card.whenLabel}）';
    if (item != null && item.isMemo) return '📝 ${item.text}';
    if (item != null && item.isList) return '📝 ${item.title}';
    return '📅 ${card.whenLabel} ${card.title}';
  }

  Widget _buildPlanner() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: _sectionLabel('予定とメモ')),
            IconButton(
              icon: const Icon(Icons.close, size: 15),
              color: _mut,
              splashRadius: 15,
              onPressed: () => _setMode(_PanelMode.menu),
            ),
          ],
        ),
        Expanded(
          child: PlannerPanel(
            // タブを変えて開き直したときに作り直す
            key: ValueKey(_plannerTab),
            initialTab: _plannerTab,
            palette: const VoiceSettingsPalette(
              text: _text,
              muted: _mut,
              accent: _lime,
              error: RaimColors.warn,
              line: _line,
              surface: _bg2,
            ),
            fontScale: 0.95,
            swipeToDelete: false,
          ),
        ),
      ],
    );
  }

  Widget _buildSettings() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: _sectionLabel('設定')),
            IconButton(
              icon: const Icon(Icons.close, size: 15),
              color: _mut,
              splashRadius: 15,
              onPressed: () => _setMode(_PanelMode.none),
            ),
          ],
        ),
        const Expanded(
          child: VoiceSettingsPanel(
            palette: VoiceSettingsPalette(
              text: _text,
              muted: _mut,
              accent: _lime,
              error: RaimColors.warn,
              line: _line,
              surface: _bg2,
            ),
            fontScale: 0.95,
          ),
        ),
      ],
    );
  }

  Widget _buildAccountSettings() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: _sectionLabel('アカウント設定')),
            IconButton(
              icon: const Icon(Icons.close, size: 15),
              color: _mut,
              splashRadius: 15,
              onPressed: () => _setMode(_PanelMode.menu),
            ),
          ],
        ),
        const Expanded(
          child: SingleChildScrollView(
            padding: EdgeInsets.symmetric(horizontal: 14),
            child: AccountSettingsPanel(
              palette: VoiceSettingsPalette(
                text: _text,
                muted: _mut,
                accent: _lime,
                error: RaimColors.warn,
                line: _line,
                surface: _bg2,
              ),
            ),
          ),
        ),
      ],
    );
  }

  // ---------- 会話ログ ----------

  /// 前の会話のカードで開いた発言（ChatProvider.focusSerial）。処理したものは繰り返さない
  int _handledLogFocus = 0;
  final ScrollController _logScroll = ScrollController();
  final GlobalKey _logFocusKey = GlobalKey();

  /// 会話ログを開いた発言まで送る（新しい順に並べた reverse の一覧なので、下からの位置で見当をつける）
  void _scheduleLogFocus(int reversedIndex, int count) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_logScroll.hasClients) return;
      final position = _logScroll.position;
      final ratio = count <= 1 ? 0.0 : reversedIndex / (count - 1);
      _logScroll.jumpTo((position.maxScrollExtent * ratio).clamp(0.0, position.maxScrollExtent));
      void ensure(int triesLeft) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final focusContext = _logFocusKey.currentContext;
          if (focusContext != null) {
            Scrollable.ensureVisible(focusContext, alignment: 0.5);
          } else if (triesLeft > 0) {
            ensure(triesLeft - 1);
          }
        });
      }

      ensure(3);
    });
  }

  Widget _buildLog() {
    final chat = context.watch<ChatProvider>();
    final messages = chat.messages;
    final focusIndex = chat.focusIndex;
    final showEmotion = context.watch<VoiceSettingsProvider>().showEmotion;
    if (chat.focusSerial != _handledLogFocus && focusIndex != null) {
      _handledLogFocus = chat.focusSerial;
      _scheduleLogFocus(messages.length - 1 - focusIndex, messages.length);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: _sectionLabel('会話ログ')),
            IconButton(
              icon: const Icon(Icons.close, size: 15),
              color: _mut,
              splashRadius: 15,
              onPressed: () => _setMode(_PanelMode.none),
            ),
          ],
        ),
        Expanded(
          child: messages.isEmpty
              ? const Center(
                  child: Text(
                    'まだ会話がありません',
                    style: TextStyle(color: _mut, fontSize: 12.5),
                  ),
                )
              : ListView.builder(
                  controller: _logScroll,
                  reverse: true,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  itemCount: messages.length,
                  itemBuilder: (itemContext, i) {
                    final index = messages.length - 1 - i;
                    final m = messages[index];
                    final isUser = m.role == MessageRole.user;
                    final focused = focusIndex == index;
                    // 日付が変わる所に区切り、吹き出しの下に時刻（2026-12-02）。
                    // 以前はどちらも無く、いつの会話か分からなかった
                    final showDate = ChatTime.needsSeparator(
                        index > 0 ? messages[index - 1].timestamp : null,
                        m.timestamp);
                    return Padding(
                      key: focused ? _logFocusKey : null,
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Column(
                        crossAxisAlignment: isUser
                            ? CrossAxisAlignment.end
                            : CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (showDate)
                            SizedBox(
                              width: double.infinity,
                              child: ChatDateSeparator(
                                timestamp: m.timestamp,
                                color: _mut,
                                background: _bg2,
                                fontSize: 11,
                              ),
                            ),
                          GestureDetector(
                            onLongPress: m.plannerCard == null && m.text.trim().isNotEmpty
                                ? () => MessageBubble.copyText(itemContext, m.text)
                                : null,
                            child: Container(
                              constraints: const BoxConstraints(maxWidth: 300),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 7,
                              ),
                              decoration: BoxDecoration(
                                // スマホと同じく、ライムはライム色、自分は暗い地にライム色の枠
                                color: m.isError
                                    ? _bg2
                                    : isUser
                                        ? RaimColors.userBubble
                                        : m.plannerCard != null
                                            ? _bg2
                                            : MessageBubble.assistantBackgroundColor,
                                borderRadius: BorderRadius.only(
                                  topLeft: const Radius.circular(14),
                                  topRight: const Radius.circular(14),
                                  bottomLeft: Radius.circular(isUser ? 14 : 4),
                                  bottomRight: Radius.circular(isUser ? 4 : 14),
                                ),
                                // 前の会話のカードで開いた発言、または送信エラー。
                                border: m.isError
                                    ? Border.all(color: MessageBubble.errorBorderColor)
                                    : focused
                                        ? Border.all(color: RaimColors.limeLight, width: 2)
                                        : isUser
                                            ? Border.all(color: RaimColors.userBubbleEdge)
                                            : null,
                              ),
                              child: Text(
                                // 予定のカードは本文が無いので、何を入れたかを出す
                                m.plannerCard == null
                                    ? m.text
                                    : _plannerLogText(m.plannerCard!),
                                style: TextStyle(
                                  color: isUser || m.isError || m.plannerCard != null
                                      ? _text
                                      : RaimColors.onAssistantBubble,
                                  fontSize: 12.5,
                                  height: 1.45,
                                ),
                              ),
                            ),
                          ),
                          if (m.canRetry)
                            TextButton(
                              onPressed: chat.canRetry(m)
                                  ? () => chat.retryMessage(m)
                                  : null,
                              style: TextButton.styleFrom(
                                foregroundColor: _text,
                                disabledForegroundColor: _mut,
                              ),
                              child: const Text('もう一度送る'),
                            ),
                          // 予定のカードには時刻を付けない（直前の返事に付いている）
                          if (m.plannerCard == null)
                            Padding(
                              padding: const EdgeInsets.only(top: 2, left: 2, right: 2),
                              child: Text(
                                showEmotion && m.emotion != null
                                    ? '${ChatTime.time(m.timestamp)}・感情: ${m.emotion}'
                                    : ChatTime.time(m.timestamp),
                                style: const TextStyle(color: _mut, fontSize: 10),
                              ),
                            ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

/// 選択中の画像を入力バーの上に並べる。
///
/// 画像があるときだけ高さを取るので、ウィンドウのリサイズは不要。
/// 入力バーの上に重なる形で伸びる。
class _SelectedImageStrip extends StatelessWidget {
  const _SelectedImageStrip();

  @override
  Widget build(BuildContext context) {
    final camera = context.watch<CameraProvider>();
    final paths = camera.selectedImagePaths;

    if (paths.isEmpty) return const SizedBox.shrink();

    return SizedBox(
      height: MascotWindowService.imageStripHeight,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        itemCount: paths.length,
        separatorBuilder: (_, _) => const SizedBox(width: 6),
        itemBuilder: (_, i) {
          return Stack(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: Image.file(
                  File(paths[i]),
                  width: 42,
                  height: 42,
                  fit: BoxFit.cover,
                ),
              ),
              Positioned(
                top: -4,
                right: -4,
                child: IconButton(
                  icon: const Icon(Icons.cancel, size: 14),
                  color: RaimColors.textSub,
                  splashRadius: 11,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(
                    width: 20,
                    height: 20,
                  ),
                  onPressed: () =>
                      context.read<CameraProvider>().removeImageAt(i),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
