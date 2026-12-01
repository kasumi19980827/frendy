import 'dart:async';
import 'dart:io' show File;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:matching_app/constants/app_colors.dart';
import 'package:matching_app/screens/profile/profile_setup_screen.dart';
import 'package:matching_app/screens/subscription/subscription_screen.dart';
import 'package:matching_app/screens/talk/talk_screen.dart' hide AppColors;

// ============================================================================
// プロフィール詳細
//
// 💡 いいね・足跡・ブロック・トーク開始は、すべて Cloud Functions 経由で行う。
//    相手のデータをアプリから直接書き換えないことで、なりすましや
//    「上限の数字を自分で0に戻す」といった不正を防ぐ。
// ============================================================================

const Duration _kNetworkTimeout = Duration(seconds: 20);
const String _kFunctionsRegion = 'asia-northeast1';

FirebaseFirestore get _db => FirebaseFirestore.instance;

// ----------------------------------------------------------------------------
// 画面の文字色・影（マイページとそろえる）
// ----------------------------------------------------------------------------
const Color _kNavy = Color(0xFF34507A); // 名前・見出し
const Color _kText = Color(0xFF3F4B5C); // ふつうの文字
const Color _kSubText = Color(0xFF8295AE); // うすい文字
const List<BoxShadow> _kSoftShadow = [
  BoxShadow(color: Color(0x1A5B8FCF), blurRadius: 14, offset: Offset(0, 5)),
];

// 写真1枚（選んだばかりの写真 File、または https のURL）
Widget _photo(Object item, int cacheWidth) {
  Widget broken() => Container(
    color: Colors.grey[200],
    child: const Center(
      child: Icon(Icons.broken_image, size: 36, color: Colors.grey),
    ),
  );
  if (item is File) {
    return Image.file(
      item,
      fit: BoxFit.cover,
      width: double.infinity,
      height: double.infinity,
      cacheWidth: cacheWidth > 0 ? cacheWidth : null,
      errorBuilder: (_, __, ___) => broken(),
    );
  }
  return CachedNetworkImage(
    imageUrl: item as String,
    fit: BoxFit.cover,
    width: double.infinity,
    height: double.infinity,
    memCacheWidth: cacheWidth > 0 ? cacheWidth : null,
    placeholder: (_, __) => Container(color: const Color(0xFFE5F0FC)),
    errorWidget: (_, __, ___) => broken(),
  );
}

HttpsCallable _callable(String name) => FirebaseFunctions.instanceFor(
  region: _kFunctionsRegion,
).httpsCallable(name, options: HttpsCallableOptions(timeout: _kNetworkTimeout));

String _errorMessage(Object e, String fallback) {
  if (e is FirebaseFunctionsException) {
    switch (e.code) {
      case 'failed-precondition':
      case 'not-found':
      case 'invalid-argument':
      case 'permission-denied':
      case 'resource-exhausted':
        return e.message ?? fallback;
      case 'unauthenticated':
        return 'ログインの有効期限が切れました。再度ログインしてください。';
      case 'deadline-exceeded':
      case 'unavailable':
        return '通信状況を確認して、もう一度お試しください。';
    }
  }
  if (e is TimeoutException) return '通信がタイムアウトしました。もう一度お試しください。';
  return fallback;
}

class ProfileDetailScreen extends StatefulWidget {
  final Map<String, dynamic> userData; // 相手の公開プロフィール
  final String userId; // 相手のID

  const ProfileDetailScreen({
    super.key,
    required this.userData,
    required this.userId,
  });

  @override
  State<ProfileDetailScreen> createState() => _ProfileDetailScreenState();
}

class _ProfileDetailScreenState extends State<ProfileDetailScreen> {
  late final String _myId;
  late final bool _isMyProfile;

  // --- サーバーから受け取る状態 ---
  bool _loadingState = true;
  bool _peerExists = true;
  bool _iBlockedPeer = false;
  bool _canInteract = true;
  bool _hasChatHistory = false;
  bool _nameMissing = false;
  int? _monthlyLimit; // null = 無制限
  int _monthlyUsed = 0;

