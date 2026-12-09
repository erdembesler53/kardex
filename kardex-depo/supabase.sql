-- =====================================================================
-- KARDEX Depo — Supabase kurulumu / güncellemesi  (v8: KARDEX + atölye + çelik + kalıplar + hareket geçmişi + dokümanlar)
-- Supabase → SQL Editor → New query → bu dosyanın TAMAMINI yapıştır → Run
-- Tekrar çalıştırmak güvenlidir; mevcut veriler silinmez.
-- =====================================================================

-- 1) Kutular / koliler (adres bilgisi, not, müşteri, onay tarihi)
create table if not exists public.kardex_kutular (
  adres        text primary key,               -- örn. B-01-05-01
  dolap        text not null check (dolap in ('A','B')),
  raf          int  not null,
  satir        int  not null,
  sira         int  not null,
  icerik       text[] not null default '{}',   -- v1'den kalma, artık kullanılmıyor
  miktar       text,                           -- v1'den kalma, artık kullanılmıyor
  musteri      text,
  onay_tarihi  date,
  notlar       text,
  guncelleyen  text,
  guncelleme   timestamptz not null default now()
);

-- 2) Ayarlar
create table if not exists public.kardex_ayarlar (
  id          int primary key default 1 check (id = 1),
  ayar        jsonb not null,
  guncelleyen text,
  guncelleme  timestamptz not null default now()
);
insert into public.kardex_ayarlar (id, ayar) values (1,
  '{"shelves":20,"cab":{"A":{"name":"Sol","desc":"Atölye malzemeleri","rows":8,"depth":2,"kind":"kasa"},"B":{"name":"Sağ","desc":"Onaylı ürünler","rows":8,"depth":2,"kind":"koli"}}}')
on conflict (id) do nothing;
-- A = gri kasa, B = kahverengi koli
update public.kardex_ayarlar
   set ayar = jsonb_set(jsonb_set(ayar, '{cab,A,kind}', '"kasa"'), '{cab,B,kind}', '"koli"')
 where id = 1;

-- 3) Stok: her kutudaki her ürün ve güncel adedi
create table if not exists public.kardex_stok (
  adres       text not null,
  urun        text not null,
  adet        numeric not null default 0,
  birim       text not null default 'ad',
  guncelleyen text,
  guncelleme  timestamptz not null default now(),
  primary key (adres, urun)
);

-- 4) Hareket geçmişi (kim, ne zaman, hangi üründen kaç adet ekledi / aldı)
create table if not exists public.kardex_hareketler (
  id        bigserial primary key,
  adres     text not null,
  islem     text not null,
  detay     text,
  kullanici text,
  zaman     timestamptz not null default now()
);
alter table public.kardex_hareketler add column if not exists urun   text;
alter table public.kardex_hareketler add column if not exists miktar numeric;   -- + giriş / − çıkış
alter table public.kardex_hareketler add column if not exists bakiye numeric;   -- hareket sonrası kalan
create index if not exists kardex_hareketler_adres on public.kardex_hareketler (adres, zaman desc);
create index if not exists kardex_hareketler_zaman on public.kardex_hareketler (zaman desc);

-- 4b) Ürün dokümanları (fotoğraf, PDF, Excel…) — ürün adına bağlı, dosyalar Storage'da
create table if not exists public.kardex_dosyalar (
  id         bigserial primary key,
  urun       text not null,
  adres      text,                 -- yüklendiği kutu (bilgi amaçlı)
  yol        text not null,        -- Storage içindeki dosya yolu
  ad         text not null,        -- görünen dosya adı
  tur        text,
  boyut      bigint,
  yukleyen   text,
  zaman      timestamptz not null default now(),
  unique (urun, yol)
);
create index if not exists kardex_dosyalar_urun on public.kardex_dosyalar (urun);

-- 5) v1 verisini taşı: eski "içerik" listesindeki ürünler stoğa 0 adetle aktarılır
insert into public.kardex_stok (adres, urun, adet)
select k.adres, upper(trim(u)), 0
  from public.kardex_kutular k, unnest(k.icerik) as u
 where trim(u) <> ''
on conflict do nothing;
update public.kardex_kutular set icerik = '{}' where cardinality(icerik) > 0;

-- 6) Stok işlemleri (her değişiklik otomatik olarak geçmişe yazılır)
create or replace function public._kx_user() returns text
language sql stable as $$ select coalesce(auth.jwt() ->> 'email', 'bilinmiyor') $$;

