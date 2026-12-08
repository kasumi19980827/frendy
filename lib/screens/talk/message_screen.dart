import 'dart:async';
import 'dart:math' as math;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:matching_app/constants/app_colors.dart';
import 'package:matching_app/screens/auth/identity_verification_screen.dart';
import 'package:matching_app/screens/mypage/mypage_screen.dart';
import 'package:matching_app/screens/talk/talk_screen.dart';

// ============================================================================
// トーク一覧
//
// chat_rooms/{小さいuid}_{大きいuid} のフィールド:
//   users           : [uid, uid]
//   lastMessage     : String              … Cloud Functions(onMessageCreated)が書き込む
//   lastMessageTime : Timestamp           … 同上
//   lastSenderId    : String              … 同上（最後に送った人）
//   unreadCount     : { uid: int }        … 同上（0に戻すのは本人のアプリ）
//   messageCountBy  : { uid: int }        … 同上（友達申請の条件判定用）
//   hiddenAt        : { uid: Timestamp }  … 「トークを非表示」にした時刻（自分の分だけ）
//   lastReadAt      : { uid: Timestamp }  … どこまで読んだか（既読表示用）
//   blockedBy       : [uid]               … Cloud Functions(blockUser)が書き込む
//
// 💡 トーク一覧は年齢確認が済んだ人だけが読める（セキュリティルールでも確認）。
//    最新メッセージの一部が表示されるため、年齢確認前に中身が見えないようにしている。
// ============================================================================

const Duration _kNetworkTimeout = Duration(seconds: 20);
const int _kRoomPageSize = 30;
const int _kMaxRooms = 600; // 一覧に読み込むトークの上限
const int _kWhereInLimit = 30;
const int _kRequiredMessages = 4; // 友達申請に必要な「お互いの送信数」
const int _kPeerCacheMax = 500;
const String _kFunctionsRegion = 'asia-northeast1';

FirebaseFirestore get _db => FirebaseFirestore.instance;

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
      case 'already-exists':
        return e.message ?? fallback;
      case 'unauthenticated':
        return 'ログインの有効期限が切れました。再度ログインしてください。';
      case 'resource-exhausted':
        return '操作が多すぎます。しばらく時間をおいてお試しください。';
      case 'deadline-exceeded':
      case 'unavailable':
        return '通信状況を確認して、もう一度お試しください。';
    }
  }
  if (e is TimeoutException) return '通信がタイムアウトしました。もう一度お試しください。';
  return fallback;
}

void _toast(BuildContext context, String message, {bool isError = false}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
        backgroundColor: isError ? Colors.redAccent : null,
      ),
    );
}

// 見た目の色（文字色とカードの影）
const Color _kNavy = Color(0xFF34507A); // 名前
const Color _kSubText = Color(0xFF8295AE); // うすい文字
const List<BoxShadow> _kSoftShadow = [
  BoxShadow(color: Color(0x1A5B8FCF), blurRadius: 14, offset: Offset(0, 5)),
];

// 🔒 表示してよいアイコンは「Frendy の Storage の user_images フォルダ」の画像だけ。
//    古いデータに外部サーバーのURLが残っていても、見た人の IP アドレスなどが
//    そのサーバーに送られないようにする
const String _kOwnImagePrefix =
    'https://firebasestorage.googleapis.com/v0/b/frendy-app-project.firebasestorage.app/o/user_images%2F';

bool _isNameInvalid(String name) =>
    name.trim().isEmpty || name.trim() == '名前未設定';

// ----------------------------------------------------------------------------
// モデル
// ----------------------------------------------------------------------------
class _Peer {
  const _Peer({required this.name, required this.imageUrl});

  final String name;
  final String imageUrl;

  factory _Peer.fromMap(Map<String, dynamic> d) {
    String url = '';
    final thumb = d['thumbnailUrl'];
    final images = d['imageUrls'];
    if (thumb is String && thumb.isNotEmpty) {
      url = thumb;
    } else if (images is List && images.isNotEmpty && images.first is String) {
      url = images.first as String;
    }
    if (!url.startsWith(_kOwnImagePrefix)) url = '';

    final rawName = d['name'];
    return _Peer(
      name: rawName is String && rawName.trim().isNotEmpty ? rawName : 'ユーザー',
      imageUrl: url,
    );
  }
}

class _Room {
  const _Room({
    required this.id,
    required this.peerId,
    required this.lastMessage,
    required this.lastSenderId,
    required this.lastTime,
    required this.unreadCount,
    required this.myCount,
    required this.peerCount,
    required this.isBlocked,
    required this.hiddenAt,
  });

  final String id;
  final String peerId;
  final String lastMessage;
  final String lastSenderId;
  final Timestamp? lastTime;
  final int unreadCount;
  final int myCount;
  final int peerCount;
  final bool isBlocked;
  final Timestamp? hiddenAt;

  bool get canSendRequest =>
      myCount >= _kRequiredMessages && peerCount >= _kRequiredMessages;

