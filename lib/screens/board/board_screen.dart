import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:matching_app/constants/app_colors.dart';
import 'package:matching_app/constants/ng_words.dart';
import 'package:matching_app/screens/profile/profile_detail_screen.dart';

// ============================================================================
// 広場（みんなの掲示板）
//
// 置き場所：lib/screens/board/board_screen.dart
//
// Firestore の形：
//   board_threads/{話題ID}
//     title         : String     … 話題のタイトル（1〜50文字）
//     authorId      : String     … 作った人のユーザーID
//     createdAt     : Timestamp  … 作った時刻
//     commentCount  : int        … コメント数（サーバーが数える）
//     lastCommentAt : Timestamp  … 最後にコメントされた時刻（サーバーが書く）
//   board_threads/{話題ID}/board_comments/{コメントID}
//     text      : String     … コメント（1〜500文字）
//     authorId  : String
//     createdAt : Timestamp
//
// 💡 5万人対策
//   ・話題の一覧は新しい順に30件ずつ読む（リアルタイム監視しない＝読み取りが少ない）
//   ・一覧に読み込むのは最大600件まで（スマホのメモリを使いすぎない）
//   ・話題を見て戻ってきても、一覧を読み直さない（削除したときだけ一覧から外す）
//   ・ブロック一覧（最大2000件）は10分に1回だけ読み直す
//     （以前は引っぱって更新するたびに読んでいて、読み取り料金がかさんでいた）
//   ・コメントは新しい順に50件ずつ（話題を開いている間だけリアルタイム）
//   ・コメント数はサーバー（Cloud Functions）が数える（アプリからは書き換えられない）
//
// 💡 安全対策（セキュリティルールでも同じことを確認している）
//   ・投稿できるのは年齢確認済みで、利用停止中でない人だけ
//   ・恋愛・出会い目的の言葉は投稿できない
//   ・連続投稿の防止：話題は60秒に1回、コメントは5秒に1回まで
//   ・タイトルは1行だけ。コメントの空行は2行までにまとめる（画面を埋める荒らし対策）
//   ・同じ投稿への通報は1人1回まで（通報の連打を防ぐ）
//   ・ブロックした人・された人の投稿は表示しない
// ============================================================================

const int _kThreadPageSize = 30;
const int _kCommentPageSize = 50;
const int _kMaxCommentsLoaded = 500;
const int _kTitleMax = 50;
const int _kCommentMax = 500;
const int _kMaxRelations = 1000;
const int _kMaxThreadsLoaded = 600; // 一覧に読み込む話題の上限
const Duration _kRelationsRefresh = Duration(minutes: 10); // ブロック一覧を読み直す間隔
const Duration _kNetworkTimeout = Duration(seconds: 20);

// 💡 タイトルは改行なしの1行にする
String _cleanTitle(String raw) => raw.replaceAll(RegExp(r'\s+'), ' ').trim();

// 💡 コメントは、3行以上続く空行を2行にまとめる（空行で画面を埋める荒らし対策）
String _cleanComment(String raw) =>
    raw.replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();

FirebaseFirestore get _db => FirebaseFirestore.instance;

String _shortId(String id) => id.length >= 8 ? id.substring(0, 8) : id;

String _formatDate(DateTime? d) {
  if (d == null) return '';
  final now = DateTime.now();
  final diff = now.difference(d);
  if (diff.inMinutes < 1) return 'たった今';
  if (diff.inHours < 1) return '${diff.inMinutes}分前';
  if (diff.inDays < 1) return '${diff.inHours}時間前';
  if (diff.inDays < 7) return '${diff.inDays}日前';
  if (d.year == now.year) return '${d.month}/${d.day}';
  return '${d.year}/${d.month}/${d.day}';
}

DateTime? _dateOf(Object? v) => v is Timestamp ? v.toDate() : null;

// ----------------------------------------------------------------------------
// 自分の情報（年齢確認・ブロック関係）を、広場の画面どうしで使い回す
// ----------------------------------------------------------------------------
class _Me {
  _Me._();
  static final _Me instance = _Me._();

  String get uid => FirebaseAuth.instance.currentUser?.uid ?? '';
  bool verified = false;
  final Set<String> hidden = {}; // ブロックした人・された人
  Future<void>? _loading;
  String? _loadedFor;
  DateTime? _loadedAt;