create or replace function public._kx_kutu(p_adres text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_adres !~ '^[AB]-\d{2}-\d{2}-\d{2}$' then raise exception 'Geçersiz adres: %', p_adres; end if;
  insert into kardex_kutular (adres, dolap, raf, satir, sira, guncelleyen)
  values (p_adres, split_part(p_adres,'-',1), split_part(p_adres,'-',2)::int,
          split_part(p_adres,'-',3)::int, split_part(p_adres,'-',4)::int, _kx_user())
  on conflict (adres) do update set guncelleme = now(), guncelleyen = excluded.guncelleyen;
end $$;

-- Ekle (+) / Çıkar (−)
create or replace function public.stok_hareket(
  p_adres text, p_urun text, p_miktar numeric,
  p_aciklama text default null, p_birim text default null, p_islem text default null)
returns numeric
language plpgsql security definer set search_path = public as $$
declare v_eski numeric; v_yeni numeric; v_user text := _kx_user();
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  p_urun := trim(p_urun);
  if coalesce(p_urun,'') = '' then raise exception 'Ürün adı boş olamaz'; end if;
  if p_miktar is null or p_miktar = 0 then raise exception 'Miktar 0 olamaz'; end if;
  perform _kx_kutu(p_adres);
  insert into kardex_stok (adres, urun, adet, birim, guncelleyen)
  values (p_adres, p_urun, 0, coalesce(nullif(trim(p_birim),''), 'ad'), v_user)
  on conflict (adres, urun) do nothing;
  select adet into v_eski from kardex_stok where adres = p_adres and urun = p_urun for update;
  v_yeni := v_eski + p_miktar;
  if v_yeni < 0 then
    raise exception 'Yetersiz stok: % kutusunda % için % var, % çıkarılamaz', p_adres, p_urun, v_eski, -p_miktar;
  end if;
  update kardex_stok
     set adet = v_yeni, birim = coalesce(nullif(trim(p_birim),''), birim), guncelleyen = v_user, guncelleme = now()
   where adres = p_adres and urun = p_urun;
  insert into kardex_hareketler (adres, islem, detay, kullanici, urun, miktar, bakiye)
  values (p_adres, coalesce(p_islem, case when p_miktar > 0 then 'giriş' else 'çıkış' end),
          nullif(trim(p_aciklama),''), v_user, p_urun, p_miktar, v_yeni);
  return v_yeni;
end $$;

-- Sayım: adedi verilen değere ayarla, farkı "sayım" hareketi olarak yaz
create or replace function public.stok_ayarla(
  p_adres text, p_urun text, p_adet numeric, p_aciklama text default null, p_birim text default null)
returns numeric
language plpgsql security definer set search_path = public as $$
declare v_eski numeric;
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  if p_adet is null or p_adet < 0 then raise exception 'Geçersiz adet'; end if;
  p_urun := trim(p_urun);
  select adet into v_eski from kardex_stok where adres = p_adres and urun = p_urun;
  if coalesce(v_eski, 0) = p_adet then
    perform _kx_kutu(p_adres);
    insert into kardex_stok (adres, urun, adet, birim, guncelleyen)
    values (p_adres, p_urun, p_adet, coalesce(nullif(trim(p_birim),''), 'ad'), _kx_user())
    on conflict (adres, urun) do update set birim = coalesce(nullif(trim(p_birim),''), kardex_stok.birim),
                                            guncelleyen = excluded.guncelleyen, guncelleme = now();
    -- sayım doğrulandı: miktar 0, bakiye = sayılan
    insert into kardex_hareketler (adres, islem, detay, kullanici, urun, miktar, bakiye)
    values (p_adres, 'sayım doğrulandı', nullif(trim(p_aciklama),''), _kx_user(), p_urun, 0, p_adet);
    return p_adet;
  end if;
  return stok_hareket(p_adres, p_urun, p_adet - coalesce(v_eski, 0), coalesce(p_aciklama, 'Sayım'), p_birim, 'sayım');
end $$;

-- Adedi 0 olan ürünü kutudan kaldır
create or replace function public.urun_kaldir(p_adres text, p_urun text) returns void
language plpgsql security definer set search_path = public as $$
declare v numeric;
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  select adet into v from kardex_stok where adres = p_adres and urun = p_urun for update;
  if not found then return; end if;
  if v <> 0 then raise exception 'Önce stoğu sıfırlayın (kalan %)', v; end if;
  delete from kardex_stok where adres = p_adres and urun = p_urun;
  insert into kardex_hareketler (adres, islem, kullanici, urun) values (p_adres, 'ürün kaldırıldı', _kx_user(), p_urun);
end $$;

-- Tüm kutuyu başka adrese taşı
create or replace function public.kutu_tasi(p_kaynak text, p_hedef text) returns void
language plpgsql security definer set search_path = public as $$
declare v_user text := _kx_user(); r record;
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  if p_kaynak = p_hedef then return; end if;
  if exists (select 1 from kardex_stok where adres = p_hedef) then raise exception '% dolu, önce boşaltın', p_hedef; end if;
  perform _kx_kutu(p_hedef);
  update kardex_kutular h set musteri = k.musteri, onay_tarihi = k.onay_tarihi, notlar = k.notlar
    from kardex_kutular k where k.adres = p_kaynak and h.adres = p_hedef;
  for r in select * from kardex_stok where adres = p_kaynak and adet <> 0 loop
    insert into kardex_hareketler (adres, islem, detay, kullanici, urun, miktar, bakiye) values
      (p_kaynak, 'taşıma çıkış', '→ ' || p_hedef, v_user, r.urun, -r.adet, 0),
      (p_hedef,  'taşıma giriş', '← ' || p_kaynak, v_user, r.urun,  r.adet, r.adet);
  end loop;
  insert into kardex_hareketler (adres, islem, detay, kullanici) values (p_hedef, 'kutu taşındı', p_kaynak || ' → ' || p_hedef, v_user);
  update kardex_stok set adres = p_hedef, guncelleyen = v_user, guncelleme = now() where adres = p_kaynak;
  delete from kardex_kutular where adres = p_kaynak;
end $$;

-- Kutuyu tamamen boşalt (her ürün çıkış olarak yazılır)
create or replace function public.kutu_bosalt(p_adres text, p_aciklama text default null) returns void
language plpgsql security definer set search_path = public as $$
declare v_user text := _kx_user(); r record;
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  for r in select * from kardex_stok where adres = p_adres for update loop
    if r.adet <> 0 then
      insert into kardex_hareketler (adres, islem, detay, kullanici, urun, miktar, bakiye)
      values (p_adres, 'boşaltma', p_aciklama, v_user, r.urun, -r.adet, 0);
    end if;
  end loop;
  delete from kardex_stok where adres = p_adres;
  delete from kardex_kutular where adres = p_adres;
  insert into kardex_hareketler (adres, islem, detay, kullanici) values (p_adres, 'kutu boşaltıldı', p_aciklama, v_user);
end $$;


-- Ürün adını / birimini düzelt (isteğe bağlı: tüm kutularda). Aynı kutuda yeni adla ürün varsa adetler birleşir.
create or replace function public.urun_ad_degistir(
  p_adres text, p_eski text, p_yeni text, p_birim text default null, p_tumu boolean default false)
returns int
language plpgsql security definer set search_path = public as $$
declare v_user text := _kx_user(); r record; v_n int := 0; v_d text;
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  p_eski := trim(p_eski); p_yeni := trim(p_yeni); p_birim := nullif(trim(p_birim), '');
  if coalesce(p_yeni, '') = '' then raise exception 'Yeni ürün adı boş olamaz'; end if;
  for r in select * from kardex_stok where urun = p_eski and (p_tumu or adres = p_adres) order by adres for update loop
    if p_yeni <> p_eski then
      if exists (select 1 from kardex_stok where adres = r.adres and urun = p_yeni) then
        update kardex_stok set adet = adet + r.adet, birim = coalesce(p_birim, birim), guncelleyen = v_user, guncelleme = now()
         where adres = r.adres and urun = p_yeni;
        delete from kardex_stok where adres = r.adres and urun = p_eski;
      else
        update kardex_stok set urun = p_yeni, birim = coalesce(p_birim, birim), guncelleyen = v_user, guncelleme = now()
         where adres = r.adres and urun = p_eski;
      end if;
      -- geçmiş kayıtları da yeni ada bağla (eski ad aşağıdaki düzeltme kaydında saklanır)
      update kardex_hareketler set urun = p_yeni where adres = r.adres and urun = p_eski;
    else
      update kardex_stok set birim = coalesce(p_birim, birim), guncelleyen = v_user, guncelleme = now()
       where adres = r.adres and urun = p_eski;
    end if;
    v_d := concat_ws(' · ',
             case when p_yeni <> p_eski then p_eski || ' → ' || p_yeni end,
             case when p_birim is not null and p_birim <> r.birim then 'birim: ' || r.birim || ' → ' || p_birim end);
    insert into kardex_hareketler (adres, islem, detay, kullanici, urun)
    values (r.adres, 'ürün düzeltildi', nullif(v_d, ''), v_user, p_yeni);
    v_n := v_n + 1;
  end loop;
  if v_n = 0 then raise exception '% kutusunda % bulunamadı', p_adres, p_eski; end if;
  -- dokümanlar yeni ada da bağlanır; eski ad hiçbir kutuda kalmadıysa eski bağlantı kaldırılır
  if p_yeni <> p_eski then
    insert into kardex_dosyalar (urun, adres, yol, ad, tur, boyut, yukleyen, zaman)
    select p_yeni, adres, yol, ad, tur, boyut, yukleyen, zaman from kardex_dosyalar where urun = p_eski
    on conflict (urun, yol) do nothing;
    if not exists (select 1 from kardex_stok where urun = p_eski) then
      delete from kardex_dosyalar where urun = p_eski;
    end if;
  end if;
  return v_n;
end $$;

-- Fonksiyon yetkileri: yalnızca giriş yapmış kullanıcılar
revoke all on function public._kx_kutu(text) from public, anon, authenticated;
revoke all on function public.stok_hareket(text,text,numeric,text,text,text) from public, anon;
revoke all on function public.stok_ayarla(text,text,numeric,text,text)       from public, anon;
revoke all on function public.urun_kaldir(text,text)                         from public, anon;
revoke all on function public.kutu_tasi(text,text)                           from public, anon;
revoke all on function public.kutu_bosalt(text,text)                         from public, anon;
grant execute on function public.stok_hareket(text,text,numeric,text,text,text) to authenticated;
grant execute on function public.stok_ayarla(text,text,numeric,text,text)       to authenticated;
grant execute on function public.urun_kaldir(text,text)                         to authenticated;
grant execute on function public.kutu_tasi(text,text)                           to authenticated;
grant execute on function public.kutu_bosalt(text,text)                         to authenticated;
revoke all on function public.urun_ad_degistir(text,text,text,text,boolean) from public, anon;
grant execute on function public.urun_ad_degistir(text,text,text,text,boolean) to authenticated;

-- 7) Güvenlik kuralları
alter table public.kardex_kutular    enable row level security;
alter table public.kardex_ayarlar    enable row level security;
alter table public.kardex_hareketler enable row level security;
alter table public.kardex_stok       enable row level security;
alter table public.kardex_dosyalar   enable row level security;

