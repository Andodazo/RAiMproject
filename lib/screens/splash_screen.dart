import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:raim_prototype/providers/auth_provider.dart';
import 'package:raim_prototype/screens/chat_screen.dart';
import 'package:raim_prototype/screens/login_screen.dart';
import 'package:raim_prototype/screens/windows_input_window.dart';
import 'package:raim_prototype/services/mascot_window_service.dart';
import 'package:raim_prototype/services/raim_server_service.dart';
import 'package:raim_prototype/services/raim_log.dart';
import 'package:raim_prototype/services/unity_communicator.dart';
import 'package:raim_prototype/theme/raim_colors.dart';

/// アプリ起動直後に表示する認証振り分け画面です。
///
/// ここで保存済み Token の有無・期限・Refresh 可否を確認し、
/// 認証済みなら ChatScreen、未認証なら LoginScreen へ進めます。
class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      context.read<AuthProvider>().initialize();
    });
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<AuthProvider>(
      builder: (context, auth, _) {
        switch (auth.status) {
          case AuthStatus.authenticated:
            return const _AuthenticatedChatScreen();
          case AuthStatus.unauthenticated:
          case AuthStatus.authenticating:
          case AuthStatus.error:
            return const LoginScreen();
          case AuthStatus.checking:
            return const _SplashLoadingView();
        }
      },
    );
  }
}

class _AuthenticatedChatScreen extends StatefulWidget {
  const _AuthenticatedChatScreen();

  @override
  State<_AuthenticatedChatScreen> createState() =>
      _AuthenticatedChatScreenState();
}

class _AuthenticatedChatScreenState extends State<_AuthenticatedChatScreen> {
  bool _startedConnection = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();

    if (_startedConnection) return;
    _startedConnection = true;

    // 非同期でトークンを取得して接続を開始する
    _connectWithToken();
  }

  Future<void> _connectWithToken() async {
    final raimService = context.read<RaimServerService>();
    final authProvider = context.read<AuthProvider>();
    final unityBridge = context.read<UnityCommunicator>();

    // 修正（9）: Unity は通常のマスコット表示で起動する。

    // 認証前にUnityを起動すると、Windowsの透過・最前面ウィンドウが
    // 認証ブラウザのフォーカスや入力と競合するため、認証後に起動する。
    // 起動に失敗してもチャット自体は使えるように続行する。
    try {
      await unityBridge.start();
    } catch (e) {
      RaimLog.e('Unity ブリッジを起動できませんでした（マスコット無しで続行）', e);
    }

    // 有効なアクセストークンを取得
    final accessToken = await authProvider.getValidAccessToken();

    // トークンを添えて WebSocket へ接続！
    await raimService.connect(accessToken: accessToken);
  }

  @override
  Widget build(BuildContext context) {
    // Windows ではライムを Unity の透過ウィンドウが描くので、
    // Flutter 側はライムの足元に置く入力小窓になる。
    if (MascotWindowService.isSupported) {
      return const WindowsInputWindow();
    }
    return const ChatScreen();
  }
}

/// 保存済みのログイン情報を確かめている間の画面。
/// Android の起動画面（紺の地にロゴ）から、そのままつながる見た目にする
class _SplashLoadingView extends StatelessWidget {
  const _SplashLoadingView();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: RaimColors.base,
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Image.asset(
              'assets/images/RAiM_logo_white.png',
              width: 150,
              height: 50,
              fit: BoxFit.contain,
            ),
            const SizedBox(height: 32),
            Container(
              width: 120,
              height: 120,
              padding: const EdgeInsets.all(3),
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                color: RaimColors.panel,
                border: Border.fromBorderSide(
                  BorderSide(color: RaimColors.glassEdge, width: 1.5),
                ),
              ),
              child: ClipOval(
                child: Image.asset(
                  'assets/images/raim_call_face.png',
                  fit: BoxFit.cover,
                ),
              ),
            ),
            const SizedBox(height: 24),
            const Text(
              '準備してるよ…',
              style: TextStyle(color: RaimColors.textSub),
            ),
          ],
        ),
      ),
    );
  }
}