  // --- 操作中フラグ（連打防止） ---
  bool _startingTalk = false;
  bool _togglingLike = false;
  bool _blockBusy = false;

  // --- いいね状態 ---
  Stream<DocumentSnapshot<Map<String, dynamic>>>? _likeStream;
  bool? _optimisticLiked; // ボタンを押した直後の表示用

  bool get _isBlockedRelationship => !_canInteract;

  bool get _isMonthlyLimitReached =>
      _monthlyLimit != null &&
      !_hasChatHistory &&
      _monthlyUsed >= _monthlyLimit!;

  String get _peerName {
    final n = widget.userData['name'];
    return n is String && n.trim().isNotEmpty ? n : 'このユーザー';
  }

  // 💡 https の画像だけを使う（不正な値でクラッシュしないように）
  List<String> get _imageUrls {
    final raw = widget.userData['imageUrls'];
    if (raw is! List) return const [];
    return raw
        .whereType<String>()
        .where((u) => u.startsWith('https://'))
        .toList();
  }

  // 💡 写真のスワイプ用
  final PageController _pageController = PageController();
  int _currentPage = 0;

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _myId = FirebaseAuth.instance.currentUser?.uid ?? '';
    _isMyProfile = _myId.isEmpty || widget.userId == _myId;

    if (_isMyProfile) {
      _loadingState = false;
      return;
    }

    _likeStream = _db
        .collection('users')
        .doc(_myId)
        .collection('likes')
        .doc(widget.userId)
        .snapshots();

    _recordFootprint();
    _loadState();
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

  // ==========================================================================
  // サーバーとのやり取り
  // ==========================================================================

  // 💡 足跡はサーバー側で「同じ相手には10分に1回まで」に制限している
  void _recordFootprint() {
    _callable('recordFootprint').call({'peerId': widget.userId}).catchError((
      e,
    ) {
      debugPrint('足跡の記録に失敗しました: $e');
      return null;
    });
  }

  Future<void> _loadState() async {
    try {
      final res = await _callable(
        'getProfileState',
      ).call({'peerId': widget.userId});
      final d = Map<String, dynamic>.from(res.data as Map);
      if (!mounted) return;
      setState(() {
        _peerExists = d['peerExists'] == true;
        _iBlockedPeer = d['iBlocked'] == true;
        _canInteract = d['canInteract'] == true;
        _hasChatHistory = d['hasChatHistory'] == true;
        _nameMissing = d['nameMissing'] == true;
        final limit = d['monthlyLimit'];
        _monthlyLimit = limit is num ? limit.toInt() : null;
        final used = d['monthlyUsed'];
        _monthlyUsed = used is num ? used.toInt() : 0;
        _loadingState = false;
      });
    } catch (e) {
      debugPrint('プロフィール状態の取得エラー: $e');
      if (!mounted) return;
      // 取得できなかった場合は、ボタンを押したときにサーバーで判定させる
      setState(() => _loadingState = false);
    }
  }

  // --- トーク開始 ---
  Future<void> _startTalk() async {
    if (_startingTalk) return;
    setState(() => _startingTalk = true);

    try {
      final res = await _callable('startTalk').call({'peerId': widget.userId});
      final d = Map<String, dynamic>.from(res.data as Map);
      if (!mounted) return;
      setState(() {
        if (d['consumed'] == true) _monthlyUsed += 1;
        _hasChatHistory = true;
      });
      _navigateToTalkScreen();
    } on FirebaseFunctionsException catch (e) {
      debugPrint('トーク開始エラー: ${e.code} ${e.message}');
      if (!mounted) return;
      if (e.code == 'resource-exhausted') {
        final details = e.details;
        final limit = details is Map && details['limit'] is num
            ? (details['limit'] as num).toInt()
            : (_monthlyLimit ?? 0);
        setState(() => _monthlyUsed = limit);
        _showLimitReachedDialog(limit);
      } else {
        _toast(_errorMessage(e, 'トークを開始できませんでした。'), isError: true);
        if (e.code == 'failed-precondition') _loadState(); // 状態が変わった可能性
      }
    } catch (e) {
      debugPrint('トーク開始エラー: $e');
      _toast(_errorMessage(e, 'トークを開始できませんでした。'), isError: true);
    } finally {
      if (mounted) setState(() => _startingTalk = false);
    }
  }

