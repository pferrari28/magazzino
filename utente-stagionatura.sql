-- Utente «Stagionatura» per il magazzino + registro movimenti.
-- Da eseguire in Supabase → SQL Editor. Non cancella né modifica nessun dato.
-- Paolo (amministratore): paolo.ferrari@trentingroup.it o admin@lotti.local
-- Stagionatura: stagionatura@lotti.local (stessa password del registro lotti)

create or replace function public.mag_ruolo() returns text language sql stable set search_path='' as $$
  select case lower(coalesce(auth.jwt()->>'email',''))
    when 'paolo.ferrari@trentingroup.it' then 'admin'
    when 'admin@lotti.local' then 'admin'
    when 'stagionatura@lotti.local' then 'stag' end
$$;

create table if not exists public.mag_movimenti(
  id bigint generated always as identity primary key,
  il timestamptz not null default now(),
  operatore text not null, utente text not null, tipo text not null,
  riga_id text, scalera text, matricola text, mese text, forme numeric not null, tipologia text, note text);

-- Permessi: scrive direttamente solo Paolo; Stagionatura legge l'inventario e carica/scarica con le funzioni qui sotto.
do $$
declare t text; p record;
begin
  foreach t in array array['inventario','inventari','altri_formaggi','bilancio_massa','bilancio_massa_archivio','bilancio_massa_quantita','media_peso_prodotti','mag_movimenti'] loop
    execute format('alter table public.%I enable row level security', t);
    for p in select policyname from pg_policies where schemaname='public' and tablename=t loop
      execute format('drop policy %I on public.%I', p.policyname, t);
    end loop;
    if t <> 'mag_movimenti' then
      execute format('create policy %I on public.%I for all to authenticated using (public.mag_ruolo()=''admin'') with check (public.mag_ruolo()=''admin'')', t||'_admin', t);
    end if;
  end loop;
end $$;
create policy inventario_lettura on public.inventario for select to authenticated using (public.mag_ruolo() is not null);
create policy mag_movimenti_lettura on public.mag_movimenti for select to authenticated using (public.mag_ruolo()='admin');

create or replace function public.mag_operatore(p_sigla text) returns text language plpgsql stable set search_path='' as $$
begin
  if public.mag_ruolo()='admin' then return 'Paolo'; end if;
  if public.mag_ruolo() is null then raise exception 'Utente non abilitato'; end if;
  if btrim(coalesce(p_sigla,''))='' then raise exception 'Sigla operatore mancante'; end if;
  return upper(btrim(p_sigla));
end $$;

create or replace function public.mag_carico(p_scalera text, p_matricola text, p_mese text, p_forme numeric, p_tipologia text, p_note text, p_sigla text)
returns text language plpgsql security definer set search_path='' as $$
declare op text := public.mag_operatore(p_sigla); nuovo text;
begin
  if p_forme is null or p_forme<=0 then raise exception 'Quantità non valida'; end if;
  if public.mag_ruolo()='stag' and upper(btrim(coalesce(p_tipologia,'')))='PEGNO' then raise exception 'Il pegno è gestito solo da Paolo'; end if;
  insert into public.inventario(scalera,matricola,mese,forme,tipologia,note)
    values(p_scalera,p_matricola,p_mese,p_forme,coalesce(p_tipologia,''),coalesce(p_note,'')) returning id into nuovo;
  insert into public.mag_movimenti(operatore,utente,tipo,riga_id,scalera,matricola,mese,forme,tipologia,note)
    values(op,auth.jwt()->>'email','Carico',nuovo,p_scalera,p_matricola,p_mese,p_forme,p_tipologia,p_note);
  return nuovo;
end $$;

create or replace function public.mag_scarico(p_id text, p_qty numeric, p_viste numeric, p_sigla text)
returns numeric language plpgsql security definer set search_path='' as $$
declare op text := public.mag_operatore(p_sigla); r public.inventario%rowtype;
begin
  select * into r from public.inventario where id=p_id for update;
  if not found or r.forme<>p_viste then raise exception 'RIGA_CAMBIATA'; end if;
  if public.mag_ruolo()='stag' and upper(btrim(r.tipologia))='PEGNO' then raise exception 'Il pegno è gestito solo da Paolo'; end if;
  if p_qty is null or p_qty<=0 or p_qty>r.forme then raise exception 'Quantità non valida'; end if;
  if p_qty=r.forme then delete from public.inventario where id=p_id;
  else update public.inventario set forme=forme-p_qty where id=p_id; end if;
  insert into public.mag_movimenti(operatore,utente,tipo,riga_id,scalera,matricola,mese,forme,tipologia,note)
    values(op,auth.jwt()->>'email','Scarico',p_id,r.scalera,r.matricola,r.mese,p_qty,r.tipologia,r.note);
  return r.forme-p_qty;
end $$;

-- Archivio matricole (lavorazioni, codici e lavaggi Reggiano e Padano, bilanci)
create or replace function public.mag_matricole() returns setof text language sql stable security definer set search_path='' as $$
  select distinct upper(regexp_replace(m,'\s','','g')) from (
    select matricola m from public.lav_matricole
    union all select matricola from public.dp_codici
    union all select x #>> '{}' from public.dp_lavaggi l, lateral jsonb_path_query(l.dati,'$.**.matr') x
    union all select matricola from public.bilancio_massa
    union all select matricola from public.inventario
  ) t where public.mag_ruolo() is not null and coalesce(m,'')<>''
$$;

revoke all on function public.mag_carico(text,text,text,numeric,text,text,text), public.mag_scarico(text,numeric,numeric,text), public.mag_matricole() from public, anon;
grant execute on function public.mag_carico(text,text,text,numeric,text,text,text), public.mag_scarico(text,numeric,numeric,text), public.mag_matricole() to authenticated;
revoke all on public.mag_movimenti from anon;
grant select on public.mag_movimenti to authenticated;
