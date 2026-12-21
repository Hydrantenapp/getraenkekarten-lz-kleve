-- ============================================================
-- Getränkekarten LZ Kleve – gesammeltes Update
-- Komplett in den SQL Editor einfügen und "Run" drücken. Kann mehrfach ausgeführt werden.
-- Enthält: Namen nicht ins Löschprotokoll, Getränkeliste mit eigenen Preisen und QR-Codes, mehrere Getränke auf einmal, Preisliste Essen, anonyme Statistik
-- ============================================================

-- ---------- 1. Löschprotokoll ohne Namen ----------
create or replace function public.protokoll_loeschung() returns trigger
language plpgsql security definer set search_path = public as $$
declare d jsonb := to_jsonb(old); v_bereich text;
begin
  v_bereich := case tg_table_name
    when 'buchungen' then case d->>'typ' when 'auf' then 'Aufladung' else 'Abbuchung' end
    when 'kasse' then 'Kassenbuch'
    when 'karten' then 'Karte'
    when 'admins' then 'Admin'
    else tg_table_name end;
  if tg_table_name = 'karten' then
    d := d - 'token' - 'name_enc' - 'name';   -- Namen nicht ins Protokoll übernehmen
  end if;
  insert into public.protokoll(admin, aktion, bereich, karte, betrag, grund, details)
  values (auth.jwt() ->> 'email', 'gelöscht', v_bereich,
          coalesce(d->>'karte', d->>'code'),
          nullif(d->>'betrag','')::int,
          nullif(current_setting('app.grund', true), ''),
          d);
  return old;
end $$;

-- ---------- 2. Getränke ----------
-- ---------- Preislisten (Getränke und Essen) mit eigenem Preis und eigenem QR-Code ----------
create table if not exists public.getraenke (
  id uuid primary key default gen_random_uuid(),
  kurz text not null unique default upper(substr(encode(gen_random_bytes(4), 'hex'), 1, 6)),   -- steht im QR-Code
  name text not null,
  preis int not null check (preis > 0),   -- Cent
  aktiv boolean not null default true,
  sort int not null default 0,
  art text not null default 'getraenk',
  created_at timestamptz not null default now()
);
alter table public.getraenke add column if not exists art text not null default 'getraenk';

-- Statistik: nur Monatssummen pro Getränk, ohne Bezug zu Karte oder Person
create table if not exists public.getraenke_zaehler (
  getraenk uuid not null references public.getraenke(id) on delete cascade,
  monat date not null,
  anzahl int not null default 0,
  primary key (getraenk, monat)
);

alter table public.getraenke enable row level security;
alter table public.getraenke_zaehler enable row level security;
drop policy if exists admin_all on public.getraenke;
create policy admin_all on public.getraenke for all to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists admin_lesen on public.getraenke_zaehler;
create policy admin_lesen on public.getraenke_zaehler for select to authenticated using (public.is_admin());
revoke all on public.getraenke, public.getraenke_zaehler from anon, authenticated;
grant select, insert, update, delete on public.getraenke to authenticated;
grant select on public.getraenke_zaehler to authenticated;

create or replace function public.getraenk_zaehlen(p_id uuid, p_n int) returns void
language sql security definer set search_path = public as $$
  insert into public.getraenke_zaehler(getraenk, monat, anzahl)
  values (p_id, date_trunc('month', now() at time zone 'Europe/Berlin')::date, greatest(p_n, 0))
  on conflict (getraenk, monat) do update set anzahl = greatest(0, public.getraenke_zaehler.anzahl + p_n);
$$;
revoke execute on function public.getraenk_zaehlen(uuid, int) from public, anon, authenticated;

-- Admin nimmt eine eigene Abbuchung sofort zurück: Zähler wieder abziehen
create or replace function public.getraenk_zuruecknehmen(p_getraenk text, p_anzahl int) returns void
language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if not public.is_admin() then raise exception 'Keine Berechtigung'; end if;
  select id into v_id from public.getraenke where kurz = upper(p_getraenk);
  if v_id is not null then perform public.getraenk_zaehlen(v_id, -greatest(1, least(coalesce(p_anzahl,1), 10))); end if;
end $$;

