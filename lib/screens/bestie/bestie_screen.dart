import 'dart:math' as math;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:matching_app/constants/app_colors.dart';
import 'package:matching_app/screens/bestie/bestie_note_screen.dart';
import 'package:matching_app/screens/talk/talk_screen.dart' show TalkScreen;

// ============================================================================
// 仲良し（なかよしノート）
//
//  ・シンプルなノート（左にとじ目、左上に「Best Friend」のラベル）を表示する
//  ・ページには、仲良しに登録した友達が 3×3 で並ぶ（アイコン＋名前）
//    最大18人。10人目からは次のページ（左右にめくる）
//  ・登録した人をタップすると、その人との「ふたりのノート」（写真の交換）が開く。
//    長押しすると「トークする」「仲良しから外す」が選べる
//  ・ノートの上の「仲良しな人を登録する」ボタンから、友達の中から選んで登録する
//
// 💡 保存場所：users/{自分のID}/private/besties の ids（友達のIDのリスト）
//    本人しか読み書きできない場所なので、セキュリティルールの変更は不要
// 💡 名前とアイコンは、友達一覧（users/{自分のID}/friends）に入っているものを使う
//    （友達を解除した人は、自動でページから消える）
// ============================================================================

const int _kMaxBesties = 18; // 3×3 を 2ページ
const int _kPerPage = 9; // 1ページのマス（3×3）
const int _kMaxFriendsToLoad = 300; // 登録画面に出す友達の上限

// ノートの色
const Color _kPaper = Color(0xFFFFFFFF); // 紙（白）
const Color _kPageEdge = Color(0xFFD9ECFA); // 重なっている紙（うすい水色）
const Color _kSpine = Color(0xFFDCEEFB); // 左のとじ目の帯（水色）
const Color _kStitch = Color(0xFF8FC1EA); // とじ目のぬい目（青）

const List<BoxShadow> _kSoftShadow = [
  BoxShadow(color: Color(0x1A5B8FCF), blurRadius: 14, offset: Offset(0, 5)),
];
const Color _kNavy = Color(0xFF34507A);
const Color _kSubText = Color(0xFF8295AE);

FirebaseFirestore get _db => FirebaseFirestore.instance;

// 友達1人分（名前とアイコン）
class _Friend {
  const _Friend(this.id, this.name, this.imageUrl);
  final String id;
  final String name;
  final String imageUrl;

  factory _Friend.fromDoc(QueryDocumentSnapshot<Map<String, dynamic>> doc) =>
      _Friend.fromMap(doc.id, doc.data());

  // 💡 写真は「thumbnailUrl」→ なければ「imageUrls の1枚目」の順で使う
  //    （友達一覧の画面と同じ読み取り方）
  factory _Friend.fromMap(String id, Map<String, dynamic> d) {
    final rawName = d['name'];
    String url = '';
    final thumb = d['thumbnailUrl'];
    final images = d['imageUrls'];
    if (thumb is String && thumb.isNotEmpty) {
      url = thumb;
    } else if (images is List && images.isNotEmpty && images.first is String) {
      url = images.first as String;
    }
    if (!url.startsWith('https://')) url = '';
    return _Friend(
      id,
      rawName is String && rawName.trim().isNotEmpty ? rawName.trim() : 'ユーザー',
      url,
    );
  }
}

const int _kWhereInLimit = 30; // Firestore whereIn の上限

class BestieScreen extends StatefulWidget {
  const BestieScreen({super.key});

  @override
  State<BestieScreen> createState() => _BestieScreenState();
}

class _BestieScreenState extends State<BestieScreen> {
  late final String _myId;

  // ページ（3×3 を左右にめくる）
  final PageController _pageController = PageController();
  int _page = 0;

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  // 💡 Stream は一度だけ作る（再描画のたびに読み直さない）
  Stream<DocumentSnapshot<Map<String, dynamic>>>? _bestiesStream;
  Stream<QuerySnapshot<Map<String, dynamic>>>? _friendsStream;

