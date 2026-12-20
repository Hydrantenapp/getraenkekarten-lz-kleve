-- Getränkekarten LZ Kleve: Namen nicht ins Löschprotokoll übernehmen
-- In den SQL Editor einfügen und Run drücken.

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
