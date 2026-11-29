import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';

// ============================================================================
// アプリ全体の色（着せ替え：5色からユーザーが選べる）
//
//   水色（最初の色）・むらさき・ピンク・グリーン・ベージュ
//
// 💡 選んだ色は users/{自分のID}/private/settings の colorStyle に保存する。
//    （本人しか読み書きできない場所。セキュリティルールの変更は不要）
//
// 💡 色はユーザーの選択で変わるので、AppColors.〇〇 は const の中では使えない。
//    もし「Not a constant expression」などのエラーが出たら、
//    その行の前にある const を消せば直る。
//
// 💡 色を追加したいときは、ColorStyle に名前を足して、_palettes に色のセットを足すだけ。
// ============================================================================

enum ColorStyle { mint, lavender, pink, green, beige }

extension ColorStyleInfo on ColorStyle {
  String get label => switch (this) {
    ColorStyle.mint => '水色',
    ColorStyle.lavender => 'むらさき',
    ColorStyle.pink => 'ピンク',
    ColorStyle.green => 'グリーン',
    ColorStyle.beige => 'ベージュ',
  };

  /// 選ぶ画面に出す見本の色
  Color get sample => _palettes[this]!.point;
}

// ----------------------------------------------------------------------------
// 色のセット（1つの着せ替えに使う色）
// ----------------------------------------------------------------------------
class _Palette {
  const _Palette({
    required this.primary,
    required this.point,
    required this.button,
    required this.bg,
    required this.bgblue,
    required this.gley,
    required this.blue,
    required this.appbar,
    required this.appbarText,
    required this.txt,
    required this.tag,
    required this.pink,
    required this.bgpink,
    required this.green,
  });

  final Color primary; // テーマの基本色
  final Color point; // ボタン・選択中など、いちばん使う色
  final Color button; // ボタン
  final Color bg; // 友達申請ボタンなど
  final Color bgblue; // 少し濃いめの背景
  final Color gley; // うすい背景（トーク・基本情報など）
  final Color blue; // うすい背景
  final Color appbar; // 上のバーの背景
  final Color appbarText; // 見出しの文字
  final Color txt; // うすい文字
  final Color tag; // タグの文字と枠
  final Color pink; // いいねなどのアクセント
  final Color bgpink; // うすいアクセントの背景
  final Color green; // 完了・OKなど
}

const Map<ColorStyle, _Palette> _palettes = {
  // 水色（パステルミント）
  ColorStyle.mint: _Palette(
    primary: Color(0xFF8ED9D3),
    point: Color(0xFF56BFB8),
    button: Color(0xFF7ACFC9),
    bg: Color(0xFF7ACFC9),
    bgblue: Color(0xFFD6F1EF),
    gley: Color(0xFFF0FAF9),
    blue: Color(0xFFEEF7FF),
    appbar: Color(0xFFF5FCFB),
    appbarText: Color(0xFF3E6664),
    txt: Color(0xFF8A9E9C),
    tag: Color(0xFF4A9C97),
    pink: Color(0xFFF7A1B5),
    bgpink: Color(0x33F7A1B5),
    green: Color(0xFF6CC4A1),
  ),
  // むらさき（ゆるかわラベンダー）
  ColorStyle.lavender: _Palette(
    primary: Color(0xFFB59CF0),
    point: Color(0xFFA98BEA),
    button: Color(0xFFB59CF0),
    bg: Color(0xFFB59CF0),
    bgblue: Color(0xFFE8DEFF),
    gley: Color(0xFFF6F2FF),
    blue: Color(0xFFEFF4FF),
    appbar: Color(0xFFFBF8FF),
    appbarText: Color(0xFF5B4E77),
    txt: Color(0xFF8E84A3),
    tag: Color(0xFF8E7CB8),
    pink: Color(0xFFF48FB8),
    bgpink: Color(0x33F48FB8),
    green: Color(0xFF7CC8A8),
  ),
  // ピンク（さくら）
  ColorStyle.pink: _Palette(
    primary: Color(0xFFF7A8C4),
    point: Color(0xFFEE86AE),
    button: Color(0xFFF4A0BF),
    bg: Color(0xFFF4A0BF),
    bgblue: Color(0xFFFADCE8),
    gley: Color(0xFFFFF4F8),
    blue: Color(0xFFFDEFF5),
    appbar: Color(0xFFFFF8FB),
    appbarText: Color(0xFF6E4A5C),
    txt: Color(0xFFA4889A),
    tag: Color(0xFFC0698F),
    pink: Color(0xFFFF9AA2),
    bgpink: Color(0x33FF9AA2),
    green: Color(0xFF7CC8A8),
  ),
  // グリーン（リーフ）
  ColorStyle.green: _Palette(
    primary: Color(0xFF9FD3A4),
    point: Color(0xFF6DBA78),
    button: Color(0xFF88C892),
    bg: Color(0xFF88C892),
    bgblue: Color(0xFFD9F0DC),
    gley: Color(0xFFF2FAF3),
    blue: Color(0xFFEEF7F0),
    appbar: Color(0xFFF6FBF6),
    appbarText: Color(0xFF3D5E42),
    txt: Color(0xFF8A9E8C),
    tag: Color(0xFF4E9A5A),
    pink: Color(0xFFF4A3B4),
    bgpink: Color(0x33F4A3B4),
    green: Color(0xFF6DBA78),
  ),
  // ベージュ（カフェラテ）
  ColorStyle.beige: _Palette(
    primary: Color(0xFFD9BC9A),
    point: Color(0xFFC49A6C),
    button: Color(0xFFD2B08A),
    bg: Color(0xFFD2B08A),
    bgblue: Color(0xFFF1E4D3),
    gley: Color(0xFFFBF6EF),
    blue: Color(0xFFF7F1E8),
    appbar: Color(0xFFFCF8F2),
    appbarText: Color(0xFF5E4B38),
    txt: Color(0xFFA08E7C),
    tag: Color(0xFFA57C52),
    pink: Color(0xFFE8A0A0),
    bgpink: Color(0x33E8A0A0),
    green: Color(0xFF8BB89A),
  ),
};

