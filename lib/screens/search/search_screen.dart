import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:matching_app/constants/app_colors.dart';
import 'package:matching_app/constants/app_tags.dart';
import 'package:matching_app/screens/profile/profile_detail_screen.dart';

// ============================================================================
// さがす（ユーザー検索）
//
// 💡 5万人規模を想定した作り
//  以前は users コレクションを「全員分」リアルタイムで読み込んでいたため、
//  画面を開くたびに全ユーザー数ぶんの読み取り料金がかかり、
//  誰かがプロフィールを変えるたびに全員の画面に通知が飛んでいた。
//  → 最近ログインした順に30人ずつ読み込む方式に変更。
//
//  ・性別・タグ（1つ目）はサーバー側で絞り込む（インデックスが必要）
//  ・年齢・キーワード・2つ目以降のタグは、読み込んだ分の中で絞り込む
//  ・ID検索（プロフィールに表示される英数字のID）はサーバー側で前方一致検索
//  ・ブロック関係（自分がブロック・相手からブロック）は一覧から除外
//
// 💡 プレミアムプランの優先表示
//  ・「ユーザー」タブ：最初に、プレミアムの人を最終ログインが新しい順に最大30人読み込み、
//    検索条件に合う人を一番上に並べる。その下に、ほかの人を最終ログイン順に並べる
//  ・「おすすめ」タブ：趣味が合う人の中で、プレミアムの人を先に並べる
//  ・友達招待の無料体験で期限が切れた人は、プレミアムとして扱わない
// ============================================================================

const Duration _kNetworkTimeout = Duration(seconds: 20);
const int _kPageSize = 30; // 1回の読み込み件数
const int _kMinResultsPerLoad = 12; // 1回の「続きを読む」で最低これだけ表示したい
const int _kMaxScanPerLoad = 150; // 絞り込みで外れが多くても、1回で読むのはここまで
const int _kRecommendPool = 150; // おすすめを計算する対象（最近ログインした人から）
const int _kMaxRelations = 1000; // ブロック一覧を読む上限
const int _kPremiumPool = 30; // 一番上に並べるプレミアムの人を、最大何人読み込むか
const Duration _kLastLoginUpdateInterval = Duration(hours: 6);

final RegExp _kIdPattern = RegExp(r'^[A-Za-z0-9]{6,28}$');
// 前方一致検索の上限に使う文字（目に見えない特殊文字なので、コードで作る）
final String _kIdUpperBound = String.fromCharCode(0xf8ff);

FirebaseFirestore get _db => FirebaseFirestore.instance;

// キーワード同士を区切る文字（読点・カンマ）
final RegExp _kWordSeparator = RegExp(r'[、,，]+');
// キーワードの前後に付いた記号を取り除く
const String _kEdgeSymbol = r'[。．/・\s　!！?？()（）「」『』【】:：;；\-－~〜…]+';
final RegExp _kEdgeSymbolRe = RegExp('^$_kEdgeSymbol|$_kEdgeSymbol\$');

const List<String> _kIgnoreWords = [
  'なし',
  '未設定',
  '特になし',
  '未入力',
  '設定なし',
  'ありません',
  '特になしです',
];
const List<String> _kHobbyFields = ['hobby', 'recentInterest'];

// ----------------------------------------------------------------------------
// 安全にデータを取り出すヘルパー（型が違ってもクラッシュしない）
// ----------------------------------------------------------------------------
String _str(Map<String, dynamic> d, String key, [String fallback = '']) {
  final v = d[key];
  if (v is String && v.trim().isNotEmpty) return v.trim();
  if (v is num) return v.toString();
  return fallback;
}

int _ageOf(Map<String, dynamic> d) {
  final v = d['age'];
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? 0;
  return 0;
}

List<String> _stringList(dynamic v) =>
    v is List ? v.whereType<String>().toList() : const [];

// 🔒 表示してよい画像は「Frendy の Storage の user_images フォルダ」の画像だけ。
//    ルールで制限する前に保存された古いデータに、外部サーバーのURLが入っていても、
//    そのサーバーに見た人の IP アドレスなどが送られないようにする
const String _kOwnImagePrefix =
    'https://firebasestorage.googleapis.com/v0/b/frendy-app-project.firebasestorage.app/o/user_images%2F';

String? _firstImageUrl(Map<String, dynamic> d) {
  final urls = d['imageUrls'];
  if (urls is! List || urls.isEmpty) return null;
  final first = urls.first;
  return first is String && first.startsWith(_kOwnImagePrefix) ? first : null;
}

List<String> _splitToKeywords(String text) {
  return text
      .split(_kWordSeparator)
      .map((s) => _normalize(s.replaceAll(_kEdgeSymbolRe, '').trim()))
      .where((s) => s.length >= 2 && !_kIgnoreWords.contains(s))
      .toList();
}

// 💡 表記ゆれをそろえる
//    ・英字は小文字に（Pokemon → pokemon）
//    ・全角英数字は半角に（ＡＢＣ１２３ → abc123）
//    ・カタカナはひらがなに（ポケモン → ぽけもん）
//    これで「ぽけもん」でも「ポケモン」でも同じように見つかる
String _normalize(String text) {
  final buf = StringBuffer();
  for (final code in text.runes) {
    if (code >= 0xFF01 && code <= 0xFF5E) {
      buf.writeCharCode(code - 0xFEE0); // 全角英数字・記号 → 半角
    } else if (code >= 0x30A1 && code <= 0x30F6) {
      buf.writeCharCode(code - 0x60); // カタカナ → ひらがな
    } else {
      buf.writeCharCode(code);
    }
  }
  return buf.toString().toLowerCase();
}