drop policy if exists "kutular_oku"  on public.kardex_kutular;
drop policy if exists "kutular_yaz"  on public.kardex_kutular;
drop policy if exists "ayarlar_oku"  on public.kardex_ayarlar;
drop policy if exists "ayarlar_yaz"  on public.kardex_ayarlar;
drop policy if exists "hareket_oku"  on public.kardex_hareketler;
drop policy if exists "hareket_ekle" on public.kardex_hareketler;
drop policy if exists "stok_oku"     on public.kardex_stok;
drop policy if exists "dosya_oku"    on public.kardex_dosyalar;
drop policy if exists "dosya_ekle"   on public.kardex_dosyalar;
drop policy if exists "dosya_sil"    on public.kardex_dosyalar;

create policy "kutular_oku"  on public.kardex_kutular    for select to authenticated using (true);
create policy "kutular_yaz"  on public.kardex_kutular    for all    to authenticated using (true) with check (true);
create policy "ayarlar_oku"  on public.kardex_ayarlar    for select to authenticated using (true);
create policy "ayarlar_yaz"  on public.kardex_ayarlar    for all    to authenticated using (true) with check (true);
create policy "hareket_oku"  on public.kardex_hareketler for select to authenticated using (true);
-- Not satırları (bilgi/ayar) için; stok miktarı içeren kayıtlar yalnız fonksiyonlarla yazılır
create policy "hareket_ekle" on public.kardex_hareketler for insert to authenticated with check (miktar is null and bakiye is null);
-- Stok tablosu yalnızca okunur; değişiklik sadece yukarıdaki fonksiyonlarla (geçmiş kaydı zorunlu)
create policy "stok_oku"     on public.kardex_stok       for select to authenticated using (true);
create policy "dosya_oku"    on public.kardex_dosyalar   for select to authenticated using (true);
create policy "dosya_ekle"   on public.kardex_dosyalar   for insert to authenticated with check (true);
create policy "dosya_sil"    on public.kardex_dosyalar   for delete to authenticated using (true);

-- 7b) Dosya deposu (Storage): özel klasör, yalnızca giriş yapanlar; dosya başına en fazla 20 MB
insert into storage.buckets (id, name, public, file_size_limit)
values ('kardex-dosyalar', 'kardex-dosyalar', false, 20971520)
on conflict (id) do update set public = false, file_size_limit = 20971520;
drop policy if exists "kx_dosya_oku"   on storage.objects;
drop policy if exists "kx_dosya_yukle" on storage.objects;
drop policy if exists "kx_dosya_sil"   on storage.objects;
create policy "kx_dosya_oku"   on storage.objects for select to authenticated using (bucket_id = 'kardex-dosyalar');
create policy "kx_dosya_yukle" on storage.objects for insert to authenticated with check (bucket_id = 'kardex-dosyalar');
create policy "kx_dosya_sil"   on storage.objects for delete to authenticated using (bucket_id = 'kardex-dosyalar');

-- 8) Canlı güncelleme
do $$ begin
  begin alter publication supabase_realtime add table public.kardex_kutular; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.kardex_ayarlar; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.kardex_stok;    exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.kardex_dosyalar; exception when duplicate_object then null; end;
end $$;

-- =====================================================================
-- 9) ATÖLYE (bölüm bazlı takım/malzeme stoğu)
-- =====================================================================
create table if not exists public.atolye_stok (
  id          bigserial primary key,
  bolum       text not null,                 -- FREZE, TORNA, KALIPHANE …
  malzeme     text not null,
  olcu        text not null default '',
  adet        numeric check (adet is null or adet >= 0),   -- boş = henüz sayılmadı
  birim       text not null default 'ad',
  notlar      text,
  guncelleyen text,
  guncelleme  timestamptz not null default now(),
  unique (bolum, malzeme, olcu)
);
create index if not exists atolye_stok_bolum on public.atolye_stok (bolum);
create table if not exists public.atolye_hurda (
  id        bigserial primary key,
  bolum     text,
  malzeme   text not null,
  olcu      text not null default '',
  adet      numeric not null,
  neden     text,
  kullanici text,
  zaman     timestamptz not null default now()
);

create or replace function public._atl_ad(m text, o text) returns text
language sql immutable as $$ select m || case when coalesce(o,'') <> '' then ' · ' || o else '' end $$;

-- giriş (+) / çıkış (−)
create or replace function public.atl_hareket(
  p_bolum text, p_malzeme text, p_olcu text, p_miktar numeric,
  p_aciklama text default null, p_islem text default null, p_birim text default null)
