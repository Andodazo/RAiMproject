import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:raim_prototype/providers/auth_provider.dart';
import 'package:raim_prototype/services/app_window_service.dart';
import 'package:raim_prototype/theme/raim_colors.dart';

/// Cognito 認証を開始する画面です。
///
/// すべてのプラットフォームで、認証専用ブラウザではなくOSの通常の外部ブラウザを使います。
///
/// - Windows: 通常の外部ブラウザを開き、`http://localhost:3000/callback` を
///   アプリ内の一時HTTPサーバーで受け取ります。
/// - Android/iOS/macOS/Linux: 通常の外部ブラウザを開き、`raim://callback` の
///   deep linkを `app_links` 経由で受け取ります。
///
/// この画面は「認証を開始した後、callback が戻るまで待つ」役割に絞っています。
/// Token 交換や保存は `AuthProvider` / `AuthService` 側で行います。
class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  bool _loginStarted = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      AppWindowService.setTaskbarVisible(true);
      _startLogin();
    });
  }

  Future<void> _startLogin({bool force = false}) async {
    if (_loginStarted && !force) return;

    _loginStarted = true;
    await context.read<AuthProvider>().startLogin();
  }

  Future<void> _retryLogin() async {
    final auth = context.read<AuthProvider>();
    // 認証中でも、外部ブラウザを閉じて新しい試行を開始できるようにする。
    await auth.cancelLogin();
    _loginStarted = false;
    await _startLogin(force: true);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: RaimColors.base,
      body: SafeArea(
        child: Consumer<AuthProvider>(
          builder: (context, auth, _) {
            // 認証処理が動いている間は、エラーが残っていても待機扱いにする。
            // 以前は errorMessage が付いた瞬間にボタンが出たため、
            // 古い試行のタイムアウトで表示されたエラーを見て押してしまい、
            // 進行中のログインと競合していた。
            final isAuthenticating = auth.status == AuthStatus.authenticating ||
                auth.status == AuthStatus.checking;
            final failed = !isAuthenticating && auth.errorMessage != null;

            return Column(
              children: [
                _buildHeader(showRetry: !failed),
                Expanded(
                  child: Center(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(28, 0, 28, 48),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 420),
                        child: AnimatedSwitcher(
                          duration: const Duration(milliseconds: 250),
                          child: failed ? _buildFailed() : _buildWaiting(),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildHeader({required bool showRetry}) {
    // ボタンの有無で高さが変わってロゴが動かないよう、高さを決めておく
    return Container(
      height: 68,
      padding: const EdgeInsets.fromLTRB(20, 0, 12, 0),
      child: Row(
        children: [
          Image.asset(
            'assets/images/RAiM_logo_white.png',
            width: 100,
            height: 40,
            fit: BoxFit.contain,
          ),
          const Spacer(),
          if (showRetry)
            TextButton.icon(
              onPressed: _retryLogin,
              icon: const Icon(Icons.refresh, size: 20),
              label: const Text('やり直す'),
            ),
        ],
      ),
    );
  }

  /// ブラウザでのログインを待っている間
  Widget _buildWaiting() {
    return const Column(
      key: ValueKey('waiting'),
      mainAxisSize: MainAxisSize.min,
      children: [
        _LoginFace(asset: 'assets/images/raim_call_face.png'),
        SizedBox(height: 28),
        Text(
          'ブラウザでログインしてね',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: RaimColors.text,
            fontSize: 20,
            fontWeight: FontWeight.bold,
          ),
        ),
        SizedBox(height: 10),
        Text(
          // 狭い画面で「よ」だけ次の行に落ちないよう、区切りで改行する
          'ログインが終わると、\n自動でここに戻ってくるよ',
          textAlign: TextAlign.center,
          style: TextStyle(color: RaimColors.textSub, height: 1.5),
        ),
        SizedBox(height: 32),
        SizedBox(
          width: 26,
          height: 26,
          child: CircularProgressIndicator(strokeWidth: 2.5),
        ),
        SizedBox(height: 12),
        Text(
          'ログインを待っています…',
          style: TextStyle(color: RaimColors.textFaint, fontSize: 13),
        ),
      ],
    );
  }

  /// ログインできなかった時。例外の文はログだけに出し、画面には出さない
  Widget _buildFailed() {
    return Column(
      key: const ValueKey('failed'),
      mainAxisSize: MainAxisSize.min,
      children: [
        const _LoginFace(asset: 'assets/images/raim_sleep_face.png'),
        const SizedBox(height: 28),
        const Text(
          'ログインできなかったみたい',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: RaimColors.text,
            fontSize: 20,
            fontWeight: FontWeight.bold,
          ),
        ),
        const SizedBox(height: 10),
        const Text(
          '通信の状態を確かめて、もう一度試してね',
          textAlign: TextAlign.center,
          style: TextStyle(color: RaimColors.textSub, height: 1.5),
        ),
        const SizedBox(height: 32),
        FilledButton.icon(
          onPressed: _retryLogin,
          style: FilledButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 14),
          ),
          icon: const Icon(Icons.refresh),
          label: const Text('もう一度ログインする'),
        ),
      ],
    );
  }
}

/// ライムの顔を丸く切り抜いて、ライム色の細い枠で囲む
class _LoginFace extends StatelessWidget {
  const _LoginFace({required this.asset});

  final String asset;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 132,
      height: 132,
      padding: const EdgeInsets.all(3),
      decoration: const BoxDecoration(
        shape: BoxShape.circle,
        color: RaimColors.panel,
        border: Border.fromBorderSide(
          BorderSide(color: RaimColors.glassEdge, width: 1.5),
        ),
      ),
      child: ClipOval(
        child: Image.asset(asset, fit: BoxFit.cover),
      ),
    );
  }
}
