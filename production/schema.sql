-- ============================================================
-- ECCプログラミング授業ヒントサイト  Supabase 用 SQL
-- ============================================================

-- (やり直したいときだけ、下の4行の先頭の -- を外して実行。データも消えます)
-- drop table if exists hint_views cascade;
-- drop table if exists answers    cascade;
-- drop table if exists hints      cascade;
-- drop table if exists tasks      cascade;


-- ------------------------------------------------------------
-- 1. テーブル
--    JSONの「課題 → title / hints / answer」を、4つの表に分けます
-- ------------------------------------------------------------

-- 課題(1課題=1行)
create table tasks (
  code  text primary key,          -- 例: JKad01A
  title text not null,             -- 課題のタイトル
  think_seconds int not null default 180   -- 次のヒントが見られるまでの待ち時間(秒)。3分=180
    check (think_seconds between 1 and 3600)
);

-- ヒント(1ヒント=1行)。Lv.1, Lv.2, ... を level で表す
create table hints (
  id        bigint generated always as identity primary key,
  task_code text not null references tasks(code) on delete cascade,
  level     int  not null check (level >= 1),
  body      text not null,
  unique (task_code, level)        -- 同じ課題に同じLvを2つ作れない
);

-- 解答例(1課題=1行)
create table answers (
  task_code text primary key references tasks(code) on delete cascade,
  code      text not null          -- Javaのコード全文
);

-- 「誰が・どの課題の・どのヒントを・いつ見たか」の記録
-- 待ち時間(ロック)の判定と、利用状況の集計に使います
create table hint_views (
  id        bigint generated always as identity primary key,
  client_id uuid        not null,  -- ブラウザごとのID(ログインなしで端末を区別)
  task_code text        not null references tasks(code) on delete cascade,
  level     int         not null,  -- ヒントの数+1 のときは「解答例」
  viewed_at timestamptz not null default now(),
  unique (client_id, task_code, level)
);


-- ------------------------------------------------------------
-- 2. Row Level Security (RLS)
--    RLS を有効にして、ポリシーを1つも作らない = ブラウザ(anonキー)から
--    4つの表を直接読み書きできなくなります。
--    → 開発者ツールで「全ヒント・解答例を一括取得」する手が使えない。
--    先生は Supabase の管理画面(Table Editor)から編集します。
-- ------------------------------------------------------------
alter table tasks      enable row level security;
alter table hints      enable row level security;
alter table answers    enable row level security;
alter table hint_views enable row level security;


-- ------------------------------------------------------------
-- 3. 関数(ブラウザが呼べる「窓口」はこの2つだけ)
--    security definer = 関数の作成者の権限で動く
--    → RLSで閉じた表でも、関数の中からは読める
-- ------------------------------------------------------------