  void _navigateToTalkScreen() {
    final images = _imageUrls;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => TalkScreen(
          userName: _peerName,
          peerId: widget.userId,
          peerImageUrl: images.isNotEmpty ? images.first : '',
        ),
      ),
    );
  }

  // --- いいね ---
  Future<void> _toggleLike(bool currentlyLiked) async {
    if (_togglingLike || _isBlockedRelationship) return;
    final bool next = !currentlyLiked;

    setState(() {
      _togglingLike = true;
      _optimisticLiked = next; // 押した瞬間に見た目を切り替える
    });

    try {
      await _callable(
        next ? 'likeUser' : 'unlikeUser',
      ).call({'peerId': widget.userId});
    } catch (e) {
      debugPrint('いいね処理エラー: $e');
      if (mounted) setState(() => _optimisticLiked = null); // 元に戻す
      _toast(_errorMessage(e, 'いいねの処理に失敗しました。'), isError: true);
    } finally {
      if (mounted) setState(() => _togglingLike = false);
    }
  }

  // --- ブロック／解除 ---
  Future<void> _toggleBlock({required bool unblock}) async {
    if (_blockBusy) return;
    setState(() => _blockBusy = true);

    try {
      await _callable(
        unblock ? 'unblockUser' : 'blockUser',
      ).call({'peerId': widget.userId});
      if (!mounted) return;
      setState(() {
        _iBlockedPeer = !unblock;
        if (!unblock) {
          _canInteract = false;
          _optimisticLiked = false; // ブロックでいいねも消える
        }
      });
      _toast(unblock ? 'ブロックを解除しました' : 'ブロックしました');
      if (unblock) _loadState(); // 相手側のブロック状況も含めて取り直す
    } catch (e) {
      debugPrint('ブロック処理エラー: $e');
      _toast(_errorMessage(e, '操作に失敗しました。もう一度お試しください。'), isError: true);
    } finally {
      if (mounted) setState(() => _blockBusy = false);
    }
  }

  // ==========================================================================
  // ダイアログ・シート
  // ==========================================================================
  void _showLimitReachedDialog(int limit) {
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text(
          '今月のトーク開始上限に達しました',
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
        ),
        content: Text(
          '現在のプランでは、新しく話しかけられるのは月に$limit人までです。今月はすでに上限に達しています。\n\n'
          '『ライトプラン』（月15人まで）や『プレミアムプラン』（上限なし）に登録すると、もっとたくさんの人と会話を始められます。',
          style: const TextStyle(
            fontSize: 14,
            height: 1.5,
            color: Colors.black54,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text(
              '閉じる',
              style: TextStyle(color: Colors.grey, fontWeight: FontWeight.bold),
            ),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.point,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              elevation: 0,
            ),
            onPressed: () async {
              Navigator.pop(dialogContext);
              await Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const SubscriptionScreen()),
              );
              // 💡 プラン変更後に戻ってきたら、上限を取り直す
              if (mounted) _loadState();
            },
            child: const Text(
              'プラン一覧を見る',
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _showProfileIncompleteDialog() {
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text(
          'プロフィールを設定してください',
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
        ),
        content: const Text(
          'トークを始めるには、まずプロフィールを設定する必要があります。プロフィール編集画面から設定してください。',
          style: TextStyle(fontSize: 14, height: 1.5, color: Colors.black54),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text(
              '閉じる',
              style: TextStyle(color: Colors.grey, fontWeight: FontWeight.bold),
            ),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.point,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              elevation: 0,
            ),
            onPressed: () async {
              Navigator.pop(dialogContext);
              await Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const ProfileSetupScreen()),
              );
              if (mounted) _loadState();
            },
            child: const Text(
              'プロフィールを編集する',
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showReportDialog() async {
    final sent = await showDialog<bool>(
      context: context,
      builder: (_) => _ReportDialog(
        reporterId: _myId,
        peerId: widget.userId,
        peerName: _peerName,
      ),
    );
    if (sent == true) _toast('報告ありがとうございます。運営で確認いたします。');
  }

  void _showBlockConfirmation() {
    final bool unblock = _iBlockedPeer;
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          unblock ? '$_peerName さんのブロックを解除しますか？' : '$_peerName さんをブロック',
        ),
        content: Text(
          unblock
              ? 'ブロックを解除すると、再びお互いのリストに表示されるようになります。'
              : 'ブロックすると、お互いのリストに表示されなくなり、メッセージのやり取りもできなくなります。よろしいですか？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('キャンセル', style: TextStyle(color: Colors.grey)),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              _toggleBlock(unblock: unblock);
            },
            child: Text(
              unblock ? '解除する' : 'ブロックする',
              style: TextStyle(
                color: unblock ? null : Colors.red,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _showMoreActionsSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 40,
                height: 4,
                margin: const EdgeInsets.only(bottom: 20),
                decoration: BoxDecoration(
                  color: Colors.grey[300],
                  borderRadius: BorderRadius.circular(20),
                ),
              ),
              ListTile(
                leading: const Icon(
                  Icons.report_problem_outlined,
                  color: Colors.orange,
                ),
                title: const Text('通報する'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  _showReportDialog();
                },
              ),
              ListTile(
                leading: Icon(
                  _iBlockedPeer ? Icons.person_add_alt : Icons.block,
                  color: Colors.black87,
                ),
                title: Text(_iBlockedPeer ? 'ブロックを解除する' : 'ブロックする'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  _showBlockConfirmation();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ==========================================================================
  // 画面
  // ==========================================================================
  String? _textOf(dynamic value) =>
      _hasValue(value) ? value.toString().trim() : null;

  @override
  Widget build(BuildContext context) {
    final int cacheWidth =
        (MediaQuery.sizeOf(context).width *
                MediaQuery.devicePixelRatioOf(context))
            .round();

    final data = widget.userData;
    final List<Object> images = _imageUrls;
    final Map<String, dynamic> valuesData = data['values'] is Map
        ? Map<String, dynamic>.from(data['values'] as Map)
        : {};
    final List<String> tags = data['tags'] is List
        ? (data['tags'] as List)
              .map((t) => t.toString().trim())
              .where((t) => t.isNotEmpty)
              .toList()
        : const [];

    final String? gender = _textOf(data['gender']);
    final String? location = _textOf(data['location']);
    final String? school = _textOf(data['school']);
    final String? work = _textOf(data['work']);
    final String? bio = _textOf(data['bio']);
    final List<String> categories = _categoriesOf(data['favoriteCategories']);

    final List<Widget> basicInfo = [
      if (gender != null) _infoRow(Icons.wc, '性別', gender),
      if (location != null) _infoRow(Icons.location_on, '居住地', location),
      if (school != null) _infoRow(Icons.school, '学校', school),
      if (work != null) _infoRow(Icons.work, '職業', work),
    ];

    // 💡 着せ替えの背景をしく（PatternBackground はいつも同じ形で使う）
    return PatternBackground(
      child: Scaffold(
        backgroundColor: AppColors.scaffoldBg,
        appBar: AppBar(
          backgroundColor: AppColors.appbarBg,
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
          elevation: 0,
          centerTitle: true,
          iconTheme: const IconThemeData(color: _kNavy),
          title: Text(
            _peerName,
            style: const TextStyle(
              fontWeight: FontWeight.w900,
              fontSize: 19,
              color: _kNavy,
            ),
          ),
          actions: [
            if (!_isMyProfile)
              IconButton(
                icon: const Icon(Icons.more_horiz_rounded, color: _kNavy),
                onPressed: _blockBusy ? null : _showMoreActionsSheet,
                tooltip: 'その他の操作',
              ),
          ],
        ),
        body: SingleChildScrollView(
          padding: EdgeInsets.only(
            bottom: 24 + MediaQuery.of(context).padding.bottom,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildHeader(
                images: images,
                cacheWidth: cacheWidth,
                name: _peerName,
                age: _textOf(data['age']),
                gender: gender,
                location: location,
                fullId: widget.userId,
                onCopyId: () {
                  Clipboard.setData(ClipboardData(text: widget.userId));
                  _toast('ID: ${_shortId(widget.userId)}... をコピーしました');
                },
              ),

              // いいね・トークのボタン
              if (!_isMyProfile) _buildActionButtons(),

              if (!_isMyProfile &&
                  !_loadingState &&
                  (!_peerExists || _isBlockedRelationship))
                _buildNotice(
                  !_peerExists
                      ? 'このユーザーは退会しました'
                      : (_iBlockedPeer
                            ? 'このユーザーをブロックしています'
                            : 'このユーザーとはやり取りできません'),
                ),

              const SizedBox(height: 16),

              if (bio != null || categories.isNotEmpty)
                _buildIntroCard(bio, categories),

              ..._buildSections(
                images: images,
                cacheWidth: cacheWidth,
                tags: tags,
                hobby: _textOf(data['hobby']),
                recentInterest: _textOf(data['recentInterest']),
                idealFriend: _textOf(data['idealFriend']),
                holidayActivity: _textOf(data['holidayActivity']),
                ngThings: _textOf(data['ngThings']),
                basicInfo: basicInfo,
                values: [
                  for (final e in valuesData.entries)
                    if (_hasValue(e.value)) MapEntry(e.key, e.value.toString()),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNotice(String text) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(24, 12, 24, 0),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.9),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          const Icon(Icons.block, size: 18, color: _kSubText),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(fontSize: 12.5, color: _kText),
            ),
          ),
        ],
      ),
    );
  }

  // --- いいね ＋ トーク のボタン（横に2つ並べる）---
  Widget _buildActionButtons() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
      child: Row(
        children: [
          _buildLikeButton(),
          Expanded(child: _buildTalkButton()),
        ],
      ),
    );
  }

  // 💡 いいねボタン：自分の「いいねした」サブコレクションに相手がいるかで表示する
  Widget _buildLikeButton() {
    if (_likeStream == null || _isBlockedRelationship || !_peerExists) {
      return const SizedBox.shrink();
    }
    const Color likeColor = Color(0xFFFF8A80);
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: _likeStream,
      builder: (context, snap) {
        final bool isLiked = _optimisticLiked ?? (snap.data?.exists ?? false);
        return Padding(
          padding: const EdgeInsets.only(right: 10),
          child: Material(
            color: isLiked ? likeColor : Colors.white,
            shape: const StadiumBorder(
              side: BorderSide(color: likeColor, width: 1.5),
            ),
            child: InkWell(
              customBorder: const StadiumBorder(),
              onTap: _togglingLike ? null : () => _toggleLike(isLiked),
              child: SizedBox(
                height: 44,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 18),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        isLiked
                            ? Icons.thumb_up_alt
                            : Icons.thumb_up_alt_outlined,
                        size: 18,
                        color: isLiked ? Colors.white : likeColor,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        isLiked ? 'いいね済み' : 'いいね',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.bold,
                          color: isLiked ? Colors.white : likeColor,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildTalkButton() {
    final bool disabled = !_peerExists || _isBlockedRelationship;

    final String label = !_peerExists
        ? '利用できません'
        : _isBlockedRelationship
        ? '利用できません'
        : _nameMissing
        ? 'プロフィール未設定です'
        : _isMonthlyLimitReached
        ? '今月のトーク開始上限です'
        : 'トークする';

    final VoidCallback? onPressed = disabled || _startingTalk
        ? null
        : _nameMissing
        ? _showProfileIncompleteDialog
        : _isMonthlyLimitReached
        ? () => _showLimitReachedDialog(_monthlyLimit ?? 0)
        : _startTalk;

    final bool grey = disabled || _nameMissing || _isMonthlyLimitReached;

    if (_loadingState) {
      return const SizedBox(
        height: 44,
        child: Center(
          child: SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }

    return SizedBox(
      height: 44,
      child: ElevatedButton(
        onPressed: onPressed,
        style: ElevatedButton.styleFrom(
          backgroundColor: grey ? Colors.grey[400] : AppColors.point,
          disabledBackgroundColor: Colors.grey[400],
          foregroundColor: Colors.white,
          elevation: 0,
          shape: const StadiumBorder(),
          padding: const EdgeInsets.symmetric(horizontal: 14),
        ),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _startingTalk
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(
                      Icons.chat_bubble_outline_rounded,
                      size: 18,
                      color: Colors.white,
                    ),
              const SizedBox(width: 6),
              Text(
                label,
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                  fontSize: 14.5,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // --- ヘルパー ---
  bool _hasValue(dynamic value) {
    if (value == null) return false;
    final s = value.toString().trim();
    return s.isNotEmpty && s != '未設定' && s != '未入力';
  }

  String _shortId(String id) => id.length >= 8 ? id.substring(0, 8) : id;

  // ==========================================================================
  // 見た目の部品（マイページと同じ、白い角丸カードのデザイン）
  // ==========================================================================

  // 白い角丸のカード（左上にアイコン＋見出し）
  Widget _card({
    required IconData icon,
    required String title,
    required Widget child,
    Widget? trailing,
  }) {
    final Color point = AppColors.point;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.93),
        borderRadius: BorderRadius.circular(24),
        boxShadow: _kSoftShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 20, color: point),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w900,
                    color: point,
                  ),
                ),
              ),
              if (trailing != null) trailing,
            ],
          ),
          const SizedBox(height: 10),
          child,
        ],
      ),
    );
  }

  // 文章だけのカード（好きなこと・最近ハマっていること など）
  Widget _textCard(IconData icon, String title, String text) {
    return _card(
      icon: icon,
      title: title,
      child: Text(
        text,
        style: const TextStyle(fontSize: 14.5, height: 1.6, color: _kText),
      ),
    );
  }

  // 水色の丸いラベル（タグ・好きなカテゴリー）
  Widget _chip(String label) {
    final Color point = AppColors.point;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      decoration: BoxDecoration(
        color: point.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.bold,
          color: point,
        ),
      ),
    );
  }

  Widget _chips(List<String> labels) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: labels.map(_chip).toList(),
    );
  }

  // 基本情報・価値観シートの1行（上に項目名、下に中身）
  Widget _infoRow(IconData icon, String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(icon, size: 18, color: AppColors.point),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: _kSubText,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  value,
                  style: const TextStyle(fontSize: 14.5, color: _kText),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // 自己紹介 ＋ 好きなこと（好きなカテゴリー）のカード
  Widget _buildIntroCard(String? bio, List<String> categories) {
    final Color point = AppColors.point;
    Widget title(IconData icon, String text) => Row(
      children: [
        Icon(icon, size: 20, color: point),
        const SizedBox(width: 8),
        Text(
          text,
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w900,
            color: point,
          ),
        ),
      ],
    );

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.93),
        borderRadius: BorderRadius.circular(24),
        boxShadow: _kSoftShadow,
      ),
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
                if (bio != null) ...[
                  title(Icons.auto_awesome_outlined, '自己紹介'),
                  const SizedBox(height: 8),
                  Padding(
                    padding: const EdgeInsets.only(right: 24),
                    child: Text(
                      bio,
                      style: const TextStyle(
                        fontSize: 14.5,
                        height: 1.6,
                        color: _kText,
                      ),
                    ),
                  ),
                ],
                if (bio != null && categories.isNotEmpty)
                  const SizedBox(height: 16),
                if (categories.isNotEmpty) ...[
                  title(Icons.star_rounded, '好きなこと'),
                  const SizedBox(height: 10),
                  Padding(
                    padding: const EdgeInsets.only(right: 28),
                    child: _chips(categories),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  // いちばん上：大きな写真（スワイプ）・名前・年齢・ID
  Widget _buildHeader({
    required List<Object> images,
    required int cacheWidth,
    required String name,
    required String? age,
    required String? gender,
    required String? location,
    required String fullId,
    required VoidCallback onCopyId,
  }) {
    final List<String> sub = [
      if (age != null) '$age歳',
      if (location != null) location,
    ];
    // 💡 画面の横幅いっぱいの正方形
    final double size = MediaQuery.sizeOf(context).width;

    return SizedBox(
      width: double.infinity,
      child: Column(
        children: [
              // 💡 大きな写真（複数枚あるときは左右にスワイプ）
              SizedBox(
                width: size,
                height: size,
                // 💡 上下の角を少し丸くする
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(24),
                  child: Stack(
                    children: [
                      PageView.builder(
                        controller: _pageController,
                        itemCount: images.isEmpty ? 1 : images.length,
                        onPageChanged: (i) => setState(() => _currentPage = i),
                        itemBuilder: (context, i) {
                          if (images.isEmpty) {
                            return Container(
                              color: Colors.grey[200],
                              child: Icon(
                                Icons.person,
                                size: 100,
                                color: Colors.grey[400],
                              ),
                            );
                          }
                          return _photo(images[i], cacheWidth);
                        },
                      ),
                      // 何枚目かの点
                      if (images.length > 1)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 14,
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: List.generate(
                              images.length,
                              (i) => AnimatedContainer(
                                duration: const Duration(milliseconds: 200),
                                margin: const EdgeInsets.symmetric(
                                  horizontal: 3,
                                ),
                                width: _currentPage == i ? 18 : 8,
                                height: 8,
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(4),
                                  color: _currentPage == i
                                      ? Colors.white
                                      : Colors.white.withValues(alpha: 0.55),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),
              // 名前 ＋ 性別
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 32),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w900,
                          color: _kNavy,
                        ),
                      ),
                    ),
                    if (gender != null) ...[
                      const SizedBox(width: 8),
                      _GenderBadge(gender: gender),
                    ],
                  ],
                ),
              ),
              if (sub.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  sub.join('・'),
                  style: const TextStyle(fontSize: 14, color: _kText),
                ),
              ],
              // ID（タップでコピー）
              if (fullId.isNotEmpty)
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: onCopyId,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'ID: ${fullId.length >= 8 ? fullId.substring(0, 8) : fullId}',
                          style: const TextStyle(
                            color: _kSubText,
                            fontSize: 12,
                          ),
                        ),
                        const SizedBox(width: 4),
                        const Icon(Icons.copy, size: 12, color: _kSubText),
                      ],
                    ),
                  ),
                ),
        ],
      ),
    );
  }

  // 下の項目（タグ・写真・好きなこと…価値観シート）をまとめて作る
  List<Widget> _buildSections({
    required List<Object> images,
    required int cacheWidth,
    required List<String> tags,
    required String? hobby,
    required String? recentInterest,
    required String? idealFriend,
    required String? holidayActivity,
    required String? ngThings,
    required List<Widget> basicInfo,
    required List<MapEntry<String, String>> values,
  }) {
    return [
      if (tags.isNotEmpty)
        _card(icon: Icons.sell_rounded, title: 'タグ', child: _chips(tags)),
      if (hobby != null)
        _textCard(Icons.favorite_rounded, '好きなこと', hobby),
      if (recentInterest != null)
        _textCard(
          Icons.local_fire_department_rounded,
          '最近ハマっていること',
          recentInterest,
        ),
      if (idealFriend != null)
        _textCard(Icons.group_rounded, 'どんな友達が欲しい？', idealFriend),
      if (holidayActivity != null)
        _textCard(Icons.wb_sunny_rounded, '休日の過ごし方', holidayActivity),
      if (ngThings != null)
        _textCard(Icons.block_rounded, 'NGなこと・苦手なこと', ngThings),
      if (basicInfo.isNotEmpty)
        _card(
          icon: Icons.person_rounded,
          title: '基本情報',
          child: Column(children: basicInfo),
        ),
      if (values.isNotEmpty)
        _card(
          icon: Icons.checklist_rounded,
          title: 'ライフスタイル・価値観シート',
          child: Column(
            children: [
              for (final e in values)
                _infoRow(Icons.check_circle_outline, e.key, e.value),
            ],
          ),
        ),
    ];
  }

  // 好きなカテゴリーを、プロフィール編集の選択肢と同じ順番で取り出す
  List<String> _categoriesOf(dynamic raw) {
    final Set<String> chosen = raw is List
        ? raw.whereType<String>().toSet()
        : <String>{};
    return kFavoriteCategories.where(chosen.contains).toList();
  }
}

