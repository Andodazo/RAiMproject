// 修正: 課題1〜5の更新を保持し、画像上限と廃止機能の変更を統合して競合を解消した。
//全体メッセージの管理と必要な情報をファイルごとに分けている
// lib/providers/chat_provider.dart  (v3 - 永続接続対応)
// 変更点:
// - RaimServerService の stateStream を購読して UI に接続状態を伝える
// - connectionState プロパティを公開（UI が状態を見て表示分岐可能）
// - 既存の Stream ベース sendMessage はそのまま

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:raim_prototype/models/client_action.dart';
import 'package:raim_prototype/models/message.dart';
import 'package:raim_prototype/models/planner_card.dart';
import 'package:raim_prototype/models/planner_item.dart';
import 'package:raim_prototype/models/llm_response.dart';
import 'package:raim_prototype/models/conversation_thread.dart';
import 'package:raim_prototype/services/llm_service.dart';
import 'package:raim_prototype/services/raim_server_service.dart';
import 'package:raim_prototype/services/audio_play_queue.dart';
import 'package:raim_prototype/services/audio_chunk_assembler.dart';
import 'package:raim_prototype/services/speech_bubble_sync.dart';
import 'package:raim_prototype/services/unity_communicator.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';
// 修正: 画像上限は共通設定から直接参照する。
import 'package:raim_prototype/config/raim_config.dart';
import 'package:raim_prototype/services/raim_log.dart';
import 'package:raim_prototype/models/image_attachment.dart';
import 'package:raim_prototype/services/aws_image_service.dart';

/// おやすみ画面の出し方（ChatProvider.sleepScreen）
enum RaimSleepScreen {
  /// 出さない（つながっている、またはつなぎ直しているだけ）
  none,

  /// 寝顔と「おやすみ中…」（3回つなぎ直してもつながらない）
  sleeping,

  /// 寝ているときに話しかけたので「発信中…」
  waking,
}

class _SendAttempt {
  _SendAttempt(this.userMessage, this.images);

  final Message userMessage;
  final List<PendingImage> images;
  bool retainedForRetry = false;
}

class ChatProvider extends ChangeNotifier implements ReassembleHandler {
  // ============================================================
  // 外部サービス
  // ============================================================
  // LLMService はサーバー通信、UnityCommunicator はUnityへの感情送信、
  // AudioPlayQueue は audio_chunk の順次再生を担当する。

  final LLMService _llmService;
  final UnityCommunicator _unityBridge;
  final AwsImageService _imageService;
  final Future<String?> Function() _idTokenGetter;
  // 【変更】ここでは AudioPlayQueue() を作らない。
  // コンストラクターで、テスト用または通常用のキューを設定する。
  final AudioPlayQueue _audioQueue;
  late final AudioChunkAssembler _audioAssembler;

  /// Windows の吹き出しを読み上げに合わせて出す。
  /// 文字は届いたそばから出さず、同じ chunk_id の声が鳴り始めたときに出す。
  late final SpeechBubbleSync _bubbleSync;
  //messagesとは描画する会話をまとめたもの

  // ============================================================
  // チャット画面の状態
  // ============================================================
  // _messages は画面に表示する会話履歴。
  // _isLoading はAI返答待ち状態。
  // _currentStreamingMessage は text_chunk を追記中のAIメッセージ。
  final List<Message> _messages = [];
  int _userSendSerial = 0;
  ({Message error, _SendAttempt attempt})? _retryRequest;

  // 【追加・課題4】今回の返答で作った吹き出しだけを記録する。
  // 履歴の先頭に古い発言が追加されても、対象を見失わない。
  final Set<Message> _pendingResponseMessages = Set<Message>.identity();

  // ─── 会話スレッド ───
  //
  // サーバーは会話を「スレッド」単位で保存している。
  // threadId を送ると同じスレッドに追記され、送らなければ
  // サーバー側が「現在アクティブなスレッド」を使う。

  /// 現在開いているスレッド。chat_end で受け取って保持する
  String? _currentThreadId;

  /// スレッド一覧（プルダウン表示用）
  List<ThreadSummary> _threads = [];

  /// 一覧・履歴の取得中か
  bool _isLoadingThreads = false;

  /// 一覧・履歴の取得に失敗したときの理由（UI 表示用）
  String? _threadError;

  // ─── 履歴の遡り ───
  //
  // サーバーは1回の応答で一定量しか返さない（WebSocket の送信上限のため）。
  // 続きを取るには、前回返ってきた startIndex を beforeIndex として送る。

  /// 次に遡るときの位置。null なら遡る先が無い
  int? _historyCursor;

  /// さらに古いメッセージが残っているか
  bool _hasMoreHistory = false;

  /// 遡り読み込み中か（重複実行の防止も兼ねる）
  bool _isLoadingOlder = false;
  bool _isLoading = false;
  Message? _currentStreamingMessage;
  bool _isUsingTool = false;
  // 追加: metadata受信中かどうかを管理する
  bool _isThinking = false;

  /// Unity の吹き出しに考え中の点を出したまま、本文も終わりもまだ送っていないか（Windows）。
  /// エラーや取り消しで返事が終わったとき、点を消すのに使う。
  bool _unityThinking = false;

  /// Unity の吹き出しに考え中の点を出していたら消す（本文が無いまま終わったとき）
  void _endUnityThinking() {
    if (!_unityThinking) return;
    _unityThinking = false;
    _unityBridge.sendChatEnd();
  }

  /// 返事の途中なら、残りの文を捨てて Unity の吹き出しを閉じる
  /// （会話の切り替え・新しい会話・ログアウト）。
  ///
  /// 以前は考え中の点のときしか終わりを送っていなかった。文が出たあとに
  /// 切り替えると、残りの文と一緒に chat_end も捨てられ、吹き出しが消えずに残っていた。
  void _closeUnityBubble() {
    final open = _unityThinking || _isLoading || _bubbleSync.hasUnfinished;
    _bubbleSync.reset();
    _unityThinking = false;
    if (open) _unityBridge.sendChatEnd();
  }
  // 追加: 画面側で「考え中」状態を取得するためのGetter
  bool get isThinking => _isThinking;
  /// 接続状態（RaimServerService 使用時のみ意味を持つ）
  /// OllamaService / MockLLMService の場合は常に connected 扱い
  // ============================================================
  // ツール実行・接続状態
  // ============================================================
  // _toolStatus は検索中などの表示文。
  // _connectionState はRAiMサーバーとの接続状態。
  String? _toolStatus;
  // 【追加】ログアウトするたびに増やす番号。
  // 通信開始時の番号と違っていたら、その結果は前のユーザーのもの。
  int _accountGeneration = 0;
  int _conversationGeneration = 0;
  int? _switchingConversationGeneration;
  RaimConnectionState _connectionState = RaimConnectionState.connected;
  StreamSubscription<RaimConnectionState>? _stateSubscription;

  /// アプリに戻ったときのつなぎ直し（RaimServerService.redialing）
  ValueNotifier<bool>? _redialSource;
  void _redialListener() {
    final source = _redialSource;
    if (source != null) _onRedialingChanged(source.value);
  }
  //ここは使わない
  ChatProvider(
    this._llmService,
    this._unityBridge, {
    AwsImageService? imageService,
    Future<String?> Function()? idTokenGetter,
    bool Function()? isSpeechMuted,
    bool Function()? greetOnLaunchEnabled,
    // テストでは、話しかけるかのくじと今の時刻を決め打ちにできる。
    double Function()? greetDice,
    DateTime Function()? clock,
    // 今日これからの予定があるか（朝のまとめ）。PlannerController があとから入れる
    bool Function()? hasPlansToday,
    // 【追加】テストでは、音声プラグインを使わない偽物のキューを渡せる。
    AudioPlayQueue? audioQueue,
  })  : _audioQueue = audioQueue ?? AudioPlayQueue(),
        // 【変更】省略された通常起動では、上の行で本物を作る。
        _idTokenGetter = idTokenGetter ?? (() async => null),
        _imageService = imageService ?? AwsImageService(),
        _isSpeechMuted = isSpeechMuted ?? (() => false),
        _greetOnLaunchEnabled = greetOnLaunchEnabled ?? (() => false),
        _greetDice = greetDice ?? Random().nextDouble,
        hasPlansToday = hasPlansToday ?? (() => false),
        _clock = clock ?? DateTime.now {
    _audioAssembler = AudioChunkAssembler(
      onAudioReady: (audio) {
        // ユーザーが話し始めて止めた返答の、残りの音声は鳴らさない
        if (_voiceMuted) return;
        // 音量ボタンで声を消しているときも鳴らさない（文字は出る）
        if (_isSpeechMuted()) return;
        // キューは1つの AudioPlayer で直列に鳴らすので、
        // 前の返答の言い残しと重なることはない。後ろに並ぶだけ。
        _audioQueue.enqueueBytes(
          bytes: audio.bytes,
          format: audio.format,
          tag: audio.chunkId,
        );
        _bubbleSync.audioQueued(audio.chunkId);
      },
    );
    _bubbleSync = SpeechBubbleSync(
      onShow: (text) {
        RaimLog.d('[Bubble] 表示 ${RaimLog.size(text)}');
        _unityBridge.sendText(text: text);
      },
      onBreak: () {
        RaimLog.d('[Bubble] ページ送り');
        _unityBridge.sendBubbleBreak();
      },
      onEnd: (fullText) => _unityBridge.sendChatEnd(fullText: fullText),
      // 声が鳴らないときは、待たずに届いた順に出す
      isImmediate: () => _voiceMuted || _isSpeechMuted(),
    );
    _audioQueue.onItemStarted = _bubbleSync.audioStarted;
    _audioQueue.onItemFinished = _bubbleSync.audioFinished;
    _bindConnectionState();
    _listenServerPush();
  }

