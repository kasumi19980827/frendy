import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

// ============================================================================
// アプリ全体の色（着せ替え）
//
//   今は「雲」「雪」「タイル」「夢かわ」の4種類（どれも画像を使う）
//   画像：assets/images/cloud_bg.jpg ／ snow_bg.jpg ／ tile_bg.jpg ／ yumekawa_bg.jpg
//   💡「夢かわ」は期間限定。ポイントが50たまると使えるようになる
//   💡「タイル」は、Xで Frendy の感想を投稿してくれた人へのプレゼント
//      （投稿ボタンを押して「投稿した」を押すと使えるようになる）
//   💡 あとで着せ替えを増やすときは、ColorStyle に名前を足して、
//      _palettes に色のセットを足す
//
// 💡 最初（デフォルト）の着せ替えは「雪」。変えたいときは kDefaultColorStyle を書きかえる
//
// 💡 「雲」は画像を使う着せ替え（assets/images/cloud_bg.jpg）。
//    pubspec.yaml の flutter: → assets: に - assets/images/ の登録が必要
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
  cloud,
  snow,
  tile,
  yumekawa, // 期間限定
}

/// 背景のもようの種類
enum BgPattern { none, cloud, snow, tile, yumekawa }

/// 💡 最初（デフォルト）の着せ替え
const ColorStyle kDefaultColorStyle = ColorStyle.snow;

/// 💡 期間限定の着せ替えを使えるようになるポイント
const int kLimitedThemePoints = 50;

/// 💡 Xに投稿するときの文章（自由に変えてOK）
const String kXShareText = 'Frendy で新しい友達をさがし中！\n#Frendy #友達作りアプリ';

extension ColorStyleInfo on ColorStyle {
  String get label => switch (this) {
    ColorStyle.cloud => '雲',
    ColorStyle.snow => '雪',
    ColorStyle.tile => 'タイル',
    ColorStyle.yumekawa => '夢かわ',
  };

  /// 期間限定の着せ替えかどうか（ポイントがたまると使える）
  bool get isLimited => this == ColorStyle.yumekawa;

  /// Xに投稿した人へのプレゼントの着せ替えかどうか
  bool get isXGift => this == ColorStyle.tile;

  /// 使えるかどうか（points：今のポイント ／ xShared：Xに投稿したか）
  bool isUnlocked({required int points, required bool xShared}) {
    if (isLimited) return points >= kLimitedThemePoints;
    if (isXGift) return xShared;
    return true;
  }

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
    this.image,
    this.imageAlignment = Alignment.topCenter,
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
  final String? image; // 背景に使う画像（画像の着せ替えのときだけ）
  final Alignment imageAlignment; // 画像のどこをそろえて表示するか（ふつうは上）
}