  DocumentReference<Map<String, dynamic>> get _bestiesRef =>
      _db.collection('users').doc(_myId).collection('private').doc('besties');

  @override
  void initState() {
    super.initState();
    _myId = FirebaseAuth.instance.currentUser?.uid ?? '';
    if (_myId.isNotEmpty) {
      _bestiesStream = _bestiesRef.snapshots();
      _friendsStream = _db
          .collection('users')
          .doc(_myId)
          .collection('friends')
          .orderBy('createdAt', descending: true)
          .limit(_kMaxFriendsToLoad)
          .snapshots();
    }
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

  Future<void> _saveIds(List<String> ids) async {
    try {
      await _bestiesRef
          .set({
            'ids': ids.take(_kMaxBesties).toList(),
            'updatedAt': FieldValue.serverTimestamp(),
          })
          .timeout(const Duration(seconds: 15));
    } catch (e) {
      debugPrint('仲良しの保存エラー: $e');
      _toast('保存できませんでした。もう一度お試しください。', isError: true);
    }
  }

  // --------------------------------------------------------------------------
  // 💡 最新のプロフィール（名前・写真）を読む
  //   友達一覧（friends）に入っている写真は「友達になったときのもの」なので、
  //   そのあと写真を変えた人は、古い写真（もう消えたファイル）になって表示されない。
  //   そこで、友達一覧の画面と同じように users/{友達のID} から最新の情報を読む。
  // --------------------------------------------------------------------------
  final Map<String, _Friend> _profiles = {};
  final Set<String> _requested = {};

  Future<void> _loadProfiles(List<String> ids) async {
    final need = ids.where((id) => !_requested.contains(id)).toList();
    if (need.isEmpty) return;
    _requested.addAll(need);
    for (var i = 0; i < need.length; i += _kWhereInLimit) {
      final chunk = need.sublist(i, math.min(i + _kWhereInLimit, need.length));
      try {
        final snap = await _db
            .collection('users')
            .where(FieldPath.documentId, whereIn: chunk)
            .get()
            .timeout(const Duration(seconds: 15));
        if (!mounted) return;
        setState(() {
          for (final doc in snap.docs) {
            _profiles[doc.id] = _Friend.fromMap(doc.id, doc.data());
          }
        });
      } catch (e) {
        debugPrint('仲良しのプロフィール読み込みエラー: $e');
        _requested.removeAll(chunk); // 次に開いたときにもう一度読む
      }
    }
  }

  List<String> _idsOf(DocumentSnapshot<Map<String, dynamic>>? snap) {
    final raw = snap?.data()?['ids'];
    return raw is List ? raw.whereType<String>().toList() : <String>[];
  }

  @override
  Widget build(BuildContext context) {
    if (_myId.isEmpty) {
      return const Scaffold(
        backgroundColor: Colors.white,
        body: Center(child: Text('ログインが必要です')),
      );
    }

    // 💡 PatternBackground はいつも同じ形で使う（読み込みが止まらないように）
    return PatternBackground(
      child: Scaffold(
        backgroundColor: AppColors.scaffoldBg,
        appBar: AppBar(
          backgroundColor: AppColors.appbarBg,
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
          elevation: 0,
          // 💡 タイトルの代わりに、左はしに「frendy」のロゴ（ホームと同じ）
          centerTitle: false,
          titleSpacing: 20,
          title: const _FrendyLogo(),
        ),
        body: SafeArea(
          top: false,
          bottom: false,
          child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
            stream: _friendsStream,
            builder: (context, friendsSnap) {
              return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                stream: _bestiesStream,
                builder: (context, bestiesSnap) {
                  if (friendsSnap.hasError || bestiesSnap.hasError) {
                    debugPrint(
                      '仲良しの読み込みエラー: '
                      '${friendsSnap.error ?? bestiesSnap.error}',
                    );
                  }
                  final bool loading =
                      !friendsSnap.hasData || !bestiesSnap.hasData;

                  final friends = <String, _Friend>{
                    for (final doc
                        in friendsSnap.data?.docs ??
                            const <
                              QueryDocumentSnapshot<Map<String, dynamic>>
                            >[])
                      // 💡 最新のプロフィールが読めていればそちらを使う
                      doc.id: _profiles[doc.id] ?? _Friend.fromDoc(doc),
                  };
                  final bestieIds = _idsOf(bestiesSnap.data);
                  // 💡 友達を解除した人は表示しない
                  final besties = [
                    for (final id in bestieIds)
                      if (friends[id] != null) friends[id]!,
                  ];

                  // 最新のプロフィールを読む（仲良し → ほかの友達 の順）
                  if (!loading) {
                    _loadProfiles([
                      ...besties.map((b) => b.id),
                      ...friends.keys.where((id) => !bestieIds.contains(id)),
                    ]);
                  }

                  return _buildBook(
                    loading: loading,
                    besties: besties,
                    allFriends: friends.values.toList(),
                  );
                },
              );
            },
          ),
        ),
      ),
    );
  }

  // ==========================================================================
  // ノート（上に登録ボタン、その下にノート。いちばん下は少しあける）
  // ==========================================================================
  Widget _buildBook({
    required bool loading,
    required List<_Friend> besties,
    required List<_Friend> allFriends,
  }) {
    return Column(
      children: [
        const SizedBox(height: 4),
        // --- 仲良しな人を登録する（真ん中）---
        Center(
          child: _RegisterButton(
            onTap: loading
                ? null
                : () => _openRegisterSheet(allFriends, besties),
          ),
        ),
        const SizedBox(height: 16),
        // --- ノート ---
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: BestieNotebook(
              child: loading
                  ? const Center(child: CircularProgressIndicator())
                  : _buildPageContent(besties, allFriends),
            ),
          ),
        ),
        // --- 下の空白 ---
        const SizedBox(height: 28),
      ],
    );
  }

  Widget _buildPageContent(List<_Friend> besties, List<_Friend> allFriends) {
    // まだ誰も登録していないとき
    if (besties.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'まだ登録されていません\n上のボタンから、仲良しな人を登録してね',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: _kSubText, height: 1.7),
          ),
        ),
      );
    }

    final int pageCount = ((besties.length - 1) ~/ _kPerPage) + 1;
    final int page = _page.clamp(0, pageCount - 1);

    Widget grid(int pageIndex) => LayoutBuilder(
      builder: (context, constraints) {
        const double gap = 10;
        final double cellW = (constraints.maxWidth - gap * 2) / 3;
        final double cellH = (constraints.maxHeight - gap * 2) / 3;
        return GridView.count(
          crossAxisCount: 3,
          physics: const NeverScrollableScrollPhysics(),
          padding: EdgeInsets.zero,
          mainAxisSpacing: gap,
          crossAxisSpacing: gap,
          childAspectRatio: cellH > 0 ? cellW / cellH : 1,
          children: [
            for (var k = 0; k < _kPerPage; k++)
              () {
                final int i = pageIndex * _kPerPage + k;
                // 💡 空いているマスは何も表示しない
                if (i >= besties.length) return const SizedBox.shrink();
                final f = besties[i];
                return _BestieSlot(
                  friend: f,
                  onTap: () => _openNote(f),
                  onLongPress: () => _openBestieMenu(f, besties),
                );
              }(),
          ],
        );
      },
    );

    return Column(
      children: [
        Expanded(
          child: PageView.builder(
            controller: _pageController,
            itemCount: pageCount,
            onPageChanged: (i) => setState(() => _page = i),
            itemBuilder: (context, i) => grid(i),
          ),
        ),
        // 何ページ目か（2ページあるときだけ）
        if (pageCount > 1) ...[
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (var i = 0; i < pageCount; i++)
                AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  margin: const EdgeInsets.symmetric(horizontal: 3),
                  width: i == page ? 18 : 7,
                  height: 7,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(4),
                    color: i == page
                        ? AppColors.point
                        : AppColors.point.withValues(alpha: 0.25),
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }

  // ふたりのノート（写真の交換）を開く
  void _openNote(_Friend f) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => BestieNoteScreen(
          peerId: f.id,
          peerName: f.name,
          peerImageUrl: f.imageUrl,
        ),
      ),
    );
  }

  // ==========================================================================
  // 仲良しな人を登録する（友達の中から選ぶ）
  // ==========================================================================
  Future<void> _openRegisterSheet(
    List<_Friend> allFriends,
    List<_Friend> besties,
  ) async {
    final result = await showModalBottomSheet<List<String>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _RegisterSheet(
        friends: allFriends,
        initialIds: besties.map((b) => b.id).toList(),
      ),
    );
    if (result == null) return; // 閉じただけ
    await _saveIds(result);
    if (mounted) _toast('仲良しを保存しました');
  }

  // 登録した人を長押ししたとき（ノート・トーク・外す を選べるシート）
  void _openBestieMenu(_Friend friend, List<_Friend> besties) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (sheetContext) => _BestieMenuSheet(
        friend: friend,
        onOpenNote: () {
          Navigator.pop(sheetContext);
          _openNote(friend);
        },
        onTalk: () {
          Navigator.pop(sheetContext);
          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => TalkScreen(
                userName: friend.name,
                peerId: friend.id,
                peerImageUrl: friend.imageUrl,
              ),
            ),
          );
        },
        onRemove: () async {
          Navigator.pop(sheetContext);
          final ok = await _confirmRemove(friend);
          if (!ok) return;
          await _saveIds([
            for (final b in besties)
              if (b.id != friend.id) b.id,
          ]);
          _toast('${friend.name}さんを仲良しから外しました');
        },
      ),
    );
  }

  // 外す前の確認
  Future<bool> _confirmRemove(_Friend friend) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        title: const Text(
          '仲良しから外しますか？',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
        ),
        content: Text(
          '${friend.name}さんを、あなたの仲良しリストから外します。\n'
          '友達のままなので、トークは今まで通りできます。',
          style: const TextStyle(fontSize: 13.5, height: 1.6, color: _kSubText),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('やめる', style: TextStyle(color: _kSubText)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text(
              '外す',
              style: TextStyle(
                color: Color(0xFFE57373),
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
    return result == true;
  }
}

// ----------------------------------------------------------------------------
// ノート（シンプル）
//  ・少しクリーム色の紙。右と下に、紙の重なりが少しのぞく
//  ・左に、とじ目の帯とぬい目
//  ・左上に「Best Friend」のラベル
//  ・友達は、ラベルの下の広いところに並べる
// ----------------------------------------------------------------------------
class BestieNotebook extends StatelessWidget {
  const BestieNotebook({super.key, required this.child, this.header});

  final Widget child;

  /// 左上に出すもの（なければ「Best Friend」のラベル）
  final Widget? header;

  static const double _spineWidth = 22;
  static const BorderRadius _radius = BorderRadius.only(
    topLeft: Radius.circular(8),
    bottomLeft: Radius.circular(8),
    topRight: Radius.circular(20),
    bottomRight: Radius.circular(20),
  );

  @override
  Widget build(BuildContext context) {
    Widget underPage(double d) => Positioned.fill(
      left: d,
      top: d,
      right: -d,
      bottom: -d,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: _kPageEdge,
          borderRadius: _radius,
          border: Border.all(color: const Color(0x1A5B9BD5)),
        ),
      ),
    );

    return Padding(
      // 下の紙の重なりの分だけ、右と下をあける
      padding: const EdgeInsets.only(right: 6, bottom: 6),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          underPage(6),
          underPage(3),

          // いちばん上の紙
          Positioned.fill(
            child: Container(
              decoration: const BoxDecoration(
                color: _kPaper,
                borderRadius: _radius,
                boxShadow: [
                  BoxShadow(
                    color: Color(0x225B8FCF),
                    blurRadius: 18,
                    offset: Offset(0, 8),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: _radius,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 左のとじ目の帯（ぬい目つき）
                    const SizedBox(
                      width: _spineWidth,
                      child: CustomPaint(painter: _SpinePainter()),
                    ),
                    // 紙の部分
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(14, 16, 16, 18),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            header ?? const _BestFriendLabel(),
                            const SizedBox(height: 14),
                            Expanded(child: child),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// 左のとじ目の帯（右側に影、真ん中にぬい目の点線）
class _SpinePainter extends CustomPainter {
  const _SpinePainter();

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = const LinearGradient(
          colors: [_kSpine, Color(0xFFC8E3F8)],
        ).createShader(rect),
    );
    // 紙との境目の線
    canvas.drawLine(
      Offset(size.width - 0.5, 0),
      Offset(size.width - 0.5, size.height),
      Paint()
        ..color = const Color(0x335B9BD5)
        ..strokeWidth = 1,
    );
    // ぬい目（点線）
    final stitch = Paint()
      ..color = _kStitch
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    final x = size.width * 0.5;
    for (double y = 14; y < size.height - 14; y += 14) {
      canvas.drawLine(Offset(x, y), Offset(x, y + 7), stitch);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// 左上の「Best Friend」のラベル
class _BestFriendLabel extends StatelessWidget {
  const _BestFriendLabel();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: AppColors.point.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: AppColors.point.withValues(alpha: 0.25)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.favorite_rounded, size: 14, color: AppColors.pink),
          const SizedBox(width: 6),
          const Text(
            'Best Friend',
            style: TextStyle(
              fontSize: 15,
              fontStyle: FontStyle.italic,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.3,
              color: _kNavy,
            ),
          ),
        ],
      ),
    );
  }
}

// ----------------------------------------------------------------------------
// 「仲良しな人を登録する」ボタン（マイページの「プロフィールを編集」とそろえる）
// ----------------------------------------------------------------------------
class _RegisterButton extends StatelessWidget {
  const _RegisterButton({required this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final Color point = AppColors.point;
    return Material(
      color: Colors.white.withValues(alpha: 0.92),
      shape: const StadiumBorder(),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 10),
          decoration: const ShapeDecoration(
            shape: StadiumBorder(),
            shadows: _kSoftShadow,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.person_add_alt_1_rounded, size: 18, color: point),
              const SizedBox(width: 8),
              Text(
                '仲良しな人を登録する',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                  color: point,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ----------------------------------------------------------------------------
// マス（登録済み：アイコン＋名前）
// ----------------------------------------------------------------------------
class _BestieSlot extends StatelessWidget {
  const _BestieSlot({
    required this.friend,
    required this.onTap,
    required this.onLongPress,
  });

  final _Friend friend;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      onLongPress: onLongPress,
      child: LayoutBuilder(
        builder: (context, c) {
          // 💡 マスの大きさに合わせて、アイコンの大きさを決める
          final double base = math.max(
            0.0,
            math.min(c.maxWidth, c.maxHeight - 28),
          );
          final double radius = (base / 2 - 6).clamp(18.0, 44.0).toDouble();
          return Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(2.5),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.white,
                  border: Border.all(
                    color: AppColors.point.withValues(alpha: 0.5),
                    width: 1.5,
                  ),
                ),
                child: _Avatar(url: friend.imageUrl, radius: radius),
              ),
              const SizedBox(height: 6),
              Text(
                friend.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.bold,
                  color: _kNavy,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

// 丸いアイコン
class _Avatar extends StatelessWidget {
  const _Avatar({required this.url, required this.radius});

  final String url;
  final double radius;

  @override
  Widget build(BuildContext context) {
    return CircleAvatar(
      radius: radius,
      backgroundColor: AppColors.bgblue,
      child: url.isEmpty
          ? Icon(Icons.person_rounded, size: radius, color: Colors.white)
          : ClipOval(
              child: CachedNetworkImage(
                imageUrl: url,
                width: radius * 2,
                height: radius * 2,
                fit: BoxFit.cover,
                memCacheWidth: 240,
                errorWidget: (_, __, ___) => Icon(
                  Icons.person_rounded,
                  size: radius,
                  color: Colors.white,
                ),
              ),
            ),
    );
  }
}

// ----------------------------------------------------------------------------
// 長押しで出るシート（おしゃれ版）
//  ・上に、ふわっとした水色のグラデーションと、大きなアイコン（白いふち＋色の輪）
//  ・名前の下に「Best Friend」の小さなラベル
//  ・3つのボタンを、丸いアイコン付きのカードで横に並べる
// ----------------------------------------------------------------------------
class _BestieMenuSheet extends StatelessWidget {
  const _BestieMenuSheet({
    required this.friend,
    required this.onOpenNote,
    required this.onTalk,
    required this.onRemove,
  });

  final _Friend friend;
  final VoidCallback onOpenNote;
  final VoidCallback onTalk;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final Color point = AppColors.point;
    const double avatarRadius = 42;

    return Container(
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.vertical(top: Radius.circular(30)),
      ),
      clipBehavior: Clip.antiAlias,
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // --- 上：グラデーションの帯と、大きなアイコン ---
            SizedBox(
              height: 150,
              child: Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.topCenter,
                children: [
                  Container(
                    height: 96,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          point.withValues(alpha: 0.35),
                          AppColors.pink.withValues(alpha: 0.22),
                        ],
                      ),
                    ),
                  ),
                  // 飾り（キラキラ・ハート）
                  Positioned(
                    top: 18,
                    left: 34,
                    child: Icon(
                      Icons.auto_awesome,
                      size: 18,
                      color: Colors.white.withValues(alpha: 0.9),
                    ),
                  ),
                  Positioned(
                    top: 40,
                    right: 40,
                    child: Icon(
                      Icons.favorite_rounded,
                      size: 16,
                      color: Colors.white.withValues(alpha: 0.85),
                    ),
                  ),
                  // つまみ
                  Positioned(
                    top: 10,
                    child: Container(
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.8),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  // アイコン（色の輪 ＋ 白いふち）
                  Positioned(
                    top: 52,
                    child: Container(
                      padding: const EdgeInsets.all(3),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: LinearGradient(
                          colors: [point, AppColors.pink],
                        ),
                        boxShadow: const [
                          BoxShadow(
                            color: Color(0x225B8FCF),
                            blurRadius: 12,
                            offset: Offset(0, 4),
                          ),
                        ],
                      ),
                      child: Container(
                        padding: const EdgeInsets.all(3),
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          color: Colors.white,
                        ),
                        child: _Avatar(
                          url: friend.imageUrl,
                          radius: avatarRadius,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),

            // --- 名前と Best Friend のラベル ---
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Text(
                friend.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w900,
                  color: _kNavy,
                ),
              ),
            ),
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              decoration: BoxDecoration(
                color: point.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.favorite_rounded, size: 12, color: AppColors.pink),
                  const SizedBox(width: 4),
                  Text(
                    'Best Friend',
                    style: TextStyle(
                      fontSize: 12,
                      fontStyle: FontStyle.italic,
                      fontWeight: FontWeight.bold,
                      color: point,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 22),

            // --- 3つのボタン ---
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                children: [
                  _MenuCard(
                    icon: Icons.menu_book_rounded,
                    label: 'ノートを開く',
                    color: point,
                    onTap: onOpenNote,
                  ),
                  const SizedBox(width: 10),
                  _MenuCard(
                    icon: Icons.chat_bubble_rounded,
                    label: 'トークする',
                    color: const Color(0xFF6CC4A1),
                    onTap: onTalk,
                  ),
                  const SizedBox(width: 10),
                  _MenuCard(
                    icon: Icons.heart_broken_rounded,
                    label: '仲良しから外す',
                    color: const Color(0xFFE8A0A8),
                    onTap: onRemove,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 22),
          ],
        ),
      ),
    );
  }
}

// シートのボタン（丸いアイコン＋文字のカード）
class _MenuCard extends StatelessWidget {
  const _MenuCard({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Material(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(20),
        child: InkWell(
          borderRadius: BorderRadius.circular(20),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 6),
            child: Column(
              children: [
                Container(
                  width: 46,
                  height: 46,
                  decoration: BoxDecoration(
                    color: color,
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: color.withValues(alpha: 0.35),
                        blurRadius: 10,
                        offset: const Offset(0, 4),
                      ),
                    ],
                  ),
                  child: Icon(icon, color: Colors.white, size: 22),
                ),
                const SizedBox(height: 8),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: _kNavy,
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

// ----------------------------------------------------------------------------
// 仲良しな人を選ぶシート（友達の一覧から、18人まで選べる）
// ----------------------------------------------------------------------------
class _RegisterSheet extends StatefulWidget {
  const _RegisterSheet({required this.friends, required this.initialIds});

  final List<_Friend> friends;
  final List<String> initialIds;

  @override
  State<_RegisterSheet> createState() => _RegisterSheetState();
}

class _RegisterSheetState extends State<_RegisterSheet> {
  late final List<String> _selected = [...widget.initialIds];
  String _query = '';

  void _toggle(String id) {
    setState(() {
      if (_selected.contains(id)) {
        _selected.remove(id);
      } else if (_selected.length >= _kMaxBesties) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(
              content: Text('仲良しは18人までです。だれかを外してから選んでね'),
              behavior: SnackBarBehavior.floating,
            ),
          );
      } else {
        _selected.add(id); // 選んだ順にページに並ぶ
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final Color point = AppColors.point;
    final q = _query.trim().toLowerCase();
    final list = q.isEmpty
        ? widget.friends
        : widget.friends
              .where((f) => f.name.toLowerCase().contains(q))
              .toList();

    return Container(
      height: MediaQuery.sizeOf(context).height * 0.82,
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          children: [
            Container(
              width: 40,
              height: 4,
              margin: const EdgeInsets.only(top: 12, bottom: 14),
              decoration: BoxDecoration(
                color: Colors.grey[300],
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                children: [
                  const Expanded(
                    child: Text(
                      '仲良しな人を登録する',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w900,
                        color: _kNavy,
                      ),
                    ),
                  ),
                  Text(
                    '${_selected.length} / $_kMaxBesties',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.bold,
                      color: point,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            // 名前でさがす
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: TextField(
                onChanged: (v) => setState(() => _query = v),
                decoration: InputDecoration(
                  hintText: '名前でさがす',
                  prefixIcon: const Icon(Icons.search_rounded),
                  isDense: true,
                  filled: true,
                  fillColor: const Color(0xFFF3F6FA),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: widget.friends.isEmpty
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(24),
                        child: Text(
                          'まだ友達がいません。\n友達になった人を、仲良しに登録できます。',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: _kSubText, height: 1.6),
                        ),
                      ),
                    )
                  : ListView.builder(
                      itemCount: list.length,
                      itemBuilder: (context, i) {
                        final f = list[i];
                        final bool on = _selected.contains(f.id);
                        return ListTile(
                          onTap: () => _toggle(f.id),
                          leading: _Avatar(url: f.imageUrl, radius: 22),
                          title: Text(
                            f.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              color: _kNavy,
                            ),
                          ),
                          trailing: Icon(
                            on
                                ? Icons.favorite_rounded
                                : Icons.favorite_border_rounded,
                            color: on ? AppColors.pink : _kSubText,
                          ),
                        );
                      },
                    ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
              child: SizedBox(
                width: double.infinity,
                height: 50,
                child: ElevatedButton(
                  onPressed: () => Navigator.pop(context, _selected),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: point,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    shape: const StadiumBorder(),
                  ),
                  child: const Text(
                    '保存する',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                ),
              ),
            ),
          ],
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
