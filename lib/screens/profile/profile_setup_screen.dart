import 'dart:async';
import 'dart:io';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:matching_app/constants/app_colors.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:matching_app/constants/app_tags.dart';
import 'package:matching_app/screens/profile/profile_preview_screen.dart';
import 'dart:typed_data';

// 画面の文字色・影（マイページとそろえる）
const Color _kNavy = Color(0xFF34507A); // 見出し
const Color _kText = Color(0xFF3F4B5C); // ふつうの文字
const Color _kHint = Color(0xFFA3B0C2); // 入力欄の例文
const List<BoxShadow> _kSoftShadow = [
  BoxShadow(color: Color(0x1A5B8FCF), blurRadius: 14, offset: Offset(0, 5)),
];

// 💡 好きなカテゴリーの選択肢（マイページの「好きなこと」に表示される）
const List<String> kFavoriteCategories = [
  'ゲーム',
  '音楽',
  '勉強',
  'カフェ',
  '映画',
  '旅行',
  '動物',
  'その他',
];

// 🔒 写真の「撮影場所（GPS）」「機種」などの情報（EXIF）を消して、JPEG に作り直す。
//    プロフィール写真はログインしている全員が見られるので、
//    そのままだと自宅などの場所がわかってしまうおそれがある。
//    向きだけは画像に反映してから消す（compute で別の処理として動かす）
Uint8List? _reencodeWithoutMetadata(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) return null;
  final oriented = img.bakeOrientation(decoded);
  oriented.exif = img.ExifData();
  return Uint8List.fromList(img.encodeJpg(oriented, quality: 85));
}

// 端末に残った一時ファイルを消す（失敗しても気にしない）
void _deleteQuietly(File file) {
  file.delete().catchError((Object _) => file);
}

class ProfileSetupScreen extends StatefulWidget {
  const ProfileSetupScreen({super.key});

  @override
  State<ProfileSetupScreen> createState() => _ProfileSetupScreenState();
}

class _ProfileSetupScreenState extends State<ProfileSetupScreen> {
  // --- コントローラー ---
  final _nameController = TextEditingController();
  final _bioController = TextEditingController(); // 自己紹介（必須）
  final _ageController = TextEditingController();
  final _locationController = TextEditingController();
  final _hobbyController = TextEditingController(); // 好きなこと (必須)
  final _recentInterestController = TextEditingController(); // 最近ハマっていること (必須)
  final _idealFriendController = TextEditingController(); // どんな友達を作りたい（必須）
  final _holidayController = TextEditingController(); // 休日の過ごし方（任意）
  final _schoolController = TextEditingController(); // 学校（任意）
  final _workController = TextEditingController(); // 職業（任意）
  final _ngController = TextEditingController(); // NGなこと・苦手なこと（任意）

  List<String> _selectedTags = [];
  List<String> _selectedCategories = []; // 好きなカテゴリー（任意）

  // --- 画像・タグ関連 ---
  final List<dynamic> _displayImages = List.filled(10, null);
  final ImagePicker _picker = ImagePicker();

  // 💡 ユーザーが削除した既存画像のURL。保存成功後にStorageから実削除するために追跡する
  final List<String> _removedImageUrls = [];

  // 🔒 端末に作った一時ファイル（保存後・画面を閉じたときに消す）
  final List<File> _tempFiles = [];

  bool _isLoading = false;
  String _selectedGender = '男性';

  Map<String, String> _myValues = {};

  // 💡 身分証画像バケットと同じStorageバケット。将来的には共通定数ファイルへ移すことを推奨
  static const String _storageBucket =
      'gs://frendy-app-project.firebasestorage.app';

  // 💡 画像1枚あたりの上限サイズ（8MB）
  static const int _maxImageFileSizeBytes = 8 * 1024 * 1024;

  // 💡 各種ネットワーク処理のタイムアウト
  static const Duration _networkTimeout = Duration(seconds: 30);

  // 💡 年齢の許容範囲（コミュニティガイドラインに合わせて18歳以上に制限）
  static const int _minAge = 18;
  static const int _maxAge = 100;

