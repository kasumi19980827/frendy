import 'dart:io';
import 'dart:typed_data';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:matching_app/constants/app_colors.dart';
import 'package:matching_app/screens/bestie/bestie_screen.dart';

// ============================================================================
// ふたりのノート（仲良しの人と、写真を見せ合うページ）
//
//  ・いちばん上に日付。左右にめくると、1週間前（6日前）までさかのぼれる
//  ・上半分：相手がのせた、その日の写真（横にスクロール）
//  ・下半分：自分がのせた、その日の写真（のせられるのは「きょう」のページだけ）
//  ・既読：相手が自分の写真を見ると、その写真に「既読」が付く
//  ・1日にのせられる枚数：フリー 1枚 ／ ライト 3枚 ／ プレミアム 5枚
//    （サーバーの setBestiePhoto でも確認する）
//  ・ノートの大きさは、仲良しリストのノートと同じ
//  ・写真をのせると、相手のトークにお知らせが届く（サーバーの setBestiePhoto が送る）
//  ・自分の写真は、右上のゴミ箱ボタン（または長押し）で消せる
//    （サーバーの deleteBestiePhoto が消す。きょうの写真を消すと、その分またのせられる）
//
// 💡 保存場所
//    写真：Storage の bestie_photos/{自分のID}/{ふたりのID}/{時刻}.jpg
//    記録：Firestore の bestie_notes/{ふたりのID}/days/{日付}
//          photos.{ID}：その人のその日の写真のリスト（[{path, uploadedAt}, …]）
//          readAt.{ID}：その人が最後に見た時刻
//    「ふたりのID」は、2人のIDを小さい順に _ でつないだもの（トークと同じ）
// ============================================================================

const String _kFunctionsRegion = 'asia-northeast1';
const String _kStorageBucket = 'gs://frendy-app-project.firebasestorage.app';
const Duration _kNetworkTimeout = Duration(seconds: 30);
const int _kMaxImageBytes = 8 * 1024 * 1024;
const int _kDays = 7; // きょう ＋ 6日前まで（1週間分）

const Color _kNavy = Color(0xFF34507A);
const Color _kSubText = Color(0xFF8295AE);

const List<String> _kWeekdays = ['月', '火', '水', '木', '金', '土', '日'];

// 日本時間の今日（日付の区切りはサーバーと同じ日本時間）
DateTime _jstNow() => DateTime.now().toUtc().add(const Duration(hours: 9));

String _dateKey(DateTime jst) =>
    '${jst.year}-${jst.month.toString().padLeft(2, '0')}-${jst.day.toString().padLeft(2, '0')}';

String _dateLabel(DateTime jst) =>
    '${jst.year}年${jst.month}月${jst.day}日（${_kWeekdays[jst.weekday - 1]}）';

// 💡 今使えるプラン（無料体験の期限が切れていれば、体験前のプラン）
String _effectivePlan(Map<String, dynamic> d) {
  final raw = d['plan'];
  final plan = raw is String ? raw : 'free';
  if (d['planSource'] != 'trial') return plan;
  final expires = d['planExpiresAt'];
  if (expires is Timestamp && expires.toDate().isAfter(DateTime.now())) {
    return plan;
  }
  final before = d['planBeforeTrial'];
  return before is String ? before : 'free';
}

// 💡 1日にのせられる写真の枚数（index.ts の BESTIE_PHOTO_LIMITS とそろえる）
int _dailyLimitOf(String plan) => switch (plan) {
  'premium' || 'standard' => 5,
  'light' => 3,
  _ => 1,
};

typedef _Photo = ({String path, String? url, Timestamp? uploadedAt});

