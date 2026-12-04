// lib/theme/raim_colors.dart
//
// アプリ全体で使う色（2026-12-04、見た目の案 AB2b）。
//
// 以前は画面ごとに Color(0x...) を書いていて、ライム色が3種類
// （#B4E61D・#B7F35A・#8BC34A）、暗い背景が6種類ほど散らばっていた。
// テーマも Flutter の初期値（紫）のままで、作り込んでいない所が紫になっていた。
// 色はここで決め、画面はここから使う。
//
// 方針
// - ライム色は1色（＋明るい版1色）。ライム色の上の文字は黒
// - 暗い地は同じ紺の色みで2段（一番濃い地、設定などのパネルは一段明るく）
// - 3D の上に重ねる物（上のバー、入力欄）は半透明の地＋ライム色の細い枠
import 'package:flutter/material.dart';

class RaimColors {
  RaimColors._();

  // ---- ライム色 ----
  /// ライム色。ボタン、スイッチ、送信ボタン、ライムの吹き出し
  static const lime = Color(0xFFB4E61D);

  /// 明るいライム。選んでいる所の文字など、暗い地の上で目立たせたい所
  static const limeLight = Color(0xFFCBEB66);

  /// ライム色の上に置く文字
  static const onLime = Color(0xFF10140A);

  // ---- 地 ----
  /// 一番濃い地（ログイン、発信中・おやすみの画面、Windows の入力窓）
  static const base = Color(0xFF0B1016);

  /// 設定などのパネルの地（base と同じ紺で一段明るい）
  static const panel = Color(0xFF121820);

  /// パネルの中で一段浮かせる面（入力欄、開いたメニュー、自分の発言）
  static const panelHigh = Color(0xFF1A2230);

  /// 3D の上に重ねる半透明の地（上のバー、入力欄、カメラボタン）
  static const glass = Color(0xB80E141C);

  /// 半透明の地の枠（ライム色を薄く）
  static const glassEdge = Color(0x8CB4E61D);

  // ---- 文字・線 ----
  static const text = Color(0xFFF4F8EA);

  /// 補足の文字（時刻、説明）
  static const textSub = Color(0xA3F4F8EA);

  /// もっと控えめな文字（押せない所、ヒント）
  static const textFaint = Color(0x66F4F8EA);

  /// 区切り線
  static const line = Color(0x1FFFFFFF);

  // ---- 状態 ----
  /// 注意・エラー（エラーの吹き出しの枠、削除）
  static const warn = Color(0xFFFF9C6E);

  /// 気をつけて（駅アラームの「近づいています」など、エラーではない注意）
  static const caution = Color(0xFFFFC46B);

  // ---- 吹き出し ----
  /// 自分の吹き出しの地（暗い半透明）。枠はライム色
  static const userBubble = Color(0xC7101610);
  static const userBubbleEdge = Color(0x8CB4E61D);

  /// ライムの吹き出しの地と文字
  static const assistantBubble = lime;
  static const onAssistantBubble = onLime;
}