  /// 返事の終わりのあとに届く操作（「予定に入れる？」、予定の知らせる文ができた など）
  StreamSubscription<LLMResponse>? _pushSubscription;

  /// 返事の終わりのあとに届く操作を受け取る。
  ///
  /// 以前のサーバーは、予定の知らせる文や「予定に入れる？」を作り終えるまで返事の終わりを
  /// 送らず、そのあいだ入力欄が「考えているよ」のままだった（最大8秒）。今は返事の終わりを
  /// 先に送り、カードはそのあとに届く。送信ごとの受信待ちは chat_end で終わるので、
  /// 全体の受信から拾う。返事の途中に届いた分もここに来るが、actionId で1回だけ扱う
  /// （ID の無い古いサーバーの分は、これまでどおり送信ごとの受信待ちだけで扱う）。
  void _listenServerPush() {
    final Object service = _llmService;
    if (service is! ServerPushService) return;
    final Stream<LLMResponse> incoming;
    try {
      incoming = service.incomingStream;
    } catch (e) {
      // テスト用の偽物など、受信を持たないサービスでは送信ごとの受信待ちだけで扱う
      RaimLog.d('[ChatProvider] 返事のあとの知らせは受け取りません: ${e.runtimeType}');
      return;
    }
    _pushSubscription = incoming.listen((response) {
      if (!response.isClientAction) return;
      final actionId = response.actionId;
      if (actionId == null || actionId.isEmpty) return;
      _handleClientAction(response);
      // 返事の途中なら、これまでどおり返事を出し終えたときに並べる
      if (!_isLoading && _pendingPlannerCards.isNotEmpty) {
        _flushPlannerCards();
        notifyListeners();
      }
    });
  }
  //メッセージの中身を編集されないようにするため。(読み取り専用)
  List<Message> get messages => List.unmodifiable(_messages);
  int get userSendSerial => _userSendSerial;

  Message? get latestSendError {
    if (_messages.isEmpty) return null;
    final last = _messages.last;
    return last.isError ? last : null;
  }

  String? get currentThreadId => _currentThreadId;
  List<ThreadSummary> get threads => List.unmodifiable(_threads);
  bool get isLoadingThreads => _isLoadingThreads;
  String? get threadError => _threadError;
  bool get hasMoreHistory => _hasMoreHistory;
  bool get isLoadingOlder => _isLoadingOlder;
  bool get isLoading => _isLoading || _isSwitchingThread;
  bool get _isSwitchingThread =>
      _switchingConversationGeneration == _conversationGeneration;
  String? get toolStatus => _toolStatus;
  RaimConnectionState get connectionState => _connectionState;
  bool get isUsingTool => _isUsingTool;

  /// ライムがアプリに頼んだ操作（駅アラームを始める など）。
  ///
  /// 実行には画面（Navigator）や他の Provider が要るので、ここでは流すだけ。
  /// ChatScreen の ClientActionListener が受け取って実行する。
  final StreamController<ClientAction> _clientActions =
      StreamController<ClientAction>.broadcast();
  Stream<ClientAction> get clientActions => _clientActions.stream;

  /// ライムが喋っている（TTS を再生中）か。
  ///
  /// ウェイクワード検知が、ライム自身の声で反応しないように使う。
  ValueListenable<bool> get isSpeaking => _audioQueue.playing;
  ValueListenable<double> get speechAmplitude => _audioQueue.speechAmplitude;

  /// サーバーの人格（'bright' | 'downer'）。metadata / chat_end で更新する。
  /// 駅アラームの声を人格に合わせるため、StationAlarmController が参照する。
  final ValueNotifier<String> _persona = ValueNotifier<String>('bright');
  ValueListenable<String> get persona => _persona;

  /// 音量ボタンで声を消しているか（VoiceSettingsProvider.speechMuted を見る）。
  final bool Function() _isSpeechMuted;

  /// アプリを開いたときにライムから話しかけるか（VoiceSettingsProvider.greetOnLaunch を見る）。
  final bool Function() _greetOnLaunchEnabled;

  /// 話しかけたときのユーザーの世代。同じログインの間は1回だけ話しかける。
  ///
  /// 接続が切れてつなぎ直したときにも「つながった」が来るので、
  /// これが無いと、電波が戻るたびに話しかけてしまう。
  int? _greetedGeneration;

  /// 前回からこれだけ空いていたら、必ず話しかける。
  /// 朝に話して夕方に開く、のように生活の区切りをまたいだら話しかける（安藤さんと決めた）。
  static const greetAlwaysAfter = Duration(hours: 3);

  /// 間が空いていないときに話しかける確率。毎回だと機械っぽいので、たまにする。
  static const greetChance = 0.3;

  /// 0以上1未満を返すくじ。
  final double Function() _greetDice;
  final DateTime Function() _clock;

  /// [stopSpeaking] で止めたか。次に送信するまで音声を鳴らさない。
  bool _voiceMuted = false;

  /// ライムの声をすぐに止める。
  ///
  /// ユーザーが声で話し始めたときに使う。Windows ではマイクの
  /// エコーキャンセルが効かないので、ライムが喋ったままだと、その声を
  /// マイクが拾ってユーザーの発言として文字にしてしまう。
  ///
  /// 返答の途中なら残りの音声も届き続けるので、次に送信するまでは
  /// 届いても鳴らさない。
  void stopSpeaking() {
    _voiceMuted = true;
    _audioAssembler.reset();
    unawaited(_audioQueue.reset());
    // 声を待っていた文は、もう鳴らないので全部出す
    _bubbleSync.flush();
  }

  /// 「寝てる」状態か（UI で立ち絵切替などに使用予定）
  bool get isOffline => _connectionState == RaimConnectionState.offline;

  /// つなぎ直しの表示を出すまで待つ時間。
  ///
  /// アプリに戻ったときの張り直しなどは1秒ほどで終わるので、すぐ出すとチカチカする。
  static const Duration reconnectingNoticeDelay = Duration(seconds: 2);

  /// つなぎ直しが長引いていて、表示を出しているか
  bool _reconnectingShown = false;
  Timer? _reconnectingTimer;

  /// つながっていないときに入力欄などへ出す一言。つながっていれば null。
  ///
  /// 以前は、つなぎ直している間は何も出ず、寝ている（offline）ときも
  /// スマホの Zzz と Windows の「接続待ち…」だけで、止まっているのか分かりにくかった。
  String? get connectionNotice {
    switch (_connectionState) {
      case RaimConnectionState.connected:
        return null;
      case RaimConnectionState.offline:
        return 'つながらないよ。話しかけたら起こすね';
      case RaimConnectionState.connecting:
      case RaimConnectionState.disconnected:
        return _reconnectingShown ? 'つなぎ直しているよ…' : null;
    }
  }

  /// つなぎ直していて、入力欄にぐるぐるを出すか（2026-11-13）。
  /// 出す時期は [connectionNotice] の「つなぎ直しているよ…」と同じ
  bool get showsReconnectingSpinner =>
      (_connectionState == RaimConnectionState.connecting ||
          _connectionState == RaimConnectionState.disconnected) &&
      _reconnectingShown;

  /// 寝ているところを話しかけて起こしている途中か
  bool _waking = false;

  /// アプリに戻ったときのつなぎ直しで「発信中…」を出しているか（2026-11-13）
  bool _redialShown = false;
  DateTime? _redialShownAt;
  Timer? _redialHideTimer;

  /// 「発信中…」を出しておく最短の時間。つなぎ直しが一瞬で終わってもチカチカしないように
  static const Duration minRedialShown = Duration(seconds: 1);

  void _onRedialingChanged(bool redialing) {
    if (redialing) {
      _redialHideTimer?.cancel();
      _redialHideTimer = null;
      if (!_redialShown) {
        _redialShown = true;
        _redialShownAt = _clock();
        notifyListeners();
      }
      return;
    }
    if (!_redialShown) return;
    final shownFor = _clock().difference(_redialShownAt ?? _clock());
    final rest = minRedialShown - shownFor;
    if (rest <= Duration.zero) {
      _redialShown = false;
      notifyListeners();
      return;
    }
    _redialHideTimer?.cancel();
    _redialHideTimer = Timer(rest, () {
      _redialHideTimer = null;
      _redialShown = false;
      notifyListeners();
    });
  }

  /// おやすみ画面に何を出すか（2026-11-13）。
  ///
  /// つなぎ直しているだけのときは出さない（入力欄の一言とぐるぐるだけ）。
  /// 3回つなぎ直してもだめだった（offline）ら寝顔、寝ているときに話しかけたら「発信中…」。
  /// アプリに戻ってつなぎ直すとき（30秒以上裏にいた・切れていた）も「発信中…」。
  RaimSleepScreen get sleepScreen {
    // アプリに戻ってつなぎ直している間は、寝ていても「発信中…」
    if (_redialShown) return RaimSleepScreen.waking;
    if (_connectionState == RaimConnectionState.offline) {
      return RaimSleepScreen.sleeping;
    }
    if (_waking) return RaimSleepScreen.waking;
    return RaimSleepScreen.none;
  }