// その人の、その日の写真（古い順）。以前の「1枚だけ」の形にも対応する
List<_Photo> _photosOf(Map<String, dynamic> day, String uid) {
  final photos = day['photos'];
  if (photos is! Map) return const [];
  final raw = photos[uid];
  final list = raw is List ? raw : (raw is Map ? [raw] : const []);
  final result = <_Photo>[];
  for (final p in list) {
    if (p is! Map) continue;
    final path = p['path'];
    if (path is! String || path.isEmpty) continue;
    final at = p['uploadedAt'];
    final url = p['url'];
    result.add((
      path: path,
      url: url is String && url.startsWith('https://') ? url : null,
      uploadedAt: at is Timestamp ? at : null,
    ));
  }
  return result;
}

// 🔒 写真の「撮影場所（GPS）」「機種」などの情報（EXIF）を消して、JPEG に作り直す。
//    スマホの写真には撮った場所が入っていることがあり、そのまま渡すと
//    相手に自宅などの場所がわかってしまう。向きだけは画像に反映してから消す。
//    重い処理なので、compute で別の処理として動かす（画面が固まらないように）
Uint8List? _reencodeWithoutMetadata(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) return null;
  final oriented = img.bakeOrientation(decoded);
  oriented.exif = img.ExifData();
  return Uint8List.fromList(img.encodeJpg(oriented, quality: 85));
}

// 端末に残った一時ファイルを消す（失敗しても気にしない）
void _deleteQuietly(File? file) {
  if (file == null) return;
  file.delete().catchError((Object _) => file);
}

Timestamp? _readAtOf(Map<String, dynamic> day, String uid) {
  final readAt = day['readAt'];
  if (readAt is! Map) return null;
  final t = readAt[uid];
  return t is Timestamp ? t : null;
}

class BestieNoteScreen extends StatefulWidget {
  const BestieNoteScreen({
    super.key,
    required this.peerId,
    required this.peerName,
    required this.peerImageUrl,
  });

  final String peerId;
  final String peerName;
  final String peerImageUrl;

  @override
  State<BestieNoteScreen> createState() => _BestieNoteScreenState();
}

class _BestieNoteScreenState extends State<BestieNoteScreen> {
  late final String _myId;
  late final String _pairId;
  late final DateTime _today; // 画面を開いた日（日本時間）
  late final CollectionReference<Map<String, dynamic>> _daysRef;

  Stream<DocumentSnapshot<Map<String, dynamic>>>? _meStream;
  Stream<DocumentSnapshot<Map<String, dynamic>>>? _todayStream; // 上の枚数表示用

  // 💡 ページ：0 がきょう、1 が昨日 … 6 が6日前
  //    reverse にしているので、右にめくる（指を右に動かす）と前の日になる
  final PageController _pageController = PageController();
  int _page = 0;

  bool _uploading = false;
  bool _deleting = false; // 写真を消している途中

  // 写真の表示用URL（Storage の場所 → URL）。一度取ったら使い回す
  final Map<String, Future<String>> _urlCache = {};

