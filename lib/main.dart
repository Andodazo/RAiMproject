//プラットフォーム判定と起動 アプリ全体の土台を作る
// lib/main.dart  (v3 - 認証後接続対応)
// 変更点:
// - main() では Unity Bridge と Provider の準備だけを行う
// - WebSocket 接続は Cognito 認証済みになってから SplashScreen 側で開始する
// - WidgetsBindingObserver でアプリのライフサイクルを監視し、終了時に RaimServerService を破棄する

/*アプリ起動
↓
Unity連携準備
↓
Provider登録
↓
SplashScreen表示
↓
Cognito認証状態を確認
↓
認証済みなら既存WebSocket接続を開始してChatScreenを表示*/

import 'dart:async' show StreamSubscription, unawaited;
import 'dart:io' show Platform, exit;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:raim_prototype/config/raim_config.dart';
import 'package:raim_prototype/providers/auth_provider.dart';
import 'package:raim_prototype/providers/chat_provider.dart';
import 'package:raim_prototype/providers/planner_controller.dart';
import 'package:raim_prototype/providers/camera_provider.dart';
import 'package:raim_prototype/providers/station_alarm_controller.dart';
import 'package:raim_prototype/providers/voice_controller.dart';
import 'package:raim_prototype/providers/voice_settings_provider.dart';
import 'package:raim_prototype/screens/splash_screen.dart';
import 'package:raim_prototype/services/app_notifications.dart';
import 'package:raim_prototype/services/approx_location.dart';
import 'package:raim_prototype/services/auth_service.dart';
import 'package:raim_prototype/services/transcribe_stt_service.dart';
import 'package:raim_prototype/services/raim_server_service.dart';
import 'package:raim_prototype/services/aws_image_service.dart';
import 'package:raim_prototype/services/unity_communicator.dart';
import 'package:raim_prototype/services/unity_ready_signal.dart';
import 'package:raim_prototype/services/noop_unity_bridge.dart';
import 'package:raim_prototype/services/windows_unity_bridge.dart';
import 'package:raim_prototype/services/embed_unity_bridge.dart';
import 'package:raim_prototype/services/lime_size.dart';
import 'package:raim_prototype/services/avatar_mode_setting.dart';
import 'package:raim_prototype/services/mascot_window_service.dart';
import 'package:raim_prototype/services/tray_service.dart';
import 'package:raim_prototype/services/mic_stream_service.dart';
import 'package:raim_prototype/services/raim_log.dart';
import 'package:raim_prototype/theme/raim_theme.dart';


/// iOS の音声の設定。
///
/// 録音（ねえライム・駅アラーム）とライムの声の再生を同時に使えるようにする。
/// audioplayers の既定（playback）のままだと、ライムが喋るたびに録音側の
/// 設定が上書きされ、声が受話口から小さく出たり録音が止まったりする。
/// playAndRecord はマナーモードでも音が鳴るので、駅アラームの声も届く。
Future<void> _configureIosAudio() async {
  if (kIsWeb || !Platform.isIOS) return;
  try {
    await AudioPlayer.global.setAudioContext(
      AudioContext(
        iOS: AudioContextIOS(
          category: AVAudioSessionCategory.playAndRecord,
          options: const {
            AVAudioSessionOptions.defaultToSpeaker,
            AVAudioSessionOptions.mixWithOthers,
            AVAudioSessionOptions.allowBluetooth,
            AVAudioSessionOptions.allowBluetoothA2DP,
          },
        ),
      ),
    );
  } catch (e) {
    RaimLog.w('[Audio] iOS の音声設定に失敗しました: ${e.runtimeType}');
  }
}

