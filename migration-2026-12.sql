-- 承認後にSupabase SQL Editorで実行。既存の名簿や出欠は削除しない。
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
-- ============================================================
-- DAY7 サッカー出欠管理：データベースの設計図
--
-- Supabase の SQL Editor にこのファイルの中身を丸ごと貼って
-- 「Run」を押してください。何度貼っても壊れないように書いてあります。
--
-- 【この設計のいちばん大事な考え方】
--   テーブルには誰も直接触れません。
--   RLS（行レベルセキュリティ）を全テーブルで ON にして、
--   許可ルールをひとつも書いていません。＝ anon キーでは何も読めない・書けない。
--   読み書きはすべて、下の方にある「関数」だけを窓口にして通します。
--   関数はトークン（個人リンクに埋まっている合言葉）を必ず確かめます。
--   だから、リンクを持っている本人は自分の欄しか動かせません。
-- ============================================================


-- ============================================================
-- 1. テーブル
-- ============================================================

-- チームの設定。1行だけ入る。
create table if not exists team_config (
  id          int  primary key default 1,
  team_name   text not null default 'わがチーム',
  admin_token text not null,
  constraint team_config_single_row check (id = 1)
);

-- メンバー名簿。token が「その人だけの合言葉」。
create table if not exists members (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  number     text,                                  -- 背番号。文字列にしておくと "7" も "GK" も入る
  token      text not null unique,
  active     boolean not null default true,         -- false にすると休会（過去の記録は残る）
  sort_order int not null default 0,
  created_at timestamptz not null default now()
);

-- 試合・練習の予定。
create table if not exists events (
  id         uuid primary key default gen_random_uuid(),
  event_date date not null,
  start_time time,                                  -- 未定なら空でよい
  kind       text not null default 'practice' check (kind in ('match','practice')),
  place      text,
  note       text,                                  -- 対戦相手・持ち物など
  created_at timestamptz not null default now()
);

-- 出欠の回答。
-- 「未回答」は行が無い状態で表します。行を消せば未回答に戻ります。
create table if not exists attendance (
  event_id   uuid not null references events(id)  on delete cascade,
  member_id  uuid not null references members(id) on delete cascade,
  status     text not null check (status in ('yes','no')),
  updated_at timestamptz not null default now(),
  primary key (event_id, member_id)
);

create index if not exists attendance_event_idx on attendance(event_id);

-- Google アカウントとの紐付け先。null なら「まだログインしていない人」。
-- 既にデータが入っていても壊れないよう、後から足せる形にしてある。
alter table members add column if not exists auth_user_id uuid;
create unique index if not exists members_auth_user_idx on members(auth_user_id);

-- 名簿に載せる Google アカウントのメールアドレス。
-- ここが埋まっている人は、ログインするだけで自動的に本人と分かる。
-- 招待リンクも合言葉も要らない。
alter table members add column if not exists email text;
create unique index if not exists members_email_idx on members(lower(email));

-- 予定ごとに「車を出せるか」も聞くかどうか。
-- スプレッドシートでも、聞く回と聞かない回がある。
alter table events add column if not exists asks_car boolean not null default true;

-- 車を出せるかの回答。null は未回答。
alter table attendance add column if not exists car text;
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'attendance_car_check') then
    alter table attendance add constraint attendance_car_check check (car in ('yes','no'));
  end if;
end $$;

-- チーム共通の合言葉（6桁）。メールが名簿に無い人が、自分の名前を選ぶときに使う。
alter table team_config add column if not exists join_code text;
update team_config
   set join_code = lpad((floor(random() * 1000000))::int::text, 6, '0')
 where id = 1 and join_code is null;
create index if not exists events_date_idx      on events(event_date);


-- ============================================================
-- 2. 鍵を全部かける（RLS）
--
-- enable した上でポリシーを1つも書かない＝ anon キーからは何も見えない。
-- ここを忘れると、リンクを知らない人でも全データを読み書きできてしまいます。
-- 今日いちばん大事な4行です。
-- ============================================================

alter table team_config enable row level security;
alter table members     enable row level security;
alter table events      enable row level security;
alter table attendance  enable row level security;


-- ============================================================
-- 3. 最初の1行（チーム設定）を作る
--    admin_token は管理用リンクに入る合言葉。ここで自動生成します。
-- ============================================================

insert into team_config (id, team_name, admin_token)
values (1, 'わがチーム', replace(gen_random_uuid()::text, '-', ''))
on conflict (id) do nothing;

-- 初回作成でも合言葉を必ず生成する（既存の値は変えない）。
update team_config set join_code = lpad((floor(random() * 1000000))::int::text, 6, '0')
where id = 1 and join_code is null;


-- ============================================================
-- 4. 窓口になる関数
--
--  security definer = 「関数の持ち主の権限で動く」。だから RLS を越えてテーブルを読める。
--  set search_path  = 関数が変なテーブルを掴まされないようにする安全対策。おまじないと思ってOK。
-- ============================================================

-- ---- 内部用：トークンからメンバーを引く。無ければエラー ----
create or replace function app_member_of(p_token text)
returns members
language plpgsql stable security definer set search_path = public, pg_temp
as $$
declare v_member members;
begin
  select * into v_member from members where token = p_token and active;
  if not found then
    raise exception 'リンクが正しくありません' using errcode = '28000';
  end if;
  -- 一度ログインして名簿と結びついた人の招待リンクは、そこで役目を終える。
  -- 転送された古いリンクでは入れない。
  if v_member.auth_user_id is not null then
    raise exception 'この招待リンクは使用済みです。ログインして開いてください' using errcode = '28000';
  end if;
  return v_member;
end;
$$;

-- ---- 内部用：ログイン中の人のメールアドレス ----
-- Supabase は auth.users に本人のメールを持っている。
create or replace function app_auth_email()
returns text
language sql stable security definer set search_path = public, auth, pg_temp
as $$
  select lower(u.email) from auth.users u where u.id = auth.uid()
$$;

-- ---- 内部用：ログイン中の Google アカウントから名簿を引く ----
-- auth.uid() は Supabase が用意する「いま誰がログインしているか」を返す関数。
-- 名簿にメールが載っている人は、ログインした時点で自動的に結びつける。
-- 書き込みをするので stable にはできない。
create or replace function app_member_of_auth()
returns members
language plpgsql security definer set search_path = public, pg_temp
as $$
declare
  v_member members;
  v_email  text;
begin
  if auth.uid() is null then
    raise exception 'ログインしていません' using errcode = '28000';
  end if;

  -- すでに結びついている
  select * into v_member from members where auth_user_id = auth.uid() and active;
  if found then
    return v_member;
  end if;

  -- 名簿にこのメールが載っていれば、その場で結びつける
  v_email := app_auth_email();
  if v_email is not null and v_email <> '' then
    select * into v_member
      from members
     where lower(email) = v_email and auth_user_id is null and active
       for update;
    if found then
      update members set auth_user_id = auth.uid()
       where id = v_member.id
      returning * into v_member;
      return v_member;
    end if;
  end if;

  raise exception 'このアカウントはまだ名簿と結びついていません' using errcode = '28000';
end;
$$;

-- ---- 内部用：管理トークンの確認 ----
create or replace function app_check_admin(p_admin text)
returns void
language plpgsql stable security definer set search_path = public, pg_temp
as $$
begin
  if not exists (select 1 from team_config where id = 1 and admin_token = p_admin) then
    raise exception '管理用リンクが正しくありません' using errcode = '28000';
  end if;
end;
$$;

-- ---- 内部用：予定1件を集計つきの JSON にする ----
create or replace function app_event_json(p_event events, p_member_id uuid)
returns jsonb
language sql stable security definer set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'id',         p_event.id,
    'date',       p_event.event_date,
    'start_time', p_event.start_time,
    'kind',       p_event.kind,
    'place',      p_event.place,
    'note',       p_event.note,
    'asks_car',   p_event.asks_car,
    'my_status',  (select a.status from attendance a
                    where a.event_id = p_event.id and a.member_id = p_member_id),
    'my_car',     (select a.car from attendance a
                    where a.event_id = p_event.id and a.member_id = p_member_id),
    'yes_count',  (select count(*) from attendance a join members m on m.id = a.member_id
                    where a.event_id = p_event.id and a.status = 'yes' and m.active),
    'no_count',   (select count(*) from attendance a join members m on m.id = a.member_id
                    where a.event_id = p_event.id and a.status = 'no'  and m.active),
    'car_count',  (select count(*) from attendance a join members m on m.id = a.member_id
                    where a.event_id = p_event.id and a.car = 'yes' and m.active)
  );
$$;


-- ============================================================
-- 4-1. メンバー用の関数
-- ============================================================

-- ---- 内部用：ホーム画面の中身。窓口が2つ（招待リンク／ログイン）あるので切り出す ----
create or replace function app_home_json(v_member members)
returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp
as $$
declare
  v_today date := (now() at time zone 'Asia/Tokyo')::date;
begin
  return jsonb_build_object(
    'team',         (select team_name from team_config where id = 1),
    'me',           jsonb_build_object('id', v_member.id, 'name', v_member.name,
                      'number', v_member.number, 'linked', v_member.auth_user_id is not null),
    'member_count', (select count(*) from members where active),
    'events', coalesce((
      select jsonb_agg(app_event_json(e, v_member.id) order by e.event_date, e.start_time nulls last)
      from events e
      where e.event_date >= v_today
    ), '[]'::jsonb),
    'past', coalesce((
      select jsonb_agg(app_event_json(e, v_member.id) order by e.event_date desc)
      from events e
      where e.event_date < v_today
    ), '[]'::jsonb)
  );
end;
$$;

-- 招待リンクを開いたときに呼ぶ（まだログインしていない人）。
create or replace function member_home(p_token text)
returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp
as $$
begin
  return app_home_json(app_member_of(p_token));
end;
$$;

-- ログイン済みの人が開いたときに呼ぶ。引数は要らない。誰かは auth.uid() が知っている。
create or replace function me_home()
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
begin
  return app_home_json(app_member_of_auth());
end;
$$;

-- 出席・欠席を答える。p_status に null を渡すと未回答に戻る。
-- p_car は「車を出せるか」。引数を増やしたので、古い形は先に消す。
drop function if exists set_status(text, uuid, text);
create or replace function set_status(p_token text, p_event_id uuid, p_status text,
                                      p_car text default null)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
declare v_member members;
begin
  v_member := app_member_of(p_token);

  if p_car is not null and p_car not in ('yes','no') then
    raise exception '車の値が不正です';
  end if;

  if p_status is null then
    delete from attendance where event_id = p_event_id and member_id = v_member.id;
  elsif p_status in ('yes','no') then
    insert into attendance (event_id, member_id, status, car, updated_at)
    values (p_event_id, v_member.id, p_status, p_car, now())
    on conflict (event_id, member_id)
      do update set status = excluded.status, car = excluded.car, updated_at = now();
  else
    raise exception '出欠の値が不正です';
  end if;

  return member_home(p_token);
end;
$$;

-- 予定を開いたときに「誰が出席で誰が未回答か」を見る。
create or replace function event_detail(p_token text, p_event_id uuid)
returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp
as $$
begin
  perform app_member_of(p_token);

  return jsonb_build_object(
    'roster', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', m.id, 'name', m.name, 'number', m.number,
               'status', (select a.status from attendance a
                           where a.event_id = p_event_id and a.member_id = m.id),
               'car', (select a.car from attendance a
                        where a.event_id = p_event_id and a.member_id = m.id))
             order by m.sort_order, m.name)
      from members m where m.active
    ), '[]'::jsonb)
  );
end;
$$;


-- 招待リンクを、いまログインしている Google アカウントに結びつける。
-- これが「一度きりの招待状」の実体。成功するとホーム画面の中身が返る。
create or replace function claim_member(p_token text)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
declare v_member members;
begin
  if auth.uid() is null then
    raise exception 'ログインしてから招待リンクを開いてください' using errcode = '28000';
  end if;

  -- for update で行を押さえる。押さえないと、同じ招待リンクを2人が同時に開いたとき
  -- 双方が「まだ空いている」と判断して、後から書いた方が席を奪える。
  select * into v_member from members where token = p_token and active for update;
  if not found then
    raise exception '招待リンクが正しくありません' using errcode = '28000';
  end if;

  -- 他人が使い終わった招待リンクは受け付けない
  if v_member.auth_user_id is not null and v_member.auth_user_id <> auth.uid() then
    raise exception 'この招待リンクは既に使われています' using errcode = '28000';
  end if;

  -- 同じアカウントが二人分の席を持たないようにする
  if exists (select 1 from members m where m.auth_user_id = auth.uid() and m.id <> v_member.id) then
    raise exception 'このアカウントは既に別のメンバーとして登録されています' using errcode = '28000';
  end if;

  update members set auth_user_id = auth.uid() where id = v_member.id
    returning * into v_member;

  return app_home_json(v_member);