// 検索欄の文字を、スペース（半角・全角）で区切って単語のリストにする
// 例：「愛知　ぽけもん」→ ['愛知', 'ぽけもん']
final RegExp _kSpaces = RegExp(r'[\s　]+');
const int _kMaxSearchWords = 5; // 単語は5個まで（多すぎる入力で重くならないように）

List<String> _searchWords(String text) {
  return _normalize(text)
      .split(_kSpaces)
      .map((w) => w.replaceAll(_kEdgeSymbolRe, '').trim())
      .where((w) => w.isNotEmpty)
      .toSet()
      .take(_kMaxSearchWords)
      .toList();
}

class _Candidate {
  const _Candidate(this.id, this.data);
  final String id;
  final Map<String, dynamic> data;
}

// ============================================================================
// この画面だけの見た目
// 💡 青っぽい色は、マイページと同じ「着せ替えの色（AppColors.point）」を使う。
//    着せ替えを変えると、この画面の色もいっしょに変わる
// ============================================================================
Color get _kBlue => AppColors.point; // ロゴ・アイコン
Color get _kBlueSoft => AppColors.point.withValues(alpha: 0.14); // タグの背景など
Color get _kChipText => AppColors.point; // 好きなことの文字
const Color _kNavy = Color(0xFF34507A); // 見出し・名前
const Color _kSubText = Color(0xFF8295AE); // うすい文字
const double _kPhotoAspect = 1.3; // カードの写真の「横÷縦」

// ----------------------------------------------------------------------------
// カテゴリー（タップすると、そのカテゴリーの人だけを表示する）
// 💡 表示するのは、プロフィール編集の「好きなカテゴリー」で
//    そのカテゴリーを選んでいる人だけ（文章から推測して分けることはしない）
// 💡 label は、プロフィール編集の選択肢（kFavoriteCategories）と同じ文字にする
// ----------------------------------------------------------------------------
class _Category {
  const _Category(this.label, this.icon);
  final String label;
  final IconData icon;
}

const List<_Category> _kCategories = [
  _Category('ゲーム', Icons.sports_esports_rounded),
  _Category('音楽', Icons.music_note_rounded),
  _Category('勉強', Icons.menu_book_rounded),
  _Category('カフェ', Icons.local_cafe_rounded),
  _Category('映画', Icons.movie_rounded),
  _Category('旅行', Icons.flight_rounded),
  _Category('動物', Icons.pets_rounded),
  _Category('その他', Icons.apps_rounded),
];

// カテゴリーの四角いボタン
class _CategoryTile extends StatelessWidget {
  const _CategoryTile({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected ? _kBlueSoft : Colors.white.withValues(alpha: 0.9),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(
          color: selected ? _kBlue : Colors.white,
          width: selected ? 2 : 1.5,
        ),
      ),
      elevation: 0,
      shadowColor: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(22),
        onTap: onTap,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: _kBlue, size: 34),
            const SizedBox(height: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: selected ? FontWeight.bold : FontWeight.w500,
                color: _kNavy,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ユーザーカードの白いふち（角丸・白い枠・うすい影）
class _CardShell extends StatelessWidget {
  const _CardShell({required this.child, required this.onTap});

  final Widget child;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: Colors.white, width: 3),
        boxShadow: const [
          BoxShadow(
            color: Color(0x1F6FA6E8),
            blurRadius: 16,
            offset: Offset(0, 6),
          ),
        ],
      ),
      child: Material(
        color: Colors.white,
        borderRadius: BorderRadius.circular(19),
        clipBehavior: Clip.antiAlias,
        child: InkWell(onTap: onTap, child: child),
      ),
    );
  }
}

