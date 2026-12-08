import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:matching_app/constants/app_colors.dart';
import 'package:matching_app/screens/auth/email_verification_pending_screen.dart';
import 'package:matching_app/screens/auth/login_screen.dart';
import 'package:matching_app/screens/bestie/bestie_screen.dart';
import 'package:matching_app/screens/board/board_screen.dart';
import 'package:matching_app/screens/friends/friends_screen.dart';
import 'package:matching_app/screens/home/home_screen.dart';
import 'package:matching_app/screens/mypage/mypage_screen.dart';
import 'package:matching_app/screens/search/search_screen.dart';
import 'package:matching_app/screens/settings/personal_messages_screen.dart';
import 'package:matching_app/screens/talk/message_screen.dart';

import 'firebase_options.dart';

final GlobalKey<ScaffoldMessengerState> scaffoldMessengerKey =
    GlobalKey<ScaffoldMessengerState>();

// 💡 メールアドレスの確認をプロバイダ側で済ませているログイン方法
//    （Apple は「メールを非公開」でも Apple が中継アドレスを保証している）
const Set<String> _trustedProviders = {'google.com', 'apple.com'};

// 💡 広場（みんなの掲示板）のタブを表示するか
//    false：下のタブに広場を出さない（今はこちら）
//    true ：下のタブに広場を出す
//    ※ 広場のコード（board_screen.dart）・ルール・Cloud Functions はそのまま残してあるので、
//      復活させたいときは、ここを true に変えるだけでOK
const bool kShowBoard = false;

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 🔒 リリース版では debugPrint を何も出さないようにする。
  //    debugPrint はリリース版でも端末のログに出てしまい、
  //    エラーの中身（ユーザーIDやデータの場所など）が、パソコンにつないだ
  //    ツールなどから見えてしまうことがあるため
  if (kReleaseMode) {
    debugPrint = (String? message, {int? wrapWidth}) {};
  }

  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);

  // 💡 App Check：Firebase の各サービスを使う前に有効化する。
  //    本物のアプリからのリクエストだけを受け付けるようにし、
  //    改造アプリやスクリプトからの Cloud Functions 呼び出しを防ぐ。
  //    デバッグ実行時はログに出るデバッグトークンを
  //    Firebase コンソール「App Check → アプリ → デバッグトークンを管理」に登録すること
  await FirebaseAppCheck.instance.activate(
    providerAndroid: kDebugMode
        ? const AndroidDebugProvider()
        : const AndroidPlayIntegrityProvider(),
    providerApple: kDebugMode
        ? const AppleDebugProvider()
        : const AppleAppAttestProvider(),
  );

  // 💡 開発中だけ、起動直後に App Check の証明書を取りに行く。
  //    これにより、Xcode のコンソールに「Debug Token」が起動時すぐに表示される。
  //    （トークン未登録の間は失敗するが、アプリの起動は止めない）
  if (kDebugMode) {
    try {
      await FirebaseAppCheck.instance.getToken().timeout(
        const Duration(seconds: 5),
      );
      debugPrint('App Check: 証明書の取得に成功しました');
    } catch (e) {
      debugPrint('App Check: 証明書を取得できませんでした（デバッグトークン未登録の可能性）: $e');
    }
  }

  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
  ]);

  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  // 💡 ログイン状態の見張りは「1回だけ」作って使い回す。
  //    色を切り替えて画面を描き直すたびに作り直すと、見張りがやり直しになり、
  //    画面が点滅し続けてしまうため
  static final Stream<User?> _authStream = FirebaseAuth.instance
      .authStateChanges();

  @override
  Widget build(BuildContext context) {
    // 💡 ユーザーが色（紫・水色）を切り替えたら、アプリ全体を描き直す
    return ValueListenableBuilder<ColorStyle>(
      valueListenable: ColorStyleController.instance,
      builder: (context, style, _) {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _rebuildAll(context),
        );
        return _buildApp();
      },
    );
  }

  Widget _buildApp() {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Frendy',
      scaffoldMessengerKey: scaffoldMessengerKey,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: AppColors.primary),
        useMaterial3: true,
        appBarTheme: AppBarTheme(
          backgroundColor: AppColors.appbar,
          titleTextStyle: TextStyle(
            color: AppColors.appbarText,
            fontSize: 20,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
      home: StreamBuilder<User?>(
        stream: _authStream,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Scaffold(
              body: Center(child: CircularProgressIndicator()),
            );
          }

          final user = snapshot.data;
          if (user == null) return const LoginScreen();

          final bool isTrustedProvider = user.providerData.any(
            (info) => _trustedProviders.contains(info.providerId),
          );

          if (isTrustedProvider || user.emailVerified) {
            // 💡 ユーザーIDをキーにすることで、アカウントが切り替わったときに
            //    画面の状態（前のユーザーの友達一覧など）を必ず作り直す
            return MyHomePage(key: ValueKey(user.uid));
          }
          return const EmailVerificationPendingScreen();
        },
      ),
    );
  }
}

