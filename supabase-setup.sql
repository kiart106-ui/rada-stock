-- =====================================================================
--  RADA Stock : Supabase setup
--  วิธีใช้: Supabase Dashboard > SQL Editor > New query > วางทั้งไฟล์ > Run
--  รันครั้งเดียวตอนตั้งค่าโปรเจกต์ใหม่
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------- Tables ----------
create table if not exists public.profiles (
  id         uuid primary key references auth.users(id) on delete cascade,
  username   text not null unique,
  name       text not null,
  role       text not null default 'staff' check (role in ('admin','staff')),
  created_at timestamptz not null default now()
);

create table if not exists public.categories (
  id         bigint generated always as identity primary key,
  name       text not null unique,
  created_at timestamptz not null default now()
);

create table if not exists public.items (
  id          bigint generated always as identity primary key,
  name        text not null,
  description text not null default '',
  cat         text not null default '',
  qty         int  not null default 0 check (qty >= 0),
  min         int  not null default 0 check (min >= 0),
  unit        text not null default 'ชิ้น',
  created_at  timestamptz not null default now()
);

create table if not exists public.logs (
  id         bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  type       text not null check (type in ('withdraw','in','adjust')),
  item_id    bigint references public.items(id) on delete set null,
  item_name  text not null,
  unit       text not null default '',
  qty        int  not null,
  after      int  not null,
  user_id    uuid references auth.users(id) on delete set null,
  user_name  text not null default '',
  note       text not null default ''
);
-- ราคาต่อหน่วย (บาท) ที่แอดมินใส่ตอนรับสินค้าเข้า; ว่างได้
alter table public.logs add column if not exists price numeric(12,2) check (price >= 0);
create index if not exists logs_created_idx on public.logs (created_at desc);
create index if not exists logs_user_idx    on public.logs (user_id);

grant select, insert, update, delete on public.profiles, public.categories, public.items, public.logs to authenticated;
grant usage on all sequences in schema public to authenticated;

-- ---------- Helpers ----------
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and role = 'admin');
$$;

-- ---------- Row Level Security ----------
alter table public.profiles   enable row level security;
alter table public.categories enable row level security;
alter table public.items      enable row level security;
alter table public.logs       enable row level security;

-- ลบ policy เดิมก่อน เพื่อให้รันไฟล์นี้ซ้ำได้
drop policy if exists "profiles: read"          on public.profiles;
drop policy if exists "categories: read"        on public.categories;
drop policy if exists "categories: admin write" on public.categories;
drop policy if exists "items: read"             on public.items;
drop policy if exists "items: admin write"      on public.items;
drop policy if exists "logs: read"              on public.logs;
drop policy if exists "logs: admin insert"      on public.logs;

create policy "profiles: read"   on public.profiles   for select to authenticated using (true);

create policy "categories: read" on public.categories for select to authenticated using (true);
create policy "categories: admin write" on public.categories for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

create policy "items: read"      on public.items      for select to authenticated using (true);
create policy "items: admin write" on public.items for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- staff เห็นเฉพาะประวัติของตัวเอง, admin เห็นทั้งหมด
create policy "logs: read" on public.logs for select to authenticated
  using (public.is_admin() or user_id = auth.uid());
-- admin insert ได้ตรง ๆ (ใช้ตอนนำเข้าข้อมูลเดิม); การเบิก/รับเข้าปกติผ่าน move_stock()
create policy "logs: admin insert" on public.logs for insert to authenticated
  with check (public.is_admin());

-- ---------- Stock functions ----------
-- เบิก / รับเข้า / ปรับลด : ตัดสต็อกแบบ atomic + บันทึกประวัติ
-- (ลบเวอร์ชันเก่าที่ไม่มี p_price ก่อน เพื่อไม่ให้มีฟังก์ชันชื่อซ้ำ 2 ตัว)
drop function if exists public.move_stock(bigint, text, int, text);
drop function if exists public.save_item(bigint, text, text, text, int, int, text);
create or replace function public.move_stock(p_item bigint, p_type text, p_qty int, p_note text default '', p_price numeric default null)
returns int language plpgsql security definer set search_path = public as $$
declare
  prof profiles;
  it items;
  new_qty int;