  /// 接続の状態が変わったときに、つなぎ直しの表示を出すか決める
  void _updateReconnectingNotice(
    RaimConnectionState previous,
    RaimConnectionState next,
  ) {
    if (next == RaimConnectionState.connected ||
        next == RaimConnectionState.offline) {
      _reconnectingTimer?.cancel();
      _reconnectingTimer = null;
      _reconnectingShown = false;
      _waking = false;
      return;
    }
    // 寝ているところを起こしている（話しかけた）ときは、待たずに出す
    if (previous == RaimConnectionState.offline) {
      _reconnectingTimer?.cancel();
      _reconnectingTimer = null;
      _reconnectingShown = true;
      _waking = true;
      return;
    }
    if (_reconnectingShown || (_reconnectingTimer?.isActive ?? false)) return;
    _reconnectingTimer = Timer(reconnectingNoticeDelay, () {
      _reconnectingTimer = null;
      if (_connectionState == RaimConnectionState.connected ||
          _connectionState == RaimConnectionState.offline) {
        return;
      }
      _reconnectingShown = true;
      notifyListeners();
    });
  }
  void _bindConnectionState() {
    // RaimServerService の場合のみ接続状態を購読
    //websocketだから変更箇所をリアルタイムで確認するため
    if (_llmService is RaimServerService) {
      final service = _llmService;
      _connectionState = service.state;
      service.redialing.addListener(_redialListener);
      _redialSource = service.redialing;
      _stateSubscription = service.stateStream.listen((newState) {
        final previous = _connectionState;
        final wasConnected = previous == RaimConnectionState.connected;
        _connectionState = newState;
        _updateReconnectingNotice(previous, newState);
        // つながらない間は、ライムを寝ている立ち絵にする
        _unityBridge.sendSleeping(newState == RaimConnectionState.offline);
        if (newState != RaimConnectionState.connected) {
          _audioAssembler.reset();
          unawaited(_audioQueue.reset());
          _bubbleSync.flush();
        }
        notifyListeners();

        // 接続できた時点で、前回の続きから始められるようにする。
        //
        // サーバー側は activeThreadId を覚えているので、何もしなくても
        // 会話自体は前のスレッドに続く。ただし画面は空のままなので、
        // ユーザーからは「忘れられた」ように見える。
        // そこで最後に使ったスレッドの履歴を読み込んで表示する。
        if (!wasConnected && newState == RaimConnectionState.connected) {
          unawaited(_restoreLastThreadAndGreet());
        }
      });
    }
  }
  //返答完了時の後片付け
  void _handleChatEnd(LLMResponse response) {
    if (_unityBridge case final PortraitMotionBridge bridge when _isUsingTool) {
      bridge.reportToolCompletion();
    }
    // 追加: 応答終了時に全ての待機状態を解除する
    _isThinking = false;
    _isUsingTool = false;

    // スレッド識別子を保持する。
    // 新規作成された場合もここで採番結果が分かるため、
    // 次回の送信でこれを送り返すと同じスレッドに追記される。
    if (response.threadId != null && response.threadId!.isNotEmpty) {
      if (_currentThreadId != response.threadId) {
        RaimLog.d('[ChatProvider] スレッド確定: ${response.threadId}');
      }
      _currentThreadId = response.threadId;
    }
    // tool_call では検索などの外部処理中であることが通知される
    // description があればそれを表示し、無ければデフォルト文を表示する
    if (_currentStreamingMessage != null) {
    _replaceStreamingMessage(
      _currentStreamingMessage!.copyWith(
        emotion: response.emotion,
        intensity: response.intensity,
        emotions: response.emotions,
        overallIntensity: response.overallIntensity,
      ),
    );
  }
    // Tool使用終了
    _isUsingTool = false;
    // Tool使用終了をUnityへ通知
    // currentStreamingMessage が null の場合でも必ず送信する
    _unityBridge.sendToolState(
      isUsingTool: false,
    );

    // chat_end で届いた最終感情をUnityへ反映する
    _unityBridge.sendEmotions(
      emotions: response.emotions,
      overallIntensity: response.overallIntensity,
    );

    // 追加: 吹き出しの消去タイマーを開始させる（Windows版のみ効く）
    // 残りの文を読み上げに合わせて出し切り、声が鳴り終わってから伝える
    _unityThinking = false;
    _bubbleSync.end(response.fullText);

    // ストリーミング中メッセージを終了扱いにする
    _currentStreamingMessage = null;
    // 返事のあとに、予定のカードを並べる
    _flushPlannerCards();
    // 検索中表示を消す
    _toolStatus = null;
    // AI返答待ち状態を解除する
    _isLoading = false;
    // 【追加】成功が確定した返答は、次の失敗で消さない。
    _pendingResponseMessages.clear();
    notifyListeners();
  }
  //調べていますを表示する処理
  void _handleToolCall(LLMResponse response) {
     // Tool使用開始時は「考え中」表示を終了する
    _isThinking = false;
    // Toolの説明文を画面に表示する
     RaimLog.d('[ChatProvider] Tool使用開始');
     // tool_call では検索などの外部処理中であることが通知される
    // description があればそれを表示し、無ければデフォルト文を表示する

    // Tool使用中にする
    _isUsingTool = true;

    _toolStatus = response.description ?? '調べています...';
      // UnityへTool使用開始を通知
    _unityBridge.sendToolState(
      isUsingTool: true,
      description: response.description,
    );
    _isLoading = true;
    notifyListeners();
  }
  /// 実行した client_action の ID（新しいものから最大 [_maxDoneActionIds] 件）
  final List<String> _doneActionIds = [];
  static const int _maxDoneActionIds = 100;

  /// ライムがアプリに頼んだ操作を流す。実行は ClientActionListener が行う。
  ///
  /// サーバーの再試行で同じ操作がもう一度届くことがある。以前はそのたびに
  /// 実行していたので、駅アラームが二重に始まり得た（R-05）。
  /// 同じ actionId は1回だけ流す。ID の無い古いサーバーの分はそのまま流す。
  void _handleClientAction(LLMResponse response) {
    final action = response.action;
    if (action.isEmpty) return;
    final actionId = response.actionId;
    if (actionId != null && actionId.isNotEmpty) {
      if (_doneActionIds.contains(actionId)) {
        RaimLog.d('[ChatProvider] 同じ操作がもう一度届いたので無視します: $action');
        return;
      }
      _doneActionIds.add(actionId);
      if (_doneActionIds.length > _maxDoneActionIds) {
        _doneActionIds.removeAt(0);
      }
    }
    RaimLog.i('[ChatProvider] ライムから頼まれた操作: $action');
    if (!_clientActions.isClosed) {
      _clientActions.add(
        ClientAction(action: action, params: response.actionParams),
      );
    }
    _collectPlannerCard(action, response.actionParams);
  }

  // ============================================================
  // 予定のカード
  // ============================================================
  // ライムが予定を入れたら「入れたよ（取り消す）」、話に出ただけの予定なら
  // 「予定に入れる？」をチャットに出す。返事の途中に届くので、返事を出し終えたら
  // （chat_end で）返事のあとに並べる。返事が失敗したら出さない。

  final List<PlannerCard> _pendingPlannerCards = [];

  /// カードを出しておく時間（Windows の入力欄の上に出すもの）
  static const Duration plannerCardLifetime = Duration(minutes: 10);

  void _collectPlannerCard(String action, Map<String, dynamic> params) {
    PlannerItem? itemOf(Object? raw) {
      if (raw is! Map) return null;
      final item = PlannerItem.fromJson(raw.map((k, v) => MapEntry(k.toString(), v)));
      return item.itemId.isEmpty ? null : item;
    }

    final addedEntryIds = (params['addedEntryIds'] is List)
        ? (params['addedEntryIds'] as List).whereType<String>().toList()
        : const <String>[];
    if (action == 'planner.added') {
      // リストを作ったときは、取り消すとリストごと消す（足した項目は渡さない）
      final item = itemOf(params['item']);
      if (item == null) return;
      _pendingPlannerCards.add(PlannerCard.added(item, at: _clock()));
    } else if (action == 'planner.updated' && addedEntryIds.isNotEmpty) {
      // リストに項目を足した（「取り消す」で足した項目だけ消す）
      final item = itemOf(params['item']);
      if (item == null || !item.isList) return;
      _pendingPlannerCards.add(PlannerCard.added(item, at: _clock(), addedEntryIds: addedEntryIds));
    } else if (action == 'planner.show') {
      // 「メモ何あったっけ？」: メモやリストのカード
      final raw = params['items'];
      if (raw is! List) return;
      final items = raw.map(itemOf).whereType<PlannerItem>().toList();
      if (items.isEmpty) return;
      _pendingPlannerCards.add(PlannerCard.show(items, at: _clock()));
    } else if (action == 'history.found') {
      // 「この前話したお店なんだっけ」: 見つけた会話を開くカード
      final talk = PastTalkRef.fromJson(params);
      if (talk == null) return;
      _pendingPlannerCards.add(PlannerCard.talk(talk, at: _clock()));
    } else if (action == 'planner.suggest') {
      final candidate = PlannerCandidate.fromJson(params['candidate']);
      if (candidate == null) return;
      _pendingPlannerCards.add(PlannerCard.suggest(candidate, at: _clock()));
    } else if (action == 'planner.deleted') {
      // 入れた予定をライムが消したら、その予定のカードはもう押せない
      final raw = params['item'];
      final itemId = raw is Map ? raw['itemId'] : null;
      if (itemId is String) _closeCardsForItem(itemId);
    }
  }

