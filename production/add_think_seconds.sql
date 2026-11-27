-- ============================================================
-- 課題ごとの待ち時間(think_seconds)に対応するための更新用SQL
-- ============================================================

-- 1) 課題ごとの待ち時間の列を追加(秒)。既存の課題は 180秒(3分) になる
alter table tasks
  add column if not exists think_seconds int not null default 180
  check (think_seconds between 1 and 3600);

-- 2) 古い版の next_hint(引数が3つ)を消す
drop function if exists next_hint(uuid, text, int);

-- 3) 新しい関数に差し替える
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