-- 3-1. これまでに見たヒントと、次まで何秒待つかを返す(画面の再読み込み用)
create or replace function get_progress(p_client uuid, p_code text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_code     text;
  v_title    text;
  v_secs     int;
  v_count    int;
  v_shown    int;
  v_last     timestamptz;
  v_wait     int := 0;
  v_items    json;
begin
  select code, title, think_seconds into v_code, v_title, v_secs
    from tasks
   where lower(code) = lower(p_code);

  if v_code is null then
    return null;                                  -- 課題が見つからない
  end if;

  select count(*) into v_count from hints where task_code = v_code;

  select count(*), max(viewed_at) into v_shown, v_last
    from hint_views
   where client_id = p_client and task_code = v_code;

  -- 解答例をまだ見ていなければ、最後に見た時刻から待ち時間を計算
  if v_shown > 0 and v_shown <= v_count then
    v_wait := greatest(0, ceil(extract(epoch from (v_last + make_interval(secs => v_secs) - now())))::int);
  end if;

  -- 「すでに見た分」だけを中身つきで返す
  select coalesce(
           json_agg(
             json_build_object(
               'level',     v.level,
               'is_answer', v.level > v_count,
               'body',      case when v.level > v_count
                                 then coalesce(a.code, '')
                                 else coalesce(h.body, '') end
             ) order by v.level
           ),
           '[]'::json)
    into v_items
    from hint_views v
    left join hints   h on h.task_code = v.task_code and h.level = v.level
    left join answers a on a.task_code = v.task_code
   where v.client_id = p_client and v.task_code = v_code;

  return json_build_object(
    'code',         v_code,
    'title',        v_title,
    'hint_count',   v_count,
    'items',        v_items,
    'wait_seconds', v_wait
  );
end;
$$;


-- 3-2. 次のヒント(最後は解答例)を1つだけ返す。
--      待ち時間は、その課題の tasks.think_seconds(秒)を使う(画面からは変えられない)
create or replace function next_hint(p_client uuid, p_code text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_code     text;
  v_secs     int;
  v_count    int;
  v_shown    int;
  v_last     timestamptz;
  v_wait     int;
  v_next     int;
  v_body     text;
begin
  select code, think_seconds into v_code, v_secs
    from tasks where lower(code) = lower(p_code);
  if v_code is null then
    return json_build_object('error', 'not_found');
  end if;

  select count(*) into v_count from hints where task_code = v_code;

  select count(*), max(viewed_at) into v_shown, v_last
    from hint_views
   where client_id = p_client and task_code = v_code;

  if v_shown >= v_count + 1 then
    return json_build_object('error', 'finished');
  end if;

  if v_shown > 0 then
    v_wait := ceil(extract(epoch from (v_last + make_interval(secs => v_secs) - now())))::int;
    if v_wait > 0 then
      return json_build_object('error', 'wait', 'wait_seconds', v_wait);
    end if;
  end if;

  v_next := v_shown + 1;

  if v_next <= v_count then
    select body into v_body from hints where task_code = v_code and level = v_next;
  else
    select code into v_body from answers where task_code = v_code;
  end if;

  insert into hint_views (client_id, task_code, level) values (p_client, v_code, v_next);

  return json_build_object(
    'level',        v_next,
    'is_answer',    v_next > v_count,
    'body',         coalesce(v_body, ''),
    'hint_count',   v_count,
    'wait_seconds', case when v_next > v_count then 0 else v_secs end
  );
end;
$$;

-- ブラウザ(anon)から呼べるのは、この2つの関数だけにする
revoke execute on function get_progress(uuid, text) from public;
revoke execute on function next_hint(uuid, text)    from public;
grant  execute on function get_progress(uuid, text) to anon, authenticated;
grant  execute on function next_hint(uuid, text)    to anon, authenticated;


-- ------------------------------------------------------------
-- 4. 初期データ(JKad01A / JKad01B)
--    ヒント本文に「【Lv.1】」は不要です。画面が自動で付けます。
--    コードは $a$ ... $a$ で囲むと、" や * や \ をそのまま書けます
--    (JSONのときの \" のエスケープは不要)
-- ------------------------------------------------------------
insert into tasks (code, title) values
  ('JKad01A', '（課題のタイトルをここに）'),
  ('JKad01B', '（課題のタイトルをここに）');

insert into hints (task_code, level, body) values
  ('JKad01A', 1, 'ここに「まず何を考えるか」の大きなヒントを書く。（例：この課題で使うのは何？入力？出力？）'),
  ('JKad01A', 2, 'ここに「使うべき文法・クラス・メソッド」などの具体的なヒントを書く。'),
  ('JKad01A', 3, 'ここに「ほぼ答え」に近いヒント（処理の流れ、コードの骨組みなど）を書く。'),
  ('JKad01B', 1, 'ヒント1をここに'),
  ('JKad01B', 2, 'ヒント2をここに'),
  ('JKad01B', 3, 'ヒント3をここに');

insert into answers (task_code, code) values
  ('JKad01A', $a$public class JKad01A
{
    
}$a$),
  ('JKad01B', $a$// 解答例をここに$a$);