void main() async {
  //ウィジェットを使うための初期化処理
  WidgetsFlutterBinding.ensureInitialized();

  // Windows のウィンドウ制御を初期化する。
  // 認証中は通常のウィンドウのままで、認証後に入力小窓へ切り替える。
  await MascotWindowService.initialize();

  // トレイの登録はウィジェットのライフサイクルに依存させない。
  // 入力小窓を閉じるとタスクバーからも消えるので、
  // トレイは確実に立ち上がっていないと復帰できなくなる。
  await TrayService.instance.setup();

  // Unity Bridge
  final UnityCommunicator unityBridge = _createUnityBridge();
  unityBridge.setAvatarMode(await AvatarModeSetting.load());

  // Windows: 前回選ばれたライムの大きさ。Unity がつながったら送られる
  if (!kIsWeb && Platform.isWindows) {
    final limeSize = await LimeSizeSetting.load();
    unityBridge.setMascotScale(limeSize.scale);
  }

  // RAiM サーバー接続用のサービスを作成する。
  // 未認証状態で WebSocket 接続しないよう、connect() は SplashScreen で認証済みを確認してから呼ぶ。
  // 音声機能の設定は runApp より前に読み込む。
  // 起動直後の画面がウェイクワードの ON/OFF を参照するため、
  // 非同期で後から入ると一瞬 OFF の状態が描画される。
  final voiceSettings = VoiceSettingsProvider();
  await voiceSettings.load();
  await _configureIosAudio();
  // Unity は読み込みのときに、自分の音声の設定（マナーモードで鳴らない）で上書きする。
  // 以前は起動時に設定するだけで、マイクを使って record が設定し直すまで
  // ライムの声がマナーモードで消えていた（起動直後の話しかけが無音だった）。
  // 準備ができたら、もう一度かけ直す
  if (!kIsWeb && Platform.isIOS) {
    UnityReadySignal.whenReady(() => unawaited(_configureIosAudio()));
  }

  final authProvider = AuthProvider(AuthService());
  final raimService = RaimServerService(serverUrl: RaimConfig.serverUrl, accessTokenGetter: () => authProvider.getValidAccessToken(),);
  // このアプリで使える機能をサーバーへ伝える。駅アラームを使える端末
  // （iPhone・Android）だけ、ライムが「◯◯で起こして」に応えられるようになる
  raimService.features = [
    if (StationAlarmController.isSupported) 'station_alarm',
    // 予定の手帳（「金曜10時に面接、入れといて」）。どの端末でも使える
    'planner',
  ];
  // 端末の通知の準備（駅アラームと予定の知らせで共通）。
  // 予定の通知を押して起動したかどうかも、ここで分かる
  await AppNotifications.ensureInitialized();
  // 場所を言わずに天気を聞いたとき用の、だいたいの現在地（設定で ON のときだけ）
  // 音量ボタンで声を消しているときは、サーバーに読み上げを作らせない
  raimService.speechEnabledGetter = () => !voiceSettings.speechMuted;
  raimService.locationGetter = () async {
    if (!voiceSettings.weatherUsesLocation) return null;
    return ApproxLocation.forRequest();
  };
  //RaimAppにraimServiceとunityBridgeを入れている
  runApp(
    RaimApp(
      authProvider: authProvider,
      raimService: raimService,
      unityBridge: unityBridge,
      voiceSettings: voiceSettings,
    ),
  );
}

/// 実行中のプラットフォームに合ったマスコット連携を選ぶ。
///
/// 対応しているのは Windows / Android / iOS の3つだけ。
/// Web・macOS・Linux はビルドこそ通るがマスコットは動かないので、
/// 何もしない実装を返してチャットだけ使えるようにする。
/// （以前はどちらも Windows 用へ落ちていて、Web では dart:io の
/// HttpServer で例外、macOS / Linux では raim.exe を探しに行っていた）
UnityCommunicator _createUnityBridge() {
  if (kIsWeb) {
    return NoopUnityBridge();
  }
  if (Platform.isAndroid || Platform.isIOS) {
    return EmbedUnityBridge();
  }
  if (!Platform.isWindows) {
    return NoopUnityBridge();
  }

  // Windows: Unity を自動起動する。
  // ただし Unity Editor から手動で再生している場合に二重起動しないよう、
  // 起動判断は WindowsUnityBridge 側で「2秒待って未接続なら起動」としている。
  return WindowsUnityBridge(autoLaunchUnity: true);
}

class RaimApp extends StatefulWidget {
  final AuthProvider authProvider;
  final RaimServerService raimService;
  final UnityCommunicator unityBridge;
  final VoiceSettingsProvider voiceSettings;
  //Raimappのコンストラクタ
  const RaimApp({
    super.key,
    required this.authProvider,
    required this.raimService,
    required this.unityBridge,
    required this.voiceSettings,
  });

  @override
  State<RaimApp> createState() => _RaimAppState();
}

//RaimAppの状態を管理するクラスを作る
//アプリの起動中・終了・バックグラウンドなどの変化を監視できるようにする
class _RaimAppState extends State<RaimApp> with WidgetsBindingObserver {
  // Unity から届くイベント（Windows のみ流れる）
  StreamSubscription<Map<String, dynamic>>? _unitySub;