  static int _readInt(Object? map, String key) {
    if (map is Map && map[key] is num) return (map[key] as num).toInt();
    return 0;
  }

  static _Room? fromDoc(
    QueryDocumentSnapshot<Map<String, dynamic>> doc,
    String myId,
  ) {
    final d = doc.data();
    final users = d['users'];
    if (users is! List) return null;

    final String peerId = users.whereType<String>().firstWhere(
      (id) => id != myId,
      orElse: () => '',
    );
    if (peerId.isEmpty) return null;

    final blockedBy = d['blockedBy'];
    final hidden = d['hiddenAt'];

    return _Room(
      id: doc.id,
      peerId: peerId,
      lastMessage: d['lastMessage'] is String ? d['lastMessage'] as String : '',
      lastSenderId: d['lastSenderId'] is String
          ? d['lastSenderId'] as String
          : '',
      lastTime: d['lastMessageTime'] is Timestamp
          ? d['lastMessageTime'] as Timestamp
          : null,
      unreadCount: _readInt(d['unreadCount'], myId),
      myCount: _readInt(d['messageCountBy'], myId),
      peerCount: _readInt(d['messageCountBy'], peerId),
      // 💡 どちらか一方でもブロックしていれば、お互いの一覧から消す
      isBlocked: blockedBy is List && blockedBy.isNotEmpty,
      hiddenAt: hidden is Map && hidden[myId] is Timestamp
          ? hidden[myId] as Timestamp
          : null,
    );
  }
}

// ----------------------------------------------------------------------------
// 画面
// ----------------------------------------------------------------------------
class MessageScreen extends StatefulWidget {
  const MessageScreen({super.key});

  @override
  State<MessageScreen> createState() => _MessageScreenState();
}

class _MessageScreenState extends State<MessageScreen> {
  late final String _myId;
  String _myName = '';
  String _ageStatus =
      'unsubmitted'; // unsubmitted / pending / verified / rejected
  bool _profileLoaded = false;
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _mySub;

  // 💡 Streamは build の外で一度だけ作る（再描画のたびに再購読しない）
  Stream<QuerySnapshot<Map<String, dynamic>>>? _roomsStream;
  int _limit = _kRoomPageSize;
  bool _loadMoreScheduled = false; // 「続きを読む」の二重実行を防ぐ

  // 相手プロフィールのキャッシュ（ページ単位でまとめて取得）
  final Map<String, _Peer> _peers = {};
  String? _peerIdsSig;
  Future<void>? _peerFetch;

  // 非表示・ブロック直後に、サーバー反映を待たず一覧から消すための記録
  final Map<String, Timestamp?> _locallyHidden = {};
  final Set<String> _locallyBlocked = {};

  // 見た目の切り替え
  String _filter = 'all'; // 'all'（すべて）/ 'like'（いいね）/ 'request'（申請できる）

  // 💡 自分がいいねした相手（「いいね」を選んだときに1回だけ読む）
  Set<String>? _likedIds;
  bool _likedLoading = false;
  bool _likedFailed = false;
  bool _showSearch = false;
  String _nameQuery = '';
  final TextEditingController _searchController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _myId = FirebaseAuth.instance.currentUser?.uid ?? '';
    if (_myId.isEmpty) return;