end;
$$;

-- 合言葉を入れて、まだ誰にも結びついていない名簿の一覧を見る。
-- ログインしている人にしか返さない。
create or replace function roster_by_code(p_code text)
returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp
as $$
begin
  if auth.uid() is null then
    raise exception 'ログインしてください' using errcode = '28000';
  end if;
  if p_code is null or p_code <> (select join_code from team_config where id = 1) then
    raise exception '合言葉が違います' using errcode = '28000';
  end if;

  return jsonb_build_object(
    'team', (select team_name from team_config where id = 1),
    'members', coalesce((
      select jsonb_agg(jsonb_build_object('id', m.id, 'name', m.name, 'number', m.number)
             order by m.sort_order, m.name)
      from members m where m.active and m.auth_user_id is null
    ), '[]'::jsonb));
end;
$$;

-- 合言葉つきで、名簿の自分を選んで結びつける。
create or replace function claim_member_by_code(p_code text, p_member_id uuid)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
declare v_member members;
begin
  if auth.uid() is null then
    raise exception 'ログインしてください' using errcode = '28000';
  end if;
  if p_code is null or p_code <> (select join_code from team_config where id = 1) then
    raise exception '合言葉が違います' using errcode = '28000';
  end if;

  select * into v_member from members where id = p_member_id and active for update;
  if not found then
    raise exception 'その人は名簿にいません' using errcode = '28000';
  end if;
  if v_member.auth_user_id is not null then
    raise exception 'その人は既に登録済みです' using errcode = '28000';
  end if;
  if exists (select 1 from members m where m.auth_user_id = auth.uid()) then
    raise exception 'このアカウントは既に別のメンバーとして登録されています' using errcode = '28000';
  end if;

  update members
     set auth_user_id = auth.uid(),
         email = coalesce(email, app_auth_email())
   where id = v_member.id
  returning * into v_member;

  return app_home_json(v_member);
end;
$$;

-- 出席・欠席を答える（ログイン済み）。null を渡すと未回答に戻る。
drop function if exists me_set_status(uuid, text);
create or replace function me_set_status(p_event_id uuid, p_status text,
                                         p_car text default null)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
declare v_member members;
begin
  v_member := app_member_of_auth();

  if p_car is not null and p_car not in ('yes','no') then
    raise exception '車の値が不正です';
  end if;

  if p_status is null then
    delete from attendance where event_id = p_event_id and member_id = v_member.id;
  elsif p_status in ('yes','no') then
    insert into attendance (event_id, member_id, status, car, updated_at)
    values (p_event_id, v_member.id, p_status, p_car, now())
    on conflict (event_id, member_id)
      do update set status = excluded.status, car = excluded.car, updated_at = now();
  else
    raise exception '出欠の値が不正です';
  end if;

  return app_home_json(v_member);
end;
$$;

-- 予定を開いたときに「誰が出席で誰が未回答か」を見る（ログイン済み）。
create or replace function me_event_detail(p_event_id uuid)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
begin
  perform app_member_of_auth();

  return jsonb_build_object(
    'roster', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', m.id, 'name', m.name, 'number', m.number,
               'status', (select a.status from attendance a
                           where a.event_id = p_event_id and a.member_id = m.id),
               'car', (select a.car from attendance a
                        where a.event_id = p_event_id and a.member_id = m.id))
             order by m.sort_order, m.name)
      from members m where m.active
    ), '[]'::jsonb)
  );
end;
$$;

-- 自分の表示名を変える。実名で運用するので、表記のゆれは本人が直せる方がよい。
create or replace function me_set_name(p_name text)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
declare
  v_member members;
  v_name   text := btrim(coalesce(p_name, ''));
begin
  v_member := app_member_of_auth();

  if v_name = '' then
    raise exception '名前を入力してください';
  end if;
  if length(v_name) > 40 then
    raise exception '名前が長すぎます（40文字まで）';
  end if;

  update members set name = v_name where id = v_member.id
    returning * into v_member;

  return app_home_json(v_member);
end;
$$;


-- ============================================================
-- 4-2. 管理用の関数（すべて管理トークンを確かめる）
-- ============================================================

create or replace function admin_home(p_admin text)
returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp
as $$
declare v_today date := (now() at time zone 'Asia/Tokyo')::date;
begin
  perform app_check_admin(p_admin);

  return jsonb_build_object(
    'team', (select team_name from team_config where id = 1),
    'join_code', (select join_code from team_config where id = 1),
    'members', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', m.id, 'name', m.name, 'number', m.number,
               'active', m.active, 'token', m.token, 'sort_order', m.sort_order,
               'linked', m.auth_user_id is not null, 'email', m.email)
             order by m.sort_order, m.name)
      from members m
    ), '[]'::jsonb),
    'events', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', e.id, 'date', e.event_date, 'start_time', e.start_time,
               'kind', e.kind, 'place', e.place, 'note', e.note,
               'asks_car', e.asks_car,
               'yes_count', (select count(*) from attendance a join members m on m.id = a.member_id
                              where a.event_id = e.id and a.status = 'yes' and m.active),
               'no_count',  (select count(*) from attendance a join members m on m.id = a.member_id
                              where a.event_id = e.id and a.status = 'no'  and m.active),
               'car_count', (select count(*) from attendance a join members m on m.id = a.member_id
                              where a.event_id = e.id and a.car = 'yes' and m.active),
               'answers',   (select coalesce(jsonb_object_agg(a.member_id, a.status), '{}'::jsonb)
                              from attendance a where a.event_id = e.id),
               'cars',      (select coalesce(jsonb_object_agg(a.member_id, a.car), '{}'::jsonb)
                              from attendance a where a.event_id = e.id and a.car is not null))
             order by e.event_date desc, e.start_time nulls last)
      from events e
      where e.event_date >= v_today - 90
    ), '[]'::jsonb)
  );
end;
$$;

-- 名簿の一括登録。スプレッドシートから名前を貼り付けて使う。
-- 同じ名前が既にいる場合は飛ばす。
create or replace function admin_add_members(p_admin text, p_names text[])
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
declare
  v_name  text;
  v_next  int;
  v_added int := 0;
begin
  perform app_check_admin(p_admin);
  select coalesce(max(sort_order), 0) into v_next from members;

  foreach v_name in array p_names loop
    v_name := btrim(v_name);
    continue when v_name = '';
    continue when exists (select 1 from members m where m.name = v_name);

    v_next := v_next + 1;
    insert into members (name, token, sort_order)
    values (v_name, replace(gen_random_uuid()::text, '-', ''), v_next);
    v_added := v_added + 1;
  end loop;

  return jsonb_build_object('added', v_added) || admin_home(p_admin);
end;
$$;

create or replace function admin_update_member(
  p_admin text, p_member_id uuid, p_name text, p_number text, p_active boolean)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
begin
  perform app_check_admin(p_admin);
  update members
     set name   = coalesce(nullif(btrim(p_name), ''), name),
         number = nullif(btrim(coalesce(p_number, '')), ''),
         active = coalesce(p_active, active)
   where id = p_member_id;
  return admin_home(p_admin);
end;
$$;

-- 個人リンクが流出したとき用。合言葉を作り直すと、古いリンクは無効になる。
create or replace function admin_reissue_token(p_admin text, p_member_id uuid)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
begin
  perform app_check_admin(p_admin);
  update members set token = replace(gen_random_uuid()::text, '-', '') where id = p_member_id;
  return admin_home(p_admin);
end;
$$;

drop function if exists admin_save_event(text, uuid, date, time, text, text, text);
create or replace function admin_save_event(
  p_admin text, p_event_id uuid, p_date date, p_time time,
  p_kind text, p_place text, p_note text, p_asks_car boolean default true)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
begin
  perform app_check_admin(p_admin);

  if p_kind not in ('match','practice') then
    raise exception '種別は match か practice です';
  end if;

  if p_event_id is null then
    insert into events (event_date, start_time, kind, place, note, asks_car)
    values (p_date, p_time, p_kind, nullif(btrim(coalesce(p_place,'')),''),
            nullif(btrim(coalesce(p_note,'')),''), coalesce(p_asks_car, true));
  else
    update events
       set event_date = p_date, start_time = p_time, kind = p_kind,
           place = nullif(btrim(coalesce(p_place,'')),''),
           note  = nullif(btrim(coalesce(p_note,'')),''),
           asks_car = coalesce(p_asks_car, asks_car)
     where id = p_event_id;
  end if;

  return admin_home(p_admin);
end;
$$;

create or replace function admin_delete_event(p_admin text, p_event_id uuid)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
begin
  perform app_check_admin(p_admin);
  delete from events where id = p_event_id;   -- 出欠も一緒に消える（on delete cascade）
  return admin_home(p_admin);
end;
$$;

-- マネージャーによる代理入力。LINEで個別に返事が来たとき用。
drop function if exists admin_set_status(text, uuid, uuid, text);
create or replace function admin_set_status(
  p_admin text, p_event_id uuid, p_member_id uuid, p_status text,
  p_car text default null)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
begin
  perform app_check_admin(p_admin);

  if p_car is not null and p_car not in ('yes','no') then
    raise exception '車の値が不正です';
  end if;

  if p_status is null then
    delete from attendance where event_id = p_event_id and member_id = p_member_id;
  elsif p_status in ('yes','no') then
    insert into attendance (event_id, member_id, status, car, updated_at)
    values (p_event_id, p_member_id, p_status, p_car, now())
    on conflict (event_id, member_id)
      do update set status = excluded.status, car = excluded.car, updated_at = now();
  else
    raise exception '出欠の値が不正です';
  end if;

  return admin_home(p_admin);
end;
$$;

-- 管理用リンクが漏れたとき用。これが無いと Supabase の SQL Editor を開くしかない。
-- 新しいトークンを返すので、押した本人はそのまま新しいURLへ移れる。
create or replace function admin_reissue_admin_token(p_admin text)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
declare v_new text := replace(gen_random_uuid()::text, '-', '');
begin
  perform app_check_admin(p_admin);
  update team_config set admin_token = v_new where id = 1;
  return jsonb_build_object('admin_token', v_new);
end;
$$;

-- 合言葉を作り直す。漏れたとき用。
create or replace function admin_reissue_join_code(p_admin text)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
begin
  perform app_check_admin(p_admin);
  update team_config
     set join_code = lpad((floor(random() * 1000000))::int::text, 6, '0')
   where id = 1;
  return admin_home(p_admin);
end;
$$;

-- 名簿にメールアドレスを登録する。ここが埋まっている人は、
-- ログインするだけで自動的に本人と判別される。
create or replace function admin_set_member_email(p_admin text, p_member_id uuid, p_email text)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
declare v_email text := lower(btrim(coalesce(p_email, '')));
begin
  perform app_check_admin(p_admin);

  if v_email = '' then
    update members set email = null where id = p_member_id;
    return admin_home(p_admin);
  end if;

  if v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then
    raise exception 'メールアドレスの形になっていません: %', v_email;
  end if;
  if exists (select 1 from members m where lower(m.email) = v_email and m.id <> p_member_id) then
    raise exception 'そのメールアドレスは別のメンバーに登録済みです';
  end if;

  update members set email = v_email where id = p_member_id;
  return admin_home(p_admin);
end;
$$;

-- スプレッドシートから「名前<タブ>メール」を貼って一括で取り込む。
-- 既にいる名前は、メールだけ更新する。
create or replace function admin_import_members(p_admin text, p_rows text[])
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
declare
  v_row     text;
  v_parts   text[];
  v_name    text;
  v_email   text;
  v_next    int;
  v_added   int := 0;
  v_updated int := 0;
  v_id      uuid;