  void _flushPlannerCards() {
    if (_pendingPlannerCards.isEmpty) return;
    for (final card in _pendingPlannerCards) {
      _messages.add(Message(
        text: '',
        role: MessageRole.assistant,
        timestamp: card.createdAt,
        plannerCard: card,
      ));
    }
    _pendingPlannerCards.clear();
  }

  void _removePlannerCards() {
    _messages.removeWhere((m) => m.plannerCard != null);
  }

  void _closeCardsForItem(String itemId) {
    for (var i = 0; i < _messages.length; i++) {
      final card = _messages[i].plannerCard;
      if (card?.item?.itemId == itemId && card!.isActionable) {
        _messages[i] = _messages[i].copyWith(
          plannerCard: card.withState(PlannerCardState.undone),
        );
      }
    }
  }

  /// カードの状態を変える（取り消した・入れた・閉じた など）。変えたあとのカードを返す。
  /// 会話を切り替えるなどでカードが無くなっていたら null
  PlannerCard? updatePlannerCard(PlannerCard card, PlannerCardState state) {
    final index = _messages.indexWhere((m) => identical(m.plannerCard, card));
    if (index < 0) return null;
    final next = card.withState(state);
    _messages[index] = _messages[index].copyWith(plannerCard: next);
    notifyListeners();
    return next;
  }

  /// まだ押せる、いちばん新しいカード（Windows の入力欄の上に出す）。
  /// 古くなったもの・押し終わったものは出さない
  PlannerCard? get activePlannerCard {
    final now = _clock();
    for (final m in _messages.reversed) {
      final card = m.plannerCard;
      if (card == null) continue;
      if (now.difference(card.createdAt) > plannerCardLifetime) return null;
      if (card.state == PlannerCardState.dismissed) return null;
      return card;
    }
    return null;
  }

  // ============================================================
  // 予定を知らせる一言
  // ============================================================

  /// つながる前に頼まれた、予定の一言（通知を押して起動したとき）
  ({String itemId, String slot})? _pendingReminder;

  /// 予定を知らせる時刻に、ライムからその予定の一言を話してもらう。話せたら true。
  ///
  /// Windows で時刻が来たときと、予定の通知を押して開いたときに呼ぶ。
  /// 通知を押したとき（[live] が false）は、まだつながっていなければ、つながったときに話す
  /// （そのときの話しかけの代わりにする）。Windows で時刻が来たとき（[live] が true）は待たない
  /// （話せなければ通知を出すので、あとから古い知らせを話さない）。
  /// 同じ知らせをもう話していたときに、サーバーが返すエラーコード
  static const reminderAlreadySpokenCode = 'REMINDER_ALREADY_SPOKEN';

  /// 黙って捨てたエラーのコード（speakReminder が「もう話していた」を見分けるのに使う）
  String? _lastQuietErrorCode;

  Future<bool> speakReminder(String itemId, String slot, {bool live = false}) async {
    final Object service = _llmService;
    if (service is! ReminderService) return false;
    if (_connectionState != RaimConnectionState.connected) {
      if (!live) _pendingReminder = (itemId: itemId, slot: slot);
      return false;
    }
    if (_isLoading) return false;
    // 予定の一言を話したら、アプリを開いたときの話しかけはしない
    _greetedGeneration = _accountGeneration;
    _lastQuietErrorCode = null;
    final spoke = await _speakFirst(
      () => service.sendReminder(
        itemId: itemId,
        slot: slot,
        threadId: _currentThreadId,
      ),
    );
    // ほかの端末などで、この知らせはもう話していた（2026-11-13）。
    // 話したのと同じ扱いにして、Windows で通知を出し直さない
    if (!spoke && _lastQuietErrorCode == reminderAlreadySpokenCode) {
      RaimLog.d('[ChatProvider] この知らせはもう話していました: $slot');
      return true;
    }
    return spoke;
  }

  //音声Base64を再生キューに入れる処理
  void _handleAudioChunk(LLMResponse response) {
     // audio が空の場合は再生できないため、何もせず終了する
    if (response.audioBase64 == null || response.audioBase64!.isEmpty) {
      RaimLog.d('[ChatProvider] audio_chunk 受信: audio が空です');
      return;
    }

    // 音声データは長いので、ログには中身ではなく長さだけ出す
    RaimLog.d(
      '[ChatProvider] audio_chunk を再生キューに追加: '
      'chunkId=${response.chunkId}, '
      'format=${response.format ?? 'wav'}, '
      'audioLength=${response.audioBase64!.length}',
    );

    _audioAssembler.add(
      AudioChunkPart(
        chunkId: response.chunkId,
        audioBase64: response.audioBase64!,
        format: response.format ?? 'wav',
        partIndex: response.partIndex,
        partCount: response.partCount,
        isLast: response.isLast,
        isFirst: response.isFirst,
      ),
    );
  }

// ============================================================
// 旧形式 chat 処理
// ============================================================
// v2.2以前の "chat" 形式が来た場合の互換処理。
// 古いサーバー応答でも動くように残しておく。
  void _handleLegacyChat(LLMResponse response) {
    _messages.add(Message(
      text: response.text,
      role: MessageRole.assistant,
      timestamp: DateTime.now(),
      emotion: response.emotion,
      intensity: response.intensity,
      emotions: response.emotions,
      overallIntensity: response.overallIntensity,
    ));

    _unityBridge.sendEmotions(
      emotions: response.emotions,
      overallIntensity: response.overallIntensity,
    );

    notifyListeners();
  }

  // ============================================================
  // bubble_break 処理
  // ============================================================
  // サーバーから「ここで吹き出しを分ける」という通知が来たときの処理。
  // 現在追記中のAIメッセージを終了扱いにして、
  // 次の text_chunk が来たら新しい吹き出しを作らせる。

  void _handleBubbleBreak(LLMResponse response) {
    RaimLog.d('[ChatProvider] bubble_break 受信: 次の text_chunk は新規吹き出しにする');
    // 現在のストリーミング吹き出しを区切る
    _currentStreamingMessage = null;
    // 吹き出しの区切りも、前の文を出し終えてから入れる
    _bubbleSync.addBreak();
    // notifyListeners は不要（UI 変化なし）
  }
  //分割された文章を吹き出しに追加していく処理
  void _handleTextChunk(LLMResponse response) {
  // 本来の is_filler 判定
  // 追加: 確認用に「調べ」を含む文も filler 扱いにする
  /*final isTestFiller =
      response.isFiller || response.text.contains('調べ');

  if (isTestFiller) {
    RaimLog.d('[ChatProvider] filler扱いなのでUIに表示しません '
        '${RaimLog.size(response.text)}');
    return;
  }*/
  // is_filler=true の text_chunk は待機用メッセージ
  // 例: 「少し待って？」など。チャット欄には表示しない
  if (response.isFiller) {
    RaimLog.d('[ChatProvider] filler text_chunk はUIに表示しません '
        '${RaimLog.size(response.text)}');
    return;
  }
  // 追加: 通常の本文が届いたら「考え中」表示を終了する
_isThinking = false;
// 追加: 本文が届いたためTool使用状態も終了する
_isUsingTool = false;
// 追加: 検索中の表示を終了する
_toolStatus = null;

  // tool_call の結果本文が届き始めたら、検索中表示を消す。
  // chat_end を待つと、答えが表示された後も
  // 「Tokyoの天気を調べています」が残ることがあるため。
  if (_toolStatus != null) {
    _toolStatus = null;
  }

  // まだAIの吹き出しが作られていない場合は、
  // 最初の text_chunk で新しいAIメッセージを作る
  if (_currentStreamingMessage == null) {
    _currentStreamingMessage = Message(
      role: MessageRole.assistant,
      text: response.text,
      timestamp: DateTime.now(),
      emotion: response.emotion,
      intensity: response.intensity,
      emotions: response.emotions,
      overallIntensity: response.overallIntensity,
    );
    // 作成したAIメッセージを会話履歴に追加する
    _messages.add(_currentStreamingMessage!);
    // 【追加】分割前の吹き出しも、今回の返答として記録する。
    _pendingResponseMessages.add(_currentStreamingMessage!);
  // すでにAIの吹き出しがある場合は、
  // 後続の text_chunk を既存の文章の後ろに追加する
  } else {
    _replaceStreamingMessage(
      _currentStreamingMessage!.copyWith(
        text: _currentStreamingMessage!.text + response.text,
      ),
    );
  }
  _unityThinking = false;
  // 吹き出しへは、同じ chunk_id の声が鳴り始めたときに出す
  _bubbleSync.addText(response.chunkId, response.text);
  notifyListeners();
}
  // ============================================================
  // error 処理
  // ============================================================
  // サーバーから error が届いた場合、エラーメッセージをチャット欄に表示する。
  // 途中のストリーミング状態や検索中表示もここで解除する。
  // 【変更】サーバーのエラーを、共通の失敗処理へ渡す。
  static const _sendErrorText = 'うまく届かなかったみたい…。';

  void _handleError(LLMResponse response, _SendAttempt? attempt) {
    if (response.raw['code'] == 'THREAD_DELETED') {
      _handleThreadDeleted(attempt);
      return;
    }
    final code = response.raw['code'];
    final safeCode = code is String && RegExp(r'^[A-Z][A-Z0-9_]{0,47}$').hasMatch(code)
        ? code
        : 'unknown';
    RaimLog.e(
      '[ChatProvider] サーバー応答エラー code=$safeCode '
      '詳細=${RaimLog.redact(response.text)}',
    );
    _failCurrentResponse(_sendErrorText, attempt: attempt);
  }