    _mySub = _db
        .collection('users')
        .doc(_myId)
        .snapshots()
        .listen(
          (snap) {
            final data = snap.data() ?? {};
            final rawName = data['name'];
            final rawAge = data['ageVerified'];
            final name = rawName is String ? rawName : '';
            final age = rawAge is String ? rawAge : 'unsubmitted';
            if (!mounted) return;
            if (name == _myName && age == _ageStatus && _profileLoaded) return;

            setState(() {
              _myName = name;
              _ageStatus = age;
              _profileLoaded = true;
              // 💡 年齢確認が承認されたら、その時点でトーク一覧の読み込みを始める
              if (age == 'verified' && _roomsStream == null) _subscribeRooms();
            });
          },
          onError: (Object e) {
            debugPrint('自分のプロフィール取得エラー: $e');
            if (mounted) setState(() => _profileLoaded = true);
          },
        );
  }

  @override
  void dispose() {
    _mySub?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  void _subscribeRooms() {
    _roomsStream = _db
        .collection('chat_rooms')
        .where('users', arrayContains: _myId)
        .where('lastMessageTime', isNull: false)
        .orderBy('lastMessageTime', descending: true)
        .limit(_limit)
        .snapshots();
  }

  // 💡 自分がいいねした相手のIDを読む（users/{自分}/likes）。
  //    「いいね」を最初に選んだときに1回だけ読み、あとは使い回す
  static const int _kMaxLikes = 1000;
  Future<void> _loadLikedIds() async {
    if (_likedIds != null || _likedLoading) return;
    setState(() {
      _likedLoading = true;
      _likedFailed = false;
    });
    try {
      final snap = await _db
          .collection('users')
          .doc(_myId)
          .collection('likes')
          .limit(_kMaxLikes)
          .get()
          .timeout(_kNetworkTimeout);
      if (!mounted) return;
      setState(() => _likedIds = snap.docs.map((d) => d.id).toSet());
    } catch (e) {
      debugPrint('いいねした相手の取得エラー: $e');
      if (mounted) setState(() => _likedFailed = true);
    } finally {
      if (mounted) setState(() => _likedLoading = false);
    }
  }

  // 💡 一覧の末尾が表示されたら30件追加で読む。
  //    描画中に何度呼ばれても、1回分しか増やさない
  void _loadMore() {
    if (_loadMoreScheduled || _limit >= _kMaxRooms) return;
    _loadMoreScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadMoreScheduled = false;
      if (!mounted) return;
      setState(() {
        _limit = math.min(_limit + _kRoomPageSize, _kMaxRooms);
        _subscribeRooms();
      });
    });
  }

  Future<void> _fetchPeers(List<String> ids) async {
    final missing = ids.where((id) => !_peers.containsKey(id)).toSet().toList();
    final chunks = <List<String>>[];
    for (var i = 0; i < missing.length; i += _kWhereInLimit) {
      chunks.add(
        missing.sublist(i, math.min(i + _kWhereInLimit, missing.length)),
      );
    }

    // 💡 1人ずつ get() せず、30人ずつまとめて並列取得する
    await Future.wait(
      chunks.map((chunk) async {
        try {
          final snap = await _db
              .collection('users')
              .where(FieldPath.documentId, whereIn: chunk)
              .get()
              .timeout(_kNetworkTimeout);
          for (final doc in snap.docs) {
            _peers[doc.id] = _Peer.fromMap(doc.data());
          }
        } catch (e) {
          debugPrint('相手プロフィール取得エラー: $e');
        }
      }),
    );

    while (_peers.length > _kPeerCacheMax) {
      _peers.remove(_peers.keys.first);
    }
  }

  bool _isVisible(_Room room) {
    if (room.isBlocked || _locallyBlocked.contains(room.peerId)) return false;

    // 非表示にした時刻より後に新しいメッセージが来ていれば再表示する
    final hiddenAt = room.hiddenAt;
    if (hiddenAt != null &&
        (room.lastTime == null || room.lastTime!.compareTo(hiddenAt) <= 0)) {
      return false;
    }

    if (_locallyHidden.containsKey(room.id) &&
        _locallyHidden[room.id] == room.lastTime) {
      return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    return PatternBackground(
      child: Scaffold(
        backgroundColor: AppColors.scaffoldBg,
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              _buildHeader(),
              if (_showSearch) _buildNameSearch(),
              if (_ageStatus == 'verified') _buildFilterPills(),
              Expanded(child: _buildBody()),
            ],
          ),
        ),
      ),
    );
  }

  // --- いちばん上：frendy のロゴと、名前で探すボタン ---
  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 14, 12, 6),
      child: Row(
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
          const Spacer(),
          // 💡 トークの相手を名前で探す（押すたびに検索欄を出す・しまう）
          IconButton(
            tooltip: '名前で探す',
            icon: Icon(
              _showSearch ? Icons.close_rounded : Icons.search_rounded,
              color: AppColors.point,
              size: 30,
            ),
            onPressed: () => setState(() {
              _showSearch = !_showSearch;
              if (!_showSearch) {
                _nameQuery = '';
                _searchController.clear();
              }
            }),
          ),
        ],
      ),
    );
  }

  Widget _buildNameSearch() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
      child: Container(
        height: 46,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.95),
          borderRadius: BorderRadius.circular(24),
          boxShadow: _kSoftShadow,
        ),
        child: TextField(
          controller: _searchController,
          autofocus: true,
          onChanged: (v) => setState(() => _nameQuery = v.trim()),
          style: const TextStyle(fontSize: 15, color: _kNavy),
          decoration: const InputDecoration(
            hintText: '名前で探す',
            hintStyle: TextStyle(color: _kSubText, fontSize: 14),
            border: InputBorder.none,
            prefixIcon: Icon(Icons.search_rounded, color: _kSubText),
            contentPadding: EdgeInsets.symmetric(vertical: 12),
          ),
        ),
      ),
    );
  }

  // --- 「すべて」「未読」「申請できる」の切り替え ---
  Widget _buildFilterPills() {
    Widget pill(String value, IconData icon, String label) {
      final bool selected = _filter == value;
      return Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Material(
            color: selected ? AppColors.point : Colors.white,
            borderRadius: BorderRadius.circular(30),
            elevation: 0,
            child: InkWell(
              borderRadius: BorderRadius.circular(30),
              onTap: () {
                setState(() => _filter = value);
                if (value == 'like') _loadLikedIds();
              },
              child: Container(
                height: 36,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(30),
                  boxShadow: selected ? null : _kSoftShadow,
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      icon,
                      size: 16,
                      color: selected ? Colors.white : _kSubText,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.bold,
                        color: selected ? Colors.white : _kSubText,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
      child: Row(
        children: [
          pill('all', Icons.chat_bubble_rounded, 'すべて'),
          pill('like', Icons.favorite_border_rounded, 'いいね'),
          pill('request', Icons.person_add_alt_1_rounded, '申請できる'),
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (_myId.isEmpty) return const Center(child: Text('ログインが必要です'));
    if (!_profileLoaded) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_ageStatus != 'verified') return _buildVerificationPrompt();
    return _buildRoomList();
  }

  // 年齢確認が済んでいないときの案内
  Widget _buildVerificationPrompt() {
    String message = '安心・安全な友達づくりのため、トークの利用には年齢確認が必要です。';
    String btnText = '今すぐ年齢確認をする';
    if (_ageStatus == 'pending') {
      message = 'ただいま身分証を確認中です。\n完了までしばらくお待ちください。(通常数分〜24時間以内)';
      btnText = '確認状況を見る';
    } else if (_ageStatus == 'rejected') {
      message = '提出いただいた身分証が非承認となりました。\n内容をご確認の上、再提出をお願いします。';
      btnText = '身分証を再提出する';
    }

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.gpp_maybe_rounded,
              size: 56,
              color: Colors.blueAccent,
            ),
            const SizedBox(height: 16),
            const Text(
              '年齢確認が必要です',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 13,
                color: Colors.black54,
                height: 1.5,
              ),
            ),
            const SizedBox(height: 24),
            SizedBox(
              width: double.infinity,
              height: 48,
              child: ElevatedButton(
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => const IdentityVerificationScreen(),
                  ),
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.blueAccent,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(24),
                  ),
                  elevation: 0,
                ),
                child: Text(
                  btnText,
                  style: const TextStyle(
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
  }

  Widget _buildRoomList() {
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: _roomsStream,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          debugPrint('トーク一覧取得エラー: ${snapshot.error}');
          return const Center(
            child: Text('読み込みに失敗しました', style: TextStyle(color: Colors.grey)),
          );
        }
        if (!snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }

        final rawDocs = snapshot.data!.docs;
        final bool hasMore = rawDocs.length >= _limit && _limit < _kMaxRooms;

        final rooms = rawDocs
            .map((d) => _Room.fromDoc(d, _myId))
            .whereType<_Room>()
            .where(_isVisible)
            .toList();

        if (rooms.isEmpty && !hasMore) {
          return const Center(
            child: Text('まだトークがありません🌿', style: TextStyle(color: Colors.grey)),
          );
        }

        final peerIds = rooms.map((r) => r.peerId).toList();
        final sig = peerIds.join(',');
        if (sig != _peerIdsSig) {
          _peerIdsSig = sig;
          _peerFetch = _fetchPeers(peerIds);
        }

        return FutureBuilder<void>(
          future: _peerFetch,
          builder: (context, fetchSnap) {
            final bool loadingPeers =
                fetchSnap.connectionState != ConnectionState.done;
            final query = _nameQuery.toLowerCase();
            final visible = rooms.where((r) {
              final peer = _peers[r.peerId];
              if (peer == null) return false;
              if (_filter == 'like' &&
                  !(_likedIds?.contains(r.peerId) ?? false)) {
                return false;
              }
              if (_filter == 'request' && !r.canSendRequest) return false;
              if (query.isNotEmpty &&
                  !peer.name.toLowerCase().contains(query)) {
                return false;
              }
              return true;
            }).toList();
            final bool filtering = _filter != 'all' || query.isNotEmpty;

            // 「いいね」の相手を読み込み中・失敗したとき
            if (_filter == 'like' && _likedIds == null) {
              if (_likedFailed) {
                return Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text(
                        '読み込みに失敗しました',
                        style: TextStyle(color: _kSubText),
                      ),
                      TextButton(
                        onPressed: _loadLikedIds,
                        child: const Text('再読み込み'),
                      ),
                    ],
                  ),
                );
              }
              return const Center(child: CircularProgressIndicator());
            }

            if (visible.isEmpty && loadingPeers) {
              return const Center(child: CircularProgressIndicator());
            }
            if (visible.isEmpty && (!hasMore || filtering)) {
              return Center(
                child: Text(
                  filtering ? '当てはまるトークはありません' : 'まだトークがありません🌿',
                  style: const TextStyle(color: _kSubText),
                ),
              );
            }

            return ListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
              itemCount: visible.length + (hasMore && !filtering ? 1 : 0),
              itemBuilder: (context, index) {
                if (index >= visible.length) {
                  _loadMore(); // 末尾まで来たら次の30件を読み込む
                  return const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: Center(
                      child: SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  );
                }
                final room = visible[index];
                return _buildRoomTile(room, _peers[room.peerId]!);
              },
            );
          },
        );
      },
    );
  }

  // トーク1件ぶんの白いカード
  Widget _buildRoomTile(_Room room, _Peer peer) {
    final String preview = room.lastMessage.isEmpty
        ? 'メッセージはありません'
        : (room.lastSenderId == _myId
              ? 'あなた: ${room.lastMessage}'
              : room.lastMessage);

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Container(
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.96),
          borderRadius: BorderRadius.circular(22),
          boxShadow: _kSoftShadow,
        ),
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(22),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => TalkScreen(
                    userName: peer.name,
                    peerId: room.peerId,
                    peerImageUrl: peer.imageUrl,
                  ),
                ),
              );
            },
            // 💡 長押しでも、通報・ブロック・非表示のメニューを出す
            onLongPress: () => _showActionSheet(room, peer),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 9, 6, 9),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 26,
                    backgroundColor: AppColors.bgblue,
                    // 💡 一度読んだアイコンは端末に保存し、次回からダウンロードしない
                    backgroundImage: peer.imageUrl.isNotEmpty
                        ? ResizeImage(
                            CachedNetworkImageProvider(peer.imageUrl),
                            width: 156,
                          )
                        : null,
                    onBackgroundImageError: peer.imageUrl.isNotEmpty
                        ? (_, __) {}
                        : null,
                    child: peer.imageUrl.isEmpty
                        ? Icon(Icons.person_rounded, color: AppColors.point)
                        : null,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // 名前 ＋ 友達申請 ＋ 時刻 ＋ メニュー
                        // 💡 行の高さを固定して、ボタンがある行とない行で高さがズレないようにする
                        SizedBox(
                          height: 28,
                          child: Row(
                            children: [
                              // 💡 「名前＋友達申請ボタン」をひとまとまりにして、残りの幅を全部使う
                              //    名前は必要な分だけ幅を取り、長いときだけ「…」で省略する
                              Expanded(
                                child: Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        peer.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 15.5,
                                          fontWeight: FontWeight.bold,
                                          color: _kNavy,
                                        ),
                                      ),
                                    ),
                                    // 💡 友達申請ボタンは、名前のすぐ右に置く
                                    //    お互いが4通以上送ったときだけ表示（条件はサーバー側でも再確認する）
                                    if (room.canSendRequest)
                                      Padding(
                                        padding: const EdgeInsets.only(left: 6),
                                        child: _FriendRequestButton(
                                          key: ValueKey('req_${room.peerId}'),
                                          myId: _myId,
                                          myName: _myName,
                                          peerId: room.peerId,
                                          peerName: peer.name,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                _formatTime(room.lastTime),
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: _kSubText,
                                ),
                              ),
                              SizedBox(
                                width: 30,
                                height: 24,
                                child: IconButton(
                                  padding: EdgeInsets.zero,
                                  iconSize: 18,
                                  tooltip: 'メニュー',
                                  icon: const Icon(
                                    Icons.more_vert_rounded,
                                    color: _kSubText,
                                  ),
                                  onPressed: () => _showActionSheet(room, peer),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 2),
                        // 最新のメッセージ ＋ 未読の数
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                preview,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13,
                                  color: _kSubText,
                                ),
                              ),
                            ),
                            // 💡 未読の数は、時刻のちょうど真下に出す（LINEのような位置）
                            //    右の「⋮」メニューの幅（30）だけ左に寄せて、時刻とそろえる
                            if (room.unreadCount > 0)
                              Container(
                                margin: const EdgeInsets.only(
                                  left: 8,
                                  right: 30,
                                ),
                                constraints: const BoxConstraints(
                                  minWidth: 20,
                                  minHeight: 20,
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                ),
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: AppColors.point,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text(
                                  room.unreadCount > 99
                                      ? '99+'
                                      : '${room.unreadCount}',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  // 時刻の表示（今日なら「12:34」、昨日なら「昨日」、1週間以内なら曜日）
  String _formatTime(Timestamp? t) {
    if (t == null) return '';
    final d = t.toDate();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(d.year, d.month, d.day);
    final diff = today.difference(day).inDays;
    if (diff == 0) return '${d.hour}:${d.minute.toString().padLeft(2, '0')}';
    if (diff == 1) return '昨日';
    if (diff < 7) {
      return '${const ['月', '火', '水', '木', '金', '土', '日'][d.weekday - 1]}曜日';
    }
    if (d.year == now.year) return '${d.month}/${d.day}';
    return '${d.year}/${d.month}/${d.day}';
  }

  // --- アクションシート ---
  void _showActionSheet(_Room room, _Peer peer) {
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
              Text(
                peer.name,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 20),
              _ActionTile(
                icon: Icons.report_problem_outlined,
                title: '通報する',
                subtitle: '不適切な内容を報告',
                color: Colors.orange,
                onTap: () {
                  Navigator.pop(sheetContext);
                  _showReportDialog(room.peerId, peer.name);
                },
              ),
              const SizedBox(height: 12),
              _ActionTile(
                icon: Icons.block,
                title: 'ブロックする',
                subtitle: 'このユーザーを非表示',
                color: Colors.black87,
                onTap: () {
                  Navigator.pop(sheetContext);
                  _confirmAndBlock(room.peerId, peer.name);
                },
              ),
              const SizedBox(height: 12),
              _ActionTile(
                icon: Icons.visibility_off_outlined,
                title: 'トークを非表示',
                subtitle: '一覧から非表示にします',
                color: Colors.red,
                onTap: () {
                  Navigator.pop(sheetContext);
                  _confirmAndHide(room);
                },
              ),
              const SizedBox(height: 20),
            ],
          ),
        ),
      ),
    );
  }

  Future<bool> _confirm({
    required String title,
    required String message,
    required String confirmLabel,
  }) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(title, style: const TextStyle(fontWeight: FontWeight.bold)),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('キャンセル', style: TextStyle(color: Colors.grey)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(
              confirmLabel,
              style: const TextStyle(
                color: Colors.red,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
    return result == true;
  }

  Future<void> _showReportDialog(String peerId, String peerName) async {
    final sent = await showDialog<bool>(
      context: context,
      builder: (_) =>
          _ReportDialog(reporterId: _myId, peerId: peerId, peerName: peerName),
    );
    if (sent == true && mounted) {
      _toast(context, '報告ありがとうございます。運営で確認いたします。');
    }
  }

  // --- ブロック（Cloud Functions 経由。相手のデータには直接触らない） ---
  Future<void> _confirmAndBlock(String peerId, String peerName) async {
    final ok = await _confirm(
      title: '$peerName さんをブロックしますか？',
      message: 'お互いにメッセージの送受信ができなくなり、トーク一覧や友達リストからも削除されます。',
      confirmLabel: 'ブロック',
    );
    if (!ok) return;

    try {
      await _callable('blockUser').call({'peerId': peerId});
      if (!mounted) return;
      setState(() => _locallyBlocked.add(peerId));
      _toast(context, 'ブロックして友達解除しました');
    } catch (e) {
      debugPrint('ブロックエラー: $e');
      if (mounted) {
        _toast(
          context,
          _errorMessage(e, 'ブロックに失敗しました。もう一度お試しください。'),
          isError: true,
        );
      }
    }
  }

  // --- トークを非表示（自分の画面からだけ消す。相手側には影響させない） ---
  Future<void> _confirmAndHide(_Room room) async {
    final ok = await _confirm(
      title: 'トークを非表示にしますか？',
      message: '一覧から非表示になります。\n新しいメッセージが届くと再度表示されます。',
      confirmLabel: '非表示',
    );
    if (!ok) return;

    setState(() => _locallyHidden[room.id] = room.lastTime);

    try {
      await _db
          .collection('chat_rooms')
          .doc(room.id)
          .update({'hiddenAt.$_myId': FieldValue.serverTimestamp()})
          .timeout(_kNetworkTimeout);
      if (mounted) _toast(context, 'トークを非表示にしました');
    } on TimeoutException {
      if (mounted) _toast(context, '通信が不安定です。接続が回復すると反映されます。');
    } catch (e) {
      debugPrint('非表示処理エラー: $e');
      if (!mounted) return;
      setState(() => _locallyHidden.remove(room.id));
      _toast(context, '非表示にできませんでした。もう一度お試しください。', isError: true);
    }
  }
}

// ----------------------------------------------------------------------------
// 友達申請ボタン（友達状態・送信済み・受信済みをリアルタイムで出し分け）
// ----------------------------------------------------------------------------
class _FriendRequestButton extends StatefulWidget {
  const _FriendRequestButton({
    super.key,
    required this.myId,
    required this.myName,
    required this.peerId,
    required this.peerName,
  });

  final String myId;
  final String myName;
  final String peerId;
  final String peerName;

  @override
  State<_FriendRequestButton> createState() => _FriendRequestButtonState();
}

class _FriendRequestButtonState extends State<_FriendRequestButton> {
  late final Stream<DocumentSnapshot<Map<String, dynamic>>> _friendStream;
  late final Stream<DocumentSnapshot<Map<String, dynamic>>> _outgoingStream;
  late final Stream<DocumentSnapshot<Map<String, dynamic>>> _incomingStream;
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    _friendStream = _db
        .collection('users')
        .doc(widget.myId)
        .collection('friends')
        .doc(widget.peerId)
        .snapshots();
    // 💡 申請IDは {送信者}_{受信者} に固定しているので、検索せず1件を直接見る
    _outgoingStream = _db
        .collection('friend_requests')
        .doc('${widget.myId}_${widget.peerId}')
        .snapshots();
    _incomingStream = _db
        .collection('friend_requests')
        .doc('${widget.peerId}_${widget.myId}')
        .snapshots();
  }

  Future<void> _send() async {
    if (_sending) return;
    if (_isNameInvalid(widget.myName)) {
      _showProfileSetupDialog();
      return;
    }

    setState(() => _sending = true);
    try {
      await _callable('sendFriendRequest').call({'peerId': widget.peerId});
      if (mounted) _toast(context, '${widget.peerName}さんに友達申請を送りました');
    } catch (e) {
      debugPrint('友達申請エラー: $e');
      if (mounted) {
        _toast(
          context,
          _errorMessage(e, '友達申請に失敗しました。もう一度お試しください。'),
          isError: true,
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  void _showProfileSetupDialog() {
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text('プロフィールを確認'),
        content: const Text('友達申請をするには、先にプロフィールで名前を設定してください！'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('閉じる'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: AppColors.point),
            onPressed: () {
              Navigator.pop(dialogContext);
              // 💡 pushAndRemoveUntil だと下のタブバーごと消えてしまうため push にする
              Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const MypageScreen()),
              );
            },
            child: const Text('設定する', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  Widget _label(String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.grey[100],
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        text,
        style: const TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.bold,
          color: Colors.grey,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: _friendStream,
      builder: (context, friendSnap) {
        if (!friendSnap.hasData || friendSnap.hasError) {
          return const SizedBox.shrink();
        }
        if (friendSnap.data!.exists) return const SizedBox.shrink(); // 既に友達

        return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
          stream: _outgoingStream,
          builder: (context, outSnap) {
            if (!outSnap.hasData || outSnap.hasError) {
              return const SizedBox.shrink();
            }
            if (outSnap.data!.exists) return _label('申請中');

            return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
              stream: _incomingStream,
              builder: (context, inSnap) {
                if (!inSnap.hasData || inSnap.hasError) {
                  return const SizedBox.shrink();
                }
                if (inSnap.data!.exists) return _label('申請あり');

                final bool nameInvalid = _isNameInvalid(widget.myName);
                return ElevatedButton(
                  onPressed: _sending ? null : _send,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: nameInvalid
                        ? Colors.grey[400]
                        : AppColors.bg,
                    foregroundColor: Colors.white,
                    disabledBackgroundColor: Colors.grey[300],
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    // 💡 名前の行に入るように、高さを低めにする
                    minimumSize: const Size(0, 26),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    shape: const StadiumBorder(),
                    elevation: 0,
                  ),
                  child: _sending
                      ? const SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Text(
                          '友達申請',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                );
              },
            );
          },
        );
      },
    );
  }
}

// ----------------------------------------------------------------------------
// 通報ダイアログ（二重送信防止・入力上限・連投防止つき）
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

// 通報の種類（firestore.rules の reportCategories() と同じにすること）
const List<(String, String)> _kReportCategories = [
  ('romance', '恋愛・交際目的の募集'),
  ('sexual', '出会い目的・性的な誘い'),
  ('money', 'パパ活・金銭の要求・勧誘'),
  ('harassment', '嫌がらせ・誹謗中傷'),
  ('fake', 'なりすまし・虚偽のプロフィール'),
  ('minor', '18歳未満の疑い'),
  ('other', 'その他'),
];

class _ReportDialogState extends State<_ReportDialog> {
  final TextEditingController _controller = TextEditingController();
  bool _submitting = false;
  String? _error;
  String? _category; // 選んだ通報の種類

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_category == null || _submitting) return;
    final detail = _controller.text.trim();
    // 「その他」は詳しい内容を必須にする
    if (_category == 'other' && detail.isEmpty) {
      setState(() => _error = '「その他」の場合は内容を入力してください。');
      return;
    }
    final label = _kReportCategories.firstWhere((c) => c.$1 == _category).$2;
    final reason = detail.isEmpty ? label : '$label：$detail';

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
            'category': _category,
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
            ? 'このユーザーは既に通報済みか、今は通報できません。'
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
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              '通報の理由を選んでください。\n通報したことが相手に知られることはありません。',
              style: TextStyle(fontSize: 12, color: Colors.grey, height: 1.5),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                for (final c in _kReportCategories)
                  ChoiceChip(
                    label: Text(c.$2, style: const TextStyle(fontSize: 12)),
                    selected: _category == c.$1,
                    selectedColor: Colors.redAccent.withValues(alpha: 0.15),
                    backgroundColor: Colors.grey[100],
                    side: BorderSide(
                      color: _category == c.$1
                          ? Colors.redAccent
                          : Colors.grey[300]!,
                    ),
                    showCheckmark: false,
                    onSelected: _submitting
                        ? null
                        : (_) => setState(() {
                            _category = c.$1;
                            _error = null;
                          }),
                  ),
              ],
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _controller,
              enabled: !_submitting,
              maxLines: 4,
              maxLength: 500,
              style: const TextStyle(fontSize: 14),
              decoration: InputDecoration(
                hintText: '詳しい内容（任意。「その他」は必須）',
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
                onPressed: (_submitting || _category == null) ? null : _submit,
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

class _ActionTile extends StatelessWidget {
  const _ActionTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.color,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.grey[50],
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(icon, color: color),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    Text(
                      subtitle,
                      style: TextStyle(fontSize: 12, color: Colors.grey[600]),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.arrow_forward_ios, size: 14, color: Colors.grey),
            ],
          ),
        ),
      ),
    );
  }
}