begin
  perform app_check_admin(p_admin);
  select coalesce(max(sort_order), 0) into v_next from members;

  foreach v_row in array p_rows loop
    v_parts := regexp_split_to_array(v_row, E'[\t,]');
    v_name  := btrim(coalesce(v_parts[1], ''));
    v_email := lower(btrim(coalesce(v_parts[2], '')));
    continue when v_name = '';
    if v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then
      v_email := null;
    end if;

    select id into v_id from members m where m.name = v_name;
    if found then
      if v_email is not null
         and not exists (select 1 from members x where lower(x.email) = v_email and x.id <> v_id) then
        update members set email = v_email where id = v_id;
        v_updated := v_updated + 1;
      end if;
    else
      if v_email is not null and exists (select 1 from members x where lower(x.email) = v_email) then
        v_email := null;   -- 既に他の人に使われている
      end if;
      v_next := v_next + 1;
      insert into members (name, email, token, sort_order)
      values (v_name, v_email, replace(gen_random_uuid()::text, '-', ''), v_next);
      v_added := v_added + 1;
    end if;
  end loop;

  return jsonb_build_object('added', v_added, 'updated', v_updated) || admin_home(p_admin);
end;
$$;

create or replace function admin_rename_team(p_admin text, p_name text)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp
as $$
begin
  perform app_check_admin(p_admin);
  update team_config set team_name = coalesce(nullif(btrim(p_name),''), team_name) where id = 1;
  return admin_home(p_admin);
end;
$$;


-- ============================================================
-- 5. 内部用の関数は外から呼べないようにする
-- ============================================================

revoke execute on function app_member_of(text)        from public, anon, authenticated;
revoke execute on function app_check_admin(text)      from public, anon, authenticated;
revoke execute on function app_event_json(events,uuid) from public, anon, authenticated;
revoke execute on function app_member_of_auth()        from public, anon, authenticated;
revoke execute on function app_home_json(members)      from public, anon, authenticated;
revoke execute on function app_auth_email()            from public, anon, authenticated;


-- ============================================================
-- 6. 管理用リンクの合言葉を確認する
--    ここに出た文字列が、あなただけの管理画面の鍵です。
--    admin.html#<この文字列> で管理画面が開きます。人に見せないでください。
-- ============================================================



-- schema.sql の後に適用。チーム共有リンクはアカウント不要の共同編集用の鍵。
-- 管理鍵とは別。すべてのテーブルはRLS、入口はteam_home/team_writeだけ。
alter table team_config add column if not exists shared_token text;
alter table team_config add column if not exists data_version bigint not null default 0;
alter table team_config add column if not exists year_start_month int not null default 4;
alter table team_config add column if not exists main_fee int not null default 300;
alter table team_config add column if not exists junior_fee int not null default 100;
alter table team_config add column if not exists main_opening bigint not null default 0;
alter table team_config add column if not exists junior_opening bigint not null default 0;
alter table team_config add column if not exists bib_guide text not null default '各自で持ち帰り、洗濯・管理。卒部・退会時に返却してください。';
update team_config set shared_token = replace(gen_random_uuid()::text,'-','') where shared_token is null;

alter table members add column if not exists squad text not null default 'main' check (squad in ('main','junior'));
alter table members add column if not exists member_role text not null default 'player' check (member_role in ('player','staff','ac','guest'));
alter table members add column if not exists affiliation text not null default '';
alter table members add column if not exists grade text not null default '';
alter table members add column if not exists proxy_name text not null default '';
alter table members add column if not exists jersey text not null default '';
alter table events add column if not exists squad text not null default 'main' check (squad in ('main','junior'));
alter table events add column if not exists end_time time;
alter table events add column if not exists deadline date;
alter table events add column if not exists booking_person text not null default '';
alter table events add column if not exists cleaning boolean not null default false;
alter table attendance add column if not exists note text not null default '';
alter table attendance add column if not exists confirmed boolean not null default false;

create table if not exists team_guests (
 id uuid primary key default gen_random_uuid(), event_id uuid not null references events(id) on delete cascade,
 name text not null check (length(name) between 1 and 80), invited_by text not null default '',
 status text not null default 'yes' check (status in ('yes','no')), car boolean not null default false,
 note text not null default ''
);
create table if not exists team_notices (
 id uuid primary key default gen_random_uuid(), squad text not null check (squad in ('main','junior')),
 member_id uuid references members(id) on delete set null, body text not null check (length(body) between 1 and 2000),
 notice_date date not null default current_date, resolved boolean not null default false,
 confirmed_by text not null default '', created_at timestamptz not null default now()
);
create table if not exists team_ledger (
 id uuid primary key default gen_random_uuid(), squad text not null check (squad in ('main','junior')),
 entry_date date not null, description text not null check (length(description) between 1 and 200),
 expense int not null default 0 check (expense between 0 and 100000000),
 fee int not null default 0 check (fee between 0 and 1000000),
 people int not null default 0 check (people between 0 and 10000),
 income int check (income between 0 and 100000000),
 planned boolean not null default false, note text not null default '', created_at timestamptz not null default now()
);
create table if not exists team_bibs (
 id uuid primary key default gen_random_uuid(), number text not null unique check (length(number) between 1 and 20),
 member_id uuid references members(id) on delete set null,
 state text not null default 'available' check (state in ('available','loaned','return_due','returned')),
 loan_date date, return_date date, note text not null default ''
);
create table if not exists team_history (
 id bigint generated always as identity primary key, actor text not null, action text not null,
 entity text not null, before_value jsonb, after_value jsonb, created_at timestamptz not null default now()
);
create index if not exists team_guests_event_idx on team_guests(event_id);
create index if not exists team_notices_squad_idx on team_notices(squad, notice_date);
create index if not exists team_ledger_squad_idx on team_ledger(squad, entry_date);
create index if not exists team_history_entity_idx on team_history(entity,id);
alter table team_guests enable row level security;
alter table team_notices enable row level security;
alter table team_ledger enable row level security;
alter table team_bibs enable row level security;
alter table team_history enable row level security;

create or replace function app_team_access(p_key text, p_admin boolean) returns void
language plpgsql stable security definer set search_path=public,pg_temp as $$
begin
 if not exists(select 1 from team_config where id=1 and
   case when p_admin is true then admin_token=p_key else shared_token=p_key end) then
   raise exception 'チームの共有リンクまたは管理リンクを確認してください' using errcode='28000';
 end if;
end $$;
revoke all on function app_team_access(text,boolean) from public,anon,authenticated;

create or replace function app_team_home_core(p_key text,p_admin boolean default false) returns jsonb
language plpgsql security definer set search_path=public,pg_temp as $$
declare result jsonb;
begin
 perform app_team_access(p_key,p_admin);
 select jsonb_build_object('team',team_name,'version',data_version,'year_start_month',year_start_month,
   'main_fee',main_fee,'junior_fee',junior_fee,'main_opening',main_opening,'junior_opening',junior_opening,
   'bib_guide',bib_guide,'admin',p_admin is true) into result from team_config where id=1;
 -- メール、個人鍵、認証ID、管理鍵は共同編集画面に返さない。
 return result || jsonb_build_object(
  'members',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name,'number',number,'active',active,
   'squad',squad,'member_role',member_role,'affiliation',affiliation,'grade',grade,'proxy_name',proxy_name,'jersey',jersey)
   order by sort_order,created_at,id) from members),'[]'::jsonb),
  'events',coalesce((select jsonb_agg(to_jsonb(e) order by event_date,start_time,id) from events e),'[]'::jsonb),
  'answers',coalesce((select jsonb_agg(to_jsonb(a)) from attendance a),'[]'::jsonb),
  'guests',coalesce((select jsonb_agg(to_jsonb(g) order by id) from team_guests g),'[]'::jsonb),
  'notices',coalesce((select jsonb_agg(to_jsonb(n) order by notice_date desc,created_at desc) from team_notices n),'[]'::jsonb),
  'ledger',coalesce((select jsonb_agg(to_jsonb(l) order by entry_date,created_at,id) from team_ledger l),'[]'::jsonb),
  'bibs',coalesce((select jsonb_agg(to_jsonb(b) order by number) from team_bibs b),'[]'::jsonb),
  'history',coalesce((select jsonb_agg(to_jsonb(h) order by id desc) from
   (select * from team_history order by id desc limit 200) h),'[]'::jsonb));
end $$;

create or replace function admin_shared_link(p_admin text) returns text
language plpgsql stable security definer set search_path=public,pg_temp as $$
begin
 perform app_check_admin(p_admin);
 return (select shared_token from team_config where id=1);
end $$;

create or replace function app_team_write_core(p_key text,p_admin boolean,p_version bigint,p_actor text,p_action text,p_data jsonb)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare old_value jsonb; new_value jsonb; entity_key text; item uuid; mid uuid; eid uuid;
 cfg team_config; hist team_history; current_value jsonb; s text; name_value text;