  /// 送った会話がサーバーで消されていた（別の端末で消した など）。
  ///
  /// サーバーは消したスレッドを作り直さずに THREAD_DELETED を返す（R-02）。
  /// 以前はその ID で作り直されて、消した会話が復活していた。
  /// 画面の発言は残したまま新しい会話の ID に切り替え、送り直してもらう。
  /// （startNewThread だと、今送った発言まで画面から消えてしまう）
  void _handleThreadDeleted(_SendAttempt? attempt) {
    final deletedId = _currentThreadId;
    _threads = _threads.where((t) => t.threadId != deletedId).toList();
    _currentThreadId = _generateThreadId();
    _historyCursor = null;
    _hasMoreHistory = false;
    RaimLog.d('[ChatProvider] 会話が消されていたので、新しい会話にしました');
    _failCurrentResponse(
      'この会話は消されていたので、新しい会話にしました。もう一度送ってください。',
      attempt: attempt,
    );
  }

  // 【追加】今回の途中の返答を取り消し、エラーだけを残す。
  /// 今回の返答を、エラーを出さずに取り消す（話しかけに失敗したとき）。
  void _discardCurrentResponse() {
    _bubbleSync.reset();
    stopSpeaking();
    // Windows の吹き出しを閉じる。以前は文を捨てるだけで終わりを送っておらず、
    // 途中まで出た話しかけの吹き出しが消えずに残っていた
    _unityThinking = false;
    _unityBridge.sendChatEnd();
    _messages.removeWhere(_pendingResponseMessages.contains);
    _pendingResponseMessages.clear();
    _pendingPlannerCards.clear();
    _currentStreamingMessage = null;
    _isThinking = false;
    _isUsingTool = false;
    _toolStatus = null;
    _unityBridge.sendToolState(isUsingTool: false);
    notifyListeners();
  }

  void _failCurrentResponse(String message, {_SendAttempt? attempt}) {
    // 出していない文は捨てる（吹き出しはエラーに置き換えるため）。
    // stopSpeaking より先に捨てないと、止めた拍子に全部出てしまう
    _bubbleSync.reset();
    // 再生中・待機中の音声を止め、後から届く音声も鳴らさない。
    stopSpeaking();

    // 今回の返答だけを削除する。過去の返答やユーザーの発言は残す。
    _messages.removeWhere(_pendingResponseMessages.contains);
    _pendingResponseMessages.clear();
    _pendingPlannerCards.clear();

    _currentStreamingMessage = null;
    _isThinking = false;
    _isUsingTool = false;
    _toolStatus = null;
    _unityThinking = false;

    // Unityの処理中表示も終了し、吹き出しをエラーへ置き換える。
    _unityBridge.sendToolState(isUsingTool: false);
    _unityBridge.sendError(message: message);

    _addLocalError(message, attempt: attempt);
  }
 //最初に届く感情情報をUnityへ送る処理
 void _handleMetadata(LLMResponse response) {
  // 追加: metadata受信時に「考え中」表示を開始する
  _isThinking = true;
  // metadata受信時点では、まだToolは使用していない
  _isUsingTool = false;
  // 前回のTool表示が残らないようにリセットする
  _toolStatus = null;
  // metadata では本文はまだ来ていないため、チャット欄には何も追加しない
  // 先に届いた emotions / overallIntensity を Unity に送って表情へ反映する
    _unityBridge.sendEmotions(
      emotions: response.emotions,
      overallIntensity: response.overallIntensity,
    );
    // Windows ではライムの吹き出しに考え中の点を出す
    _unityThinking = true;
    _unityBridge.sendThinking();

    // 前回の検索中表示が残らないように消す
    _toolStatus = null;
    // 画面側へ状態変更を通知する
    notifyListeners();
  }
  // ============================================================
  // Hot Reload 時のリセット処理
  // ============================================================
  // flutter run 中に r を押して Hot Reload したとき、
  // 通常は Provider の状態が残る。
  // 開発中は吹き出しを空にしたいため、ここで会話履歴などを初期化する。

  // ==========================================================================
  // 会話スレッドの操作
  // ==========================================================================

  /// スレッド一覧を読み込む
  ///
  /// 「新しい会話」ボタンを押したときに呼ぶ。
  /// 失敗しても例外は投げず、一覧を空のままにする（会話は続けられる）。
  Future<void> loadThreads() async {
    final service = _llmService;
    if (service is! RaimServerService) {
      RaimLog.d('[ChatProvider] スレッド一覧は RaimServerService でのみ利用できます');
      return;
    }
    // 【追加】一覧を読み始めた時点のユーザーの世代を覚える。
    final generation = _accountGeneration;

    _isLoadingThreads = true;
    _threadError = null;
    notifyListeners();

    try {
      // 【変更】取得結果を、すぐフィールドへ代入しない。
      final threads = await service.fetchThreadList();
      // 【追加】待っている間にログアウトされていたら捨てる。
      if (generation != _accountGeneration) return;
      _threads = threads;
      RaimLog.d('[ChatProvider] スレッド一覧: ${_threads.length}件');
    } catch (e) {
      // 【追加】前のユーザーの通信失敗も、新しい画面には出さない。
      if (generation != _accountGeneration) return;
      RaimLog.d('[ChatProvider] スレッド一覧の取得に失敗: $e');
      _threads = [];
      _threadError = '会話一覧を読み込めませんでした';
    } finally {
      // 【変更】現在のユーザーの処理だけが、読み込み表示を変更できる。
      // 古い通信の終了で、新しい通信の読み込み表示を消さないため。
      if (generation == _accountGeneration) {
        _isLoadingThreads = false;
        notifyListeners();
      }
    }
  }

  /// 過去のスレッドを開く
  ///
  /// 画面のメッセージを、そのスレッドの履歴で置き換える。
  /// サーバーは直近50件しか返さないため、それより古いやり取りは表示されない
  /// （ライム側の文脈としては引き継がれている）。
  Future<void> switchThread(String threadId) async {
    final service = _llmService;
    if (service is! RaimServerService) return;
    if (threadId.isEmpty || threadId == _currentThreadId) return;

    // 返事の途中で別の会話に切り替えたとき、古い返事の吹き出しを残さない
    _closeUnityBubble();
    final generation = ++_conversationGeneration;
    _switchingConversationGeneration = generation;
    _isLoading = false;
    _isThinking = false;
    _isUsingTool = false;
    _toolStatus = null;

    // 【追加】前の会話の履歴取得状態を引き継がない。
    _isLoadingOlder = false;

    // 【追加】前の会話の返答を、取り消し対象から外す。
    _pendingResponseMessages.clear();

    _audioAssembler.reset();
    _bubbleSync.reset();

    _isLoadingThreads = true;
    _threadError = null;
    notifyListeners();

    try {
      await _audioQueue.reset();
      if (generation != _conversationGeneration) return;
      final history = await service.fetchThreadHistory(threadId);

      if (generation != _conversationGeneration) return;

      _currentThreadId = threadId;
      _clearRetryRequest();
      _messages.clear();
      _currentStreamingMessage = null;
      // 前の会話のカードで送った先は、開き直したら目立たせない
      _focusAt = null;
      _hasMoreHistory = history?.hasMore ?? false;
      _historyCursor = _hasMoreHistory ? history?.startIndex : null;

      if (history != null) {
        _messages.addAll(history.messages.map(_toMessage));
        RaimLog.d(
          '[ChatProvider] スレッド切替: $threadId '
          '(${history.messages.length}/${history.totalMessages}件, '
          'hasMore=${history.hasMore})',
        );
      }
    } catch (e) {
      RaimLog.d('[ChatProvider] スレッド切替に失敗: $e');
      if (generation == _conversationGeneration) {
        _threadError = '会話を開けませんでした';
      }
    } finally {
      if (generation == _conversationGeneration) {
        _switchingConversationGeneration = null;
        _isLoadingThreads = false;
        notifyListeners();
      }
    }
  }

  // ==========================================================================
  // 前の会話を開く（「この前話したお店なんだっけ」のカード）
  // ==========================================================================

  int _focusSerial = 0;
  DateTime? _focusAt;

  /// 送り先の発言が変わるたびに増える（画面はこれを見てスクロールする）
  int get focusSerial => _focusSerial;

  /// 送り先の発言の時刻（目立たせる）
  DateTime? get focusAt => _focusAt;

  /// 送り先の発言の位置。見つからなければ null
  int? get focusIndex {
    final at = _focusAt;
    if (at == null) return null;
    final index = _messages.indexWhere((m) => m.plannerCard == null && _sameMoment(m.timestamp, at));
    return index < 0 ? null : index;
  }

  static bool _sameMoment(DateTime a, DateTime b) => a.difference(b).inMilliseconds.abs() <= 1000;

  bool _hasMessageAt(DateTime at) =>
      _messages.any((m) => m.plannerCard == null && _sameMoment(m.timestamp, at));

  /// 前の会話を開いて、その発言まで送る。開けて発言も見つかったら true。
  ///
  /// サーバーは新しい方から少しずつしか返さないので、見つかるまで古い方を読み足す（上限あり）。
  Future<bool> openPastTalk(PastTalkRef talk) async {
    final target = DateTime.tryParse(talk.at);
    if (target == null) return false;
    if (talk.threadId != _currentThreadId) {
      await switchThread(talk.threadId);
      if (_currentThreadId != talk.threadId) return false;
    }
    for (var i = 0; i < 10 && !_hasMessageAt(target) && _hasMoreHistory; i++) {
      final before = _messages.length;
      await loadOlderMessages();
      if (_messages.length == before) break;
    }
    if (!_hasMessageAt(target)) {
      RaimLog.d('[ChatProvider] 前の会話は開けたが、その発言が見つかりませんでした');
      return false;
    }
    _focusAt = target;
    _focusSerial++;
    notifyListeners();
    return true;
  }

