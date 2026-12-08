// functions/src/index.ts
// 他人のデータを書き換える操作と、課金プランで制限する読み取りはすべてここで行う。
import { createSign, randomBytes, randomUUID } from "crypto";
import { initializeApp } from "firebase-admin/app";
import { getAuth } from "firebase-admin/auth";
import {
  DocumentSnapshot,
  FieldPath,
  FieldValue,
  getFirestore,
  QueryDocumentSnapshot,
  Timestamp,
  Transaction,
} from "firebase-admin/firestore";
import { getStorage } from "firebase-admin/storage";
import { logger, setGlobalOptions } from "firebase-functions/v2";
import {
  onDocumentCreated,
  onDocumentUpdated,
  onDocumentWritten,
  onDocumentDeleted,
} from "firebase-functions/v2/firestore";
import { defineSecret } from "firebase-functions/params";
import { CallableRequest, HttpsError, onCall, onRequest } from "firebase-functions/v2/https";
import { onSchedule } from "firebase-functions/v2/scheduler";

initializeApp();
const db = getFirestore();

setGlobalOptions({ region: "asia-northeast1", maxInstances: 100 });

// 💡 App Check を必須にし、改造クライアントやスクリプトからの直接呼び出しを防ぐ
const OPTS = { enforceAppCheck: true };

const UID_RE = /^[A-Za-z0-9_-]{1,128}$/;
const PAGE_SIZE = 20;
const REQUIRED_MESSAGES = 4; // 友達申請に必要な「お互いの送信数」
const FOOTPRINT_THROTTLE_MS = 10 * 60 * 1000; // 同じ相手への足跡は10分に1回まで更新

// プランごとに「モザイクにする」対象
// 💡 料金プラン（2026年11月26日改定）
//   free     … 0円   ：トーク開始 月5人。足跡・いいねはモザイク
//   light    … 300円 ：トーク開始 月15人。足跡・いいねした人を見られる
//   premium  … 480円 ：トーク開始 無制限。足跡・いいね ＋ 検索でプロフィール優先表示
//   ※ standard（旧480円・月40人）は廃止。もし残っていればプレミアムと同じ扱い（無制限）
const LOCKED_PLANS: Record<"likedBy" | "footprints", string[]> = {
  likedBy: ["free"],
  footprints: ["free"],
};

// ---------------------------------------------------------------------------
// ヘルパー
// ---------------------------------------------------------------------------
function authUid(req: CallableRequest): string {
  const uid = req.auth?.uid;
  if (!uid) throw new HttpsError("unauthenticated", "ログインが必要です");
  return uid;
}

// 🔒 メールの確認が済んだ人だけ（Google・Apple は確認済みとして扱う）。
//    でたらめなメールで作った使い捨てアカウントから、いいね・足跡・申請などを
//    大量に送りつけられないようにする
function verifiedUid(req: CallableRequest): string {
  const uid = authUid(req);
  const token = req.auth?.token as Record<string, unknown> | undefined;
  const provider = (token?.firebase as Record<string, unknown> | undefined)?.sign_in_provider;
  const ok = token?.email_verified === true || provider === "google.com" || provider === "apple.com";
  if (!ok) {
    throw new HttpsError("permission-denied", "メールアドレスの確認を完了してください");
  }
  return uid;
}

function peerIdOf(req: CallableRequest, self: string): string {
  const v = (req.data as Record<string, unknown> | null)?.peerId;
  if (typeof v !== "string" || !UID_RE.test(v)) {
    throw new HttpsError("invalid-argument", "不正なユーザーIDです");
  }
  if (v === self) {
    throw new HttpsError("invalid-argument", "自分自身は指定できません");
  }
  return v;
}

const userRef = (uid: string) => db.collection("users").doc(uid);
const sub = (uid: string, name: string, peerId: string) =>
  userRef(uid).collection(name).doc(peerId);
const requestRef = (fromId: string, toId: string) =>
  db.collection("friend_requests").doc(`${fromId}_${toId}`);
// チャットルームIDは「小さいuid_大きいuid」（アプリ側の ([a, b]..sort()).join("_") と同じ）
const roomRef = (a: string, b: string) =>
  db.collection("chat_rooms").doc([a, b].sort().join("_"));

function summary(snap: DocumentSnapshot) {
  const d = snap.data() ?? {};
  const images = Array.isArray(d.imageUrls) ? d.imageUrls : [];
  return {
    name: typeof d.name === "string" ? d.name : "ユーザー",
    thumbnailUrl:
      typeof d.thumbnailUrl === "string"
        ? d.thumbnailUrl
        : typeof images[0] === "string"
          ? images[0]
          : "",
    gender: typeof d.gender === "string" ? d.gender : null,
  };
}

// ---------------------------------------------------------------------------
// 招待コードの発行（ユーザーごとに1つ、重複なし）
// 見間違えやすい文字（0/O, 1/I）を除いた32文字 × 8桁 ≒ 1兆通り
// （32文字ちょうどにすることで、乱数の偏りが出ないようにしている）
// ---------------------------------------------------------------------------
const INVITE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
const INVITE_LENGTH = 8;

function randomInviteCode(): string {
  const bytes = randomBytes(INVITE_LENGTH);
  let code = "";
  for (const b of bytes) code += INVITE_ALPHABET[b % INVITE_ALPHABET.length];
  return code;
}

export const getInviteCode = onCall(OPTS, async (req) => {
  const uid = authUid(req);
  const ownerRef = db.collection("invite_owners").doc(uid);

  const existing = await ownerRef.get();
  const existingCode = existing.get("code");
  if (typeof existingCode === "string") return { code: existingCode };

  // ほぼ起きないが、他人と同じコードになった場合は作り直す
  for (let attempt = 0; attempt < 5; attempt++) {
    const code = randomInviteCode();
    const codeRef = db.collection("invite_codes").doc(code);

    const issued = await db.runTransaction(async (tx) => {
      const [owner, codeSnap] = await tx.getAll(ownerRef, codeRef);
      const already = owner.get("code");
      if (typeof already === "string") return already; // 同時実行で先に発行済み
      if (codeSnap.exists) return null;

      const now = FieldValue.serverTimestamp();
      tx.create(codeRef, { uid, createdAt: now });
      tx.set(ownerRef, { code, createdAt: now });
      return code;
    });

    if (issued) return { code: issued };
  }
  throw new HttpsError("unavailable", "招待コードを発行できませんでした。もう一度お試しください");
});

// ---------------------------------------------------------------------------
// 友達申請の送信（条件はすべてサーバーで確認する）
// ---------------------------------------------------------------------------
export const sendFriendRequest = onCall(OPTS, async (req) => {
  const uid = verifiedUid(req);
  const peerId = peerIdOf(req, uid);

  const [me, peer, myBlock, peerBlock, friend, room, incoming] = await db.getAll(
    userRef(uid),
    userRef(peerId),
    sub(uid, "blocks", peerId),
    sub(peerId, "blocks", uid),
    sub(uid, "friends", peerId),
    roomRef(uid, peerId),
    requestRef(peerId, uid),
  );

  if (!peer.exists || myBlock.exists || peerBlock.exists) {
    throw new HttpsError("failed-precondition", "このユーザーには申請できません");
  }
  if (friend.exists) {
    throw new HttpsError("failed-precondition", "既に友達です");
  }

  const name = me.get("name");
  if (typeof name !== "string" || !name.trim() || name.trim() === "名前未設定") {
    throw new HttpsError("failed-precondition", "先にプロフィールで名前を設定してください");
  }

  // 💡 「お互い4通以上」の条件は改造アプリでも回避できないようサーバーで判定する
  const counts = (room.get("messageCountBy") ?? {}) as Record<string, unknown>;
  const myCount = typeof counts[uid] === "number" ? (counts[uid] as number) : 0;
  const peerCount = typeof counts[peerId] === "number" ? (counts[peerId] as number) : 0;
  if (myCount < REQUIRED_MESSAGES || peerCount < REQUIRED_MESSAGES) {
    throw new HttpsError(
      "failed-precondition",
      `お互いに${REQUIRED_MESSAGES}通以上やり取りすると申請できます`,
    );
  }

  if (incoming.exists) {
    throw new HttpsError(
      "failed-precondition",
      "相手から申請が届いています。友達タブから承認してください",
    );
  }

  try {
    // create() は既に存在すると失敗する → 重複申請を確実に防げる
    await requestRef(uid, peerId).create({
      fromId: uid,
      toId: peerId,
      status: "pending",
      createdAt: FieldValue.serverTimestamp(),
    });
  } catch (e) {
    if ((e as { code?: number }).code === 6) {
      throw new HttpsError("already-exists", "既に申請済みです");
    }
    throw e;
  }
  return { ok: true };
});

// ---------------------------------------------------------------------------
// メッセージが送られたときの処理（トークルームの情報をサーバーで更新する）
//
// ・lastMessage / lastMessageTime … トーク一覧に表示する最新メッセージ
// ・unreadCount.{相手}            … 相手の未読数を +1
// ・messageCountBy.{送信者}       … 友達申請の条件（お互い4通以上）の判定用
//
// 💡 以前はアプリがこれらを書き込んでいたため、改造アプリで
//    「相手の未読数を999にする」「送信数を水増しする」などができた。
//    サーバーで書き込むことで、改ざんできなくなる。
// ※ トリガーはまれに2回実行されることがあるため、件数は厳密ではない（判定用には十分）
// ---------------------------------------------------------------------------
const LAST_MESSAGE_PREVIEW_LENGTH = 100;

// ---------------------------------------------------------------------------
// メッセージを送った「人数」を数える（ポイント用）
// 💡 users/{uid}/messaged_peers/{相手} に「送ったことがある印」を1件だけ作り、
//    印が新しくできたときだけ人数を +1 する（トリガーが2回動いても二重に数えない）
// ※ 以前あった銀バッジ・金バッジの制度はなくした（すでに付いているバッジは表示しない）
// ---------------------------------------------------------------------------
// 💡 ポイント：新しい人に初めてメッセージを送ったら、1人につき +5pt
//    （バッジの人数と同じ「印」を使うので、同じ相手で二重にもらえない）
const TALK_POINTS = 5;


// ---------------------------------------------------------------------------
// 友達作り専用のための見張り（モデレーション）
//
//  ・はっきりした恋愛・出会い目的の言葉は firestore.rules で投稿自体を止めている
//  ・ここでは「すき間をあけて書く」などのすり抜けや、グレーな言葉を見つけて
//    moderation_flags に記録する（運営が Firebase コンソールで確認して対応する）
//  ※ 言葉のリストは lib/constants/ng_words.dart、firestore.rules と合わせること
// ---------------------------------------------------------------------------
const NG_STRONG = [
  "恋人募集", "恋人探し", "恋人候補", "恋人ほしい", "恋人欲しい",
  "彼氏募集", "彼女募集", "彼氏探し", "彼女探し", "彼氏候補", "彼女候補",
  "交際希望", "真剣交際", "交際相手募集", "結婚相手募集", "婚活", "恋活",
  "出会い目的", "出会い系", "セフレ", "ワンナイト",
  "パパ活", "ママ活", "援助交際", "援交", "大人の関係", "体の関係", "身体の関係", "ホ別",
];
// プロフィールにあったら「確認だけ」する言葉（自動では止めない）
const NG_SOFT = [
  "恋愛", "恋人", "彼氏", "彼女", "付き合", "デート", "交際", "結婚", "割り切り", "ホテル",
];
const PROFILE_TEXT_FIELDS = [
  "name", "bio", "hobby", "recentInterest", "idealFriend", "holidayActivity",
  "ngThings", "school", "work", "location",
];