  // 💡 ライフスタイルに関する質問（任意のままでOK！）
  final Map<String, List<String>> _valueSheetQuestions = {
    'お休みの日': ['土日祝休み', '平日休み', 'シフト・不定休', '夜勤メイン'],
    '会うまでの希望': ['まずはメッセージから', 'まずは通話から', '気が合えば会いたい', '気軽にすぐ会いたい'],
    'お酒について': ['よく飲む', 'ときどき飲む', 'お付き合い程度', '全く飲まない'],
    'フットワーク': ['フッ軽（誘われればすぐ行く）', '予定をあらかじめ立てたい', '基本インドア'],
    '趣味にかけるお金の割合': ['給料の全て', '上限を決めている', 'お小遣いの範囲で'],
    '旅行・遠征の宿選び': ['寝れればOK（格安）', '立地重視（ビジホ）', '宿自体を楽しむ（ホテル・旅館）'],
    '理想の連絡頻度': ['毎日たくさん', '一日数回', '用事があるときだけ', '通話派'],
  };

  // 入力欄のうすい枠
  final OutlineInputBorder _fieldBorder = OutlineInputBorder(
    borderRadius: BorderRadius.circular(14),
    borderSide: const BorderSide(color: Color(0xFFDDE4EE), width: 1.2),
  );

  @override
  void initState() {
    super.initState();
    _loadProfile();
  }

