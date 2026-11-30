import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';

// ============================================================================
// アプリ全体の色（着せ替え：10種類からユーザーが選べる）
//
//   カラー：水色（最初の色）・むらさき・ピンク・グリーン・ベージュ
//   もよう：チェック・水玉・ドリーム・ゆるかわ・パステル
//
// 💡 もようは、上のバー（AppBar）にだけ表示する。
//    AppBar に flexibleSpace: const AppBarPattern() を足すと表示される。
//    （画面の背景は、今まで通り白などのまま）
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

enum ColorStyle {
  // カラー
  mint,
  lavender,
  pink,
  green,
  beige,
  // もよう
  checker,
  dots,
  dreamy,
  yurukawa,
  watercolor,
}

/// 背景のもようの種類
enum BgPattern { none, checker, dots, dreamy, yurukawa, watercolor }

extension ColorStyleInfo on ColorStyle {
  String get label => switch (this) {
    ColorStyle.mint => '水色',
    ColorStyle.lavender => 'むらさき',
    ColorStyle.pink => 'ピンク',
    ColorStyle.green => 'グリーン',
    ColorStyle.beige => 'ベージュ',
    ColorStyle.checker => 'チェック',
    ColorStyle.dots => '水玉',
    ColorStyle.dreamy => 'ドリーム',
    ColorStyle.yurukawa => 'ゆるかわ',
    ColorStyle.watercolor => 'パステル',
  };

  /// 選ぶ画面に出す見本の色
  Color get sample => _palettes[this]!.point;

  /// もよう付きの着せ替えかどうか
  bool get hasPattern => _palettes[this]!.pattern != BgPattern.none;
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
    this.pattern = BgPattern.none,
    this.base = const Color(0xFFFFFFFF),
    this.base2,
    this.mark = const Color(0x00000000),
    this.mark2 = const Color(0x00000000),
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

  // --- もよう（背景）---
  final BgPattern pattern; // もようの種類
  final Color base; // 背景のいちばん下の色
  final Color? base2; // グラデーションの2色目（ないときは単色）
  final Color mark; // もようの色1
  final Color mark2; // もようの色2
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
    appbar: Color.fromARGB(215, 219, 245, 243),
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

  // ---------------- ここから「もよう」 ----------------