// 判定用に文字をそろえる：全角英数→半角、カタカナ→ひらがな、空白・記号を除去、小文字化
function normalizeForCheck(text: string): string {
  return text
    .normalize("NFKC")
    .replace(/[ァ-ヶ]/g, (c) => String.fromCharCode(c.charCodeAt(0) - 0x60))
    .replace(/[\s　・･.,、。!！?？~〜ー\-_*＊/／|｜"'`()（）「」『』【】\[\]]/g, "")
    .toLowerCase();
}
const toHira = (w: string) => normalizeForCheck(w);
const NG_STRONG_N = NG_STRONG.map(toHira);
const NG_SOFT_N = NG_SOFT.map(toHira);

function findWords(text: string, words: string[], originals: string[]): string[] {
  const n = normalizeForCheck(text);
  return originals.filter((_, i) => n.includes(words[i]));
}

// 同じ対象は1件にまとめる（ドキュメントID固定で上書き）＝件数が膨らまない
async function writeFlag(
  id: string,
  data: Record<string, unknown>,
): Promise<void> {
  await db.collection("moderation_flags").doc(id).set(
    { ...data, status: "open", updatedAt: FieldValue.serverTimestamp() },
    { merge: true },
  );
}

// プロフィールが作成・更新されたら、文章の項目とタグを確認する
export const onUserProfileModeration = onDocumentWritten("users/{uid}", async (event) => {
  const after = event.data?.after;
  if (!after?.exists) return; // 退会
  const before = event.data?.before;

  // 💡 変わった項目だけ確認する（ログイン時刻の更新などでは何もしない）
  const hits: Record<string, { strong: string[]; soft: string[]; text: string }> = {};
  const fields = [...PROFILE_TEXT_FIELDS, "tags", "values"];
  for (const f of fields) {
    const raw = after.get(f);
    const prev = before?.exists ? before.get(f) : undefined;
    if (JSON.stringify(raw) === JSON.stringify(prev)) continue;
    // 💡 タグ（リスト）・価値観シート（{質問: 答え}）も文字にして確認する
    const text = Array.isArray(raw)
      ? raw.filter((t) => typeof t === "string").join(" ")
      : raw && typeof raw === "object"
        ? Object.entries(raw as Record<string, unknown>)
            .map(([k, v]) => `${k} ${typeof v === "string" ? v : ""}`).join(" ")
        : typeof raw === "string" ? raw : "";
    if (!text) continue;
    const strong = findWords(text, NG_STRONG_N, NG_STRONG);
    const soft = findWords(text, NG_SOFT_N, NG_SOFT);
    if (strong.length || soft.length) hits[f] = { strong, soft, text: text.slice(0, 300) };
  }
  if (Object.keys(hits).length === 0) return;

  const hasStrong = Object.values(hits).some((h) => h.strong.length > 0);
  try {
    await writeFlag(`profile_${event.params.uid}`, {
      type: "profile",
      userId: event.params.uid,
      level: hasStrong ? "high" : "check",
      hits,
      createdAt: FieldValue.serverTimestamp(),
    });
  } catch (e) {
    logger.error("profile moderation flag failed", { uid: event.params.uid, e });
  }
});


// ---------------------------------------------------------------------------
// 広場（掲示板）
//  ・コメントが増えたら・消えたら、話題の commentCount を数え直す
//    （アプリからは数字を書き換えられないので、ごまかしができない）
//  ・話題が消えたら、その下のコメントもまとめて消す
//  ・恋愛・出会い目的の言葉（すき間をあけた書き方など）を見つけたら運営に知らせる
// ---------------------------------------------------------------------------
export const onBoardCommentCreated = onDocumentCreated(
  "board_threads/{threadId}/board_comments/{commentId}",
  async (event) => {
    const snap = event.data;
    if (!snap) return;
    const { threadId, commentId } = event.params;
    const threadRef = db.collection("board_threads").doc(threadId);

    try {
      await threadRef.update({
        commentCount: FieldValue.increment(1),
        lastCommentAt: FieldValue.serverTimestamp(),
      });
    } catch (e) {
      // 話題が先に消されていた場合など。コメントだけ残らないように消す
      logger.warn("board: thread missing for comment", { threadId, commentId, e: String(e) });
      await snap.ref.delete().catch(() => undefined);
      return;
    }

    const text = snap.get("text");
    if (typeof text === "string") {
      const strong = findWords(text, NG_STRONG_N, NG_STRONG);
      if (strong.length > 0) {
        await writeFlag(`board_comment_${threadId}_${commentId}`, {
          type: "board_comment",
          userId: snap.get("authorId"),
          threadId,
          commentId,
          level: "high",
          words: strong,
          text: text.slice(0, 300),
          createdAt: FieldValue.serverTimestamp(),
        }).catch((e) => logger.error("board flag failed", { e: String(e) }));
      }
    }
  },
);

export const onBoardCommentDeleted = onDocumentDeleted(
  "board_threads/{threadId}/board_comments/{commentId}",
  async (event) => {
    const threadRef = db.collection("board_threads").doc(event.params.threadId);
    try {
      await db.runTransaction(async (tx) => {
        const t = await tx.get(threadRef);
        if (!t.exists) return; // 話題ごと消えた場合は何もしない
        const n = t.get("commentCount");
        tx.update(threadRef, { commentCount: Math.max(0, (typeof n === "number" ? n : 0) - 1) });
      });
    } catch (e) {
      logger.error("board: decrement failed", { e: String(e) });
    }
  },
);

export const onBoardThreadCreated = onDocumentCreated(
  "board_threads/{threadId}",
  async (event) => {
    const snap = event.data;
    if (!snap) return;
    const title = snap.get("title");
    if (typeof title !== "string") return;
    const strong = findWords(title, NG_STRONG_N, NG_STRONG);
    const soft = findWords(title, NG_SOFT_N, NG_SOFT);
    if (strong.length === 0 && soft.length === 0) return;
    await writeFlag(`board_thread_${event.params.threadId}`, {
      type: "board_thread",
      userId: snap.get("authorId"),
      threadId: event.params.threadId,
      level: strong.length > 0 ? "high" : "check",
      words: [...strong, ...soft],
      text: title.slice(0, 300),
      createdAt: FieldValue.serverTimestamp(),
    }).catch((e) => logger.error("board flag failed", { e: String(e) }));
  },
);

export const onBoardThreadDeleted = onDocumentDeleted(
  "board_threads/{threadId}",
  async (event) => {
    const ref = db.collection("board_threads").doc(event.params.threadId);
    try {
      // 話題のドキュメントはもう無いので、残ったコメントだけを消す
      await db.recursiveDelete(ref.collection("board_comments"));
    } catch (e) {
      logger.error("board: cleanup failed", { threadId: event.params.threadId, e: String(e) });
    }
  },
);

export const onMessageCreated = onDocumentCreated(
  "chat_rooms/{roomId}/messages/{messageId}",
  async (event) => {
    const msg = event.data;
    if (!msg) return;

    const senderId = msg.get("senderId");
    if (typeof senderId !== "string" || !UID_RE.test(senderId)) return;

    const members = event.params.roomId.split("_");
    if (members.length !== 2 || !members.includes(senderId)) return;
    const peerId = members[0] === senderId ? members[1] : members[0];

    const rawText = msg.get("text");

    // --- 友達作り専用：すり抜けた恋愛・出会い目的の言葉を見つけたら運営に知らせる ---
    if (typeof rawText === "string") {
      const strong = findWords(rawText, NG_STRONG_N, NG_STRONG);
      if (strong.length > 0) {
        try {
          await writeFlag(`message_${event.params.roomId}_${event.params.messageId}`, {
            type: "message",
            userId: senderId,
            roomId: event.params.roomId,
            messageId: event.params.messageId,
            level: "high",
            words: strong,
            text: rawText.slice(0, 300),
            createdAt: FieldValue.serverTimestamp(),
          });
        } catch (e) {
          logger.error("message moderation flag failed", { e });
        }
      }
    }

    const preview =
      typeof rawText === "string" ? rawText.slice(0, LAST_MESSAGE_PREVIEW_LENGTH) : "";
    const createdAt = msg.get("createdAt");
    const sentAt = createdAt instanceof Timestamp ? createdAt : Timestamp.now();

    const roomDoc = db.collection("chat_rooms").doc(event.params.roomId);

    const senderDoc = userRef(senderId);
    const markerDoc = sub(senderId, "messaged_peers", peerId);

    await db.runTransaction(async (tx) => {
      // 💡 トランザクションでは「読む」をすべて先に行う
      const [room, marker, sender] = await Promise.all([
        tx.get(roomDoc),
        tx.get(markerDoc),
        tx.get(senderDoc),
      ]);
      if (!room.exists) return; // 退会などでルームが消えている

      // --- この相手に初めてメッセージを送ったときだけ、人数とポイントを数える ---
      if (!marker.exists && sender.exists) {
        const prev = sender.get("messagedPeersCount");
        const count = (typeof prev === "number" ? prev : 0) + 1;
        const userUpdate: Record<string, unknown> = {
          messagedPeersCount: count,
          points: FieldValue.increment(TALK_POINTS), // 新しい人とトーク：+5pt
        };


        // peerId は、相手が退会したときに印を探して消すために入れておく
        tx.set(markerDoc, { peerId, createdAt: FieldValue.serverTimestamp() });
        tx.set(senderDoc, userUpdate, { merge: true });
      }

      const update: Record<string, unknown> = {
        messageCountBy: { [senderId]: FieldValue.increment(1) },
        unreadCount: { [peerId]: FieldValue.increment(1) },
      };

      // 💡 トリガーの実行順が前後しても、古いメッセージで上書きしない
      const current = room.get("lastMessageTime");
      if (!(current instanceof Timestamp) || current.toMillis() <= sentAt.toMillis()) {
        update.lastMessage = preview;
        update.lastMessageTime = sentAt;
        update.lastSenderId = senderId;
      }

      tx.set(roomDoc, update, { merge: true });
    });
  },
);

// ---------------------------------------------------------------------------
// 友達申請の承認
// ---------------------------------------------------------------------------
export const acceptFriendRequest = onCall(OPTS, async (req) => {
  const uid = verifiedUid(req);
  const requestId = (req.data as Record<string, unknown> | null)?.requestId;
  if (
    typeof requestId !== "string" ||
    requestId.length > 300 ||
    requestId.includes("/")
  ) {
    throw new HttpsError("invalid-argument", "不正な申請IDです");
  }

  const result = await db.runTransaction(async (tx) => {
    const reqDoc = db.collection("friend_requests").doc(requestId);
    const reqSnap = await tx.get(reqDoc);
    if (!reqSnap.exists) return "gone" as const;

    const r = reqSnap.data()!;
    // 💡 自分宛ての申請以外は承認できない（他人の申請を勝手に承認する攻撃を防ぐ）
    if (r.toId !== uid) {
      throw new HttpsError("permission-denied", "この申請は操作できません");
    }
    if (r.status !== "pending" || typeof r.fromId !== "string") {
      return "gone" as const;
    }
    const fromId: string = r.fromId;

    const [me, peer, myBlock, peerBlock] = await tx.getAll(
      userRef(uid),
      userRef(fromId),
      sub(uid, "blocks", fromId),
      sub(fromId, "blocks", uid),
    );

    if (!peer.exists || myBlock.exists || peerBlock.exists) {
      tx.delete(reqDoc);
      return "unavailable" as const;
    }

    const now = FieldValue.serverTimestamp();
    tx.set(sub(uid, "friends", fromId), { ...summary(peer), createdAt: now });
    tx.set(sub(fromId, "friends", uid), { ...summary(me), createdAt: now });
    tx.delete(reqDoc);
    tx.delete(requestRef(uid, fromId)); // 逆方向の申請も残さない
    return "ok" as const;
  });

  if (result === "gone") {
    throw new HttpsError("failed-precondition", "この申請は既に処理されています");
  }
  if (result === "unavailable") {
    throw new HttpsError("failed-precondition", "このユーザーとは友達になれません");
  }
  return { ok: true };
});

// ---------------------------------------------------------------------------
// 友達解除
// ---------------------------------------------------------------------------
export const removeFriend = onCall(OPTS, async (req) => {
  const uid = authUid(req);
  const peerId = peerIdOf(req, uid);

  const batch = db.batch();
  batch.delete(sub(uid, "friends", peerId));
  batch.delete(sub(peerId, "friends", uid));
  await batch.commit();
  return { ok: true };
});

// ---------------------------------------------------------------------------
// ブロック（関係データを双方向で掃除する）
// ---------------------------------------------------------------------------
export const blockUser = onCall(OPTS, async (req) => {
  const uid = authUid(req);
  const peerId = peerIdOf(req, uid);

  const [peer, room] = await db.getAll(userRef(peerId), roomRef(uid, peerId));
  if (!peer.exists) throw new HttpsError("not-found", "ユーザーが見つかりません");

  const now = FieldValue.serverTimestamp();
  const batch = db.batch();
  batch.set(sub(uid, "blocks", peerId), { createdAt: now });
  batch.set(sub(peerId, "blockedBy", uid), { createdAt: now });

  // 💡 チャットルームに印を付け、お互いのトーク一覧から消す
  if (room.exists) {
    batch.update(room.ref, { blockedBy: FieldValue.arrayUnion(uid) });
  }

  for (const [a, b] of [
    [uid, peerId],
    [peerId, uid],
  ]) {
    for (const col of ["friends", "likes", "likedBy", "footprints"]) {
      batch.delete(sub(a, col, b));
    }
    batch.delete(requestRef(a, b));
  }
  await batch.commit();
  return { ok: true };
});

// ---------------------------------------------------------------------------
// いいね（他画面から呼ぶ。相手側の likedBy はサーバーだけが書ける）
// ---------------------------------------------------------------------------
export const likeUser = onCall(OPTS, async (req) => {
  const uid = verifiedUid(req);
  const peerId = peerIdOf(req, uid);

  const [peer, b1, b2] = await db.getAll(
    userRef(peerId),
    sub(uid, "blocks", peerId),
    sub(peerId, "blocks", uid),
  );
  if (!peer.exists || b1.exists || b2.exists) {
    throw new HttpsError("failed-precondition", "このユーザーにはいいねできません");
  }
  // TODO: プランごとの1日あたりのいいね上限をここで判定する

  const now = FieldValue.serverTimestamp();
  const batch = db.batch();
  batch.set(sub(uid, "likes", peerId), { createdAt: now });
  batch.set(sub(peerId, "likedBy", uid), { createdAt: now });
  await batch.commit();
  return { ok: true };
});

// ---------------------------------------------------------------------------
// 足跡（ProfileDetailScreen 表示時に呼ぶ）
// ---------------------------------------------------------------------------
export const recordFootprint = onCall(OPTS, async (req) => {
  const uid = verifiedUid(req);
  const peerId = peerIdOf(req, uid);

  const [peer, b1, b2, existing] = await db.getAll(
    userRef(peerId),
    sub(uid, "blocks", peerId),
    sub(peerId, "blocks", uid),
    sub(peerId, "footprints", uid),
  );
  if (!peer.exists || b1.exists || b2.exists) return { ok: true }; // 理由は伝えない

  const last = existing.get("createdAt") as Timestamp | undefined;
  if (last && Date.now() - last.toMillis() < FOOTPRINT_THROTTLE_MS) {
    return { ok: true };
  }
  await sub(peerId, "footprints", uid).set({
    createdAt: FieldValue.serverTimestamp(),
    // 💡 退会時に「自分が他人に付けた足跡」を探して消せるよう、訪問者IDも保存する
    visitorId: uid,
  });
  return { ok: true };
});

// ---------------------------------------------------------------------------
// いいねの取り消し
// ---------------------------------------------------------------------------
export const unlikeUser = onCall(OPTS, async (req) => {
  const uid = authUid(req);
  const peerId = peerIdOf(req, uid);

  const batch = db.batch();
  batch.delete(sub(uid, "likes", peerId));
  batch.delete(sub(peerId, "likedBy", uid));
  await batch.commit();
  return { ok: true };
});

// ---------------------------------------------------------------------------
// ブロックの解除
// ---------------------------------------------------------------------------
export const unblockUser = onCall(OPTS, async (req) => {
  const uid = authUid(req);
  const peerId = peerIdOf(req, uid);

  const [room, peer] = await db.getAll(roomRef(uid, peerId), userRef(peerId));
  const batch = db.batch();
  batch.delete(sub(uid, "blocks", peerId));
  batch.delete(sub(peerId, "blockedBy", uid));
  // 自分が付けたブロックの印だけ外す（相手からのブロックは残る）
  if (room.exists) {
    batch.update(room.ref, { blockedBy: FieldValue.arrayRemove(uid) });
  }
  // ⚠️ 移行用：古い方式（users ドキュメントの配列）のブロックも外す
  batch.set(userRef(uid), { blocks: FieldValue.arrayRemove(peerId) }, { merge: true });
  if (peer.exists) {
    batch.update(peer.ref, { blockedBy: FieldValue.arrayRemove(uid) });
  }
  await batch.commit();
  return { ok: true };
});

// ---------------------------------------------------------------------------
// 新規トーク開始の月間上限
// 💡 回数はクライアントから書き換えられない talk_quotas に保存する
//    （以前は自分の users ドキュメントにあり、自分で0に戻せば上限を無視できた）
// ---------------------------------------------------------------------------
// 💡 月に新しくトークを始められる人数（ここにないプラン＝premium は無制限）
const TALK_LIMITS: Record<string, number> = { free: 5, light: 15 };

function talkLimitOf(plan: unknown): number | null {
  const p = typeof plan === "string" ? plan : "free";
  return p in TALK_LIMITS ? TALK_LIMITS[p] : null;
}

// 💡 今の時点で有効なプラン。
//    無料体験（planSource = "trial"）の期限が過ぎていれば、体験前のプランとして扱う。
//    期限切れを元に戻すスケジュール関数は1時間ごとなので、その間もずれないようにする
function effectivePlan(user: DocumentSnapshot): string {
  const raw = user.get("plan");
  const plan = typeof raw === "string" ? raw : "free";
  if (user.get("planSource") !== "trial") return plan;
  const expires = user.get("planExpiresAt");
  if (expires instanceof Timestamp && expires.toMillis() > Date.now()) return plan;
  const before = user.get("planBeforeTrial");
  return typeof before === "string" ? before : "free";
}

// 月の区切りは日本時間で判定する
function currentPeriodJst(): string {
  const d = new Date(Date.now() + 9 * 60 * 60 * 1000);
  return `${d.getUTCFullYear()}-${String(d.getUTCMonth() + 1).padStart(2, "0")}`;
}

const quotaRef = (uid: string) => db.collection("talk_quotas").doc(uid);

function usedThisMonth(snap: DocumentSnapshot): number {
  const count = snap.get("count");
  return snap.get("period") === currentPeriodJst() && typeof count === "number" ? count : 0;
}

function isNameMissing(me: DocumentSnapshot): boolean {
  const name = me.get("name");
  if (typeof name !== "string") return true;
  const t = name.trim();
  return !t || t === "名前未設定" || t === "ユーザー";
}

// ---------------------------------------------------------------------------
// プロフィール画面の表示に必要な状態をまとめて返す
// （相手が自分をブロックしているかは「やり取りできるか」だけを返し、詳細は伝えない）
// ---------------------------------------------------------------------------
export const getProfileState = onCall(OPTS, async (req) => {
  const uid = verifiedUid(req);
  const peerId = peerIdOf(req, uid);

  const [me, peer, myBlock, peerBlock, room, quota] = await db.getAll(
    userRef(uid),
    userRef(peerId),
    sub(uid, "blocks", peerId),
    sub(peerId, "blocks", uid),
    roomRef(uid, peerId),
    quotaRef(uid),
  );

  return {
    peerExists: peer.exists,
    iBlocked: myBlock.exists,
    canInteract: peer.exists && !myBlock.exists && !peerBlock.exists,
    hasChatHistory: room.exists,
    nameMissing: isNameMissing(me),
    monthlyLimit: talkLimitOf(effectivePlan(me)), // null = 無制限
    monthlyUsed: usedThisMonth(quota),
  };
});

// ---------------------------------------------------------------------------
// トーク開始（新しい相手なら月間の枠を1つ使い、トークルームを作る）
// すでにルームがある相手なら、枠は使わない
// ---------------------------------------------------------------------------
export const startTalk = onCall(OPTS, async (req) => {
  const uid = verifiedUid(req);
  const peerId = peerIdOf(req, uid);
  const room = roomRef(uid, peerId);

  const consumed = await db.runTransaction(async (tx) => {
    const [me, peer, myBlock, peerBlock, roomSnap, quota] = await tx.getAll(
      userRef(uid),
      userRef(peerId),
      sub(uid, "blocks", peerId),
      sub(peerId, "blocks", uid),
      room,
      quotaRef(uid),
    );

    if (!peer.exists || myBlock.exists || peerBlock.exists) {
      throw new HttpsError("failed-precondition", "このユーザーとはやり取りできません");
    }
    // 利用停止中のユーザー（自分・相手とも）とは新しくトークを始められない
    if (me.get("isBanned") === true) {
      throw new HttpsError("permission-denied", "現在、アカウントの利用が制限されています");
    }
    if (peer.get("isBanned") === true) {
      throw new HttpsError("failed-precondition", "このユーザーとはやり取りできません");
    }
    if (isNameMissing(me)) {
      throw new HttpsError("failed-precondition", "先にプロフィールで名前を設定してください");
    }
    if (roomSnap.exists) return false; // 以前に話したことがある相手

    const limit = talkLimitOf(effectivePlan(me));
    if (limit !== null) {
      const used = usedThisMonth(quota);
      if (used >= limit) {
        throw new HttpsError(
          "resource-exhausted",
          `今月のトーク開始上限（${limit}人）に達しました`,
          { limit },
        );
      }
      tx.set(quotaRef(uid), { period: currentPeriodJst(), count: used + 1 });
    }

    tx.create(room, {
      users: [uid, peerId].sort(),
      lastMessage: "",
      lastMessageTime: null, // メッセージが届くまでトーク一覧には出ない
      createdAt: FieldValue.serverTimestamp(),
    });
    return limit !== null;
  });

  return { roomId: room.id, consumed };
});

// ---------------------------------------------------------------------------
// 退会（アカウントと関連データの完全削除）
//
// 他人のデータ（相手の友達一覧・いいね一覧など）から自分を消す処理は、
// アプリからは権限上できないため、すべてサーバーで行う。
// 途中で失敗しても、もう一度呼べば続きから削除できる（何度呼んでも安全）。
// ---------------------------------------------------------------------------
const STORAGE_BUCKET = "frendy-app-project.firebasestorage.app";
const BATCH_LIMIT = 300;

// 自分のサブコレクション → 相手側で対になるサブコレクション
const PAIRED_COLLECTIONS: Array<[string, string]> = [
  ["friends", "friends"],
  ["likes", "likedBy"],
  ["likedBy", "likes"],
  ["blocks", "blockedBy"],
  ["blockedBy", "blocks"],
];

// ⚠️ 移行用：旧方式で users ドキュメントの配列に入っている自分のID
const LEGACY_ARRAY_FIELDS = ["friends", "likes", "likedBy", "blockedBy", "footprints"];

// 1ステップが失敗しても、他の削除は続ける（失敗はログに残す）
async function safeStep(name: string, uid: string, fn: () => Promise<void>) {
  try {
    await fn();
  } catch (e) {
    logger.error(`退会処理の一部に失敗: ${name}`, { uid, error: String(e) });
  }
}

export const deleteAccount = onCall(
  { ...OPTS, timeoutSeconds: 540, memory: "512MiB" },
  async (req) => {
    const uid = authUid(req);
    const me = userRef(uid);
    const writer = db.bulkWriter();

    // 1. 相手側に残っている「自分」を消す（相手の友達一覧・いいねされた一覧など）
    for (const [myCol, theirCol] of PAIRED_COLLECTIONS) {
      await safeStep(`相手側の${theirCol}`, uid, async () => {
        let last: QueryDocumentSnapshot | undefined;
        for (;;) {
          let q = me.collection(myCol).orderBy(FieldPath.documentId()).select().limit(BATCH_LIMIT);
          if (last) q = q.startAfter(last);
          const snap = await q.get();
          if (snap.empty) break;
          for (const doc of snap.docs) writer.delete(sub(doc.id, theirCol, uid));
          last = snap.docs[snap.docs.length - 1];
          await writer.flush();
        }
      });
    }

    // 2. 自分が他人に付けた足跡を消す
    await safeStep("付けた足跡", uid, async () => {
      for (let round = 0; round < 1000; round++) {
        const snap = await db
          .collectionGroup("footprints")
          .where("visitorId", "==", uid)
          .select()
          .limit(BATCH_LIMIT)
          .get();
        if (snap.empty) break;
        for (const doc of snap.docs) writer.delete(doc.ref);
        await writer.flush();
      }
    });

    // 2-2. 他人の「メッセージを送ったことがある相手」の印から自分を消す（限定バッジ用）
    //      ※ 相手のバッジや人数はそのまま（一度もらったバッジは取り上げない）
    await safeStep("メッセージ相手の印", uid, async () => {
      for (let round = 0; round < 1000; round++) {
        const snap = await db
          .collectionGroup("messaged_peers")
          .where("peerId", "==", uid)
          .select()
          .limit(BATCH_LIMIT)
          .get();
        if (snap.empty) break;
        for (const doc of snap.docs) writer.delete(doc.ref);
        await writer.flush();
      }
    });

    // 2-3. 広場：自分が書いたコメントと、自分が作った話題（ついたコメントごと）を消す
    await safeStep("広場のコメント", uid, async () => {
      for (let round = 0; round < 1000; round++) {
        const snap = await db
          .collectionGroup("board_comments")
          .where("authorId", "==", uid)
          .select()
          .limit(BATCH_LIMIT)
          .get();
        if (snap.empty) break;
        for (const doc of snap.docs) writer.delete(doc.ref);
        await writer.flush();
      }
    });
    await safeStep("広場の話題", uid, async () => {
      for (let round = 0; round < 1000; round++) {
        const snap = await db
          .collection("board_threads")
          .where("authorId", "==", uid)
          .select()
          .limit(50)
          .get();
        if (snap.empty) break;
        // recursiveDelete：話題と、その下のコメントをまとめて消す
        for (const doc of snap.docs) await db.recursiveDelete(doc.ref);
      }
    });

    // 3. ⚠️ 移行用：旧方式の配列から自分のIDを取り除く
    for (const field of LEGACY_ARRAY_FIELDS) {
      await safeStep(`旧配列 ${field}`, uid, async () => {
        for (let round = 0; round < 1000; round++) {
          const snap = await db
            .collection("users")
            .where(field, "array-contains", uid)
            .select()
            .limit(BATCH_LIMIT)
            .get();
          if (snap.empty) break;
          for (const doc of snap.docs) {
            writer.update(doc.ref, { [field]: FieldValue.arrayRemove(uid) });
          }
          await writer.flush();
        }
      });
    }

    // 4. 友達申請（送った・受け取った）を消す
    for (const field of ["fromId", "toId"]) {
      await safeStep(`友達申請 ${field}`, uid, async () => {
        for (let round = 0; round < 1000; round++) {
          const snap = await db
            .collection("friend_requests")
            .where(field, "==", uid)
            .select()
            .limit(BATCH_LIMIT)
            .get();
          if (snap.empty) break;
          for (const doc of snap.docs) writer.delete(doc.ref);
          await writer.flush();
        }
      });
    }

    // 5. 自分が参加しているトークルームを、メッセージごと消す
    await safeStep("トークルーム", uid, async () => {
      for (let round = 0; round < 1000; round++) {
        const snap = await db
          .collection("chat_rooms")
          .where("users", "array-contains", uid)
          .select()
          .limit(50)
          .get();
        if (snap.empty) break;
        for (const doc of snap.docs) await db.recursiveDelete(doc.ref);
      }
    });

    // 6. 招待コード・連投制限の記録を消す
    await safeStep("招待コード", uid, async () => {
      const ownerRef = db.collection("invite_owners").doc(uid);
      const owner = await ownerRef.get();
      const code = owner.get("code");
      if (typeof code === "string") writer.delete(db.collection("invite_codes").doc(code));
      writer.delete(ownerRef);
      writer.delete(db.collection("rate_limits").doc(uid));
      writer.delete(quotaRef(uid));
      // 💡 年齢確認の提出記録（画像の保存場所や確認用リンクを含む）も削除する。
      //    プライバシーポリシーの「退会時に本人確認書類を削除する」と内容をそろえるため
      writer.delete(db.collection("verification_requests").doc(uid));
      // 招待された記録（自分が招待された側）を消す
      writer.delete(db.collection("invites").doc(uid));
      await writer.flush();

      // 自分が招待した人の記録からは、自分のIDだけを消す
      // （招待された人は、年齢確認が済めば特典を受け取れるようにしておく）
      const invited = await db
        .collection("invites")
        .where("inviterUid", "==", uid)
        .select()
        .limit(1000)
        .get();
      for (const doc of invited.docs) {
        writer.update(doc.ref, { inviterUid: FieldValue.delete(), inviterDeleted: true });
      }
      await writer.flush();
    });

    // 6-2. 仲良しの通知の記録（自分が送った・自分に送られた）を消す
    for (const field of ["uid", "peerId"]) {
      await safeStep(`仲良しの通知 ${field}`, uid, async () => {
        for (let round = 0; round < 100; round++) {
          const snap = await db
            .collection("bestie_notices")
            .where(field, "==", uid)
            .select()
            .limit(BATCH_LIMIT)
            .get();
          if (snap.empty) break;
          for (const doc of snap.docs) writer.delete(doc.ref);
          await writer.flush();
        }
      });
    }

    await writer.close();

    // 7. 画像（プロフィール写真・本人確認書類）を消す
    const bucket = getStorage().bucket(STORAGE_BUCKET);
    // 7-2. ふたりのノート：自分が入っているノートの記録と、相手の写真も消す
    await safeStep("ふたりのノート", uid, async () => {
      const notes = await db
        .collection("bestie_notes")
        .where("members", "array-contains", uid)
        .limit(500)
        .get();
      for (const doc of notes.docs) {
        const members = doc.get("members");
        if (Array.isArray(members)) {
          for (const m of members) {
            if (typeof m === "string" && m !== uid && UID_RE.test(m)) {
              await bucket
                .deleteFiles({ prefix: `bestie_photos/${m}/${doc.id}/`, force: true })
                .catch(() => undefined);
            }
          }
        }
        await db.recursiveDelete(doc.ref);
      }
    });

    for (const prefix of [
      `user_images/${uid}/`,
      `user_verifications/${uid}/`,
      `bestie_photos/${uid}/`,
    ]) {
      await safeStep(`Storage ${prefix}`, uid, async () => {
        await bucket.deleteFiles({ prefix, force: true });
      });
    }

    // 8. 自分の users ドキュメントを、サブコレクション（友達・いいね等）ごと消す
    //    ※ ここは必ず成功させる（失敗したらエラーを返し、アプリから再実行してもらう）
    await db.recursiveDelete(me);

    // 9. 最後にログインアカウントを消す
    try {
      await getAuth().deleteUser(uid);
    } catch (e) {
      if ((e as { code?: string }).code !== "auth/user-not-found") throw e;
    }

    // 通報（reports）とご意見（opinions）は、運営の対応記録として残す。
    // ※ プライバシーポリシーに「通報・お問い合わせの記録は一定期間保管する」旨を記載すること
    return { ok: true };
  },
);

// ---------------------------------------------------------------------------
// いいねされた／足跡の取得（プラン判定はサーバーで行い、
// ロック中は相手のIDも名前も画像も返さない）
// ---------------------------------------------------------------------------
export const getInbox = onCall(OPTS, async (req) => {
  const uid = verifiedUid(req);
  const data = (req.data ?? {}) as Record<string, unknown>;
  const type = data.type;
  if (type !== "likedBy" && type !== "footprints") {
    throw new HttpsError("invalid-argument", "不正な種別です");
  }

  // 💡 plan はルールでクライアントから書き換え不可にしている前提
  const me = await userRef(uid).get();
  const plan = effectivePlan(me);
  const locked = LOCKED_PLANS[type].includes(plan);

  const col = userRef(uid).collection(type);
  let q = col.orderBy("createdAt", "desc").limit(PAGE_SIZE);

  const cursor = data.cursor;
  if (cursor !== undefined && cursor !== null) {
    if (typeof cursor !== "string" || !/^\d{1,12}\.\d{1,9}$/.test(cursor)) {
      throw new HttpsError("invalid-argument", "不正なカーソルです");
    }
    const [s, n] = cursor.split(".").map(Number);
    q = q.startAfter(new Timestamp(s, n));
  }

  const [page, countSnap] = await Promise.all([
    q.get(),
    cursor ? Promise.resolve(null) : col.count().get(),
  ]);

  const total = countSnap ? countSnap.data().count : null;
  const lastDoc = page.docs[page.docs.length - 1];
  const lastTs = lastDoc?.get("createdAt") as Timestamp | undefined;
  const nextCursor =
    page.size === PAGE_SIZE && lastTs
      ? `${lastTs.seconds}.${lastTs.nanoseconds}`
      : null;

  if (locked) {
    return { locked: true, total, items: page.docs.map(() => ({})), nextCursor };
  }

  const profiles = page.empty
    ? []
    : await db.getAll(...page.docs.map((d) => userRef(d.id)));
  const items = profiles
    .filter((p) => p.exists)
    .map((p) => ({ id: p.id, ...summary(p) }));

  return { locked: false, total, items, nextCursor };
});

// ---------------------------------------------------------------------------
// 年齢確認書類の提出
// 💡 審査状況（ageVerified）はサーバーだけが書き換える。
//    アプリから書けると、自分で「承認済み」にして年齢確認をすり抜けられてしまう。
//    画像は先にアプリから Storage にアップロードし、ここで存在と形式を確認する。
// ---------------------------------------------------------------------------
const VERIFICATION_MAX_BYTES = 8 * 1024 * 1024;

export const submitVerification = onCall(OPTS, async (req) => {
  const uid = authUid(req);
  const imagePath = `user_verifications/${uid}/verification_image`;
  const file = getStorage().bucket(STORAGE_BUCKET).file(imagePath);

  const [exists] = await file.exists();
  if (!exists) {
    throw new HttpsError("failed-precondition", "画像が見つかりません。もう一度アップロードしてください");
  }

  const [meta] = await file.getMetadata();
  const size = Number(meta.size ?? 0);
  const contentType = String(meta.contentType ?? "");
  if (size <= 0 || size > VERIFICATION_MAX_BYTES || !contentType.startsWith("image/")) {
    throw new HttpsError("invalid-argument", "画像の形式または大きさが正しくありません");
  }

  const me = await userRef(uid).get();
  if (me.get("ageVerified") === "verified") return { status: "verified" };

  // 💡 運営が書類を確認するためのリンク（Google Cloud コンソールの画面）。
  //    プロジェクトの管理者としてログインしている人しか開けないので、
  //    リンクが他人に見られても画像は見られない。
  const projectId = process.env.GCLOUD_PROJECT ?? "frendy-app-project";
  const reviewUrl =
    `https://console.cloud.google.com/storage/browser/_details/${STORAGE_BUCKET}/${imagePath}` +
    `?project=${projectId}`;

  const now = FieldValue.serverTimestamp();
  const batch = db.batch();
  batch.set(db.collection("verification_requests").doc(uid), {
    imagePath,
    size,
    contentType,
    reviewUrl,
    status: "pending",
    submittedAt: now,
  });
  batch.set(
    userRef(uid),
    {
      ageVerified: "pending",
      // 💡 Firestore コンソールは項目を名前順に並べるので、
      //    「ageVerified」で始まる名前にすると ageVerified のすぐ下に表示される。
      //    運営以外が開いても画像は見られない（管理者ログインが必要なページ）。
      ageVerifiedReviewUrl: reviewUrl,
      verificationSubmittedAt: now,
      // 🔒 非承認の理由は、本人しか読めない private/verification に置く（ここからは消す）
      verificationRejectionReason: FieldValue.delete(),
      // 以前のバージョンで保存していた、誰でも見られる身分証のURLを消す
      verificationImageUrl: FieldValue.delete(),
    },
    { merge: true },
  );
  batch.set(
    userRef(uid).collection("private").doc("verification"),
    { rejectionReason: FieldValue.delete(), updatedAt: now },
    { merge: true },
  );
  await batch.commit();
  return { status: "pending" };
});


// ===========================================================================
// 身分証画像の自動削除
//
//  ・運営が年齢確認の結果（承認 verified／非承認 rejected）を users.ageVerified に
//    書き込んだ瞬間に、Storage の身分証画像を削除する
//  ・あわせて、画像を開くためのリンク（ageVerifiedReviewUrl・reviewUrl）も消す
//  ・念のため1日1回、消し忘れた画像がないか見回りをする（下の cleanupVerificationImages）
//
// 💡 なぜ消すのか
//    身分証は、生年月日・住所・顔写真が入った、いちばん大切な個人情報。
//    確認が終わったら持っておく必要がないので、すぐに消すのが一番安全
//    （もし情報が漏れる事故が起きても、手元になければ漏れようがない）。
//
// ⚠️ 運営の注意
//    「承認」「非承認」を書き込むと、その瞬間に画像は消えて見られなくなる。
//    必ず画像を確認し終わってから、ageVerified を書き換えること。
// ===========================================================================
const VERIFICATION_PREFIX = "user_verifications/";

async function deleteVerificationImage(uid: string, result: string): Promise<void> {
  const bucket = getStorage().bucket(STORAGE_BUCKET);
  // フォルダごと消す（再提出で名前が違うファイルが残っていても全部消える）
  await bucket.deleteFiles({ prefix: `${VERIFICATION_PREFIX}${uid}/`, force: true });

  const now = FieldValue.serverTimestamp();
  const batch = db.batch();
  batch.set(
    db.collection("verification_requests").doc(uid),
    {
      status: result,
      reviewedAt: now,
      imageDeletedAt: now,
      reviewUrl: FieldValue.delete(),
      imagePath: FieldValue.delete(),
    },
    { merge: true },
  );
  // 💡 ageVerified は変えない（変えるとこの処理がもう一度動いてしまうため）
  batch.set(
    userRef(uid),
    { ageVerifiedReviewUrl: FieldValue.delete() },
    { merge: true },
  );
  await batch.commit();
}

export const onVerificationReviewed = onDocumentUpdated("users/{uid}", async (event) => {
  // 🔒 運営が users/{uid} に書いた「非承認の理由」は、ほかのユーザーからも見えてしまう
  //    （理由に「18歳未満」などが入ると、年齢がわかってしまう）。
  //    本人しか読めない private/verification に移して、users からは消す
  const reason = event.data?.after.get("verificationRejectionReason");
  if (typeof reason === "string" && reason !== "") {
    try {
      const batch = db.batch();
      batch.set(
        userRef(event.params.uid).collection("private").doc("verification"),
        { rejectionReason: reason.slice(0, 500), updatedAt: FieldValue.serverTimestamp() },
        { merge: true },
      );
      batch.update(userRef(event.params.uid), {
        verificationRejectionReason: FieldValue.delete(),
      });
      await batch.commit();
    } catch (e) {
      logger.error("非承認の理由の移動に失敗", { uid: event.params.uid, error: String(e) });
    }
  }

  const before = event.data?.before.get("ageVerified");
  const after = event.data?.after.get("ageVerified");
  // 結果が「承認」か「非承認」に変わったときだけ動く
  if (before === after) return;
  if (after !== "verified" && after !== "rejected") return;

  try {
    await deleteVerificationImage(event.params.uid, after);
    logger.info("身分証画像を削除しました", { uid: event.params.uid, result: after });
  } catch (e) {
    // 失敗しても、1日1回の見回りでもう一度消す
    logger.error("身分証画像の削除に失敗（見回りで再実行します）", {
      uid: event.params.uid,
      error: String(e),
    });
  }
});

// ---------------------------------------------------------------------------
// 見回り（毎日 午前4時）：消し忘れた身分証画像を削除する
//  ・年齢確認が終わっている人（承認・非承認）の画像
//  ・退会した人の画像
//  ・アップロードしたまま7日以上提出されていない画像
//  ※ アップロード直後の画像（1時間以内）は、提出の途中かもしれないので消さない
// ---------------------------------------------------------------------------
const VERIFICATION_ABANDON_DAYS = 7;

export const cleanupVerificationImages = onSchedule(
  { schedule: "0 4 * * *", timeZone: "Asia/Tokyo", timeoutSeconds: 540 },
  async () => {
    const bucket = getStorage().bucket(STORAGE_BUCKET);
    const now = Date.now();
    let pageToken: string | undefined;
    let deleted = 0;

    for (let page = 0; page < 200; page++) {
      const [files, next] = await bucket.getFiles({
        prefix: VERIFICATION_PREFIX,
        maxResults: 500,
        autoPaginate: false,
        pageToken,
      });

      // ユーザーごとにまとめる（user_verifications/{uid}/ファイル名）
      const byUid = new Map<string, typeof files>();
      for (const f of files) {
        const uid = f.name.slice(VERIFICATION_PREFIX.length).split("/")[0];
        if (!uid) continue;
        const list = byUid.get(uid) ?? [];
        list.push(f);
        byUid.set(uid, list);
      }

      for (const [uid, list] of byUid) {
        try {
          const updatedMs = Math.max(
            ...list.map((f) => Date.parse(String(f.metadata.updated ?? f.metadata.timeCreated ?? 0)) || 0),
          );
          const ageMs = now - updatedMs;
          if (ageMs < 60 * 60 * 1000) continue; // 1時間以内は提出の途中かもしれない

          const user = await userRef(uid).get();
          const status = user.exists ? user.get("ageVerified") : "deleted";

          const shouldDelete =
            status === "verified" ||
            status === "rejected" ||
            status === "deleted" ||
            (status !== "pending" && ageMs > VERIFICATION_ABANDON_DAYS * 24 * 60 * 60 * 1000);
          if (!shouldDelete) continue;

          if (user.exists && (status === "verified" || status === "rejected")) {
            await deleteVerificationImage(uid, status);
          } else {
            await bucket.deleteFiles({ prefix: `${VERIFICATION_PREFIX}${uid}/`, force: true });
          }
          deleted++;
        } catch (e) {
          logger.error("見回り：身分証画像の削除に失敗", { uid, error: String(e) });
        }
      }

      pageToken = (next as { pageToken?: string } | null)?.pageToken;
      if (!pageToken) break;
    }
    logger.info("見回り：身分証画像の削除が終わりました", { deleted });
  },
);

// ===========================================================================
// 無料体験（新規登録のライト1ヶ月・友達招待のプレミアム1ヶ月）
// ===========================================================================
// 友達招待：2人ともプレミアム1ヶ月無料
//
// 流れ
//  1. 招待された人が redeemInviteCode でコードを入力 → invites/{自分} に記録（pending）
//  2. 招待された人の年齢確認が承認される（users.ageVerified が verified になる）
//  3. onUserAgeVerified が検知し、2人にプレミアムを30日間つける（rewarded）
//  4. expireTrials が1時間ごとに、期限が過ぎた人を体験前のプランに戻す
//
// ズル対策
//  ・特典を渡すのは「年齢確認の承認後」だけ（運営が身分証を確認した実在の人）
//  ・コード入力は登録から7日以内・1人1回まで、自分のコードは使えない
//  ・招待した人がもらえる特典は最大3回まで
//  ・プランに関する項目はすべてサーバーだけが書き込む（ルールで保護）
// ===========================================================================
const TRIAL_DAYS = 30;
const INVITE_REDEEM_WINDOW_DAYS = 7;
const INVITER_REWARD_LIMIT = 3;
const INVITE_CODE_RE = new RegExp(`^[${INVITE_ALPHABET}]{${INVITE_LENGTH}}$`);
const DAY_MS = 24 * 60 * 60 * 1000;

// プランの高さ（高いほど機能が多い）
const PLAN_RANK: Record<string, number> = { free: 0, light: 1, standard: 2, premium: 3 };
const rankOf = (plan: unknown) => (typeof plan === "string" ? PLAN_RANK[plan] ?? 0 : 0);

// 1人分の無料体験をつける（トランザクションの中で使う）
//   trialPlan … 無料で使えるようにするプラン（light：新規登録の特典 / premium：友達招待の特典）
// 戻り値：つけたら true（すでに同じか上のプランを使っている人は false）
function applyTrial(
  tx: Transaction,
  user: DocumentSnapshot,
  trialPlan: "light" | "premium",
  days: number = TRIAL_DAYS,
  extra: Record<string, unknown> = {}, // 同じ書き込みに一緒に入れる項目（同じドキュメントへの二重書き込みを避ける）
): boolean {
  if (!user.exists) return false;
  const now = Date.now();
  const plan = typeof user.get("plan") === "string" ? (user.get("plan") as string) : "free";
  const source = user.get("planSource");
  const expires = user.get("planExpiresAt");
  const expiresMs = expires instanceof Timestamp ? expires.toMillis() : 0;
  const inTrial = source === "trial" && expiresMs > now;

  if (inTrial) {
    // 今の無料体験のほうが上のプランなら、何もしない
    if (rankOf(plan) > rankOf(trialPlan)) return false;
    if (plan === trialPlan) {
      // 同じプランの無料体験中なら、期限を延ばす
      tx.update(user.ref, {
        planExpiresAt: Timestamp.fromMillis(expiresMs + days * DAY_MS),
        trialGrantedAt: FieldValue.serverTimestamp(),
        ...extra,
      });
    } else {
      // 下のプランの無料体験中（例：ライト体験中に招待でプレミアム）なら、上のプランに切り替える
      tx.update(user.ref, {
        plan: trialPlan,
        planExpiresAt: Timestamp.fromMillis(Math.max(expiresMs, now + days * DAY_MS)),
        trialGrantedAt: FieldValue.serverTimestamp(),
        ...extra,
      });
    }
    return true;
  }

  // ストアで同じか上のプランを契約中なら、つけても意味がない
  if (source !== "trial" && rankOf(plan) >= rankOf(trialPlan)) return false;

  // 体験前のプランを覚えておき、期限が来たら戻す
  const beforePlan = source === "trial" ? user.get("planBeforeTrial") ?? "free" : plan;
  const beforeSource = source === "trial" ? user.get("planSourceBeforeTrial") ?? null : source ?? null;
  tx.update(user.ref, {
    plan: trialPlan,
    planSource: "trial",
    planExpiresAt: Timestamp.fromMillis(now + days * DAY_MS),
    planBeforeTrial: beforePlan,
    planSourceBeforeTrial: beforeSource,
    trialGrantedAt: FieldValue.serverTimestamp(),
    ...extra,
  });
  return true;
}

// 招待の特典を渡す（招待された人の年齢確認が承認済みのときだけ）
async function processInviteReward(inviteeUid: string): Promise<boolean> {
  const inviteRef = db.collection("invites").doc(inviteeUid);
  return db.runTransaction(async (tx) => {
    const invite = await tx.get(inviteRef);
    if (!invite.exists || invite.get("status") !== "pending") return false;

    const inviterUid = invite.get("inviterUid");
    const hasInviter = typeof inviterUid === "string" && UID_RE.test(inviterUid);

    // 💡 読み込みはすべて書き込みの前に行う
    const reads = [tx.get(userRef(inviteeUid))];
    if (hasInviter) {
      reads.push(tx.get(userRef(inviterUid)));
      reads.push(tx.get(db.collection("invite_owners").doc(inviterUid)));
    }
    const [invitee, inviter, inviterOwner] = await Promise.all(reads);

    if (!invitee.exists || invitee.get("ageVerified") !== "verified") return false;

    const inviteeRewarded = applyTrial(tx, invitee, "premium");

    let inviterRewarded = false;
    if (hasInviter && inviter?.exists && inviterOwner) {
      const count = inviterOwner.get("rewardCount");
      const used = typeof count === "number" ? count : 0;
      if (used < INVITER_REWARD_LIMIT) {
        inviterRewarded = applyTrial(tx, inviter, "premium");
        if (inviterRewarded) {
          tx.set(inviterOwner.ref, { rewardCount: used + 1 }, { merge: true });
        }
      }
    }

    tx.update(inviteRef, {
      status: "rewarded",
      rewardedAt: FieldValue.serverTimestamp(),
      inviteeRewarded,
      inviterRewarded,
    });
    return true;
  });
}

// ---------------------------------------------------------------------------
// 新規登録の特典：登録から1ヶ月はライトプランが無料
// 💡 users/{uid} が初めて作られたときに1回だけ動く。お金はかからず、
//    1ヶ月たつと expireTrials が自動でフリープランに戻す
// ---------------------------------------------------------------------------
const WELCOME_TRIAL_DAYS = 30;

export const onUserCreated = onDocumentCreated("users/{uid}", async (event) => {
  const uid = event.params.uid;
  if (!UID_RE.test(uid)) return;
  try {
    await db.runTransaction(async (tx) => {
      const user = await tx.get(userRef(uid));
      if (!user.exists || user.get("welcomeTrialGranted") === true) return; // 2回目以降は何もしない
      const flag = { welcomeTrialGranted: true };
      const granted = applyTrial(tx, user, "light", WELCOME_TRIAL_DAYS, flag);
      if (!granted) tx.update(user.ref, flag);
    });
  } catch (e) {
    logger.error("新規登録の無料体験の付与に失敗", { uid, error: String(e) });
  }
});

// ---------------------------------------------------------------------------
// 招待コードを入力する
// ---------------------------------------------------------------------------
export const redeemInviteCode = onCall(OPTS, async (req) => {
  const uid = authUid(req);
  const raw = (req.data ?? {}).code;
  const code = typeof raw === "string" ? raw.trim().toUpperCase() : "";
  if (!INVITE_CODE_RE.test(code)) {
    throw new HttpsError("invalid-argument", "招待コードの形式が正しくありません");
  }

  // 登録日は Firebase Authentication の記録を使う（アプリから書き換えられない）
  const authUser = await getAuth().getUser(uid);
  const createdMs = Date.parse(authUser.metadata.creationTime);
  if (!Number.isFinite(createdMs) || Date.now() - createdMs > INVITE_REDEEM_WINDOW_DAYS * DAY_MS) {
    throw new HttpsError(
      "failed-precondition",
      `招待コードは、登録から${INVITE_REDEEM_WINDOW_DAYS}日以内に入力してください`,
    );
  }

  const inviteRef = db.collection("invites").doc(uid);
  const codeRef = db.collection("invite_codes").doc(code);

  await db.runTransaction(async (tx) => {
    const [invite, codeSnap] = await tx.getAll(inviteRef, codeRef);
    if (invite.exists) throw new HttpsError("already-exists", "招待コードはすでに入力済みです");
    if (!codeSnap.exists) throw new HttpsError("not-found", "招待コードが見つかりません");

    const inviterUid = codeSnap.get("uid");
    if (typeof inviterUid !== "string" || !UID_RE.test(inviterUid)) {
      throw new HttpsError("not-found", "招待コードが見つかりません");
    }
    if (inviterUid === uid) {
      throw new HttpsError("invalid-argument", "自分の招待コードは使えません");
    }

    tx.create(inviteRef, {
      inviterUid,
      code,
      status: "pending",
      createdAt: FieldValue.serverTimestamp(),
    });
  });

  // すでに年齢確認が済んでいる人は、その場で特典を渡す
  const rewarded = await processInviteReward(uid);
  return { status: rewarded ? "rewarded" : "pending" };
});

// ---------------------------------------------------------------------------
// 年齢確認が承認されたら、招待の特典を渡す
// 💡 users の更新のたびに動くが、ageVerified が verified に変わったとき以外はすぐ終わる
// ---------------------------------------------------------------------------
export const onUserAgeVerified = onDocumentUpdated("users/{uid}", async (event) => {
  const before = event.data?.before.get("ageVerified");
  const after = event.data?.after.get("ageVerified");
  if (before === "verified" || after !== "verified") return;
  try {
    await processInviteReward(event.params.uid);
  } catch (e) {
    logger.error("招待特典の付与に失敗", { uid: event.params.uid, error: String(e) });
  }
});

// ---------------------------------------------------------------------------
// 無料体験の期限が過ぎた人を、体験前のプランに戻す（1時間ごと）
// ---------------------------------------------------------------------------
export const expireTrials = onSchedule(
  { schedule: "every 60 minutes", timeZone: "Asia/Tokyo" },
  async () => {
    for (let round = 0; round < 100; round++) {
      const snap = await db
        .collection("users")
        .where("planSource", "==", "trial")
        .where("planExpiresAt", "<=", Timestamp.now())
        .limit(400)
        .get();
      if (snap.empty) break;

      const batch = db.batch();
      for (const doc of snap.docs) {
        const beforePlan = doc.get("planBeforeTrial");
        const beforeSource = doc.get("planSourceBeforeTrial");
        batch.update(doc.ref, {
          plan: typeof beforePlan === "string" ? beforePlan : "free",
          planSource: typeof beforeSource === "string" ? beforeSource : FieldValue.delete(),
          planExpiresAt: FieldValue.delete(),
          planBeforeTrial: FieldValue.delete(),
          planSourceBeforeTrial: FieldValue.delete(),
        });
      }
      await batch.commit();
      logger.info("無料体験の期限切れを戻しました", { count: snap.size });
      if (snap.size < 400) break;
    }
  },
);

// ============================================================================
// 連続ログイン日数とポイント
// ============================================================================
// 💡 ポイントのルール（アプリの home_screen.dart・mypage_screen.dart とそろえる）
//    ・毎日ログインすると +3pt（同じ日に何回開いても1回分）
//    ・新しい人とトークすると、1人につき +5pt（TALK_POINTS・onMessageCreated で足す）
//    ・50pt で季節限定の着せ替えと交換（交換の仕組みは、これから作る）
const DAILY_LOGIN_POINTS = 3;

// 日本時間の「YYYY-MM-DD」を作る（offsetDays で前の日なども作れる）
function jstDateString(offsetDays = 0): string {
  const jst = new Date(Date.now() + 9 * 60 * 60 * 1000 + offsetDays * 86400000);
  return jst.toISOString().slice(0, 10);
}

// 💡 アプリを開いたときに1日1回呼ぶ。同じ日に何回呼んでも1回分しか数えない。
//    前の日にもログインしていれば「連続日数 +1」、1日でも空いたら 1 に戻す
export const recordDailyLogin = onCall(OPTS, async (req) => {
  const uid = req.auth?.uid;
  if (!uid) throw new HttpsError("unauthenticated", "ログインが必要です");

  const ref = db.collection("users").doc(uid);
  const today = jstDateString(0);
  const yesterday = jstDateString(-1);

  return db.runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    if (!snap.exists) {
      throw new HttpsError("not-found", "プロフィールがありません");
    }
    const d = snap.data() ?? {};
    const last = typeof d.lastLoginDate === "string" ? d.lastLoginDate : null;
    const streakNow = typeof d.loginStreak === "number" ? d.loginStreak : 0;
    const pointsNow = typeof d.points === "number" ? d.points : 0;

    // 今日はもう数えた
    if (last === today) {
      return { streak: streakNow, points: pointsNow, added: 0 };
    }

    const streak = last === yesterday ? streakNow + 1 : 1;
    const best = Math.max(
      typeof d.bestLoginStreak === "number" ? d.bestLoginStreak : 0,
      streak,
    );

    tx.update(ref, {
      lastLoginDate: today,
      loginStreak: streak,
      bestLoginStreak: best,
      points: FieldValue.increment(DAILY_LOGIN_POINTS),
    });
    return { streak, points: pointsNow + DAILY_LOGIN_POINTS, added: DAILY_LOGIN_POINTS };
  });
});