  /// 自分の情報を読む。
  /// 💡 すでに読んでいて10分たっていなければ、読み直さない（読み取り料金の節約）
  ///    force: true のときは、10分たっていなくても読み直す
  Future<void> load({bool force = false}) {
    final fresh =
        _loadedAt != null &&
        DateTime.now().difference(_loadedAt!) < _kRelationsRefresh;
    if (!force && _loading != null && _loadedFor == uid && fresh) {
      return _loading!;
    }
    _loadedFor = uid;
    return _loading = _load();
  }

  /// 年齢確認の状態だけを読み直す（1件だけなので軽い）
  Future<void> refreshVerified() async {
    final id = uid;
    if (id.isEmpty) return;
    try {
      final doc = await _db
          .collection('users')
          .doc(id)
          .get()
          .timeout(_kNetworkTimeout);
      verified = doc.data()?['ageVerified'] == 'verified';
    } catch (e) {
      debugPrint('広場：年齢確認の状態の取得エラー: $e');
    }
  }

  Future<void> _load() async {
    final id = uid;
    if (id.isEmpty) return;
    try {
      final me = _db.collection('users').doc(id);
      final res = await Future.wait([
        me.get(),
        me.collection('blocks').limit(_kMaxRelations).get(),
        me.collection('blockedBy').limit(_kMaxRelations).get(),
      ]).timeout(_kNetworkTimeout);
      final doc = res[0] as DocumentSnapshot<Map<String, dynamic>>;
      verified = doc.data()?['ageVerified'] == 'verified';
      hidden
        ..clear()
        ..addAll((res[1] as QuerySnapshot).docs.map((d) => d.id))
        ..addAll((res[2] as QuerySnapshot).docs.map((d) => d.id));
      _loadedAt = DateTime.now();
    } catch (e) {
      debugPrint('広場：自分の情報の取得エラー: $e');
      _loading = null; // 次に開いたときにもう一度読む
      _loadedAt = null;
    }
  }
}

void _toast(BuildContext context, String message, {bool isError = false}) {
  ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
        backgroundColor: isError ? Colors.redAccent : null,
      ),
    );
}

// 年齢確認がまだの人への案内
void _showVerifyNotice(BuildContext context) {
  showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      title: const Text(
        '年齢確認が必要です',
        style: TextStyle(fontWeight: FontWeight.bold),
      ),
      content: const Text(
        '広場に投稿するには、年齢確認が必要です。\nマイページの「年齢確認・本人確認」から手続きできます。',
        style: TextStyle(height: 1.5),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('OK'),
        ),
      ],
    ),
  );
}

// 💡 投稿してよいか確認する。年齢確認がまだに見えたら、最新の状態を1件だけ読み直す
//    （アプリを開いている間に承認された人が、投稿できないままにならないように）
Future<bool> _ensureCanPost(BuildContext context) async {
  await _Me.instance.load();
  if (!_Me.instance.verified) await _Me.instance.refreshVerified();
  if (!context.mounted) return false;
  if (!_Me.instance.verified) {
    _showVerifyNotice(context);
    return false;
  }
  return true;
}

// 投稿の失敗理由をわかりやすく
String _postErrorMessage(Object e, {required bool isThread}) {
  if (e is FirebaseException && e.code == 'permission-denied') {
    return isThread
        ? '投稿できませんでした。話題の作成は1分に1回までです。'
              '時間をおいても投稿できない場合は、禁止の言葉が入っていないか、利用制限を受けていないかご確認ください。'
        : '送信できませんでした。コメントは5秒に1回までです。'
              '時間をおいても送れない場合は、禁止の言葉が入っていないか、利用制限を受けていないかご確認ください。';
  }
  if (e is TimeoutException) return '通信がタイムアウトしました。もう一度お試しください。';
  return '投稿に失敗しました。もう一度お試しください。';
}

// ============================================================================
// 広場（話題の一覧）
// ============================================================================
class BoardScreen extends StatefulWidget {
  const BoardScreen({super.key});

  @override
  State<BoardScreen> createState() => _BoardScreenState();
}

