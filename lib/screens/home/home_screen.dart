import 'dart:async';
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:in_app_review/in_app_review.dart';
import 'package:matching_app/constants/app_colors.dart';

const Duration _kNetworkTimeout = Duration(seconds: 15);
const String _kFunctionsRegion = 'asia-northeast1';

// 友達招待の条件（index.ts の INVITE_REDEEM_WINDOW_DAYS・INVITER_REWARD_LIMIT とそろえる）
const int _kInviteRedeemWindowDays = 7;
const int _kInviterRewardLimit = 3;

// 💡 ポイントのルール（index.ts の TALK_POINTS・DAILY_LOGIN_POINTS とそろえる）
const int _kTalkPoints = 5; // 初めてトークした相手1人につき
const int _kLoginPoints = 3; // 1日1回のログイン（連続ログイン）につき
const int _kSeasonalThemePoints = 50; // 期間限定の着せ替えに必要なポイント

// 無料体験中のプラン（'light' または 'premium'。無料体験中でなければ null）
String? _trialPlan(Map<String, dynamic> data) {
  if (_trialDaysLeft(data) == null) return null;
  final plan = data['plan'];
  return plan is String ? plan : null;
}

// 無料体験の残り日数（無料体験中でなければ null）
int? _trialDaysLeft(Map<String, dynamic> data) {
  if (data['planSource'] != 'trial') return null;
  final expires = data['planExpiresAt'];
  if (expires is! Timestamp) return null;
  final diff = expires.toDate().difference(DateTime.now());
  if (diff.isNegative) return null;
  return (diff.inHours / 24).ceil();
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  // ⚠️【提出前に必ず修正】App Store Connect の「App 情報」にある Apple ID（数字）に差し替える
  static const String _appStoreId = 'YOUR_APP_ID';

  bool _isExpanded = false;
  bool _showForm = false;
  bool _isSubmittingOpinion = false;

  final TextEditingController _opinionController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  // 💡 Stream は initState で一度だけ作る。
  //    build 内で作ると「もっと見る」やフォーム操作のたびに再購読して読み取りが増える
  //    （再読み込みボタンで作り直せるように final にはしない）
  late Stream<QuerySnapshot<Map<String, dynamic>>> _noticesStream;

  // 💡 お知らせがいつまでも届かないとき（通信の不調など）に、
  //    クルクルを止めて「再読み込み」ボタンを出すためのタイマー
  Timer? _noticesTimer;
  bool _noticesLoaded = false;
  bool _noticesSlow = false;

  // 💡 ポイント・無料体験の表示のため、自分のドキュメントを監視する（1件だけ）
  Stream<DocumentSnapshot<Map<String, dynamic>>>? _myStream;

  // 招待コードは一度取得したら使い回す
  Future<String>? _inviteCodeFuture;

  @override
  void initState() {
    super.initState();
    _listenNotices();

    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid != null) {
      _myStream = FirebaseFirestore.instance
          .collection('users')
          .doc(uid)
          .snapshots();
      // 💡 新規登録したばかりの人には、はじめに使い方の説明を1回だけ出す
      WidgetsBinding.instance.addPostFrameCallback((_) => _maybeShowGuide());
    }
  }

  // ==========================================================================
  // はじめての使い方ガイド
  //  ・登録から3日以内の人に、1回だけ表示する
  //  ・見たことは users/{uid}/private/settings の guideSeen に保存する
  //    （本人だけが読み書きできる場所なので、ルールの変更は不要）
  // ==========================================================================
  static const Duration _kGuideWindow = Duration(days: 3);
  bool _guideChecked = false;

  Future<void> _maybeShowGuide() async {
    if (_guideChecked) return;
    _guideChecked = true;
    final user = FirebaseAuth.instance.currentUser;
    final created = user?.metadata.creationTime;
    if (user == null || created == null) return;
    if (DateTime.now().difference(created) > _kGuideWindow) return;

    final ref = FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .collection('private')
        .doc('settings');
    try {
      final snap = await ref.get().timeout(_kNetworkTimeout);
      if (snap.data()?['guideSeen'] == true) return;
      // 💡 先に「見た」と保存しておく（途中でアプリを閉じても、何度も出ないように）
      await ref
          .set({'guideSeen': true}, SetOptions(merge: true))
          .timeout(_kNetworkTimeout);
    } catch (e) {
      debugPrint('使い方ガイドの確認エラー: $e');
      return; // 確認できないときは出さない（毎回出てしまうのを防ぐ）
    }
    if (!mounted) return;
    await showGuideDialog(context);
  }

  // お知らせの見張りを（作り直して）始める
  void _listenNotices() {
    _noticesLoaded = false;
    _noticesSlow = false;
    _noticesStream = FirebaseFirestore.instance
        .collection('admin_messages')
        .orderBy('createdAt', descending: true)
        .limit(10)
        .snapshots();

    // 15秒たっても届かなければ、クルクルをやめて再読み込みボタンを出す
    _noticesTimer?.cancel();
    _noticesTimer = Timer(_kNetworkTimeout, () {
      if (mounted && !_noticesLoaded) setState(() => _noticesSlow = true);
    });
  }

  void _retryNotices() {
    setState(_listenNotices);
  }

  @override
  void dispose() {
    _noticesTimer?.cancel();
    _opinionController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _toast(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          behavior: SnackBarBehavior.floating,
          backgroundColor: isError ? Colors.redAccent : null,
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    // 💡 着せ替えで「もよう」を選んだときは、上のバーと背景の両方にもようが出る
    return PatternBackground(
      child: Scaffold(
        backgroundColor: AppColors.scaffoldBg,
        appBar: AppBar(
          backgroundColor: AppColors.appbarBg,
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
          // 💡 左はしに frendy のロゴ（探す画面と同じ見た目）
          centerTitle: false,
          titleSpacing: 20,
          title: Row(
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
          ),
          elevation: 0,
        ),
        // 💡 上：お知らせなど（スクロールする）／ 下：ハリネズミ（画面の下に固定）
        body: Column(
          children: [
            Expanded(
              child: SingleChildScrollView(
                controller: _scrollController,
                padding: const EdgeInsets.fromLTRB(16, 3, 16, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // --- お知らせ ---
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.campaign, color: AppColors.point),
                            SizedBox(width: 8),
                            Text(
                              '運営からのお知らせ',
                              style: TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ],
                        ),
                        TextButton(
                          onPressed: () =>
                              setState(() => _isExpanded = !_isExpanded),
                          child: Text(
                            _isExpanded ? '閉じる' : 'もっと見る',
                            style: TextStyle(
                              color: AppColors.point,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    _buildNoticesSection(),
                    const SizedBox(height: 5),

                    // --- ご意見フォーム ---
                    Row(
                      children: [
                        Icon(Icons.rate_review, color: AppColors.point),
                        SizedBox(width: 8),
                        Text(
                          '運営へのご意見・ご要望',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    _buildOpinionForm(),
                    const SizedBox(height: 14),

                    // --- バナー ---
                    _buildWelcomeTrialBanner(),
                    _buildInviteBanner(),
                    const SizedBox(height: 12),
                    _buildStoreReviewBanner(),
                    const SizedBox(height: 10),
                  ],
                ),
              ),
            ),

            // --- 画面の下に固定したハリネズミ（タップでポイントの説明）---
            //     中身の上に重ならないように、スクロールする部分の下に置く
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 12, 4),
              child: Align(
                alignment: Alignment.centerRight,
                child: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                  stream: _myStream,
                  builder: (context, snapshot) {
                    final raw = snapshot.data?.data()?['points'];
                    final int points = raw is num ? raw.toInt() : 0;
                    return _HedgehogButton(
                      points: points,
                      onTap: () => _showPointsSheet(points),
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ==========================================================================
  // ポイントの説明（ハリネズミをタップしたとき）
  // ==========================================================================
  void _showPointsSheet(int points) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => _PointsSheet(points: points),
    );
  }

  // ==========================================================================
  // お知らせ
  // ==========================================================================
  Widget _buildNoticesSection() {
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: _noticesStream,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          debugPrint('お知らせ取得エラー: ${snapshot.error}');
          return _buildNoticesRetry('お知らせの読み込みに失敗しました');
        }
        if (!snapshot.hasData) {
          // 💡 いつまでも届かないときは、クルクルのままにしない
          if (_noticesSlow) {
            return _buildNoticesRetry('お知らせを読み込めませんでした');
          }
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Center(child: CircularProgressIndicator()),
          );
        }
        // 届いたので、タイマーは止める
        _noticesLoaded = true;
        _noticesTimer?.cancel();

        final docs = snapshot.data!.docs;
        if (docs.isEmpty) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Text('お知らせはまだありません', style: TextStyle(color: Colors.grey)),
          );
        }

        final displayDocs = _isExpanded ? docs : docs.take(2).toList();

        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: _isExpanded ? 350 : 180),
          child: ListView.builder(
            shrinkWrap: true,
            padding: EdgeInsets.zero,
            physics: _isExpanded
                ? const AlwaysScrollableScrollPhysics()
                : const NeverScrollableScrollPhysics(),
            itemCount: displayDocs.length,
            itemBuilder: (context, index) {
              final data = displayDocs[index].data();
              final title = data['title'] is String
                  ? data['title'] as String
                  : 'お知らせ';
              final body = data['body'] is String ? data['body'] as String : '';
              final createdAt = data['createdAt'] is Timestamp
                  ? (data['createdAt'] as Timestamp).toDate()
                  : null;
              final dateStr = createdAt == null
                  ? ''
                  : '${createdAt.year}/${createdAt.month.toString().padLeft(2, '0')}/${createdAt.day.toString().padLeft(2, '0')}';
              return _buildNoticeCard(dateStr, title, body);
            },
          ),
        );
      },
    );
  }

  // 読み込めなかったときの表示（再読み込みボタン付き）
  Widget _buildNoticesRetry(String message) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Text(message, style: const TextStyle(color: Colors.grey)),
          ),
          TextButton.icon(
            onPressed: _retryNotices,
            icon: Icon(Icons.refresh, size: 18, color: AppColors.point),
            label: Text(
              '再読み込み',
              style: TextStyle(
                color: AppColors.point,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNoticeCard(String date, String title, String body) {
    return Card(
      elevation: 0,
      // 💡 背景は白（もようの背景でも読みやすいように）
      color: Colors.white,
      surfaceTintColor: Colors.transparent,
      margin: const EdgeInsets.only(bottom: 8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: Colors.grey.withValues(alpha: 0.2)),
      ),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        leading: Icon(Icons.info_outline, color: AppColors.point),
        title: Text(
          title,
          style: const TextStyle(fontSize: 14),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(
          date,
          style: const TextStyle(fontSize: 12, color: Colors.grey),
        ),
        trailing: const Icon(Icons.chevron_right, color: Colors.grey, size: 20),
        dense: true,
        onTap: () => _showNoticeDetail(title, body, date),
      ),
    );
  }

  void _showNoticeDetail(String title, String body, String date) {
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            Text(
              date,
              style: const TextStyle(
                fontSize: 11,
                color: Colors.grey,
                fontWeight: FontWeight.normal,
              ),
            ),
          ],
        ),
        content: SingleChildScrollView(
          child: Text(
            body.isNotEmpty ? body : '本文はありません',
            style: const TextStyle(
              fontSize: 14,
              color: Colors.black87,
              height: 1.5,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text(
              '閉じる',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }

  // ==========================================================================
  // ご意見フォーム
  // ==========================================================================
  Widget _buildOpinionForm() {
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 300),
      child: !_showForm
          ? SizedBox(
              key: const ValueKey('button'),
              width: double.infinity,
              height: 54,
              child: OutlinedButton.icon(
                onPressed: () => setState(() => _showForm = true),
                icon: const Icon(Icons.edit, size: 18),
                label: const Text(
                  '意見を書く',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                style: OutlinedButton.styleFrom(
                  // 💡 もようの背景でも読みやすいように、白で塗る
                  backgroundColor: Colors.white,
                  foregroundColor: AppColors.point,
                  side: BorderSide(color: AppColors.point),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
            )
          : Card(
              key: const ValueKey('form'),
              elevation: 0,
              color: Colors.grey[100],
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  children: [
                    TextField(
                      controller: _opinionController,
                      maxLines: 3,
                      maxLength: 500,
                      autofocus: true,
                      enabled: !_isSubmittingOpinion,
                      decoration: const InputDecoration(
                        hintText: '「こんな機能が欲しい！」など、お気軽にお書きください。',
                        hintStyle: TextStyle(fontSize: 13),
                        border: InputBorder.none,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        TextButton(
                          onPressed: _isSubmittingOpinion
                              ? null
                              : () => setState(() => _showForm = false),
                          child: const Text(
                            'キャンセル',
                            style: TextStyle(color: Colors.grey),
                          ),
                        ),
                        const Spacer(),
                        ElevatedButton(
                          onPressed: _isSubmittingOpinion
                              ? null
                              : _submitOpinion,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: AppColors.point,
                            foregroundColor: Colors.white,
                            disabledBackgroundColor: Colors.grey[300],
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                          child: _isSubmittingOpinion
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Text(
                                  '送信する',
                                  style: TextStyle(fontWeight: FontWeight.bold),
                                ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
    );
  }

  // 💡 ご意見と「最後に送った時刻」を同時に書き込み、
  //    ルール側で「前回から60秒以上空いているか」を確認して連投（スパム）を防ぐ。
  //    名前は端末から送らず、運営側で userId から確認する（なりすまし防止）
  Future<void> _submitOpinion() async {
    final text = _opinionController.text.trim();
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (text.isEmpty || _isSubmittingOpinion) return;
    if (uid == null) {
      _toast('ログインが必要です', isError: true);
      return;
    }

    setState(() => _isSubmittingOpinion = true);

    try {
      final db = FirebaseFirestore.instance;
      final batch = db.batch();
      batch.set(db.collection('opinions').doc(), {
        'userId': uid,
        'text': text,
        'createdAt': FieldValue.serverTimestamp(),
      });
      // 🔒 merge: true … ほかの連投制限の記録（トーク・広場）を消さないように、
      //    この項目だけを書き換える（ルールでも、項目を消す書き込みは拒否している）
      batch.set(db.collection('rate_limits').doc(uid), {
        'lastOpinionAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
      await batch.commit().timeout(_kNetworkTimeout);

      if (!mounted) return;
      _opinionController.clear();
      setState(() => _showForm = false);
      _toast('ご意見ありがとうございます！');
    } on FirebaseException catch (e) {
      debugPrint('意見送信エラー: $e');
      _toast(
        e.code == 'permission-denied'
            ? '続けて送信できません。1分ほど待ってからお試しください。'
            : '送信に失敗しました。もう一度お試しください。',
        isError: true,
      );
    } on TimeoutException {
      _toast('通信が不安定です。接続が回復すると送信されます。');
    } catch (e) {
      debugPrint('意見送信エラー: $e');
      _toast('送信に失敗しました。もう一度お試しください。', isError: true);
    } finally {
      if (mounted) setState(() => _isSubmittingOpinion = false);
    }
  }

  // ==========================================================================
  // 友達招待
  // ==========================================================================
  Widget _buildInviteBanner() {
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: _myStream,
      builder: (context, snapshot) {
        final data = snapshot.data?.data() ?? const <String, dynamic>{};
        // 招待バナーには、プレミアムの無料体験中のときだけ残り日数を出す
        final days = _trialPlan(data) == 'premium'
            ? _trialDaysLeft(data)
            : null;
        return _buildInviteBannerBody(days);
      },
    );
  }

  // ==========================================================================
  // 新規登録の特典（はじめの1ヶ月はライトプランが無料）
  // 💡 ライトプランの無料体験中だけ表示する
  // ==========================================================================
  Widget _buildWelcomeTrialBanner() {
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: _myStream,
      builder: (context, snapshot) {
        final data = snapshot.data?.data() ?? const <String, dynamic>{};
        if (_trialPlan(data) != 'light') return const SizedBox.shrink();
        final days = _trialDaysLeft(data)!;
        final until = (data['planExpiresAt'] as Timestamp).toDate();

        return Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              // 💡 もようの背景が透けないように、白の上に色を重ねる
              color: Color.alphaBlend(
                const Color(0xFFFF9800).withValues(alpha: 0.10),
                Colors.white,
              ),
              borderRadius: BorderRadius.circular(15),
              border: Border.all(
                color: const Color(0xFFFF9800).withValues(alpha: 0.4),
                width: 1.5,
              ),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.celebration_rounded,
                  color: Color(0xFFFF9800),
                  size: 30,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'ライトプラン無料体験中（あと$days日）',
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                          color: Colors.black87,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'はじめの1ヶ月の特典です（${until.month}月${until.day}日まで）。'
                        '月15人までトークを始められて、足跡・いいねをくれた人も見られます。',
                        style: const TextStyle(
                          color: Colors.black54,
                          fontSize: 12,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildInviteBannerBody(int? trialDaysLeft) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [AppColors.point.withValues(alpha: 0.8), AppColors.point],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(15),
      ),
      child: Row(
        children: [
          const Icon(Icons.stars, color: Colors.white, size: 30),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '友達招待で2人とも1ヶ月プレミアム無料！',
                  style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  trialDaysLeft != null
                      ? '🎉 プレミアム無料体験中（あと$trialDaysLeft日）'
                      : '友達が年齢確認を完了すると、あなたも友達も1ヶ月無料に！',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
          ElevatedButton(
            onPressed: _showInviteDetails,
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.white,
              foregroundColor: AppColors.point,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              minimumSize: const Size(0, 36),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
            ),
            child: const Text(
              '詳細',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }

  // 💡 招待コードはサーバーで重複なく発行する。
  //    以前は「ユーザーIDの先頭6文字」を使っていたため、
  //    ① 5万人規模だと他人とコードが重なる可能性が高い
  //    ② ユーザーIDの一部が外部に漏れる
  //    という問題があった
  Future<String> _loadInviteCode() async {
    final res = await FirebaseFunctions.instanceFor(region: _kFunctionsRegion)
        .httpsCallable(
          'getInviteCode',
          options: HttpsCallableOptions(timeout: _kNetworkTimeout),
        )
        .call();
    final data = Map<String, dynamic>.from(res.data as Map);
    final code = data['code'];
    if (code is! String || code.isEmpty) throw StateError('招待コードが空です');
    return code;
  }

  void _showInviteDetails() {
    _inviteCodeFuture ??= _loadInviteCode();

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      // 💡 招待コードの入力欄でキーボードが出ても隠れないよう、下に余白をとってスクロールできるようにする
      builder: (sheetContext) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(sheetContext).bottom,
        ),
        child: SingleChildScrollView(
          child: _InviteSheet(
            codeFuture: _inviteCodeFuture!,
            onRetry: () {
              Navigator.pop(sheetContext);
              setState(() => _inviteCodeFuture = null);
              _showInviteDetails();
            },
          ),
        ),
      ),
    );
  }

  // ==========================================================================
  // ストアレビュー
  // ==========================================================================
  Widget _buildStoreReviewBanner() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          // 💡 もようの背景が透けないように、白の上に色を重ねる
          colors: [
            Color.alphaBlend(
              AppColors.pink.withValues(alpha: 0.1),
              Colors.white,
            ),
            Color.alphaBlend(
              AppColors.pink.withValues(alpha: 0.05),
              Colors.white,
            ),
          ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(15),
        border: Border.all(
          color: AppColors.pink.withValues(alpha: 0.2),
          width: 1.5,
        ),
      ),
      child: Row(
        children: [
          Icon(Icons.favorite_rounded, color: AppColors.pink, size: 30),
          const SizedBox(width: 10),
          const Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Frendyの感想を教えてね！',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                    color: Colors.black87,
                  ),
                ),
                Text(
                  'レビューで応援いただけると、開発の励みになります！',
                  style: TextStyle(
                    color: Colors.black54,
                    fontSize: 12,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
          ElevatedButton(
            onPressed: _handleStoreReviewTap,
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.pink,
              foregroundColor: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 16),
              minimumSize: const Size(0, 36),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text(
              '書く',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }

  // 💡 ボタンから開く場合は requestReview ではなく openStoreListing を使う。
  //    requestReview は表示回数に上限（iOS は年3回）があり、
  //    押しても何も起きないことが多いため「ボタンが壊れている」ように見えてしまう
  Future<void> _handleStoreReviewTap() async {
    final bool isIOS = defaultTargetPlatform == TargetPlatform.iOS;
    if (isIOS && _appStoreId == 'YOUR_APP_ID') {
      debugPrint('警告: _appStoreId が未設定です');
      _toast('現在準備中です。しばらくお待ちください。');
      return;
    }

    try {
      await InAppReview.instance.openStoreListing(
        appStoreId: isIOS ? _appStoreId : null,
      );
    } catch (e) {
      debugPrint('レビュー画面の表示エラー: $e');
      _toast('レビュー画面を開けませんでした。もう一度お試しください。', isError: true);
    }
  }
}

// ----------------------------------------------------------------------------
// 招待コードのボトムシート
// ----------------------------------------------------------------------------
class _InviteSheet extends StatefulWidget {
  const _InviteSheet({required this.codeFuture, required this.onRetry});

  final Future<String> codeFuture;
  final VoidCallback onRetry;

  @override
  State<_InviteSheet> createState() => _InviteSheetState();
}

class _InviteSheetState extends State<_InviteSheet> {
  bool _copied = false;

  Future<void> _copy(String code) async {
    await Clipboard.setData(ClipboardData(text: code));
    if (!mounted) return;
    // 💡 SnackBar はシートの裏に隠れて見えないため、シート内の表示で知らせる
    setState(() => _copied = true);
    Future.delayed(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.only(
          topLeft: Radius.circular(30),
          topRight: Radius.circular(30),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 40,
            height: 4,
            margin: const EdgeInsets.only(bottom: 20),
            decoration: BoxDecoration(
              color: Colors.grey[300],
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          Icon(Icons.card_giftcard, color: AppColors.point, size: 48),
          const SizedBox(height: 16),
          const Text(
            '友達招待特典',
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.bold,
              color: Colors.black87,
            ),
          ),
          const SizedBox(height: 24),
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: AppColors.point.withValues(alpha: 0.05),
              borderRadius: BorderRadius.circular(15),
            ),
            child: Column(
              children: [
                Text(
                  '🎁 1ヶ月プレミアム体験プレゼント',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    color: AppColors.point,
                    fontSize: 15,
                  ),
                ),
                SizedBox(height: 8),
                Text(
                  '招待した友達が年齢確認を完了すると、あなたと友達のどちらも「プレミアムプラン」を1ヶ月間無料で楽しめます。',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    color: Colors.black54,
                    height: 1.5,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),
          Text(
            _copied ? 'コピーしました！' : '招待コードをタップしてコピー',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.bold,
              color: _copied ? AppColors.point : Colors.grey,
            ),
          ),
          const SizedBox(height: 12),
          FutureBuilder<String>(
            future: widget.codeFuture,
            builder: (context, snap) {
              if (snap.hasError) {
                debugPrint('招待コード取得エラー: ${snap.error}');
                return Column(
                  children: [
                    const Text(
                      '招待コードを取得できませんでした',
                      style: TextStyle(color: Colors.grey),
                    ),
                    TextButton(
                      onPressed: widget.onRetry,
                      child: const Text('再読み込み'),
                    ),
                  ],
                );
              }
              if (!snap.hasData) {
                return const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: CircularProgressIndicator(),
                );
              }

              final code = snap.data!;
              return InkWell(
                onTap: () => _copy(code),
                borderRadius: BorderRadius.circular(15),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    vertical: 20,
                    horizontal: 12,
                  ),
                  decoration: BoxDecoration(
                    border: Border.all(
                      color: AppColors.point.withValues(alpha: 0.3),
                      width: 2,
                    ),
                    borderRadius: BorderRadius.circular(15),
                  ),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          code,
                          style: TextStyle(
                            fontSize: 28,
                            fontWeight: FontWeight.bold,
                            letterSpacing: 4,
                            color: AppColors.point,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Icon(
                          _copied ? Icons.check_rounded : Icons.copy_rounded,
                          color: AppColors.point,
                          size: 20,
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
          const SizedBox(height: 12),
          Text(
            '※ 友達には、登録してから$_kInviteRedeemWindowDays日以内に、このコードを入力してもらってください。\n'
            '※ あなたが受け取れる特典は、$_kInviterRewardLimit回（3ヶ月分）までです。\n'
            '※ すでにストアでプレミアムプランをご契約中の方には、特典はつきません。\n'
            '※ ライトプランをご契約中の方は、無料期間中もライトプランの料金がかかります（自動では止まりません）。'
            '無料期間が終わると、ライトプランに戻ります。',
            style: TextStyle(
              fontSize: 11,
              color: Colors.grey[600],
              height: 1.6,
            ),
          ),
          const SizedBox(height: 20),
          const Divider(),
          const SizedBox(height: 12),
          const _RedeemSection(),
          const SizedBox(height: 24),
          SizedBox(
            width: double.infinity,
            height: 54,
            child: ElevatedButton(
              onPressed: () => Navigator.pop(context),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.grey[100],
                foregroundColor: Colors.black54,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(15),
                ),
              ),
              child: const Text(
                '閉じる',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ),
          SizedBox(height: MediaQuery.of(context).padding.bottom),
        ],
      ),
    );
  }
}

// ----------------------------------------------------------------------------
// 招待コードを入力する欄（招待された人用）
// ----------------------------------------------------------------------------
class _RedeemSection extends StatefulWidget {
  const _RedeemSection();

  @override
  State<_RedeemSection> createState() => _RedeemSectionState();
}

class _RedeemSectionState extends State<_RedeemSection> {
  final TextEditingController _controller = TextEditingController();
  bool _loading = true;
  bool _submitting = false;
  String _status =
      ''; // '' = 未入力 / 'pending' = 入力済み・年齢確認待ち / 'rewarded' = 受け取り済み
  String? _error;

  // 💡 入力できるのは登録から7日以内（最終的な判定はサーバーで行う）
  bool get _withinWindow {
    final created = FirebaseAuth.instance.currentUser?.metadata.creationTime;
    if (created == null) return false;
    return DateTime.now().difference(created).inDays < _kInviteRedeemWindowDays;
  }

  @override
  void initState() {
    super.initState();
    _loadStatus();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _loadStatus() async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) {
      setState(() => _loading = false);
      return;
    }
    try {
      final doc = await FirebaseFirestore.instance
          .collection('invites')
          .doc(uid)
          .get()
          .timeout(_kNetworkTimeout);
      final status = doc.data()?['status'];
      if (mounted) {
        setState(() {
          _status = status is String ? status : '';
          _loading = false;
        });
      }
    } catch (e) {
      debugPrint('招待の状態取得エラー: $e');
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _submit() async {
    final code = _controller.text.trim().toUpperCase();
    if (code.isEmpty || _submitting) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final res = await FirebaseFunctions.instanceFor(region: _kFunctionsRegion)
          .httpsCallable(
            'redeemInviteCode',
            options: HttpsCallableOptions(timeout: _kNetworkTimeout),
          )
          .call({'code': code});
      final data = Map<String, dynamic>.from(res.data as Map);
      if (!mounted) return;
      setState(
        () => _status = data['status'] == 'rewarded' ? 'rewarded' : 'pending',
      );
    } on FirebaseFunctionsException catch (e) {
      debugPrint('招待コード入力エラー: ${e.code} ${e.message}');
      if (!mounted) return;
      setState(() {
        _error = switch (e.code) {
          'invalid-argument' ||
          'not-found' ||
          'already-exists' ||
          'failed-precondition' => e.message ?? '招待コードを確認してください',
          _ => '通信に失敗しました。もう一度お試しください',
        };
      });
    } catch (e) {
      debugPrint('招待コード入力エラー: $e');
      if (mounted) setState(() => _error = '通信に失敗しました。もう一度お試しください');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Widget _statusBox(IconData icon, Color color, String text) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(icon, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(fontSize: 13, height: 1.5),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const SizedBox(height: 40);

    if (_status == 'rewarded') {
      return _statusBox(
        Icons.celebration,
        AppColors.point,
        '招待の特典を受け取りました！プレミアムプランをお楽しみください。',
      );
    }
    if (_status == 'pending') {
      return _statusBox(
        Icons.hourglass_top_rounded,
        Colors.orange,
        '招待コードは入力済みです。年齢確認が承認されると、あなたと招待してくれた友達に特典がつきます。',
      );
    }
    // 登録から7日を過ぎた人には、入力欄を出さない
    if (!_withinWindow) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '招待コードをお持ちの方',
          style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _controller,
                enabled: !_submitting,
                maxLength: 8,
                textCapitalization: TextCapitalization.characters,
                decoration: InputDecoration(
                  hintText: '8文字のコード',
                  counterText: '',
                  errorText: _error,
                  filled: true,
                  fillColor: Colors.grey[100],
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            ElevatedButton(
              onPressed: _submitting ? null : _submit,
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.point,
                foregroundColor: Colors.white,
                elevation: 0,
                minimumSize: const Size(72, 48),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              child: _submitting
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Text(
                      '入力',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          '登録から$_kInviteRedeemWindowDays日以内に入力できます（1回のみ）',
          style: TextStyle(fontSize: 11, color: Colors.grey[600]),
        ),
      ],
    );
  }
}

// ----------------------------------------------------------------------------
// 右下で動くハリネズミ（ふわふわ上下に揺れる。タップでポイントの説明）
// ----------------------------------------------------------------------------
class _HedgehogButton extends StatefulWidget {
  const _HedgehogButton({required this.points, required this.onTap});

  final int points;
  final VoidCallback onTap;

  @override
  State<_HedgehogButton> createState() => _HedgehogButtonState();
}

class _HedgehogButtonState extends State<_HedgehogButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: 'ポイントを見る',
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedBuilder(
          animation: _controller,
          builder: (context, child) {
            final double t = _controller.value * 2 * math.pi;
            // ぴょこぴょこ跳ねる＋少し左右に傾く
            final double hop = -(math.sin(t).abs()) * 6;
            final double tilt = math.sin(t) * 0.06;
            // 💡 吹き出しはハリネズミの左に置いて、高さを低くする（バナーのスペースを広くとる）
            return Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                // ポイントの吹き出し
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(14),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x225B8FCF),
                        blurRadius: 8,
                        offset: Offset(0, 3),
                      ),
                    ],
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.stars_rounded,
                        size: 14,
                        color: AppColors.point,
                      ),
                      const SizedBox(width: 3),
                      Text(
                        '${widget.points}pt',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w900,
                          color: AppColors.point,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                Transform.translate(
                  offset: Offset(0, hop),
                  child: Transform.rotate(angle: tilt, child: child),
                ),
              ],
            );
          },
          child: const SizedBox(
            width: 72,
            height: 60,
            child: CustomPaint(painter: _HedgehogPainter()),
          ),
        ),
      ),
    );
  }
}

// ハリネズミの絵（左向き）
class _HedgehogPainter extends CustomPainter {
  const _HedgehogPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final double w = size.width;
    final double h = size.height;
    Offset p(double x, double y) => Offset(x * w, y * h);
    void oval(double cx, double cy, double rx, double ry, Color color) {
      canvas.drawOval(
        Rect.fromCenter(
          center: p(cx, cy),
          width: rx * 2 * w,
          height: ry * 2 * h,
        ),
        Paint()..color = color,
      );
    }

    const double cx = 0.56, cy = 0.6, rx = 0.38, ry = 0.32;

    // 足
    oval(0.36, 0.91, 0.07, 0.045, const Color(0xFFC9A078));
    oval(0.70, 0.91, 0.07, 0.045, const Color(0xFFC9A078));

    // トゲ（背中のギザギザ）
    final path = Path();
    const int n = 10;
    const double a0 = -math.pi * 0.97, a1 = math.pi * 0.18;
    for (var i = 0; i <= n * 2; i++) {
      final double a = a0 + (a1 - a0) * i / (n * 2);
      final double r = i.isOdd ? 1.22 : 1.0;
      final Offset pt = p(cx + rx * r * math.cos(a), cy + ry * r * math.sin(a));
      if (i == 0) {
        path.moveTo(pt.dx, pt.dy);
      } else {
        path.lineTo(pt.dx, pt.dy);
      }
    }
    final Offset b1 = p(cx + rx * 0.2, cy + ry * 0.95);
    final Offset b2 = p(cx - rx * 0.9, cy + ry * 0.5);
    path
      ..lineTo(b1.dx, b1.dy)
      ..lineTo(b2.dx, b2.dy)
      ..close();
    canvas.drawPath(path, Paint()..color = const Color(0xFF8B6A4E));

    // 体
    oval(cx + 0.02, cy + 0.02, rx * 0.86, ry * 0.82, const Color(0xFFA37D5C));

    // 顔・鼻先
    const Color face = Color(0xFFF6E3C8);
    oval(0.33, 0.67, 0.22, 0.21, face);
    oval(0.15, 0.71, 0.12, 0.09, face);
    // 鼻
    oval(0.045, 0.70, 0.04, 0.04, const Color(0xFF463228));
    // 目（白い光つき）
    oval(0.27, 0.61, 0.035, 0.04, const Color(0xFF322823));
    oval(0.26, 0.595, 0.012, 0.012, Colors.white);
    // ほっぺ
    oval(0.31, 0.75, 0.05, 0.035, const Color(0xFFFFAAAA));
    // 耳
    oval(0.43, 0.46, 0.055, 0.055, face);
    oval(0.43, 0.465, 0.03, 0.03, const Color(0xFFFFBEBE));
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// ----------------------------------------------------------------------------
// ポイントの説明シート
// ----------------------------------------------------------------------------
class _PointsSheet extends StatelessWidget {
  const _PointsSheet({required this.points});

  final int points;

  Widget _ruleRow(IconData icon, String title, String value) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: AppColors.point.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Icon(icon, color: AppColors.point, size: 26),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              title,
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.bold,
                color: Colors.black87,
              ),
            ),
          ),
          Text(
            value,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w900,
              color: AppColors.point,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final int remaining = (_kSeasonalThemePoints - points).clamp(
      0,
      _kSeasonalThemePoints,
    );
    final double progress = (points / _kSeasonalThemePoints).clamp(0.0, 1.0);

    return Container(
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.vertical(top: Radius.circular(30)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 40,
            height: 4,
            margin: const EdgeInsets.only(bottom: 16),
            decoration: BoxDecoration(
              color: Colors.grey[300],
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(
            width: 96,
            height: 80,
            child: CustomPaint(painter: _HedgehogPainter()),
          ),
          const SizedBox(height: 8),
          const Text(
            'いまのポイント',
            style: TextStyle(fontSize: 13, color: Colors.black54),
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                '$points',
                style: TextStyle(
                  fontSize: 40,
                  fontWeight: FontWeight.w900,
                  color: AppColors.point,
                ),
              ),
              const SizedBox(width: 4),
              Text(
                'pt',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                  color: AppColors.point,
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),

          // 期間限定の着せ替えまでの進み具合
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
              remaining == 0
                  ? '🎉 期間限定の着せ替え「夢かわ」が使えます！'
                  : '期間限定の着せ替え「夢かわ」まで あと${remaining}pt',
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
            ),
          ),
          if (remaining == 0) ...[
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                'マイページの「着せ替え」から選べます',
                style: TextStyle(fontSize: 11.5, color: Colors.grey[600]),
              ),
            ),
          ],
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 10,
              backgroundColor: Colors.grey[200],
              color: AppColors.point,
            ),
          ),
          const SizedBox(height: 20),

          // ポイントのため方
          const Align(
            alignment: Alignment.centerLeft,
            child: Text(
              'ポイントのため方',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w900),
            ),
          ),
          const SizedBox(height: 10),
          _ruleRow(
            Icons.chat_bubble_outline_rounded,
            '新しい人とトークする（1人につき）',
            '+${_kTalkPoints}pt',
          ),
          _ruleRow(
            Icons.local_fire_department_rounded,
            '毎日ログインする（1日1回）',
            '+${_kLoginPoints}pt',
          ),
          const SizedBox(height: 6),
          _ruleRow(
            Icons.palette_outlined,
            '期間限定の着せ替え「夢かわ」が使える',
            '${_kSeasonalThemePoints}pt',
          ),
          const SizedBox(height: 4),
          Text(
            '※ 同じ相手と何回トークしても、もらえるのは1回（1人）分です。\n'
            '※ ログインのポイントは、1日1回までです。',
            style: TextStyle(
              fontSize: 11,
              color: Colors.grey[600],
              height: 1.6,
            ),
          ),
          const SizedBox(height: 20),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: ElevatedButton(
              onPressed: () => Navigator.pop(context),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.grey[100],
                foregroundColor: Colors.black54,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(15),
                ),
              ),
              child: const Text(
                '閉じる',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ),
          SizedBox(height: MediaQuery.paddingOf(context).bottom),
        ],
      ),
    );
  }
}