// ============================================================================
// 仲良しに登録したら、相手のトークに自動でメッセージを送る
//
//  ・アプリは users/{自分}/private/besties の ids に、仲良しの友達のIDを保存する
//  ・新しく追加された人にだけ、自分の名前でトークにメッセージを送る
//    メッセージには「承認する」「拒否する」のボタンが付く（type: bestie_request）
//    承認すると respondBestieRequest で、相手の仲良しにも自分が入る
//  ・同じ相手には1回だけ（外して登録し直しても、2回目は送らない）
//    → 送ったかどうかは bestie_notices/{自分_相手} に記録する（アプリからは見えない）
//  ・送るのは、友達で、トークルームがあって、ブロックされていないときだけ
//  ・自分が年齢確認済みで、利用停止中でないときだけ（ふつうのメッセージと同じ条件）
// ============================================================================
const BESTIE_MAX = 18; // 3×3 を 2ページ
const BESTIE_MESSAGE =
  "あなたを「仲良し」に登録しました💕\nわたしも仲良しに登録してくれる？";

export const onBestiesWritten = onDocumentWritten(
  "users/{uid}/private/besties",
  async (event) => {
    const uid = event.params.uid;
    if (!UID_RE.test(uid)) return;

    const idsOf = (snap: DocumentSnapshot | undefined): string[] => {
      if (!snap?.exists) return [];
      const raw = snap.get("ids");
      return Array.isArray(raw)
        ? raw.filter((v): v is string => typeof v === "string" && UID_RE.test(v))
        : [];
    };
    const before = new Set(idsOf(event.data?.before));
    const added = idsOf(event.data?.after)
      .filter((id) => !before.has(id) && id !== uid)
      .slice(0, BESTIE_MAX);
    if (added.length === 0) return;

    const me = await userRef(uid).get();
    if (!me.exists || me.get("ageVerified") !== "verified" || me.get("isBanned") === true) {
      return;
    }

    for (const peerId of added) {
      try {
        const noticeRef = db.collection("bestie_notices").doc(`${uid}_${peerId}`);
        const room = roomRef(uid, peerId);
        await db.runTransaction(async (tx) => {
          const [notice, friend, roomSnap, myBlock, peerBlock] = await tx.getAll(
            noticeRef,
            sub(uid, "friends", peerId),
            room,
            sub(uid, "blocks", peerId),
            sub(peerId, "blocks", uid),
          );
          if (notice.exists) return; // この相手には送ったことがある
          if (!friend.exists || !roomSnap.exists) return;
          if (myBlock.exists || peerBlock.exists) return;
          const blockedBy = roomSnap.get("blockedBy");
          if (Array.isArray(blockedBy) && blockedBy.length > 0) return;

          // 💡 ふつうのメッセージと同じ形で送る
          //    （トーク一覧の最新メッセージ・未読数は onMessageCreated が更新する）
          tx.create(room.collection("messages").doc(), {
            text: BESTIE_MESSAGE,
            senderId: uid,
            createdAt: FieldValue.serverTimestamp(),
            readBy: [uid],
            // 💡 アプリはこの2つを見て「承認する」「拒否する」のボタンを出す
            type: "bestie_request",
            requestStatus: "pending",
          });
          tx.create(noticeRef, { uid, peerId, createdAt: FieldValue.serverTimestamp() });
        });
      } catch (e) {
        logger.error("仲良しの通知に失敗", { uid, peerId, error: String(e) });
      }
    }
  },
);