returns numeric
language plpgsql security definer set search_path = public as $$
declare v atolye_stok%rowtype; v_yeni numeric; v_user text := _kx_user();
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  p_bolum := trim(p_bolum); p_malzeme := trim(p_malzeme); p_olcu := coalesce(trim(p_olcu), '');
  if coalesce(p_bolum,'') = '' or coalesce(p_malzeme,'') = '' then raise exception 'Bölüm ve malzeme adı gerekli'; end if;
  if p_miktar is null or p_miktar = 0 then raise exception 'Miktar 0 olamaz'; end if;
  select * into v from atolye_stok where bolum = p_bolum and malzeme = p_malzeme and olcu = p_olcu for update;
  if not found then
    if p_miktar < 0 then raise exception '% bölümünde % yok', p_bolum, _atl_ad(p_malzeme, p_olcu); end if;
    insert into atolye_stok (bolum, malzeme, olcu, adet, birim, guncelleyen)
    values (p_bolum, p_malzeme, p_olcu, 0, coalesce(nullif(trim(p_birim),''),'ad'), v_user)
    returning * into v;
  end if;
  if v.adet is null then raise exception '% henüz sayılmadı; önce sayım yapın', _atl_ad(p_malzeme, p_olcu); end if;
  v_yeni := v.adet + p_miktar;
  if v_yeni < 0 then raise exception 'Yetersiz stok: % bölümünde % için % var, % çıkarılamaz', p_bolum, _atl_ad(p_malzeme, p_olcu), v.adet, -p_miktar; end if;
  update atolye_stok set adet = v_yeni, birim = coalesce(nullif(trim(p_birim),''), birim), guncelleyen = v_user, guncelleme = now() where id = v.id;
  insert into kardex_hareketler (adres, islem, detay, kullanici, urun, miktar, bakiye)
  values ('ATL:' || p_bolum, coalesce(p_islem, case when p_miktar > 0 then 'giriş' else 'çıkış' end),
          nullif(trim(p_aciklama),''), v_user, _atl_ad(p_malzeme, p_olcu), p_miktar, v_yeni);
  return v_yeni;
end $$;

-- sayım: adedi verilen değere ayarla
create or replace function public.atl_ayarla(
  p_bolum text, p_malzeme text, p_olcu text, p_adet numeric, p_aciklama text default null)
returns numeric
language plpgsql security definer set search_path = public as $$
declare v atolye_stok%rowtype; v_user text := _kx_user();
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  if p_adet is null or p_adet < 0 then raise exception 'Geçersiz adet'; end if;
  p_olcu := coalesce(trim(p_olcu), '');
  select * into v from atolye_stok where bolum = p_bolum and malzeme = p_malzeme and olcu = p_olcu for update;
  if not found then raise exception '% bölümünde % bulunamadı', p_bolum, _atl_ad(p_malzeme, p_olcu); end if;
  if v.adet is null then
    update atolye_stok set adet = p_adet, guncelleyen = v_user, guncelleme = now() where id = v.id;
    insert into kardex_hareketler (adres, islem, detay, kullanici, urun, miktar, bakiye)
    values ('ATL:' || p_bolum, 'ilk sayım', nullif(trim(p_aciklama),''), v_user, _atl_ad(p_malzeme, p_olcu), null, p_adet);
    return p_adet;
  end if;
  if v.adet = p_adet then
    update atolye_stok set guncelleyen = v_user, guncelleme = now() where id = v.id;
    insert into kardex_hareketler (adres, islem, detay, kullanici, urun, miktar, bakiye)
    values ('ATL:' || p_bolum, 'sayım doğrulandı', nullif(trim(p_aciklama),''), v_user, _atl_ad(p_malzeme, p_olcu), 0, p_adet);
    return p_adet;
  end if;
  return atl_hareket(p_bolum, p_malzeme, p_olcu, p_adet - v.adet, coalesce(p_aciklama, 'Sayım'), 'sayım');
end $$;

-- yeni malzeme tanımla (adet boş = sayılacak)
create or replace function public.atl_ekle(
  p_bolum text, p_malzeme text, p_olcu text, p_adet numeric default null, p_birim text default null, p_notlar text default null)
returns bigint
language plpgsql security definer set search_path = public as $$
declare v_id bigint; v_user text := _kx_user();
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  p_bolum := trim(p_bolum); p_malzeme := trim(p_malzeme); p_olcu := coalesce(trim(p_olcu), '');
  if coalesce(p_malzeme,'') = '' then raise exception 'Malzeme adı gerekli'; end if;
  if p_adet is not null and p_adet < 0 then raise exception 'Geçersiz adet'; end if;
  if exists (select 1 from atolye_stok where bolum = p_bolum and malzeme = p_malzeme and olcu = p_olcu) then
    raise exception '% bölümünde % zaten var', p_bolum, _atl_ad(p_malzeme, p_olcu);
  end if;
  insert into atolye_stok (bolum, malzeme, olcu, adet, birim, notlar, guncelleyen)
  values (p_bolum, p_malzeme, p_olcu, p_adet, coalesce(nullif(trim(p_birim),''),'ad'), nullif(trim(p_notlar),''), v_user)
  returning id into v_id;
  insert into kardex_hareketler (adres, islem, detay, kullanici, urun, miktar, bakiye)
  values ('ATL:' || p_bolum, 'yeni malzeme', null, v_user, _atl_ad(p_malzeme, p_olcu), p_adet, p_adet);
  return v_id;
end $$;

-- bölümler arası transfer
create or replace function public.atl_transfer(
  p_kaynak text, p_hedef text, p_malzeme text, p_olcu text, p_miktar numeric, p_aciklama text default null)
returns numeric
language plpgsql security definer set search_path = public as $$
declare v atolye_stok%rowtype; h atolye_stok%rowtype;
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  if p_kaynak = p_hedef then raise exception 'Kaynak ve hedef bölüm aynı'; end if;
  if p_miktar is null or p_miktar <= 0 then raise exception 'Miktar 0''dan büyük olmalı'; end if;
  p_olcu := coalesce(trim(p_olcu), '');
  select * into v from atolye_stok where bolum = p_kaynak and malzeme = p_malzeme and olcu = p_olcu;
  if not found then raise exception '% bölümünde % yok', p_kaynak, _atl_ad(p_malzeme, p_olcu); end if;
  select * into h from atolye_stok where bolum = p_hedef and malzeme = p_malzeme and olcu = p_olcu;
  if found and h.adet is null then raise exception '% bölümündeki % henüz sayılmadı; önce orada sayım yapın', p_hedef, _atl_ad(p_malzeme, p_olcu); end if;
  perform atl_hareket(p_kaynak, p_malzeme, p_olcu, -p_miktar, concat_ws(' · ', '→ ' || p_hedef, nullif(trim(p_aciklama),'')), 'transfer çıkış');
  return atl_hareket(p_hedef, p_malzeme, p_olcu, p_miktar, concat_ws(' · ', '← ' || p_kaynak, nullif(trim(p_aciklama),'')), 'transfer giriş', v.birim);
end $$;

-- hurdaya ayır
create or replace function public.atl_hurda(
  p_bolum text, p_malzeme text, p_olcu text, p_miktar numeric, p_neden text)
returns numeric
language plpgsql security definer set search_path = public as $$
declare v_kalan numeric;
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  if coalesce(trim(p_neden),'') = '' then raise exception 'Hurda nedeni yazılmalı'; end if;
  if p_miktar is null or p_miktar <= 0 then raise exception 'Miktar 0''dan büyük olmalı'; end if;
  v_kalan := atl_hareket(p_bolum, p_malzeme, p_olcu, -p_miktar, p_neden, 'hurda');
  insert into atolye_hurda (bolum, malzeme, olcu, adet, neden, kullanici)
  values (p_bolum, p_malzeme, coalesce(trim(p_olcu),''), p_miktar, trim(p_neden), _kx_user());
  return v_kalan;
end $$;

-- malzeme adı / ölçü / birim / not düzelt
create or replace function public.atl_duzelt(
  p_id bigint, p_malzeme text, p_olcu text, p_birim text default null, p_notlar text default null)