begin
 -- 全更新を短い行ロックで直列化し、別端末の変更を黙って上書きしない。
 select * into cfg from team_config where id=1 for update;
 perform app_team_access(p_key,p_admin);
 if p_version is distinct from cfg.data_version then
  raise exception '他の人の変更があります。更新してからもう一度入力してください' using errcode='PT409';
 end if;
 if p_actor is null or length(trim(p_actor)) not between 1 and 80 then raise exception '入力者名を1〜80文字で入力してください'; end if;
 if p_data is null or jsonb_typeof(p_data) <> 'object' then raise exception '入力形式が正しくありません'; end if;
 if octet_length(p_data::text)>20000 then raise exception '入力が長すぎます'; end if;
 if p_action in ('event','delete_event','ledger','delete_ledger','archive_member','settings','rotate_link') and p_admin is not true
  -- 会計係（finance.sql）はメイン会計の記録・修正・削除だけできる。
  and not (p_action in ('ledger','delete_ledger') and app_is_treasurer(p_key)) then
  raise exception '管理者だけが変更できます' using errcode='42501';
 end if;
 item := nullif(p_data->>'id','')::uuid;
 if p_action='member' then
  s := p_data->>'squad'; name_value := trim(p_data->>'name');
  if name_value is null or length(name_value) not between 1 and 80 then raise exception '名前を1〜80文字で入力してください'; end if;
  if s is null or s not in ('main','junior') then raise exception 'グループを選んでください'; end if;
  if item is null then
   insert into members(name,token,squad,member_role) values(name_value,replace(gen_random_uuid()::text,'-',''),s,coalesce(p_data->>'member_role','player')) returning id into item;
  else
   select jsonb_build_object('id',id,'name',name,'squad',squad,'member_role',member_role,'number',number,'affiliation',affiliation,'grade',grade,'jersey',jersey,'proxy_name',proxy_name)
    into old_value from members where id=item and active;
   if not found then raise exception 'メンバーが見つかりません'; end if;
   if s <> old_value->>'squad' then raise exception '登録後のグループ変更はできません'; end if;
  end if;
  update members set name=name_value, member_role=coalesce(p_data->>'member_role','player'),number=left(coalesce(p_data->>'number',''),20),
   affiliation=left(coalesce(p_data->>'affiliation',''),200),grade=left(coalesce(p_data->>'grade',''),40),
   jersey=left(coalesce(p_data->>'jersey',''),20),proxy_name=left(coalesce(p_data->>'proxy_name',''),80) where id=item;
  select jsonb_build_object('id',id,'name',name,'squad',squad,'member_role',member_role,'number',number,'affiliation',affiliation,'grade',grade,'jersey',jersey,'proxy_name',proxy_name)
   into new_value from members where id=item;
  entity_key := 'member:'||item;
 elsif p_action='archive_member' then
  select jsonb_build_object('id',id,'name',name,'active',active,'number',number,'squad',squad) into old_value from members where id=item;
  if not found then raise exception 'メンバーが見つかりません'; end if;
  update members set active=coalesce((p_data->>'active')::boolean,false) where id=item;
  -- 名簿番号を前に詰める（finance.sql）。削除した人の番号は外し、元に戻した人は最後の番号にする。
  perform app_member_number_on_archive(item);
  new_value := old_value||jsonb_build_object('active',coalesce((p_data->>'active')::boolean,false),'number',(select number from members where id=item)); entity_key:='member:'||item;
 elsif p_action='event' then
  if item is null then
   insert into events(event_date,squad) values((p_data->>'event_date')::date,p_data->>'squad') returning id into item;
  else
   select to_jsonb(e) into old_value from events e where id=item;
   if not found then raise exception '予定が見つかりません'; end if;
   if p_data->>'squad' is distinct from old_value->>'squad' then raise exception '登録後のグループ変更はできません'; end if;
  end if;
  if nullif(p_data->>'start_time','')::time >= nullif(p_data->>'end_time','')::time then raise exception '終了時刻は開始より後にしてください'; end if;
  if nullif(p_data->>'deadline','')::date > (p_data->>'event_date')::date then raise exception '締切は開催日以前にしてください'; end if;
  update events set event_date=(p_data->>'event_date')::date, start_time=nullif(p_data->>'start_time','')::time,
   end_time=nullif(p_data->>'end_time','')::time,deadline=nullif(p_data->>'deadline','')::date,
   kind=coalesce(p_data->>'kind','practice'),place=left(coalesce(p_data->>'place',''),200),note=left(coalesce(p_data->>'note',''),2000),
   booking_person=left(coalesce(p_data->>'booking_person',''),80),cleaning=coalesce((p_data->>'cleaning')::boolean,false),
   asks_car=coalesce((p_data->>'asks_car')::boolean,false) where id=item;
  -- ポイント対象（points.sql）。指定がなければ対象のまま。
  if p_data ? 'points_target' then update events set points_target=coalesce((p_data->>'points_target')::boolean,true) where id=item; end if;
  if not (select asks_car from events where id=item) then
   update attendance set car=null where event_id=item;
   update team_guests set car=false where event_id=item;
  end if;
  select to_jsonb(e) into new_value from events e where id=item; entity_key:='event:'||item;
 elsif p_action='delete_event' then
  select to_jsonb(e) into old_value from events e where id=item;
  if not found then raise exception '予定が見つかりません'; end if;
  delete from events where id=item; entity_key:='event:'||item;
 elsif p_action='answer' then
  mid := (p_data->>'member_id')::uuid; eid := (p_data->>'event_id')::uuid;
  if not exists(select 1 from members m join events e on e.squad=m.squad where m.id=mid and e.id=eid and m.active) then raise exception '同じグループのメンバーと予定を選んでください'; end if;
  select to_jsonb(a) into old_value from attendance a where member_id=mid and event_id=eid;
  s:=nullif(p_data->>'status','');
  if s is null then
   delete from attendance where member_id=mid and event_id=eid;
  else
   insert into attendance(event_id,member_id,status,car,note,confirmed) values(eid,mid,s,
    case when s='yes' and (select asks_car from events where id=eid) then nullif(p_data->>'car','') else null end,
    left(coalesce(p_data->>'note',''),1000),coalesce((p_data->>'confirmed')::boolean,false))
   on conflict(event_id,member_id) do update set status=excluded.status,car=excluded.car,note=excluded.note,confirmed=excluded.confirmed,updated_at=now();
   select to_jsonb(a) into new_value from attendance a where member_id=mid and event_id=eid;
  end if;
  entity_key:='answer:'||eid||':'||mid;
 elsif p_action='guest' then
  eid:=(p_data->>'event_id')::uuid; name_value:=trim(p_data->>'name');
  if item is not null then
   select to_jsonb(g) into old_value from team_guests g where id=item and event_id=eid;
   if not found then raise exception '助っ人が見つかりません'; end if;
  end if;
  item:=coalesce(item,gen_random_uuid());
  insert into team_guests(id,event_id,name,invited_by,status,car,note)
   values(item,eid,name_value,left(coalesce(p_data->>'invited_by',''),80),coalesce(p_data->>'status','yes'),
   coalesce(p_data->>'status','yes')='yes' and coalesce((p_data->>'car')::boolean,false) and (select asks_car from events where id=eid),left(coalesce(p_data->>'note',''),1000))
   on conflict(id) do update set name=excluded.name,invited_by=excluded.invited_by,status=excluded.status,car=excluded.car,note=excluded.note;
  select to_jsonb(g) into new_value from team_guests g where id=item; entity_key:='guest:'||item;
 elsif p_action='delete_guest' then
  select to_jsonb(g) into old_value from team_guests g where id=item;
  if not found then raise exception '助っ人が見つかりません'; end if;
  delete from team_guests where id=item; entity_key:='guest:'||item;
 elsif p_action='notice' then
  if item is not null then
   select to_jsonb(n) into old_value from team_notices n where id=item;
   if not found then raise exception '伝達事項が見つかりません'; end if;
  end if;
  s:=p_data->>'squad';mid:=nullif(p_data->>'member_id','')::uuid;
  if mid is not null and not exists(select 1 from members where id=mid and squad=s) then raise exception 'グループが一致しません'; end if;
  item:=coalesce(item,gen_random_uuid());
  insert into team_notices(id,squad,member_id,body,notice_date,resolved,confirmed_by)
   values(item,s,mid,trim(p_data->>'body'),(p_data->>'notice_date')::date,coalesce((p_data->>'resolved')::boolean,false),
    case when coalesce((p_data->>'confirmed')::boolean,false) then trim(p_actor) else '' end)
   on conflict(id) do update set member_id=excluded.member_id,body=excluded.body,notice_date=excluded.notice_date,resolved=excluded.resolved,confirmed_by=excluded.confirmed_by;
  select to_jsonb(n) into new_value from team_notices n where id=item; entity_key:='notice:'||item;
 elsif p_action='ledger' then
  if item is not null then
   select to_jsonb(l) into old_value from team_ledger l where id=item;
   if not found then raise exception '会計記録が見つかりません'; end if;
  end if;
  if p_admin is not true and (p_data->>'squad' is distinct from 'main' or coalesce(old_value->>'squad','main')<>'main') then
   raise exception '会計係はメイン会計だけ編集できます' using errcode='42501';
  end if;
  -- 回ごとの記録（finance.sql）：対象の予定とメンバー参加数（ポイントで支払った人数）。
  eid:=nullif(p_data->>'event_id','')::uuid;
  if eid is not null and not exists(select 1 from events where id=eid and squad=p_data->>'squad') then raise exception '対象の予定が見つかりません'; end if;
  item:=coalesce(item,gen_random_uuid());
  insert into team_ledger(id,squad,entry_date,description,expense,fee,people,income,planned,note,member_people,event_id)
   values(item,p_data->>'squad',(p_data->>'entry_date')::date,trim(p_data->>'description'),coalesce((p_data->>'expense')::int,0),
    coalesce((p_data->>'fee')::int,0),coalesce((p_data->>'people')::int,0),nullif(p_data->>'income','')::int,
    coalesce((p_data->>'planned')::boolean,false),left(coalesce(p_data->>'note',''),1000),
    coalesce(nullif(p_data->>'member_people','')::int,0),eid)
   on conflict(id) do update set entry_date=excluded.entry_date,description=excluded.description,expense=excluded.expense,
    fee=excluded.fee,people=excluded.people,income=excluded.income,planned=excluded.planned,note=excluded.note,
    member_people=excluded.member_people,event_id=excluded.event_id;
  select to_jsonb(l) into new_value from team_ledger l where id=item; entity_key:='ledger:'||item;
 elsif p_action='delete_ledger' then
  select to_jsonb(l) into old_value from team_ledger l where id=item;
  if not found then raise exception '会計記録が見つかりません'; end if;
  if p_admin is not true and old_value->>'squad'<>'main' then raise exception '会計係はメイン会計だけ編集できます' using errcode='42501'; end if;
  delete from team_ledger where id=item; entity_key:='ledger:'||item;
 elsif p_action='bib' then
  if item is not null then
   select to_jsonb(b) into old_value from team_bibs b where id=item;
   if not found then raise exception 'ビブスが見つかりません'; end if;
  end if;
  mid:=nullif(p_data->>'member_id','')::uuid;
  if mid is not null and not exists(select 1 from members where id=mid and squad='junior' and active) then raise exception 'ジュニアのメンバーを選んでください'; end if;
  if p_data->>'state' in ('loaned','return_due') and mid is null then raise exception '貸出先を選んでください'; end if;
  item:=coalesce(item,gen_random_uuid());
  insert into team_bibs(id,number,member_id,state,loan_date,return_date,note) values(item,trim(p_data->>'number'),mid,p_data->>'state',
   nullif(p_data->>'loan_date','')::date,nullif(p_data->>'return_date','')::date,left(coalesce(p_data->>'note',''),1000))
   on conflict(id) do update set number=excluded.number,member_id=excluded.member_id,state=excluded.state,loan_date=excluded.loan_date,return_date=excluded.return_date,note=excluded.note;
  select to_jsonb(b) into new_value from team_bibs b where id=item; entity_key:='bib:'||item;
 elsif p_action='settings' then
  if (p_data->>'year_start_month')::int not between 1 and 12 or (p_data->>'main_fee')::int not between 0 and 1000000 or (p_data->>'junior_fee')::int not between 0 and 1000000 then raise exception '設定値を確認してください'; end if;
  old_value:=jsonb_build_object('year_start_month',cfg.year_start_month,'main_fee',cfg.main_fee,'junior_fee',cfg.junior_fee,'main_opening',cfg.main_opening,'junior_opening',cfg.junior_opening,'bib_guide',cfg.bib_guide);
  update team_config set year_start_month=(p_data->>'year_start_month')::int,main_fee=(p_data->>'main_fee')::int,junior_fee=(p_data->>'junior_fee')::int,
   main_opening=(p_data->>'main_opening')::bigint,junior_opening=(p_data->>'junior_opening')::bigint,bib_guide=left(coalesce(p_data->>'bib_guide',''),2000) where id=1;
  if p_data ? 'guest_fee' then
   if (p_data->>'guest_fee')::int not between 0 and 1000000 then raise exception '設定値を確認してください'; end if;
   update team_config set guest_fee=(p_data->>'guest_fee')::int where id=1;
   old_value:=old_value||jsonb_build_object('guest_fee',cfg.guest_fee);
  end if;
  if p_data ? 'points_start' then
   update team_config set points_start=nullif(p_data->>'points_start','')::date where id=1;
   old_value:=old_value||jsonb_build_object('points_start',cfg.points_start);
  end if;
  new_value:=p_data; entity_key:='settings';
 elsif p_action='rotate_link' then
  update team_config set shared_token=replace(gen_random_uuid()::text,'-','') where id=1;
  entity_key:='shared_link';new_value:='{"rotated":true}'::jsonb;
 elsif p_action='undo_answer' then
  select * into hist from team_history where id=(p_data->>'history_id')::bigint and action='answer';
  if not found then raise exception '取り消せる出欠履歴がありません'; end if;
  if exists(select 1 from team_history where entity=hist.entity and id>hist.id) then raise exception '後から変更されています。最新の回答を確認してください'; end if;
  eid:=split_part(hist.entity,':',2)::uuid;mid:=split_part(hist.entity,':',3)::uuid;
  if not exists(select 1 from events e join members m on m.squad=e.squad where e.id=eid and m.id=mid and m.active) then raise exception '対象の予定またはメンバーは無効です'; end if;
  select to_jsonb(a) into current_value from attendance a where event_id=eid and member_id=mid;
  if current_value is distinct from hist.after_value then raise exception '回答が更新されています'; end if;
  old_value:=current_value;
  delete from attendance where event_id=eid and member_id=mid;
  if hist.before_value is not null then
   insert into attendance(event_id,member_id,status,car,note,confirmed) values(eid,mid,hist.before_value->>'status',
     case when (select asks_car from events where id=eid) then hist.before_value->>'car' else null end,
     coalesce(hist.before_value->>'note',''),coalesce((hist.before_value->>'confirmed')::boolean,false));
  end if;
  select to_jsonb(a) into new_value from attendance a where event_id=eid and member_id=mid;entity_key:=hist.entity;
 else raise exception '対応していない操作です';
 end if;
 insert into team_history(actor,action,entity,before_value,after_value) values(trim(p_actor),p_action,entity_key,old_value,new_value);
 update team_config set data_version=data_version+1 where id=1;
 return team_home(p_key,p_admin);
end $$;

revoke all on function app_team_home_core(text,boolean) from public,anon,authenticated;
revoke all on function app_team_write_core(text,boolean,bigint,text,text,jsonb) from public,anon,authenticated;
revoke all on function admin_shared_link(text) from public;
grant execute on function admin_shared_link(text) to anon,authenticated;

-- 旧個人画面・旧管理画面からの更新も競合検知に含める。
create or replace function app_team_version() returns trigger
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 update team_config set data_version=data_version+1 where id=1;
 return null;