// ----------------------------------------------------------------------------
// 今の色を覚えておく係
// ----------------------------------------------------------------------------
class ColorStyleController extends ValueNotifier<ColorStyle> {
  ColorStyleController._() : super(ColorStyle.mint); // 最初は水色
  static final ColorStyleController instance = ColorStyleController._();

  String? _uid;

  DocumentReference<Map<String, dynamic>> _ref(String uid) => FirebaseFirestore
      .instance
      .collection('users')
      .doc(uid)
      .collection('private')
      .doc('settings');

  /// ログインしたときに、保存してある色を読み込む
  Future<void> loadFor(String uid) async {
    _uid = uid;
    try {
      final snap = await _ref(uid).get().timeout(const Duration(seconds: 10));
      if (_uid != uid) return;
      final saved = snap.data()?['colorStyle'];
      // 💡 何も選んでいない人（または、なくなったダークを選んでいた人）は水色
      value = ColorStyle.values.firstWhere(
        (s) => s.name == saved,
        orElse: () => ColorStyle.mint,
      );
    } catch (e) {
      debugPrint('色の設定の読み込みエラー（水色を使います）: $e');
    }
  }

  /// 色を切り替えて保存する（画面はすぐに切り替わる）
  Future<void> select(ColorStyle style) async {
    value = style;
    final uid = _uid;
    if (uid == null) return;
    try {
      await _ref(uid).set({'colorStyle': style.name}, SetOptions(merge: true));
    } catch (e) {
      debugPrint('色の設定の保存エラー: $e');
    }
  }

  /// ログアウトしたら最初の色に戻す
  void reset() {
    _uid = null;
    value = ColorStyle.mint;
  }
}

// ----------------------------------------------------------------------------
// 色（名前は今までと同じ）
// ----------------------------------------------------------------------------
class AppColors {
  static _Palette get _p => _palettes[ColorStyleController.instance.value]!;

  // --- メインの色 ---
  static Color get primary => _p.primary;
  static Color get point => _p.point;
  static Color get button => _p.button;
  static Color get bg => _p.bg;

  // --- 背景 ---
  static Color get bgblue => _p.bgblue;
  static Color get gley => _p.gley;
  static Color get blue => _p.blue;
  static Color get bgAppBar => _p.appbar;
  static Color get appbar => _p.appbar;

  // --- 文字 ---
  static Color get appbarText => _p.appbarText;
  static Color get txt => _p.txt;
  static Color get tag => _p.tag;

  // --- アクセント ---
  static Color get pink => _p.pink;
  static Color get bgpink => _p.bgpink;
  static Color get green => _p.green;

  AppColors(bgColor);
}

// ----------------------------------------------------------------------------
// 着せ替え（5色）を選ぶシートを開く
// ----------------------------------------------------------------------------
Future<void> showColorStyleSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.white,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (_) => const _ColorStyleSheet(),
  );
}

// ----------------------------------------------------------------------------
// 「着せ替え」ボタン（押すと色を選べる）
// ----------------------------------------------------------------------------
class ColorStyleButton extends StatelessWidget {
  const ColorStyleButton({super.key});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.gley,
      shape: const StadiumBorder(),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: () => showColorStyleSheet(context),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.palette_outlined, size: 14, color: AppColors.point),
              const SizedBox(width: 4),
              Text(
                '着せ替え',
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
    );
  }
}

class _ColorStyleSheet extends StatelessWidget {
  const _ColorStyleSheet();

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ColorStyle>(
      valueListenable: ColorStyleController.instance,
      builder: (context, current, _) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 12, 24, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 40,
                height: 4,
                margin: const EdgeInsets.only(bottom: 16),
                decoration: BoxDecoration(
                  color: Colors.grey[300],
                  borderRadius: BorderRadius.circular(20),
                ),
              ),
              const Text(
                '着せ替え',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 4),
              Text(
                '好きな色を選んでね',
                style: TextStyle(fontSize: 12, color: Colors.grey[600]),
              ),
              const SizedBox(height: 20),
              // 💡 5色を3つと2つの2段に並べる
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 20,
                runSpacing: 16,
                children: [
                  for (final style in ColorStyle.values)
                    GestureDetector(
                      onTap: () => ColorStyleController.instance.select(style),
                      child: SizedBox(
                        width: 76,
                        child: Column(
                          children: [
                            AnimatedContainer(
                              duration: const Duration(milliseconds: 200),
                              width: 60,
                              height: 60,
                              decoration: BoxDecoration(
                                color: style.sample,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: current == style
                                      ? Colors.black87
                                      : Colors.transparent,
                                  width: 3,
                                ),
                              ),
                              child: current == style
                                  ? const Icon(
                                      Icons.check,
                                      color: Colors.white,
                                      size: 28,
                                    )
                                  : null,
                            ),
                            const SizedBox(height: 6),
                            Text(
                              style.label,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: current == style
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                          ],
                        ),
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
}