returns void
language plpgsql security definer set search_path = public as $$
declare v atolye_stok%rowtype; v_eski text; v_yeni text; v_user text := _kx_user();
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  select * into v from atolye_stok where id = p_id for update;
  if not found then raise exception 'Malzeme bulunamadı'; end if;
  p_malzeme := trim(p_malzeme); p_olcu := coalesce(trim(p_olcu), '');
  if coalesce(p_malzeme,'') = '' then raise exception 'Malzeme adı boş olamaz'; end if;
  if exists (select 1 from atolye_stok where bolum = v.bolum and malzeme = p_malzeme and olcu = p_olcu and id <> p_id) then
    raise exception '% bölümünde % zaten var', v.bolum, _atl_ad(p_malzeme, p_olcu);
  end if;
  v_eski := _atl_ad(v.malzeme, v.olcu); v_yeni := _atl_ad(p_malzeme, p_olcu);
  update atolye_stok set malzeme = p_malzeme, olcu = p_olcu, birim = coalesce(nullif(trim(p_birim),''), birim),
         notlar = nullif(trim(p_notlar),''), guncelleyen = v_user, guncelleme = now() where id = p_id;
  if v_eski <> v_yeni then
    update kardex_hareketler set urun = v_yeni where adres = 'ATL:' || v.bolum and urun = v_eski;
    insert into kardex_dosyalar (urun, adres, yol, ad, tur, boyut, yukleyen, zaman)
    select v_yeni, adres, yol, ad, tur, boyut, yukleyen, zaman from kardex_dosyalar where urun = v_eski
    on conflict (urun, yol) do nothing;
    if not exists (select 1 from atolye_stok where _atl_ad(malzeme, olcu) = v_eski)
       and not exists (select 1 from kardex_stok where urun = v_eski) then
      delete from kardex_dosyalar where urun = v_eski;
    end if;
  end if;
  insert into kardex_hareketler (adres, islem, detay, kullanici, urun)
  values ('ATL:' || v.bolum, 'malzeme düzeltildi', case when v_eski <> v_yeni then v_eski || ' → ' || v_yeni end, v_user, v_yeni);
end $$;

-- malzemeyi listeden kaldır (adet 0 ya da sayılmamış olmalı)
create or replace function public.atl_sil(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
declare v atolye_stok%rowtype;
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  select * into v from atolye_stok where id = p_id for update;
  if not found then return; end if;
  if v.adet is not null and v.adet <> 0 then raise exception 'Önce stoğu sıfırlayın (kalan %)', v.adet; end if;
  delete from atolye_stok where id = p_id;
  insert into kardex_hareketler (adres, islem, kullanici, urun) values ('ATL:' || v.bolum, 'malzeme kaldırıldı', _kx_user(), _atl_ad(v.malzeme, v.olcu));
end $$;

revoke all on function public.atl_hareket(text,text,text,numeric,text,text,text) from public, anon;
revoke all on function public.atl_ayarla(text,text,text,numeric,text)          from public, anon;
revoke all on function public.atl_ekle(text,text,text,numeric,text,text)       from public, anon;
revoke all on function public.atl_transfer(text,text,text,text,numeric,text)   from public, anon;
revoke all on function public.atl_hurda(text,text,text,numeric,text)           from public, anon;
revoke all on function public.atl_duzelt(bigint,text,text,text,text)           from public, anon;
revoke all on function public.atl_sil(bigint)                                  from public, anon;
grant execute on function public.atl_hareket(text,text,text,numeric,text,text,text) to authenticated;
grant execute on function public.atl_ayarla(text,text,text,numeric,text)          to authenticated;
grant execute on function public.atl_ekle(text,text,text,numeric,text,text)       to authenticated;
grant execute on function public.atl_transfer(text,text,text,text,numeric,text)   to authenticated;
grant execute on function public.atl_hurda(text,text,text,numeric,text)           to authenticated;
grant execute on function public.atl_duzelt(bigint,text,text,text,text)           to authenticated;
grant execute on function public.atl_sil(bigint)                                  to authenticated;

alter table public.atolye_stok  enable row level security;
alter table public.atolye_hurda enable row level security;
drop policy if exists "atolye_oku" on public.atolye_stok;
drop policy if exists "hurda_oku"  on public.atolye_hurda;
create policy "atolye_oku" on public.atolye_stok  for select to authenticated using (true);
create policy "hurda_oku"  on public.atolye_hurda for select to authenticated using (true);

do $$ begin
  begin alter publication supabase_realtime add table public.atolye_stok;  exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.atolye_hurda; exception when duplicate_object then null; end;
end $$;

-- =====================================================================
-- 10) ÇELİK (palet bazlı plaka / yuvarlak / boru stoğu)
-- =====================================================================
create table if not exists public.celik_palet (
  no          int primary key,
  ad          text not null,
  tur         text not null default 'ÇELİK' check (tur in ('ÇELİK','ALÜMİNYUM','PASLANMAZ')),
  konum       text check (konum is null or konum ~ '^C[0-9]+-[0-9]+-[0-9]{2}$'),  -- ör. C1-2-04; boş = yeri belirsiz
  notlar      text,
  guncelleyen text,
  guncelleme  timestamptz not null default now()
);
create table if not exists public.celik_parca (
  id          bigserial primary key,
  palet       int not null references public.celik_palet(no) on update cascade,
  sekil       text not null check (sekil in ('plaka','yuvarlak','boru')),
  en          numeric, boy numeric, kalinlik numeric,      -- plaka (mm)
  cap         numeric, ic_cap numeric, uzunluk numeric,   -- yuvarlak / boru (mm)
  adet        numeric not null default 0 check (adet >= 0),
  cins        text,
  notlar      text,
  guncelleyen text,
  guncelleme  timestamptz not null default now()
);
create index if not exists celik_parca_palet on public.celik_parca (palet);

create or replace function public._n(x numeric) returns text language sql immutable as
$$ select replace(trim(trailing '.' from trim(trailing '0' from case when x::text like '%.%' then x::text else x::text || '.' end)), '.', ',') $$;
create or replace function public._clk_tanim(p public.celik_parca) returns text language sql immutable as $$
  select case p.sekil
           when 'plaka'    then _n(p.en) || '×' || _n(p.boy) || '×' || _n(p.kalinlik)
           when 'yuvarlak' then 'Ø' || _n(p.cap) || ' × ' || _n(p.uzunluk)
           else 'Ø' || _n(p.cap) || '/' || _n(p.ic_cap) || ' × ' || _n(p.uzunluk) end
         || coalesce(' · ' || nullif(p.cins,''), '') $$;
create or replace function public._clk_log(p public.celik_parca, p_islem text, p_miktar numeric, p_bakiye numeric, p_detay text)
returns void language sql security definer set search_path = public as $$
  insert into kardex_hareketler (adres, islem, detay, kullanici, urun, miktar, bakiye)
  values ('PLT:' || p.palet, p_islem, nullif(trim(p_detay),''), _kx_user(), _clk_tanim(p), p_miktar, p_bakiye) $$;