// ----------------------------------------------------------------------------
// 性別バッジ
// ----------------------------------------------------------------------------
class _GenderBadge extends StatelessWidget {
  const _GenderBadge({required this.gender});
  final String gender;

  @override
  Widget build(BuildContext context) {
    final Color base = gender == '男性'
        ? Colors.blue
        : (gender == '女性' ? Colors.pink : Colors.grey);
    final IconData icon = gender == '男性'
        ? Icons.male
        : (gender == '女性' ? Icons.female : Icons.transgender);

    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: base.withValues(alpha: 0.15),
        shape: BoxShape.circle,
      ),
      child: Icon(icon, color: base, size: 16),
    );
  }
}

// ----------------------------------------------------------------------------
// 通報ダイアログ（二重送信防止・同じ相手への連投防止つき）
// ----------------------------------------------------------------------------
class _ReportDialog extends StatefulWidget {
  const _ReportDialog({
    required this.reporterId,
    required this.peerId,
    required this.peerName,
  });

  final String reporterId;
  final String peerId;
  final String peerName;

  @override
  State<_ReportDialog> createState() => _ReportDialogState();
}

class _ReportDialogState extends State<_ReportDialog> {
  final TextEditingController _controller = TextEditingController();
  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final reason = _controller.text.trim();
    if (reason.isEmpty || _submitting) return;