  /// スレッドを削除する
  ///
  /// 削除したのが今開いているスレッドだった場合は、
  /// 画面をクリアして新しい会話に切り替える
  /// （消したスレッドを開いたままにしておくと、次の発話が
  ///  存在しない threadId へ送られて復活してしまうため）。
  Future<void> deleteThread(String threadId) async {
    final service = _llmService;
    if (service is! RaimServerService) return;
    if (threadId.isEmpty) return;

    // 【追加】削除を始めたユーザーの世代を記録する。
    final generation = _accountGeneration;

    _isLoadingThreads = true;
    _threadError = null;
    notifyListeners();

    try {
      await service.deleteThread(threadId);

      // 【追加】ログアウト済みなら、新しいユーザーの一覧に触らない。
      if (generation != _accountGeneration) return;

      _threads = _threads.where((t) => t.threadId != threadId).toList();

      if (_currentThreadId == threadId) {
        startNewThread();
      }

      RaimLog.d('[ChatProvider] スレッド削除: $threadId');
    } catch (e) {
      if (generation != _accountGeneration) return;
      RaimLog.d('[ChatProvider] スレッド削除に失敗: $e');
      _threadError = '会話を削除できませんでした';
    } finally {
      if (generation == _accountGeneration) {
        _isLoadingThreads = false;
        notifyListeners();
      }
    }
  }

  /// 起動直後に、最後に話していたスレッドを開く
  ///
  /// 一覧は更新が新しい順なので、先頭が直近のスレッドになる。
  /// すでにスレッドを開いている場合や、会話中の場合は何もしない。
  Future<void> _restoreLastThread() async {
    if (_currentThreadId != null) return;
    if (_messages.isNotEmpty) return;
    if (_isLoading) return;

    // 【追加】一覧待ちの間にユーザーが変わったか確認する。
    final generation = _accountGeneration;

    try {
      await loadThreads();
      if (generation != _accountGeneration) return;

      if (_threads.isEmpty) return;
      if (_currentThreadId != null || _messages.isNotEmpty) return;

      final threadId = _threads.first.threadId;
      await switchThread(threadId);
      if (generation != _accountGeneration) return;
      // 【変更】待機後に一覧を参照し直さず、取得済みのIDを使う。
      RaimLog.d('[ChatProvider] 前回の会話を復元: $threadId');
    } catch (e) {
      // 復元に失敗しても新規会話として続けられるので、黙って諦める
      RaimLog.d('[ChatProvider] 前回の会話を復元できませんでした: $e');
    }
  }

  /// 前回の会話を開いてから、ライムに話しかけてもらう。
  ///
  /// 話しかけは開いた会話に入るので、先に会話を開いておく。
  Future<void> _restoreLastThreadAndGreet() async {
    final generation = _accountGeneration;
    await _restoreLastThread();
    if (generation != _accountGeneration) return;
    // 予定の通知を押して開いたなら、話しかけの代わりにその予定の一言を話す
    final reminder = _pendingReminder;
    if (reminder != null) {
      _pendingReminder = null;
      await speakReminder(reminder.itemId, reminder.slot);
      return;
    }
    await greetOnLaunch();
  }

  /// アプリを開いたときに、ライムから一言話しかけてもらう。
  ///
  /// 以前はライムから話すことが無く、利用者が話しかけるまで黙っていた。
  /// 同じログインの間は1回だけ。設定で切っているとき、返事の途中のとき、
  /// 対応していないサービスのときは何もしない。
  /// 前回の会話から [greetAlwaysAfter] 以上空いていたら（初めてのときも）必ず話しかけ、
  /// それ以外は [greetChance] の確率で話しかける（[_shouldGreet]）。
  /// 利用者の吹き出しは出さず、ライムの返事だけを出す（サーバーも返事だけを残す）。
  Future<void> greetOnLaunch() async {
    // LLMService と GreetingService は別の型なので、Object で受けてから確かめる
    final Object service = _llmService;
    if (service is! GreetingService) return;
    if (!_greetOnLaunchEnabled()) return;
    if (_greetedGeneration == _accountGeneration) return;
    // 自分から先に話している（返事の途中）なら、そのログインの間はもう話しかけない（2026-11-13）。
    // 以前は話しかけ済みにせずに戻っていたので、返事が遅くてつなぎ直したときに、
    // 会話の途中で話しかけていた（開いてすぐ「1分のタイマーかけて」と送ったとき）
    if (_isLoading) {
      _greetedGeneration = _accountGeneration;
      return;
    }
    // くじを外れたときも引き直さない（つなぎ直すたびに引くと、結局話しかけてしまう）
    _greetedGeneration = _accountGeneration;
    // その日はじめてで今日の予定があれば、くじを引かずに朝のまとめ
    if (service is BriefService && await _wantsBrief()) {
      final brief = service as BriefService;
      final ended = await _speakFirst(() => brief.sendBrief(threadId: _currentThreadId));
      if (ended) await _rememberBrief();
      return;
    }
    if (!_shouldGreet()) {
      RaimLog.d('[ChatProvider] 今回は話しかけない');
      return;
    }

    await _speakFirst(() => service.sendGreeting(threadId: _currentThreadId));
  }

  // ============================================================
  // 朝のまとめ
  // ============================================================
  // その日はじめて開いたとき、今日これからの予定があれば、くじを引かずに
  // 話しかけを「今日の予定のまとめ」にする（安藤さんと決めた）。
  // 「その日はじめて」は端末ごとに覚えておく。予定はサーバーが読み直すので、
  // 端末の控えが古くても、予定が無ければ普段の話しかけになる。

  /// 今日これからの予定があるか（main.dart で PlannerController につなぐ）
  bool Function() hasPlansToday;

  static const String _lastBriefKey = 'planner.lastBriefDay';

  /// 日本時間の今日「YYYY-MM-DD」
  String _todayJst() {
    final jst = _clock().toUtc().add(const Duration(hours: 9));
    String two(int n) => n.toString().padLeft(2, '0');
    return '${jst.year}-${two(jst.month)}-${two(jst.day)}';
  }

  /// 今日まだまとめていなくて、今日これからの予定があるか
  Future<bool> _wantsBrief() async {
    try {
      if (!hasPlansToday()) return false;
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(_lastBriefKey) != _todayJst();
    } catch (_) {
      return false;
    }
  }

