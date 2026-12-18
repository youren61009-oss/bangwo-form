-- 幫我填表單 資料庫結構
-- 用法：Supabase 後台 → SQL Editor → New query → 整份貼上 → Run

-- ========== 資料表 ==========

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default '新同學',
  school text default '',
  points int not null default 10,          -- 新註冊送 10 點
  created_at timestamptz not null default now()
);

create table if not exists public.surveys (
  id bigint generated always as identity primary key,
  owner_id uuid not null references public.profiles(id) on delete cascade,
  title text not null check (char_length(title) between 2 and 60),
  description text not null default '' check (char_length(description) <= 300),
  url text not null check (url ~ '^https://'),
  minutes int not null check (minutes between 1 and 15),   -- 預估填寫分鐘 = 每份回覆的點數
  audience text not null default '不限' check (char_length(audience) <= 40),
  target_count int not null default 100 check (target_count between 1 and 2000),
  responses_count int not null default 0,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);

-- 完成碼放獨立的表，前端完全讀不到
create table if not exists public.survey_secrets (
  survey_id bigint primary key references public.surveys(id) on delete cascade,
  code text not null
);

create table if not exists public.completions (
  id bigint generated always as identity primary key,
  survey_id bigint not null references public.surveys(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  points int not null,
  created_at timestamptz not null default now(),
  unique (survey_id, user_id)
);

-- 記錄輸錯完成碼的次數，防止亂猜
create table if not exists public.code_attempts (
  survey_id bigint not null references public.surveys(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  fails int not null default 0,
  primary key (survey_id, user_id)
);

-- ========== 權限：全部鎖起來，只能透過下面的函式操作 ==========

alter table public.profiles enable row level security;
alter table public.surveys enable row level security;
alter table public.survey_secrets enable row level security;
alter table public.completions enable row level security;
alter table public.code_attempts enable row level security;

drop policy if exists "read own profile" on public.profiles;
create policy "read own profile" on public.profiles
  for select using (auth.uid() = id);

drop policy if exists "read own completions" on public.completions;
create policy "read own completions" on public.completions
  for select using (auth.uid() = user_id);

drop policy if exists "read own surveys" on public.surveys;
create policy "read own surveys" on public.surveys
  for select using (auth.uid() = owner_id);

-- ========== 新使用者自動建立個人資料 ==========

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, display_name)
  values (new.id, coalesce(left(new.raw_user_meta_data->>'full_name', 20), '新同學'))
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ========== 函式 ==========

-- 首頁問卷列表：發問卷的人點數越多越前面，點數不夠付一份回覆的就暫停曝光
create or replace function public.get_feed()
returns table (
  id bigint, title text, description text, url text, minutes int,
  audience text, target_count int, responses_count int,
  owner_name text, owner_school text, owner_points int,
  created_at timestamptz, done boolean, mine boolean
)
language sql security definer set search_path = public stable as $$
  select s.id, s.title, s.description, s.url, s.minutes,
         s.audience, s.target_count, s.responses_count,
         p.display_name, p.school, p.points,
         s.created_at,
         exists (select 1 from completions c where c.survey_id = s.id and c.user_id = auth.uid()),
         s.owner_id = auth.uid()
  from surveys s
  join profiles p on p.id = s.owner_id
  where s.is_active
    and s.responses_count < s.target_count
    and p.points >= s.minutes
  order by p.points desc, s.created_at desc
  limit 100;
$$;

create or replace function public.create_survey(
  p_title text, p_description text, p_url text, p_minutes int,
  p_audience text, p_target int, p_code text
) returns bigint
language plpgsql security definer set search_path = public as $$
declare new_id bigint;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  if char_length(trim(p_code)) < 4 then raise exception '完成碼至少 4 個字'; end if;
  if (select count(*) from surveys where owner_id = auth.uid() and is_active) >= 3 then
    raise exception '同時最多只能上架 3 份問卷';
  end if;
  insert into surveys (owner_id, title, description, url, minutes, audience, target_count)
  values (auth.uid(), trim(p_title), trim(coalesce(p_description, '')), trim(p_url),
          p_minutes, coalesce(nullif(trim(p_audience), ''), '不限'), p_target)
  returning id into new_id;
  insert into survey_secrets (survey_id, code) values (new_id, upper(trim(p_code)));
  return new_id;
end $$;

-- 輸入完成碼領點數：發問卷的人扣點、填的人加點
create or replace function public.submit_completion(p_survey_id bigint, p_code text)
returns int
language plpgsql security definer set search_path = public as $$
declare s surveys; owner_pts int; real_code text; tries int;
begin
  if auth.uid() is null then raise exception '請先登入'; end if;
  select * into s from surveys where id = p_survey_id for update;
  if not found or not s.is_active then raise exception '這份問卷已經下架了'; end if;
  if s.owner_id = auth.uid() then raise exception '不能填自己的問卷'; end if;
  if exists (select 1 from completions where survey_id = s.id and user_id = auth.uid()) then
    raise exception '你已經填過這份了';
  end if;
  select fails into tries from code_attempts where survey_id = s.id and user_id = auth.uid();
  if coalesce(tries, 0) >= 5 then raise exception '完成碼輸錯太多次，這份不能再領了'; end if;

  select code into real_code from survey_secrets where survey_id = s.id;
  if upper(trim(p_code)) <> real_code then
    insert into code_attempts (survey_id, user_id, fails) values (s.id, auth.uid(), 1)
    on conflict (survey_id, user_id) do update set fails = code_attempts.fails + 1;
    return -1;  -- 完成碼錯誤（用回傳值而不是 raise，才不會把錯誤次數一起回滾）
  end if;

  select points into owner_pts from profiles where id = s.owner_id for update;
  if owner_pts < s.minutes then raise exception '對方點數不夠了，這份暫時領不到點'; end if;

  update profiles set points = points - s.minutes where id = s.owner_id;
  update profiles set points = points + s.minutes where id = auth.uid();
  update surveys set responses_count = responses_count + 1 where id = s.id;
  insert into completions (survey_id, user_id, points) values (s.id, auth.uid(), s.minutes);
  return s.minutes;
end $$;

create or replace function public.set_survey_active(p_survey_id bigint, p_active boolean)
returns void
language plpgsql security definer set search_path = public as $$
begin
  update surveys set is_active = p_active where id = p_survey_id and owner_id = auth.uid();
  if not found then raise exception '找不到這份問卷'; end if;
end $$;

create or replace function public.update_profile(p_name text, p_school text)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if char_length(trim(p_name)) not between 1 and 20 then raise exception '暱稱 1 到 20 個字'; end if;
  update profiles set display_name = trim(p_name), school = left(trim(coalesce(p_school, '')), 30)
  where id = auth.uid();
end $$;

-- 只開放必要的函式給前端
revoke all on function public.get_feed() from public, anon, authenticated;
revoke all on function public.create_survey(text,text,text,int,text,int,text) from public, anon, authenticated;
revoke all on function public.submit_completion(bigint,text) from public, anon, authenticated;
revoke all on function public.set_survey_active(bigint,boolean) from public, anon, authenticated;
revoke all on function public.update_profile(text,text) from public, anon, authenticated;
grant execute on function public.get_feed() to anon, authenticated;
grant execute on function public.create_survey(text,text,text,int,text,int,text) to authenticated;
grant execute on function public.submit_completion(bigint,text) to authenticated;
grant execute on function public.set_survey_active(bigint,boolean) to authenticated;
grant execute on function public.update_profile(text,text) to authenticated;

-- ========== 第二版：加上對象與類型分類 ==========
alter table public.surveys
  add column if not exists level text not null default '其他' check (level in ('高中','大學','其他')),
  add column if not exists category text not null default '其他'
    check (category in ('心理','教育','社會','商管行銷','健康醫療','科技資訊','生活休閒','其他'));
-- get_feed 與 create_survey 改版：get_feed 多回傳 level、category；create_survey 多兩個參數 p_level、p_category
-- （完整函式內容見 Supabase migration「add_level_category」）

-- ========== 第三版：點數制度（已套用為 migration「categories_and_points_v2」）==========
-- 註冊送 10 點；上架一份問卷扣 15 點；加速曝光扣 30 點，置頂 24 小時（可累加）
-- 填完別人的問卷拿「預估分鐘數」的點數，發問卷的人不再按份扣點
-- surveys 新增 boosted_until；新增函式 boost_survey(p_survey_id)
-- get_feed 改為：加速中的排最前，其餘按上架時間新到舊

-- ========== 第四版：稱號（已套用為 migration「titles」）==========
-- profiles 新增 title_key、custom_title；新增 title_need()、title_text()、set_title()、get_feed2()
-- 幫別人填過的份數：1 差我一份／10 小組報告的浮木／30 一整班的救星／50 期末救世主／67 我是奶龍／100 我是你爸爸
-- 200 我是你奶奶（隱藏）／500 自訂銀色稱號／999 自訂金色稱號；解鎖與否由伺服器依 completions 份數判斷

-- ========== 第五版：個人資料加年齡、性別（已套用為 migration「profile_age_gender」）==========
-- profiles 新增 age（10–99，選填）、gender（男／女／非二元／其他／不想說，選填）
-- 新增 update_profile(p_name, p_school, p_age, p_gender)；年齡性別只有本人讀得到，不會出現在 get_feed2

-- ========== 第六版：份數額度（已套用為 migration「response_quota」）==========
-- surveys 新增 quota（預設 10）、notice_seen_quota；收滿額度就不出現在 get_feed2、也不能再兌換完成碼
-- add_quota(p_survey_id, p_points 1–10)：每 1 點 +10 份額度；dismiss_quota_notice() 記錄發布者選了「先不用」

-- ========== 第七版：像素鳥語與寵物小紫（migration「bird_codes」「pet_xiaozi」）==========
-- code_redemptions 記錄每人用過的鳥語；redeem_bird_code(p_code) 回傳 {ok, effect, points} 或 {ok:false, reason:'unknown'|'used'}
-- 鳥語清單只寫在這個函式裡，網頁原始碼看不到。DANCE 可重複，其餘每人一次
-- profiles 新增 diamond_unlocked（鑽石自訂稱號）、has_pet（寵物小紫）

-- ========== 第八版：排行榜（migration「leaderboards」）==========
-- profiles 新增 pet_taps；add_pet_taps(n) 一次最多記 40 下，且要有寵物小紫才會記
-- get_leaderboard('filled'|'collected'|'taps')：前 50 名加上自己那一列，同分同名次

-- ========== 新開張限定：上架費用 15 → 10（migration「promo_post_cost_10」）==========
-- 費用集中在 post_cost()，要改回 15 只要改這個函式，前端改 index.html 的 COST_POST

-- ========== 計時驗證（migration「timed_claims」）==========
-- 完成碼改成選填；沒設完成碼的問卷用計時驗證：
--   start_fill() 記下第一次打開表單的時間；claim_fill() 要過 min_fill_seconds（預估分鐘 40%，至少 45 秒）才給點
--   每人一小時最多領 20 份
-- report_mismatch()：發布人回報表單實際收到的份數，存在 survey_reports 給管理員查看
-- 舊的 submit_completion 仍保留，但網站已改用 claim_fill
