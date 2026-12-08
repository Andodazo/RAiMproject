import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:raim_prototype/services/audio_chunk_assembler.dart';
import 'package:raim_prototype/services/raim_log.dart';

/// サーバーから届いた audio_chunk を順番に再生するためのクラス
///
/// audio_chunk は Base64 文字列で届くので、
/// 1. Base64 を音声バイトに戻す
/// 2. キューに入れる
/// 3. 前の音声が終わったら次を再生する
/// という流れで処理する。
class AudioPlayQueue {
  /// 実際に音声を再生するプレイヤー
  final AudioPlayer _player = AudioPlayer();

  /// 再生待ちの音声を順番に入れておくキュー
  final Queue<_QueuedAudio> _queue = Queue<_QueuedAudio>();

  /// 音声の再生完了を監視する購読
  late final StreamSubscription<void> _completeSubscription;

  /// 現在、音声を再生中かどうか
  bool _isPlaying = false;

  /// 再生中かどうかを外から監視するためのもの。
  ///
  /// ウェイクワード検知が「ライムが喋っている間は止める」ために使う。
  /// Windows ではマイクのエコーキャンセルが効かず、ライムの声を
  /// マイクが拾って自分で自分を呼び出してしまうため。
  ///
  /// 1文ごとに false → true と揺れるので、使う側で少し待ってから
  /// 判断すること（VoiceController は 0.7 秒待っている）。
  final ValueNotifier<bool> playing = ValueNotifier<bool>(false);
  final ValueNotifier<double> speechAmplitude = ValueNotifier<double>(0);
  Timer? _speechTimer;

  void _setPlaying(bool value) {
    _isPlaying = value;
    if (!value) _speechTimer?.cancel();
    if (!_disposed) playing.value = value;
    if (!value && !_disposed) speechAmplitude.value = 0;
  }

  void _followSpeech(Uint8List bytes) {
    final levels = WavSpeechLevel.tryParse(bytes);
    if (levels == null) return;
    var reading = false;
    _speechTimer = Timer.periodic(WavSpeechLevel.window, (timer) async {
      if (reading || _starting || _player.state != PlayerState.playing) return;
      reading = true;
      Duration? position;
      try {
        position = await _player.getCurrentPosition();
      } on Exception {
        // デバイス切断などで位置が読めない間は口を閉じる。
      } finally {
        reading = false;
      }
      // 次の文や割り込みの後に、前の文の位置が返ることがある。
      if (timer.isActive) {
        speechAmplitude.value = position == null ? 0 : levels.at(position);
      }
    });
  }

  /// 1件の音声が鳴り始めたとき。enqueueBytes の tag が渡る。
  ///
  /// Windows の吹き出しを、読み上げに合わせて出すために使う。
  void Function(String? tag)? onItemStarted;

  /// 1件の音声が鳴り終わったとき（再生に失敗した場合も含む）
  void Function(String? tag)? onItemFinished;

  /// 今鳴っている音声の tag
  String? _currentTag;

  void _finishCurrent() {
    final tag = _currentTag;
    _currentTag = null;
    onItemFinished?.call(tag);
  }

  /// dispose 後に再生処理が動かないようにするためのフラグ
  bool _disposed = false;

  /// reset() のたびに増える世代番号
  ///
  /// _playNext() は `await _player.play()` の間に制御を手放す。
  /// その隙に reset() が入ると、stop() の「後」に再生が始まってしまい、
  /// 前の返答の音声が新しい返答に重なって残る。
  /// 再生開始後に世代が変わっていたら、その音は捨てる。
  int _generation = 0;

  /// play() の完了を待っている間は true。
  ///
  /// 読み込み中の失敗は play() が例外で知らせるので、そちらで扱う。
  /// 再生が始まった後の失敗は play() では分からず、イベントでだけ届く。
  bool _starting = false;

  /// 続けて再生に失敗した回数。ログが同じ失敗で埋まらないようにするため。
  int _consecutiveFailures = 0;