  @override
  void initState() {
    super.initState();
    _myId = FirebaseAuth.instance.currentUser?.uid ?? '';
    _pairId = ([_myId, widget.peerId]..sort()).join('_');
    _today = _jstNow();
    _daysRef = FirebaseFirestore.instance
        .collection('bestie_notes')
        .doc(_pairId)
        .collection('days');
    if (_myId.isNotEmpty) {
      _meStream = FirebaseFirestore.instance
          .collection('users')
          .doc(_myId)
          .snapshots();
      _todayStream = _daysRef.doc(_dateKey(_today)).snapshots();
    }
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  DateTime _dayOf(int page) => _today.subtract(Duration(days: page));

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

  // 💡 写真のURL：サーバーが入れた url があればそれを使い、なければ Storage に聞く
  Future<String> _urlOf(String path) {
    return _urlCache.putIfAbsent(
      path,
      () => FirebaseStorage.instanceFor(
        bucket: _kStorageBucket,
      ).ref(path).getDownloadURL(),
    );
  }

  void _goTo(int page) {
    if (page < 0 || page >= _kDays) return;
    _pageController.animateToPage(
      page,
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOut,
    );
  }

  // ==========================================================================
  // きょうの写真をアップロードする
  // ==========================================================================
  Future<void> _pickAndUpload() async {
    if (_uploading) return;
    File? picked0;
    File? clean;
    // 💡 日付が変わっていたら、サーバーの「きょう」とずれるので開き直してもらう
    if (_dateKey(_jstNow()) != _dateKey(_today)) {
      _toast('日付が変わりました。ノートを開き直してください');
      return;
    }
    try {
      final XFile? picked = await ImagePicker().pickImage(
        source: ImageSource.gallery,
        imageQuality: 70,
        maxWidth: 1600,
        maxHeight: 1600,
      );
      if (picked == null) return;
      picked0 = File(picked.path);
      if (await picked0.length() > _kMaxImageBytes * 3) {
        _toast('ファイルサイズが大きすぎます', isError: true);
        return;
      }
      if (!mounted) return;
      setState(() => _uploading = true);

      // 🔒 撮影場所などの情報を消した JPEG を作る（作れない写真はのせない）
      final cleaned = await compute(
        _reencodeWithoutMetadata,
        await picked0.readAsBytes(),
      );
      if (cleaned == null) {
        _toast('この写真は使えません。別の写真を選んでください', isError: true);
        return;
      }
      if (cleaned.length > _kMaxImageBytes) {
        _toast('ファイルサイズが大きすぎます（上限8MB）', isError: true);
        return;
      }
      clean = File('${picked.path}_clean.jpg');
      await clean.writeAsBytes(cleaned, flush: true);
      final File file = clean;

      // ① Storage に保存
      final path =
          'bestie_photos/$_myId/$_pairId/${DateTime.now().millisecondsSinceEpoch}.jpg';
      await FirebaseStorage.instanceFor(bucket: _kStorageBucket)
          .ref(path)
          .putFile(file, SettableMetadata(contentType: 'image/jpeg'))
          .timeout(_kNetworkTimeout);

      // ② サーバーで確認して、きょうのノートに登録（相手にお知らせも届く）
      await FirebaseFunctions.instanceFor(region: _kFunctionsRegion)
          .httpsCallable(
            'setBestiePhoto',
            options: HttpsCallableOptions(timeout: _kNetworkTimeout),
          )
          .call({'peerId': widget.peerId, 'path': path});
      _toast('写真をのせました');
    } on FirebaseFunctionsException catch (e) {
      debugPrint('写真の登録エラー: ${e.code} ${e.message}');
      _toast(e.message ?? '写真をのせられませんでした', isError: true);
    } on FirebaseException catch (e) {
      debugPrint('写真のアップロードエラー: ${e.code} ${e.message}');
      _toast('写真をアップロードできませんでした', isError: true);
    } catch (e) {
      debugPrint('写真のアップロードエラー: ${e.runtimeType}');
      _toast('写真をアップロードできませんでした', isError: true);
    } finally {
      // 🔒 端末に残る一時ファイル（元の写真・作り直した写真）を消す
      _deleteQuietly(picked0);
      _deleteQuietly(clean);
      if (mounted) setState(() => _uploading = false);
    }
  }

  // ==========================================================================
  // 自分の写真を消す
  // ==========================================================================
  Future<void> _deletePhoto(_Photo photo, String date) async {
    if (_deleting) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text(
          '写真を削除',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        content: Text(
          'この写真をノートから削除しますか？\n'
          '${widget.peerName}さんからも見えなくなります。',
          style: const TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('キャンセル', style: TextStyle(color: Colors.grey)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text(
              '削除する',
              style: TextStyle(color: Colors.red, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    setState(() => _deleting = true);
    try {
      await FirebaseFunctions.instanceFor(region: _kFunctionsRegion)
          .httpsCallable(
            'deleteBestiePhoto',
            options: HttpsCallableOptions(timeout: _kNetworkTimeout),
          )
          .call({'peerId': widget.peerId, 'path': photo.path, 'date': date});
      _urlCache.remove(photo.path);
      _toast('写真を削除しました');
    } on FirebaseFunctionsException catch (e) {
      debugPrint('写真の削除エラー: ${e.code} ${e.message}');
      _toast(e.message ?? '写真を削除できませんでした', isError: true);
    } catch (e) {
      debugPrint('写真の削除エラー: $e');
      _toast('写真を削除できませんでした', isError: true);
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  // ==========================================================================
  // 画面
  // ==========================================================================
  @override
  Widget build(BuildContext context) {
    return PatternBackground(
      child: Scaffold(
        backgroundColor: AppColors.scaffoldBg,
        appBar: AppBar(
          backgroundColor: AppColors.appbarBg,
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
          elevation: 0,
          centerTitle: true,
          iconTheme: IconThemeData(color: AppColors.appbarText),
          title: Text(
            '${widget.peerName}さんとのノート',
            style: TextStyle(
              fontWeight: FontWeight.bold,
              color: AppColors.appbarText,
              fontSize: 17,
            ),
          ),
        ),
        body: _myId.isEmpty
            ? const Center(child: Text('ログインが必要です'))
            : StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                stream: _meStream,
                builder: (context, meSnap) {
                  final me = meSnap.data?.data() ?? const <String, dynamic>{};
                  final int limit = _dailyLimitOf(_effectivePlan(me));
                  return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                    stream: _todayStream,
                    builder: (context, todaySnap) {
                      final today =
                          todaySnap.data?.data() ?? const <String, dynamic>{};
                      final int used = _photosOf(today, _myId).length;
                      final bool canAdd = used < limit && !_uploading;
                      return _buildLayout(
                        limit: limit,
                        used: used,
                        canAdd: canAdd,
                      );
                    },
                  );
                },
              ),
      ),
    );
  }

  // 💡 仲良しリストの画面と同じ並び（上にボタン1つ分 → ノート → 下の空白）にして、
  //    ノートの大きさをそろえる
  Widget _buildLayout({
    required int limit,
    required int used,
    required bool canAdd,
  }) {
    return Column(
      children: [
        const SizedBox(height: 4),
        // --- きょうの写真の枚数（押すと写真をのせる）---
        Center(
          child: _TopPill(
            icon: Icons.add_a_photo_rounded,
            text: 'きょうの写真  $used / $limit 枚',
            onTap: canAdd ? _pickAndUpload : null,
          ),
        ),
        const SizedBox(height: 16),
        // --- ノート ---
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: BestieNotebook(
              header: _DateHeader(
                label: _dateLabel(_dayOf(_page)),
                isToday: _page == 0,
                onOlder: _page < _kDays - 1 ? () => _goTo(_page + 1) : null,
                onNewer: _page > 0 ? () => _goTo(_page - 1) : null,
              ),
              child: PageView.builder(
                controller: _pageController,
                reverse: true, // 右にめくると前の日
                itemCount: _kDays,
                onPageChanged: (i) => setState(() => _page = i),
                itemBuilder: (context, i) => _DayPage(
                  // 💡 日付ごとに別の部品にする（読み込みが混ざらないように）
                  key: ValueKey(_dateKey(_dayOf(i))),
                  dayRef: _daysRef.doc(_dateKey(_dayOf(i))),
                  myId: _myId,
                  peerId: widget.peerId,
                  peerName: widget.peerName,
                  isToday: i == 0,
                  canAdd: canAdd,
                  limit: limit,
                  uploading: _uploading,
                  onUpload: _pickAndUpload,
                  urlOf: _urlOf,
                  deleting: _deleting,
                  onDelete: _deletePhoto,
                ),
              ),
            ),
          ),
        ),
        // --- 下の空白 ---
        const SizedBox(height: 28),
      ],
    );
  }
}

// ----------------------------------------------------------------------------
// 1日分のページ（上：相手の写真 ／ 下：自分の写真）
// ----------------------------------------------------------------------------
class _DayPage extends StatefulWidget {
  const _DayPage({
    super.key,
    required this.dayRef,
    required this.myId,
    required this.peerId,
    required this.peerName,
    required this.isToday,
    required this.canAdd,
    required this.limit,
    required this.uploading,
    required this.onUpload,
    required this.urlOf,
    required this.deleting,
    required this.onDelete,
  });

  final DocumentReference<Map<String, dynamic>> dayRef;
  final String myId;
  final String peerId;
  final String peerName;
  final bool isToday;
  final bool canAdd; // まだのせられるか（その日の上限に達していない）
  final int limit; // 1日にのせられる枚数
  final bool uploading;
  final VoidCallback onUpload;
  final Future<String> Function(String path) urlOf;
  final bool deleting; // 写真を消している途中
  final Future<void> Function(_Photo photo, String date) onDelete;

  @override
  State<_DayPage> createState() => _DayPageState();
}

class _DayPageState extends State<_DayPage> {
  late final Stream<DocumentSnapshot<Map<String, dynamic>>> _stream = widget
      .dayRef
      .snapshots();

  // 既読をつけた相手の写真（同じ写真に何度も書き込まないため）
  String? _markedPeerPath;

  // 💡 相手の写真を見たら「既読」をつける（自分の分の readAt だけ書き換えられる）
  void _markReadIfNeeded(Map<String, dynamic> day) {
    final peer = _photosOf(day, widget.peerId);
    if (peer.isEmpty) return;
    final latest = peer.last;
    if (latest.uploadedAt == null || _markedPeerPath == latest.path) return;
    _markedPeerPath = latest.path;
    final myRead = _readAtOf(day, widget.myId);
    if (myRead != null && myRead.compareTo(latest.uploadedAt!) >= 0) return;
    widget.dayRef
        .update({'readAt.${widget.myId}': FieldValue.serverTimestamp()})
        .catchError((Object e) {
          debugPrint('既読の書き込みエラー: $e');
          _markedPeerPath = null; // 次に表示したときにもう一度
        });
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: _stream,
      builder: (context, snap) {
        if (snap.hasError) debugPrint('ノートの読み込みエラー: ${snap.error}');
        if (!snap.hasData && !snap.hasError) {
          return const Center(child: CircularProgressIndicator());
        }
        final day = snap.data?.data() ?? const <String, dynamic>{};
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _markReadIfNeeded(day),
        );
        return _buildPhotos(day);
      },
    );
  }

  Widget _buildPhotos(Map<String, dynamic> day) {
    final peer = _photosOf(day, widget.peerId);
    final mine = _photosOf(day, widget.myId);
    final peerRead = _readAtOf(day, widget.peerId);

    // 💡 自分の写真が既読か：相手が見た時刻 ≧ その写真をのせた時刻
    bool isRead(_Photo p) =>
        p.uploadedAt != null &&
        peerRead != null &&
        peerRead.compareTo(p.uploadedAt!) >= 0;

    final bool showAdd = widget.isToday && widget.canAdd;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // --- 上：相手の写真 ---
        _SectionLabel(
          icon: Icons.favorite_rounded,
          text: '${widget.peerName}さんの写真',
          trailing: peer.isEmpty ? null : '${peer.length}枚',
        ),
        const SizedBox(height: 6),
        Expanded(
          child: _PhotoStrip(
            photos: peer,
            urlOf: widget.urlOf,
            emptyText: widget.isToday ? 'まだ写真がありません' : '写真はありません',
          ),
        ),
        const SizedBox(height: 12),

        // --- 下：自分の写真 ---
        _SectionLabel(
          icon: Icons.photo_camera_rounded,
          text: 'あなたの写真',
          trailing: widget.isToday
              ? '${mine.length} / ${widget.limit}枚'
              : (mine.isEmpty ? null : '${mine.length}枚'),
        ),
        const SizedBox(height: 6),
        Expanded(
          child: _PhotoStrip(
            photos: mine,
            urlOf: widget.urlOf,
            isRead: isRead,
            emptyText: widget.isToday
                ? (widget.canAdd ? 'タップして、きょうの写真をのせよう' : '写真はありません')
                : '写真はありません',
            onAdd: showAdd ? widget.onUpload : null,
            adding: widget.isToday && widget.uploading,
            // 💡 自分の写真だけ消せる（ページの日付＝ドキュメントのID）
            onDelete: (p) => widget.onDelete(p, widget.dayRef.id),
            deleting: widget.deleting,
          ),
        ),
      ],
    );
  }
}