const Map<ColorStyle, _Palette> _palettes = {
  // 雲（水色の空に、白い雲とハート・キラキラ）※画像を使う
  ColorStyle.cloud: _Palette(
    primary: Color(0xFF8DB9EE),
    point: Color(0xFF6FA6E8),
    button: Color(0xFF8DB9EE),
    bg: Color(0xFF8DB9EE),
    bgblue: Color(0xFFDCEBFA),
    gley: Color(0xFFF0F6FD),
    blue: Color(0xFFEEF6FF),
    appbar: Color(0xFFD4E7FA),
    appbarText: Color(0xFF34507A),
    txt: Color(0xFF8295AE),
    tag: Color(0xFF5B8FCF),
    pink: Color(0xFFF7A1B5),
    bgpink: Color(0x33F7A1B5),
    green: Color(0xFF6CC4A1),
    pattern: BgPattern.cloud,
    // 画像が読み込めなかったときは、この水色のグラデーションになる
    base: Color(0xFFCFE3F8),
    base2: Color(0xFFEFF6FD),
    image: 'assets/images/cloud_bg.jpg',
  ),
  // 雪（水色の背景に、雪の結晶。右下に雪だるま）※画像を使う
  ColorStyle.snow: _Palette(
    primary: Color(0xFF8ECFE2),
    point: Color(0xFF52A8CC),
    button: Color(0xFF80C4DC),
    bg: Color(0xFF80C4DC),
    bgblue: Color(0xFFD9F0F7),
    gley: Color(0xFFF0F9FC),
    blue: Color(0xFFEAF6FB),
    appbar: Color(0xFFCFEDF5),
    appbarText: Color(0xFF2E566B),
    txt: Color(0xFF7F99A6),
    tag: Color(0xFF3F92B8),
    pink: Color(0xFFF7A1B5),
    bgpink: Color(0x33F7A1B5),
    green: Color(0xFF6CC4A1),
    pattern: BgPattern.snow,
    // 画像が読み込めなかったときは、この水色のグラデーションになる
    base: Color(0xFFC6E9F2),
    base2: Color(0xFFDDEBF7),
    image: 'assets/images/snow_bg.jpg',
    // 💡 右下の雪だるまが切れないように、画像の「下」をそろえて表示する
    imageAlignment: Alignment.bottomCenter,
  ),
  // タイル（水彩で塗った、水色のタイル）※画像を使う
  ColorStyle.tile: _Palette(
    primary: Color(0xFF86CBE6),
    point: Color(0xFF3FA0CF),
    button: Color(0xFF74BEDF),
    bg: Color(0xFF74BEDF),
    bgblue: Color(0xFFD6EEF8),
    gley: Color(0xFFF0F9FC),
    blue: Color(0xFFEAF6FB),
    appbar: Color(0xFFD3EEF8),
    appbarText: Color(0xFF285A75),
    txt: Color(0xFF7B98A8),
    tag: Color(0xFF358DBA),
    pink: Color(0xFFF7A1B5),
    bgpink: Color(0x33F7A1B5),
    green: Color(0xFF6CC4A1),
    pattern: BgPattern.tile,
    // 画像が読み込めなかったときは、この水色のグラデーションになる
    base: Color(0xFFC9EAF5),
    base2: Color(0xFFE6F5FB),
    image: 'assets/images/tile_bg.jpg',
  ),
  // 夢かわ（水色の空に、リボン・月・ハート・星）※画像を使う ／ 期間限定
  ColorStyle.yumekawa: _Palette(
    primary: Color(0xFF9DB8F2),
    point: Color(0xFF7E9BEA),
    button: Color(0xFF9DB8F2),
    bg: Color(0xFF9DB8F2),
    bgblue: Color(0xFFE0E6FB),
    gley: Color(0xFFF3F4FD),
    blue: Color(0xFFEEF1FE),
    appbar: Color(0xFFD9E3FA),
    appbarText: Color(0xFF45528A),
    txt: Color(0xFF8790B4),
    tag: Color(0xFF6A84DA),
    pink: Color(0xFFF2A7C8),
    bgpink: Color(0x33F2A7C8),
    green: Color(0xFF6CC4A1),
    pattern: BgPattern.yumekawa,
    // 画像が読み込めなかったときは、この水色〜ラベンダーのグラデーションになる
    base: Color(0xFFBFE3F7),
    base2: Color(0xFFE3DDF7),
    image: 'assets/images/yumekawa_bg.jpg',
  ),
};

// 着せ替えの背景（画像の着せ替えなら画像、それ以外はコードで描いたもよう）
Widget _patternLayer(_Palette p, {double scale = 1.0}) {
  final painter = CustomPaint(painter: _PatternPainter(p, scale: scale));
  final image = p.image;
  if (image == null) return painter;
  return Image.asset(
    image,
    fit: BoxFit.cover,
    alignment: p.imageAlignment,
    // 💡 見本の丸などの小さい表示では、小さく読み込んでメモリを節約する
    cacheWidth: scale < 1 ? 200 : null,
    errorBuilder: (_, __, ___) => painter,
  );
}

// ----------------------------------------------------------------------------
// 今の色を覚えておく係
// ----------------------------------------------------------------------------
class ColorStyleController extends ValueNotifier<ColorStyle> {
  ColorStyleController._() : super(kDefaultColorStyle); // 最初は雪
  static final ColorStyleController instance = ColorStyleController._();

  String? _uid;

  /// ログイン中の人のID（着せ替えを選ぶ画面で、ポイントを読むのに使う）
  String? get uid => _uid;

  /// Xで感想を投稿したか（true ならタイルが使える）
  final ValueNotifier<bool> xShared = ValueNotifier(false);