// 画面の中のすべての部品に「描き直して」と伝える（色を切り替えたときだけ使う）
void _rebuildAll(BuildContext context) {
  void rebuild(Element el) {
    el.markNeedsBuild();
    el.visitChildren(rebuild);
  }

  if (context.mounted) (context as Element).visitChildren(rebuild);
}

// 仲良しのタブの最初の画面
Route<dynamic> _bestieRoute(RouteSettings settings) =>
    MaterialPageRoute(settings: settings, builder: (_) => const BestieScreen());

class MyHomePage extends StatefulWidget {
  const MyHomePage({super.key});

  @override
  State<MyHomePage> createState() => _MyHomePageState();
}

class _MyHomePageState extends State<MyHomePage> {
  int _selectedIndex = 0;

  late final List<Widget> _pages;

  @override
  void initState() {
    super.initState();
    // 💡 保存してある着せ替えを読み込む（選んでいない人は水色のまま）
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid != null) {
      ColorStyleController.instance.loadFor(uid);
      // 💡 今日のログインを記録する（連続ログイン日数とポイント）
      recordDailyLogin();
    }
    _pages = const [
      HomeScreen(),
      SearchScreen(),
      if (kShowBoard) BoardScreen(), // 広場（kShowBoard が true のときだけ）
      MessageScreen(),
      FriendsScreen(),
      // 💡 仲良しのタブは、中で画面を開いても下のメニューが消えないように、
      //    タブの中に専用の「画面の積み重ね（Navigator）」を持たせる
      Navigator(onGenerateRoute: _bestieRoute), // 仲良し（なかよしノート）
      MypageScreen(),
    ];
  }

  @override
  void dispose() {
    // 💡 ログアウトしたら最初の色に戻す（画面の描き直しが終わってから）
    Future.microtask(() {
      if (FirebaseAuth.instance.currentUser == null) {
        ColorStyleController.instance.reset();
      }
    });
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(index: _selectedIndex, children: _pages),
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _selectedIndex,
        onTap: (index) => setState(() => _selectedIndex = index),
        type: BottomNavigationBarType.fixed,
        selectedItemColor: AppColors.point,
        unselectedItemColor: AppColors.txt,
        items: const [
          BottomNavigationBarItem(icon: _NavIcon(Icons.home), label: 'ホーム'),
          BottomNavigationBarItem(icon: _NavIcon(Icons.search), label: '探す'),
          // 広場（kShowBoard が true のときだけ表示）
          if (kShowBoard)
            BottomNavigationBarItem(
              icon: _NavIcon(Icons.campaign),
              label: '広場',
            ),
          // 💡 新しいメッセージ（未読）があると、アイコンの右上に赤い数字が出る
          BottomNavigationBarItem(
            icon: _NavIcon(Icons.forum, badge: _NavBadge.talk),
            label: 'トーク',
          ),
          BottomNavigationBarItem(icon: _NavIcon(Icons.people), label: '友達'),
          // 💡 仲良し（とくに仲良しな友達を9人まで登録するノート）。アイコンはノート
          BottomNavigationBarItem(
            icon: _NavIcon(Icons.note_alt_rounded),
            label: '仲良し',
          ),
          // 💡 運営からの個別メッセージに未読があると、アイコンの右上に赤い数字が出る
          BottomNavigationBarItem(
            icon: _NavIcon(Icons.account_circle, badge: _NavBadge.personal),
            label: 'プロフ',
          ),
        ],
      ),
    );
  }
}

// ----------------------------------------------------------------------------
// 下のタブのアイコン
// 💡 アイコンを少し下げて、タブの真ん中あたりに見えるようにする
//    （下げる量は _kNavIconTopPadding の数字で調整できます）
// ----------------------------------------------------------------------------
const double _kNavIconTopPadding = 6;

enum _NavBadge { none, talk, personal }

class _NavIcon extends StatelessWidget {
  const _NavIcon(this.icon, {this.badge = _NavBadge.none});

  final IconData icon;
  final _NavBadge badge;

  @override
  Widget build(BuildContext context) {
    // 赤い数字はアイコンにくっつけたまま、アイコンごと下げる
    final Widget iconWidget = Icon(icon);
    final Widget withBadge = switch (badge) {
      _NavBadge.talk => TalkUnreadBadge(child: iconWidget),
      _NavBadge.personal => PersonalMessagesBadge(child: iconWidget),
      _NavBadge.none => iconWidget,
    };
    return Padding(
      padding: const EdgeInsets.only(top: _kNavIconTopPadding),
      child: withBadge,
    );
  }
}