  AudioPlayQueue() {
    // 再生位置は口の更新時だけ取得する。
    _player.positionUpdater = null;
    // 1つの音声が終わったら、次の音声を再生する
    _completeSubscription = _player.onPlayerComplete.listen(
      (_) {
        _setPlaying(false);
        _finishCurrent();
        _playNext();
      },
      // audioplayers は再生の失敗を、全部の購読者にエラーとして流す。
      // ここに onError が無いと、その都度 Unhandled Exception になっていた。
      onError: (Object e, StackTrace _) {
        // 読み込み中の失敗は _playNext の catch が受け取る
        if (_starting) return;
        // 再生の途中で失敗した（デバイスが外れた など）。
        // 完了の通知は来ないので、ここで次へ進めないとキューが止まる。
        _onPlaybackFailed(e);
        if (_disposed) return;
        _setPlaying(false);
        _finishCurrent();
        _playNext();
      },
    );
  }

  void _onPlaybackFailed(Object e) {
    _consecutiveFailures++;
    if (_consecutiveFailures == 1) {
      RaimLog.e('[AudioPlayQueue] 音声再生失敗', e);
    } else {
      RaimLog.d('[AudioPlayQueue] 音声再生失敗（$_consecutiveFailures 回連続）');
    }
    if (_consecutiveFailures == 3) {
      // 「オーディオ再生デバイスは現在使用中」などで全部の文が失敗するとき。
      // RAiM 側では直せないので、何を確かめればよいかを残す。
      RaimLog.w(
        '[AudioPlayQueue] 音声を続けて再生できません。'
        '出力先のスピーカーを他のアプリが占有していないか'
        '（サウンド設定の「排他モード」）を確認してください',
      );
    }
  }

  /// audio_chunk をキューに追加する
  ///
  /// [base64Audio] はサーバーから届く audio の文字列。
  /// [format] は wav / mp3 / ogg などの音声形式。
  void enqueue({
    required String base64Audio,
    String format = 'wav',
  }) {
    if (_disposed) return;

    try {
      // data:audio/wav;base64,... の形式にも対応できるように整形する
      final normalizedBase64 = _normalizeBase64(base64Audio);

      // Base64 文字列を音声バイトに変換する
      final bytes = base64Decode(normalizedBase64);

      enqueueBytes(bytes: bytes, format: format);
    } catch (e) {
      RaimLog.e('[AudioPlayQueue] 音声デコード失敗: $e');
    }
  }

  /// デコード済みの音声をキューに追加する。
  /// 分割WAVを再構成した音声の投入にも使用する。
  ///
  /// [tag] は鳴り始め・鳴り終わりの通知（[onItemStarted] / [onItemFinished]）に
  /// そのまま渡る。サーバーの chunk_id を入れる。
  void enqueueBytes({
    required Uint8List bytes,
    String format = 'wav',
    String? tag,
  }) {
    if (_disposed) return;

    _queue.add(
      _QueuedAudio(
        bytes: bytes,
        mimeType: _mimeTypeFromFormat(format),
        tag: tag,
      ),
    );

    RaimLog.d(
      '[AudioPlayQueue] キュー追加完了: '
      'queue=${_queue.length}',
    );

    // 今なにも再生していなければ、すぐ再生開始する
    if (!_isPlaying) {
      _playNext();
    }
  }

  /// 現在の再生と、待機中の音声をすべて止める
  ///
  /// 新しいユーザーメッセージを送るときに、
  /// 前の返答音声が残らないようにするために使う。
  Future<void> reset() async {
    _generation++;
    _queue.clear();
    _setPlaying(false);
    // 止めた音声の鳴り終わりは知らせない（使う側も同時に捨てている）
    _currentTag = null;
    await _player.stop();
  }