  Future<void> _loadProfile() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    try {
      final doc = await FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .get()
          .timeout(_networkTimeout);

      // 💡 非同期処理完了時点で画面が破棄されていないか必ず確認する
      if (!mounted) return;

      if (doc.exists) {
        final data = doc.data() as Map<String, dynamic>;
        setState(() {
          _nameController.text = data['name'] ?? '';
          _bioController.text = data['bio'] ?? '';
          _ageController.text = data['age']?.toString() ?? '';
          _locationController.text = data['location'] ?? '';
          _hobbyController.text = data['hobby'] ?? '';
          _recentInterestController.text = data['recentInterest'] ?? '';
          _idealFriendController.text = data['idealFriend'] ?? '';
          _holidayController.text = data['holidayActivity'] ?? '';
          _schoolController.text = data['school'] ?? '';
          _workController.text = data['work'] ?? '';
          _ngController.text = data['ngThings'] ?? '';

          if (data['tags'] != null) {
            // 💡 過去データに重複が紛れ込んでいた場合に備え、読み込み時点で重複を除去する
            _selectedTags = List<String>.from(data['tags']).toSet().toList();
          }

          if (data['favoriteCategories'] is List) {
            // 💡 選択肢に無いもの・重複は読み込み時に取り除く
            _selectedCategories = List<dynamic>.from(data['favoriteCategories'])
                .whereType<String>()
                .where(kFavoriteCategories.contains)
                .toSet()
                .toList();
          }

          _selectedGender = data['gender'] ?? '男性';
          if (data['values'] != null) {
            _myValues = Map<String, String>.from(data['values']);
          }

          if (data['imageUrls'] != null) {
            List<dynamic> urls = data['imageUrls'];
            for (int i = 0; i < urls.length && i < 10; i++) {
              _displayImages[i] = urls[i];
            }
          }
        });
      }
    } catch (e) {
      debugPrint('プロフィール読み込みエラー: $e');
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('プロフィールの読み込みに失敗しました')));
      }
    }
  }

  Future<void> _pickImage(int index) async {
    try {
      final XFile? pickedFile = await _picker.pickImage(
        source: ImageSource.gallery,
        imageQuality: 50,
        // 💡 解像度に上限を設け、高解像度端末でもファイルサイズが際限なく
        //    大きくならないようにする（帯域・ストレージコスト対策）
        maxWidth: 1600,
        maxHeight: 1600,
      );
      if (pickedFile == null) return;

      // 🔒 撮影場所などの情報を消した JPEG を作り直す（作れない写真は使わない）
      final File original = File(pickedFile.path);
      final Uint8List? cleaned = await compute(
        _reencodeWithoutMetadata,
        await original.readAsBytes(),
      );
      _deleteQuietly(original);
      if (cleaned == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('この写真は使えません。別の写真を選んでください。'),
              backgroundColor: Colors.redAccent,
            ),
          );
        }
        return;
      }
      final File file = File('${pickedFile.path}_clean.jpg');
      await file.writeAsBytes(cleaned, flush: true);
      _tempFiles.add(file);
      final int fileSize = cleaned.length;

      if (fileSize > _maxImageFileSizeBytes) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('ファイルサイズが大きすぎます（上限8MB）。別の写真をお試しください。'),
              backgroundColor: Colors.redAccent,
            ),
          );
        }
        return;
      }

      if (!mounted) return;

      // 💡 既にアップロード済みの画像（String）を新しい写真に差し替える場合は、
      //    差し替え前のURLを削除対象として記録しておく
      final dynamic previous = _displayImages[index];
      if (previous is String) {
        _removedImageUrls.add(previous);
      }

      setState(() => _displayImages[index] = file);
    } catch (e) {
      debugPrint('画像取得エラー: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('画像の取得に失敗しました。もう一度お試しください。')),
        );
      }
    }
  }

  void _removeImage(int index) {
    final dynamic item = _displayImages[index];
    // 💡 既存アップロード済み画像を削除した場合、後でStorageからも削除するために記録する
    if (item is String) {
      _removedImageUrls.add(item);
    }
    setState(() => _displayImages[index] = null);
  }

  // --- バリデーション ---
  bool _validateInputs() {
    if (_nameController.text.trim().isEmpty) {
      return _showError('ニックネームを入力してください');
    }

    final String ageText = _ageController.text.trim();
    if (ageText.isEmpty) return _showError('年齢を入力してください');

    final int? age = int.tryParse(ageText);
    if (age == null) return _showError('年齢は数字で入力してください');
    if (age < _minAge) return _showError('18歳未満の方はご利用いただけません');
    if (age > _maxAge) return _showError('年齢の入力値が正しくありません');

    if (_locationController.text.trim().isEmpty) {
      return _showError('居住地を入力してください');
    }

    if (_bioController.text.trim().isEmpty) {
      return _showError('自己紹介を入力してください');
    }

    if (_hobbyController.text.trim().isEmpty) {
      return _showError('好きなことを入力してください');
    }

    if (_recentInterestController.text.trim().isEmpty) {
      return _showError('最近ハマっていることを入力してください');
    }

    // 画像は最低1枚
    if (_displayImages.every((item) => item == null)) {
      return _showError('写真を1枚以上設定してください');
    }

    if (_idealFriendController.text.trim().isEmpty) {
      return _showError('どんな友達が欲しいか教えてください');
    }

    // 🔒 タグは100個まで（ルールでも同じ上限にしている）
    if (_selectedTags.length > 100) {
      return _showError('タグは100個までにしてください');
    }

    return true;
  }

  bool _showError(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: Colors.redAccent),
    );
    return false;
  }

  // --- 1枚分の画像アップロード処理 ---
  Future<String> _uploadSingleImage(
    File file,
    String uid,
    int slotIndex,
  ) async {
    final String fileName =
        '${uid}_${DateTime.now().millisecondsSinceEpoch}_$slotIndex.jpg';
    final FirebaseStorage storage = FirebaseStorage.instanceFor(
      bucket: _storageBucket,
    );
    final Reference storageRef = storage.ref().child(
      'user_images/$uid/$fileName',
    );

    final Uint8List fileBytes = await file.readAsBytes();
    final UploadTask uploadTask = storageRef.putData(
      fileBytes,
      SettableMetadata(contentType: 'image/jpeg'),
    );
    final TaskSnapshot snapshot = await uploadTask.timeout(_networkTimeout);
    return snapshot.ref.getDownloadURL();
  }

  // 💡 孤立ファイル（参照されなくなった画像）の削除をベストエフォートで試みる。
  //    失敗してもユーザー操作をブロックしない
  Future<void> _bestEffortDeleteByUrl(String url) async {
    try {
      await FirebaseStorage.instanceFor(
        bucket: _storageBucket,
      ).refFromURL(url).delete().timeout(_networkTimeout);
    } catch (e) {
      debugPrint('孤立ファイル削除エラー（無視して続行）: $e');
    }
  }

  Future<void> _saveProfile() async {
    if (_isLoading) return;
    if (!_validateInputs()) return;

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    setState(() => _isLoading = true);

    // 💡 元の並び順を保ったまま、新規ファイルは並列アップロードする
    final List<String?> orderedResults = List<String?>.filled(
      _displayImages.length,
      null,
    );
    final List<Future<void>> uploadTasks = [];
    final List<String> newlyUploadedUrls = [];

    for (int i = 0; i < _displayImages.length; i++) {
      final dynamic item = _displayImages[i];
      if (item == null) continue;

      if (item is String) {
        orderedResults[i] = item;
      } else if (item is File) {
        final int slotIndex = i;
        uploadTasks.add(
          _uploadSingleImage(item, user.uid, slotIndex).then((url) {
            orderedResults[slotIndex] = url;
            newlyUploadedUrls.add(url);
          }),
        );
      }
    }

    try {
      await Future.wait(uploadTasks);
    } catch (e) {
      debugPrint('画像アップロードエラー: $e');
      // 💡 途中まで成功した分は孤立ファイルとして残さないよう削除を試みる
      for (final url in newlyUploadedUrls) {
        unawaited(_bestEffortDeleteByUrl(url));
      }
      if (mounted) {
        setState(() => _isLoading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('画像のアップロードに失敗しました。もう一度お試しください。'),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
      return;
    }

    final List<String> finalUrls = orderedResults.whereType<String>().toList();

    try {
      await FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .set({
            'name': _nameController.text.trim(),
            'bio': _bioController.text.trim(),
            'age': int.tryParse(_ageController.text.trim()) ?? 0,
            'gender': _selectedGender,
            'values': _myValues,
            'location': _locationController.text.trim(),
            'hobby': _hobbyController.text.trim(),
            'recentInterest': _recentInterestController.text.trim(),
            'tags': _selectedTags,
            'favoriteCategories': _selectedCategories,
            'imageUrls': finalUrls,
            'updatedAt': Timestamp.now(),
            'idealFriend': _idealFriendController.text.trim(),
            'holidayActivity': _holidayController.text.trim(),
            'school': _schoolController.text.trim(),
            'work': _workController.text.trim(),
            'ngThings': _ngController.text.trim(),
          }, SetOptions(merge: true))
          .timeout(_networkTimeout);

      // 💡 Firestoreへの保存が成功した後にだけ、不要になった旧画像を削除する
      //    （保存失敗時に誤って現行画像を消してしまわないようにするため）
      for (final url in _removedImageUrls) {
        unawaited(_bestEffortDeleteByUrl(url));
      }
      _removedImageUrls.clear();
      // 🔒 アップロードが終わった一時ファイルを消す
      for (final f in _tempFiles) {
        _deleteQuietly(f);
      }
      _tempFiles.clear();

      if (!mounted) return;
      setState(() {
        for (int i = 0; i < 10; i++) {
          _displayImages[i] = i < finalUrls.length ? finalUrls[i] : null;
        }
      });

      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('プロフィールを保存しました')));
      Navigator.pop(context);
    } catch (e) {
      debugPrint('プロフィール保存エラー: $e');
      // 💡 Firestore書き込みが失敗した場合、今回新規アップロードした画像は
      //    どこからも参照されない孤立ファイルになるため削除しておく
      for (final url in newlyUploadedUrls) {
        unawaited(_bestEffortDeleteByUrl(url));
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('プロフィールの保存に失敗しました。もう一度お試しください。'),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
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
            'プロフィール編集',
            style: TextStyle(
              fontWeight: FontWeight.w900,
              fontSize: 19,
              color: _kNavy,
            ),
          ),
          actions: [
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: OutlinedButton(
                onPressed: _isLoading
                    ? null
                    : () {
                        final profileData = {
                          'name': _nameController.text,
                          'bio': _bioController.text,
                          'age': _ageController.text,
                          'location': _locationController.text,
                          'hobby': _hobbyController.text,
                          'recentInterest': _recentInterestController.text,
                          'tags': _selectedTags,
                          'favoriteCategories': _selectedCategories,
                          'imageUrls': _displayImages,
                          'gender': _selectedGender,
                          'values': _myValues,
                          'idealFriend': _idealFriendController.text,
                          'holidayActivity': _holidayController.text,
                          'school': _schoolController.text,
                          'work': _workController.text,
                          'ngThings': _ngController.text,
                        };
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (context) =>
                                ProfilePreviewScreen(data: profileData),
                          ),
                        );
                      },
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.point,
                  disabledForegroundColor: Colors.grey[300],
                  backgroundColor: Colors.white.withValues(alpha: 0.85),
                  side: BorderSide(
                    color: _isLoading ? Colors.grey[300]! : AppColors.point,
                    width: 1.2,
                  ),
                  shape: const StadiumBorder(),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  minimumSize: const Size(0, 30),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: const Text(
                  'プレビュー',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 11),
                ),
              ),
            ),
            TextButton(
              onPressed: _isLoading ? null : _saveProfile,
              child: Text(
                '保存',
                style: TextStyle(
                  fontWeight: FontWeight.w900,
                  fontSize: 17,
                  color: AppColors.point,
                ),
              ),
            ),
          ],
        ),
        body: _isLoading
            ? Center(child: CircularProgressIndicator(color: AppColors.point))
            : SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 40),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // --- 写真 ---
                    _buildCard(
                      icon: Icons.photo_camera_rounded,
                      title: 'プロフィール写真（最大10枚）*',
                      child: _buildImageSection(),
                    ),

                    // --- 基本情報（左に項目名、右に入力欄）---
                    _buildCard(
                      icon: Icons.edit_rounded,
                      title: '基本情報（必須）',
                      child: Column(
                        children: [
                          _buildGenderRadioSection(),
                          _buildTextField(
                            _nameController,
                            'ニックネーム *',
                            Icons.person,
                            maxLength: 30,
                          ),
                          _buildTextField(
                            _ageController,
                            '年齢 *',
                            Icons.calendar_today,
                            isNumber: true,
                            maxLength: 3,
                          ),
                          _buildLocationControllerField(),
                          _buildTextField(
                            _schoolController,
                            '学校（任意）',
                            Icons.school,
                            maxLength: 50,
                          ),
                          _buildTextField(
                            _workController,
                            '職業（任意）',
                            Icons.work,
                            maxLength: 50,
                          ),
                          // 💡 自己紹介（必須）
                          _buildLabeledRow(
                            '自己紹介 *',
                            _buildMultiLineField(
                              _bioController,
                              '例：カフェ巡りや旅行が好きです！一緒に趣味を楽しめる友達ができたら嬉しいです',
                              maxLength: 500,
                            ),
                          ),
                        ],
                      ),
                    ),

                    // --- タグ ---
                    _buildCard(
                      icon: Icons.star_rounded,
                      title: 'タグ（いくつでも選択可）',
                      child: _buildTagSection(),
                    ),

                    // --- 好きなカテゴリー（任意）---
                    _buildCard(
                      icon: Icons.category_rounded,
                      title: '好きなカテゴリー（いくつでも選択可）',
                      child: _buildCategorySection(),
                    ),

                    // --- 好きなこと（必須）---
                    _buildCard(
                      icon: Icons.favorite_rounded,
                      title: '好きなこと（必須）*',
                      child: _buildMultiLineField(
                        _hobbyController,
                        '好きなことを教えてください',
                        maxLength: 100,
                      ),
                    ),
                    // --- 最近ハマっていること（必須）---
                    _buildCard(
                      icon: Icons.local_fire_department_rounded,
                      title: '最近ハマっていること（必須）*',
                      child: _buildMultiLineField(
                        _recentInterestController,
                        '自由に入力してください（詳しく書くと会話が弾みやすくなります！）',
                        maxLength: 500,
                      ),
                    ),
                    // --- どんな友達が欲しい？（必須）---
                    _buildCard(
                      icon: Icons.group_rounded,
                      title: 'どんな友達が欲しい？（必須）*',
                      child: _buildMultiLineField(
                        _idealFriendController,
                        '例：一緒にカフェ巡りできる人、趣味のゲームを語れる人など',
                        maxLength: 300,
                      ),
                    ),
                    // --- 休日の過ごし方（任意）---
                    _buildCard(
                      icon: Icons.wb_sunny_rounded,
                      title: '休日の過ごし方（任意）',
                      child: _buildMultiLineField(
                        _holidayController,
                        '例：家でゆっくり映画を見る、友達とドライブに行くなど',
                        maxLength: 300,
                      ),
                    ),
                    // --- NGなこと・苦手なこと（任意）---
                    _buildCard(
                      icon: Icons.block_rounded,
                      title: 'NGなこと・苦手なこと（任意）',
                      child: _buildMultiLineField(
                        _ngController,
                        '例：タバコを吸う人はNG、体育会系のノリが苦手、など',
                        maxLength: 300,
                      ),
                    ),

                    // --- ライフスタイル・価値観シート（任意）---
                    _buildCard(
                      icon: Icons.checklist_rounded,
                      title: 'ライフスタイル・価値観シート（任意）',
                      child: _buildInlineValueSheet(),
                    ),
                  ],
                ),
              ),
      ),
    );
  }

  // --- UIパーツ ---

  // 💡 白い角丸のカード（左上にアイコン＋見出し）
  Widget _buildCard({
    required IconData icon,
    required String title,
    required Widget child,
  }) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 14),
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
              Icon(icon, size: 22, color: AppColors.point),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w900,
                    color: _kNavy,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          child,
        ],
      ),
    );
  }

  // 💡 左に項目名、右に入力欄を並べる1行
  Widget _buildLabeledRow(String label, Widget field) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 98,
            child: Text(
              label,
              style: const TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.bold,
                color: _kText,
              ),
            ),
          ),
          Expanded(child: field),
        ],
      ),
    );
  }

  // 入力欄の見た目（白い背景・うすい枠・角丸）
  InputDecoration _fieldDecoration({String? hint}) {
    return InputDecoration(
      hintText: hint,
      hintStyle: const TextStyle(fontSize: 13, color: _kHint),
      isDense: true,
      filled: true,
      fillColor: Colors.white,
      counterText: '', // 💡 文字数カウンター表示を非表示にする
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
      enabledBorder: _fieldBorder,
      border: _fieldBorder,
      focusedBorder: _fieldBorder.copyWith(
        borderSide: BorderSide(color: AppColors.point, width: 1.8),
      ),
    );
  }

  Widget _buildLocationControllerField() {
    return _buildTextField(
      _locationController,
      '居住地 *',
      Icons.location_on,
      maxLength: 50,
    );
  }

  Widget _buildImageSection() {
    return SizedBox(
      height: 100,
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        itemCount: 10,
        itemBuilder: (context, index) {
          final item = _displayImages[index];
          return Padding(
            padding: const EdgeInsets.only(right: 10),
            child: Stack(
              children: [
                GestureDetector(
                  onTap: () => _pickImage(index),
                  child: Container(
                    width: 92,
                    height: 92,
                    decoration: BoxDecoration(
                      color: AppColors.point.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(
                        color: AppColors.point.withValues(alpha: 0.25),
                      ),
                    ),
                    child: item == null
                        ? Icon(
                            Icons.add_a_photo_rounded,
                            color: AppColors.point.withValues(alpha: 0.7),
                          )
                        : ClipRRect(
                            borderRadius: BorderRadius.circular(18),
                            child: item is File
                                ? Image.file(item, fit: BoxFit.cover)
                                : Image.network(item, fit: BoxFit.cover),
                          ),
                  ),
                ),
                if (item != null)
                  Positioned(
                    top: 4,
                    right: 4,
                    child: GestureDetector(
                      onTap: () => _removeImage(index),
                      child: const CircleAvatar(
                        radius: 11,
                        backgroundColor: Colors.black54,
                        child: Icon(Icons.close, size: 14, color: Colors.white),
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  // 💡 選んだもの：青くぬって ✓ ／ 選んでいないもの：グレーの枠
  Widget _buildPill({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final Color point = AppColors.point;
    return Material(
      color: selected ? point : const Color(0xFFF1F3F6),
      shape: StadiumBorder(
        side: BorderSide(
          color: selected ? point : const Color(0xFFD5DBE3),
          width: 1.2,
        ),
      ),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (selected) ...[
                const Icon(Icons.check_rounded, size: 16, color: Colors.white),
                const SizedBox(width: 4),
              ],
              Flexible(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.bold,
                    color: selected ? Colors.white : _kText,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTagSection() {
    return Wrap(
      spacing: 8,
      runSpacing: 10,
      children: AppTags.allTags.map((tag) {
        final isSelected = _selectedTags.contains(tag);
        return _buildPill(
          label: tag,
          selected: isSelected,
          onTap: () {
            setState(() {
              // 💡 選択数の上限なし。同じタグが二重に追加されないようガードする
              if (isSelected) {
                _selectedTags.remove(tag);
              } else if (!_selectedTags.contains(tag)) {
                _selectedTags.add(tag);
              }
            });
          },
        );
      }).toList(),
    );
  }

  Widget _buildCategorySection() {
    return Wrap(
      spacing: 8,
      runSpacing: 10,
      children: kFavoriteCategories.map((category) {
        final isSelected = _selectedCategories.contains(category);
        return _buildPill(
          label: category,
          selected: isSelected,
          onTap: () {
            setState(() {
              if (isSelected) {
                _selectedCategories.remove(category);
              } else {
                // 💡 選択肢の並び順のまま保存する（マイページでも同じ順で並ぶ）
                _selectedCategories = kFavoriteCategories
                    .where(
                      (c) => c == category || _selectedCategories.contains(c),
                    )
                    .toList();
              }
            });
          },
        );
      }).toList(),
    );
  }

  Widget _buildTextField(
    TextEditingController controller,
    String label,
    IconData icon, {
    bool isNumber = false,
    int? maxLength,
  }) {
    return _buildLabeledRow(
      label,
      TextField(
        controller: controller,
        keyboardType: isNumber ? TextInputType.number : TextInputType.text,
        inputFormatters: isNumber
            ? [FilteringTextInputFormatter.digitsOnly]
            : null,
        maxLength: maxLength,
        style: const TextStyle(fontSize: 15, color: _kText),
        decoration: _fieldDecoration(),
      ),
    );
  }

  Widget _buildMultiLineField(
    TextEditingController controller,
    String hint, {
    int? maxLength,
  }) {
    return TextField(
      controller: controller,
      minLines: 3,
      maxLines: 6,
      maxLength: maxLength,
      style: const TextStyle(fontSize: 14.5, height: 1.5, color: _kText),
      decoration: _fieldDecoration(hint: hint),
    );
  }

  Widget _buildGenderRadioSection() {
    return _buildLabeledRow(
      '性別 *',
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: ['男性', '女性', 'その他'].map((gender) {
          return _buildPill(
            label: gender,
            selected: _selectedGender == gender,
            onTap: () => setState(() => _selectedGender = gender),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildInlineValueSheet() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: _valueSheetQuestions.keys.map((question) {
        final options = _valueSheetQuestions[question]!;
        final currentSelection = _myValues[question];

        return Padding(
          padding: const EdgeInsets.only(bottom: 16.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.check_circle_outline,
                    size: 16,
                    color: AppColors.point,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      question,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                        color: _kText,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: options.map((option) {
                  return _buildPill(
                    label: option,
                    selected: currentSelection == option,
                    // 💡 選択済みの項目をもう一度押したら解除する
                    onTap: () {
                      setState(() {
                        if (currentSelection == option) {
                          _myValues.remove(question);
                        } else {
                          _myValues[question] = option;
                        }
                      });
                    },
                  );
                }).toList(),
              ),
            ],
          ),
        );
      }).toList(),
    );
  }

  @override
  void dispose() {
    // 🔒 保存しなかった写真の一時ファイルも消す
    for (final f in _tempFiles) {
      _deleteQuietly(f);
    }
    _nameController.dispose();
    _bioController.dispose();
    _ageController.dispose();
    _locationController.dispose();
    _hobbyController.dispose();
    _recentInterestController.dispose();
    _idealFriendController.dispose();
    _holidayController.dispose();
    _schoolController.dispose();
    _workController.dispose();
    _ngController.dispose();
    super.dispose();
  }
}
