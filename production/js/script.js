/* ===== 設定 ===== */
// ヒントボタンの前に出す、ボットの問いかけ(最後の1つは「解答例の前」専用)
const PROMPTS = [
  "何をすればいいか分からない？",
  "まだ分からない？",
  "ここまで来たけど書けない？",
  "ほぼ分かった？ 答え合わせをする？"
];
// ※ 次のヒントまでの待ち時間は、課題ごとに Supabase の tasks.think_seconds(秒)で決めます

/* ===== Supabase に接続 ===== */
const sb = window.supabase.createClient(SUPABASE_URL, SUPABASE_KEY);

/* ===== 利用ごとのID(課題名を入力するたびに作り直す) ===== */
function makeUuid(){
  if (window.crypto && crypto.randomUUID) return crypto.randomUUID();
  return "10000000-1000-4000-8000-100000000000".replace(/[018]/g, c =>
    (c ^ crypto.getRandomValues(new Uint8Array(1))[0] & 15 >> c / 4).toString(16));
}
// 課題名を入力するたびに新しいIDにする → 毎回 Lv.1 から始まる
let CLIENT_ID = makeUuid();

/* ===== 状態 ===== */
const log = document.getElementById("log");
let current = null;                              // { code, title, hint_count }
let progress = { shown: 0, unlockAt: 0, lastViewedAt: 0 };  // 見た数 / 次を押せる時刻 / 最後に見た時刻(ミリ秒)

let timer = null;
let actionBox = null;

/* ===== 画面部品 ===== */
function scrollDown(){ log.scrollTop = log.scrollHeight; }
function bubble(cls, text){
  const d = document.createElement("div");
  d.className = "msg " + cls;
  d.textContent = text;
  log.appendChild(d); scrollDown(); return d;
}
const addBot  = t => bubble("bot", t);
const addUser = t => bubble("user", t);

// item = { level, is_answer, body }
function addHint(item){
  const d = document.createElement("div");
  d.className = "msg bot hint " + (item.is_answer ? "ans" : "lv" + Math.min(item.level, 3));
  const label = document.createElement("span");
  label.className = "lv";
  label.textContent = item.is_answer ? "解答例" : "ヒント Lv." + item.level;
  d.appendChild(label);
  if (item.is_answer){
    const pre = document.createElement("pre");
    pre.textContent = item.body;
    d.appendChild(pre);
  } else {
    d.appendChild(document.createTextNode(item.body));
  }
  log.appendChild(d); scrollDown();
}

/* ===== 次のヒントボタン(待ち時間のカウントダウン付き) ===== */
function clearAction(){
  if (timer){ clearInterval(timer); timer = null; }
  if (actionBox){ actionBox.remove(); actionBox = null; }
}

function renderNext(){
  clearAction();
  const total = current.hint_count + 1;          // ヒント + 解答例
  if (progress.shown >= total){
    addBot("ヒントは、これで全部です。自分のコードと見比べてみよう。\n別の課題は、下の欄に書いてください。");
    return;
  }

  const beforeAnswer = progress.shown >= current.hint_count;
  actionBox = document.createElement("div");
  actionBox.className = "actions";
  const ask = document.createElement("div");
  ask.className = "ask";
  ask.textContent = beforeAnswer
    ? PROMPTS[PROMPTS.length - 1]
    : PROMPTS[Math.min(progress.shown, PROMPTS.length - 2)];
  const btn = document.createElement("button");
  btn.className = "next";
  const label = beforeAnswer ? "解答例を見る" : "ヒント Lv." + (progress.shown + 1) + " を見る";
  actionBox.append(ask, btn);
  log.appendChild(actionBox); scrollDown();

  function tick(){
    const left = Math.ceil((progress.unlockAt - Date.now()) / 1000);
    if (left > 0){
      const m = Math.floor(left / 60), s = String(left % 60).padStart(2, "0");
      btn.disabled = true;
      btn.textContent = "次まであと " + m + ":" + s;
    } else {
      btn.disabled = false;
      btn.textContent = label;
      if (timer){ clearInterval(timer); timer = null; }
    }
  }
  tick();
  if (btn.disabled) timer = setInterval(tick, 1000);

  btn.addEventListener("click", async () => {
    if (btn.disabled) return;
    const code = current.code;
    btn.disabled = true;
    btn.textContent = "読み込み中…";

    // ★ サーバーに「次のヒントをください」と頼む(待ち時間の判定もサーバー側)
    const { data, error } = await sb.rpc("next_hint", { p_client: CLIENT_ID, p_code: code });
    if (!current || current.code !== code) return;   // 待っている間に別の課題へ移った

    if (error || !data){
      addBot("通信に失敗しました。少し待ってから、もう一度押してください。");
      renderNext();
      return;
    }
    if (data.error === "wait"){                      // まだ待ち時間が残っている
      progress.unlockAt = Date.now() + data.wait_seconds * 1000;
      renderNext();
      return;
    }
    if (data.error === "finished"){
      progress.shown = total;
      renderNext();
      return;
    }
    if (data.error){
      addBot("ヒントを取得できませんでした。(" + data.error + ")");
      return;
    }

    addHint(data);
    progress.shown = data.level;
    progress.lastViewedAt = Date.now();
    progress.unlockAt = Date.now() + data.wait_seconds * 1000;   // 待ち時間は課題ごとにサーバーが返す
    renderNext();
  });
}

/* ===== 課題の選択 ===== */
function startTask(data){
  current = { code: data.code, title: data.title, hint_count: data.hint_count };
  progress = { shown: data.items.length, unlockAt: Date.now() + data.wait_seconds * 1000, lastViewedAt: Date.now() };
  addBot(data.code + "「" + data.title + "」ですね。\nヒントは少しずつ出ます。まずは自分で考えてみてください。");
  data.items.forEach(addHint);                       // 前に見たヒントを再表示
  renderNext();
}

function normalize(s){
  return s.trim().replace(/[\s　]/g, "")
    .replace(/[Ａ-Ｚａ-ｚ０-９]/g, c => String.fromCharCode(c.charCodeAt(0) - 0xFEE0));
}

document.getElementById("form").addEventListener("submit", async e => {
  e.preventDefault();
  const input = document.getElementById("q");
  const raw = input.value;
  if (!raw.trim()) return;
  input.value = "";
  addUser(raw);

  clearAction();
  current = null;
  CLIENT_ID = makeUuid();   // ★ ここで毎回リセット

  // ★ サーバーに「この課題の、私の進み具合」を聞く
  const { data, error } = await sb.rpc("get_progress", { p_client: CLIENT_ID, p_code: normalize(raw) });
  if (error){
    addBot("通信に失敗しました。ネットワークと config.js の設定を確認してください。");
    console.error(error);
  } else if (!data){
    addBot("「" + raw.trim() + "」は見つかりませんでした。\nJKad01A のように、半角の英数字で書いてください。");
  } else {
    startTask(data);
  }
});

/* ===== 起動 ===== */
if (SUPABASE_URL.includes("YOUR-PROJECT")){
  addBot("config.js がまだ設定されていません。\nSupabase の Project URL と publishable key を書き込んでください。");
} else {
  addBot("こんにちは！課題でつまずいたら、ここでヒントを出します。\n課題名を書いてください。（例：JKad01A）");
}