  /// 「Xに投稿した」を保存して、タイルを使えるようにする
  Future<void> markXShared() async {
    xShared.value = true;
    final uid = _uid;
    if (uid == null) return;
    try {
      await _ref(uid).set({
        'xShared': true,
        'xSharedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (e) {
      debugPrint('X投稿の保存エラー: $e');
    }
  }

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
      xShared.value = snap.data()?['xShared'] == true;
      // 💡 何も選んでいない人・削除した着せ替えを選んでいた人は「雪」になる
      var style = ColorStyle.values.firstWhere(
        (s) => s.name == saved,
        orElse: () => kDefaultColorStyle,
      );
      // 💡 Xに投稿していないのにタイルを選んでいた人（前のバージョンで選んだ人）は「雪」に戻す
      if (style.isXGift && !xShared.value) style = kDefaultColorStyle;
      value = style;
      return saved == null;
    } catch (e) {
      // 💡 読み込めなかったときは、色選びは出さない（毎回出てしまうのを防ぐ）
      debugPrint('色の設定の読み込みエラー（雪を使います）: $e');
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
    xShared.value = false;
    value = kDefaultColorStyle;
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
// 着せ替えを選ぶシートを開く
// ----------------------------------------------------------------------------
Future<void> showColorStyleSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.white,
    isScrollControlled: true, // 高さを中身に合わせる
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
    isScrollControlled: true, // 高さを中身に合わせる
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

class _ColorStyleSheet extends StatefulWidget {
  const _ColorStyleSheet({this.isFirst = false});

  /// true のときは「最初の色選び」（タイトルとボタンが変わる）
  final bool isFirst;

  @override
  State<_ColorStyleSheet> createState() => _ColorStyleSheetState();
}

class _ColorStyleSheetState extends State<_ColorStyleSheet> {
  // 💡 期間限定の着せ替えが使えるか判断するため、自分のポイントを見ておく
  //    （Stream は1回だけ作る。build の中で作ると、選ぶたびに読み直してしまう）
  Stream<DocumentSnapshot<Map<String, dynamic>>>? _userStream;

  bool get isFirst => widget.isFirst;

  @override
  void initState() {
    super.initState();
    final uid = ColorStyleController.instance.uid;
    if (uid != null) {
      _userStream = FirebaseFirestore.instance
          .collection('users')
          .doc(uid)
          .snapshots();
    }
  }

  // Xのプレゼントの着せ替え（タイル）を、まだ投稿していない人が押したとき
  Future<void> _showXShareDialog(ColorStyle style) async {
    final unlocked = await showDialog<bool>(
      context: context,
      builder: (_) => _XShareDialog(style: style),
    );
    if (unlocked == true) {
      // 💡 受け取ったら、そのままタイルに着せ替える
      ColorStyleController.instance.select(style);
    }
  }

  // まだ使えない期間限定の着せ替えを押したとき
  void _showLockedDialog(ColorStyle style, int points) {
    final int remaining = kLimitedThemePoints - points;
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(
          '期間限定「${style.label}」',
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: SizedBox(
                width: 120,
                height: 200,
                child: _patternLayer(_palettes[style]!, scale: 0.5),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'ポイントが $kLimitedThemePoints たまると使えるようになります。\n'
              'あと ${remaining}pt！',
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 13, height: 1.6),
            ),
            const SizedBox(height: 6),
            Text(
              '毎日ログイン・新しい人とのトークでポイントがたまります',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11, color: Colors.grey[600]),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('閉じる'),
          ),
        ],
      ),
    );
  }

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
                isFirst ? '好きな背景を選んでね（あとからマイページの🎨で変えられます）' : '好きな背景を選んでね',
                style: TextStyle(fontSize: 12, color: Colors.grey[600]),
              ),
              const SizedBox(height: 16),
              StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                stream: _userStream,
                builder: (context, snap) {
                  final raw = snap.data?.data()?['points'];
                  final int points = raw is num ? raw.toInt() : 0;
                  return ValueListenableBuilder<bool>(
                    valueListenable: ColorStyleController.instance.xShared,
                    builder: (context, xShared, _) =>
                        _styleWrap(current, ColorStyle.values, points, xShared),
                  );
                },
              ),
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
                      // 💡 何もタップしなかった人も、今の背景を保存する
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

  // 丸い見本を並べる
  Widget _styleWrap(
    ColorStyle current,
    Iterable<ColorStyle> styles,
    int points,
    bool xShared,
  ) {
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 20,
      runSpacing: 16,
      children: [
        for (final style in styles)
          GestureDetector(
            onTap: () {
              // 💡 Xのプレゼントのタイルは、投稿していなければ投稿のお願いを出す
              if (style.isXGift && !xShared) {
                _showXShareDialog(style);
                return;
              }
              // 💡 まだ使えない期間限定の着せ替えは、選べずに説明を出す
              if (!style.isUnlocked(points: points, xShared: xShared)) {
                _showLockedDialog(style, points);
                return;
              }
              ColorStyleController.instance.select(style);
            },
            child: SizedBox(
              width: 76,
              child: Column(
                children: [
                  _StyleSample(
                    style: style,
                    selected: current == style,
                    locked: !style.isUnlocked(points: points, xShared: xShared),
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
                  // Xプレゼントの印
                  if (style.isXGift)
                    Container(
                      margin: const EdgeInsets.only(top: 3),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black87,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        xShared ? 'プレゼント' : 'X投稿で解放',
                        style: const TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.bold,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  // 期間限定の印
                  if (style.isLimited)
                    Container(
                      margin: const EdgeInsets.only(top: 3),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF2A7C8),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        style.isUnlocked(points: points, xShared: xShared)
                            ? '期間限定'
                            : '${kLimitedThemePoints}ptで解放',
                        style: const TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.bold,
                          color: Colors.white,
                        ),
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
// 「Xで感想を投稿してね」のお願い（タイルの着せ替えのプレゼント）
//  ① 「Xで投稿する」→ Xの投稿画面が開く（文章は入った状態）
//  ② アプリに戻って「投稿したので受け取る」→ タイルが使えるようになる
// ----------------------------------------------------------------------------
class _XShareDialog extends StatefulWidget {
  const _XShareDialog({required this.style});
  final ColorStyle style;

  @override
  State<_XShareDialog> createState() => _XShareDialogState();
}

class _XShareDialogState extends State<_XShareDialog> {
  bool _opened = false; // Xの投稿画面を開いたか

  Future<void> _openX() async {
    final url = Uri.https('x.com', '/intent/post', {'text': kXShareText});
    try {
      final ok = await launchUrl(url, mode: LaunchMode.externalApplication);
      if (!ok) throw Exception('launchUrl returned false');
      if (mounted) setState(() => _opened = true);
    } catch (e) {
      debugPrint('Xを開けませんでした: $e');
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Xを開けませんでした。もう一度お試しください。')));
    }
  }

  Future<void> _receive() async {
    await ColorStyleController.instance.markXShared();
    if (mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: Colors.white,
      surfaceTintColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      title: Text(
        '「${widget.style.label}」をプレゼント',
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: SizedBox(
              width: 120,
              height: 200,
              child: _patternLayer(_palettes[widget.style]!, scale: 0.5),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            _opened
                ? '投稿ありがとうございます！\n下のボタンで受け取ってね'
                : 'X で Frendy の感想を投稿してくれた方に、\nこの着せ替えをプレゼントしています',
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 13, height: 1.6),
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            height: 46,
            child: _opened
                ? ElevatedButton(
                    onPressed: _receive,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.point,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      shape: const StadiumBorder(),
                    ),
                    child: const Text(
                      '投稿したので受け取る',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                  )
                : ElevatedButton(
                    onPressed: _openX,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.black,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      shape: const StadiumBorder(),
                    ),
                    child: const Text(
                      'X で感想を投稿する',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
          ),
          // 開いたあとでも、もう一度Xを開けるようにしておく
          if (_opened)
            TextButton(onPressed: _openX, child: const Text('もう一度 X を開く')),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('閉じる', style: TextStyle(color: Colors.grey)),
        ),
      ],
    );
  }
}

// ----------------------------------------------------------------------------
// 丸い見本（カラーは色だけ、もようは小さくしたもようを表示）
// ----------------------------------------------------------------------------
class _StyleSample extends StatelessWidget {
  const _StyleSample({
    required this.style,
    required this.selected,
    this.locked = false,
  });

  final ColorStyle style;
  final bool selected;
  final bool locked; // まだ使えない（鍵マークを出す）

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
            if (style.hasPattern) _patternLayer(palette, scale: 0.35),
            // まだ使えないときは、うすく白をかぶせて鍵マークを出す
            if (locked) ...[
              Container(color: Colors.white.withValues(alpha: 0.45)),
              Center(
                child: Icon(Icons.lock_rounded, color: palette.point, size: 24),
              ),
            ],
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
      child: ClipRect(child: RepaintBoundary(child: _patternLayer(palette))),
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
        RepaintBoundary(child: _patternLayer(palette)),
        child,
      ],
    );
  }
}

/// 背景を描く係（雲の画像が読み込めなかったときの、空の色）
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

    // 💡 雲・雪・タイル・夢かわは画像を使う。ここが使われるのは、画像が読み込めなかったときだけ
    //    （空の色のグラデーションだけを描く）
  }

  @override
  bool shouldRepaint(_PatternPainter old) => old.p != p || old.scale != scale;
}