  /// アプリが裏に回った時刻（スマホのみ）。戻ったときの再接続の判断に使う。
  DateTime? _backgroundSince;

  /// これより長く裏にいたら、戻ったときに接続を張り直す。
  ///
  /// iOS は裏に回って数秒でアプリを止めるので、その間に切られた接続は
  /// 戻っても気づけない。短い切り替え（通知を見ただけ等）では張り直さない。
  static const Duration _reconnectAfterBackground = Duration(seconds: 30);

  bool get _isMobile => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  //RaimApp が起動したタイミングで、アプリのライフサイクル変化を受け取れるように登録している
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _listenUnityEvents();
    AvatarModeSetting.current.addListener(_syncAvatarMode);
  }

  void _syncAvatarMode() {
    widget.unityBridge.setAvatarMode(AvatarModeSetting.current.value);
  }

  // ====================================================
  // Unity → Flutter のイベント購読（Windows のみ）
  // ====================================================
  // モバイルでは EmbedUnityBridge が空の Stream を返すので何も流れない。
  //
  // ここで扱うのはアプリ全体に関わる unity.quit だけ。
  // unity.clicked（入力小窓を開く）と unity.moved（追従）は
  // 窓そのものを操作するものなので WindowsInputWindow 側で購読している。
  //
  // unityEvents は broadcast なので購読者が複数いても問題ないが、
  // 同じイベントを2箇所で処理すると後から追いにくくなる。
  // 「アプリの寿命に関わるものはここ、窓の見た目はウィンドウ側」で分けている。
  void _listenUnityEvents() {
    _unitySub = widget.unityBridge.unityEvents.listen((event) {
      if (event['type'] == 'unity.quit') {
        RaimLog.d('[Unity] 終了通知を受信。Flutter も終了します');
        _quitWithUnity();
      }
    });
  }

  /// Unity 側の Ctrl+Q を受けて Flutter も終了する。
  ///
  /// このメソッドは unityEvents のリスナー内から呼ばれる。
  /// その場で unityBridge.stop() を await すると、閉じようとしている
  /// Stream のコールバック中で待つことになり進まなくなるため、
  /// stop() は呼ばず microtask に逃がしてから終了する。
  /// exit(0) でプロセスが終われば WebSocket サーバーも一緒に閉じる。
  void _quitWithUnity() {
    Future.microtask(() async {
      try {
        await widget.raimService.dispose();
      } catch (_) {
        // 終了処理なので失敗しても構わない
      }
      exit(0);
    });
  }

  //サーバーから切断された場合状態管理を解く処理
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    AvatarModeSetting.current.removeListener(_syncAvatarMode);
    _unitySub?.cancel();
    widget.authProvider.disposeService();
    unawaited(widget.raimService.dispose());
    // マイクを掴んだままにすると、他アプリから使えなくなる。
    unawaited(MicStreamService.instance.dispose());
    super.dispose();
  }

  //アプリの状態変化をみて終了しそうな時だけRaimサーバーから切断。バックグラウンドに行ったときは接続は維持のまま
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // バックグラウンド遷移時は接続維持（モバイルでは即切れる可能性あり）
    if (state == AppLifecycleState.detached) {
      //アプリ終了時に通信を残さないように
      unawaited(widget.raimService.disconnect());
      return;
    }
    if (!_isMobile) return;

    if (state == AppLifecycleState.hidden || state == AppLifecycleState.paused) {
      _backgroundSince ??= DateTime.now();
      return;
    }

    if (state == AppLifecycleState.resumed) {
      final since = _backgroundSince;
      _backgroundSince = null;
      if (since == null) return;

      // 裏にいる間に切れていたら（寝ている・再接続待ち）すぐ試す。
      // つながっているつもりでも、長く裏にいたなら切られている見込みが高いので張り直す
      // （返事を待っている途中なら、返事が来なかったときに張り直す）
      final longAway =
          DateTime.now().difference(since) >= _reconnectAfterBackground;
      unawaited(widget.raimService.handleAppResumed(longAway: longAway));
    }
  }

  @override
  Widget build(BuildContext context) {
    //MultiProviderに書き換えて、複数のプロバイダーを登録できるようにする
    return MultiProvider(
      providers: [
        // 起動時認証・ログイン状態管理
        ChangeNotifierProvider.value(value: widget.authProvider),
        // ログアウト終了処理などから明示的に disconnect できるように公開
        Provider<RaimServerService>.value(value: widget.raimService),
        // 入力小窓が unity.clicked / unity.moved を購読するために公開
        Provider<UnityCommunicator>.value(value: widget.unityBridge),
        //既存のChatProvider
        ChangeNotifierProvider(
          create: (_) => ChatProvider(
            widget.raimService,
            widget.unityBridge,
            imageService: AwsImageService(),
            idTokenGetter: widget.authProvider.getValidIdToken,
            isSpeechMuted: () => widget.voiceSettings.speechMuted,
            greetOnLaunchEnabled: () => widget.voiceSettings.greetOnLaunch,
          ),
        ),
        //新しく追加するCameraProvider
        ChangeNotifierProvider(create: (_) => CameraProvider()),
        // 音声機能の ON/OFF。main() で読み込み済みのものを渡す。
        ChangeNotifierProvider.value(value: widget.voiceSettings),
        // 音声呼び出しの状態。設定・ログイン状態・ライムの発話を見て
        // ウェイクワード検知を動かしたり止めたりする。
        //
        // lazy: false にしているのは、画面から参照されるまで作られないと
        // 起動直後に「ねえライム」が効かないため。
        ChangeNotifierProvider(
          lazy: false,
          create: (context) => VoiceController(
            settings: widget.voiceSettings,
            auth: widget.authProvider,
            speaking: context.read<ChatProvider>().isSpeaking,
            stopSpeaking: context.read<ChatProvider>().stopSpeaking,
            // 聞き取れなかったときの一言を、サーバーの人格の口調に合わせる
            persona: context.read<ChatProvider>().persona,
            stt: TranscribeSttService(
              idTokenGetter: widget.authProvider.getValidIdToken,
            ),
          ),
        ),
        if (widget.unityBridge is PortraitMotionBridge)
          Provider<VoidCallback>(
            lazy: false,
            create: (context) {
              final bridge = widget.unityBridge as PortraitMotionBridge;
              final chat = context.read<ChatProvider>();
              final voice = context.read<VoiceController>();
              final speaking = chat.isSpeaking;
              final amplitude = chat.speechAmplitude;
              void sync() => bridge.setMotionState(
                listening: voice.isTranscribing, thinking: chat.isThinking,
                researching: chat.isUsingTool, speaking: speaking.value,
                replyOpen: chat.isLoading, amplitude: amplitude.value,
              );
              final signals = Listenable.merge([chat, voice, speaking, amplitude]);
              signals.addListener(sync);
              sync();
              return () => signals.removeListener(sync);
            },
            dispose: (_, unsubscribe) => unsubscribe(),
          ),
        // 予定とメモ。一覧を持ち、端末の通知を予約し直す。
        // 予定の通知を押したとき・Windows で時刻が来たときは、ライムが予定の一言を話す。
        // lazy: false にしているのは、画面を開かなくても通知を入れ直すため
        ChangeNotifierProvider(
          lazy: false,
          create: (context) {
            final chat = context.read<ChatProvider>();
            final planner = PlannerController(
              service: widget.raimService,
              incoming: widget.raimService.incomingStream,
              connection: widget.raimService.stateStream,
              speak: chat.speakReminder,
            )..start();
            // その日はじめての話しかけを、今日の予定のまとめにするか（朝のまとめ）
            chat.hasPlansToday = planner.hasUpcomingEventsToday;
            return planner;
          },
        ),
        // 駅アラーム（乗車モード）。ライムが喋っている間はアナウンスを聞かない
        ChangeNotifierProvider(
          create: (context) => StationAlarmController(
            speaking: context.read<ChatProvider>().isSpeaking,
            // サーバーの人格に合わせて声と通知の文を変える
            persona: context.read<ChatProvider>().persona,
          ),
        ),
      ],

      // [旧] Ollama 直接接続（HTTP）に戻したい時は ↓
      // create: (_) => ChatProvider(OllamaService(), widget.unityBridge),

      // [テスト用] モック
      // create: (_) => ChatProvider(MockLLMService(), widget.unityBridge),
      child: MaterialApp(
        title: 'RAiM',
        // 以前は紫の初期値（ColorScheme.fromSeed(deepPurple)）のままだった。
        // 色とフォントは RaimTheme にまとめた（2026-12-04）
        theme: RaimTheme.dark,
        home: const SplashScreen(),
      ),
    );
  }
}