// ============================================================================
// 下のタブ「トーク」アイコン用の未読バッジ
//
// ・新しいメッセージが届くと、トークのアイコンの右上に赤い数字（未読の合計）が出る
// ・トークを開いて既読にすると（unreadCount が 0 になると）自動で消える
//
// 💡 5万人対策：トーク一覧の最初の読み込みと「まったく同じ条件」で読むので、
//    Firestore のアプリ内部で1本の接続にまとめられ、読み取り回数がほぼ増えない。
//    数えるのは新しい順に30件のトークまで（それより古いトークに未読が残る
//    ことはほぼないため）。
// 💡 トーク一覧は年齢確認済みの人しか読めないので、確認前は何も表示しない。
// ============================================================================
class TalkUnreadBadge extends StatefulWidget {
  const TalkUnreadBadge({super.key, required this.child});

  final Widget child;

  @override
  State<TalkUnreadBadge> createState() => _TalkUnreadBadgeState();
}

class _TalkUnreadBadgeState extends State<TalkUnreadBadge> {
  late final String _myId = FirebaseAuth.instance.currentUser?.uid ?? '';
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _mySub;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _roomSub;
  int _unread = 0;

  // 相手のアカウントが存在するか（true=いる / false=退会・削除済み）
  final Map<String, bool> _peerExists = {};
  // 最新のトーク一覧（相手の確認が終わったら数え直すために持っておく）
  List<_Room> _rooms = [];