// ----------------------------------------------------------------------------
// 写真の表示（1枚ずつ、わくいっぱいの同じ大きさで表示。横にスクロールして次の写真へ）
//  ・何枚になっても、写真の大きさは変わらない
//  ・1枚もないとき：わく全体を押して、写真をのせる
//  ・2枚目からは：右下の「＋」ボタンで追加する
//  ・下に「何枚目か」の点、左上に「2 / 3」
//  💡 写真の上で横にスワイプすると写真が切り替わる。
//     日付を変えるときは、上の「‹ ›」か、写真の外（見出しのあたり）をスワイプする
// ----------------------------------------------------------------------------
class _PhotoStrip extends StatefulWidget {
  const _PhotoStrip({
    required this.photos,
    required this.urlOf,
    required this.emptyText,
    this.isRead,
    this.onAdd,
    this.adding = false,
    this.onDelete,
    this.deleting = false,
  });

  final List<_Photo> photos;
  final Future<String> Function(String path) urlOf;
  final String emptyText;
  final bool Function(_Photo)? isRead; // 自分の写真のときだけ（既読の表示）
  final VoidCallback? onAdd;
  final bool adding;
  final void Function(_Photo)? onDelete; // 自分の写真のときだけ（削除ボタン）
  final bool deleting;

  @override
  State<_PhotoStrip> createState() => _PhotoStripState();
}