end $$;
revoke all on function app_team_version() from public,anon,authenticated;
drop trigger if exists team_members_version on members;
create trigger team_members_version after insert or update or delete on members for each statement execute function app_team_version();
drop trigger if exists team_events_version on events;
create trigger team_events_version after insert or update or delete on events for each statement execute function app_team_version();
drop trigger if exists team_attendance_version on attendance;
create trigger team_attendance_version after insert or update or delete on attendance for each statement execute function app_team_version();

-- schema.sql → team.sql → access.sql の順に同一トランザクションで適用。
-- メインはGoogleログイン本人/管理者。共有鍵で入れるのはジュニアだけ。
alter table members add column if not exists vehicle_plate text not null default '';
alter table attendance add column if not exists vehicle_plate text not null default '';
alter table team_guests add column if not exists vehicle_plate text not null default '';
alter table team_guests add column if not exists created_by uuid references members(id) on delete set null;
alter table team_history add column if not exists squad text;
alter table members add column if not exists is_admin boolean not null default false;
alter table members add column if not exists preferred_position text not null default '';
alter table members add column if not exists position_note text not null default '';
alter table attendance add column if not exists uses_bicycle boolean not null default false;
alter table team_guests add column if not exists uses_bicycle boolean not null default false;
alter table team_config add column if not exists registration_code text;
update team_config set registration_code=lpad(((('x'||substr(replace(gen_random_uuid()::text,'-',''),1,8))::bit(32)::bigint)%10000)::text,4,'0') where registration_code is null;
create table if not exists team_signup_attempts (
 user_id uuid primary key references auth.users(id) on delete cascade,
 attempts integer not null default 0,
 window_start timestamptz not null default now()
);
alter table team_signup_attempts enable row level security;
revoke all on team_signup_attempts from public,anon,authenticated;

-- 管理鍵に加え、明示的に管理者に指定されたGoogle本人を認可する。
create or replace function app_check_admin(p_admin text) returns void
language plpgsql stable security definer set search_path=public,pg_temp as $$
begin
 if coalesce(p_admin,'')<>'' and exists(select 1 from team_config where id=1 and admin_token=p_admin) then return; end if;
 if coalesce(p_admin,'')='' and auth.uid() is not null and exists(
  select 1 from members m join auth.users u on u.id=auth.uid()
  where m.active and m.squad='main' and m.is_admin and
   (m.auth_user_id=u.id or (m.auth_user_id is null and u.email_confirmed_at is not null and lower(m.email)=lower(trim(u.email))))
 ) then return; end if;
 raise exception '管理者権限がありません' using errcode='28000';
end $$;
revoke all on function app_check_admin(text) from public,anon,authenticated;

create or replace function app_main_member() returns members
language plpgsql security definer set search_path=public,pg_temp as $$
declare m members; mail text;
begin
 if auth.uid() is null then raise exception 'メインはGoogleログインが必要です' using errcode='28000'; end if;
 select * into m from members where auth_user_id=auth.uid() and squad='main' and active;
 if found then return m; end if;
 select lower(trim(email)) into mail from auth.users where id=auth.uid() and email_confirmed_at is not null;
 if mail is not null then
  select * into m from members where lower(email)=mail and squad='main' and active for update;
  if found and (m.auth_user_id is null or m.auth_user_id=auth.uid()) then
   update members set auth_user_id=auth.uid() where id=m.id returning * into m;
   return m;
  end if;
 end if;
 raise exception '名簿にこのGoogleアカウントが登録されていません。管理者にメールアドレスの登録を依頼してください' using errcode='28000';
end $$;
revoke all on function app_main_member() from public,anon,authenticated;

create or replace function app_team_access(p_key text,p_admin boolean) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if p_admin is true then perform app_check_admin(p_key);
 elsif coalesce(p_key,'')<>'' then
  if not exists(select 1 from team_config where id=1 and shared_token=p_key) then
   raise exception 'ジュニアの共有リンクを確認してください' using errcode='28000';
  end if;
 else perform app_main_member();
 end if;
end $$;
revoke all on function app_team_access(text,boolean) from public,anon,authenticated;

create or replace function team_home(p_key text default '',p_admin boolean default false) returns jsonb
language plpgsql security definer set search_path=public,pg_temp as $$
declare result jsonb; me members; scope text; event_ids jsonb;
begin
 perform app_team_access(p_key,p_admin);
 scope:=case when p_admin is true then 'all' when coalesce(p_key,'')<>'' then 'junior' else 'main' end;
 if scope='main' or (p_admin is true and coalesce(p_key,'')='') then me:=app_main_member(); end if;
 result:=app_team_home_core(p_key,p_admin);
 -- 認証されていないジュニア利用者にメインの名簿/出欠/履歴を返さない。
 select coalesce(jsonb_agg(x),'[]'::jsonb) into event_ids from jsonb_array_elements(result->'events') x where scope='all' or x->>'squad'=scope;
 result:=result||jsonb_build_object('scope',scope,'events',event_ids,
  'can_admin',coalesce(me.is_admin,false),
  -- 会計係（finance.sql）は管理画面に入らずに、自分の画面からメイン会計を編集できる。
  'can_treasurer',coalesce(me.is_treasurer,false),
  -- 本人には保存済みナンバーを返し、次回の回答フォームへ復元する。
  -- 他メンバーのナンバーは従来どおり管理者にしか返さない。
  'me',case when me.id is not null then jsonb_build_object('id',me.id,'name',me.name,'has_vehicle_plate',me.vehicle_plate<>'','vehicle_plate',me.vehicle_plate) else null end,
  'members',coalesce((select jsonb_agg(x || case when p_admin is true then
    jsonb_build_object('email',m.email,'vehicle_plate',m.vehicle_plate,'is_admin',m.is_admin,'is_treasurer',m.is_treasurer) else '{}'::jsonb end)
    from jsonb_array_elements(result->'members') x join members m on m.id=(x->>'id')::uuid where scope='all' or m.squad=scope),'[]'::jsonb),
  'answers',coalesce((select jsonb_agg(case when p_admin is true then x else (x-'vehicle_plate')||jsonb_build_object('has_vehicle_plate',coalesce(x->>'vehicle_plate','')<>'') end)
    from jsonb_array_elements(result->'answers') x where exists(select 1 from jsonb_array_elements(event_ids) e where e->>'id'=x->>'event_id')),'[]'::jsonb),
  'guests',coalesce((select jsonb_agg(case when p_admin is true then x else (x-'vehicle_plate')||jsonb_build_object('has_vehicle_plate',coalesce(x->>'vehicle_plate','')<>'') end)
    from jsonb_array_elements(result->'guests') x where exists(select 1 from jsonb_array_elements(event_ids) e where e->>'id'=x->>'event_id')),'[]'::jsonb),
  'notices',coalesce((select jsonb_agg(x) from jsonb_array_elements(result->'notices') x where scope='all' or x->>'squad'=scope),'[]'::jsonb),
  -- 会計の明細はメインの全メンバーに公開（お金の流れを全員が確認できるように）。ジュニアの共有リンクには返さない。
  'ledger',case when scope='junior' then '[]'::jsonb else coalesce((select jsonb_agg(x) from jsonb_array_elements(result->'ledger') x where scope='all' or x->>'squad'=scope),'[]'::jsonb) end,
  'bibs',case when scope='main' then '[]'::jsonb else result->'bibs' end,
  'history',coalesce((select jsonb_agg(case when p_admin is true then x else x||jsonb_build_object('before_value',nullif(x->'before_value','null'::jsonb)-'vehicle_plate','after_value',nullif(x->'after_value','null'::jsonb)-'vehicle_plate') end)
    from jsonb_array_elements(result->'history') x where p_admin is true or (x->>'squad'=scope and x->>'action' not in ('ledger','delete_ledger','settings','points_charge','points_adjust','points_request','points_request_cancel'))),'[]'::jsonb));
 if p_admin is true then result:=result||jsonb_build_object('registration_code',(select registration_code from team_config where id=1)); end if;
 if p_admin is not true then result:=result-'junior_opening'-'junior_fee'; end if;
 if scope='junior' then result:=result-'main_opening'-'main_fee'; end if;
 -- 参加費ポイント（points.sql）。本人には自分の残数、管理者には全員の残数と申請を返す。
 result:=app_points_home(result,me,p_admin,scope);
 return result;
end $$;

create or replace function app_validate_plate(p_plate text) returns text
language plpgsql immutable as $$
declare v text:=trim(coalesce(p_plate,''));
begin
 -- 登録地・分類番号・かな/英字・一連番号を含む自由入力。特殊な地域表記も残す。
 if length(v) not between 7 and 40 or v !~ '[0-9０-９]' or v !~ '[ぁ-んァ-ヶ一-龠A-Za-z]' or v ~ '^[0-9０-９ .・ー－-]+$' then
  raise exception 'ナンバー全体を入力してください（例：横浜 300 あ 1234）';
 end if;
 return v;
end $$;
revoke all on function app_validate_plate(text) from public,anon,authenticated;

create or replace function team_write(p_key text,p_admin boolean,p_version bigint,p_actor text,p_action text,p_data jsonb)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare me members; scope text; target_scope text; target_member uuid; target_event uuid; item uuid; hist team_history;
 actual_actor text; plate text:=''; v bigint; result jsonb; h_id bigint; g team_guests; original_plate text; mail text;