create or replace function public._clk_dolu(p public.celik_parca) returns boolean language sql immutable as $$
  select case p.sekil when 'plaka' then p.en > 0 and p.boy > 0 and p.kalinlik > 0
                      when 'yuvarlak' then p.cap > 0 and p.uzunluk > 0
                      else p.cap > 0 and p.ic_cap > 0 and p.ic_cap < p.cap and p.uzunluk > 0 end $$;

-- ekle (+) / çıkar (−)
create or replace function public.clk_hareket(p_id bigint, p_miktar numeric, p_aciklama text default null, p_islem text default null)
returns numeric language plpgsql security definer set search_path = public as $$
declare p celik_parca%rowtype; v numeric;
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  if p_miktar is null or p_miktar = 0 then raise exception 'Miktar 0 olamaz'; end if;
  select * into p from celik_parca where id = p_id for update;
  if not found then raise exception 'Parça bulunamadı'; end if;
  v := p.adet + p_miktar;
  if v < 0 then raise exception 'Yetersiz: % için % adet var, % çıkarılamaz', _clk_tanim(p), p.adet, -p_miktar; end if;
  update celik_parca set adet = v, guncelleyen = _kx_user(), guncelleme = now() where id = p_id;
  perform _clk_log(p, coalesce(p_islem, case when p_miktar > 0 then 'giriş' else 'çıkış' end), p_miktar, v, p_aciklama);
  return v;
end $$;

-- sayım
create or replace function public.clk_sayim(p_id bigint, p_adet numeric, p_aciklama text default null)
returns numeric language plpgsql security definer set search_path = public as $$
declare p celik_parca%rowtype;
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  if p_adet is null or p_adet < 0 then raise exception 'Geçersiz adet'; end if;
  select * into p from celik_parca where id = p_id for update;
  if not found then raise exception 'Parça bulunamadı'; end if;
  if p.adet = p_adet then
    update celik_parca set guncelleyen = _kx_user(), guncelleme = now() where id = p_id;
    perform _clk_log(p, 'sayım doğrulandı', 0, p_adet, p_aciklama);
    return p_adet;
  end if;
  return clk_hareket(p_id, p_adet - p.adet, coalesce(p_aciklama,'Sayım'), 'sayım');
end $$;