class _PhotoStripState extends State<_PhotoStrip> {
  final PageController _controller = PageController();
  int _index = 0;
  int _lastCount = 0;

  @override
  void didUpdateWidget(covariant _PhotoStrip old) {
    super.didUpdateWidget(old);
    // 💡 写真が増えたら、新しい写真のページへ自動で移る
    final int count = widget.photos.length;
    if (count > _lastCount && _lastCount > 0 && _controller.hasClients) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _controller.hasClients) {
          _controller.animateToPage(
            count - 1,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOut,
          );
        }
      });
    }
    _lastCount = count;
  }

  @override
  void initState() {
    super.initState();
    _lastCount = widget.photos.length;
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final photos = widget.photos;
    final bool addTile = widget.onAdd != null || widget.adding;

    // 写真がなくて、のせることもできないとき
    if (photos.isEmpty && !addTile) {
      return _PhotoFrame(child: _EmptyPhoto(text: widget.emptyText));
    }

    // 1枚もないとき：わく全体が「写真をのせる」ボタン
    if (photos.isEmpty) {
      return _PhotoFrame(
        onTap: widget.adding ? null : widget.onAdd,
        child: widget.adding
            ? const Center(child: CircularProgressIndicator())
            : _EmptyPhoto(
                text: widget.emptyText,
                icon: Icons.add_a_photo_rounded,
              ),
      );
    }

    final int pageCount = photos.length;
    final int index = _index.clamp(0, pageCount - 1);

    return Stack(
      children: [
        PageView.builder(
          controller: _controller,
          itemCount: pageCount,
          onPageChanged: (i) => setState(() => _index = i),
          itemBuilder: (context, i) {
            final p = photos[i];
            final bool canDelete = widget.onDelete != null;
            return _PhotoFrame(
              onTap: () => _openFull(context, p),
              // 💡 自分の写真は、長押しでも消せる
              onLongPress: canDelete && !widget.deleting
                  ? () => widget.onDelete!(p)
                  : null,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _NetworkPhoto(
                    future: p.url != null
                        ? Future.value(p.url!)
                        : widget.urlOf(p.path),
                  ),
                  // 右上：既読 ＋ 削除ボタン
                  Positioned(
                    right: 8,
                    top: 8,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (widget.isRead != null && widget.isRead!(p))
                          _Badge(text: '既読', color: AppColors.point),
                        if (canDelete) ...[
                          const SizedBox(width: 6),
                          _DeleteButton(
                            busy: widget.deleting,
                            onTap: () => widget.onDelete!(p),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        ),

        // 左上：何枚目か（写真が2枚以上のとき）
        if (photos.length > 1 && index < photos.length)
          Positioned(
            left: 8,
            top: 8,
            child: _Badge(
              text: '${index + 1} / ${photos.length}',
              color: const Color(0xFF34507A),
            ),
          ),

        // 下：ページの点（2枚以上のとき）
        if (pageCount > 1)
          Positioned(
            left: 0,
            right: 0,
            bottom: 8,
            child: IgnorePointer(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (var i = 0; i < pageCount; i++)
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 200),
                      margin: const EdgeInsets.symmetric(horizontal: 2.5),
                      width: i == index ? 16 : 6,
                      height: 6,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(3),
                        color: i == index
                            ? Colors.white
                            : Colors.white.withValues(alpha: 0.55),
                        boxShadow: const [
                          BoxShadow(color: Color(0x33000000), blurRadius: 2),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),

        // 右下：2枚目からの追加ボタン（まだのせられるときだけ）
        if (addTile)
          Positioned(
            right: 8,
            bottom: 8,
            child: Material(
              color: AppColors.point,
              shape: const CircleBorder(),
              elevation: 3,
              shadowColor: const Color(0x555B8FCF),
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: widget.adding ? null : widget.onAdd,
                child: SizedBox(
                  width: 42,
                  height: 42,
                  child: widget.adding
                      ? const Padding(
                          padding: EdgeInsets.all(11),
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Icon(
                          Icons.add_rounded,
                          color: Colors.white,
                          size: 26,
                        ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  // タップで写真を大きく表示
  void _openFull(BuildContext context, _Photo p) {
    showDialog<void>(
      context: context,
      useRootNavigator: true,
      barrierColor: Colors.black87,
      builder: (dialogContext) => GestureDetector(
        onTap: () => Navigator.pop(dialogContext),
        child: Center(
          child: FutureBuilder<String>(
            future: p.url != null ? Future.value(p.url!) : widget.urlOf(p.path),
            builder: (context, snap) => snap.hasData
                ? InteractiveViewer(
                    child: CachedNetworkImage(
                      imageUrl: snap.data!,
                      fit: BoxFit.contain,
                    ),
                  )
                : const CircularProgressIndicator(color: Colors.white),
          ),
        ),
      ),
    );
  }
}

// 写真の右上の削除ボタン（白い丸にゴミ箱）
class _DeleteButton extends StatelessWidget {
  const _DeleteButton({required this.onTap, this.busy = false});

  final VoidCallback onTap;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.white.withValues(alpha: 0.9),
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: busy ? null : onTap,
        child: SizedBox(
          width: 30,
          height: 30,
          child: busy
              ? const Padding(
                  padding: EdgeInsets.all(8),
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(
                  Icons.delete_outline_rounded,
                  size: 18,
                  color: Colors.redAccent,
                ),
        ),
      ),
    );
  }
}

// 写真の上にのせる小さなラベル（既読・枚数）
class _Badge extends StatelessWidget {
  const _Badge({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.9),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.bold,
          color: color,
        ),
      ),
    );
  }
}

// ----------------------------------------------------------------------------
// いちばん上の丸いボタン（仲良しリストの「仲良しな人を登録する」と同じ見た目・大きさ）
// ----------------------------------------------------------------------------
class _TopPill extends StatelessWidget {
  const _TopPill({required this.icon, required this.text, this.onTap});

  final IconData icon;
  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final Color color = onTap == null ? _kSubText : AppColors.point;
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
            shadows: [
              BoxShadow(
                color: Color(0x1A5B8FCF),
                blurRadius: 14,
                offset: Offset(0, 5),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 18, color: color),
              const SizedBox(width: 8),
              Text(
                text,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                  color: color,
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
// 部品
// ----------------------------------------------------------------------------

// いちばん上の日付（左右の矢印で、前の日・次の日へ）
class _DateHeader extends StatelessWidget {
  const _DateHeader({
    required this.label,
    required this.isToday,
    this.onOlder,
    this.onNewer,
  });

  final String label;
  final bool isToday;
  final VoidCallback? onOlder; // 前の日へ（なければ押せない）
  final VoidCallback? onNewer; // 次の日へ（なければ押せない）

  @override
  Widget build(BuildContext context) {
    final Color point = AppColors.point;
    Widget arrow(IconData icon, VoidCallback? onTap, String tip) => IconButton(
      tooltip: tip,
      onPressed: onTap,
      visualDensity: VisualDensity.compact,
      icon: Icon(
        icon,
        size: 22,
        color: onTap == null ? point.withValues(alpha: 0.25) : point,
      ),
    );

    return Row(
      children: [
        arrow(Icons.chevron_left_rounded, onOlder, '前の日'),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w900,
                  color: _kNavy,
                ),
              ),
              if (isToday)
                Text(
                  'きょう',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                    color: point,
                  ),
                ),
            ],
          ),
        ),
        arrow(Icons.chevron_right_rounded, onNewer, '次の日'),
      ],
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel({required this.icon, required this.text, this.trailing});

  final IconData icon;
  final String text;
  final String? trailing; // 右はしに出す小さな文字（枚数など）

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 15, color: AppColors.point),
        const SizedBox(width: 5),
        Expanded(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.bold,
              color: _kNavy,
            ),
          ),
        ),
        if (trailing != null)
          Text(
            trailing!,
            style: const TextStyle(fontSize: 11.5, color: _kSubText),
          ),
      ],
    );
  }
}

// 写真のわく（角丸・うすい水色のふち）
class _PhotoFrame extends StatelessWidget {
  const _PhotoFrame({required this.child, this.onTap, this.onLongPress});

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.point.withValues(alpha: 0.06),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: AppColors.point.withValues(alpha: 0.25)),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(onTap: onTap, onLongPress: onLongPress, child: child),
    );
  }
}