  @override
  void initState() {
    super.initState();
    if (_myId.isEmpty) return;

    // 年齢確認の状態を見て、承認済みになったらトークの購読を始める
    _mySub = _db.collection('users').doc(_myId).snapshots().listen((snap) {
      final verified = snap.data()?['ageVerified'] == 'verified';
      if (verified && _roomSub == null) {
        _listenRooms();
      } else if (!verified && _roomSub != null) {
        _roomSub?.cancel();
        _roomSub = null;
        if (mounted) setState(() => _unread = 0);
      }
    }, onError: (Object e) => debugPrint('未読バッジ（プロフィール）エラー: $e'));
  }

  void _listenRooms() {
    _roomSub = _db
        .collection('chat_rooms')
        .where('users', arrayContains: _myId)
        .where('lastMessageTime', isNull: false)
        .orderBy('lastMessageTime', descending: true)
        .limit(_kRoomPageSize)
        .snapshots()
        .listen(
          (snap) {
            _rooms = snap.docs
                .map((d) => _Room.fromDoc(d, _myId))
                .whereType<_Room>()
                .toList();
            _recount();
            _checkPeers();
          },
          onError: (Object e) {
            debugPrint('未読バッジ（トーク）エラー: $e');
            _roomSub = null; // 次にプロフィールが更新されたときに再挑戦する
          },
        );
  }