  // チェック（白と水色のタイル）
  ColorStyle.checker: _Palette(
    primary: Color(0xFF8CC4F2),
    point: Color(0xFF4FA3EE),
    button: Color(0xFF6FB4F0),
    bg: Color(0xFF6FB4F0),
    bgblue: Color(0xFFDDEFFC),
    gley: Color(0xFFF2F8FE),
    blue: Color(0xFFEEF6FF),
    appbar: Color(0xFFFFFFFF),
    appbarText: Color(0xFF2F5E8C),
    txt: Color(0xFF8A9BAE),
    tag: Color(0xFF3F8AD0),
    pink: Color(0xFFF7A1B5),
    bgpink: Color(0x33F7A1B5),
    green: Color(0xFF6CC4A1),
    pattern: BgPattern.checker,
    base: Color(0xFFFFFFFF),
    mark: Color(0xFFE3F2FD),
  ),
  // 水玉（水色の背景に、大きなむらさきの丸）
  ColorStyle.dots: _Palette(
    primary: Color(0xFF8FB4EC),
    point: Color(0xFF4A7BD8),
    button: Color(0xFF6E95E0),
    bg: Color(0xFF6E95E0),
    bgblue: Color(0xFFDCEBF8),
    gley: Color(0xFFF0F7FD),
    blue: Color(0xFFEEF6FF),
    appbar: Color(0xFFE4F3FB),
    appbarText: Color(0xFF2D3E6B),
    txt: Color(0xFF7F8CA8),
    tag: Color(0xFF4A6FC0),
    pink: Color(0xFFF7A1B5),
    bgpink: Color(0x33F7A1B5),
    green: Color(0xFF6CC4A1),
    pattern: BgPattern.dots,
    base: Color(0xFFDDF0FA),
    mark: Color(0xFFE8DEF8),
    mark2: Color(0x99FFFFFF),
  ),
  // ドリーム（むらさき→ピンクのグラデーションに、キラキラ）
  ColorStyle.dreamy: _Palette(
    primary: Color(0xFFC9A6F2),
    point: Color(0xFFB07FE8),
    button: Color(0xFFC39BF0),
    bg: Color(0xFFC39BF0),
    bgblue: Color(0xFFEEDFFC),
    gley: Color(0xFFFAF4FF),
    blue: Color(0xFFF6F0FF),
    appbar: Color(0xFFF3EAFE),
    appbarText: Color(0xFF5A4580),
    txt: Color(0xFF9A8AB0),
    tag: Color(0xFFA070D0),
    pink: Color(0xFFF59AC4),
    bgpink: Color(0x33F59AC4),
    green: Color(0xFF7CC8A8),
    pattern: BgPattern.dreamy,
    base: Color(0xFFEFE4FE),
    base2: Color(0xFFFCE6F2),
    mark: Color(0xCCFFFFFF),
    mark2: Color(0x66F59AC4),
  ),
  // ゆるかわ（うすいピンクに、ハートと雲）
  ColorStyle.yurukawa: _Palette(
    primary: Color(0xFFF2A6CF),
    point: Color(0xFFE58BC0),
    button: Color(0xFFEFA0CB),
    bg: Color(0xFFEFA0CB),
    bgblue: Color(0xFFF9E3F0),
    gley: Color(0xFFFFF6FB),
    blue: Color(0xFFFFF2F8),
    appbar: Color(0xFFFFF5FA),
    appbarText: Color(0xFF6A4B6E),
    txt: Color(0xFFA88FA8),
    tag: Color(0xFFC26FA3),
    pink: Color(0xFFF59AC4),
    bgpink: Color(0x33F59AC4),
    green: Color(0xFF7CC8A8),
    pattern: BgPattern.yurukawa,
    base: Color(0xFFFFF4FA),
    base2: Color(0xFFF4EEFE),
    mark: Color(0x55F7A8CB),
    mark2: Color(0xE6FFFFFF),
  ),
  // パステル（ピンク・むらさき・水色を、絵の具でふんわり塗ったような背景）
  ColorStyle.watercolor: _Palette(
    primary: Color(0xFFC7A4EC),
    point: Color(0xFFAE86DF),
    button: Color(0xFFC09CEB),
    bg: Color(0xFFC09CEB),
    bgblue: Color(0xFFEBDDFB),
    gley: Color(0xFFF9F3FF),
    blue: Color(0xFFF3EEFF),
    appbar: Color(0xFFF5ECFC),
    appbarText: Color(0xFF4E3F6E),
    txt: Color(0xFF968AAE),
    tag: Color(0xFF9670C8),
    pink: Color(0xFFF39AC6),
    bgpink: Color(0x33F39AC6),
    green: Color(0xFF7CC8A8),
    pattern: BgPattern.watercolor,
    base: Color(0xFFF1DDF5),
    base2: Color(0xFFDCD6F7),
    mark: Color(0xCCE6A8E2), // ピンク
    mark2: Color(0xCCB9BDF0), // 青むらさき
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
  /// 💡 まだ一度も色を選んでいない人なら true を返す（最初の色選びを出すため）
  Future<bool> loadFor(String uid) async {
    _uid = uid;
    try {
      final snap = await _ref(uid).get().timeout(const Duration(seconds: 10));
      if (_uid != uid) return false;
      final saved = snap.data()?['colorStyle'];
      // 💡 何も選んでいない人（または、なくなったダークを選んでいた人）は水色
      value = ColorStyle.values.firstWhere(
        (s) => s.name == saved,
        orElse: () => ColorStyle.mint,
      );
      return saved == null;
    } catch (e) {
      // 💡 読み込めなかったときは、色選びは出さない（毎回出てしまうのを防ぐ）
      debugPrint('色の設定の読み込みエラー（水色を使います）: $e');
      return false;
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

  // --- もよう（背景）用 ---
  /// 今の着せ替えが「もよう」かどうか
  static bool get hasPattern => _p.pattern != BgPattern.none;

  /// Scaffold の背景（もようのときは透明にして、下のもようを見せる）
  static Color get scaffoldBg => hasPattern ? Colors.transparent : Colors.white;

  /// AppBar の背景（もようのときは透明にして、下のもようを見せる）
  static Color get appbarBg => hasPattern ? Colors.transparent : _p.appbar;

  AppColors(bgColor);
}

// ----------------------------------------------------------------------------
// 着せ替え（10種類）を選ぶシートを開く
// ----------------------------------------------------------------------------
Future<void> showColorStyleSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.white,
    isScrollControlled: true, // 10種類あるので、高さを中身に合わせる
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (_) => const _ColorStyleSheet(),
  );
}

/// 💡 アプリを始めたときに1回だけ出す色選び
/// 「これにする」を押すまで閉じられない
Future<void> showFirstColorStyleSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.white,
    isDismissible: false, // 外をタップしても閉じない
    enableDrag: false, // 下にスワイプしても閉じない
    isScrollControlled: true, // 10種類あるので、高さを中身に合わせる
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (_) => const _ColorStyleSheet(isFirst: true),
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
  const _ColorStyleSheet({this.isFirst = false});