  Future<void> _rememberBrief() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_lastBriefKey, _todayJst());
    } catch (_) {
      // 覚えられなくても、次に開いたときにもう一度まとめるだけ
    }
  }

  /// ライムから先に話す（話しかけ・予定の一言）。最後まで受け取れたら true。
  Future<bool> _speakFirst(Stream<LLMResponse> Function() send) async {
    if (_isSwitchingThread) return false;
    final generation = _conversationGeneration;
    _prepareForReply();
    _isLoading = true;
    notifyListeners();
    var ended = false;
    try {
      ended = await _receiveReply(
        send(),
        generation,
        // 古いサーバーは話しかけを知らず、本文が無いので入力不正で断る。
        // 利用者は何も頼んでいないので、そのときもエラーは出さない
        quietErrors: true,
      );
      // 話しかけに失敗しても、利用者は何も頼んでいないのでエラーの吹き出しは出さない。
      // 途中まで出た文だけ消す
      if (generation == _conversationGeneration && !ended) {
        _discardCurrentResponse();
      }
    } catch (e) {
      RaimLog.d('[ChatProvider] 話しかけに失敗: $e');
      ended = false;
      if (generation == _conversationGeneration) _discardCurrentResponse();
    } finally {
      if (generation == _conversationGeneration) {
        _endUnityThinking();
        _isLoading = false;
        notifyListeners();
      }
    }
    return ended;
  }

  /// 話しかけるか。開いている会話の最後のメッセージから、どれだけ空いたかで決める。
  ///
  /// 起動時は一番新しい会話を開くので、その最後が前回話したとき。
  /// 会話が無ければ初めてなので話しかける。
  bool _shouldGreet() {
    if (_messages.isEmpty) return true;
    final gap = _clock().difference(_messages.last.timestamp);
    if (gap >= greetAlwaysAfter) return true;
    return _greetDice() < greetChance;
  }

  /// さらに古いメッセージを読み込む
  ///
  /// 画面を上へスクロールしきったときに呼ぶ。
  /// 取得したぶんはメッセージ一覧の先頭へ差し込む。
  Future<void> loadOlderMessages() async {
    final service = _llmService;
    if (service is! RaimServerService) return;

    final threadId = _currentThreadId;
    final cursor = _historyCursor;

    // 遡る先が無い、または読み込み中なら何もしない
    if (threadId == null || cursor == null || cursor <= 0) return;
    if (_isLoadingOlder) return;
    // 【追加】会話切り替え中には、前の会話の履歴を取得しない。
    if (_isLoadingThreads) return;

    // 【追加】会話IDと、その会話を開いた世代を記録する。
    final generation = _conversationGeneration;
    bool isCurrentConversation() =>
        generation == _conversationGeneration &&
        threadId == _currentThreadId;

    _isLoadingOlder = true;
    notifyListeners();

    try {
      final history = await service.fetchThreadHistory(
        threadId,
        beforeIndex: cursor,
      );

      // 【追加】会話が変わっていたら、成功した結果でも捨てる。
      if (!isCurrentConversation()) return;

      if (history != null && history.messages.isNotEmpty) {
        final older = history.messages.map(_toMessage).toList();

        // 古い方を先頭へ差し込む
        _messages.insertAll(0, older);

        _historyCursor = history.hasMore ? history.startIndex : null;
        _hasMoreHistory = history.hasMore;

        RaimLog.d(
          '[ChatProvider] 過去メッセージを追加: ${older.length}件 '
          '(startIndex=${history.startIndex}, hasMore=${history.hasMore})',
        );
      } else {
        _historyCursor = null;
        _hasMoreHistory = false;
      }
    } catch (e) {
      RaimLog.d('[ChatProvider] 過去メッセージの取得に失敗: $e');
    } finally {
      // 【変更】古い会話の処理で、新しい会話の読み込み表示を消さない。
      if (isCurrentConversation()) {
        _isLoadingOlder = false;
        notifyListeners();
      }
    }
  }

  /// 履歴のメッセージを画面用の Message へ変換する
  Message _toMessage(ThreadMessage m) {
    final dominantEmotion = (m.emotions != null && m.emotions!.isNotEmpty)
        ? m.emotions!.entries
            .reduce((a, b) => a.value >= b.value ? a : b)
            .key
        : 'neutral';

    return Message(
      text: m.displayText,
      role: m.isUser ? MessageRole.user : MessageRole.assistant,
      timestamp: DateTime.tryParse(m.createdAt) ?? DateTime.now(),
      emotion: m.isUser ? null : dominantEmotion,
      emotions: m.emotions ?? const {'neutral': 1.0},
    );
  }

  /// 新しい会話を始める
  ///
  /// クライアント側で識別子を採番して送る。サーバーは未知の threadId を
  /// 受け取るとその ID でスレッドを新規作成するため、専用の API は要らない。
  void startNewThread() {
    // 返事の途中で新しい会話にしたとき、古い返事の吹き出しを残さない
    _closeUnityBubble();
    _conversationGeneration++;
    // 【追加】前の会話の履歴読み込み状態を解除する。
    _isLoadingOlder = false;
    // 【追加】前の返答の取り消し対象を捨てる。
    _pendingResponseMessages.clear();
    _audioAssembler.reset();
    _bubbleSync.reset();
    unawaited(_audioQueue.reset());
    _currentThreadId = _generateThreadId();
    _historyCursor = null;
    _hasMoreHistory = false;
    _clearRetryRequest();
    _messages.clear();
    _currentStreamingMessage = null;
    _isLoading = false;
    _isThinking = false;
    _isUsingTool = false;
    _toolStatus = null;

    RaimLog.d('[ChatProvider] 新しい会話: $_currentThreadId');
    notifyListeners();
  }

  // 【追加】ログアウト時に、前のユーザーのチャット状態を破棄する。
  void resetForSignOut() {
    // 実行中の一覧取得や返答を、古い世代の処理にする。
    // 後から結果が届いても、画面に反映させないため。
    _accountGeneration++;
    _conversationGeneration++;

    // Unityの吹き出し（考え中の点・返事の途中の文）を閉じ、再生中・待機中の音声を止める。
    // 先に残りの文を捨てておかないと、stopSpeaking で全部出てしまう
    _closeUnityBubble();
    stopSpeaking();

    // 会話本文・会話ID・会話一覧を消す。
    _clearRetryRequest();
    _messages.clear();
    _pendingPlannerCards.clear();
    _pendingReminder = null;
    _currentThreadId = null;
    _threads = [];

    // 古い履歴を追加取得するための情報を消す。
    _historyCursor = null;
    _hasMoreHistory = false;
    _isLoadingOlder = false;

    // 一覧取得中の表示と、前のユーザーのエラーを消す。
    _isLoadingThreads = false;
    _threadError = null;

    // 返答中・考え中・ツール使用中の表示を解除する。
    _currentStreamingMessage = null;
    _isLoading = false;
    _isThinking = false;
    _isUsingTool = false;
    _toolStatus = null;

    // ユーザーごとの状態を初期値に戻す。
    _persona.value = 'bright';
    _unityBridge.sendToolState(isUsingTool: false);

    // 状態を変更したことを画面に知らせる。
    notifyListeners();
  }

  // 修正: 展示専用リセットを削除し、通常のログアウト処理は保持する。

  /// スレッド識別子を作る
  ///
  /// サーバー側は未知の threadId を受け取るとその ID でスレッドを作るため、
  /// クライアントが採番してよい。
  String _generateThreadId() => 'thread-${const Uuid().v4()}';
  @override
  void reassemble() {
    _conversationGeneration++;
    _audioAssembler.reset();
    _bubbleSync.reset();
    _clearRetryRequest();
    _messages.clear();
    _currentStreamingMessage = null;
    _toolStatus = null;
    _isLoading = false;
    // 追加: Hot Reload時に状態をリセットする
    _isThinking = false;
    _isUsingTool = false;

    // 再生中・待機中の音声も止める
    unawaited(_audioQueue.reset());

    notifyListeners();
  }

  //メモリ圧迫の対策
  @override
  void dispose() {
    _conversationGeneration++;
    _clearRetryRequest();
    _stateSubscription?.cancel();
    try {
      _redialSource?.removeListener(_redialListener);
    } catch (_) {
      // サービスが先に片付いていたら、もう外す必要はない
    }
    _redialSource = null;
    _redialHideTimer?.cancel();
    _reconnectingTimer?.cancel();
    _pushSubscription?.cancel();
    unawaited(_clientActions.close());
    _audioAssembler.dispose();
    _bubbleSync.dispose();
    _persona.dispose();
    // ChatProvider が破棄されるとき、音声プレイヤーも破棄する
    unawaited(_audioQueue.dispose());
    super.dispose();
  }