// ============================================================================
// 画面
// ============================================================================
class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key});

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final ScrollController _scrollController = ScrollController();
  final TextEditingController _searchController = TextEditingController();
  Timer? _debounce;

  late final String _myId;
  bool _isTwoColumn = true;

  // 検索条件
  String _searchKeyword = '';
  int _minAge = 18;
  int _maxAge = 50;
  String _selectedGender = 'すべて';
  final List<String> _selectedTags = [];
  String _selectedTab = 'recommend'; // 'all'（ユーザー）/ 'recommend'（おすすめ）
  bool _isManualSelection = false;
  int? _categoryIndex; // 選んでいるカテゴリー（null＝選んでいない）

  // 自分の情報
  bool _initializing = true;
  bool _initFailed = false;
  final Set<String> _excludedIds = {}; // 自分・ブロック関係のユーザー
  List<String> _myHobbyWords = [];

  // 検索結果
  final List<_Candidate> _results = [];
  final Set<String> _resultIds = {};
  DocumentSnapshot<Map<String, dynamic>>? _cursor;
  // 💡 読み込みの段階
  //   0：最終ログインが新しい順（lastLoginTime がある人）
  //   1：それ以外の人（lastLoginTime がまだない人）を ID 順に
  int _phase = 0;
  bool _hasMore = true;
  bool _loading = false;
  bool _loadFailed = false;
  int _requestId = 0; // 条件を変えたとき、古い読み込み結果を捨てるための番号

  @override
  void initState() {
    super.initState();
    _myId = FirebaseAuth.instance.currentUser?.uid ?? '';
    _scrollController.addListener(() => _onScroll(_scrollController));
    if (_myId.isNotEmpty) _init();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _scrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  // ==========================================================================
  // 最初の準備：自分のプロフィールとブロック関係を1回だけ読む
  // ==========================================================================
  Future<void> _init() async {
    setState(() {
      _initializing = true;
      _initFailed = false;
    });

    try {
      final myRef = _db.collection('users').doc(_myId);
      final results = await Future.wait([
        myRef.get(),
        myRef.collection('blocks').limit(_kMaxRelations).get(),
        myRef.collection('blockedBy').limit(_kMaxRelations).get(),
      ]).timeout(_kNetworkTimeout);

      final mySnap = results[0] as DocumentSnapshot<Map<String, dynamic>>;
      final myBlocks = results[1] as QuerySnapshot<Map<String, dynamic>>;
      final myBlockedBy = results[2] as QuerySnapshot<Map<String, dynamic>>;
      final myData = mySnap.data() ?? {};

      _excludedIds
        ..clear()
        ..add(_myId)
        ..addAll(myBlocks.docs.map((d) => d.id))
        ..addAll(myBlockedBy.docs.map((d) => d.id))
        // ⚠️ 移行用：古い方式（配列）のブロックも除外する
        ..addAll(_stringList(myData['blocks']))
        ..addAll(_stringList(myData['blockedBy']));

      final words = <String>[];
      for (final field in _kHobbyFields) {
        final v = myData[field];
        if (v is String) {
          words.addAll(_splitToKeywords(v));
        } else if (v is List) {
          for (final item in v.whereType<String>()) {
            words.addAll(_splitToKeywords(item));
          }
        }
      }
      _myHobbyWords = words.toSet().toList();

      _touchLastLogin(myData['lastLoginTime']);

      if (!mounted) return;
      setState(() => _initializing = false);
      _reload();
    } catch (e) {
      debugPrint('検索の準備エラー: $e');
      if (mounted) {
        setState(() {
          _initializing = false;
          _initFailed = true;
        });
      }
    }
  }

  // 💡 「最近ログインした順」に並べるため、自分の最終ログイン時刻を更新する。
  //    書き込みを減らすため、前回から6時間以上たっているときだけ。
  void _touchLastLogin(dynamic last) {
    final now = DateTime.now();
    if (last is Timestamp &&
        now.difference(last.toDate()) < _kLastLoginUpdateInterval) {
      return;
    }
    _db
        .collection('users')
        .doc(_myId)
        .update({'lastLoginTime': FieldValue.serverTimestamp()})
        .catchError((Object e) => debugPrint('最終ログイン時刻の更新エラー: $e'));
  }

  // ==========================================================================
  // 読み込み
  // ==========================================================================

  // 性別と1つ目のタグはサーバー側で絞り込む
  Query<Map<String, dynamic>> _baseQuery() {
    Query<Map<String, dynamic>> q = _db.collection('users');
    if (_selectedGender != 'すべて') {
      q = q.where('gender', isEqualTo: _selectedGender);
    }
    if (_selectedTags.isNotEmpty) {
      q = q.where('tags', arrayContains: _selectedTags.first);
    }
    // 💡 段階0は最終ログイン順。lastLoginTime がない人は、この並べ方では
    //    Firestore の仕様で結果に入らないため、段階1で ID 順に読み込んで拾う
    return _phase == 0 ? q.orderBy('lastLoginTime', descending: true) : q;
  }

  // 表示しない理由（表示してよいなら null）
  // プロフィール未完成・ブロック関係・停止中は除外する
  String? _hiddenReason(String id, Map<String, dynamic> d) {
    if (id == _myId) return '自分';
    if (_excludedIds.contains(id)) return 'ブロック関係';
    if (d['isBanned'] == true) return '利用停止中';

    final name = _str(d, 'name');
    if (name.isEmpty || name == '名前未設定' || name == 'ユーザー') return '名前が未設定';
    if (_ageOf(d) <= 0) return '年齢が未設定';
    if (_firstImageUrl(d) == null) return '写真がない（または Frendy 以外の画像URL）';
    if (_str(d, 'hobby').isEmpty) return '「好きなこと」が未入力';
    return null;
  }

  bool _isDisplayable(String id, Map<String, dynamic> d) =>
      _hiddenReason(id, d) == null;

  // 検索の対象にする項目
  static const List<String> _kSearchFields = [
    'name',
    'location',
    'hobby',
    'recentInterest',
    'idealFriend',
    'holidayActivity',
    'tags',
  ];

  // 検索条件（キーワード・年齢・性別・タグ）に合うか
  bool _matchesFilters(Map<String, dynamic> d) {
    final words = _searchWords(_searchKeyword);
    if (words.isNotEmpty) {
      // 💡 対象の項目をまとめて1つの文章にし、表記ゆれをそろえておく
      final buf = StringBuffer();
      for (final field in _kSearchFields) {
        final v = d[field];
        if (v is String) buf.write(' $v');
        if (v is List) buf.write(' ${v.whereType<String>().join(' ')}');
      }
      final text = _normalize(buf.toString());

      // 💡 すべての単語が含まれている人だけを表示する（AND検索）
      //    例：「愛知　ぽけもん」→ 居住地が愛知で、趣味にポケモンがある人
      if (!words.every(text.contains)) return false;
    }

    // 💡 カテゴリー：好きなカテゴリーで、そのカテゴリーを選んでいる人だけ
    final cat = _categoryIndex;
    if (cat != null &&
        !_stringList(
          d['favoriteCategories'],
        ).contains(_kCategories[cat].label)) {
      return false;
    }

    final age = _ageOf(d);
    if (age < _minAge || age > _maxAge) return false;

    if (_selectedGender != 'すべて' && _str(d, 'gender') != _selectedGender) {
      return false;
    }

    if (_selectedTags.isNotEmpty) {
      final tags = _stringList(d['tags']);
      if (!_selectedTags.every(tags.contains)) return false;
    }
    return true;
  }

  // 💡 今プレミアムとして扱うか（無料体験の期限が切れていれば扱わない）
  bool _isPremium(Map<String, dynamic> d) {
    if (d['plan'] != 'premium') return false;
    if (d['planSource'] != 'trial') return true;
    final expires = d['planExpiresAt'];
    return expires is Timestamp && expires.toDate().isAfter(DateTime.now());
  }

  int _planPriority(Map<String, dynamic> d) => _isPremium(d) ? 1 : 0;

  int _hobbyScore(Map<String, dynamic> d) {
    if (_myHobbyWords.isEmpty) return 0;
    final buffer = StringBuffer();
    for (final field in _kHobbyFields) {
      final v = d[field];
      if (v is String) buffer.write(' $v');
      if (v is List) buffer.write(' ${v.whereType<String>().join(' ')}');
    }
    // 💡 おすすめも、カタカナ・ひらがなの違いを気にせず比べる
    final text = _normalize(buffer.toString());
    return _myHobbyWords.where(text.contains).length;
  }

  // 条件を変えたときは、少し待ってから読み直す（入力中に何度も読まない）
  void _scheduleReload([Duration delay = const Duration(milliseconds: 450)]) {
    _debounce?.cancel();
    _debounce = Timer(delay, _reload);
  }

  void _reload() {
    if (!mounted || _initializing || _initFailed) return;
    _requestId++;
    setState(() {
      _results.clear();
      _resultIds.clear();
      _cursor = null;
      _phase = 0;
      _hasMore = true;
      _loading = false;
      _loadFailed = false;
    });
    if (_selectedTab == 'recommend') {
      _loadRecommend();
    } else {
      _loadMore();
    }
  }

  void _onScroll(ScrollController c) {
    if (_selectedTab != 'all' || !c.hasClients) return;
    if (c.position.pixels >= c.position.maxScrollExtent - 600) _loadMore();
  }

  // 1ページ分読み込み、条件に合う人を追加する
  Future<List<_Candidate>> _fetchPage(int req) async {
    var q = _baseQuery().limit(_kPageSize);
    final cursor = _cursor;
    if (cursor != null) q = q.startAfterDocument(cursor);

    final int phase = _phase;
    final snap = await q.get().timeout(_kNetworkTimeout);
    if (req != _requestId) return const [];

    if (snap.docs.isNotEmpty) _cursor = snap.docs.last;
    if (snap.docs.length < _kPageSize) {
      if (phase == 0) {
        // 最終ログイン順を読み終えたら、lastLoginTime がない人の読み込みに移る
        _phase = 1;
        _cursor = null;
      } else {
        _hasMore = false;
      }
    }

    final result = [
      for (final doc in snap.docs)
        // 段階1では、段階0で読んだ人（lastLoginTime がある人）は飛ばす
        if (!(phase == 1 && doc.data()['lastLoginTime'] is Timestamp) &&
            !_resultIds.contains(doc.id) &&
            _isDisplayable(doc.id, doc.data()) &&
            _matchesFilters(doc.data()))
          _Candidate(doc.id, doc.data()),
    ];
    return result;
  }

  // 💡 ID検索：プロフィールに表示される英数字のIDで前方一致検索（サーバー側）
  Future<List<_Candidate>> _fetchIdMatches(int req) async {
    final raw = _searchKeyword.trim();
    if (!_kIdPattern.hasMatch(raw)) return const [];
    try {
      final snap = await _db
          .collection('users')
          .where(FieldPath.documentId, isGreaterThanOrEqualTo: raw)
          .where(FieldPath.documentId, isLessThan: '$raw$_kIdUpperBound')
          .limit(5)
          .get()
          .timeout(_kNetworkTimeout);
      if (req != _requestId) return const [];
      return [
        for (final doc in snap.docs)
          if (_isDisplayable(doc.id, doc.data()))
            _Candidate(doc.id, doc.data()),
      ];
    } catch (e) {
      debugPrint('ID検索エラー: $e');
      return const [];
    }
  }

  // 💡 プレミアムの人を、最終ログインが新しい順に読み込む（一番上に並べる用）
  //    性別・タグも、ここでは読み込んだ分の中で絞り込む（インデックスを増やさないため）
  Future<List<_Candidate>> _fetchPremium(int req) async {
    try {
      final snap = await _db
          .collection('users')
          .where('plan', isEqualTo: 'premium')
          .orderBy('lastLoginTime', descending: true)
          .limit(_kPremiumPool)
          .get()
          .timeout(_kNetworkTimeout);
      if (req != _requestId) return const [];
      final result = [
        for (final doc in snap.docs)
          if (_isPremium(doc.data()) &&
              _isDisplayable(doc.id, doc.data()) &&
              _matchesFilters(doc.data()))
            _Candidate(doc.id, doc.data()),
      ];
      return result;
    } catch (e) {
      // 💡 プレミアムの読み込みに失敗しても、普通の検索結果は表示する
      debugPrint('プレミアム取得エラー: $e');
      return const [];
    }
  }

  void _addResults(List<_Candidate> items) {
    for (final c in items) {
      if (_resultIds.add(c.id)) _results.add(c);
    }
  }

  // 「ユーザー」タブ：最近ログインした順に、続きを読み込む
  Future<void> _loadMore() async {
    if (_loading || !_hasMore || _selectedTab != 'all') return;
    final req = _requestId;
    setState(() {
      _loading = true;
      _loadFailed = false;
    });

    try {
      final batch = <_Candidate>[];
      final bool isFirstLoad =
          _results.isEmpty && _cursor == null && _phase == 0;

      // 💡 最初の読み込みのときだけ、ID検索の結果とプレミアムの人を一番上に置く
      final top = <_Candidate>[];
      if (isFirstLoad) {
        final fetched = await Future.wait([
          _fetchIdMatches(req),
          _fetchPremium(req),
        ]);
        for (final c in [...fetched[0], ...fetched[1]]) {
          if (!top.any((t) => t.id == c.id)) top.add(c);
        }
      }

      int scanned = 0;
      while (batch.length < _kMinResultsPerLoad &&
          scanned < _kMaxScanPerLoad &&
          _hasMore &&
          req == _requestId) {
        final page = await _fetchPage(req);
        scanned += _kPageSize;
        batch.addAll(
          page.where(
            (c) =>
                !batch.any((b) => b.id == c.id) &&
                !top.any((t) => t.id == c.id),
          ),
        );
      }
      if (req != _requestId) return;

      // 💡 続きの読み込みでも、そのまとまりの中ではプレミアムの人を先に表示
      batch.sort(
        (a, b) => _planPriority(b.data).compareTo(_planPriority(a.data)),
      );
      _addResults([...top, ...batch]);
    } catch (e) {
      debugPrint('ユーザー検索エラー: $e');
      if (req == _requestId) _loadFailed = true;
    } finally {
      if (mounted && req == _requestId) setState(() => _loading = false);
    }
  }

  // 「おすすめ」タブ：最近ログインした人の中から、趣味が近い人を並べる
  Future<void> _loadRecommend() async {
    final req = _requestId;
    setState(() {
      _loading = true;
      _loadFailed = false;
    });

    try {
      final pool = <_Candidate>[];
      final fetched = await Future.wait([
        _fetchIdMatches(req),
        _fetchPremium(req),
      ]);
      for (final c in [...fetched[0], ...fetched[1]]) {
        if (!pool.any((p) => p.id == c.id)) pool.add(c);
      }
      int scanned = 0;
      while (scanned < _kRecommendPool && _hasMore && req == _requestId) {
        final page = await _fetchPage(req);
        pool.addAll(page.where((c) => !pool.any((p) => p.id == c.id)));
        scanned += _kPageSize;
      }
      if (req != _requestId) return;

      final scored =
          pool
              .map((c) => MapEntry(c, _hobbyScore(c.data)))
              .where((e) => e.value > 0)
              .toList()
            ..sort((a, b) {
              final plan = _planPriority(
                b.key.data,
              ).compareTo(_planPriority(a.key.data));
              return plan != 0 ? plan : b.value.compareTo(a.value);
            });

      // 💡 おすすめが0人で、自分でタブを選んだのでなければ「ユーザー」タブに切り替える
      if (scored.isEmpty && !_isManualSelection) {
        _selectedTab = 'all';
        _loading = false;
        _reload();
        return;
      }

      _hasMore = false;
      _addResults(scored.map((e) => e.key).toList());
    } catch (e) {
      debugPrint('おすすめ取得エラー: $e');
      if (req == _requestId) _loadFailed = true;
    } finally {
      if (mounted && req == _requestId) setState(() => _loading = false);
    }
  }

  // ==========================================================================
  // 画面（空と雲の背景・カテゴリー・おすすめのユーザー）
  // ==========================================================================
  @override
  Widget build(BuildContext context) {
    if (_myId.isEmpty) {
      return const Scaffold(
        backgroundColor: Colors.white,
        body: Center(
          child: Text(
            'ログイン情報の確認中です。しばらくしてから再度お試しください。',
            style: TextStyle(color: Colors.grey),
            textAlign: TextAlign.center,
          ),
        ),
      );
    }

    return Scaffold(
      backgroundColor: Colors.white,
      body: Stack(
        children: [
          // 💡 背景（画面に固定。スクロールしても動かない）
          //    ・着せ替えで「もよう」や「雲」を選んでいるとき → その背景
          //    ・カラー（水色など）のとき → 今まで通りの白い背景
          const Positioned.fill(
            child: PatternBackground(child: SizedBox.expand()),
          ),
          SafeArea(
            bottom: false,
            child: RefreshIndicator(
              onRefresh: () async => _reload(),
              child: CustomScrollView(
                controller: _scrollController,
                physics: const AlwaysScrollableScrollPhysics(),
                slivers: [
                  SliverToBoxAdapter(child: _buildHeader()),
                  SliverToBoxAdapter(child: _buildSearchBar(context)),
                  SliverToBoxAdapter(
                    child: _buildSectionTitle(
                      icon: Icons.auto_awesome_rounded,
                      title: 'カテゴリーから探す',
                      // 💡 検索欄とのすき間を、気持ちせまく
                      topPadding: 14,
                      actionLabel: 'もっと見る',
                      onAction: () => _showFilterSheet(context),
                    ),
                  ),
                  _buildCategoryGrid(),
                  SliverToBoxAdapter(
                    child: _buildSectionTitle(
                      icon: Icons.favorite_rounded,
                      title: _selectedTab == 'recommend'
                          ? 'おすすめのユーザー'
                          : 'みんなのユーザー',
                      actionLabel: _selectedTab == 'recommend'
                          ? 'みんなを見る'
                          : 'おすすめを見る',
                      onAction: () => _switchTab(
                        _selectedTab == 'recommend' ? 'all' : 'recommend',
                      ),
                    ),
                  ),
                  ..._buildResultSlivers(context),
                  const SliverToBoxAdapter(child: SizedBox(height: 32)),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _switchTab(String tab) {
    if (_selectedTab == tab) return;
    setState(() {
      _isManualSelection = true;
      _selectedTab = tab;
    });
    _reload();
  }

  // --- いちばん上：frendy のロゴと、表示切り替え・絞り込みのボタン ---
  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 14, 12, 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    // 💡 ロゴの大きさは、ホームと同じ（文字30・ハート22）
                    Text(
                      'frendy',
                      style: TextStyle(
                        fontSize: 30,
                        height: 1.1,
                        fontWeight: FontWeight.w800,
                        fontStyle: FontStyle.italic,
                        letterSpacing: -0.5,
                        color: _kBlue,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Transform.rotate(
                      angle: 0.2,
                      child: Icon(
                        Icons.favorite_border_rounded,
                        color: _kBlue,
                        size: 22,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                const Text(
                  '好きなことで、友達になろう。',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: _kNavy,
                  ),
                ),
              ],
            ),
          ),
          // 💡 1列・2列の切り替え
          IconButton(
            tooltip: _isTwoColumn ? '1列で表示' : '2列で表示',
            icon: Icon(
              _isTwoColumn
                  ? Icons.view_agenda_outlined
                  : Icons.grid_view_outlined,
              color: _kBlue,
              size: 28,
            ),
            onPressed: () => setState(() => _isTwoColumn = !_isTwoColumn),
          ),
          // 💡 絞り込み（タグ・性別・年齢）
          IconButton(
            tooltip: '絞り込み',
            icon: Icon(Icons.tune_rounded, color: _kBlue, size: 28),
            onPressed: () => _showFilterSheet(context),
          ),
        ],
      ),
    );
  }

  // --- 白くて丸い検索欄 ---
  Widget _buildSearchBar(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 4),
      child: Container(
        height: 54,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.95),
          borderRadius: BorderRadius.circular(30),
          boxShadow: const [
            BoxShadow(
              color: Color(0x1A5B8FCF),
              blurRadius: 16,
              offset: Offset(0, 6),
            ),
          ],
        ),
        child: TextField(
          controller: _searchController,
          maxLength: 50,
          textInputAction: TextInputAction.search,
          onChanged: (value) {
            _searchKeyword = value;
            _scheduleReload(const Duration(milliseconds: 500));
          },
          style: const TextStyle(fontSize: 15, color: _kNavy),
          decoration: const InputDecoration(
            hintText: '趣味・好きなこと・キーワードで検索',
            hintStyle: TextStyle(fontSize: 14, color: _kSubText),
            counterText: '',
            border: InputBorder.none,
            prefixIcon: Padding(
              padding: EdgeInsets.only(left: 14, right: 6),
              child: Icon(Icons.search_rounded, color: _kSubText, size: 26),
            ),
            contentPadding: EdgeInsets.symmetric(vertical: 16),
          ),
        ),
      ),
    );
  }

  // --- 見出し（アイコン・タイトル・右の「もっと見る ＞」）---
  Widget _buildSectionTitle({
    required IconData icon,
    required String title,
    required String actionLabel,
    required VoidCallback onAction,
    double topPadding = 24, // 見出しの上のすき間
  }) {
    return Padding(
      padding: EdgeInsets.fromLTRB(22, topPadding, 12, 10),
      child: Row(
        children: [
          Icon(icon, color: _kBlue, size: 24),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              style: const TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: _kNavy,
              ),
            ),
          ),
          TextButton(
            onPressed: onAction,
            style: TextButton.styleFrom(foregroundColor: _kBlue),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  actionLabel,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Icon(Icons.chevron_right_rounded, size: 20),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // --- カテゴリー（4列×2段）---
  // 💡 タップするとそのカテゴリーの人だけ表示。もう一度タップで解除。
  Widget _buildCategoryGrid() {
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      sliver: SliverGrid(
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 4,
          mainAxisSpacing: 12,
          crossAxisSpacing: 12,
          childAspectRatio: 1.08,
        ),
        delegate: SliverChildBuilderDelegate((context, i) {
          final bool selected = _categoryIndex == i;
          return _CategoryTile(
            icon: _kCategories[i].icon,
            label: _kCategories[i].label,
            selected: selected,
            onTap: () {
              setState(() => _categoryIndex = selected ? null : i);
              _reload();
            },
          );
        }, childCount: _kCategories.length),
      ),
    );
  }

  // --- 検索結果（読み込み中・失敗・0人・一覧）---
  List<Widget> _buildResultSlivers(BuildContext context) {
    Widget message(Widget child) => SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 48),
        child: Center(child: child),
      ),
    );

    if (_initializing) return [message(const CircularProgressIndicator())];
    if (_initFailed) return [message(_buildRetry('読み込みに失敗しました', _init))];
    if (_results.isEmpty) {
      if (_loading) return [message(const CircularProgressIndicator())];
      if (_loadFailed) {
        return [message(_buildRetry('読み込みに失敗しました', _reload))];
      }
      return [
        message(
          const Text(
            '見つかりませんでした',
            style: TextStyle(color: _kSubText, fontSize: 15),
          ),
        ),
      ];
    }

    final bool showFooter = _loading || _loadFailed || _hasMore;
    final Widget footer = SliverToBoxAdapter(child: _buildFooter());

    if (!_isTwoColumn) {
      return [
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          sliver: SliverList(
            delegate: SliverChildBuilderDelegate((context, index) {
              final c = _results[index];
              return _buildOneColumnCard(context, userId: c.id, data: c.data);
            }, childCount: _results.length),
          ),
        ),
        if (showFooter) footer,
      ];
    }

    // 💡 カードの高さ＝写真の高さ＋文字の部分（好きなことは2行まで）
    const double spacing = 14;
    final double cardWidth =
        (MediaQuery.sizeOf(context).width - 20 * 2 - spacing) / 2;
    final double cardHeight = cardWidth / _kPhotoAspect + 112;

    return [
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        sliver: SliverGrid(
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            crossAxisSpacing: spacing,
            mainAxisSpacing: spacing,
            mainAxisExtent: cardHeight,
          ),
          delegate: SliverChildBuilderDelegate((context, index) {
            final c = _results[index];
            return _buildModernUserCard(context, userId: c.id, data: c.data);
          }, childCount: _results.length),
        ),
      ),
      if (showFooter) footer,
    ];
  }

  Widget _buildFooter() {
    if (_loadFailed) {
      return Center(
        child: TextButton(
          onPressed: () {
            setState(() => _loadFailed = false);
            _loadMore();
          },
          child: const Text('再読み込み'),
        ),
      );
    }
    if (_hasMore && !_loading && _selectedTab == 'all') {
      // 画面が埋まらず、スクロールできないときのために自動で続きを読む
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadMore());
    }
    return const Center(
      child: Padding(
        padding: EdgeInsets.all(16),
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      ),
    );
  }

  Widget _buildRetry(String message, VoidCallback onRetry) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(message, style: const TextStyle(color: _kSubText)),
        const SizedBox(height: 8),
        TextButton(onPressed: onRetry, child: const Text('再読み込み')),
      ],
    );
  }

  void _openProfile(String userId, Map<String, dynamic> data) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ProfileDetailScreen(userData: data, userId: userId),
      ),
    );
  }

  // 「26歳」のような年齢
  String _ageLabel(Map<String, dynamic> d) {
    final age = _ageOf(d);
    return age > 0 ? '$age歳' : '--';
  }

  // 写真（読み込み中・失敗・なしのときの表示もそろえる）
  Widget _buildPhoto(String? imageUrl, int cacheWidth) {
    if (imageUrl == null) {
      return Container(
        color: _kBlueSoft,
        child: Center(
          child: Icon(Icons.person_rounded, size: 44, color: _kBlue),
        ),
      );
    }
    return CachedNetworkImage(
      imageUrl: imageUrl,
      fit: BoxFit.cover,
      width: double.infinity,
      height: double.infinity,
      memCacheWidth: cacheWidth,
      placeholder: (_, __) => Container(color: _kBlueSoft),
      errorWidget: (_, __, ___) => Container(
        color: _kBlueSoft,
        child: const Icon(Icons.broken_image_outlined, color: _kSubText),
      ),
    );
  }

  // 1カラム（リスト形式）用のカード
  Widget _buildOneColumnCard(
    BuildContext context, {
    required String userId,
    required Map<String, dynamic> data,
  }) {
    final String name = _str(data, 'name', '名前なし');
    final String location = _str(data, 'location', '未設定');
    final String gender = _str(data, 'gender');
    final String hobby = _str(data, 'hobby', '未設定');
    final String recentInterest = _str(data, 'recentInterest', '未設定');
    final String target = _str(data, 'idealFriend', '未設定');
    final int cacheWidth =
        (MediaQuery.sizeOf(context).width *
                MediaQuery.devicePixelRatioOf(context))
            .round();

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
      child: _CardShell(
        onTap: () => _openProfile(userId, data),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              height: 280,
              width: double.infinity,
              child: _buildPhoto(_firstImageUrl(data), cacheWidth),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontWeight: FontWeight.w900,
                            fontSize: 22,
                            color: _kNavy,
                          ),
                        ),
                      ),
                      if (gender.isNotEmpty) _buildGenderBadge(gender),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${_ageLabel(data)}・$location',
                    style: const TextStyle(fontSize: 13, color: _kSubText),
                  ),
                  const SizedBox(height: 16),
                  _buildItemTitle('好きなこと'),
                  _buildBodyText(hobby),
                  const SizedBox(height: 14),
                  _buildItemTitle('最近ハマっていること'),
                  _buildBodyText(recentInterest),
                  const SizedBox(height: 14),
                  _buildItemTitle('どんな友達が欲しい？'),
                  _buildBodyText(target),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBodyText(String text) {
    return Text(
      text,
      maxLines: 6,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: 15, color: Colors.black87, height: 1.5),
    );
  }

  Widget _buildItemTitle(String title) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 13,
          color: _kBlue,
          fontWeight: FontWeight.bold,
          letterSpacing: 0.5,
        ),
      ),
    );
  }

  // 2カラム（グリッド形式）用のカード
  Widget _buildModernUserCard(
    BuildContext context, {
    required String userId,
    required Map<String, dynamic> data,
  }) {
    final String name = _str(data, 'name', '名前なし');
    final String location = _str(data, 'location', '未設定');
    final String gender = _str(data, 'gender');
    final String hobby = _str(data, 'hobby');
    final int cacheWidth =
        (MediaQuery.sizeOf(context).width /
                2 *
                MediaQuery.devicePixelRatioOf(context))
            .round();

    return _CardShell(
      onTap: () => _openProfile(userId, data),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: _kPhotoAspect,
            child: _buildPhoto(_firstImageUrl(data), cacheWidth),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 16,
                          color: _kNavy,
                        ),
                      ),
                    ),
                    if (gender.isNotEmpty) _buildGenderBadge(gender),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  '${_ageLabel(data)}・$location',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, color: _kSubText),
                ),
                const SizedBox(height: 6),
                // 💡 好きなこと（2行まで。長いときは「…」で省略）
                Text(
                  hobby,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.4,
                    color: _kChipText,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGenderBadge(String gender) {
    final Color color = gender == '男性'
        ? Colors.blue
        : (gender == '女性' ? Colors.pink : Colors.purple);
    final IconData icon = gender == '男性'
        ? Icons.male
        : (gender == '女性' ? Icons.female : Icons.transgender);
    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        shape: BoxShape.circle,
      ),
      child: Icon(icon, color: color, size: 12),
    );
  }

  void _showFilterSheet(BuildContext context) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(25)),
      ),
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (sheetContext, setSheetState) {
            return Container(
              padding: const EdgeInsets.all(24.0),
              height: MediaQuery.sizeOf(sheetContext).height * 0.85,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '検索フィルター',
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 24),

                    // --- 好きなカテゴリー（上のカテゴリーのボタンと同じ）---
                    const Text(
                      '好きなカテゴリーで絞り込む',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        for (var i = 0; i < _kCategories.length; i++)
                          ChoiceChip(
                            avatar: Icon(
                              _kCategories[i].icon,
                              size: 16,
                              color: _kBlue,
                            ),
                            label: Text(_kCategories[i].label),
                            selected: _categoryIndex == i,
                            selectedColor: AppColors.point.withValues(
                              alpha: 0.2,
                            ),
                            onSelected: (_) {
                              // もう一度押すと解除
                              setSheetState(() {
                                _categoryIndex = _categoryIndex == i ? null : i;
                              });
                              setState(() {}); // 上のカテゴリーのボタンにも反映
                              _scheduleReload();
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 24),

                    // --- タグ ---
                    const Text(
                      'タグで絞り込む',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8.0,
                      runSpacing: 4.0,
                      children: AppTags.allTags.map((tag) {
                        final isSelected = _selectedTags.contains(tag);
                        return FilterChip(
                          label: Text(tag),
                          selected: isSelected,
                          selectedColor: AppColors.point.withValues(alpha: 0.3),
                          onSelected: (val) {
                            setSheetState(() {
                              if (val) {
                                if (!_selectedTags.contains(tag)) {
                                  _selectedTags.add(tag);
                                }
                              } else {
                                _selectedTags.remove(tag);
                              }
                            });
                            _scheduleReload();
                          },
                        );
                      }).toList(),
                    ),
                    const SizedBox(height: 24),

                    // --- 性別 ---
                    const Text(
                      '性別',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      children: ['すべて', '男性', '女性', 'その他']
                          .map(
                            (g) => ChoiceChip(
                              label: Text(g),
                              selected: _selectedGender == g,
                              selectedColor: AppColors.point.withValues(
                                alpha: 0.2,
                              ),
                              onSelected: (_) {
                                setSheetState(() => _selectedGender = g);
                                _scheduleReload();
                              },
                            ),
                          )
                          .toList(),
                    ),
                    const SizedBox(height: 24),

                    // --- 年齢範囲 ---
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          '年齢範囲',
                          style: TextStyle(fontWeight: FontWeight.bold),
                        ),
                        Text(
                          '$_minAge歳 〜 $_maxAge歳',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: AppColors.point,
                          ),
                        ),
                      ],
                    ),
                    RangeSlider(
                      values: RangeValues(
                        _minAge.toDouble(),
                        _maxAge.toDouble(),
                      ),
                      min: 18,
                      max: 80,
                      divisions: 62,
                      activeColor: AppColors.point,
                      onChanged: (RangeValues values) {
                        setSheetState(() {
                          _minAge = values.start.round();
                          _maxAge = values.end.round();
                        });
                        _scheduleReload(const Duration(milliseconds: 600));
                      },
                    ),
                    const SizedBox(height: 32),

                    SizedBox(
                      width: double.infinity,
                      height: 50,
                      child: ElevatedButton(
                        onPressed: () => Navigator.pop(sheetContext),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.black87,
                        ),
                        child: const Text(
                          '適用する',
                          style: TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}