    setState(() {
      _submitting = true;
      _error = null;
    });

    try {
      await _db
          .collection('reports')
          .doc('${widget.reporterId}_${widget.peerId}')
          .set({
            'reporterId': widget.reporterId,
            'reportedId': widget.peerId,
            'reason': reason,
            'createdAt': FieldValue.serverTimestamp(),
          })
          .timeout(_kNetworkTimeout);
      if (mounted) Navigator.pop(context, true);
    } on FirebaseException catch (e) {
      debugPrint('通報送信エラー: $e');
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = e.code == 'permission-denied'
            ? 'このユーザーは既に通報済みです。'
            : '通報の送信に失敗しました。もう一度お試しください。';
      });
    } catch (e) {
      debugPrint('通報送信エラー: $e');
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = _errorMessage(e, '通報の送信に失敗しました。もう一度お試しください。');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: Colors.white,
      surfaceTintColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      title: Text(
        '${widget.peerName} さんを通報',
        textAlign: TextAlign.center,
        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text(
            '不適切な言動や規約違反がありましたか？\n理由を詳しく教えてください。',
            style: TextStyle(fontSize: 12, color: Colors.grey, height: 1.5),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 20),
          TextField(
            controller: _controller,
            enabled: !_submitting,
            maxLines: 4,
            maxLength: 500,
            style: const TextStyle(fontSize: 14),
            decoration: InputDecoration(
              hintText: '通報理由を入力...',
              filled: true,
              fillColor: Colors.grey[50],
              contentPadding: const EdgeInsets.all(16),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(16),
                borderSide: BorderSide(color: Colors.grey[200]!),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(16),
                borderSide: const BorderSide(
                  color: Colors.redAccent,
                  width: 1.5,
                ),
              ),
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(
              _error!,
              style: const TextStyle(color: Colors.redAccent, fontSize: 12),
            ),
          ],
        ],
      ),
      actionsPadding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
      actions: [
        Row(
          children: [
            Expanded(
              child: TextButton(
                onPressed: _submitting
                    ? null
                    : () => Navigator.pop(context, false),
                child: const Text(
                  'キャンセル',
                  style: TextStyle(
                    color: Colors.grey,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: ElevatedButton(
                onPressed: _submitting ? null : _submit,
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.redAccent,
                  foregroundColor: Colors.white,
                  disabledBackgroundColor: Colors.grey[300],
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
                        '通報する',
                        style: TextStyle(fontWeight: FontWeight.bold),
                      ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}