-- Abbuchen an der Kasse (optional mit Getränk oder mehreren Getränken auf einmal)
drop function if exists public.abbuchen(text, int);
drop function if exists public.abbuchen(text, int, text);
create or replace function public.abbuchen(p_code text, p_anzahl int default 1, p_getraenk text default null, p_posten jsonb default null) returns json
language plpgsql security definer set search_path = public as $$
declare
  k public.karten; g public.getraenke; x jsonb;
  v_anz int := greatest(1, least(coalesce(p_anzahl, 1), 10));
  v_std int; v_n int; v_bal int; v_betrag int := 0; v_id uuid; v_label text := null;
  v_ids uuid[] := '{}'; v_ns int[] := '{}';
begin
  if not public.is_admin() then raise exception 'Keine Berechtigung'; end if;
  select * into k from public.karten where code = upper(p_code) for update;
  if not found then return json_build_object('ok', false, 'fehler', 'nicht_gefunden'); end if;
  if not k.aktiv then return json_build_object('ok', false, 'fehler', 'deaktiviert', 'name', k.name); end if;
  if not k.freigegeben then return json_build_object('ok', false, 'fehler', 'nicht_freigegeben', 'name', k.name, 'wahl', k.wahl); end if;
  select preis into v_std from public.config where id = 1;
  if p_posten is null then   -- ein Getränk (wie bisher)
    p_posten := jsonb_build_array(jsonb_build_object('k', p_getraenk, 'n', v_anz));
  end if;
  if jsonb_typeof(p_posten) <> 'array' or jsonb_array_length(p_posten) = 0 then return json_build_object('ok', false, 'fehler', 'leer'); end if;
  v_anz := 0;
  for x in select * from jsonb_array_elements(p_posten) loop
    v_n := greatest(1, least(coalesce((x->>'n')::int, 1), 10));
    if coalesce(x->>'k', '') = '' then
      v_betrag := v_betrag + v_std * v_n;
      v_label := concat_ws(', ', v_label, v_n || '× Getränk');
    else
      select * into g from public.getraenke where kurz = upper(x->>'k') and aktiv;
      if not found then return json_build_object('ok', false, 'fehler', 'getraenk'); end if;
      v_betrag := v_betrag + g.preis * v_n;
      v_ids := v_ids || g.id; v_ns := v_ns || v_n;
      v_label := concat_ws(', ', v_label, v_n || '× ' || g.name);
    end if;
    v_anz := v_anz + v_n;
  end loop;
  if v_anz > 30 then return json_build_object('ok', false, 'fehler', 'zu_viele'); end if;
  select coalesce(sum(case when typ = 'auf' then betrag else -betrag end), 0) into v_bal from public.buchungen where karte = k.code;
  if v_bal < v_betrag then
    return json_build_object('ok', false, 'fehler', 'guthaben', 'name', k.name, 'guthaben', v_bal, 'betrag', v_betrag);
  end if;
  insert into public.buchungen(karte, typ, betrag, anzahl) values (k.code, 'ab', v_betrag, v_anz) returning id into v_id;   -- nur Summe, ohne Getränke!
  for i in 1 .. coalesce(array_length(v_ids, 1), 0) loop perform public.getraenk_zaehlen(v_ids[i], v_ns[i]); end loop;
  if jsonb_array_length(p_posten) = 1 and v_anz = 1 and position('×' in v_label) > 0 then v_label := split_part(v_label, '× ', 2); end if;
  if v_label = 'Getränk' or v_label = v_anz || '× Getränk' then v_label := null; end if;
  return json_build_object('ok', true, 'id', v_id, 'code', k.code, 'name', k.name, 'getraenk', v_label,
                           'betrag', v_betrag, 'anzahl', v_anz, 'guthaben', v_bal - v_betrag);
end $$;

-- Selbstbedienung am Getränkestand (optional mit Getränk)
drop function if exists public.selbst_abbuchen(text, text, int, boolean);
create or replace function public.selbst_abbuchen(p_code text, p_token text, p_anzahl int default 1, p_bewusst boolean default false, p_getraenk text default null) returns json
language plpgsql security definer set search_path = public as $$
declare
  k public.karten; g public.getraenke;
  v_anz int := greatest(1, least(coalesce(p_anzahl, 1), 5));
  v_preis int; v_an boolean; v_bal int; v_betrag int; v_id uuid;