// ---------------------------------------------------------------------------
// 仲良しのお願いに返事をする（承認する／拒否する）
//  ・返事ができるのは、メッセージを受け取った人だけ
//  ・承認すると、受け取った人の仲良しリストに、送った人を追加する
//    （送った人のリストには、送ったときにもう入っている）
//  ・承認で自分のリストが変わっても、相手にお願いを送り返さないように、
//    先に「送ったことがある」記録（bestie_notices）を作っておく
// ---------------------------------------------------------------------------
export const respondBestieRequest = onCall(OPTS, async (req) => {
  const uid = verifiedUid(req);
  const data = (req.data ?? {}) as Record<string, unknown>;
  const roomId = data.roomId;
  const messageId = data.messageId;
  const accept = data.accept === true;
  if (
    typeof roomId !== "string" || roomId.length > 300 || roomId.includes("/") ||
    typeof messageId !== "string" || messageId.length > 300 || messageId.includes("/")
  ) {
    throw new HttpsError("invalid-argument", "不正な指定です");
  }
  const members = roomId.split("_");
  if (members.length !== 2 || !members.includes(uid)) {
    throw new HttpsError("permission-denied", "このトークは操作できません");
  }

  const msgRef = db.collection("chat_rooms").doc(roomId).collection("messages").doc(messageId);
  const myBestiesRef = userRef(uid).collection("private").doc("besties");

  const result = await db.runTransaction(async (tx) => {
    const msg = await tx.get(msgRef);
    if (!msg.exists || msg.get("type") !== "bestie_request") {
      throw new HttpsError("not-found", "このお願いは見つかりません");
    }
    const senderId = msg.get("senderId");
    if (typeof senderId !== "string" || senderId === uid || !members.includes(senderId)) {
      throw new HttpsError("permission-denied", "このお願いには返事できません");
    }
    if (msg.get("requestStatus") !== "pending") return "done" as const;

    if (!accept) {
      tx.update(msgRef, { requestStatus: "rejected", respondedAt: FieldValue.serverTimestamp() });
      return "rejected" as const;
    }

    const [mine, friend, myBlock, peerBlock] = await tx.getAll(
      myBestiesRef,
      sub(uid, "friends", senderId),
      sub(uid, "blocks", senderId),
      sub(senderId, "blocks", uid),
    );
    if (!friend.exists || myBlock.exists || peerBlock.exists) {
      throw new HttpsError("failed-precondition", "このユーザーとは仲良しになれません");
    }
    const raw = mine.exists ? mine.get("ids") : [];
    const ids: string[] = Array.isArray(raw)
      ? raw.filter((v): v is string => typeof v === "string")
      : [];
    if (!ids.includes(senderId)) {
      if (ids.length >= BESTIE_MAX) {
        throw new HttpsError(
          "failed-precondition",
          `仲良しは${BESTIE_MAX}人までです。だれかを外してから承認してね`,
        );
      }
      ids.push(senderId);
      // 💡 お願いを送り返さないための記録（onBestiesWritten が見る）
      tx.set(db.collection("bestie_notices").doc(`${uid}_${senderId}`), {
        uid,
        peerId: senderId,
        createdAt: FieldValue.serverTimestamp(),
        reason: "accepted",
      });
      tx.set(myBestiesRef, { ids, updatedAt: FieldValue.serverTimestamp() });
    }
    tx.update(msgRef, { requestStatus: "accepted", respondedAt: FieldValue.serverTimestamp() });
    return "accepted" as const;
  });

  return { status: result };
});