begin
  select * into prof from profiles where id = auth.uid();
  if not found then raise exception 'ไม่ได้เข้าสู่ระบบ'; end if;
  if p_type not in ('withdraw','in','adjust') then raise exception 'ประเภทรายการไม่ถูกต้อง'; end if;
  if p_type <> 'withdraw' and prof.role <> 'admin' then raise exception 'ไม่มีสิทธิ์ทำรายการนี้'; end if;
  if p_qty is null or p_qty < 1 then raise exception 'กรุณาระบุจำนวน'; end if;
  if p_price < 0 then raise exception 'ราคาต้องไม่ติดลบ'; end if;
  if p_type <> 'in' then p_price := null; end if;

  select * into it from items where id = p_item for update;
  if not found then raise exception 'ไม่พบสินค้า (อาจถูกลบไปแล้ว)'; end if;
  if p_type <> 'in' and p_qty > it.qty then
    raise exception 'สต็อกไม่พอ (คงเหลือ % %)', it.qty, it.unit;
  end if;

  update items set qty = qty + (case when p_type = 'in' then p_qty else -p_qty end)
   where id = p_item returning qty into new_qty;

  insert into logs (type, item_id, item_name, unit, qty, after, user_id, user_name, note, price)
  values (p_type, it.id, it.name, it.unit, p_qty, new_qty, prof.id, prof.name, coalesce(trim(p_note), ''), p_price);
  return new_qty;
end $$;

-- เพิ่ม/แก้ไขสินค้า (admin) + บันทึกประวัติถ้าจำนวนเปลี่ยน
create or replace function public.save_item(
  p_id bigint, p_name text, p_desc text, p_cat text, p_qty int, p_min int, p_unit text, p_price numeric default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare
  prof profiles;
  old_qty int;
  new_id bigint;
  diff int;
begin
  select * into prof from profiles where id = auth.uid() and role = 'admin';
  if not found then raise exception 'ไม่มีสิทธิ์ทำรายการนี้'; end if;
  if coalesce(trim(p_name), '') = '' then raise exception 'กรุณากรอกชื่อสินค้า'; end if;
  p_qty  := greatest(coalesce(p_qty, 0), 0);
  p_min  := greatest(coalesce(p_min, 0), 0);
  p_unit := coalesce(nullif(trim(p_unit), ''), 'ชิ้น');
  if p_price < 0 then raise exception 'ราคาต้องไม่ติดลบ'; end if;

  if p_id is null then
    insert into items (name, description, cat, qty, min, unit)
    values (trim(p_name), coalesce(trim(p_desc), ''), coalesce(p_cat, ''), p_qty, p_min, p_unit)
    returning id into new_id;
    if p_qty > 0 then
      insert into logs (type, item_id, item_name, unit, qty, after, user_id, user_name, note, price)
      values ('in', new_id, trim(p_name), p_unit, p_qty, p_qty, prof.id, prof.name, 'เพิ่มสินค้าใหม่', p_price);
    end if;
  else
    select qty into old_qty from items where id = p_id for update;
    if not found then raise exception 'ไม่พบสินค้า (อาจถูกลบไปแล้ว)'; end if;
    update items set name = trim(p_name), description = coalesce(trim(p_desc), ''), cat = coalesce(p_cat, ''),
                     qty = p_qty, min = p_min, unit = p_unit
     where id = p_id;
    new_id := p_id;
    diff := p_qty - old_qty;
    if diff <> 0 then
      insert into logs (type, item_id, item_name, unit, qty, after, user_id, user_name, note)
      values (case when diff > 0 then 'in' else 'adjust' end, p_id, trim(p_name), p_unit, abs(diff), p_qty,
              prof.id, prof.name, 'แก้ไขจำนวนจากหน้าแก้ไขสินค้า');
    end if;
  end if;
  return new_id;
end $$;

-- ---------- User management ----------
-- ชื่อผู้ใช้ "staff" จะถูกเก็บใน Supabase Auth เป็นอีเมล staff@rada.local (ไม่มีการส่งอีเมลจริง)
create or replace function public._check_user(p_name text, p_username text, p_password text, p_require_pw boolean)
returns void language plpgsql as $$
begin
  if coalesce(trim(p_name), '') = '' then raise exception 'กรุณากรอกชื่อที่แสดง'; end if;
  if lower(coalesce(trim(p_username), '')) !~ '^[a-z0-9._-]{2,32}$' then
    raise exception 'ชื่อผู้ใช้ต้องเป็นภาษาอังกฤษ/ตัวเลข 2-32 ตัว (ห้ามมีช่องว่าง)';
  end if;
  if (p_require_pw or coalesce(p_password, '') <> '') and length(coalesce(p_password, '')) < 4 then
    raise exception 'รหัสผ่านต้องมีอย่างน้อย 4 ตัว';
  end if;
end $$;

create or replace function public._create_auth_user(p_username text, p_password text)
returns uuid language plpgsql security definer set search_path = public, extensions, auth as $$
declare
  uid uuid := gen_random_uuid();
  em  text := lower(trim(p_username)) || '@rada.local';
begin
  insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
                          raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
                          confirmation_token, recovery_token, email_change_token_new, email_change)
  values ('00000000-0000-0000-0000-000000000000', uid, 'authenticated', 'authenticated', em,
          crypt(p_password, gen_salt('bf')), now(),
          '{"provider":"email","providers":["email"]}', '{}', now(), now(), '', '', '', '');
  insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
  values (gen_random_uuid(), uid, uid::text,
          jsonb_build_object('sub', uid::text, 'email', em, 'email_verified', true),
          'email', now(), now(), now());
  return uid;