// 画像付き送信ではS3参照形式のPendingImageを受け取る。
  /// ストリーミング中のメッセージを差し替える。
  ///
  /// 以前は `_messages[_messages.length - 1]` と末尾決め打ちだったため、
  /// スレッド切替で _messages が空になった直後にチャンクが届くと
  /// index -1 で RangeError になり、末尾が別のメッセージに入れ替わって
  /// いる場合は無関係な発言を上書きしていた。
  /// 同一インスタンスを探して置き換え、見つからなければ何もしない。
  void _replaceStreamingMessage(Message updated) {
    final current = _currentStreamingMessage;
    if (current == null) return;

    final index = _messages.lastIndexWhere((m) => identical(m, current));
    if (index < 0) {
      // 画面が切り替わるなどで対象が消えている。積み直さずに諦める。
      _currentStreamingMessage = null;
      return;
    }

    // 【追加】取り消し対象も、新しいMessageへ入れ替える。
    if (_pendingResponseMessages.remove(current)) {
      _pendingResponseMessages.add(updated);
    }

    _messages[index] = updated;
    _currentStreamingMessage = updated;
  }

  /// Mantleの画像込みリクエスト上限を超えないためのクライアント側目安。
  /// S3/Core側の正本となる上限は10MiBだが、CoreでBase64化するため
  /// クライアントでは安全側に2MiBを適用する。
  static const int maxTotalImageBytes = 2 * 1024 * 1024;

  bool canRetry(Message error) =>
      !isLoading && identical(error, _retryRequest?.error);

  Future<void> retryMessage(Message error) async {
    if (!canRetry(error)) return;
    final attempt = _retryRequest!.attempt;
    _retryRequest = null;
    _messages
      ..remove(error)
      ..remove(attempt.userMessage);
    await sendUserMessage(
      attempt.userMessage.text,
      pendingImages: attempt.images,
      filePaths: attempt.userMessage.selectedImagePaths,
    );
  }

  void _clearRetryRequest({bool keepError = false}) {
    final retry = _retryRequest;
    _retryRequest = null;
    if (retry == null) return;
    if (keepError) {
      final index = _messages.indexOf(retry.error);
      if (index >= 0) _messages[index] = retry.error.copyWith(canRetry: false);
    }
    final images = retry.attempt.images;
    if (images.isNotEmpty) {
      unawaited(_imageService.cleanupPendingImages(images));
    }
  }

  Future<void> sendUserMessage(
    String text, {
    List<PendingImage>? pendingImages,
    List<String>? filePaths,
  }) async {
    // 応答の生成中は新しい送信を受け付けない。
    // 受け付けると2つの応答が同じ吹き出しに混ざり、
    // 片方の chat_end でもう片方が打ち切られる。
    if (isLoading) {
      RaimLog.d('[ChatProvider] 応答生成中のため送信を無視しました');
      return;
    }

    final generation = _conversationGeneration;
    final requestThreadId = _currentThreadId;
    _clearRetryRequest(keepError: true);

    // 新しい送信を始める前に、途中メッセージと検索中表示をリセットする。
    //
    // 音声は即座に切らない。文の途中でブツッと切れると会話として不自然なので、
    // 今喋っている1文だけ言い切らせて、待機中のぶんを捨てる。
    // 生成に数秒かかるため、その1文は新しい音声が届く前に鳴り終わる。
    // 万一残っていてもキューは直列なので、重ならず後ろに並ぶだけ。
    _prepareForReply();
    // 前の返事に付いていた予定のカードは、次に送ったら消す（2026-11-13）。
    // カードは会話の記録には残さない
    _removePlannerCards();
    // ─── 履歴への追加処理を追加 ───
    final userMessage = Message(
      text: text,
      role: MessageRole.user,
      timestamp: DateTime.now(),
      selectedImagePaths:
          filePaths == null ? null : List<String>.unmodifiable(filePaths),
    );
    final imagesToUpload = List<PendingImage>.unmodifiable(
      pendingImages ?? const [],
    );
    final attempt = _SendAttempt(userMessage, imagesToUpload);
    _messages.add(userMessage);
    final sendSerial = ++_userSendSerial;
    bool isCurrentSend() => generation == _conversationGeneration &&
        sendSerial == _userSendSerial;
    // ────────────────────────────

    // 修正: アップロード前に共通上限で拒否し、設定と同じ枚数を通知する。
    if (imagesToUpload.length > RaimConfig.maxImageCount) {
      _addLocalError('画像は${RaimConfig.maxImageCount}枚まで添付できます。');
      unawaited(_imageService.cleanupPendingImages(imagesToUpload));
      return;
    }
    final totalBytes = imagesToUpload.fold<int>(
      0,
      (total, image) => total + image.sizeBytes,
    );
    // 10MiB の確認は 2MiB の確認に含まれるので1つにまとめた。
    // 以前は両方あり、10MiB 側の文言（「10MiB以下に」）は出ることがなかった。
    if (totalBytes > maxTotalImageBytes) {
      _addLocalError(
        '画像の合計サイズが大きすぎます'
        '（${maxTotalImageBytes ~/ (1024 * 1024)}MB まで）。'
        '枚数を減らしてください。',
      );
      unawaited(_imageService.cleanupPendingImages(imagesToUpload));
      return;
    }

    final requestId = imagesToUpload.isEmpty ? null : const Uuid().v4();
    List<Map<String, dynamic>>? targetImages;
    // ロード中状態に切り替える
    _isLoading = true;
    // ロード中状態に変わったことを画面側に知らせて、再描画させる
    notifyListeners();
    //直近の会話履歴を送る
    try {
      if (imagesToUpload.isNotEmpty) {
        final idToken = await _idTokenGetter();
        // 【追加】待機中にログアウトされたら、送信を続けない。
        if (!isCurrentSend()) return;
        if (idToken == null || idToken.isEmpty) {
          throw const FormatException('画像アップロードにはログインが必要です。');
        }
        final userSub = _subFromIdToken(idToken);
        final uploaded = await _imageService.uploadImages(
          idToken: idToken,
          images: imagesToUpload,
          userSub: userSub,
          requestId: requestId!,
          cleanupAfterUpload: false,
        );
        // 【追加】アップロード待ちの間の切り替えも確認する。
        if (!isCurrentSend()) return;
        targetImages = uploaded.map((image) => image.toJson()).toList();
        RaimLog.d(
          '[ChatProvider] S3画像アップロード完了: '
          'requestId=$requestId, count=${targetImages.length}, bytes=$totalBytes',
        );
      }
      // 画像のアップロードなどを待っている間に会話が変わっていたら送らない。
      // 以前はここで確かめておらず、待っている間に別の会話を開くと、
      // 前の会話あての発言をそのまま送っていた（R-02）。
      if (!isCurrentSend()) return;
      if (requestThreadId != _currentThreadId) {
        _failCurrentResponse('会話が切り替わったから、送れなかったみたい…。');
        return;
      }
      // エラー表示と今回の発言は会話履歴として送らない。
      final history = _messages
          .where((message) => !message.isError && message != userMessage)
          .toList();
      final recentHistory = history.length > 20
          ? history.sublist(history.length - 20)
          : history;
      final responseEnded = await _receiveReply(
        _llmService.sendMessage(
          text,
          history: recentHistory,
          images: targetImages,
          requestId: requestId,
          threadId: requestThreadId,
        ),
        generation,
        attempt: attempt,
      );

      // 【変更】確定前に通信が終わった場合も、途中の本文を消す。
      if (isCurrentSend() && !responseEnded) {
        RaimLog.e('[ChatProvider] 返答を最後まで受信できませんでした');
        _failCurrentResponse(_sendErrorText, attempt: attempt);
      }
    } catch (e) {
      if (isCurrentSend()) {
        RaimLog.e('[ChatProvider] 送信に失敗 (${e.runtimeType})');
        _failCurrentResponse(_sendErrorText, attempt: attempt);
      }
      //成功・失敗に関わらず必ず実行される後処理
    } finally {
      // エラー・時間切れ・旧形式の返事など、chat_end が来ないまま終わったときに
      // Windows の吹き出しの考え中の点を残さない
      if (isCurrentSend()) _endUnityThinking();
      if (!attempt.retainedForRetry && imagesToUpload.isNotEmpty) {
        await _imageService.cleanupPendingImages(imagesToUpload);
      }
      if (isCurrentSend()) {
        _isLoading = false;
        notifyListeners();
      }
    }
  }

  /// 新しい返事を受け取る前に、前の返事の途中の状態を片付ける。
  void _prepareForReply() {
    _audioAssembler.reset();
    // 前の返事の、まだ出していない文は捨てる（新しい考え中の点に置き換わる）
    _bubbleSync.reset();
    _audioQueue.stopAfterCurrent();
    // 新しい返答の音声は鳴らす
    _voiceMuted = false;
    _currentStreamingMessage = null;
    // 【追加】今回の返答の記録を新しく始める。
    _pendingResponseMessages.clear();
    _pendingPlannerCards.clear();
    _toolStatus = null;
    // ここに追加
    _isThinking = false;
    _isUsingTool = false;
  }

  /// 返事を最後まで受け取り、画面へ流す。
  ///
  /// 【変更】本文が届いただけでは成功にしない。
  /// chat_end / 旧形式chat / error のいずれかで終了を確認する。
  /// 終わりまで届いたら true。
  /// [quietErrors] が true なら、エラーは画面に出さずに false を返す。
  Future<bool> _receiveReply(
    Stream<LLMResponse> replies,
    int generation, {
    bool quietErrors = false,
    _SendAttempt? attempt,
  }) async {
    await for (final response in replies) {
      // 【変更】切り替え前の受信処理を終了する。
      if (generation != _conversationGeneration) return false;

      if (quietErrors && response.isError) {
        _lastQuietErrorCode = response.raw['code']?.toString();
        RaimLog.d('[ChatProvider] 返事を作れませんでした: $_lastQuietErrorCode');
        return false;
      }

      _handleResponse(response, attempt: attempt);

      // 【追加】エラー表示後に、別の失敗文を追加しない。
      if (response.isError) return true;

      if (response.isChatEnd || response.isChat) {
        _pendingResponseMessages.clear();
        return true;
      }
    }
    return false;
  }

  String _subFromIdToken(String idToken) {
    final parts = idToken.split('.');
    if (parts.length != 3) {
      throw const FormatException('ID Tokenの形式が不正です。');
    }
    try {
      final normalized = base64Url.normalize(parts[1]);
      final payload = jsonDecode(utf8.decode(base64Url.decode(normalized)));
      if (payload is! Map || payload['sub'] is! String) {
        throw const FormatException('ID Tokenにsubがありません。');
      }
      final sub = payload['sub'] as String;
      if (sub.isEmpty || sub.contains('/') || sub.contains('\\')) {
        throw const FormatException('ID Tokenのsubが不正です。');
      }
      return sub;
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('ID Tokenを解釈できませんでした。');
    }
  }

  void _addLocalError(String text, {_SendAttempt? attempt}) {
    final error = Message(
      text: text,
      role: MessageRole.assistant,
      timestamp: DateTime.now(),
      emotion: 'sad',
      intensity: 0.5,
      emotions: const {'sad': 1.0},
      isError: true,
      canRetry: attempt != null,
    );
    if (attempt != null) {
      attempt.retainedForRetry = true;
      _retryRequest = (error: error, attempt: attempt);
    }
    _messages.add(error);
    notifyListeners();
  }

  // ============================================================
  // サーバー応答の振り分け
  // ============================================================
  // RAiM v2.2では metadata / text_chunk / audio_chunk / tool_call / chat_end が届く。
  // ここで type を見て、それぞれ専用の処理へ渡す。
  void _handleResponse(LLMResponse response, {_SendAttempt? attempt}) {
    // サーバーが人格を知らせてきたら覚えておく（駅アラームの声に使う）
    final persona = response.persona;
    if (persona != null && persona.isNotEmpty && persona != _persona.value) {
      _persona.value = persona;
    }

    // metadata: 返答本文より先に届く感情・シーン情報
    if (response.isMetadata) {
      _handleMetadata(response);
    // text_chunk: AIの返答テキストが分割されて届く
    } else if (response.isTextChunk) {
      _handleTextChunk(response);
    // audio_chunk: サーバーで生成された音声データが届く
    } else if (response.isAudioChunk) {
      _handleAudioChunk(response);
    // tool_call: 検索などの外部処理が始まった通知
    } else if (response.isToolCall) {
      _handleToolCall(response);
    // chat_end: 1回分のAI返答が完了した通知
    }  else if (response.isBubbleBreak) {   // ← v2.3 追加
      _handleBubbleBreak(response); 
    // client_action: ライムがアプリに頼んだ操作（駅アラームなど）
    } else if (response.isClientAction) {
      _handleClientAction(response);
    } else if (response.isChatEnd) {
      _handleChatEnd(response);
    // chat: 古い形式の通常返答
    } else if (response.isChat) {
      _handleLegacyChat(response);
    // error: サーバー側エラー通知
    } else if (response.isError) {
      _handleError(response, attempt);
    // 想定していない type は落とさずログだけ出す
    } else {
      RaimLog.d('[ChatProvider] 未対応のメッセージ type: ${response.type}');
    }
  }
}