// ---------------------------------------------------------------------------
// ふたりのノート：今日の写真を登録する
//  ・アプリが先に Storage の bestie_photos/{自分}/{ふたりのID}/ に写真を上げてから呼ぶ
//  ・1日にのせられる枚数：フリー 1枚 ／ ライト 3枚 ／ プレミアム 5枚
//    （上限を超えたら、上げた写真を消してエラーを返す）
//  ・相手が自分の仲良しリストに入っていて、友達で、ブロックしていないときだけ
//  ・日付は日本時間の「今日」。写真は photos.{自分} のリストに足していく
//  ・その日はじめて写真をのせたときは、相手のトークにお知らせを送る
//    （type: bestie_photo。アプリは「ノートを見る」ボタンを出す。のせ直しでは送らない）
// ---------------------------------------------------------------------------
const BESTIE_PHOTO_MAX_BYTES = 8 * 1024 * 1024;
// 💡 1日にのせられる枚数（アプリの _dailyLimitOf とそろえる）
const BESTIE_PHOTO_LIMITS: Record<string, number> = {
  free: 1,
  light: 3,
  standard: 5,
  premium: 5,
};
const BESTIE_PHOTO_MESSAGE = "📷 ふたりのノートに、きょうの写真をのせたよ！";

export const setBestiePhoto = onCall(OPTS, async (req) => {
  const uid = verifiedUid(req);
  const peerId = peerIdOf(req, uid);
  const path = (req.data as Record<string, unknown> | null)?.path;
  const pairId = [uid, peerId].sort().join("_");
  const prefix = `bestie_photos/${uid}/${pairId}/`;
  if (
    typeof path !== "string" || !path.startsWith(prefix) ||
    path.includes("..") || path.length > 300 ||
    path.slice(prefix.length).includes("/")
  ) {
    throw new HttpsError("invalid-argument", "不正な写真の場所です");
  }
  // 🔒 のせられなかった写真は、どんな理由でも Storage に残さない（容量・個人情報の無駄）
  const discard = () =>
    getStorage().bucket(STORAGE_BUCKET).file(path).delete().catch(() => undefined);

  const [me, friend, myBlock, peerBlock, besties, peerBesties] = await db.getAll(
    userRef(uid),
    sub(uid, "friends", peerId),
    sub(uid, "blocks", peerId),
    sub(peerId, "blocks", uid),
    userRef(uid).collection("private").doc("besties"),
    userRef(peerId).collection("private").doc("besties"),
  );
  const plan = effectivePlan(me);
  const limit = BESTIE_PHOTO_LIMITS[plan] ?? 1;
  if (me.get("isBanned") === true) {
    await discard();
    throw new HttpsError("permission-denied", "現在、アカウントの利用が制限されています");
  }
  const ids = besties.exists ? besties.get("ids") : [];
  // 🔒 相手も自分を仲良しに登録している（＝お願いを承認した）ときだけ写真をのせられる。
  //    片方だけの登録で、相手が望んでいない写真を送りつけられないようにする
  const peerIds = peerBesties.exists ? peerBesties.get("ids") : [];
  if (!friend.exists || myBlock.exists || peerBlock.exists ||
      !Array.isArray(ids) || !ids.includes(peerId) ||
      !Array.isArray(peerIds) || !peerIds.includes(uid)) {
    await discard();
    throw new HttpsError("failed-precondition", "この人のノートには写真をのせられません");
  }

  // 写真が本当にあるか・画像か・大きすぎないか
  const file = getStorage().bucket(STORAGE_BUCKET).file(path);
  const [exists] = await file.exists();
  if (!exists) throw new HttpsError("not-found", "写真が見つかりません。もう一度お試しください");
  const [meta] = await file.getMetadata();
  const size = Number(meta.size ?? 0);
  // 🔒 JPEG / PNG / HEIC だけ（SVG など、中に命令を書ける形式は受け付けない）
  if (size <= 0 || size > BESTIE_PHOTO_MAX_BYTES ||
      !/^image\/(jpeg|png|heic|heif)$/.test(String(meta.contentType ?? ""))) {
    await file.delete().catch(() => undefined);
    throw new HttpsError("invalid-argument", "画像の形式または大きさが正しくありません");
  }

  // 💡 表示用のURL（ダウンロード用の合言葉つき）を作っておく。
  //    アプリはこのURLで写真を表示する（Storage のルールに左右されずに表示できる）
  const custom = (meta.metadata ?? {}) as Record<string, unknown>;
  let token = typeof custom.firebaseStorageDownloadTokens === "string"
    ? custom.firebaseStorageDownloadTokens.split(",")[0]
    : "";
  if (!token) {
    token = randomUUID();
    await file.setMetadata({ metadata: { firebaseStorageDownloadTokens: token } });
  }
  const url = `https://firebasestorage.googleapis.com/v0/b/${STORAGE_BUCKET}/o/` +
    `${encodeURIComponent(path)}?alt=media&token=${token}`;

  const date = jstDateString(0);
  const noteRef = db.collection("bestie_notes").doc(pairId);
  const dayRef = noteRef.collection("days").doc(date);

  const room = roomRef(uid, peerId);
  const canMessage = me.get("ageVerified") === "verified";

  // 💡 写真のリスト（以前の「1枚だけ」の形にも対応する）
  const listOf = (raw: unknown): Array<Record<string, unknown>> => {
    const arr = Array.isArray(raw) ? raw : raw && typeof raw === "object" ? [raw] : [];
    return arr.filter(
      (p): p is Record<string, unknown> =>
        !!p && typeof p === "object" && typeof (p as Record<string, unknown>).path === "string",
    );
  };

  let count = 0;
  try {
    count = await db.runTransaction(async (tx) => {
      const [day, roomSnap] = await tx.getAll(dayRef, room);
      const current = listOf(day.exists ? day.get(`photos.${uid}`) : null);
      if (current.some((p) => p.path === path)) return current.length; // 二重に呼ばれた
      if (current.length >= limit) {
        throw new HttpsError(
          "resource-exhausted",
          plan === "free"
            ? "フリープランでのせられるのは1日1枚までです（ライトプランは3枚、プレミアムは5枚）"
            : `きょうのせられるのは${limit}枚までです`,
        );
      }

      // 💡 その日はじめてのせたときだけ、相手のトークにお知らせを送る
      //    （写真を消してのせ直したときは、もう送らない）
      const blockedBy = roomSnap.exists ? roomSnap.get("blockedBy") : null;
      const notified = day.exists && day.get(`notified.${uid}`) === true;
      if (current.length === 0 && !notified && canMessage && roomSnap.exists &&
          !(Array.isArray(blockedBy) && blockedBy.length > 0)) {
        tx.create(room.collection("messages").doc(), {
          text: BESTIE_PHOTO_MESSAGE,
          senderId: uid,
          createdAt: FieldValue.serverTimestamp(),
          readBy: [uid],
          type: "bestie_photo",
          date,
        });
      }

      tx.set(noteRef, {
        members: [uid, peerId].sort(),
        updatedAt: FieldValue.serverTimestamp(),
      }, { merge: true });
      // 💡 リストの中には serverTimestamp を入れられないので、今の時刻を入れる
      const next = [...current, { path, url, uploadedAt: Timestamp.now() }];
      tx.set(dayRef, {
        date,
        photos: { [uid]: next },
        notified: { [uid]: true },
      }, { merge: true });
      return next.length;
    });
  } catch (e) {
    // 登録できなかった写真は、Storage に残さない
    await getStorage().bucket(STORAGE_BUCKET).file(path).delete().catch(() => undefined);
    throw e;
  }

  return { date, count, limit };
});

