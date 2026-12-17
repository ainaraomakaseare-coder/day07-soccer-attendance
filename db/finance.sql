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
