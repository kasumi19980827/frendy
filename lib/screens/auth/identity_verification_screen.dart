import 'dart:async';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:matching_app/constants/app_colors.dart';

class IdentityVerificationScreen extends StatefulWidget {
  const IdentityVerificationScreen({super.key});

  @override
  State<IdentityVerificationScreen> createState() =>
      _IdentityVerificationScreenState();
}

class _IdentityVerificationScreenState
    extends State<IdentityVerificationScreen> {
  User? get currentUser => FirebaseAuth.instance.currentUser;
  String get myId => currentUser?.uid ?? '';

  File? _imageFile;
  final ImagePicker _picker = ImagePicker();
  bool _isLoading = false;
  double? _uploadProgress; // 0.0〜1.0。アップロード中以外はnull

  String _verificationStatus = 'unsubmitted';
  String _rejectionReason = '';

  // 💡 ステータスの読み込み状態
  bool _isStatusLoading = true;
  bool _statusLoadFailed = false;
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _statusSub;
  // 🔒 非承認の理由は、本人しか読めない users/{自分}/private/verification にある
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _reasonSub;

  // 💡 身分証画像を格納するStorageバケット
  static const String _storageBucket =
      'gs://frendy-app-project.firebasestorage.app';

  // 💡 1人につき1枚だけ保存する（再提出のたびに上書きする）。
  //    提出のたびに別名で保存すると、古い身分証が溜まり続けて
  //    ストレージ代がかさむうえ、不要な個人情報を持ち続けることになるため
  static const String _verificationFileName = 'verification_image';

  // 💡 アップロード前に弾く上限ファイルサイズ（8MB）。Storageのルールでも同じ上限で弾く
  static const int _maxFileSizeBytes = 8 * 1024 * 1024;

  static const Duration _uploadTimeout = Duration(seconds: 60);
  static const Duration _networkTimeout = Duration(seconds: 20);

  // 💡 失敗直後の連続再送信を防ぐクールダウン（秒）
  static const int _resubmitCooldownSeconds = 10;

  Timer? _cooldownTimer;
  int _cooldownSeconds = 0;

  @override
  void initState() {
    super.initState();
    _listenVerificationStatus();
  }

  @override
  void dispose() {
    _cooldownTimer?.cancel();
    _statusSub?.cancel();
    _reasonSub?.cancel();
    // 🔒 端末に残った身分証の写真も消す
    _deleteLocalImage(_imageFile);
    super.dispose();
  }

  // ==========================================
  // 審査状況をリアルタイムで受け取る
  // ==========================================
  //    運営が承認・否認したら、画面を開いたままでもすぐに表示が切り替わる
  void _listenVerificationStatus() {
    _statusSub?.cancel();
    _reasonSub?.cancel();

    if (myId.isEmpty) {
      _isStatusLoading = false;
      _statusLoadFailed = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _showSnackBar('ログイン状態が確認できません。再ログインしてください。', Colors.redAccent);
      });
      return;
    }

    _statusSub = FirebaseFirestore.instance
        .collection('users')
        .doc(myId)
        .snapshots()
        .listen(
          (doc) {
            if (!mounted) return;
            final data = doc.data();
            final rawStatus = data?['ageVerified'];
            setState(() {
              _verificationStatus = rawStatus is String && rawStatus.isNotEmpty
                  ? rawStatus
                  : 'unsubmitted';
              _isStatusLoading = false;
              _statusLoadFailed = false;
            });
          },
          onError: (e) {
            debugPrint('ステータス取得エラー: $e');
            if (!mounted) return;
            setState(() {
              _isStatusLoading = false;
              _statusLoadFailed = true;
            });
          },
        );

    _reasonSub = FirebaseFirestore.instance
        .collection('users')
        .doc(myId)
        .collection('private')
        .doc('verification')
        .snapshots()
        .listen((doc) {
          if (!mounted) return;
          final raw = doc.data()?['rejectionReason'];
          setState(() => _rejectionReason = raw is String ? raw : '');
        }, onError: (e) => debugPrint('非承認の理由の取得エラー: $e'));
  }

  // 🔒 端末に一時保存された身分証の写真を消す（提出後・取り消し時・画面を閉じたとき）
  void _deleteLocalImage(File? file) {
    if (file == null) return;
    file.delete().catchError((Object e) {
      debugPrint('一時ファイルの削除エラー: $e');
      return file;
    });
  }

  void _retryLoadStatus() {
    setState(() {
      _isStatusLoading = true;
      _statusLoadFailed = false;
    });
    _listenVerificationStatus();
  }

  // ==========================================
  // 画像の選択
  // ==========================================
  Future<void> _pickImage(ImageSource source) async {
    try {
      final XFile? pickedFile = await _picker.pickImage(
        source: source,
        // 💡 身分証の文字（生年月日など）が読めなくならないよう、画質は高めに保つ
        imageQuality: 80,
        maxWidth: 1600,
        maxHeight: 1600,
      );
      if (pickedFile == null) return;

      final File file = File(pickedFile.path);

      final int fileSize = await file.length();
      if (fileSize > _maxFileSizeBytes) {
        _showSnackBar('ファイルサイズが大きすぎます（上限8MB）。別の写真をお試しください。', Colors.redAccent);
        return;
      }

      if (!mounted) return;
      final File? old = _imageFile;
      setState(() => _imageFile = file);
      _deleteLocalImage(old);
    } catch (e) {
      debugPrint('画像取得エラー: $e');
      _showSnackBar(
        '画像の取得に失敗しました。カメラ・写真へのアクセスが許可されているかご確認ください。',
        Colors.redAccent,
      );
    }
  }

  // 💡 ファイルの拡張子から、正しい画像の種類を判定する
  String _contentTypeFor(String path) {
    final String lower = path.toLowerCase();
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.heic') || lower.endsWith('.heif')) return 'image/heic';
    return 'image/jpeg';
  }

  // ==========================================
  // 提出
  // ==========================================
  Future<void> _submitVerification() async {
    if (_isLoading || _cooldownSeconds > 0) return;

    final File? imageFile = _imageFile;
    if (imageFile == null) {
      _showSnackBar('確認書類の写真を選択してください。', Colors.redAccent);
      return;
    }

    final user = currentUser;
    if (user == null) {
      _showErrorDialog(title: '認証エラー', message: 'ログイン情報が取得できません。再ログインしてください。');
      return;
    }
    final String uid = user.uid;
    final String storagePath = 'user_verifications/$uid/$_verificationFileName';

    setState(() {
      _isLoading = true;
      _uploadProgress = 0;
    });

    // ==========================================
    // STEP 1: Storage にアップロード
    // ==========================================
    StreamSubscription<TaskSnapshot>? progressSub;
    try {
      final Reference storageRef = FirebaseStorage.instanceFor(
        bucket: _storageBucket,
      ).ref().child(storagePath);

      // 💡 putFileはファイルを少しずつ送るので、画像全体をメモリに読み込まずに済む
      final UploadTask uploadTask = storageRef.putFile(
        imageFile,
        SettableMetadata(contentType: _contentTypeFor(imageFile.path)),
      );

      progressSub = uploadTask.snapshotEvents.listen((snapshot) {
        if (!mounted || snapshot.totalBytes == 0) return;
        setState(() {
          _uploadProgress = snapshot.bytesTransferred / snapshot.totalBytes;
        });
      });

      await uploadTask.timeout(
        _uploadTimeout,
        onTimeout: () {
          uploadTask.cancel();
          throw TimeoutException('アップロードがタイムアウトしました');
        },
      );

      // 💡 ダウンロードURLは取得しない・保存しない。
      //    ダウンロードURLは「知っている人なら誰でも見られる」URLなので、
      //    Firestoreに保存すると身分証が流出する原因になる
    } on TimeoutException {
      _handleSubmitFailure('通信状況が不安定なようです。電波の良い場所で、もう一度お試しください。');
      return;
    } catch (e) {
      debugPrint('Storageアップロードエラー: $e');
      _handleSubmitFailure('画像のアップロードに失敗しました。通信環境をご確認のうえ、もう一度お試しください。');
      return;
    } finally {
      await progressSub?.cancel();
    }

    // ==========================================
    // STEP 2: サーバーに提出を知らせる
    // ==========================================
    //    💡 審査状況（ageVerified）はアプリから書き換えられないようにしている。
    //       アプリから書けると、自分で「承認済み」にして年齢確認をすり抜けられてしまうため。
    //       サーバー（submitVerification）が画像の存在と形式を確認してから「審査中」にする
    try {
      if (mounted) setState(() => _uploadProgress = null);

      await FirebaseFunctions.instanceFor(region: 'asia-northeast1')
          .httpsCallable(
            'submitVerification',
            options: HttpsCallableOptions(timeout: _networkTimeout),
          )
          .call();

      _deleteLocalImage(imageFile);
      if (!mounted) return;
      setState(() {
        _verificationStatus = 'pending';
        _imageFile = null;
        _isLoading = false;
      });
      _showSnackBar('身分証を提出しました。確認完了までしばらくお待ちください。', Colors.green);
    } on FirebaseFunctionsException catch (e) {
      debugPrint('提出エラー: ${e.code} ${e.message}');
      _handleSubmitFailure(
        e.code == 'invalid-argument' || e.code == 'failed-precondition'
            ? (e.message ?? '送信中にエラーが発生しました。もう一度お試しください。')
            : '送信中にエラーが発生しました。もう一度お試しください。',
      );
    } on TimeoutException {
      _handleSubmitFailure('通信がタイムアウトしました。電波の良い場所で、もう一度お試しください。');
    } catch (e) {
      debugPrint('提出エラー: $e');
      _handleSubmitFailure('送信中にエラーが発生しました。もう一度お試しください。');
    }
  }

  void _handleSubmitFailure(String message) {
    if (!mounted) return;
    setState(() {
      _isLoading = false;
      _uploadProgress = null;
    });
    _showErrorDialog(title: '提出に失敗しました', message: message);
    _startCooldown();
  }

  // --- 再送信クールダウンの開始（連続リトライの抑止） ---
  void _startCooldown() {
    _cooldownTimer?.cancel();
    setState(() => _cooldownSeconds = _resubmitCooldownSeconds);

    _cooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      setState(() {
        if (_cooldownSeconds <= 1) {
          _cooldownSeconds = 0;
          timer.cancel();
        } else {
          _cooldownSeconds -= 1;
        }
      });
    });
  }

  void _showErrorDialog({required String title, required String message}) {
    if (!mounted) return;
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          title,
          style: const TextStyle(
            fontWeight: FontWeight.bold,
            color: Colors.redAccent,
          ),
        ),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text(
              'OK',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }

  void _showSnackBar(String message, Color bgColor) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: bgColor,
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    // 💡 PatternBackground はいつも同じ形で使う（着せ替えの背景を出す）
    return PopScope(
      // 💡 アップロード中に戻ると、提出が途中で止まってしまうため戻れないようにする
      canPop: !_isLoading,
      child: PatternBackground(
        child: Scaffold(
          backgroundColor: AppColors.scaffoldBg,
          appBar: AppBar(
            backgroundColor: AppColors.appbarBg,
            surfaceTintColor: Colors.transparent,
            scrolledUnderElevation: 0,
            elevation: 0,
            centerTitle: true,
            iconTheme: IconThemeData(color: AppColors.appbarText),
            automaticallyImplyLeading: !_isLoading,
            title: Text(
              '年齢確認・本人確認',
              style: TextStyle(
                color: AppColors.appbarText,
                fontWeight: FontWeight.bold,
                fontSize: 17,
              ),
            ),
          ),
          body: _buildBody(),
        ),
      ),
    );
  }

  Widget _buildBody() {
    if (_isLoading) return _buildLoadingView();

    if (_isStatusLoading) {
      return Center(child: CircularProgressIndicator(color: AppColors.point));
    }

    if (_statusLoadFailed) return _buildLoadErrorView();

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 40),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildStatusCard(),
          const SizedBox(height: 14),
          if (_verificationStatus == 'pending')
            _buildPendingInfo()
          else if (_verificationStatus == 'verified')
            _buildVerifiedInfo()
          else ...[
            // 未提出・否認（rejected）・想定外の値は、提出フォームを表示する
            _WhiteCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.shield_outlined,
                        size: 20,
                        color: AppColors.point,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '年齢確認のお願い',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w900,
                          color: AppColors.point,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    'Frendyは、安心・安全な友達作りのコミュニティを維持するため、18歳未満の方の利用を制限しています。メッセージの送信には、身分証による年齢確認が必須となります。',
                    style: TextStyle(fontSize: 14, color: _kText, height: 1.6),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            _buildGuidelineCard(),
            const SizedBox(height: 14),
            _buildImagePickerSection(),
            const SizedBox(height: 22),
            _buildSubmitButton(),
            if (_cooldownSeconds > 0) ...[
              const SizedBox(height: 12),
              Center(
                child: Text(
                  '再送信まで $_cooldownSeconds秒お待ちください',
                  style: const TextStyle(color: _kSubText, fontSize: 12),
                ),
              ),
            ],
            const SizedBox(height: 16),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: Text(
                '提出いただいた画像は年齢確認のみに使用し、運営の審査担当者以外が見ることはありません。確認が終わると、画像は自動で削除されます。',
                style: TextStyle(fontSize: 11, color: _kSubText, height: 1.5),
              ),
            ),
          ],
        ],
      ),
    );
  }

  // --- 読み込み失敗時 ---
  Widget _buildLoadErrorView() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: _WhiteCard(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.wifi_off_rounded, size: 48, color: _kSubText),
              const SizedBox(height: 16),
              const Text(
                '確認状況を読み込めませんでした。\n通信環境をご確認ください。',
                textAlign: TextAlign.center,
                style: TextStyle(color: _kText, height: 1.5),
              ),
              const SizedBox(height: 20),
              OutlinedButton(
                onPressed: _retryLoadStatus,
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.point,
                  side: BorderSide(color: AppColors.point, width: 1.5),
                  shape: const StadiumBorder(),
                ),
                child: const Text(
                  '再読み込み',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // --- アップロード中の進捗表示 ---
  Widget _buildLoadingView() {
    final double? progress = _uploadProgress;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(40),
        child: _WhiteCard(
          padding: const EdgeInsets.symmetric(vertical: 32, horizontal: 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 56,
                height: 56,
                child: CircularProgressIndicator(
                  color: AppColors.point,
                  value: progress != null && progress > 0 ? progress : null,
                ),
              ),
              const SizedBox(height: 16),
              Text(
                progress != null
                    ? 'アップロード中... ${(progress * 100).toStringAsFixed(0)}%'
                    : '送信中...',
                style: const TextStyle(color: _kText, fontSize: 13),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // --- UIパーツ群 ---

  Widget _buildStatusCard() {
    Color statusColor;
    String statusText;
    IconData statusIcon;

    switch (_verificationStatus) {
      case 'verified':
        statusColor = const Color(0xFF4CAF7D);
        statusText = '年齢確認 承認済み';
        statusIcon = Icons.verified;
        break;
      case 'pending':
        statusColor = const Color(0xFFF0A040);
        statusText = '身分証 確認中';
        statusIcon = Icons.hourglass_empty_rounded;
        break;
      case 'rejected':
        statusColor = Colors.redAccent;
        statusText = '確認書類 再提出のお願い';
        statusIcon = Icons.error_outline_rounded;
        break;
      default:
        statusColor = _kSubText;
        statusText = '年齢確認 未完了';
        statusIcon = Icons.gpp_maybe_rounded;
    }

    return _WhiteCard(
      padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 18),
      child: Column(
        children: [
          Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: statusColor.withValues(alpha: 0.12),
                  shape: BoxShape.circle,
                ),
                child: Icon(statusIcon, color: statusColor, size: 24),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  statusText,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w900,
                    color: statusColor,
                  ),
                ),
              ),
            ],
          ),
          if (_verificationStatus == 'rejected' &&
              _rejectionReason.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.redAccent.withValues(alpha: 0.06),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Text(
                '理由: $_rejectionReason',
                style: const TextStyle(
                  fontSize: 13,
                  color: Colors.redAccent,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildGuidelineCard() {
    Widget heading(IconData icon, String text) => Row(
      children: [
        Icon(icon, size: 18, color: AppColors.point),
        const SizedBox(width: 6),
        Text(
          text,
          style: const TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: 14,
            color: _kNavy,
          ),
        ),
      ],
    );

    return _WhiteCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          heading(Icons.badge_outlined, 'ご利用可能な確認書類（いずれか1つ）'),
          const SizedBox(height: 8),
          const Text(
            '・運転免許証\n'
            '・マイナンバーカード（表面のみ）\n'
            '・パスポート\n'
            '・在留カード / 特別永住者証明書',
            style: TextStyle(fontSize: 13, color: _kText, height: 1.6),
          ),
          const SizedBox(height: 14),
          heading(Icons.photo_camera_outlined, '撮影のポイント'),
          const SizedBox(height: 8),
          const Text(
            '・生年月日・書類の名称・発行者がはっきり読めるように撮影してください\n'
            '・光の反射や指で文字が隠れないようにしてください\n'
            '・マイナンバーカードの裏面（個人番号）は撮影しないでください',
            style: TextStyle(fontSize: 13, color: _kText, height: 1.6),
          ),
        ],
      ),
    );
  }

  Widget _buildImagePickerSection() {
    final Color point = AppColors.point;
    return Column(
      children: [
        Material(
          color: Colors.white.withValues(alpha: 0.94),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(26),
            side: BorderSide(color: point.withValues(alpha: 0.35), width: 1.5),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () {
              showModalBottomSheet(
                context: context,
                backgroundColor: Colors.white,
                shape: const RoundedRectangleBorder(
                  borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
                ),
                builder: (sheetContext) => SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ListTile(
                          leading: Icon(Icons.camera_alt, color: point),
                          title: const Text(
                            '写真を撮影する',
                            style: TextStyle(color: _kNavy),
                          ),
                          onTap: () {
                            Navigator.pop(sheetContext);
                            _pickImage(ImageSource.camera);
                          },
                        ),
                        ListTile(
                          leading: Icon(Icons.photo_library, color: point),
                          title: const Text(
                            'ライブラリから選択',
                            style: TextStyle(color: _kNavy),
                          ),
                          onTap: () {
                            Navigator.pop(sheetContext);
                            _pickImage(ImageSource.gallery);
                          },
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
            child: SizedBox(
              width: double.infinity,
              height: 200,
              child: _imageFile == null
                  ? Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Container(
                          width: 64,
                          height: 64,
                          decoration: BoxDecoration(
                            color: point.withValues(alpha: 0.12),
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            Icons.add_a_photo_rounded,
                            size: 30,
                            color: point,
                          ),
                        ),
                        const SizedBox(height: 12),
                        const Text(
                          '身分証の写真をアップロード',
                          style: TextStyle(
                            fontSize: 14,
                            color: _kNavy,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 4),
                        const Text(
                          'タップしてカメラ・写真を選択',
                          style: TextStyle(fontSize: 11, color: _kSubText),
                        ),
                      ],
                    )
                  : Image.file(
                      _imageFile!,
                      fit: BoxFit.contain,
                      width: double.infinity,
                    ),
            ),
          ),
        ),
        if (_imageFile != null) ...[
          const SizedBox(height: 8),
          TextButton.icon(
            onPressed: () {
              final File? old = _imageFile;
              setState(() => _imageFile = null);
              _deleteLocalImage(old);
            },
            icon: const Icon(Icons.delete, color: Colors.redAccent, size: 18),
            label: const Text(
              '写真を削除',
              style: TextStyle(color: Colors.redAccent),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSubmitButton() {
    final bool canSubmit =
        _imageFile != null && !_isLoading && _cooldownSeconds == 0;

    return SizedBox(
      width: double.infinity,
      height: 54,
      child: ElevatedButton(
        onPressed: canSubmit ? _submitVerification : null,
        style: ElevatedButton.styleFrom(
          backgroundColor: AppColors.point,
          foregroundColor: Colors.white,
          disabledBackgroundColor: Colors.white.withValues(alpha: 0.7),
          disabledForegroundColor: _kSubText,
          shape: const StadiumBorder(),
          elevation: 0,
        ),
        child: Text(
          _cooldownSeconds > 0 ? '再送信まで $_cooldownSeconds秒' : '身分証を提出して年齢確認する',
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
        ),
      ),
    );
  }

  Widget _buildPendingInfo() {
    return _WhiteCard(
      padding: const EdgeInsets.symmetric(vertical: 32, horizontal: 20),
      child: Column(
        children: [
          Container(
            width: 96,
            height: 96,
            decoration: BoxDecoration(
              color: const Color(0xFFF0A040).withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: const Icon(
              Icons.mark_email_read_outlined,
              size: 48,
              color: Color(0xFFF0A040),
            ),
          ),
          const SizedBox(height: 20),
          const Text(
            '現在、運営チームで確認中です',
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w900,
              color: _kNavy,
            ),
          ),
          const SizedBox(height: 12),
          const Text(
            '提出された身分証を順番に確認しております。\n'
            '通常、数分〜24時間以内に完了いたします。確認が完了すると、この画面も自動で「承認済み」に切り替わり、すべての機能がご利用可能になります。',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: _kText, height: 1.6),
          ),
          const SizedBox(height: 28),
          SizedBox(
            width: 160,
            height: 46,
            child: OutlinedButton(
              onPressed: () => Navigator.pop(context),
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.point,
                side: BorderSide(color: AppColors.point, width: 1.5),
                shape: const StadiumBorder(),
              ),
              child: const Text(
                '戻る',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildVerifiedInfo() {
    return _WhiteCard(
      padding: const EdgeInsets.symmetric(vertical: 32, horizontal: 20),
      child: Column(
        children: [
          Container(
            width: 96,
            height: 96,
            decoration: BoxDecoration(
              color: const Color(0xFF4CAF7D).withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: const Icon(
              Icons.gpp_good_rounded,
              size: 50,
              color: Color(0xFF4CAF7D),
            ),
          ),
          const SizedBox(height: 20),
          const Text(
            '年齢確認は完了しています',
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w900,
              color: _kNavy,
            ),
          ),
          const SizedBox(height: 12),
          const Text(
            'ご協力ありがとうございました！\n'
            '安心・安全なコミュニティ作りへのご協力に感謝いたします。\n\n'
            'Frendyのすべての機能をお楽しみください！',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: _kText, height: 1.6),
          ),
          const SizedBox(height: 28),
          SizedBox(
            width: 160,
            height: 46,
            child: ElevatedButton(
              onPressed: () => Navigator.pop(context),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.point,
                foregroundColor: Colors.white,
                elevation: 0,
                shape: const StadiumBorder(),
              ),
              child: const Text(
                '戻る',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ----------------------------------------------------------------------------
// 見た目の部品（ほかの画面とそろえる）
// ----------------------------------------------------------------------------
const Color _kNavy = Color(0xFF34507A); // 見出し・名前
const Color _kText = Color(0xFF4A5A70); // ふつうの文字
const Color _kSubText = Color(0xFF8295AE); // うすい文字
const List<BoxShadow> _kSoftShadow = [
  BoxShadow(color: Color(0x1A5B8FCF), blurRadius: 14, offset: Offset(0, 5)),
];

// 白い角丸カード（少し透けて、やわらかい影つき）
class _WhiteCard extends StatelessWidget {
  const _WhiteCard({
    required this.child,
    this.padding = const EdgeInsets.all(20),
  });

  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: padding,
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.94),
        borderRadius: BorderRadius.circular(26),
        boxShadow: _kSoftShadow,
      ),
      child: child,
    );
  }
}