begin
 perform app_team_access(p_key,p_admin);
 scope:=case when p_admin is true then 'all' when coalesce(p_key,'')<>'' then 'junior' else 'main' end;
 if scope='main' or (p_admin is true and coalesce(p_key,'')='') then me:=app_main_member(); end if;
 select data_version into v from team_config where id=1 for update;
 if p_version is distinct from v then raise exception '他の人の変更があります。更新してからもう一度入力してください' using errcode='PT409'; end if;
 actual_actor:=case when me.id is not null then me.name else p_actor end;
 item:=nullif(p_data->>'id','')::uuid;
 if p_action='grant_admin' then
  if p_admin is not true then raise exception '管理者権限がありません' using errcode='42501'; end if;
  perform app_check_admin(p_key);
  if not exists(select 1 from members where id=item and active and squad='main' and coalesce(trim(email),'')<>'') then
   raise exception 'Googleメールが登録された有効なメインメンバーだけ指定できます';
  end if;
  if not (select is_admin from members where id=item) then
   update members set is_admin=true where id=item;
   insert into team_history(actor,action,entity,before_value,after_value,squad)
   select actual_actor,'grant_admin','member:'||id,jsonb_build_object('is_admin',false),jsonb_build_object('name',name,'is_admin',true),'main' from members where id=item;
   update team_config set data_version=data_version+1 where id=1;
  end if;
  return team_home(p_key,true);
 end if;
 if p_action='set_role' then
  -- 権限の付与・解除（一般／会計係／管理者）。自分の権限は他の管理者が変更する。
  if p_admin is not true then raise exception '管理者権限がありません' using errcode='42501'; end if;
  perform app_check_admin(p_key);
  perform app_set_member_role(item,p_data->>'role',me.id,actual_actor);
  return team_home(p_key,true);
 end if;
 if p_action='delete_member' then
  if p_admin is not true then raise exception '管理者権限がありません' using errcode='42501'; end if;
  perform app_check_admin(p_key);
  if me.id is not null and item=me.id then raise exception '自分自身は完全削除できません'; end if;
  if not exists(select 1 from members where id=item and active=false) then raise exception '先にメンバーを削除済みにしてください'; end if;
  insert into team_history(actor,action,entity,before_value,after_value,squad)
  select actual_actor,'delete_member','member:'||id,jsonb_build_object('name',name,'active',active),null,squad from members where id=item;
  delete from members where id=item and active=false;
  update team_config set data_version=data_version+1 where id=1;
  return team_home(p_key,true);
 end if;
 target_scope:=p_data->>'squad';
 if p_action='member' and item is not null then select squad into target_scope from members where id=item; end if;
 if p_action in ('answer','guest') then
  target_event:=(p_data->>'event_id')::uuid;select squad into target_scope from events where id=target_event;
 end if;
 if p_action='delete_guest' then
  select * into g from team_guests where id=item;
  if not found then raise exception '助っ人が見つかりません'; end if;
  target_event:=g.event_id;select squad into target_scope from events where id=target_event;
 end if;
 if p_action='notice' and item is not null then select squad into target_scope from team_notices where id=item; end if;
 if p_action='notice' and p_data->>'squad' is distinct from target_scope then raise exception 'グループが一致しません' using errcode='42501'; end if;
 if p_action='bib' then target_scope:='junior'; end if;
 if p_action='undo_answer' then
  select * into hist from team_history where id=(p_data->>'history_id')::bigint and action='answer';
  target_event:=split_part(hist.entity,':',2)::uuid;target_member:=split_part(hist.entity,':',3)::uuid;
  select squad into target_scope from events where id=target_event;
 end if;
 if p_action in ('answer','guest','delete_guest','member','notice','bib','undo_answer') then
  if target_scope is null then raise exception '対象が見つかりません'; end if;
  if scope<>'all' and target_scope<>scope then raise exception 'このグループは変更できません' using errcode='42501'; end if;
 end if;
 if scope='main' then
  if p_action='answer' and (p_data->>'member_id')::uuid is distinct from me.id then raise exception '自分の出欠だけ変更できます' using errcode='42501'; end if;
  if p_action='undo_answer' and target_member is distinct from me.id then raise exception '自分の出欠だけ取り消せます' using errcode='42501'; end if;
  if p_action='member' then raise exception 'メインの名簿登録・編集は管理者が行います' using errcode='42501'; end if;
  if p_action='notice' and nullif(p_data->>'member_id','')::uuid is distinct from me.id then raise exception '自分の伝達事項だけ変更できます' using errcode='42501'; end if;
  if p_action='notice' and item is not null and not exists(select 1 from team_notices where id=item and member_id=me.id) then raise exception '他の人の連絡は変更できません' using errcode='42501'; end if;
 end if;
 if p_action='member' and scope='junior' then
  if p_data->>'squad' is distinct from 'junior' or p_data ? 'email' then raise exception 'ジュニア名簿だけ変更できます' using errcode='42501'; end if;
 end if;
 if p_action='answer' then
  target_member:=(p_data->>'member_id')::uuid;
  if coalesce((p_data->>'uses_bicycle')::boolean,false) and p_data->>'car'='yes' then raise exception '車と自転車はどちらかを選んでください'; end if;
  if p_data->>'status'='yes' and (p_data->>'car'='yes' or coalesce((p_data->>'uses_bicycle')::boolean,false)) and (select asks_car from events where id=target_event) then
   -- 非管理者には番号を返さず、未入力なら本人の保存済み番号を使用する。
   plate:=app_validate_plate(coalesce(nullif(trim(p_data->>'vehicle_plate'),''),(select nullif(vehicle_plate,'') from attendance where member_id=target_member and event_id=target_event),(select vehicle_plate from members where id=target_member)));
  end if;
 end if;
 -- 予定の終了後は出欠・助っ人を固定する。修正は管理画面から（finance.sql）。
 if p_admin is not true and p_action in ('answer','undo_answer','guest','delete_guest') then perform app_event_lock_guard(target_event); end if;
 if p_action='answer' and p_data->>'status'='yes' then perform app_points_guard(target_member,target_event); end if;
 if p_action='undo_answer' and hist.before_value->>'status'='yes' then perform app_points_guard(target_member,target_event); end if;
 if p_action='guest' then
  if coalesce((p_data->>'uses_bicycle')::boolean,false) and coalesce((p_data->>'car')::boolean,false) then raise exception '車と自転車はどちらかを選んでください'; end if;
  if item is not null then
   select * into g from team_guests where id=item;
   if scope='main' and g.created_by is distinct from me.id then raise exception 'このゲストの修正は追加者または管理者が行えます' using errcode='42501'; end if;
  end if;
  if scope='main' then p_data:=p_data||jsonb_build_object('invited_by',case when item is null then me.name else g.invited_by end); end if;
  if coalesce(p_data->>'status','yes')='yes' and (coalesce((p_data->>'car')::boolean,false) or coalesce((p_data->>'uses_bicycle')::boolean,false)) and (select asks_car from events where id=target_event) then
   plate:=app_validate_plate(coalesce(nullif(trim(p_data->>'vehicle_plate'),''),g.vehicle_plate));
  end if;
 end if;
 if p_action='delete_guest' and scope='main' and g.created_by is distinct from me.id then
  raise exception 'このゲストの削除は追加者または管理者が行えます' using errcode='42501';
 end if;
 result:=app_team_write_core(p_key,p_admin,p_version,actual_actor,p_action,p_data);
 select max(id) into h_id from team_history;
 update team_history set squad=target_scope where id=h_id;
 if p_action='answer' then
  update attendance set vehicle_plate=plate,uses_bicycle=(status='yes' and coalesce((p_data->>'uses_bicycle')::boolean,false)) where member_id=target_member and event_id=target_event;
  if plate<>'' then update members set vehicle_plate=plate where id=target_member; end if;
  update team_history set after_value=(select to_jsonb(a) from attendance a where member_id=target_member and event_id=target_event) where id=h_id;
 elsif p_action='guest' then
  item:=(select (after_value->>'id')::uuid from team_history where id=h_id);
  update team_guests set vehicle_plate=plate,uses_bicycle=(status='yes' and coalesce((p_data->>'uses_bicycle')::boolean,false)),created_by=case when p_data->>'id' is null and scope='main' then me.id else created_by end where id=item;
  update team_history set after_value=(select to_jsonb(x) from team_guests x where id=item) where id=h_id;
 elsif p_action='undo_answer' then
  original_plate:=coalesce(hist.before_value->>'vehicle_plate','');
  update attendance set vehicle_plate=case when car='yes' or coalesce((hist.before_value->>'uses_bicycle')::boolean,false) then original_plate else '' end,uses_bicycle=coalesce((hist.before_value->>'uses_bicycle')::boolean,false) where event_id=target_event and member_id=target_member;
  update team_history set after_value=(select to_jsonb(a) from attendance a where member_id=target_member and event_id=target_event) where id=h_id;
 elsif p_action='ledger' then
  -- チャージを会計に記録したらポイントも同時に付与・修正する（points.sql）。
  item:=(select (after_value->>'id')::uuid from team_history where id=h_id);
  perform app_ledger_charge_sync(item,nullif(p_data->>'charge_member_id','')::uuid,nullif(p_data->>'point_request_id','')::uuid,actual_actor);
  -- 退会時の返金（finance.sql）。返金額÷参加費のポイントを差し引く。
  perform app_ledger_refund_sync(item,nullif(p_data->>'refund_member_id','')::uuid,actual_actor);
  update team_history set after_value=(select to_jsonb(l) from team_ledger l where id=item) where id=h_id;
 elsif p_action='delete_ledger' then
  delete from team_points where ledger_id=item;
 elsif p_action='event' then
  item:=(select (after_value->>'id')::uuid from team_history where id=h_id);
  if not (select asks_car from events where id=item) then
   update attendance set vehicle_plate='' where event_id=item;update team_guests set vehicle_plate='' where event_id=item;
  end if;
 elsif p_action='member' and p_admin is true and p_data ? 'email' then
  item:=(select (after_value->>'id')::uuid from team_history where id=h_id);
  mail:=nullif(lower(trim(p_data->>'email')),'');
  if mail is not null and mail !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' then raise exception 'メールアドレスを確認してください'; end if;
  update members set email=mail,auth_user_id=case when email is distinct from mail then null else auth_user_id end where id=item;
 end if;
 return team_home(p_key,p_admin);
end $$;
revoke all on function team_home(text,boolean),team_write(text,boolean,bigint,text,text,jsonb) from public;
grant execute on function team_home(text,boolean),team_write(text,boolean,bigint,text,text,jsonb) to anon,authenticated;