// ============================================================================
// はじめての使い方ガイド（横にスワイプして読む4ページ）
// 💡 ほかの画面からも開けるように、外から呼べる関数にしている
// ============================================================================
Future<void> showGuideDialog(BuildContext context) {
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: false,
    barrierColor: Colors.black.withValues(alpha: 0.35),
    transitionDuration: const Duration(milliseconds: 250),
    pageBuilder: (_, __, ___) => const _GuideDialog(),
    transitionBuilder: (_, anim, __, child) => FadeTransition(
      opacity: anim,
      child: ScaleTransition(
        scale: Tween(
          begin: 0.94,
          end: 1.0,
        ).animate(CurvedAnimation(parent: anim, curve: Curves.easeOutCubic)),
        child: child,
      ),
    ),
  );
}

class _GuidePage {
  const _GuidePage({
    required this.icon,
    required this.label,
    required this.title,
    required this.body,
    this.note,
  });
  final IconData icon;
  final String label; // 「STEP 1」など
  final String title;
  final String body;
  final String? note; // 小さな注意書き
}

const List<_GuidePage> _kGuidePages = [
  _GuidePage(
    icon: Icons.person_outline_rounded,
    label: 'STEP 1',
    title: 'プロフィールを設定しよう！',
    body: '写真・自己紹介・好きなことを入れると、\n趣味の合う人に見つけてもらいやすくなります。',
  ),
  _GuidePage(
    icon: Icons.search_rounded,
    label: 'STEP 2',
    title: '検索画面で\n趣味の合う仲間を探そう！',
    body: '「探す」で、キーワードやカテゴリーから\n気になる人を見つけてトークしてみよう。',
    note: '※ トークには年齢確認が必要です',
  ),
  _GuidePage(
    icon: Icons.palette_outlined,
    label: 'お得な情報',
    title: 'ポイントを貯めると\n期間限定の着せ替えが貰えるよ！',
    body: '毎日ログインで ＋3pt、新しい人とトークで ＋5pt。\n50pt 貯まると、期間限定の着せ替えが使えます。',
  ),
  _GuidePage(
    icon: Icons.card_giftcard_rounded,
    label: 'お得な情報',
    title: '友達招待をすると\nプレミアムを1ヶ月無料体験できるよ！',
    body: '招待した友達が年齢確認を完了すると、\nあなたも友達も1ヶ月無料になります。',
    note: '※ 招待コードは、ホームの招待バナーの「詳細」から',
  ),
];