class _BoardScreenState extends State<BoardScreen> {
  final List<QueryDocumentSnapshot<Map<String, dynamic>>> _threads = [];
  DocumentSnapshot<Map<String, dynamic>>? _cursor;
  bool _loading = false;
  bool _hasMore = true;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    setState(() {
      _threads.clear();
      _cursor = null;
      _hasMore = true;
      _failed = false;
    });
    // 💡 ブロック一覧は10分以内に読んでいれば使い回す
    await _Me.instance.load();
    await _loadMore();
  }

  Future<void> _loadMore() async {
    if (_loading || !_hasMore) return;
    if (_threads.length >= _kMaxThreadsLoaded) {
      setState(() => _hasMore = false);
      return;
    }
    setState(() => _loading = true);
    try {
      Query<Map<String, dynamic>> q = _db
          .collection('board_threads')
          .orderBy('createdAt', descending: true)
          .limit(_kThreadPageSize);
      final c = _cursor;
      if (c != null) q = q.startAfterDocument(c);
      final snap = await q.get().timeout(_kNetworkTimeout);
      if (!mounted) return;
      setState(() {
        if (snap.docs.isNotEmpty) _cursor = snap.docs.last;
        _hasMore = snap.docs.length >= _kThreadPageSize;
        _threads.addAll(snap.docs);
        _failed = false;
      });
    } catch (e) {
      debugPrint('広場の読み込みエラー: $e');
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _openCreateDialog() async {
    if (!await _ensureCanPost(context) || !mounted) return;
    final created = await showDialog<bool>(
      context: context,
      builder: (_) => const _CreateThreadDialog(),
    );
    if (created == true && mounted) {
      _toast(context, '話題を作成しました');
      _reload();
    }
  }

  Future<void> _openThread(
    QueryDocumentSnapshot<Map<String, dynamic>> doc,
  ) async {
    final deleted = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => BoardThreadScreen(threadId: doc.id)),
    );
    // 💡 戻ってきても一覧は読み直さない（5万人だと読み取りが膨らむため）。
    //    話題を削除したときだけ、一覧から外す。最新にしたいときは下に引っぱって更新する
    if (deleted == true && mounted) {
      setState(() => _threads.removeWhere((d) => d.id == doc.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final visible = _threads.where((d) {
      final author = d.data()['authorId'];
      return author is String && !_Me.instance.hidden.contains(author);
    }).toList();

    return PatternBackground(
      child: Scaffold(
        backgroundColor: AppColors.hasPattern
            ? Colors.transparent
            : AppColors.gley,
        appBar: AppBar(
          backgroundColor: AppColors.appbarBg,
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
          title: Text(
            '広場',
            style: TextStyle(fontWeight: FontWeight.bold, color: Colors.black),
          ),
          centerTitle: true,
          elevation: 0,
        ),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: _openCreateDialog,
          backgroundColor: AppColors.point,
          foregroundColor: Colors.white,
          icon: const Icon(Icons.add),
          label: const Text(
            '新しい話題',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
        ),
        body: RefreshIndicator(
          // 💡 引っぱって更新したときは、ブロック一覧も読み直す（10分に1回まで）
          onRefresh: _reload,
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
            children: [
              Text(
                'みんなの話題から、新しい友達を見つけよう',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: AppColors.txt),
              ),
              const SizedBox(height: 12),

              // --- 大きな掲示板 ---
              Container(
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: AppColors.bgblue, width: 1.5),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.04),
                      blurRadius: 10,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  children: [
                    // 掲示板の見出し
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        vertical: 12,
                        horizontal: 16,
                      ),
                      color: AppColors.bgblue,
                      child: Row(
                        children: [
                          Icon(Icons.campaign, color: AppColors.point),
                          const SizedBox(width: 8),
                          Text(
                            'みんなの掲示板',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 16,
                              color: AppColors.appbarText,
                            ),
                          ),
                        ],
                      ),
                    ),
                    _buildBoardBody(visible),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBoardBody(
    List<QueryDocumentSnapshot<Map<String, dynamic>>> visible,
  ) {
    if (_threads.isEmpty && _loading) {
      return const Padding(
        padding: EdgeInsets.all(40),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_threads.isEmpty && _failed) {
      return Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          children: [
            const Text('読み込みに失敗しました', style: TextStyle(color: Colors.grey)),
            TextButton(onPressed: _reload, child: const Text('再読み込み')),
          ],
        ),
      );
    }
    if (visible.isEmpty && !_hasMore) {
      return const Padding(
        padding: EdgeInsets.all(40),
        child: Text(
          'まだ話題がありません。\n右下の「新しい話題」から作ってみましょう！',
          textAlign: TextAlign.center,
          style: TextStyle(color: Colors.grey, height: 1.6),
        ),
      );
    }

    return Column(
      children: [
        for (var i = 0; i < visible.length; i++) ...[
          _ThreadRow(doc: visible[i], onTap: () => _openThread(visible[i])),
          if (i != visible.length - 1)
            Divider(
              height: 1,
              indent: 16,
              endIndent: 16,
              color: Colors.grey[200],
            ),
        ],
        if (_hasMore)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: _loading
                ? const Padding(
                    padding: EdgeInsets.all(8),
                    child: SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                : TextButton(
                    onPressed: _loadMore,
                    child: Text(
                      'もっと見る',
                      style: TextStyle(color: AppColors.point),
                    ),
                  ),
          ),
      ],
    );
  }
}

// 掲示板の1行（タイトル・コメント数・日時）
class _ThreadRow extends StatelessWidget {
  const _ThreadRow({required this.doc, required this.onTap});

  final QueryDocumentSnapshot<Map<String, dynamic>> doc;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final d = doc.data();
    final title = d['title'] is String ? d['title'] as String : '';
    final count = d['commentCount'] is num
        ? (d['commentCount'] as num).toInt()
        : 0;
    final created = _dateOf(d['createdAt']);

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _formatDate(created),
                    style: const TextStyle(fontSize: 11, color: Colors.grey),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Icon(Icons.chat_bubble_outline, size: 16, color: AppColors.point),
            const SizedBox(width: 4),
            Text(
              count > 999 ? '999+' : '$count',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.bold,
                color: AppColors.point,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ----------------------------------------------------------------------------
// 新しい話題を作るダイアログ
// ----------------------------------------------------------------------------
class _CreateThreadDialog extends StatefulWidget {
  const _CreateThreadDialog();

  @override
  State<_CreateThreadDialog> createState() => _CreateThreadDialogState();
}

class _CreateThreadDialogState extends State<_CreateThreadDialog> {
  final TextEditingController _controller = TextEditingController();
  bool _sending = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final title = _cleanTitle(_controller.text);
    if (title.isEmpty || _sending) return;
    if (title.length > _kTitleMax) {
      setState(() => _error = 'タイトルは$_kTitleMax文字以内にしてください');
      return;
    }
    final ng = findNgInProfile(title);
    if (ng != null) {
      setState(() => _error = '「$ng」を含む話題は作れません（友達作り専用のため）');
      return;
    }
    final uid = _Me.instance.uid;
    if (uid.isEmpty) return;

    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      // 💡 話題の作成と「最後に作った時刻」を同時に書く（連続投稿をルールで防ぐため）
      final batch = _db.batch();
      batch.set(_db.collection('board_threads').doc(), {
        'title': title,
        'authorId': uid,
        'createdAt': FieldValue.serverTimestamp(),
        'commentCount': 0,
        'lastCommentAt': FieldValue.serverTimestamp(),
      });
      batch.set(_db.collection('rate_limits').doc(uid), {
        'lastThreadAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
      await batch.commit().timeout(_kNetworkTimeout);
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      debugPrint('話題の作成エラー: $e');
      if (mounted) {
        setState(() {
          _sending = false;
          _error = _postErrorMessage(e, isThread: true);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      title: const Text(
        '新しい話題を作る',
        textAlign: TextAlign.center,
        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _controller,
            enabled: !_sending,
            autofocus: true,
            maxLength: _kTitleMax,
            maxLines: 2,
            // 💡 タイトルは1行（改行キーで決定）
            keyboardType: TextInputType.text,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              hintText: '例：おすすめのカフェ教えて！',
              filled: true,
              fillColor: Colors.grey[50],
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide(color: Colors.grey[300]!),
              ),
            ),
          ),
          const Text(
            '※ 恋人募集・出会い目的などの話題は作れません',
            style: TextStyle(fontSize: 11, color: Colors.grey),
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
      actions: [
        TextButton(
          onPressed: _sending ? null : () => Navigator.pop(context, false),
          child: const Text('キャンセル', style: TextStyle(color: Colors.grey)),
        ),
        ElevatedButton(
          onPressed: _sending ? null : _submit,
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.point,
            foregroundColor: Colors.white,
            shape: const StadiumBorder(),
          ),
          child: _sending
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                )
              : const Text(
                  '作成する',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
        ),
      ],
    );
  }
}

// ============================================================================
// 話題のページ（タイトル・作成者ID・コメント）
// ============================================================================
class BoardThreadScreen extends StatefulWidget {
  const BoardThreadScreen({super.key, required this.threadId});

  final String threadId;

  @override
  State<BoardThreadScreen> createState() => _BoardThreadScreenState();
}

class _BoardThreadScreenState extends State<BoardThreadScreen> {
  late final DocumentReference<Map<String, dynamic>> _threadRef = _db
      .collection('board_threads')
      .doc(widget.threadId);

  final TextEditingController _controller = TextEditingController();
  final ScrollController _scroll = ScrollController();

  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _threadSub;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _commentsSub;

  Map<String, dynamic>? _thread;
  bool _threadMissing = false;
  List<QueryDocumentSnapshot<Map<String, dynamic>>> _comments = [];
  int _limit = _kCommentPageSize;
  bool _hasMore = false;
  bool _commentsLoaded = false;
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    _Me.instance.load();
    _threadSub = _threadRef.snapshots().listen((snap) {
      if (!mounted) return;
      setState(() {
        _thread = snap.data();
        _threadMissing = !snap.exists;
      });
    }, onError: (Object e) => debugPrint('話題の取得エラー: $e'));
    _subscribeComments();
  }

  @override
  void dispose() {
    _threadSub?.cancel();
    _commentsSub?.cancel();
    _controller.dispose();
    _scroll.dispose();
    super.dispose();
  }

  // 💡 新しい順に _limit 件だけ監視する（古いコメントはボタンで追加で読む）
  void _subscribeComments() {
    _commentsSub?.cancel();
    _commentsSub = _threadRef
        .collection('board_comments')
        .orderBy('createdAt', descending: true)
        .limit(_limit)
        .snapshots()
        .listen(
          (snap) {
            if (!mounted) return;
            setState(() {
              _comments = snap.docs;
              _commentsLoaded = true;
              _hasMore =
                  snap.docs.length >= _limit && _limit < _kMaxCommentsLoaded;
            });
          },
          onError: (Object e) {
            debugPrint('コメントの取得エラー: $e');
            if (mounted) setState(() => _commentsLoaded = true);
          },
        );
  }

  void _loadOlder() {
    setState(() {
      _limit = (_limit + _kCommentPageSize).clamp(
        _kCommentPageSize,
        _kMaxCommentsLoaded,
      );
    });
    _subscribeComments();
  }

  Future<void> _send() async {
    final text = _cleanComment(_controller.text);
    if (text.isEmpty || _sending) return;
    if (text.length > _kCommentMax) {
      _toast(context, 'コメントは$_kCommentMax文字以内にしてください', isError: true);
      return;
    }

    if (!await _ensureCanPost(context) || !mounted) return;
    final ng = findNgInMessage(text);
    if (ng != null) {
      _toast(context, '「$ng」を含むコメントは送れません（友達作り専用のため）', isError: true);
      return;
    }
    final uid = _Me.instance.uid;

    setState(() => _sending = true);
    try {
      final batch = _db.batch();
      batch.set(_threadRef.collection('board_comments').doc(), {
        'text': text,
        'authorId': uid,
        'createdAt': FieldValue.serverTimestamp(),
      });
      batch.set(_db.collection('rate_limits').doc(uid), {
        'lastCommentAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
      await batch.commit().timeout(_kNetworkTimeout);
      if (!mounted) return;
      _controller.clear();
      FocusScope.of(context).unfocus();
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent + 200,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
    } catch (e) {
      debugPrint('コメント送信エラー: $e');
      if (mounted)
        _toast(context, _postErrorMessage(e, isThread: false), isError: true);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  // 作成者のプロフィールを開く
  Future<void> _openProfile(String userId) async {
    if (userId.isEmpty) return;
    try {
      final doc = await _db
          .collection('users')
          .doc(userId)
          .get()
          .timeout(_kNetworkTimeout);
      if (!mounted) return;
      if (!doc.exists) {
        _toast(context, 'このユーザーは退会しました');
        return;
      }
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) =>
              ProfileDetailScreen(userData: doc.data() ?? {}, userId: userId),
        ),
      );
    } catch (e) {
      debugPrint('プロフィール取得エラー: $e');
      if (mounted) _toast(context, 'プロフィールを開けませんでした', isError: true);
    }
  }

  // 通報・削除のメニュー（話題・コメント共通）
  void _showMenu({required String authorId, String? commentId}) {
    final bool mine = authorId == _Me.instance.uid;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            if (mine)
              ListTile(
                leading: const Icon(
                  Icons.delete_outline,
                  color: Colors.redAccent,
                ),
                title: Text(commentId == null ? 'この話題を削除する' : 'このコメントを削除する'),
                onTap: () {
                  Navigator.pop(sheet);
                  _confirmDelete(commentId: commentId);
                },
              )
            else
              ListTile(
                leading: const Icon(
                  Icons.report_problem_outlined,
                  color: Colors.orange,
                ),
                title: Text(commentId == null ? 'この話題を通報する' : 'このコメントを通報する'),
                onTap: () {
                  Navigator.pop(sheet);
                  _report(authorId: authorId, commentId: commentId);
                },
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmDelete({String? commentId}) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(commentId == null ? '話題を削除しますか？' : 'コメントを削除しますか？'),
        content: Text(
          commentId == null
              ? '話題についたコメントもすべて消えます。元に戻すことはできません。'
              : '元に戻すことはできません。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('キャンセル', style: TextStyle(color: Colors.grey)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text(
              '削除する',
              style: TextStyle(
                color: Colors.redAccent,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      if (commentId == null) {
        // 💡 話題を消すと、ついていたコメントはサーバーがまとめて消す
        await _threadRef.delete().timeout(_kNetworkTimeout);
        if (mounted) {
          _toast(context, '話題を削除しました');
          Navigator.pop(context, true); // 一覧に「削除した」と伝える
        }
      } else {
        await _threadRef
            .collection('board_comments')
            .doc(commentId)
            .delete()
            .timeout(_kNetworkTimeout);
        if (mounted) _toast(context, 'コメントを削除しました');
      }
    } catch (e) {
      debugPrint('削除エラー: $e');
      if (mounted) _toast(context, '削除できませんでした', isError: true);
    }
  }

  Future<void> _report({required String authorId, String? commentId}) async {
    final reason = await showDialog<String>(
      context: context,
      builder: (_) => const _BoardReportDialog(),
    );
    if (reason == null || !mounted) return;
    // 💡 「通報した人_話題_コメント」を通報のIDにする。
    //    同じ投稿を2回通報しようとするとルールで止まる（通報の連打を防ぐ）
    final reportId =
        '${_Me.instance.uid}_${widget.threadId}_${commentId ?? 'thread'}';
    try {
      await _db
          .collection('board_reports')
          .doc(reportId)
          .set({
            'reporterId': _Me.instance.uid,
            'targetUserId': authorId,
            'threadId': widget.threadId,
            if (commentId != null) 'commentId': commentId,
            'reason': reason,
            'createdAt': FieldValue.serverTimestamp(),
          })
          .timeout(_kNetworkTimeout);
      if (mounted) _toast(context, '通報しました。運営で確認いたします。');
    } on FirebaseException catch (e) {
      debugPrint('通報エラー: $e');
      if (!mounted) return;
      _toast(
        context,
        e.code == 'permission-denied'
            ? 'この投稿はすでに通報済みです。'
            : '通報できませんでした。もう一度お試しください。',
        isError: e.code != 'permission-denied',
      );
    } catch (e) {
      debugPrint('通報エラー: $e');
      if (mounted) _toast(context, '通報できませんでした。もう一度お試しください。', isError: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = _thread;
    final String title = t?['title'] is String ? t!['title'] as String : '';
    final String authorId = t?['authorId'] is String
        ? t!['authorId'] as String
        : '';

    return PatternBackground(
      child: Scaffold(
        backgroundColor: AppColors.hasPattern
            ? Colors.transparent
            : AppColors.gley,
        appBar: AppBar(
          backgroundColor: AppColors.appbarBg,
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
          title: const Text(
            '話題',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          centerTitle: true,
          elevation: 0,
          actions: [
            if (t != null)
              IconButton(
                icon: const Icon(Icons.more_vert),
                onPressed: () => _showMenu(authorId: authorId),
              ),
          ],
        ),
        body: _threadMissing
            ? const Center(
                child: Text(
                  'この話題は削除されました',
                  style: TextStyle(color: Colors.grey),
                ),
              )
            : t == null
            ? const Center(child: CircularProgressIndicator())
            : Column(
                children: [
                  Expanded(child: _buildContent(title, authorId, t)),
                  _buildInput(),
                ],
              ),
      ),
    );
  }

  Widget _buildContent(String title, String authorId, Map<String, dynamic> t) {
    // 古い順に並べ直す（画面の上が古く、下が新しい）
    final shown = _comments.reversed.where((c) {
      final a = c.data()['authorId'];
      return a is String && !_Me.instance.hidden.contains(a);
    }).toList();
    final count = t['commentCount'] is num
        ? (t['commentCount'] as num).toInt()
        : 0;

    return ListView(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      children: [
        // --- タイトルと作成者 ---
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: AppColors.bgblue, width: 1.5),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  InkWell(
                    onTap: () => _openProfile(authorId),
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.person_outline,
                            size: 14,
                            color: AppColors.point,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '作成者 ID: ${_shortId(authorId)}',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: AppColors.point,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const Spacer(),
                  Text(
                    _formatDate(_dateOf(t['createdAt'])),
                    style: const TextStyle(fontSize: 11, color: Colors.grey),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Text(
          'コメント（$count）',
          style: TextStyle(
            fontWeight: FontWeight.bold,
            color: AppColors.appbarText,
          ),
        ),
        const SizedBox(height: 8),
        if (_hasMore)
          Center(
            child: TextButton(
              onPressed: _loadOlder,
              child: Text(
                '前のコメントを読む',
                style: TextStyle(color: AppColors.point),
              ),
            ),
          ),
        if (!_commentsLoaded)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (shown.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'まだコメントはありません。\n最初のコメントを書いてみましょう！',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.grey, height: 1.6),
            ),
          )
        else
          for (final c in shown) _buildComment(c),
      ],
    );
  }

  Widget _buildComment(QueryDocumentSnapshot<Map<String, dynamic>> c) {
    final d = c.data();
    final author = d['authorId'] is String ? d['authorId'] as String : '';
    final text = d['text'] is String ? d['text'] as String : '';
    final bool mine = author == _Me.instance.uid;

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(14, 10, 4, 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              InkWell(
                onTap: () => _openProfile(author),
                child: Text(
                  mine ? 'あなた' : 'ID: ${_shortId(author)}',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: mine ? AppColors.appbarText : AppColors.point,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                _formatDate(_dateOf(d['createdAt'])),
                style: const TextStyle(fontSize: 11, color: Colors.grey),
              ),
              const Spacer(),
              SizedBox(
                width: 32,
                height: 24,
                child: IconButton(
                  padding: EdgeInsets.zero,
                  iconSize: 18,
                  icon: const Icon(Icons.more_horiz, color: Colors.grey),
                  onPressed: () => _showMenu(authorId: author, commentId: c.id),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.only(right: 10),
            child: Text(
              text,
              style: const TextStyle(fontSize: 14, height: 1.5),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInput() {
    return Container(
      color: Colors.white,
      padding: EdgeInsets.only(
        left: 16,
        right: 8,
        top: 8,
        bottom: MediaQuery.paddingOf(context).bottom + 8,
      ),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _controller,
              enabled: !_sending,
              minLines: 1,
              maxLines: 4,
              maxLength: _kCommentMax,
              decoration: const InputDecoration(
                hintText: 'コメントを書く...',
                border: InputBorder.none,
                counterText: '',
              ),
            ),
          ),
          IconButton(
            icon: _sending
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Icon(Icons.send, color: AppColors.point),
            onPressed: _sending ? null : _send,
          ),
        ],
      ),
    );
  }
}

// ----------------------------------------------------------------------------
// 広場の通報ダイアログ（理由を選ぶだけ）
// ----------------------------------------------------------------------------
class _BoardReportDialog extends StatelessWidget {
  const _BoardReportDialog();

  static const List<String> _reasons = [
    '恋愛・交際目的の募集',
    '出会い目的・性的な内容',
    'パパ活・金銭の要求・勧誘',
    '嫌がらせ・誹謗中傷',
    'スパム・宣伝',
    'その他',
  ];

  @override
  Widget build(BuildContext context) {
    return SimpleDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      title: const Text('通報の理由', style: TextStyle(fontWeight: FontWeight.bold)),
      children: [
        for (final r in _reasons)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, r),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text(r),
            ),
          ),
        SimpleDialogOption(
          onPressed: () => Navigator.pop(context),
          child: const Padding(
            padding: EdgeInsets.symmetric(vertical: 6),
            child: Text('キャンセル', style: TextStyle(color: Colors.grey)),
          ),
        ),
      ],
    );
  }
}