create or replace function team_delete_guest(p_key text,p_admin boolean,p_version bigint,p_actor text,p_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare me members; g team_guests; event_scope text; actual_actor text; v bigint;
begin
 perform app_team_access(p_key,p_admin);
 if p_admin is true then perform app_check_admin(p_key); end if;
 if coalesce(p_key,'')='' then me:=app_main_member(); end if;
 select data_version into v from team_config where id=1 for update;
 if p_version is distinct from v then raise exception '他の人の変更があります。更新してからもう一度入力してください' using errcode='PT409'; end if;
 select * into g from team_guests where id=p_id;
 if not found then raise exception '助っ人が見つかりません'; end if;
 select squad into event_scope from events where id=g.event_id;
 if p_admin is not true then perform app_event_lock_guard(g.event_id); end if;
 if p_admin is not true then
  if event_scope='main' and g.created_by is distinct from me.id then raise exception 'このゲストの削除は追加者または管理者が行えます' using errcode='42501'; end if;
  if event_scope='junior' and coalesce(p_key,'')='' then raise exception 'このグループは変更できません' using errcode='42501'; end if;
 end if;
 actual_actor:=case when me.id is not null then me.name else p_actor end;
 if actual_actor is null or length(trim(actual_actor)) not between 1 and 80 then raise exception '入力者名を1〜80文字で入力してください'; end if;
 insert into team_history(actor,action,entity,before_value,after_value,squad)
 values(actual_actor,'delete_guest','guest:'||g.id,to_jsonb(g),null,event_scope);
 delete from team_guests where id=g.id;
 update team_config set data_version=data_version+1 where id=1;
 return team_home(p_key,p_admin);
end $$;
revoke all on function team_delete_guest(text,boolean,bigint,text,uuid) from public;
grant execute on function team_delete_guest(text,boolean,bigint,text,uuid) to anon,authenticated;

-- 旧招待コードや旧API経由で「本人だけ」の制約を回避できないよう閉じる。
revoke execute on function member_home(text),set_status(text,uuid,text,text),event_detail(text,uuid),
 claim_member(text),roster_by_code(text),claim_member_by_code(text,uuid),
 me_home(),me_set_status(uuid,text,text),me_event_detail(uuid),me_set_name(text)
 from public,anon,authenticated;

-- Google本人＋4桁コードで新規登録。誤入力回数は例外で戻さずDBに記録する。
create or replace function join_main(p_code text,p_name text) returns jsonb
language plpgsql security definer set search_path=public,pg_temp as $$
declare uid uuid:=auth.uid(); mail text; n text:=trim(p_name); a team_signup_attempts; m members; code text;
begin
 if uid is null then raise exception 'Googleログインが必要です' using errcode='28000'; end if;
 select lower(trim(email)) into mail from auth.users where id=uid and email_confirmed_at is not null;
 if mail is null then raise exception '確認済みのGoogleアカウントでログインしてください' using errcode='28000'; end if;
 insert into team_signup_attempts(user_id) values(uid) on conflict do nothing;
 select * into a from team_signup_attempts where user_id=uid for update;
 if a.window_start < now()-interval '15 minutes' then
  update team_signup_attempts set attempts=0,window_start=now() where user_id=uid; a.attempts:=0;
 end if;
 if a.attempts>=5 then return jsonb_build_object('ok',false,'error','入力回数の上限です。15分後にやり直してください'); end if;
 select registration_code into code from team_config where id=1 for update;
 select * into m from members where auth_user_id=uid or lower(email)=mail;
 if found then
  if m.active and m.squad='main' and (m.auth_user_id is null or m.auth_user_id=uid) then
   return jsonb_build_object('ok',true,'home',team_home('',false));
  end if;
  return jsonb_build_object('ok',false,'error','このアカウントの登録は管理者に確認してください');
 end if;
 if p_code is null or p_code !~ '^[0-9]{4}$' or p_code<>code then
  update team_signup_attempts set attempts=attempts+1 where user_id=uid;
  return jsonb_build_object('ok',false,'error','参加コードを確認してください');
 end if;
 if n is null or length(n) not between 1 and 80 then return jsonb_build_object('ok',false,'error','名前を1〜80文字で入力してください'); end if;
 if exists(select 1 from members where squad='main' and regexp_replace(name,'[[:space:]　]+','','g')=regexp_replace(n,'[[:space:]　]+','','g')) then
  return jsonb_build_object('ok',false,'error','同じ名前が名簿にあります。重複登録を避けるため管理者に確認してください');
 end if;
 insert into members(name,email,auth_user_id,token,squad,member_role,sort_order)
 values(n,mail,uid,replace(gen_random_uuid()::text,'-',''),'main','player',coalesce((select max(sort_order)+1 from members),1)) returning * into m;
 insert into team_history(actor,action,entity,after_value,squad) values(n,'member','member:'||m.id,jsonb_build_object('id',m.id,'name',n,'squad','main'),'main');
 return jsonb_build_object('ok',true,'home',team_home('',false));
end $$;
revoke all on function join_main(text,text) from public,anon;
grant execute on function join_main(text,text) to authenticated;

create or replace function admin_registration_code(p_admin text,p_code text) returns jsonb
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 perform app_check_admin(p_admin);
 if p_code is null or p_code !~ '^[0-9]{4}$' then raise exception '参加コードは半角数字4桁で入力してください'; end if;
 update team_config set registration_code=p_code,data_version=data_version+1 where id=1;
 return team_home(p_admin,true);
end $$;
revoke all on function admin_registration_code(text,text) from public;
grant execute on function admin_registration_code(text,text) to anon,authenticated;


-- access.sql の後に適用。参加費のポイント制（PayPayチャージ→会計係が付与→参加予定で消費）。
-- 残数 = 累計（付与・調整の合計） − 開始日以降のメイン予定で「出席」と回答した数（未来の予定も含む）。
-- 付与・調整は管理者だけ。メンバーは自分の残数・累計の閲覧と追加申請だけ。助っ人は対象外。
alter table team_config add column if not exists points_start date default '2026-12-01';
alter table team_config add column if not exists charge_unit int not null default 2000 check (charge_unit between 1 and 1000000);
alter table events add column if not exists points_target boolean not null default true;
alter table team_ledger add column if not exists charge_member_id uuid references members(id) on delete set null;
alter table team_config add column if not exists charge_points int not null default 11 check (charge_points between 1 and 1000);

create table if not exists team_points (
 id uuid primary key default gen_random_uuid(),
 member_id uuid not null references members(id) on delete cascade,
 delta int not null check (delta between -1000 and 1000 and delta<>0),
 amount int not null default 0 check (amount between 0 and 10000000),
 reason text not null check (length(reason) between 1 and 200),
 request_id uuid, ledger_id uuid,
 created_by text not null default '', created_at timestamptz not null default now()
);
create table if not exists team_point_requests (
 id uuid primary key default gen_random_uuid(),
 member_id uuid not null references members(id) on delete cascade,
 amount int not null check (amount between 1 and 10000000),
 status text not null default 'pending' check (status in ('pending','approved','cancelled')),
 created_at timestamptz not null default now(), resolved_at timestamptz, resolved_by text not null default ''
);
-- 列追加前にボタンから会計へ記録したチャージは、ポイント側の記録から対象メンバーを補う。
update team_ledger l set charge_member_id=p.member_id from team_points p
 where p.ledger_id=l.id and l.charge_member_id is null;
create index if not exists team_points_member_idx on team_points(member_id);
create index if not exists team_point_requests_member_idx on team_point_requests(member_id,status);
alter table team_points enable row level security;
alter table team_point_requests enable row level security;
revoke all on team_points,team_point_requests from public,anon,authenticated;

create or replace function app_member_points(p_member uuid) returns jsonb
language plpgsql stable security definer set search_path=public,pg_temp as $$
declare start_date date; total bigint; used bigint;
begin
 select points_start into start_date from team_config where id=1;
 select coalesce(sum(delta),0) into total from team_points where member_id=p_member;
 select count(*) into used from attendance a join events e on e.id=a.event_id
  where a.member_id=p_member and a.status='yes' and e.squad='main' and e.points_target and start_date is not null and e.event_date>=start_date;
 return jsonb_build_object('total',total,'used',used,'remaining',total-used);
end $$;
revoke all on function app_member_points(uuid) from public,anon,authenticated;

-- 開始日以降のメイン予定へ新しく「出席」にするとき、残数が0以下なら拒否する。
-- すでに出席の回答を直す（車・伝達事項の変更など）ときは追加消費がないので通す。
create or replace function app_points_guard(p_member uuid,p_event uuid) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare start_date date; ev events;
begin
 select points_start into start_date from team_config where id=1;
 select * into ev from events where id=p_event;
 if start_date is null or not found or ev.squad<>'main' or not ev.points_target or ev.event_date<start_date then return; end if;
 if exists(select 1 from attendance where member_id=p_member and event_id=p_event and status='yes') then return; end if;
 if (app_member_points(p_member)->>'remaining')::int<=0 then
  raise exception 'ポイント残数が0のため「出席」を選べません。チャージをしてポイントの追加申請をしてください' using errcode='P0001';
 end if;
end $$;
revoke all on function app_points_guard(uuid,uuid) from public,anon,authenticated;

create or replace function app_points_home(p_result jsonb,p_me members,p_admin boolean,p_scope text) returns jsonb
language plpgsql security definer set search_path=public,pg_temp as $$
declare cfg team_config; r jsonb:=p_result;
begin
 if p_scope='junior' then return r; end if;
 select * into cfg from team_config where id=1;
 r:=r||jsonb_build_object('points_start',cfg.points_start,'charge_unit',cfg.charge_unit,'charge_points',cfg.charge_points,'finance',app_finance_summary());
 if p_me.id is not null and r->'me' is not null and jsonb_typeof(r->'me')='object' then
  r:=jsonb_set(r,'{me,points}',app_member_points(p_me.id));
  r:=r||jsonb_build_object('my_point_requests',coalesce((select jsonb_agg(jsonb_build_object('id',id,'amount',amount,'created_at',created_at) order by created_at)
   from team_point_requests where member_id=p_me.id and status='pending'),'[]'::jsonb));
 end if;
 -- 会計係（finance.sql）も、追加申請の処理と退会時の返金額の確認のために全員の残数を受け取る。
 if p_admin is true or coalesce(p_me.is_treasurer,false) then
  r:=r||jsonb_build_object(
   'points',coalesce((select jsonb_object_agg(id,app_member_points(id)) from members where squad='main'),'{}'::jsonb),
   'point_requests',coalesce((select jsonb_agg(jsonb_build_object('id',q.id,'member_id',q.member_id,'amount',q.amount,'created_at',q.created_at) order by q.created_at)
    from team_point_requests q where q.status='pending'),'[]'::jsonb));
 end if;
 return r;
end $$;
revoke all on function app_points_home(jsonb,members,boolean,text) from public,anon,authenticated;

-- 会計の行にチャージしたメンバーを指定すると、金額に応じてポイントを付与する。
-- 行の修正・削除ではポイントも作り直す（その行に紐づくポイントだけ）。未確定の行は付与しない。
create or replace function app_ledger_charge_sync(p_ledger uuid,p_member uuid,p_request uuid,p_actor text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare cfg team_config; l team_ledger; target members; amt int; q team_point_requests;
begin
 select * into cfg from team_config where id=1;
 select * into l from team_ledger where id=p_ledger;
 if not found then return; end if;
 delete from team_points where ledger_id=p_ledger;
 update team_ledger set charge_member_id=p_member where id=p_ledger;
 if p_member is null then
  if p_request is not null then raise exception 'チャージしたメンバーを選んでください'; end if;
  return;
 end if;
 if l.squad<>'main' then raise exception 'チャージはメイン会計に記録してください'; end if;
 select * into target from members where id=p_member and squad='main' and active;
 if not found then raise exception 'チャージしたメンバーはメインの有効なメンバーを選んでください'; end if;
 amt:=coalesce(l.income,l.fee*l.people);
 if amt<cfg.charge_unit or amt%cfg.charge_unit<>0 or l.expense<>0 then
  raise exception 'チャージの行は、収入を%円単位にして支出を0にしてください',cfg.charge_unit;
 end if;
 if p_request is not null then
  select * into q from team_point_requests where id=p_request and status='pending' for update;
  if not found or q.member_id<>p_member then raise exception '対象の追加申請が見つかりません。更新してください'; end if;
  update team_point_requests set status='approved',resolved_at=now(),resolved_by=p_actor where id=q.id;
 end if;
 if l.planned then return; end if;
 insert into team_points(member_id,delta,amount,reason,request_id,ledger_id,created_by)
  values(p_member,amt/cfg.charge_unit*cfg.charge_points,amt,'チャージ（会計）',q.id,p_ledger,p_actor);
end $$;
revoke all on function app_ledger_charge_sync(uuid,uuid,uuid,text) from public,anon,authenticated;

-- 会計の概要（全員に公開）。柴野さん案の計算式（2026-12）。
-- チャージ残高 = チャージの入金額 − メンバー参加数×参加費（回ごとの記録） − 退会時の返金
-- 余剰金     = 開始残高 ＋ メンバー参加数×参加費 ＋ 回ごとの収入（助っ人参加数×助っ人参加費） − グラウンド代 ＋ その他の収入 − その他の支出（イベント等）
-- 口座残高   = チャージ残高 ＋ 余剰金（= 開始残高＋確定済みの収入−支出。実際の口座との照合用）
-- 未確定（予定）の記録は含めない。
create or replace function app_finance_summary() returns jsonb
language plpgsql stable security definer set search_path=public,pg_temp as $$
declare cfg team_config; x record; charge bigint; account bigint;
begin
 select * into cfg from team_config where id=1;
 select
  coalesce(sum(case when charge_member_id is not null then coalesce(income,fee*people)-expense else 0 end),0) charge_in,
  coalesce(sum(case when refund_member_id is not null then expense-coalesce(income,fee*people) else 0 end),0) refunds,
  coalesce(sum(member_people),0) member_count,
  coalesce(sum(case when charge_member_id is null and refund_member_id is null and (event_id is not null or member_people>0) then people else 0 end),0) guest_count,
  coalesce(sum(case when charge_member_id is null and refund_member_id is null and (event_id is not null or member_people>0) then coalesce(income,fee*people) else 0 end),0) session_income,
  coalesce(sum(case when charge_member_id is null and refund_member_id is null and (event_id is not null or member_people>0) then expense else 0 end),0) session_expense,
  coalesce(sum(case when charge_member_id is null and refund_member_id is null and event_id is null and member_people=0 then coalesce(income,fee*people) else 0 end),0) other_income,
  coalesce(sum(case when charge_member_id is null and refund_member_id is null and event_id is null and member_people=0 then expense else 0 end),0) other_expense,
  coalesce(sum(coalesce(income,fee*people)-expense),0) net
 into x from team_ledger where squad='main' and not planned;
 charge:=x.charge_in-x.member_count*cfg.main_fee-x.refunds;
 account:=cfg.main_opening+x.net;
 return jsonb_build_object('account_balance',account,'charge_balance',charge,'surplus',account-charge,
  'point_value',cfg.main_fee,'guest_fee',cfg.guest_fee,'opening',cfg.main_opening,
  'charge_in',x.charge_in,'refunds',x.refunds,'member_count',x.member_count,'member_fees',x.member_count*cfg.main_fee,
  'guest_count',x.guest_count,'session_income',x.session_income,'session_expense',x.session_expense,
  'other_income',x.other_income,'other_expense',x.other_expense);
end $$;
revoke all on function app_finance_summary() from public,anon,authenticated;

-- ポイント操作の入口。request/cancel_request は本人（取り消しは管理者も）、charge/adjust は管理者だけ。
create or replace function team_points(p_key text,p_admin boolean,p_version bigint,p_actor text,p_action text,p_data jsonb)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare me members; cfg team_config; actor_name text; mid uuid; amt int; pts int; q team_point_requests; lid uuid;
 ids uuid[]; d int; why text; target members; n int; jst_today date:=(now() at time zone 'Asia/Tokyo')::date;
begin
 if p_admin is not true and coalesce(p_key,'')<>'' then raise exception 'ポイントはメインのメンバーだけが利用できます' using errcode='42501'; end if;
 perform app_team_access(p_key,p_admin);
 if coalesce(p_key,'')='' then me:=app_main_member(); end if;
 select * into cfg from team_config where id=1 for update;
 if p_version is distinct from cfg.data_version then raise exception '他の人の変更があります。更新してからもう一度入力してください' using errcode='PT409'; end if;
 if p_data is null or jsonb_typeof(p_data)<>'object' then raise exception '入力形式が正しくありません'; end if;
 actor_name:=trim(case when me.id is not null then me.name else p_actor end);
 if actor_name is null or length(actor_name) not between 1 and 80 then raise exception '入力者名を1〜80文字で入力してください'; end if;
 if p_action in ('charge','adjust') and p_admin is not true then raise exception '管理者だけがポイントを付与できます' using errcode='42501'; end if;

 if p_action='request' then
  if me.id is null then raise exception '追加申請は本人がGoogleログインして行ってください' using errcode='42501'; end if;
  amt:=(p_data->>'amount')::int;
  if amt is null or amt<cfg.charge_unit or amt%cfg.charge_unit<>0 or amt>100000 then
   raise exception 'チャージ金額は%円単位で入力してください',cfg.charge_unit;
  end if;
  if exists(select 1 from team_point_requests where member_id=me.id and status='pending') then raise exception 'すでに追加申請中です。会計係の確認をお待ちください'; end if;
  insert into team_point_requests(member_id,amount) values(me.id,amt) returning * into q;
  insert into team_history(actor,action,entity,after_value,squad) values(actor_name,'points_request','member:'||me.id,jsonb_build_object('name',me.name,'amount',amt),'main');

 elsif p_action='cancel_request' then
  select * into q from team_point_requests where id=nullif(p_data->>'id','')::uuid and status='pending' for update;
  if not found then raise exception '申請が見つかりません'; end if;
  if p_admin is not true and q.member_id is distinct from me.id and not coalesce(me.is_treasurer,false) then raise exception '自分の申請だけ取り消せます' using errcode='42501'; end if;
  update team_point_requests set status='cancelled',resolved_at=now(),resolved_by=actor_name where id=q.id;
  insert into team_history(actor,action,entity,before_value,squad)
   select actor_name,'points_request_cancel','member:'||q.member_id,jsonb_build_object('name',name,'amount',q.amount),'main' from members where id=q.member_id;

 elsif p_action='charge' then
  mid:=nullif(p_data->>'member_id','')::uuid;
  select * into target from members where id=mid and squad='main' and active;
  if not found then raise exception 'メインの有効なメンバーを選んでください'; end if;
  amt:=(p_data->>'amount')::int;
  if amt is null or amt<cfg.charge_unit or amt%cfg.charge_unit<>0 or amt>100000 then
   raise exception 'チャージ金額は%円単位で入力してください',cfg.charge_unit;
  end if;
  pts:=amt/cfg.charge_unit*cfg.charge_points;
  if nullif(p_data->>'request_id','') is not null then
   select * into q from team_point_requests where id=(p_data->>'request_id')::uuid and status='pending' for update;
   if not found or q.member_id<>mid then raise exception '対象の追加申請が見つかりません。更新してください'; end if;
   update team_point_requests set status='approved',resolved_at=now(),resolved_by=actor_name where id=q.id;
  end if;
  if coalesce((p_data->>'ledger')::boolean,false) then
   insert into team_ledger(squad,entry_date,description,income,note)
    values('main',jst_today,'チャージ（'||target.name||'）',amt,pts||'ポイント付与') returning id into lid;
   update team_ledger set charge_member_id=mid where id=lid;
  end if;
  insert into team_points(member_id,delta,amount,reason,request_id,ledger_id,created_by) values(mid,pts,amt,'チャージ',q.id,lid,actor_name);
  insert into team_history(actor,action,entity,after_value,squad)
   values(actor_name,'points_charge','member:'||mid,jsonb_build_object('name',target.name,'amount',amt,'delta',pts,'ledger',lid is not null)||app_member_points(mid),'main');

 elsif p_action='adjust' then
  if jsonb_typeof(p_data->'member_ids')<>'array' then raise exception 'メンバーを選んでください'; end if;
  select array_agg(distinct x::uuid) into ids from jsonb_array_elements_text(p_data->'member_ids') x;
  n:=coalesce(array_length(ids,1),0);
  if n=0 or n>200 then raise exception 'メンバーを選んでください'; end if;
  if (select count(*) from members where id=any(ids) and squad='main' and active)<>n then raise exception 'メインの有効なメンバーだけ選べます'; end if;
  d:=(p_data->>'delta')::int;
  if d is null or d=0 or d not between -100 and 100 then raise exception '増減するポイントは-100〜100（0以外）で入力してください'; end if;
  why:=trim(coalesce(p_data->>'reason',''));
  if length(why) not between 1 and 200 then raise exception '理由を入力してください（例：無料デー、入力ミスの修正）'; end if;
  insert into team_points(member_id,delta,reason,created_by) select unnest(ids),d,why,actor_name;
  insert into team_history(actor,action,entity,after_value,squad)
   select actor_name,'points_adjust','member:'||m.id,jsonb_build_object('name',m.name,'delta',d,'reason',why)||app_member_points(m.id),'main' from members m where m.id=any(ids);
 else raise exception '対応していない操作です';
 end if;
 update team_config set data_version=data_version+1 where id=1;
 return team_home(p_key,p_admin);
end $$;
revoke all on function team_points(text,boolean,bigint,text,text,jsonb) from public;
grant execute on function team_points(text,boolean,bigint,text,text,jsonb) to anon,authenticated;

-- points.sql の後に適用（2026-12）。
-- 会計の計算式（柴野さん案）・会計係ロール・権限の解除・予定終了後の出欠ロック・名簿番号の自動詰め。
alter table team_ledger add column if not exists member_people int not null default 0 check (member_people between 0 and 10000);
alter table team_ledger add column if not exists event_id uuid references events(id) on delete set null;
alter table team_ledger add column if not exists refund_member_id uuid references members(id) on delete set null;
alter table members add column if not exists is_treasurer boolean not null default false;
alter table team_config add column if not exists guest_fee int not null default 300 check (guest_fee between 0 and 1000000);

-- 現在時刻。テストでは固定の時刻に差し替える。
create or replace function app_now() returns timestamptz language sql stable as $$ select now() $$;
revoke all on function app_now() from public,anon,authenticated;

-- 予定の終了（終了時刻、なければその日の終わり。日本時間）を過ぎたら出欠を固定する。
create or replace function app_event_locked(p_event uuid) returns boolean
language sql stable security definer set search_path=public,pg_temp as $$
 select coalesce((select ((e.event_date+coalesce(e.end_time,time '23:59:59')) at time zone 'Asia/Tokyo')<=app_now() from events e where e.id=p_event),false)
$$;
revoke all on function app_event_locked(uuid) from public,anon,authenticated;

create or replace function app_event_lock_guard(p_event uuid) returns void
language plpgsql stable security definer set search_path=public,pg_temp as $$
begin
 if app_event_locked(p_event) then
  raise exception 'この予定は終了したため、出欠・助っ人は変更できません。修正が必要な場合は管理者に依頼してください' using errcode='42501';
 end if;
end $$;
revoke all on function app_event_lock_guard(uuid) from public,anon,authenticated;

-- 会計係：Google本人として入っているメインの有効メンバーで、会計係に指定された人。
create or replace function app_is_treasurer(p_key text) returns boolean
language sql stable security definer set search_path=public,pg_temp as $$
 select coalesce(p_key,'')='' and auth.uid() is not null and exists(
  select 1 from members m join auth.users u on u.id=auth.uid()
  where m.active and m.squad='main' and m.is_treasurer and
   (m.auth_user_id=u.id or (m.auth_user_id is null and u.email_confirmed_at is not null and lower(m.email)=lower(trim(u.email)))))
$$;
revoke all on function app_is_treasurer(text) from public,anon,authenticated;

-- 権限の変更（member=一般 / treasurer=会計係 / admin=管理者）。呼び出し元で管理者を確認済み。
create or replace function app_set_member_role(p_member uuid,p_role text,p_actor_member uuid,p_actor text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare m members;
begin
 if p_role is null or p_role not in ('member','treasurer','admin') then raise exception '権限を選んでください'; end if;
 select * into m from members where id=p_member and squad='main' for update;
 if not found then raise exception 'メインのメンバーを選んでください'; end if;
 if p_actor_member is not null and p_member=p_actor_member then raise exception '自分の権限は変更できません。ほかの管理者に依頼してください'; end if;
 if p_role<>'member' and (not m.active or coalesce(trim(m.email),'')='') then
  raise exception 'Googleメールが登録された有効なメインメンバーだけ指定できます';
 end if;
 if m.is_admin and p_role<>'admin' and not exists(select 1 from members where id<>m.id and is_admin and active and squad='main') then
  raise exception '管理者が1人もいなくなるため外せません。先にほかの人を管理者にしてください';
 end if;
 if m.is_admin=(p_role='admin') and m.is_treasurer=(p_role='treasurer') then return; end if;
 update members set is_admin=(p_role='admin'),is_treasurer=(p_role='treasurer') where id=m.id;
 insert into team_history(actor,action,entity,before_value,after_value,squad)
  values(p_actor,'set_role','member:'||m.id,
   jsonb_build_object('name',m.name,'role',case when m.is_admin then 'admin' when m.is_treasurer then 'treasurer' else 'member' end),
   jsonb_build_object('name',m.name,'role',p_role),'main');
 update team_config set data_version=data_version+1 where id=1;
end $$;
revoke all on function app_set_member_role(uuid,text,uuid,text) from public,anon,authenticated;

-- 名簿番号を前に詰める。数字だけの番号を持つ有効メンバーを、いまの最小番号から連番にする。
-- 「A-1」など数字以外を含む番号は触らない。
create or replace function app_renumber_members(p_squad text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare base int;
begin
 select min(trim(number)::int) into base from members where squad=p_squad and active and trim(number) ~ '^[0-9]{1,6}$';
 if base is null then return; end if;
 update members m set number=x.n from (
  select id,(base+row_number() over (order by trim(number)::int,sort_order,created_at,id)-1)::text n
  from members where squad=p_squad and active and trim(number) ~ '^[0-9]{1,6}$') x
 where m.id=x.id and m.number is distinct from x.n;
end $$;
revoke all on function app_renumber_members(text) from public,anon,authenticated;

-- メンバーの削除・復帰のあとに呼ぶ。削除した人の番号は外して詰め、復帰した人は最後の番号にする。
create or replace function app_member_number_on_archive(p_member uuid) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare m members;
begin
 select * into m from members where id=p_member;
 if not found then return; end if;
 if not m.active then
  if trim(m.number) ~ '^[0-9]{1,6}$' then update members set number='' where id=m.id; end if;
 elsif coalesce(trim(m.number),'')='' or trim(m.number) ~ '^[0-9]{1,6}$' then
  update members set number=coalesce((select max(trim(number)::int) from members where squad=m.squad and active and id<>m.id and trim(number) ~ '^[0-9]{1,6}$'),0)+1
   where id=m.id and (coalesce(trim(number),'')='' or exists(select 1 from members o where o.squad=m.squad and o.active and o.id<>m.id and trim(o.number)=trim(m.number)));
 end if;
 perform app_renumber_members(m.squad);
end $$;
revoke all on function app_member_number_on_archive(uuid) from public,anon,authenticated;

-- 退会時の返金：会計の行に「返金したメンバー」を指定すると、返金額÷参加費のポイントを差し引く。
-- 行の修正・削除にも追従する（その行に紐づくポイントだけ作り直す）。未確定の行では差し引かない。
create or replace function app_ledger_refund_sync(p_ledger uuid,p_member uuid,p_actor text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare cfg team_config; l team_ledger; target members; pts int;
begin
 select * into cfg from team_config where id=1;
 select * into l from team_ledger where id=p_ledger;
 if not found then return; end if;
 update team_ledger set refund_member_id=p_member where id=p_ledger;
 if p_member is null then return; end if;
 if l.charge_member_id is not null then raise exception 'チャージと返金は別々の行に記録してください'; end if;
 if l.squad<>'main' then raise exception '返金はメイン会計に記録してください'; end if;
 select * into target from members where id=p_member and squad='main';
 if not found then raise exception '返金したメンバーはメインのメンバーを選んでください'; end if;
 if cfg.main_fee<=0 then raise exception '設定の参加費を入力してください'; end if;
 if l.expense<=0 or coalesce(l.income,l.fee*l.people)<>0 or l.expense%cfg.main_fee<>0 or l.member_people<>0 then
  raise exception '返金の行は、支出に「残りポイント×参加費（%円）」を入れ、収入・人数は0にしてください',cfg.main_fee;
 end if;
 if l.planned then return; end if;
 pts:=l.expense/cfg.main_fee;
 if pts>1000 then raise exception '返金額が大きすぎます'; end if;
 insert into team_points(member_id,delta,amount,reason,ledger_id,created_by)
  values(p_member,-pts,0,'退会時の返金（会計）',p_ledger,p_actor);
end $$;
revoke all on function app_ledger_refund_sync(uuid,uuid,text) from public,anon,authenticated;

-- 既存データ：すでに削除したメンバーの番号を外し、メインの番号を詰め直す（何度実行しても同じ結果）。
update members set number='' where squad='main' and not active and trim(number) ~ '^[0-9]{1,6}$';
select app_renumber_members('main');

NOTIFY pgrst, 'reload schema';
COMMIT;
SELECT 'migration_complete' AS result;