class _GuideDialog extends StatefulWidget {
  const _GuideDialog();

  @override
  State<_GuideDialog> createState() => _GuideDialogState();
}

class _GuideDialogState extends State<_GuideDialog> {
  final PageController _controller = PageController();
  int _page = 0;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  bool get _isLast => _page == _kGuidePages.length - 1;

  void _next() {
    if (_isLast) {
      Navigator.pop(context);
      return;
    }
    _controller.nextPage(
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOut,
    );
  }

  @override
  Widget build(BuildContext context) {
    final Color point = AppColors.point;
    const Color navy = Color(0xFF34507A);
    const Color sub = Color(0xFF8295AE);

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Material(
          color: Colors.white,
          borderRadius: BorderRadius.circular(30),
          clipBehavior: Clip.antiAlias,
          child: SizedBox(
            height: 500,
            child: Column(
              children: [
                // --- 上：スキップ ---
                Align(
                  alignment: Alignment.centerRight,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(0, 8, 8, 0),
                    child: TextButton(
                      onPressed: () => Navigator.pop(context),
                      style: TextButton.styleFrom(foregroundColor: sub),
                      child: Text(_isLast ? '' : 'スキップ'),
                    ),
                  ),
                ),
                // --- ページ（横にスワイプ）---
                Expanded(
                  child: PageView.builder(
                    controller: _controller,
                    itemCount: _kGuidePages.length,
                    onPageChanged: (i) => setState(() => _page = i),
                    itemBuilder: (context, i) {
                      final p = _kGuidePages[i];
                      return Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 24),
                        child: Column(
                          children: [
                            Container(
                              width: 104,
                              height: 104,
                              decoration: BoxDecoration(
                                color: point.withValues(alpha: 0.12),
                                shape: BoxShape.circle,
                              ),
                              child: Icon(p.icon, size: 52, color: point),
                            ),
                            const SizedBox(height: 18),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: point,
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: Text(
                                p.label,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                            const SizedBox(height: 12),
                            Text(
                              p.title,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontSize: 19,
                                height: 1.4,
                                fontWeight: FontWeight.w900,
                                color: navy,
                              ),
                            ),
                            const SizedBox(height: 12),
                            Text(
                              p.body,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontSize: 13.5,
                                height: 1.6,
                                color: Color(0xFF4A5A70),
                              ),
                            ),
                            if (p.note != null) ...[
                              const SizedBox(height: 8),
                              Text(
                                p.note!,
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  fontSize: 11.5,
                                  color: sub,
                                ),
                              ),
                            ],
                          ],
                        ),
                      );
                    },
                  ),
                ),
                // --- 何ページ目か ---
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    for (var i = 0; i < _kGuidePages.length; i++)
                      AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        margin: const EdgeInsets.symmetric(horizontal: 3),
                        width: i == _page ? 18 : 7,
                        height: 7,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(4),
                          color: i == _page
                              ? point
                              : point.withValues(alpha: 0.25),
                        ),
                      ),
                  ],
                ),
                // --- 次へ／はじめる ---
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 16, 24, 22),
                  child: SizedBox(
                    width: double.infinity,
                    height: 52,
                    child: ElevatedButton(
                      onPressed: _next,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: point,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        shape: const StadiumBorder(),
                      ),
                      child: Text(
                        _isLast ? 'はじめる' : '次へ',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
