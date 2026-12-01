import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:matching_app/constants/app_colors.dart';
import 'package:matching_app/screens/profile/profile_setup_screen.dart';

// ============================================================================
// プロフィールのプレビュー（自分のプロフィールが他の人にどう見えるか）
//
// 💡 この画面は Firestore を読み書きしない（渡されたデータを表示するだけ）。
//    そのため、ユーザー数が増えてもサーバーの負担は増えない。
//    気をつけるのは「おかしなデータが来てもクラッシュしないこと」と
//    「画像でメモリを使いすぎないこと」の2点。
// ============================================================================

const int _kMaxImages = 6; // 画像は最大6枚まで表示
const int _kMaxTags = 30; // タグは最大30個まで表示
const int _kMaxTextLength = 1000; // 1つの欄に表示する最大文字数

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

class ProfilePreviewScreen extends StatefulWidget {
  final Map<String, dynamic> data;

  const ProfilePreviewScreen({super.key, required this.data});

  @override
  State<ProfilePreviewScreen> createState() => _ProfilePreviewScreenState();
}

class _ProfilePreviewScreenState extends State<ProfilePreviewScreen> {
  // 💡 表示用データは最初に1回だけ整える（画面を動かすたびに作り直さない）
  late final List<Object> _images; // File（選択直後の画像）または https のURL
  late final List<String> _tags;
  late final List<MapEntry<String, String>> _values;
  late final String _fullId;
  late final String _shortId;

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
    _images = _parseImages(widget.data['imageUrls']);
    _tags = _parseTags(widget.data['tags']);
    _values = _parseValues(widget.data['values']);

    _fullId = FirebaseAuth.instance.currentUser?.uid ?? '';
    _shortId = _fullId.length >= 8 ? _fullId.substring(0, 8) : _fullId;
  }

  // --------------------------------------------------------------------------
  // データを安全に取り出すヘルパー
  // 💡 型が違うデータ（数値・null・配列など）が入っていてもクラッシュしない
  // --------------------------------------------------------------------------

  /// 表示できる文字があれば返す。なければ null。
  String? _text(dynamic value) {
    if (value == null) return null;
    if (value is! String && value is! num) return null;
    final s = value.toString().trim();
    if (s.isEmpty || s == '未設定' || s == '未入力') return null;
    return s.length > _kMaxTextLength
        ? '${s.substring(0, _kMaxTextLength)}…'
        : s;
  }

  List<Object> _parseImages(dynamic raw) {
    if (raw is! List) return const [];
    final result = <Object>[];
    for (final item in raw) {
      if (item is File) {
        result.add(item);
      } else if (item is String && item.startsWith('https://')) {
        // 💡 https 以外（http や不明な形式）は表示しない
        result.add(item);
      }
      if (result.length >= _kMaxImages) break;
    }
    return result;
  }

  List<String> _parseTags(dynamic raw) {
    if (raw is! List) return const [];
    return raw.map(_text).whereType<String>().take(_kMaxTags).toList();
  }

  List<MapEntry<String, String>> _parseValues(dynamic raw) {
    if (raw is! Map) return const [];
    final result = <MapEntry<String, String>>[];
    raw.forEach((key, value) {
      final k = _text(key);
      final v = _text(value);
      if (k != null && v != null) result.add(MapEntry(k, v));
    });
    return result;
  }

  void _copyId() {
    if (_fullId.isEmpty) return;
    Clipboard.setData(ClipboardData(text: _fullId));
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text('ID: $_shortId... をコピーしました'),
          backgroundColor: Colors.black87,
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 2),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    // 💡 画面の幅に合わせて縮小して読み込む（元の大きな画像のままだとメモリを大量に使う）
    final int cacheWidth =
        (MediaQuery.sizeOf(context).width *
                MediaQuery.devicePixelRatioOf(context))
            .round();

    final String? name = _text(widget.data['name']);
    final String? age = _text(widget.data['age']);
    final String? gender = _text(widget.data['gender']);
    final String? location = _text(widget.data['location']);
    final String? school = _text(widget.data['school']);
    final String? work = _text(widget.data['work']);
    final String? bio = _text(widget.data['bio']);
    final List<String> categories = _categoriesOf(
      widget.data['favoriteCategories'],
    );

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
          title: const Text(
            'プロフィールプレビュー',
            style: TextStyle(
              fontWeight: FontWeight.w900,
              fontSize: 19,
              color: _kNavy,
            ),
          ),
        ),
        body: SingleChildScrollView(
          padding: EdgeInsets.only(
            bottom: 24 + MediaQuery.of(context).padding.bottom,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildHeader(
                images: _images,
                cacheWidth: cacheWidth,
                name: name ?? 'ニックネーム',
                age: age,
                gender: gender,
                location: location,
                fullId: _fullId,
                onCopyId: _copyId,
              ),
              const SizedBox(height: 16),

              if (bio != null || categories.isNotEmpty)
                _buildIntroCard(bio, categories),

              ..._buildSections(
                images: _images,
                cacheWidth: cacheWidth,
                tags: _tags,
                hobby: _text(widget.data['hobby']),
                recentInterest: _text(widget.data['recentInterest']),
                idealFriend: _text(widget.data['idealFriend']),
                holidayActivity: _text(widget.data['holidayActivity']),
                ngThings: _text(widget.data['ngThings']),
                basicInfo: basicInfo,
                values: _values,
              ),
            ],
          ),
        ),
      ),
    );
  }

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