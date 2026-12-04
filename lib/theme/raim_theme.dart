// lib/theme/raim_theme.dart
//
// アプリ全体のテーマ（2026-12-04）。
//
// 以前は ColorScheme.fromSeed(seedColor: Colors.deepPurple) のままで、
// 設定のスイッチやスライダー、ダイアログ、メニューなど、色を書いていない所が
// うっすら紫になっていた。RaimColors から作り直し、全画面の色とフォントをそろえる。
import 'package:flutter/material.dart';
import 'package:raim_prototype/theme/raim_colors.dart';

class RaimTheme {
  RaimTheme._();

  /// 丸ゴシック（Zen Maru Gothic、SIL Open Font License 1.1）。assets/fonts に同梱
  static const fontFamily = 'ZenMaruGothic';

  static const _scheme = ColorScheme(
    brightness: Brightness.dark,
    primary: RaimColors.lime,
    onPrimary: RaimColors.onLime,
    secondary: RaimColors.limeLight,
    onSecondary: RaimColors.onLime,
    error: RaimColors.warn,
    onError: RaimColors.onLime,
    surface: RaimColors.panel,
    onSurface: RaimColors.text,
    onSurfaceVariant: RaimColors.textSub,
    surfaceContainerLowest: RaimColors.base,
    surfaceContainerLow: RaimColors.panel,
    surfaceContainer: RaimColors.panel,
    surfaceContainerHigh: RaimColors.panelHigh,
    surfaceContainerHighest: RaimColors.panelHigh,
    outline: RaimColors.textFaint,
    outlineVariant: RaimColors.line,
  );

  static ThemeData get dark {
    final base = ThemeData(
      colorScheme: _scheme,
      useMaterial3: true,
      fontFamily: fontFamily,
      scaffoldBackgroundColor: RaimColors.base,
    );
    return base.copyWith(
      // 3D の上や暗い地の上では、色付きの影が出ないようにする
      dialogTheme: const DialogThemeData(
        backgroundColor: RaimColors.panel,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(20)),
        ),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: RaimColors.panel,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
      ),
      snackBarTheme: const SnackBarThemeData(
        backgroundColor: RaimColors.panelHigh,
        contentTextStyle: TextStyle(
          color: RaimColors.text,
          fontFamily: fontFamily,
        ),
        actionTextColor: RaimColors.limeLight,
        behavior: SnackBarBehavior.floating,
      ),
      dividerTheme: const DividerThemeData(color: RaimColors.line),
      popupMenuTheme: const PopupMenuThemeData(
        color: RaimColors.panelHigh,
        surfaceTintColor: Colors.transparent,
      ),
      progressIndicatorTheme: const ProgressIndicatorThemeData(
        color: RaimColors.lime,
      ),
      textSelectionTheme: const TextSelectionThemeData(
        cursorColor: RaimColors.lime,
        selectionColor: Color(0x66B4E61D),
        selectionHandleColor: RaimColors.lime,
      ),
      // ボタンは角を丸く、ライム色の上は黒い文字
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: RaimColors.lime,
          foregroundColor: RaimColors.onLime,
          shape: const StadiumBorder(),
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: RaimColors.lime,
          foregroundColor: RaimColors.onLime,
          shape: const StadiumBorder(),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(foregroundColor: RaimColors.limeLight),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: RaimColors.text,
          side: const BorderSide(color: RaimColors.glassEdge),
          shape: const StadiumBorder(),
        ),
      ),
    );
  }
}