  /// true のときは「最初の色選び」（タイトルとボタンが変わる）
  final bool isFirst;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ColorStyle>(
      valueListenable: ColorStyleController.instance,
      builder: (context, current, _) => SafeArea(
        child: SingleChildScrollView(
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
              Text(
                isFirst ? '背景を選んでください' : '着せ替え',
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                isFirst ? '好きな色やもようを選んでね（あとからマイページの🎨で変えられます）' : '好きな色を選んでね',
                style: TextStyle(fontSize: 12, color: Colors.grey[600]),
              ),
              const SizedBox(height: 16),
              _sectionTitle('カラー'),
              _styleWrap(
                current,
                ColorStyle.values.where((s) => !s.hasPattern),
              ),
              const SizedBox(height: 20),
              _sectionTitle('もよう'),
              _styleWrap(current, ColorStyle.values.where((s) => s.hasPattern)),
              // 💡 最初の色選びのときだけ「これにする」ボタンを出す
              if (isFirst) ...[
                const SizedBox(height: 24),
                SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.point,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(24),
                      ),
                    ),
                    onPressed: () {
                      // 💡 何もタップしなかった人も、今の色（水色）を保存する
                      ColorStyleController.instance.select(current);
                      Navigator.of(context).pop();
                    },
                    child: const Text(
                      'これにする',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  // 「カラー」「もよう」の小さい見出し
  Widget _sectionTitle(String text) {
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.only(left: 4, bottom: 10),
        child: Text(
          text,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.bold,
            color: Colors.grey[700],
          ),
        ),
      ),
    );
  }