end $$;

-- ยังไม่มีผู้ใช้เลย? (ใช้แสดงหน้าสร้างแอดมินคนแรก)
create or replace function public.needs_setup() returns boolean
language sql stable security definer set search_path = public as $$
  select not exists (select 1 from profiles);
$$;

-- สร้างแอดมินคนแรก (ใช้ได้ครั้งเดียวตอนยังไม่มีผู้ใช้)
create or replace function public.setup_first_admin(p_name text, p_username text, p_password text)
returns void language plpgsql security definer set search_path = public as $$
declare uid uuid;
begin
  perform pg_advisory_xact_lock(7240531);
  if exists (select 1 from profiles) then raise exception 'ระบบถูกตั้งค่าไปแล้ว กรุณาเข้าสู่ระบบ'; end if;
  perform _check_user(p_name, p_username, p_password, true);
  uid := _create_auth_user(p_username, p_password);
  insert into profiles (id, username, name, role) values (uid, lower(trim(p_username)), trim(p_name), 'admin');
end $$;

create or replace function public.admin_create_user(p_name text, p_username text, p_password text, p_role text)
returns uuid language plpgsql security definer set search_path = public as $$
declare uid uuid;
begin
  if not is_admin() then raise exception 'ไม่มีสิทธิ์ทำรายการนี้'; end if;
  perform _check_user(p_name, p_username, p_password, true);
  if p_role not in ('admin','staff') then raise exception 'สิทธิ์ไม่ถูกต้อง'; end if;
  if exists (select 1 from profiles where username = lower(trim(p_username))) then
    raise exception 'ชื่อผู้ใช้นี้ถูกใช้แล้ว';
  end if;
  uid := _create_auth_user(p_username, p_password);
  insert into profiles (id, username, name, role) values (uid, lower(trim(p_username)), trim(p_name), p_role);
  return uid;
end $$;

