-- Tender Engine hand-off: approved tenders arrive in Quotes as pending quotes.
-- Called only by the edge function receive-tender-quote (service role), never by app users.
-- Atomic: either the whole quote (head + lines + attachment) is written, or nothing is.

alter table public.quotes
  add column if not exists source_tender_ref text,
  add column if not exists source_tender_url text,
  add column if not exists source_tender_run integer;
comment on column public.quotes.source_tender_ref is 'Tender Engine reference this quote was transferred from (null = created in the dashboard)';

create or replace function public.receive_tender_quote(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  q       quotes%rowtype;
  v_id    uuid := nullif(p->>'quote_id', '')::uuid;
  v_user  uuid;
  v_rev   integer;
  v_total numeric;
  v_exp   numeric := (p->>'expected_total')::numeric;
  l       jsonb;
  i       integer := 0;
begin
  if p->>'client_id' is null then raise exception 'Choose the dashboard client on the tender before transferring'; end if;
  if not exists (select 1 from clients where id = (p->>'client_id')::uuid) then raise exception 'Client not found in the dashboard'; end if;
  if jsonb_array_length(coalesce(p->'lines', '[]')) = 0 then raise exception 'No lines to transfer'; end if;

  select id into v_user from profiles where lower(email) = lower(p->>'sent_by') limit 1;

  if v_id is not null then
    select * into q from quotes where id = v_id for update;
    if not found then raise exception 'The dashboard quote for this tender no longer exists'; end if;
    if q.job_id is not null then raise exception 'Quote % is already a job; it cannot be changed from the tender', q.quote_ref; end if;
    if q.status in ('accepted', 'rejected', 'lead') then
      raise exception 'Quote % is %; it cannot be changed from the tender', q.quote_ref, q.status;
    end if;
    if q.client_id <> (p->>'client_id')::uuid then raise exception 'The tender client differs from quote %', q.quote_ref; end if;

    if q.status in ('issued', 'expired') then
      -- same as revise_quote(): keep the issued version, open a new revision
      insert into quote_versions (quote_id, revision, snapshot, saved_by)
      values (q.id, q.revision, jsonb_build_object('quote', to_jsonb(q),
              'lines', coalesce((select jsonb_agg(to_jsonb(x) order by x.sort_order) from quote_lines x where x.quote_id = q.id), '[]'::jsonb)), v_user);
      update quotes set revision = q.revision + 1, status = 'pending', issued_at = null, issued_by = null, pdf_path = null,
             client_po_ref = null, acceptance_method = null, accepted_by_name = null, accepted_on = null, acceptance_note = null,
             accepted_at = null, accepted_recorded_by = null, rejected_reason = null, lost_reason = null, restored_from_revision = null
       where id = q.id;
    end if;

    delete from quote_lines where quote_id = q.id;
    update quotes set title = p->>'title', description = p->>'description', location = p->>'location',
           site_id = nullif(p->>'site_id', '')::uuid, internal_notes = p->>'internal_notes',
           source_tender_ref = p->>'tender_ref', source_tender_url = p->>'tender_url', source_tender_run = (p->>'run_no')::int
     where id = q.id;
  else
    insert into quotes (entity_code, currency, client_id, site_id, title, description, location, internal_notes, status,
                        created_by, project_owner, source_tender_ref, source_tender_url, source_tender_run)
    values (p->>'entity_code', p->>'currency', (p->>'client_id')::uuid, nullif(p->>'site_id', '')::uuid, p->>'title',
            p->>'description', p->>'location', p->>'internal_notes', 'pending',
            v_user, v_user, p->>'tender_ref', p->>'tender_url', (p->>'run_no')::int)
    returning * into q;
    -- the client's default currency may override; the tender must match it
    select * into q from quotes where id = q.id;
    if q.currency <> p->>'currency' then
      raise exception 'This client quotes in %, the tender is in %. Change the tender currency and re-send.', q.currency, p->>'currency';
    end if;
  end if;

  for l in select * from jsonb_array_elements(p->'lines') loop
    i := i + 1;
    insert into quote_lines (quote_id, sort_order, line_type, cost_code, description, quantity, unit, unit_cost, pricing_basis, pricing_pct, unit_sell)
    values (q.id, i, l->>'line_type', l->>'cost_code', l->>'description', (l->>'quantity')::numeric, l->>'unit',
            (l->>'unit_cost')::numeric, 'fixed', null, (l->>'unit_sell')::numeric);
  end loop;

  select total_sell, revision into v_total, v_rev from quotes where id = q.id;
  if v_exp is not null and abs(v_total - v_exp) > 0.01 then
    raise exception 'Totals do not match: dashboard % vs tender %. Nothing was saved.', v_total, v_exp;
  end if;

  insert into commercial_attachments (quote_id, doc_type, title, note, file_url, file_name, created_by)
  values (q.id, 'other', format('Tender Engine cost build-up – %s run %s', p->>'tender_ref', p->>'run_no'),
          'Full take-off and pricing workings (staff only)', p->>'tender_url', format('%s-run-%s', p->>'tender_ref', p->>'run_no'), v_user);

  return jsonb_build_object('quote_id', q.id, 'quote_ref', q.quote_ref, 'revision', v_rev, 'total_sell', v_total, 'currency', q.currency);
end $$;

revoke all on function public.receive_tender_quote(jsonb) from public, anon, authenticated;
grant execute on function public.receive_tender_quote(jsonb) to service_role;

-- Read-only list the Tender Engine uses for its client/site picker.
create or replace function public.tender_client_list()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', c.id, 'name', c.name,
           'currency', ca.default_currency, 'entity_code', ca.entity_code,
           'sites', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'name', s.name) order by s.name)
                              from sites s where s.client_id = c.id and s.archived_at is null), '[]'::jsonb))
           order by c.name), '[]'::jsonb)
    from clients c left join client_accounts ca on ca.client_id = c.id
   where c.archived_at is null and coalesce(c.is_active, true)
$$;
revoke all on function public.tender_client_list() from public, anon, authenticated;
grant execute on function public.tender_client_list() to service_role;

-- Mercury's own labour cost per day (Mechanical trade), so transferred quotes show a real margin.
create or replace function public.tender_labour_cost()
returns numeric language sql stable security definer set search_path = public as $$
  select cost_rate from rate_card where scope = 'trade' and trade = 'Mechanical' order by updated_at desc limit 1
$$;
revoke all on function public.tender_labour_cost() from public, anon, authenticated;
grant execute on function public.tender_labour_cost() to service_role;