  // 丸い見本を並べる
  Widget _styleWrap(ColorStyle current, Iterable<ColorStyle> styles) {
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 20,
      runSpacing: 16,
      children: [
        for (final style in styles)
          GestureDetector(
            onTap: () => ColorStyleController.instance.select(style),
            child: SizedBox(
              width: 76,
              child: Column(
                children: [
                  _StyleSample(style: style, selected: current == style),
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
    );
  }
}

// ----------------------------------------------------------------------------
// 丸い見本（カラーは色だけ、もようは小さくしたもようを表示）
// ----------------------------------------------------------------------------
class _StyleSample extends StatelessWidget {
  const _StyleSample({required this.style, required this.selected});

  final ColorStyle style;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final palette = _palettes[style]!;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      width: 60,
      height: 60,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: style.hasPattern ? null : style.sample,
        border: Border.all(
          color: selected ? Colors.black87 : Colors.grey.shade300,
          width: selected ? 3 : 1,
        ),
      ),
      child: ClipOval(
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (style.hasPattern)
              CustomPaint(painter: _PatternPainter(palette, scale: 0.35)),
            if (selected)
              Center(
                child: Icon(
                  Icons.check,
                  color: style.hasPattern ? palette.point : Colors.white,
                  size: 28,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// ----------------------------------------------------------------------------
// 上のバー（AppBar）のもよう
//
// 使い方：AppBar に次の2行を足すだけ
//   appBar: AppBar(
//     backgroundColor: AppColors.appbarBg,
//     flexibleSpace: const AppBarPattern(),
//     surfaceTintColor: Colors.transparent,
//     scrolledUnderElevation: 0,
//     ...
//   ),
//
// 💡 カラー（もようなし）の着せ替えのときは何も描かない
//    （AppBar の backgroundColor の色がそのまま見える）
// ----------------------------------------------------------------------------
class AppBarPattern extends StatelessWidget {
  const AppBarPattern({super.key});

  @override
  Widget build(BuildContext context) {
    final palette = AppColors._p;
    if (palette.pattern == BgPattern.none) return const SizedBox.shrink();
    // 💡 ClipRect：上のバーの外に、もようがはみ出さないようにする
    return SizedBox.expand(
      child: ClipRect(
        child: RepaintBoundary(
          child: CustomPaint(painter: _PatternPainter(palette)),
        ),
      ),
    );
  }
}

// ----------------------------------------------------------------------------
// もようの背景（画面全体用）
//
// 使い方①（中身だけ）：画面の Scaffold の body を包む
//   body: PatternBackground(child: いままでの中身),
//
// 使い方②（上のバーまで）：Scaffold ごと包み、背景を透明にする
//   return PatternBackground(
//     child: Scaffold(
//       backgroundColor: AppColors.scaffoldBg,
//       appBar: AppBar(
//         backgroundColor: AppColors.appbarBg,
//         surfaceTintColor: Colors.transparent,
//         scrolledUnderElevation: 0,
//         ...
//       ),
//       body: いままでの中身,
//     ),
//   );
//
// 💡 カラー（もようなし）の着せ替えのときは、白い背景になる（今まで通り）
// ----------------------------------------------------------------------------
class PatternBackground extends StatelessWidget {
  const PatternBackground({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final palette = AppColors._p;
    // ⚠️ 大事：もようがあってもなくても、必ず同じ形（Stack）にする。
    //    以前は「もようなし → ColoredBox」「もようあり → Stack」と形を変えていたため、
    //    色の読み込みが終わって着せ替えが切り替わった瞬間に、中の画面が作り直され、
    //    お知らせやマイページの読み込みが止まってしまっていた。
    //    もようなしのときは、白などの単色を描くだけにする。
    // 💡 もようは別の層に描いておき、スクロールしても描き直さないようにする
    return Stack(
      fit: StackFit.expand,
      children: [
        RepaintBoundary(child: CustomPaint(painter: _PatternPainter(palette))),
        child,
      ],
    );
  }
}

/// もようを描く係（画像を使わず、コードで描くのでアプリが重くならない）
class _PatternPainter extends CustomPainter {
  _PatternPainter(this.p, {this.scale = 1.0});

  final _Palette p;
  final double scale; // 見本の丸では小さく描く

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    // 💡 描く場所の外（上のバーの下など）に、もようがはみ出さないようにする
    canvas.clipRect(rect);

    // --- いちばん下の色（グラデーションのときもある）---
    final basePaint = Paint();
    if (p.base2 != null) {
      basePaint.shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [p.base, p.base2!],
      ).createShader(rect);
    } else {
      basePaint.color = p.base;
    }
    canvas.drawRect(rect, basePaint);

    switch (p.pattern) {
      case BgPattern.none:
        break;
      case BgPattern.checker:
        _drawChecker(canvas, size);
      case BgPattern.dots:
        _drawDots(canvas, size);
      case BgPattern.dreamy:
        _drawDreamy(canvas, size);
      case BgPattern.yurukawa:
        _drawYurukawa(canvas, size);
      case BgPattern.watercolor:
        _drawWatercolor(canvas, size);
    }
  }

  // チェック：同じ大きさの四角を、1つおきに塗る
  void _drawChecker(Canvas canvas, Size size) {
    final cell = 44.0 * scale;
    final paint = Paint()..color = p.mark;
    final cols = (size.width / cell).ceil();
    final rows = (size.height / cell).ceil();
    for (var r = 0; r < rows; r++) {
      for (var c = 0; c < cols; c++) {
        if ((r + c).isEven) continue;
        canvas.drawRect(Rect.fromLTWH(c * cell, r * cell, cell, cell), paint);
      }
    }
  }

  // 水玉：右上と左下に大きな丸、そのほかに小さな丸
  void _drawDots(Canvas canvas, Size size) {
    final big = Paint()..color = p.mark;
    final w = size.width;
    final h = size.height;
    canvas.drawCircle(Offset(w * 0.95, h * 0.04), w * 0.42, big);
    canvas.drawCircle(Offset(w * 0.02, h * 0.98), w * 0.32, big);

    final small = Paint()..color = p.mark2;
    final step = 70.0 * scale;
    final radius = 7.0 * scale;
    var row = 0;
    for (var y = step / 2; y < h; y += step, row++) {
      final shift = row.isEven ? 0.0 : step / 2; // 1段ごとにずらす
      for (var x = step / 2 + shift; x < w; x += step) {
        canvas.drawCircle(Offset(x, y), radius, small);
      }
    }
  }

  // ドリーム：キラキラ（4つの角の星）と、小さなハート
  void _drawDreamy(Canvas canvas, Size size) {
    final rand = math.Random(7); // 毎回同じ場所に描くため、数を固定
    final star = Paint()..color = p.mark;
    final heart = Paint()..color = p.mark2;
    final count = (size.width * size.height / (9000 * scale * scale))
        .clamp(4, 120)
        .toInt();
    for (var i = 0; i < count; i++) {
      final o = Offset(
        rand.nextDouble() * size.width,
        rand.nextDouble() * size.height,
      );
      if (i % 4 == 0) {
        _drawHeart(canvas, o, (8 + rand.nextDouble() * 6) * scale, heart);
      } else {
        _drawSparkle(canvas, o, (3 + rand.nextDouble() * 6) * scale, star);
      }
    }
  }

  // ゆるかわ：下にふわふわの雲、全体に小さなハート
  void _drawYurukawa(Canvas canvas, Size size) {
    final cloud = Paint()..color = p.mark2;
    final w = size.width;
    final h = size.height;
    final r = w * 0.16;
    for (var i = 0; i < 6; i++) {
      final x = w * (i / 5);
      final y = h - r * (i.isEven ? 0.55 : 0.85);
      canvas.drawCircle(Offset(x, y), r, cloud);
    }
    canvas.drawRect(Rect.fromLTWH(0, h - r * 0.6, w, r * 0.6), cloud);

    final rand = math.Random(3);
    final heart = Paint()..color = p.mark;
    final count = (w * h / (12000 * scale * scale)).clamp(3, 90).toInt();
    for (var i = 0; i < count; i++) {
      final o = Offset(rand.nextDouble() * w, rand.nextDouble() * h * 0.85);
      _drawHeart(canvas, o, (7 + rand.nextDouble() * 7) * scale, heart);
    }
  }

  // パステル：ぼかした大きな丸と、筆で塗ったような帯を重ねる
  void _drawWatercolor(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final rand = math.Random(11);
    final colors = [p.mark, p.mark2, const Color(0x99FFFFFF)];

    // ① ぼかした大きな丸（色のかたまり）
    for (var i = 0; i < 9; i++) {
      final r = w * (0.25 + rand.nextDouble() * 0.2);
      final paint = Paint()
        ..color = colors[i % colors.length]
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, r * 0.45);
      canvas.drawCircle(
        Offset(rand.nextDouble() * w, rand.nextDouble() * h),
        r,
        paint,
      );
    }

    // ② 筆で塗ったような、ななめの帯
    final strokes = (w * h / (16000 * scale * scale)).clamp(6, 40).toInt();
    for (var i = 0; i < strokes; i++) {
      final len = w * (0.35 + rand.nextDouble() * 0.4);
      final thick = w * (0.08 + rand.nextDouble() * 0.1);
      final paint = Paint()
        ..color = colors[rand.nextInt(colors.length)].withValues(alpha: 0.45)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, thick * 0.35);
      canvas.save();
      canvas.translate(rand.nextDouble() * w, rand.nextDouble() * h);
      canvas.rotate(-0.5 + rand.nextDouble() * 0.5); // 少しだけななめに
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(center: Offset.zero, width: len, height: thick),
          Radius.circular(thick / 2),
        ),
        paint,
      );
      canvas.restore();
    }
  }

  // ハートの形
  void _drawHeart(Canvas canvas, Offset c, double s, Paint paint) {
    final path = Path()
      ..moveTo(c.dx, c.dy + s * 0.9)
      ..cubicTo(
        c.dx - s * 1.4,
        c.dy,
        c.dx - s * 0.7,
        c.dy - s * 1.0,
        c.dx,
        c.dy - s * 0.35,
      )
      ..cubicTo(
        c.dx + s * 0.7,
        c.dy - s * 1.0,
        c.dx + s * 1.4,
        c.dy,
        c.dx,
        c.dy + s * 0.9,
      )
      ..close();
    canvas.drawPath(path, paint);
  }

  // キラキラ（4つの角の星）
  void _drawSparkle(Canvas canvas, Offset c, double s, Paint paint) {
    final k = s * 0.25;
    final path = Path()
      ..moveTo(c.dx, c.dy - s)
      ..quadraticBezierTo(c.dx + k, c.dy - k, c.dx + s, c.dy)
      ..quadraticBezierTo(c.dx + k, c.dy + k, c.dx, c.dy + s)
      ..quadraticBezierTo(c.dx - k, c.dy + k, c.dx - s, c.dy)
      ..quadraticBezierTo(c.dx - k, c.dy - k, c.dx, c.dy - s)
      ..close();
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_PatternPainter old) => old.p != p || old.scale != scale;
}