// ----------------------------------------------------------------------------
// ふたりのノート：自分がのせた写真を消す
//  ・消せるのは自分の写真だけ（1週間以内のページ）
//  ・きょうの写真を消すと、その分またのせられる
//  ・仲良しを外したあとでも、自分の写真は消せる
// ----------------------------------------------------------------------------
export const deleteBestiePhoto = onCall(OPTS, async (req) => {
  const uid = authUid(req);
  const peerId = peerIdOf(req, uid);
  const data = (req.data as Record<string, unknown> | null) ?? {};
  const path = data.path;
  const date = data.date;
  const pairId = [uid, peerId].sort().join("_");
  const prefix = `bestie_photos/${uid}/${pairId}/`;
  if (
    typeof path !== "string" || !path.startsWith(prefix) ||
    path.includes("..") || path.length > 300 ||
    path.slice(prefix.length).includes("/")
  ) {
    throw new HttpsError("invalid-argument", "不正な写真の場所です");
  }
  // 日付は「きょう〜6日前」のどれか
  const allowedDates = Array.from({ length: 7 }, (_, i) => jstDateString(-i));
  if (typeof date !== "string" || !allowedDates.includes(date)) {
    throw new HttpsError("invalid-argument", "この日の写真は消せません");
  }

  const dayRef = db.collection("bestie_notes").doc(pairId)
    .collection("days").doc(date);

  const removed = await db.runTransaction(async (tx) => {
    const day = await tx.get(dayRef);
    if (!day.exists) return false;
    const raw = day.get(`photos.${uid}`);
    const current = Array.isArray(raw) ? raw : raw && typeof raw === "object" ? [raw] : [];
    const next = current.filter(
      (p) => !(p && typeof p === "object" && (p as Record<string, unknown>).path === path),
    );
    if (next.length === current.length) return false; // もう消えている
    tx.update(dayRef, { [`photos.${uid}`]: next });
    return true;
  });

  // 写真のファイルも消す（ノートから消えていれば、ファイルが残っていても見られない）
  await getStorage().bucket(STORAGE_BUCKET).file(path).delete()
    .catch((e) => logger.warn("ノート写真のファイル削除に失敗", { path, e: String(e) }));

  return { removed };
});