  // トーク一覧の画面に「表示されるトーク」と同じ条件で、未読を合計する
  void _recount() {
    var total = 0;
    for (final room in _rooms) {
      if (room.unreadCount <= 0) continue;
      if (room.isBlocked) continue; // ブロック中は数えない
      // 非表示にした後に新着がないトークは数えない
      final hiddenAt = room.hiddenAt;
      if (hiddenAt != null &&
          (room.lastTime == null || room.lastTime!.compareTo(hiddenAt) <= 0)) {
        continue;
      }
      // 💡 相手が退会・削除済み（一覧に出てこないトーク）は数えない
      //    確認がまだの相手も、確認が終わるまで数えない（間違った数を出さない）
      if (_peerExists[room.peerId] != true) continue;
      total += room.unreadCount;
    }
    if (mounted && total != _unread) setState(() => _unread = total);
  }

  // 未読があるトークの相手が、まだ存在するかをまとめて確認する（1回だけ）
  Future<void> _checkPeers() async {
    final unknown = _rooms
        .where((r) => r.unreadCount > 0 && !_peerExists.containsKey(r.peerId))
        .map((r) => r.peerId)
        .toSet()
        .toList();
    if (unknown.isEmpty) return;

    try {
      // 30件までなので1回の問い合わせで済む
      final snap = await _db
          .collection('users')
          .where(
            FieldPath.documentId,
            whereIn: unknown.take(_kWhereInLimit).toList(),
          )
          .get()
          .timeout(_kNetworkTimeout);
      final found = snap.docs.map((d) => d.id).toSet();
      for (final id in unknown.take(_kWhereInLimit)) {
        _peerExists[id] = found.contains(id);
      }
    } catch (e) {
      debugPrint('未読バッジ（相手の確認）エラー: $e');
      return;
    }

    // 🧹 相手がもういないトークに残っている未読は、0に戻して片付ける
    for (final room in _rooms) {
      if (room.unreadCount > 0 && _peerExists[room.peerId] == false) {
        debugPrint('未読バッジ：相手がいないトーク ${room.id} の未読を0にします');
        _db
            .collection('chat_rooms')
            .doc(room.id)
            .update({'unreadCount.$_myId': 0})
            .catchError((Object e) => debugPrint('未読の片付けエラー: $e'));
      }
    }
    _recount();
  }

  @override
  void dispose() {
    _mySub?.cancel();
    _roomSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Badge(
      isLabelVisible: _unread > 0,
      backgroundColor: Colors.red,
      label: Text(_unread > 99 ? '99+' : '$_unread'),
      child: widget.child,
    );
  }
}
