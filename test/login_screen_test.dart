import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:raim_prototype/providers/auth_provider.dart';
import 'package:raim_prototype/screens/login_screen.dart';

/// ログイン画面が見る所だけ持つ AuthProvider の代わり
class _FakeAuth extends ChangeNotifier implements AuthProvider {
  _FakeAuth(this.status, [this.errorMessage]);

  @override
  AuthStatus status;

  @override
  String? errorMessage;

  int starts = 0;

  @override
  Future<void> startLogin() async => starts++;

  @override
  Future<void> cancelLogin() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _pump(WidgetTester tester, _FakeAuth auth) async {
  await tester.pumpWidget(
    ChangeNotifierProvider<AuthProvider>.value(
      value: auth,
      child: const MaterialApp(home: LoginScreen()),
    ),
  );
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets('待っている間は、ブラウザでログインする案内を出す', (tester) async {
    final auth = _FakeAuth(AuthStatus.authenticating);
    await _pump(tester, auth);

    expect(find.text('ブラウザでログインしてね'), findsOneWidget);
    expect(find.text('ログインを待っています…'), findsOneWidget);
    expect(find.text('やり直す'), findsOneWidget);
    expect(find.textContaining('Cognito'), findsNothing);
  });

  testWidgets('失敗した時は、例外の文を出さずにやさしい文とボタンを出す', (tester) async {
    final auth = _FakeAuth(
      AuthStatus.error,
      'Exception: Cognitoログインエラー: invalid_request',
    );
    await _pump(tester, auth);

    expect(find.text('ログインできなかったみたい'), findsOneWidget);
    expect(find.text('通信の状態を確かめて、もう一度試してね'), findsOneWidget);
    expect(find.textContaining('Cognito'), findsNothing);
    expect(find.textContaining('Exception'), findsNothing);

    final before = auth.starts;
    await tester.tap(find.text('もう一度ログインする'));
    await tester.pump();
    expect(auth.starts, before + 1);
  });
}