-- yeni parça (aynı ölçü+cins palette varsa adede eklenir)
create or replace function public.clk_ekle(p_palet int, p jsonb, p_islem text default 'yeni parça', p_aciklama text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare r celik_parca%rowtype; e celik_parca%rowtype; v_adet numeric := coalesce((p->>'adet')::numeric, 1);
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  if not exists (select 1 from celik_palet where no = p_palet) then raise exception 'Palet % bulunamadı', p_palet; end if;
  if v_adet <= 0 then raise exception 'Adet 0''dan büyük olmalı'; end if;
  r.palet := p_palet; r.sekil := coalesce(p->>'sekil','plaka');
  r.en := (p->>'en')::numeric; r.boy := (p->>'boy')::numeric; r.kalinlik := (p->>'kalinlik')::numeric;
  r.cap := (p->>'cap')::numeric; r.ic_cap := (p->>'ic_cap')::numeric; r.uzunluk := (p->>'uzunluk')::numeric;
  r.cins := nullif(upper(trim(p->>'cins')),''); r.notlar := nullif(trim(p->>'notlar'),'');
  if r.sekil = 'plaka' then r.cap := null; r.ic_cap := null; r.uzunluk := null;
  else r.en := null; r.boy := null; r.kalinlik := null; if r.sekil = 'yuvarlak' then r.ic_cap := null; end if; end if;
  if not _clk_dolu(r) then raise exception 'Ölçüler eksik ya da hatalı'; end if;
  select * into e from celik_parca where palet = p_palet and sekil = r.sekil
     and en is not distinct from r.en and boy is not distinct from r.boy and kalinlik is not distinct from r.kalinlik
     and cap is not distinct from r.cap and ic_cap is not distinct from r.ic_cap and uzunluk is not distinct from r.uzunluk
     and coalesce(cins,'') = coalesce(r.cins,'') limit 1;
  if found then
    perform clk_hareket(e.id, v_adet, p_aciklama, case when p_islem = 'yeni parça' then 'giriş' else p_islem end);
    return e.id;
  end if;
  insert into celik_parca (palet, sekil, en, boy, kalinlik, cap, ic_cap, uzunluk, adet, cins, notlar, guncelleyen)
  values (r.palet, r.sekil, r.en, r.boy, r.kalinlik, r.cap, r.ic_cap, r.uzunluk, v_adet, r.cins, r.notlar, _kx_user())
  returning * into r;
  perform _clk_log(r, p_islem, v_adet, v_adet, p_aciklama);
  return r.id;
end $$;

-- kesim: 1 adet kullanılır, isteğe bağlı artan parça aynı palete eklenir
create or replace function public.clk_kes(p_id bigint, p_artan jsonb default null, p_aciklama text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare p celik_parca%rowtype; v_yeni bigint;
begin
  select * into p from celik_parca where id = p_id;
  if not found then raise exception 'Parça bulunamadı'; end if;
  perform clk_hareket(p_id, -1, p_aciklama, 'kesim');
  if p_artan is not null then
    v_yeni := clk_ekle(p.palet, jsonb_build_object('cins', p.cins) || p_artan || jsonb_build_object('adet', 1), 'artan parça',
                       concat_ws(' · ', 'kesilen: ' || _clk_tanim(p), nullif(trim(p_aciklama),'')));
  end if;
  return v_yeni;
end $$;

-- düzelt (ölçü / cins / not / palet)
create or replace function public.clk_duzelt(p_id bigint, p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare o celik_parca%rowtype; r celik_parca%rowtype; v_eski text;
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  select * into o from celik_parca where id = p_id for update;
  if not found then raise exception 'Parça bulunamadı'; end if;
  r := o; v_eski := _clk_tanim(o);
  r.sekil := coalesce(p->>'sekil', o.sekil);
  r.en := (p->>'en')::numeric; r.boy := (p->>'boy')::numeric; r.kalinlik := (p->>'kalinlik')::numeric;
  r.cap := (p->>'cap')::numeric; r.ic_cap := (p->>'ic_cap')::numeric; r.uzunluk := (p->>'uzunluk')::numeric;
  r.cins := nullif(upper(trim(p->>'cins')),''); r.notlar := nullif(trim(p->>'notlar'),'');
  r.palet := coalesce((p->>'palet')::int, o.palet);
  if r.sekil = 'plaka' then r.cap := null; r.ic_cap := null; r.uzunluk := null;
  else r.en := null; r.boy := null; r.kalinlik := null; if r.sekil = 'yuvarlak' then r.ic_cap := null; end if; end if;
  if not _clk_dolu(r) then raise exception 'Ölçüler eksik ya da hatalı'; end if;
  update celik_parca set sekil = r.sekil, en = r.en, boy = r.boy, kalinlik = r.kalinlik, cap = r.cap, ic_cap = r.ic_cap,
         uzunluk = r.uzunluk, cins = r.cins, notlar = r.notlar, palet = r.palet, guncelleyen = _kx_user(), guncelleme = now()
   where id = p_id;
  if _clk_tanim(r) <> v_eski then
    update kardex_hareketler set urun = _clk_tanim(r) where adres = 'PLT:' || o.palet and urun = v_eski;
  end if;
  perform _clk_log(r, case when r.palet <> o.palet then 'palet değişti' else 'parça düzeltildi' end, null, null,
                   concat_ws(' · ', case when _clk_tanim(r) <> v_eski then v_eski || ' → ' || _clk_tanim(r) end,
                                    case when r.palet <> o.palet then 'Palet ' || o.palet || ' → ' || r.palet end));
end $$;

create or replace function public.clk_sil(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
declare p celik_parca%rowtype;
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  select * into p from celik_parca where id = p_id for update;
  if not found then return; end if;
  if p.adet <> 0 then raise exception 'Önce adedi sıfırlayın (kalan %)', p.adet; end if;
  delete from celik_parca where id = p_id;
  perform _clk_log(p, 'parça kaldırıldı', null, null, null);
end $$;

-- palet ekle / düzenle / yerini değiştir
create or replace function public.clk_palet(p_no int, p_ad text, p_tur text default 'ÇELİK', p_konum text default null, p_notlar text default null)
returns int language plpgsql security definer set search_path = public as $$
declare o celik_palet%rowtype; v_no int := p_no;
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  p_konum := nullif(upper(trim(p_konum)),'');
  if v_no is null then select coalesce(max(no),0) + 1 into v_no from celik_palet; end if;
  select * into o from celik_palet where no = v_no for update;
  if not found then
    insert into celik_palet (no, ad, tur, konum, notlar, guncelleyen)
    values (v_no, coalesce(nullif(trim(p_ad),''), v_no || '. PALET'), coalesce(p_tur,'ÇELİK'), p_konum, nullif(trim(p_notlar),''), _kx_user());
    insert into kardex_hareketler (adres, islem, detay, kullanici) values ('PLT:' || v_no, 'yeni palet', p_konum, _kx_user());
  else
    update celik_palet set ad = coalesce(nullif(trim(p_ad),''), ad), tur = coalesce(p_tur, tur), konum = p_konum,
           notlar = nullif(trim(p_notlar),''), guncelleyen = _kx_user(), guncelleme = now() where no = v_no;
    if o.konum is distinct from p_konum then
      insert into kardex_hareketler (adres, islem, detay, kullanici)
      values ('PLT:' || v_no, 'palet yeri', coalesce(o.konum,'belirsiz') || ' → ' || coalesce(p_konum,'belirsiz'), _kx_user());
    end if;
  end if;
  return v_no;
end $$;

revoke all on function public._clk_log(public.celik_parca,text,numeric,numeric,text) from public, anon, authenticated;
revoke all on function public.clk_hareket(bigint,numeric,text,text) from public, anon;
revoke all on function public.clk_sayim(bigint,numeric,text)        from public, anon;
revoke all on function public.clk_ekle(int,jsonb,text,text)          from public, anon;
revoke all on function public.clk_kes(bigint,jsonb,text)             from public, anon;
revoke all on function public.clk_duzelt(bigint,jsonb)               from public, anon;
revoke all on function public.clk_sil(bigint)                        from public, anon;
revoke all on function public.clk_palet(int,text,text,text,text)     from public, anon;
grant execute on function public.clk_hareket(bigint,numeric,text,text) to authenticated;
grant execute on function public.clk_sayim(bigint,numeric,text)        to authenticated;
grant execute on function public.clk_ekle(int,jsonb,text,text)          to authenticated;
grant execute on function public.clk_kes(bigint,jsonb,text)             to authenticated;
grant execute on function public.clk_duzelt(bigint,jsonb)               to authenticated;
grant execute on function public.clk_sil(bigint)                        to authenticated;
grant execute on function public.clk_palet(int,text,text,text,text)     to authenticated;

alter table public.celik_palet enable row level security;
alter table public.celik_parca enable row level security;
drop policy if exists "palet_oku" on public.celik_palet;
drop policy if exists "parca_oku" on public.celik_parca;
create policy "palet_oku" on public.celik_palet for select to authenticated using (true);
create policy "parca_oku" on public.celik_parca for select to authenticated using (true);

do $$ begin
  begin alter publication supabase_realtime add table public.celik_palet; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.celik_parca; exception when duplicate_object then null; end;
end $$;

-- =====================================================================
-- 11) KALIPLAR (raf yeri, makinede / bakımda durumu, ürünler, rota)
-- =====================================================================
create table if not exists public.kalip (
  id           bigserial primary key,
  kod          text,                        -- kalıp kodu (KPMT-…, K@…)
  ad           text not null,
  goz_sayisi   int,
  en           numeric, boy numeric, derinlik numeric,
  agirlik      numeric,
  yolluk       text, yapim_yeri text, yapim_yili text,
  aktif        boolean not null default true,
  aciklama     text,
  maca_konumu  text,
  dokme        text, robot text, reduktor text,
  ana_grup     text,
  rota         text[] not null default '{}',  -- çalışabildiği enjeksiyon makineleri
  konum        text check (konum is null or konum ~ '^[A-Z][0-9]{1,2}-[0-9]$' or konum in ('RAF ZEMİN','ÜRETİM ZEMİN')),
  durum        text not null default 'rafta' check (durum in ('rafta','makinede','bakımda','dışarıda')),
  makine       text,
  kontrol      text,                          -- dolu ise sayımda kontrol edilecek (neden)
  guncelleyen  text,
  guncelleme   timestamptz not null default now()
);
create index if not exists kalip_konum on public.kalip (konum);
create index if not exists kalip_kod on public.kalip (kod);
create table if not exists public.kalip_urun (
  id          bigserial primary key,
  kalip_id    bigint not null references public.kalip(id) on delete cascade,
  urun_kodu   text, urun_adi text, versiyon_kod text, versiyon_ad text
);
create index if not exists kalip_urun_kalip on public.kalip_urun (kalip_id);

create or replace function public._klp_ad(k public.kalip) returns text language sql immutable as
$$ select coalesce(k.kod || ' · ', '') || k.ad $$;
create or replace function public._klp_yer(k public.kalip) returns text language sql immutable as
$$ select case k.durum when 'rafta' then coalesce(k.konum,'yeri belirsiz') when 'makinede' then coalesce(k.makine,'makine') else k.durum end $$;
create or replace function public._klp_log(k public.kalip, p_islem text, p_detay text) returns void
language sql security definer set search_path = public as $$
  insert into kardex_hareketler (adres, islem, detay, kullanici, urun)
  values ('KLP:' || k.id, p_islem, nullif(trim(p_detay),''), _kx_user(), _klp_ad(k)) $$;
create or replace function public._klp_konum(p text) returns text language plpgsql immutable as $$
begin
  p := nullif(upper(trim(p)),'');
  if p is null then return null; end if;
  if p !~ '^[A-Z][0-9]{1,2}-[0-9]$' and p not in ('RAF ZEMİN','ÜRETİM ZEMİN') then raise exception 'Geçersiz raf yeri: % (örn. B11-2, RAF ZEMİN)', p; end if;
  return p;
end $$;

-- rafa koy / yer değiştir
create or replace function public.klp_rafa(p_id bigint, p_konum text, p_aciklama text default null) returns void
language plpgsql security definer set search_path = public as $$
declare k kalip%rowtype; v text := _klp_konum(p_konum); v_eski text;
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  if v is null then raise exception 'Raf yeri seçin'; end if;
  select * into k from kalip where id = p_id for update; if not found then raise exception 'Kalıp bulunamadı'; end if;
  v_eski := _klp_yer(k);
  update kalip set konum = v, durum = 'rafta', makine = null, guncelleyen = _kx_user(), guncelleme = now() where id = p_id;
  perform _klp_log(k, case when k.durum = 'rafta' then 'yer değişti' else 'rafa kondu' end, concat_ws(' · ', v_eski || ' → ' || v, p_aciklama));
end $$;

-- makineye tak
create or replace function public.klp_makine(p_id bigint, p_makine text, p_aciklama text default null) returns void
language plpgsql security definer set search_path = public as $$
declare k kalip%rowtype; v text := nullif(upper(trim(p_makine)),'');
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  if v is null then raise exception 'Makine seçin'; end if;
  select * into k from kalip where id = p_id for update; if not found then raise exception 'Kalıp bulunamadı'; end if;
  update kalip set durum = 'makinede', makine = v, guncelleyen = _kx_user(), guncelleme = now() where id = p_id;
  perform _klp_log(k, 'makineye takıldı', concat_ws(' · ', _klp_yer(k) || ' → ' || v, p_aciklama));
end $$;

-- bakıma / dışarıya
create or replace function public.klp_durum(p_id bigint, p_durum text, p_aciklama text default null) returns void
language plpgsql security definer set search_path = public as $$
declare k kalip%rowtype;
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  if p_durum not in ('bakımda','dışarıda') then raise exception 'Geçersiz durum'; end if;
  select * into k from kalip where id = p_id for update; if not found then raise exception 'Kalıp bulunamadı'; end if;
  update kalip set durum = p_durum, makine = null, guncelleyen = _kx_user(), guncelleme = now() where id = p_id;
  perform _klp_log(k, case p_durum when 'bakımda' then 'bakıma gönderildi' else 'dışarı çıktı' end, concat_ws(' · ', _klp_yer(k) || ' → ' || p_durum, p_aciklama));
end $$;

-- sayım: kalıbı yerinde gördüm (gerekirse yerini düzelt)
create or replace function public.klp_sayim(p_id bigint, p_konum text, p_aciklama text default null) returns void
language plpgsql security definer set search_path = public as $$
declare k kalip%rowtype; v text := _klp_konum(p_konum);
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  if v is null then raise exception 'Raf yeri seçin'; end if;
  select * into k from kalip where id = p_id for update; if not found then raise exception 'Kalıp bulunamadı'; end if;
  update kalip set konum = v, durum = 'rafta', makine = null, kontrol = null, guncelleyen = _kx_user(), guncelleme = now() where id = p_id;
  perform _klp_log(k, case when k.durum = 'rafta' and k.konum is not distinct from v then 'sayım doğrulandı' else 'sayım · yer düzeltildi' end,
                   concat_ws(' · ', case when not (k.durum = 'rafta' and k.konum is not distinct from v) then _klp_yer(k) || ' → ' || v end, p_aciklama));
end $$;

-- düzelt / yeni kalıp
create or replace function public.klp_kaydet(p_id bigint, p jsonb) returns bigint
language plpgsql security definer set search_path = public as $$
declare k kalip%rowtype; v_id bigint := p_id; v_ad text := nullif(trim(p->>'ad'),'');
begin
  if auth.uid() is null then raise exception 'Giriş yapmanız gerekiyor'; end if;
  if v_ad is null then raise exception 'Kalıp adı gerekli'; end if;
  if v_id is null then
    insert into kalip (kod, ad, konum, guncelleyen) values (nullif(upper(trim(p->>'kod')),''), upper(v_ad), _klp_konum(p->>'konum'), _kx_user()) returning id into v_id;
    select * into k from kalip where id = v_id;
    perform _klp_log(k, 'yeni kalıp', k.konum);
  end if;
  select * into k from kalip where id = v_id for update; if not found then raise exception 'Kalıp bulunamadı'; end if;
  update kalip set kod = nullif(upper(trim(p->>'kod')),''), ad = upper(v_ad),
         goz_sayisi = nullif(p->>'goz_sayisi','')::int, agirlik = nullif(p->>'agirlik','')::numeric,
         en = nullif(p->>'en','')::numeric, boy = nullif(p->>'boy','')::numeric, derinlik = nullif(p->>'derinlik','')::numeric,
         aktif = coalesce((p->>'aktif')::boolean, aktif), aciklama = nullif(trim(p->>'aciklama'),''),
         maca_konumu = nullif(upper(trim(p->>'maca_konumu')),''), yapim_yeri = nullif(upper(trim(p->>'yapim_yeri')),''),
         yapim_yili = nullif(trim(p->>'yapim_yili'),''),
         rota = coalesce(array(select upper(trim(x)) from jsonb_array_elements_text(coalesce(p->'rota','[]'::jsonb)) x where trim(x) <> ''), '{}'),
         guncelleyen = _kx_user(), guncelleme = now()
   where id = v_id;
  if p_id is not null then
    update kardex_hareketler set urun = (select _klp_ad(x) from kalip x where x.id = v_id) where adres = 'KLP:' || v_id;
    select * into k from kalip where id = v_id; perform _klp_log(k, 'kalıp bilgisi düzeltildi', null);
  end if;
  return v_id;
end $$;

revoke all on function public._klp_log(public.kalip,text,text) from public, anon, authenticated;
revoke all on function public.klp_rafa(bigint,text,text)   from public, anon;
revoke all on function public.klp_makine(bigint,text,text) from public, anon;
revoke all on function public.klp_durum(bigint,text,text)  from public, anon;
revoke all on function public.klp_sayim(bigint,text,text)  from public, anon;
revoke all on function public.klp_kaydet(bigint,jsonb)     from public, anon;
grant execute on function public.klp_rafa(bigint,text,text)   to authenticated;
grant execute on function public.klp_makine(bigint,text,text) to authenticated;
grant execute on function public.klp_durum(bigint,text,text)  to authenticated;
grant execute on function public.klp_sayim(bigint,text,text)  to authenticated;
grant execute on function public.klp_kaydet(bigint,jsonb)     to authenticated;

alter table public.kalip      enable row level security;
alter table public.kalip_urun enable row level security;
drop policy if exists "kalip_oku" on public.kalip;
drop policy if exists "kurun_oku" on public.kalip_urun;
create policy "kalip_oku" on public.kalip      for select to authenticated using (true);
create policy "kurun_oku" on public.kalip_urun for select to authenticated using (true);

do $$ begin
  begin alter publication supabase_realtime add table public.kalip; exception when duplicate_object then null; end;
end $$;
