import 'dart:async';
import 'dart:io' show Platform;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:matching_app/constants/app_colors.dart';
import 'package:matching_app/main.dart';
import 'package:matching_app/screens/auth/identity_verification_screen.dart';
import 'package:matching_app/screens/friends/friends_screen.dart';
import 'package:matching_app/screens/profile/profile_setup_screen.dart';
import 'package:matching_app/screens/settings/about_frendy_screen.dart';
import 'package:matching_app/screens/settings/app_settings_screen.dart';
import 'package:matching_app/screens/settings/help_support_screen.dart';
import 'package:matching_app/screens/settings/personal_messages_screen.dart';
import 'package:matching_app/screens/settings/privacy_policy_screen.dart';
import 'package:matching_app/screens/settings/terms_of_service_screen.dart';
import 'package:matching_app/screens/subscription/subscription_screen.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';
import 'package:url_launcher/url_launcher.dart';

const String _kFunctionsRegion = 'asia-northeast1';

// 画面の文字色・影（トーク一覧・友達一覧とそろえる）
const Color _kNavy = Color(0xFF34507A); // 名前・見出し
const Color _kText = Color(0xFF4A5A70); // ふつうの文字
const Color _kSubText = Color(0xFF8295AE); // うすい文字
const Color _kLine = Color(0xFFE6EEF8); // 区切り線
const List<BoxShadow> _kSoftShadow = [
  BoxShadow(color: Color(0x1A5B8FCF), blurRadius: 14, offset: Offset(0, 5)),
];

// 💡 ポイントの説明に使う数（サーバーの index.ts と同じ数にしておく）
const int _kDailyPoints = 3; // 1日1回のログイン
const int _kTalkPoints = 5; // 新しい人とトーク（1人につき）
const int _kSeasonalThemePoints = 50; // 期間限定の着せ替え

// ----------------------------------------------------------------------------
// 💡 今日のログインを記録する（連続ログイン日数とポイントが増える）
//    同じ日に何回呼んでも、サーバー側で1回分しか数えない。
//    main.dart（アプリを開いたとき）とマイページから呼ぶ
// ----------------------------------------------------------------------------
Future<void> recordDailyLogin() async {
  if (FirebaseAuth.instance.currentUser == null) return;
  try {
    await FirebaseFunctions.instanceFor(region: _kFunctionsRegion)
        .httpsCallable('recordDailyLogin')
        .call()
        .timeout(const Duration(seconds: 15));
  } catch (e) {
    debugPrint('ログインの記録エラー: $e');
  }
}

// 各ストアのサブスクリプション管理画面（解約はここで行う）
final Uri _kAppleSubscriptionsUrl = Uri.parse(
  'https://apps.apple.com/account/subscriptions',
);
final Uri _kGoogleSubscriptionsUrl = Uri.parse(
  'https://play.google.com/store/account/subscriptions',
);

class MypageScreen extends StatefulWidget {
  const MypageScreen({super.key});

  @override
  State<MypageScreen> createState() => _MypageScreenState();
}

class _MypageScreenState extends State<MypageScreen> {
  late final String? _uid;

  // 💡 Stream は一度だけ作る（再描画のたびに再購読しない）
  Stream<DocumentSnapshot<Map<String, dynamic>>>? _myStream;

  bool _busy = false; // ログアウト・退会の多重実行防止

  // 💡 運営からの個別メッセージの未読数（歯車と「アプリ設定」にバッジを出す）
  late final Stream<int> _unreadStream = personalMessagesUnreadCount();

  // 💡 友達の数。画面を開いたときに1回だけ数える
  //    （連続ログイン日数とポイントは、自分のプロフィールから読むので数えなくてよい）
  Future<int?>? _friendsCount;

  // 退会時の案内に使う（有料プランの人には、先に解約を案内する）
  String _plan = 'free';

  @override
  void initState() {
    super.initState();
    _uid = FirebaseAuth.instance.currentUser?.uid;
    if (_uid != null) {
      _myStream = FirebaseFirestore.instance
          .collection('users')
          .doc(_uid)
          .snapshots();
      _loadCounts();
      recordDailyLogin(); // 日付が変わってからマイページを開いたときにも数える
    }
  }