// ----------------------------------------------------------------------------
// ふたりのノート：1週間より前の写真を自動で消す（毎日 4:30 に実行）
//  ・アプリで見られるのは「きょう〜6日前」の7日分だけ
//  ・それより前の日のページ（記録）と、そのページの写真のファイルを消す
// ----------------------------------------------------------------------------
const BESTIE_KEEP_DAYS = 7;

export const cleanupBestiePhotos = onSchedule(
  { schedule: "30 4 * * *", timeZone: "Asia/Tokyo", timeoutSeconds: 540 },
  async () => {
    const bucket = getStorage().bucket(STORAGE_BUCKET);
    // 💡 この日付より前のページを消す（日付は "2026-12-02" の形なので、文字の大小で比べられる）
    const oldest = jstDateString(-(BESTIE_KEEP_DAYS - 1));
    let last: QueryDocumentSnapshot | undefined;
    let removedDays = 0;
    let removedFiles = 0;

    for (let page = 0; page < 100; page++) {
      let q = db.collection("bestie_notes").orderBy(FieldPath.documentId()).limit(200);
      if (last) q = q.startAfter(last);
      const notes = await q.get();
      if (notes.empty) break;

      for (const note of notes.docs) {
        const oldDays = await note.ref.collection("days")
          .where(FieldPath.documentId(), "<", oldest)
          .limit(100)
          .get();
        for (const day of oldDays.docs) {
          const photos = day.get("photos");
          if (photos && typeof photos === "object") {
            for (const list of Object.values(photos as Record<string, unknown>)) {
              const arr = Array.isArray(list) ? list : list && typeof list === "object" ? [list] : [];
              for (const p of arr) {
                const path = p && typeof p === "object" ? (p as Record<string, unknown>).path : null;
                if (typeof path === "string" && path.startsWith("bestie_photos/")) {
                  await bucket.file(path).delete()
                    .then(() => { removedFiles++; })
                    .catch(() => undefined); // もう無いときは何もしない
                }
              }
            }
          }
          await day.ref.delete();
          removedDays++;
        }
      }

      last = notes.docs[notes.docs.length - 1];
      if (notes.size < 200) break;
    }

    logger.info("ふたりのノートの古い写真を削除", { oldest, removedDays, removedFiles });
  },
);

// ============================================================================
// App Store のサブスクリプション（ライト・プレミアム）
// ============================================================================
// 💡 仕組み
//   ・アプリで購入 → verifyApplePurchase に「取引ID」が届く
//   ・サーバーが Apple（App Store Server API）に直接問い合わせて、本物の契約か確かめる
//     （アプリから送られた内容は信用しない。Apple から返ってきた内容だけを使う）
//   ・契約が有効なら users/{uid}.plan を light / premium にする（planSource = "apple"）
//   ・更新・解約・返金：Apple からの通知（appleServerNotification）と、
//     1時間ごとの確認（refreshAppleSubscriptions）で反映する
//   ・1つの Apple ID の契約は、1つの Frendy アカウントだけで使える（apple_subscriptions に記録）
//
// 💡 必要な設定（シークレット）
//   APPLE_IAP_KEY        … App Store Connect で作った「アプリ内課金キー」(.p8) の中身
//   APPLE_IAP_KEY_ID     … そのキーの「キーID」
//   APPLE_IAP_ISSUER_ID  … 「発行者ID」(Issuer ID)
const APPLE_IAP_KEY = defineSecret("APPLE_IAP_KEY");
const APPLE_IAP_KEY_ID = defineSecret("APPLE_IAP_KEY_ID");
const APPLE_IAP_ISSUER_ID = defineSecret("APPLE_IAP_ISSUER_ID");
const APPLE_SECRETS = [APPLE_IAP_KEY, APPLE_IAP_KEY_ID, APPLE_IAP_ISSUER_ID];

const APPLE_BUNDLE_ID = "com.frendyapp.frendy";
// 商品ID → プラン（アプリの subscription_screen.dart の _kProductIds とそろえる）
const APPLE_PRODUCT_PLANS: Record<string, "light" | "premium"> = {
  frendy_light_monthly: "light",
  frendy_premium_monthly: "premium",
};
const APPLE_API_HOSTS = {
  Production: "https://api.storekit.itunes.apple.com",
  Sandbox: "https://api.storekit-sandbox.itunes.apple.com",
} as const;
const TRANSACTION_ID_RE = /^[0-9]{1,40}$/;