begin
  select preis, selbstbedienung into v_preis, v_an from public.config where id = 1;
  if not v_an then return json_build_object('ok', false, 'fehler', 'aus'); end if;
  select * into k from public.karten where code = upper(p_code) and token = p_token for update;
  if not found then return json_build_object('ok', false, 'fehler', 'nicht_gefunden'); end if;
  if not k.aktiv then return json_build_object('ok', false, 'fehler', 'deaktiviert'); end if;
  if not k.freigegeben then return json_build_object('ok', false, 'fehler', 'nicht_freigegeben'); end if;
  if p_getraenk is not null then
    select * into g from public.getraenke where kurz = upper(p_getraenk) and aktiv;
    if not found then return json_build_object('ok', false, 'fehler', 'getraenk'); end if;
    v_preis := g.preis;
  end if;
  if not coalesce(p_bewusst, false) and exists (select 1 from public.buchungen where karte = k.code and von = 'Selbstbedienung'
             and created_at > now() - interval '15 seconds') then
    return json_build_object('ok', false, 'fehler', 'zu_schnell');
  end if;
  v_betrag := v_preis * v_anz;
  select coalesce(sum(case when typ = 'auf' then betrag else -betrag end), 0) into v_bal from public.buchungen where karte = k.code;
  if v_bal < v_betrag then
    return json_build_object('ok', false, 'fehler', 'guthaben', 'guthaben', v_bal, 'betrag', v_betrag);
  end if;
  insert into public.buchungen(karte, typ, betrag, anzahl, von)
    values (k.code, 'ab', v_betrag, v_anz, 'Selbstbedienung') returning id into v_id;   -- ohne Getränk!
  if g.id is not null then perform public.getraenk_zaehlen(g.id, v_anz); end if;
  return json_build_object('ok', true, 'id', v_id, 'name', k.name, 'getraenk', g.name, 'betrag', v_betrag, 'anzahl', v_anz, 'guthaben', v_bal - v_betrag);
end $$;

-- Karte anzeigen: zusätzlich die Preisliste
create or replace function public.karte_anzeigen(p_code text, p_token text) returns json
language sql stable security definer set search_path = public as $$
  select json_build_object(
    'code', k.code, 'name', k.name, 'aktiv', k.aktiv, 'wert', k.wert,
    'freigegeben', k.freigegeben, 'wahl', k.wahl, 'wahl_am', k.wahl_am, 'einwilligung', k.einwilligung,
    'guthaben', coalesce((select sum(case when b.typ = 'auf' then b.betrag else -b.betrag end)
                          from public.buchungen b where b.karte = k.code), 0),
    'preis', c.preis, 'einheit', c.einheit, 'selbstbedienung', c.selbstbedienung,
    'logo', c.logo, 'farbe', c.farbe, 'akzent', c.akzent,
    'getraenke', coalesce((select json_agg(json_build_object('name', g.name, 'preis', g.preis, 'art', g.art) order by g.sort, g.name)
                           from public.getraenke g where g.aktiv), '[]'::json),
    'verlauf', coalesce((select json_agg(x) from (
        select typ, betrag, anzahl, created_at, (von = 'Selbstbedienung') as selbst from public.buchungen b
        where b.karte = k.code order by created_at desc limit 20) x), '[]'::json)
  )
  from public.karten k cross join public.config c
  where c.id = 1 and k.code = upper(p_code) and k.token = p_token;
$$;

revoke execute on function public.abbuchen(text, int, text, jsonb), public.selbst_abbuchen(text, text, int, boolean, text),
  public.getraenk_zuruecknehmen(text, int), public.karte_anzeigen(text, text) from public, anon;
grant execute on function public.selbst_abbuchen(text, text, int, boolean, text), public.karte_anzeigen(text, text) to anon, authenticated;
grant execute on function public.abbuchen(text, int, text, jsonb), public.getraenk_zuruecknehmen(text, int) to authenticated;

notify pgrst, 'reload schema';
select 'Update fertig' as status;