  void _loadCounts() {
    _friendsCount = _countFriends();
  }

  // 💡 友達の数は count() で数える（中身は読まないので安い）
  Future<int?> _countFriends() async {
    try {
      final snap = await FirebaseFirestore.instance
          .collection('users')
          .doc(_uid)
          .collection('friends')
          .count()
          .get()
          .timeout(const Duration(seconds: 15));
      return snap.count;
    } catch (e) {
      debugPrint('友達の数の取得エラー: $e');
      return null;
    }
  }

  Future<void> _refresh() async {
    setState(_loadCounts);
    await Future.wait([_friendsCount!, recordDailyLogin()]);
  }

  void _showGlobalSnack(String message, {bool isError = false}) {
    scaffoldMessengerKey.currentState
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: isError ? Colors.redAccent : null,
        ),
      );
  }

  void _push(Widget page) {
    Navigator.push(context, MaterialPageRoute(builder: (_) => page));
  }

  int _intOf(dynamic v) => v is num ? v.toInt() : 0;

  String? _text(dynamic v) =>
      v is String && v.trim().isNotEmpty ? v.trim() : null;

  @override
  Widget build(BuildContext context) {
    // ログイン状態が切れた場合は main.dart の authStateChanges が
    // 自動でログイン画面に切り替えるので、ここでは待機表示だけにする
    if (_uid == null || _myStream == null) {
      return const Scaffold(
        backgroundColor: Colors.white,
        body: Center(child: CircularProgressIndicator()),
      );
    }

    // 💡 PatternBackground はいつも同じ形で使う（読み込みが止まらないように）
    return PatternBackground(
      child: Scaffold(
        backgroundColor: AppColors.scaffoldBg,
        body: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
          stream: _myStream,
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              debugPrint('マイページ取得エラー: ${snapshot.error}');
              return const Center(child: Text('エラーが発生しました'));
            }
            if (!snapshot.hasData) {
              return const Center(child: CircularProgressIndicator());
            }

            final data = snapshot.data!.data() ?? {};
            final images = data['imageUrls'];
            final String imageUrl =
                images is List && images.isNotEmpty && images.first is String
                ? images.first as String
                : '';
            final String name = _text(data['name']) ?? '名前未設定';
            final rawPlan = data['plan'];
            // 💡 友達招待の無料体験中は、ストアでの解約が不要なので「フリー」扱いにする
            //    （ただし、体験前にストアで契約していたプランがあれば、そちらで判定する）
            // 🔒 サーバーは App Store の契約を planSource = 'apple' で記録する
            //    （以前の 'store' だけを見ていると、無料体験中にストアの契約がある人を
            //      「フリー」と判定してしまい、退会時に解約の案内が出ず請求が続いてしまう）
            if (data['planSource'] == 'trial') {
              final before = data['planBeforeTrial'];
              final beforeSource = data['planSourceBeforeTrial'];
              _plan =
                  (beforeSource == 'apple' || beforeSource == 'store') &&
                      before is String
                  ? before
                  : 'free';
            } else {
              _plan = rawPlan is String ? rawPlan : 'free';
            }
            // 💡 自己紹介：プロフィール編集の「自己紹介」欄（bio）の文章
            final String? intro = _text(data['bio']);
            // 💡 好きなこと：プロフィール編集の「好きなカテゴリー」で選んだもの
            //    （編集画面の選択肢と同じ順番で並べる）
            final rawCategories = data['favoriteCategories'];
            final Set<String> chosen = rawCategories is List
                ? rawCategories.whereType<String>().toSet()
                : const {};
            final List<String> categories = kFavoriteCategories
                .where(chosen.contains)
                .toList();
            final String fullId = _uid!;
            final String shortId = fullId.length >= 8
                ? fullId.substring(0, 8)
                : fullId;

            return RefreshIndicator(
              onRefresh: _refresh,
              child: SingleChildScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: EdgeInsets.only(
                  top: MediaQuery.of(context).padding.top,
                  bottom: 28,
                ),
                child: Column(
                  children: [
                    _buildHeader(
                      name: name,
                      imageUrl: imageUrl,
                      fullId: fullId,
                      shortId: shortId,
                    ),
                    const SizedBox(height: 12),
                    _buildStats(
                      loginStreak: _intOf(data['loginStreak']),
                      points: _intOf(data['points']),
                    ),
                    const SizedBox(height: 12),
                    _buildIntroCard(intro, categories),
                    const SizedBox(height: 14),
                    _buildMainMenu(),
                    const SizedBox(height: 14),
                    _buildOtherMenu(),
                    const SizedBox(height: 14),
                    _buildAccountMenu(),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  // ==========================================================================
  // 上の部分（タイトル・写真・名前・編集ボタン）
  // ==========================================================================
  Widget _buildHeader({
    required String name,
    required String imageUrl,
    required String fullId,
    required String shortId,
  }) {
    final Color point = AppColors.point;
    final Color sparkle = Colors.white.withValues(alpha: 0.9);

    return Stack(
      clipBehavior: Clip.none,
      children: [
        // --- 飾り（キラキラ・ハート・手書き風の文字）---
        Positioned(
          top: 6,
          left: 150,
          child: Icon(Icons.auto_awesome, size: 16, color: sparkle),
        ),
        Positioned(
          top: 14,
          right: 120,
          child: Icon(Icons.star_rounded, size: 26, color: sparkle),
        ),
        Positioned(
          top: 125,
          left: 70,
          child: Icon(Icons.auto_awesome, size: 14, color: sparkle),
        ),
        Positioned(
          top: 175,
          right: 36,
          child: Icon(Icons.auto_awesome, size: 14, color: sparkle),
        ),
        Positioned(
          top: 62,
          right: 18,
          child: Transform.rotate(
            angle: -0.12,
            child: Text(
              '一緒に\nもっと楽しく♡',
              style: TextStyle(
                fontSize: 13,
                height: 1.3,
                fontStyle: FontStyle.italic,
                fontWeight: FontWeight.w600,
                color: point.withValues(alpha: 0.85),
              ),
            ),
          ),
        ),

        // --- 中身 ---
        Column(
          children: [
            // タイトル行：frendy のロゴ（左はし） ／ 着せ替え・設定
            // 💡 ロゴの位置はホームの上のバーと同じ（左から20・高さ56の真ん中）
            Container(
              height: 56,
              padding: const EdgeInsets.fromLTRB(20, 0, 10, 0),
              child: Row(
                children: [
                  const _FrendyLogo(),
                  const Spacer(),
                  // 💡 着せ替え：アイコンの左に「着せ替え」の文字を出す
                  InkWell(
                    borderRadius: BorderRadius.circular(20),
                    onTap: () => showColorStyleSheet(context),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 8,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '着せ替え',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.bold,
                              color: point,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Icon(Icons.palette_outlined, color: point),
                        ],
                      ),
                    ),
                  ),
                  StreamBuilder<int>(
                    stream: _unreadStream,
                    builder: (context, snapshot) {
                      final int unread = snapshot.data ?? 0;
                      return IconButton(
                        tooltip: 'アプリ設定',
                        onPressed: _busy
                            ? null
                            : () => _push(const AppSettingsScreen()),
                        icon: Badge(
                          isLabelVisible: unread > 0,
                          smallSize: 9,
                          child: Icon(
                            Icons.settings_outlined,
                            size: 28,
                            color: point,
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),

            // プロフィール写真 ＋ カメラボタン
            SizedBox(
              width: 112,
              height: 112,
              child: Stack(
                children: [
                  Container(
                    width: 112,
                    height: 112,
                    padding: const EdgeInsets.all(3),
                    decoration: const BoxDecoration(
                      color: Colors.white,
                      shape: BoxShape.circle,
                      boxShadow: _kSoftShadow,
                    ),
                    child: ClipOval(
                      child: Container(
                        color: Colors.grey[200],
                        // 💡 端末に画像を保存して使い回す（毎回ダウンロードしない）
                        child: imageUrl.startsWith('https://')
                            ? CachedNetworkImage(
                                imageUrl: imageUrl,
                                fit: BoxFit.cover,
                                memCacheWidth: 400,
                                memCacheHeight: 400,
                                placeholder: (context, url) => const Center(
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                ),
                                errorWidget: (context, url, error) => Icon(
                                  Icons.person,
                                  size: 64,
                                  color: Colors.grey[400],
                                ),
                              )
                            : Icon(
                                Icons.person,
                                size: 64,
                                color: Colors.grey[400],
                              ),
                      ),
                    ),
                  ),
                  Positioned(
                    right: 0,
                    bottom: 2,
                    child: Material(
                      color: Colors.white,
                      shape: const CircleBorder(),
                      elevation: 2,
                      shadowColor: const Color(0x335B8FCF),
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: () => _push(const ProfileSetupScreen()),
                        child: Padding(
                          padding: const EdgeInsets.all(6),
                          child: Icon(
                            Icons.photo_camera_rounded,
                            size: 17,
                            color: point,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),

            // 名前 ＋ 限定バッジ
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 40),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w900,
                        color: _kNavy,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 2),

            // キャッチコピー
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  '好きなことで繋がろう',
                  style: TextStyle(fontSize: 14, color: _kText),
                ),
                const SizedBox(width: 4),
                Icon(Icons.favorite_rounded, size: 16, color: point),
              ],
            ),
            const SizedBox(height: 2),

            // ID表示 & コピー
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () {
                Clipboard.setData(ClipboardData(text: fullId));
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text('ID: $shortId... をコピーしました'),
                    behavior: SnackBarBehavior.floating,
                    duration: const Duration(seconds: 2),
                  ),
                );
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'ID: $shortId',
                      style: const TextStyle(color: _kSubText, fontSize: 12),
                    ),
                    const SizedBox(width: 4),
                    const Icon(Icons.copy, size: 12, color: _kSubText),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),

            // プロフィールを編集 ボタン（白い丸ボタン）
            Material(
              color: Colors.white.withValues(alpha: 0.92),
              shape: const StadiumBorder(),
              elevation: 0,
              child: InkWell(
                customBorder: const StadiumBorder(),
                onTap: _busy ? null : () => _push(const ProfileSetupScreen()),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 7,
                  ),
                  decoration: const ShapeDecoration(
                    shape: StadiumBorder(),
                    shadows: _kSoftShadow,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.edit_rounded, size: 16, color: point),
                      const SizedBox(width: 6),
                      Text(
                        'プロフィールを編集',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                          color: point,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  // ==========================================================================
  // 連続ログイン・ポイント・友達 の数（3つの白いカード）
  // ==========================================================================
  Widget _buildStats({required int loginStreak, required int points}) {
    Widget card({
      required IconData icon,
      required String label,
      required Widget number,
      String? unit,
      VoidCallback? onTap,
    }) {
      return Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: _WhiteCard(
            radius: 18,
            onTap: _busy ? null : onTap,
            padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 6),
            child: Column(
              children: [
                Icon(icon, size: 18, color: AppColors.point),
                const SizedBox(height: 1),
                // 💡 数が大きくなっても、カードからはみ出さないように縮める
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      number,
                      if (unit != null) ...[
                        const SizedBox(width: 2),
                        Text(
                          unit,
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            color: _kNavy,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 11,
                    color: AppColors.point,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    Text bigNumber(String text) => Text(
      text,
      maxLines: 1,
      style: const TextStyle(
        fontSize: 18,
        fontWeight: FontWeight.w900,
        color: _kNavy,
      ),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 30),
      child: Row(
        children: [
          card(
            icon: Icons.local_fire_department_rounded,
            label: '連続ログイン',
            number: bigNumber('$loginStreak'),
            unit: '日',
            onTap: () => _showStatInfo(
              '連続ログイン',
              '毎日アプリを開くと、連続ログイン日数が増えます。\n'
                  '1日でも空くと、1日目からやり直しになります。',
            ),
          ),
          card(
            icon: Icons.stars_rounded,
            label: 'ポイント',
            number: bigNumber('$points'),
            unit: 'pt',
            onTap: () => _showStatInfo(
              'ポイント',
              '・毎日ログインすると $_kDailyPoints ポイント（1日1回）\n'
                  '・新しい人とトークすると、1人につき $_kTalkPoints ポイント\n\n'
                  '$_kSeasonalThemePoints ポイントたまると、期間限定の着せ替え「夢かわ」が使えるようになります！',
            ),
          ),
          card(
            icon: Icons.group_rounded,
            label: '友達',
            number: FutureBuilder<int?>(
              future: _friendsCount,
              builder: (context, snap) => bigNumber(
                snap.connectionState != ConnectionState.done
                    ? '…'
                    : (snap.data == null ? '–' : '${snap.data}'),
              ),
            ),
            onTap: () => _push(const FriendsScreen()),
          ),
        ],
      ),
    );
  }

  // 連続ログイン・ポイントのカードを押したときの説明
  void _showStatInfo(String title, String message) {
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(title, style: const TextStyle(fontWeight: FontWeight.bold)),
        content: Text(message, style: const TextStyle(height: 1.6)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  // ==========================================================================
  // 自己紹介 ＋ 好きなこと
  // ==========================================================================
  Widget _buildIntroCard(String? intro, List<String> categories) {
    final Color point = AppColors.point;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 18),
      child: _WhiteCard(
        radius: 26,
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 18),
        child: Stack(
          children: [
            // 右下のお花の飾り
            Positioned(
              right: -4,
              bottom: -6,
              child: Icon(
                Icons.local_florist_outlined,
                size: 30,
                color: const Color(0xFFB9A8F0).withValues(alpha: 0.8),
              ),
            ),
            SizedBox(
              width: double.infinity,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.auto_awesome_outlined, size: 20, color: point),
                      const SizedBox(width: 8),
                      Text(
                        '自己紹介',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w900,
                          color: point,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Padding(
                    padding: const EdgeInsets.only(right: 24),
                    child: Text(
                      intro ?? 'まだ自己紹介がありません。\n「プロフィールを編集」から書いてみよう！',
                      style: TextStyle(
                        fontSize: 14,
                        height: 1.6,
                        color: intro == null ? _kSubText : _kText,
                      ),
                    ),
                  ),

                  // --- 好きなこと（選んだ好きなカテゴリー。選んでいなければ空欄）---
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Icon(Icons.star_rounded, size: 20, color: point),
                      const SizedBox(width: 8),
                      Text(
                        '好きなこと',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w900,
                          color: point,
                        ),
                      ),
                    ],
                  ),
                  if (categories.isNotEmpty) const SizedBox(height: 10),
                  if (categories.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(right: 28),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final t in categories)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 6,
                              ),
                              decoration: BoxDecoration(
                                color: point.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: Text(
                                t,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.bold,
                                  color: point,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ==========================================================================
  // メニュー（白いカードの中に、線で区切って並べる）
  // ==========================================================================
  Widget _menuCard(List<Widget> items) {
    final children = <Widget>[];
    for (var i = 0; i < items.length; i++) {
      if (i > 0) {
        children.add(
          const Divider(height: 1, thickness: 1, indent: 56, color: _kLine),
        );
      }
      children.add(items[i]);
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 18),
      child: _WhiteCard(
        radius: 24,
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Column(children: children),
      ),
    );
  }

  Widget _buildMainMenu() {
    return _menuCard([
      _buildSettingsItem(
        icon: Icons.person_outline_rounded,
        label: 'プロフィール編集',
        onTap: () => _push(const ProfileSetupScreen()),
      ),
      _buildSettingsItem(
        icon: Icons.favorite_border_rounded,
        label: 'いいねしたユーザー',
        onTap: () => _push(const FriendsScreen(initialTab: 'likes')),
      ),
      _buildSettingsItem(
        icon: Icons.directions_walk_rounded,
        label: '足跡',
        onTap: () => _push(const FriendsScreen(initialTab: 'footprints')),
      ),
      _buildSettingsItem(
        icon: Icons.workspace_premium_rounded,
        label: '料金プラン・会員情報',
        onTap: () => _push(const SubscriptionScreen()),
      ),
      _buildSettingsItem(
        icon: Icons.verified_user_outlined,
        label: '年齢確認・本人確認',
        onTap: () => _push(const IdentityVerificationScreen()),
      ),
      _buildSettingsItem(
        icon: Icons.help_outline_rounded,
        label: 'ヘルプ・お問い合わせ',
        onTap: () => _push(const HelpSupportScreen()),
      ),
    ]);
  }

  Widget _buildOtherMenu() {
    return _menuCard([
      StreamBuilder<int>(
        stream: _unreadStream,
        builder: (context, snapshot) => _buildSettingsItem(
          icon: Icons.settings_outlined,
          label: 'アプリ設定',
          unreadCount: snapshot.data ?? 0,
          onTap: () => _push(const AppSettingsScreen()),
        ),
      ),
      _buildSettingsItem(
        icon: Icons.info_outline_rounded,
        label: 'Frendyの説明',
        onTap: () => _push(const AboutFrendyScreen()),
      ),
      _buildSettingsItem(
        icon: Icons.shield_outlined,
        label: 'プライバシーポリシー',
        onTap: () => _push(const PrivacyPolicyScreen()),
      ),
      _buildSettingsItem(
        icon: Icons.description_outlined,
        label: '利用規約',
        onTap: () => _push(const TermsOfServiceScreen()),
      ),
    ]);
  }

  Widget _buildAccountMenu() {
    return _menuCard([
      _buildSettingsItem(
        icon: Icons.logout_rounded,
        label: 'ログアウト',
        labelColor: Colors.redAccent,
        iconColor: Colors.redAccent,
        onTap: _logout,
      ),
      _buildSettingsItem(
        icon: Icons.person_off_outlined,
        label: '退会する',
        labelColor: _kSubText,
        iconColor: _kSubText,
        onTap: _showDeleteDialog,
      ),
    ]);
  }

  Widget _buildSettingsItem({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    int unreadCount = 0,
    Color labelColor = _kText,
    Color? iconColor,
  }) {
    return InkWell(
      onTap: _busy ? null : onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 10, 14, 10),
        child: Row(
          children: [
            Icon(icon, size: 22, color: iconColor ?? AppColors.point),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  color: labelColor,
                  fontSize: 14.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            // 未読の運営メッセージがあるときだけ、赤い数字を出す
            if (unreadCount > 0)
              Container(
                margin: const EdgeInsets.only(right: 4),
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.red,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  unreadCount >= 20 ? '20+' : '$unreadCount',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            const Icon(Icons.chevron_right_rounded, color: _kSubText),
          ],
        ),
      ),
    );
  }

  // ==========================================================================
  // ログアウト
  // ==========================================================================

  // 💡 Firebase と Google の両方からサインアウトする
  Future<void> _signOutEverywhere() async {
    try {
      final google = GoogleSignIn();
      if (await google.isSignedIn()) await google.signOut();
    } catch (e) {
      debugPrint('Googleサインアウトエラー: $e');
    }
    await FirebaseAuth.instance.signOut();
  }

  // 💡 ログイン画面を手動で積み直すと、main.dart のログイン状態の監視が外れて
  //    再ログイン後にホームへ戻れなくなる。
  //    最初の画面まで戻すだけにして、表示の切り替えは main.dart に任せる
  void _backToRoot() {
    Navigator.of(
      context,
      rootNavigator: true,
    ).popUntil((route) => route.isFirst);
  }

  Future<void> _logout() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _signOutEverywhere();
      if (!mounted) return;
      _backToRoot();
      _showGlobalSnack('ログアウトしました');
    } catch (e) {
      debugPrint('ログアウトエラー: $e');
      _showGlobalSnack('ログアウトに失敗しました。もう一度お試しください。', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ==========================================================================
  // 退会
  // ==========================================================================
  // 💡 有料プランの人は、退会してもストアの定期購入が続いてしまう。
  //    退会の確認の前に、解約の案内と管理画面を開くボタンを出す
  void _showDeleteDialog() {
    if (_plan != 'free') {
      _showCancelSubscriptionFirstDialog();
      return;
    }
    _showDeleteConfirmDialog();
  }

  Future<void> _openStoreSubscriptions() async {
    final Uri url = Platform.isIOS
        ? _kAppleSubscriptionsUrl
        : _kGoogleSubscriptionsUrl;
    try {
      final ok = await launchUrl(url, mode: LaunchMode.externalApplication);
      if (!ok) throw Exception('launchUrl returned false');
    } catch (e) {
      debugPrint('サブスクリプション管理画面の起動エラー: $e');
      _showGlobalSnack(
        Platform.isIOS
            ? '「設定」アプリ →「自分の名前」→「サブスクリプション」から解約できます'
            : 'Google Play ストア →「お支払いと定期購入」→「定期購入」から解約できます',
      );
    }
  }

  void _showCancelSubscriptionFirstDialog() {
    final String steps = Platform.isIOS
        ? '【iPhone の解約方法】\n'
              '1.「設定」アプリを開く\n'
              '2. いちばん上の「自分の名前」をタップ\n'
              '3.「サブスクリプション」をタップ\n'
              '4.「frendy」を選び、「サブスクリプションをキャンセルする」をタップ'
        : '【Android の解約方法】\n'
              '1.「Google Play ストア」アプリを開く\n'
              '2. 右上のプロフィールアイコンをタップ\n'
              '3.「お支払いと定期購入」→「定期購入」をタップ\n'
              '4.「frendy」を選び、「定期購入を解約」をタップ';

    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text(
          '先に有料プランの解約を',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        content: SingleChildScrollView(
          child: Text(
            '有料プランをご利用中です。\n'
            '退会しても、${Platform.isIOS ? 'App Store' : 'Google Play'} の定期購入は自動では解約されず、料金の請求が続きます。'
            '退会の前に、必ず解約の手続きをしてください。\n\n$steps',
            style: const TextStyle(height: 1.6),
          ),
        ),
        actionsAlignment: MainAxisAlignment.spaceBetween,
        actions: [
          TextButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              _showDeleteConfirmDialog();
            },
            child: const Text(
              '解約済み・退会へ進む',
              style: TextStyle(color: Colors.grey),
            ),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              _openStoreSubscriptions();
            },
            child: const Text(
              '解約画面を開く',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }

  void _showDeleteConfirmDialog() {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text(
          '退会の確認',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        content: const Text(
          '本当に退会しますか？\n'
          'プロフィール・トーク・友達・いいね・提出済みの本人確認書類を含むすべてのデータが完全に消去され、復旧できません。\n\n'
          '※ 有料プランをご利用中の場合、退会しても App Store / Google Play の定期購入は自動で解約されません。'
          '先にストアの設定から解約してください。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('キャンセル', style: TextStyle(color: Colors.grey)),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              _deleteAccount();
            },
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text(
              '退会する',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }

  // 💡 Apple でログインしたユーザーは、退会時に Apple 側の連携も解除する必要がある
  //    （App Store の審査ガイドラインで必須）。
  //    解除には本人による Apple の再認証が必要なため、ここで Apple のサインイン画面を出す
  Future<void> _revokeAppleIfNeeded(User user) async {
    final bool isApple = user.providerData.any(
      (p) => p.providerId == 'apple.com',
    );
    if (!isApple || defaultTargetPlatform != TargetPlatform.iOS) return;

    final credential = await SignInWithApple.getAppleIDCredential(
      scopes: const [],
    );
    await FirebaseAuth.instance.revokeTokenWithAuthorizationCode(
      credential.authorizationCode,
    );
  }

  void _showLoading() {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => const PopScope(
        canPop: false,
        child: Center(
          child: CircularProgressIndicator(color: Colors.redAccent),
        ),
      ),
    );
  }

  // サーバーでアカウントが削除済みかどうかを確認する
  Future<bool> _isAccountGone() async {
    try {
      await FirebaseAuth.instance.currentUser?.reload();
      return FirebaseAuth.instance.currentUser == null;
    } on FirebaseAuthException catch (e) {
      return e.code == 'user-not-found' || e.code == 'user-disabled';
    } catch (_) {
      return false;
    }
  }

  Future<void> _deleteAccount() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null || _busy) return;
    setState(() => _busy = true);

    bool loadingShown = false;
    final rootNavigator = Navigator.of(context, rootNavigator: true);

    try {
      // 1. Apple の連携解除（Apple ログインのユーザーのみ）
      await _revokeAppleIfNeeded(user);

      // 2. サーバーでデータとアカウントを削除
      //    （他のユーザーのデータから自分を消す処理は、権限上アプリからはできない）
      if (!mounted) return;
      _showLoading();
      loadingShown = true;

      try {
        await FirebaseFunctions.instanceFor(region: _kFunctionsRegion)
            .httpsCallable(
              'deleteAccount',
              options: HttpsCallableOptions(
                timeout: const Duration(minutes: 3),
              ),
            )
            .call();
      } on FirebaseFunctionsException catch (e) {
        // 💡 通信が途中で切れたりタイムアウトしたりしても、サーバー側では削除が
        //    最後まで進んでいることがある。アカウントがもう存在しなければ「成功」と扱う
        if (!await _isAccountGone()) rethrow;
        debugPrint('退会：応答は失敗したが、アカウントは削除済み（${e.code}）');
      }

      // 3. ローディングを閉じてから、端末側のサインアウト
      //    （先に閉じておくと、ログイン画面への切り替わりと重ならない）
      rootNavigator.pop();
      loadingShown = false;
      await _signOutEverywhere();

      rootNavigator.popUntil((route) => route.isFirst);
      _showGlobalSnack('退会およびデータの削除が完了しました');
    } on SignInWithAppleAuthorizationException catch (e) {
      // Apple の再認証をキャンセルした場合は、何もせずマイページに留まる
      debugPrint('Apple再認証の中断: $e');
      if (e.code != AuthorizationErrorCode.canceled) {
        _showGlobalSnack('Appleの認証に失敗しました。もう一度お試しください。', isError: true);
      }
    } catch (e) {
      debugPrint('退会処理エラー: $e');
      if (loadingShown) {
        rootNavigator.pop();
        loadingShown = false;
      }
      // 💡 失敗時はログアウトさせない。ログイン状態のまま、もう一度退会を試せるようにする
      //    （サーバー側の削除は、途中で失敗しても再実行すれば続きから消える）
      _showGlobalSnack('退会処理に失敗しました。通信環境を確認して、もう一度お試しください。', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }
}

// ----------------------------------------------------------------------------
// 白い角丸カード（少し透けて、やわらかい影つき）
// ----------------------------------------------------------------------------
class _WhiteCard extends StatelessWidget {
  const _WhiteCard({
    required this.child,
    this.radius = 22,
    this.padding = EdgeInsets.zero,
    this.onTap,
  });

  final Widget child;
  final double radius;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final border = BorderRadius.circular(radius);
    return Container(
      decoration: BoxDecoration(borderRadius: border, boxShadow: _kSoftShadow),
      child: Material(
        color: Colors.white.withValues(alpha: 0.93),
        borderRadius: border,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(padding: padding, child: child),
        ),
      ),
    );
  }
}

// ----------------------------------------------------------------------------
// 左上の「frendy」ロゴ（ホームの上のバーと同じ見た目）
// ----------------------------------------------------------------------------
class _FrendyLogo extends StatelessWidget {
  const _FrendyLogo();

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          'frendy',
          style: TextStyle(
            fontSize: 30,
            height: 1.1,
            fontWeight: FontWeight.w800,
            fontStyle: FontStyle.italic,
            letterSpacing: -0.5,
            color: AppColors.point,
          ),
        ),
        const SizedBox(width: 4),
        Transform.rotate(
          angle: 0.2,
          child: Icon(
            Icons.favorite_border_rounded,
            color: AppColors.point,
            size: 22,
          ),
        ),
      ],
    );
  }
}