create or replace function public.admin_update_user(p_id uuid, p_name text, p_username text, p_role text, p_password text default null)
returns void language plpgsql security definer set search_path = public, extensions, auth as $$
declare
  cur profiles;
  em text := lower(trim(p_username)) || '@rada.local';
begin
  if not is_admin() then raise exception 'ไม่มีสิทธิ์ทำรายการนี้'; end if;
  perform _check_user(p_name, p_username, p_password, false);
  select * into cur from profiles where id = p_id for update;
  if not found then raise exception 'ไม่พบผู้ใช้'; end if;
  if p_id = auth.uid() then p_role := cur.role; end if;            -- เปลี่ยนสิทธิ์ตัวเองไม่ได้
  if p_role not in ('admin','staff') then raise exception 'สิทธิ์ไม่ถูกต้อง'; end if;
  if cur.role = 'admin' and p_role <> 'admin'
     and (select count(*) from profiles where role = 'admin') <= 1 then
    raise exception 'ต้องมีแอดมินอย่างน้อย 1 คน';
  end if;
  if exists (select 1 from profiles where username = lower(trim(p_username)) and id <> p_id) then
    raise exception 'ชื่อผู้ใช้นี้ถูกใช้แล้ว';
  end if;

  update profiles set name = trim(p_name), username = lower(trim(p_username)), role = p_role where id = p_id;
  update auth.users set email = em, updated_at = now(),
         encrypted_password = case when coalesce(p_password, '') <> ''
                                   then crypt(p_password, gen_salt('bf')) else encrypted_password end
   where id = p_id;
  update auth.identities set identity_data = identity_data || jsonb_build_object('email', em)
   where user_id = p_id and provider = 'email';
  update logs set user_name = trim(p_name) where user_id = p_id;
end $$;

create or replace function public.admin_delete_user(p_id uuid)
returns void language plpgsql security definer set search_path = public, auth as $$
declare cur profiles;
begin
  if not is_admin() then raise exception 'ไม่มีสิทธิ์ทำรายการนี้'; end if;
  if p_id = auth.uid() then raise exception 'ลบบัญชีตัวเองไม่ได้'; end if;
  select * into cur from profiles where id = p_id;
  if not found then raise exception 'ไม่พบผู้ใช้'; end if;
  if cur.role = 'admin' and (select count(*) from profiles where role = 'admin') <= 1 then
    raise exception 'ต้องมีแอดมินอย่างน้อย 1 คน';
  end if;
  delete from auth.users where id = p_id;   -- profiles ถูกลบตาม, ประวัติยังอยู่
end $$;

-- ---------- Function permissions ----------
revoke execute on function public._check_user(text, text, text, boolean) from public, anon, authenticated;
revoke execute on function public._create_auth_user(text, text)          from public, anon, authenticated;
revoke execute on function public.move_stock(bigint, text, int, text, numeric) from public, anon;
revoke execute on function public.save_item(bigint, text, text, text, int, int, text, numeric) from public, anon;
revoke execute on function public.admin_create_user(text, text, text, text)           from public, anon;
revoke execute on function public.admin_update_user(uuid, text, text, text, text)     from public, anon;
revoke execute on function public.admin_delete_user(uuid)                              from public, anon;
grant  execute on function public.needs_setup()                          to anon, authenticated;
grant  execute on function public.setup_first_admin(text, text, text)    to anon, authenticated;
grant  execute on function public.move_stock(bigint, text, int, text, numeric) to authenticated;
grant  execute on function public.save_item(bigint, text, text, text, int, int, text, numeric) to authenticated;
grant  execute on function public.admin_create_user(text, text, text, text)           to authenticated;
grant  execute on function public.admin_update_user(uuid, text, text, text, text)     to authenticated;
grant  execute on function public.admin_delete_user(uuid)                              to authenticated;

-- ---------- Realtime (อัปเดตทุกเครื่องทันที) ----------
do $$
declare t text;
begin
  foreach t in array array['profiles','categories','items','logs'] loop
    if not exists (select 1 from pg_publication_tables
                   where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;