  /// 待機中の音声だけを捨て、再生中の1つは最後まで鳴らす
  ///
  /// サーバーは文（句読点）単位で音声を作っているので、
  /// 「今喋っている1文は言い切ってから黙る」挙動になる。
  /// 長くても数秒で、人が割り込まれたときの振る舞いに近い。
  ///
  /// 即座に黙らせたいときは [reset] を使う。
  void stopAfterCurrent() {
    if (_disposed) return;

    final dropped = _queue.length;
    _queue.clear();

    if (dropped > 0) {
      RaimLog.d('[AudioPlayQueue] 待機中の音声 $dropped 件を破棄しました');
    }
  }

  /// AudioPlayQueue を破棄する
  ///
  /// ChatProvider の dispose から呼び出す。
  Future<void> dispose() async {
    _disposed = true;
    _speechTimer?.cancel();
    _queue.clear();
    await _completeSubscription.cancel();
    await _player.dispose();
    playing.dispose();
    speechAmplitude.dispose();
  }

  /// キューの先頭にある音声を1つ再生する
  Future<void> _playNext() async {
    if (_disposed || _isPlaying || _queue.isEmpty) {
      return;
    }

    // この再生がどの世代のものかを覚えておく
    final generation = _generation;

    _setPlaying(true);

    // キューの先頭から音声を取り出す
    final audio = _queue.removeFirst();
    _currentTag = audio.tag;
    onItemStarted?.call(audio.tag);

    RaimLog.d(
      '[AudioPlayQueue] 再生開始: '
      'bytes=${audio.bytes.length}, mimeType=${audio.mimeType}',
    );

    try {
      // バイト列から音声を再生する
      _starting = true;
      try {
        _followSpeech(audio.bytes);
        await _player.play(
          BytesSource(
            audio.bytes,
            mimeType: audio.mimeType,
          ),
        );
      } finally {
        _starting = false;
      }

      if (_consecutiveFailures > 1) {
        RaimLog.i('[AudioPlayQueue] 再生が復帰しました');
      }
      _consecutiveFailures = 0;

      // 再生開始を待っている間に reset() が入っていたら、
      // 今始まった音は前の返答のものなので止める。
      if (generation != _generation) {
        RaimLog.d('[AudioPlayQueue] reset 済みのため再生を打ち切ります');
        await _player.stop();
        _setPlaying(false);
      }
    } catch (e) {
      _onPlaybackFailed(e);

      // reset 済みなら次へ進めない（捨てたキューを掘り返さない）
      if (generation != _generation) return;

      // 失敗した場合も次の音声へ進める
      _setPlaying(false);
      _finishCurrent();
      _playNext();
    }
  }

  /// Base64 文字列をデコードしやすい形に整える
  ///
  /// サーバーによっては、
  /// data:audio/wav;base64,xxxx
  /// のような形式で届くことがあるため、カンマ以降だけ取り出す。
  String _normalizeBase64(String value) {
    final trimmed = value.trim();

    if (!trimmed.startsWith('data:')) {
      return trimmed;
    }

    final commaIndex = trimmed.indexOf(',');
    if (commaIndex == -1) {
      return trimmed;
    }

    return trimmed.substring(commaIndex + 1);
  }

  /// format 文字列から MIME type に変換する
  ///
  /// BytesSource に MIME type を渡すと、
  /// 環境によって音声形式を判定しやすくなる。
  String? _mimeTypeFromFormat(String format) {
    switch (format.toLowerCase()) {
      case 'wav':
        return 'audio/wav';
      case 'mp3':
        return 'audio/mpeg';
      case 'ogg':
        return 'audio/ogg';
      default:
        return null;
    }
  }
}

/// キューに入れる1件分の音声データ
class _QueuedAudio {
  const _QueuedAudio({
    required this.bytes,
    required this.mimeType,
    this.tag,
  });

  /// 鳴り始め・鳴り終わりの通知に渡す目印（サーバーの chunk_id）
  final String? tag;

  /// 再生する音声のバイト列
  final Uint8List bytes;

  /// 音声形式を表す MIME type
  final String? mimeType;
}