const b64url = (buf: Buffer | string) =>
  Buffer.from(buf).toString("base64").replace(/=+$/, "").replace(/\+/g, "-").replace(/\//g, "_");

// App Store Server API に送る「通行証」(JWT, ES256)
function appleApiToken(): string {
  const header = { alg: "ES256", kid: APPLE_IAP_KEY_ID.value().trim(), typ: "JWT" };
  const now = Math.floor(Date.now() / 1000);
  const payload = {
    iss: APPLE_IAP_ISSUER_ID.value().trim(),
    iat: now,
    exp: now + 20 * 60,
    aud: "appstoreconnect-v1",
    bid: APPLE_BUNDLE_ID,
  };
  const input = `${b64url(JSON.stringify(header))}.${b64url(JSON.stringify(payload))}`;
  const sig = createSign("SHA256")
    .update(input)
    .sign({ key: APPLE_IAP_KEY.value(), dsaEncoding: "ieee-p1363" });
  return `${input}.${b64url(sig)}`;
}

// Apple から返ってきた「署名つきデータ」(JWS) の中身を読む
// 💡 Apple の API から直接受け取ったものだけに使う（通信は HTTPS で Apple と直接つながっている）
function decodeJws(jws: unknown): Record<string, unknown> {
  if (typeof jws !== "string") return {};
  const part = jws.split(".")[1];
  if (!part) return {};
  try {
    return JSON.parse(Buffer.from(part, "base64url").toString("utf8"));
  } catch {
    return {};
  }
}

type AppleSub = {
  originalTransactionId: string;
  productId: string;
  plan: "light" | "premium" | null;
  status: number; // 1:有効 2:期限切れ 3:支払いの再試行中 4:猶予期間 5:返金・取り消し
  expiresMs: number;
  environment: string;
};

// 取引IDから、その人の Frendy のサブスク全部の状態を Apple に聞く
async function fetchAppleSubs(transactionId: string): Promise<AppleSub[]> {
  const token = appleApiToken();
  for (const env of ["Production", "Sandbox"] as const) {
    const res = await fetch(
      `${APPLE_API_HOSTS[env]}/inApps/v1/subscriptions/${encodeURIComponent(transactionId)}`,
      { headers: { Authorization: `Bearer ${token}` }, signal: AbortSignal.timeout(15000) },
    );
    // 💡 本番で見つからなければ、テスト用（Sandbox）で探す
    if (res.status === 404 || res.status === 400) continue;
    if (!res.ok) {
      logger.error("App Store Server API エラー", { status: res.status, body: await res.text() });
      throw new HttpsError("unavailable", "App Store に接続できませんでした。時間をおいてお試しください。");
    }
    const body = (await res.json()) as {
      bundleId?: string;
      environment?: string;
      data?: { lastTransactions?: { originalTransactionId?: string; status?: number; signedTransactionInfo?: string }[] }[];
    };
    if (body.bundleId !== APPLE_BUNDLE_ID) {
      throw new HttpsError("invalid-argument", "このアプリの購入ではありません");
    }
    const subs: AppleSub[] = [];
    for (const group of body.data ?? []) {
      for (const lt of group.lastTransactions ?? []) {
        const info = decodeJws(lt.signedTransactionInfo);
        const productId = typeof info.productId === "string" ? info.productId : "";
        const otid = String(lt.originalTransactionId ?? info.originalTransactionId ?? "");
        if (!otid) continue;
        subs.push({
          originalTransactionId: otid,
          productId,
          plan: APPLE_PRODUCT_PLANS[productId] ?? null,
          status: typeof lt.status === "number" ? lt.status : 0,
          expiresMs: typeof info.expiresDate === "number" ? info.expiresDate : 0,
          environment: body.environment ?? env,
        });
      }
    }
    return subs;
  }
  throw new HttpsError("invalid-argument", "購入が見つかりませんでした");
}

const isActiveStatus = (s: number) => s === 1 || s === 4;

// 次に Apple に確認しに行く時刻（有効：期限の少しあと / 支払い再試行中：6時間後 / 終了：もう見ない）
function nextCheckOf(sub: AppleSub): Timestamp | FieldValue {
  if (isActiveStatus(sub.status) && sub.expiresMs > 0) {
    return Timestamp.fromMillis(Math.max(sub.expiresMs, Date.now()) + 10 * 60 * 1000);
  }
  if (sub.status === 3) return Timestamp.fromMillis(Date.now() + 6 * 60 * 60 * 1000);
  return FieldValue.delete();
}

// users/{uid} のプランに、App Store の契約を反映する（トランザクションの中で使う）
//   applePlan … 有効な契約のプラン（なければ null ＝ 契約なし）
function applyApplePlan(
  tx: Transaction,
  user: DocumentSnapshot,
  applePlan: "light" | "premium" | null,
  expiresMs: number,
): string {
  const plan = typeof user.get("plan") === "string" ? (user.get("plan") as string) : "free";
  const source = user.get("planSource");
  const expires = user.get("planExpiresAt");
  const inTrial = source === "trial" && expires instanceof Timestamp && expires.toMillis() > Date.now();

  if (inTrial) {
    if (applePlan && rankOf(applePlan) >= rankOf(plan)) {
      // 無料体験より上か同じプランを買った → 体験を終わらせて、買ったプランにする
      tx.update(user.ref, {
        plan: applePlan,
        planSource: "apple",
        planExpiresAt: Timestamp.fromMillis(expiresMs),
        planBeforeTrial: FieldValue.delete(),
        planSourceBeforeTrial: FieldValue.delete(),
      });
      return applePlan;
    }
    // 無料体験のほうが上 → 体験はそのまま。終わったら買ったプランに戻るようにする
    tx.update(user.ref, {
      planBeforeTrial: applePlan ?? "free",
      planSourceBeforeTrial: applePlan ? "apple" : FieldValue.delete(),
    });
    return plan;
  }

  if (applePlan) {
    tx.update(user.ref, {
      plan: applePlan,
      planSource: "apple",
      planExpiresAt: Timestamp.fromMillis(expiresMs),
      planBeforeTrial: FieldValue.delete(),
      planSourceBeforeTrial: FieldValue.delete(),
    });
    return applePlan;
  }

  // 契約が終わった
  if (source === "apple" || source === "trial") {
    tx.update(user.ref, {
      plan: "free",
      planSource: FieldValue.delete(),
      planExpiresAt: FieldValue.delete(),
      planBeforeTrial: FieldValue.delete(),
      planSourceBeforeTrial: FieldValue.delete(),
    });
    return "free";
  }
  return plan;
}

// Apple から聞いた状態を保存し、ユーザーのプランに反映する
//   claimUid … アプリから呼ばれたときの本人（通知・定期確認のときは null）
async function syncAppleSubs(subs: AppleSub[], claimUid: string | null): Promise<string | null> {
  if (subs.length === 0) return null;
  return db.runTransaction(async (tx) => {
    const refs = subs.map((s) => db.collection("apple_subscriptions").doc(s.originalTransactionId));
    const snaps = await Promise.all(refs.map((r) => tx.get(r)));

    // この契約を使っている Frendy アカウント
    let uid: string | null = null;
    for (const snap of snaps) {
      const owner = snap.get("uid");
      if (typeof owner === "string" && owner) {
        if (claimUid && owner !== claimUid) {
          // 💡 前の持ち主が退会していれば、新しいアカウントで使ってよい
          const ownerSnap = await tx.get(userRef(owner));
          if (ownerSnap.exists) {
            throw new HttpsError(
              "failed-precondition",
              "この Apple ID の購入は、別の Frendy アカウントで使われています",
            );
          }
          continue;
        }
        uid = owner;
      }
    }
    uid = claimUid ?? uid;
    if (!uid) return null; // まだ誰のものでもない（アプリで購入確認される前の通知など）

    const userSnap = await tx.get(userRef(uid));

    // 有効な契約のうち、いちばん上のプラン
    let best: AppleSub | null = null;
    for (const s of subs) {
      if (!s.plan || !isActiveStatus(s.status)) continue;
      if (!best || rankOf(s.plan) > rankOf(best.plan)) best = s;
    }

    subs.forEach((s, i) => {
      tx.set(refs[i], {
        uid,
        productId: s.productId,
        status: s.status,
        expiresAt: s.expiresMs ? Timestamp.fromMillis(s.expiresMs) : null,
        environment: s.environment,
        checkAt: nextCheckOf(s),
        updatedAt: FieldValue.serverTimestamp(),
      }, { merge: true });
    });

    if (!userSnap.exists) return null;
    return applyApplePlan(tx, userSnap, best?.plan ?? null, best?.expiresMs ?? 0);
  });
}

// アプリで購入・復元したときに呼ぶ
export const verifyApplePurchase = onCall({ ...OPTS, secrets: APPLE_SECRETS }, async (req) => {
  const uid = authUid(req);
  const transactionId = String((req.data as Record<string, unknown> | null)?.transactionId ?? "");
  if (!TRANSACTION_ID_RE.test(transactionId)) {
    throw new HttpsError("invalid-argument", "購入の情報が正しくありません");
  }
  const subs = await fetchAppleSubs(transactionId);
  const plan = await syncAppleSubs(subs, uid);
  logger.info("App Store の購入を反映しました", { uid, plan });
  return { plan: plan ?? "free" };
});

// App Store からの通知（更新・解約・返金など）
// 💡 App Store Connect の「App Store サーバー通知」にこの関数のURLを登録する（Version 2）
// 💡 通知の中身は「きっかけ」としてだけ使い、本当の状態は必ず Apple の API に聞き直す
//    （だれかが偽の通知を送ってきても、プランが勝手に変わることはない）
export const appleServerNotification = onRequest(
  { secrets: APPLE_SECRETS, maxInstances: 10 },
  async (req, res) => {
    try {
      if (req.method !== "POST") {
        res.status(405).send("");
        return;
      }
      const payload = decodeJws((req.body as Record<string, unknown> | undefined)?.signedPayload);
      const data = (payload.data ?? {}) as Record<string, unknown>;
      if (data.bundleId !== APPLE_BUNDLE_ID) {
        res.status(200).send("");
        return;
      }
      const info = decodeJws(data.signedTransactionInfo);
      const transactionId = String(info.transactionId ?? info.originalTransactionId ?? "");
      if (TRANSACTION_ID_RE.test(transactionId)) {
        const subs = await fetchAppleSubs(transactionId);
        await syncAppleSubs(subs, null);
        logger.info("App Store の通知を反映しました", { type: payload.notificationType });
      }
      res.status(200).send("");
    } catch (e) {
      logger.error("App Store の通知の処理エラー", e);
      // 💡 500 を返すと Apple があとでもう一度送ってくれる
      res.status(500).send("");
    }
  },
);

// 1時間ごとに、期限が来た契約を Apple に確認する（通知が届かなかったときの保険）
export const refreshAppleSubscriptions = onSchedule(
  { schedule: "every 60 minutes", timeZone: "Asia/Tokyo", secrets: APPLE_SECRETS },
  async () => {
    const snap = await db
      .collection("apple_subscriptions")
      .where("checkAt", "<=", Timestamp.now())
      .limit(200)
      .get();
    for (const doc of snap.docs) {
      try {
        const subs = await fetchAppleSubs(doc.id);
        await syncAppleSubs(subs, null);
      } catch (e) {
        logger.error("サブスクの確認エラー", { id: doc.id, e });
      }
    }
    if (!snap.empty) logger.info("サブスクを確認しました", { count: snap.size });
  },
);

// ============================================================================
// 🔒 旧方式の配列の片付け
//   以前は users/{uid} の中に friends / likes / likedBy / footprints / blockedBy の
//   配列を持っていた。users/{uid} はログインしている人なら誰でも読めるため、
//   残っていると「誰が誰をいいね・足跡・ブロックしたか」が他人に見えてしまう
//   （有料プランの「いいねした人」「足跡」もお金を払わずに見られてしまう）。
//   今のアプリはサブコレクションを使っているので、配列は1日1回まとめて消す。
// ============================================================================
export const cleanupLegacyArrays = onSchedule(
  { schedule: "15 4 * * *", timeZone: "Asia/Tokyo", timeoutSeconds: 540 },
  async () => {
    let total = 0;
    for (const field of LEGACY_ARRAY_FIELDS) {
      for (let round = 0; round < 50; round++) {
        // 💡 orderBy(field) は「その項目があるドキュメント」だけを返す
        const snap = await db.collection("users").orderBy(field).select().limit(400).get();
        if (snap.empty) break;
        const batch = db.batch();
        for (const doc of snap.docs) batch.update(doc.ref, { [field]: FieldValue.delete() });
        await batch.commit();
        total += snap.size;
        if (snap.size < 400) break;
      }
    }
    if (total > 0) logger.info("旧方式の配列を消しました", { total });
  },
);