class _EmptyPhoto extends StatelessWidget {
  const _EmptyPhoto({required this.text, this.icon = Icons.image_outlined});

  final String text;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 34, color: AppColors.point.withValues(alpha: 0.6)),
          const SizedBox(height: 6),
          Text(text, style: const TextStyle(fontSize: 12.5, color: _kSubText)),
        ],
      ),
    );
  }
}

// Storage の写真を表示する
class _NetworkPhoto extends StatelessWidget {
  const _NetworkPhoto({required this.future});

  final Future<String> future;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<String>(
      future: future,
      builder: (context, snap) {
        if (snap.hasError) {
          debugPrint('写真のURLの取得エラー: ${snap.error}');
          return const _EmptyPhoto(
            text: '写真を読み込めませんでした',
            icon: Icons.broken_image_outlined,
          );
        }
        if (!snap.hasData) {
          return const Center(child: CircularProgressIndicator(strokeWidth: 2));
        }
        return CachedNetworkImage(
          imageUrl: snap.data!,
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
          memCacheWidth: 1000,
          placeholder: (_, __) =>
              const Center(child: CircularProgressIndicator(strokeWidth: 2)),
          errorWidget: (_, url, error) {
            debugPrint('写真の表示エラー: $error');
            return const _EmptyPhoto(
              text: '写真を読み込めませんでした',
              icon: Icons.broken_image_outlined,
            );
          },
        );
      },
    );
  }
}
