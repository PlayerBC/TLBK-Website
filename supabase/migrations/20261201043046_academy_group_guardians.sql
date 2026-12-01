begin;
set local lock_timeout = '3s';

-- Additional guardians are contact records on the group booking. Only children reserve seats.
alter table tlb.academy_bookings add column guardians jsonb not null default '[]'
  check (jsonb_typeof(guardians)='array');

create function tlb.academy_guardian_contact(person jsonb) returns jsonb
language plpgsql immutable security invoker set search_path='' as $$
declare
  guardian jsonb; channel text; value text;
begin
  perform tlb.require(jsonb_typeof(person)='object' and jsonb_typeof(person->'name')='string'
    and length(btrim(person->>'name')) between 1 and 160,'Enter a name for each additional guardian.');
  guardian:=jsonb_build_object('name',btrim(person->>'name'));
  foreach channel in array array['mobile','messenger','viber','instagram','email'] loop
    if not person ? channel or person->channel='null'::jsonb then continue; end if;
    perform tlb.require(jsonb_typeof(person->channel)='string','Enter the guardian contact details as text.');
    value:=nullif(btrim(person->>channel),'');
    if value is null then continue; end if;
    if channel='email' then
      perform tlb.require(length(value)<=254 and value ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$','Enter a valid guardian email.');
      value:=lower(value);
    else
      perform tlb.require(length(value)<=300,'A guardian contact detail is too long.');
    end if;
    guardian:=guardian||jsonb_build_object(channel,value);
  end loop;
  return guardian;
end $$;
revoke all on function tlb.academy_guardian_contact(jsonb) from public,anon,authenticated,service_role;

create or replace function tlb.academy_reserve_family(p jsonb, previously_reserved boolean) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare
  batch tlb.academy_batches; b tlb.academy_bookings; bid uuid; students jsonb; guardians jsonb:=coalesce(nullif(p->'guardians','null'::jsonb),'[]'::jsonb); contacts jsonb; contact_type text;
  address text; verified_account uuid; settings jsonb;
begin
  select * into batch from tlb.academy_batches where id=(p->>'batch_id')::uuid for update;
  perform tlb.require(found,'Choose a class batch.');
  perform tlb.require(length(btrim(p->>'parent_name')) between 1 and 160,'Enter the primary contact name.');
  perform tlb.require(jsonb_typeof(p->'children')='array','Add each student.');
  perform tlb.require(jsonb_array_length(p->'children') between 1 and 100,'Add each student.');
  perform tlb.require(not exists(select 1 from jsonb_array_elements(p->'children') c where
    coalesce(length(btrim(c->>'name')),0) not between 1 and 160 or
    not coalesce((c->>'age') ~ '^[0-9]{1,3}$',false) or
    coalesce(length(btrim(c->>'allergies')),0) not between 1 and 2000),'Enter a name, age and allergy information for each student.');
  perform tlb.require(not exists(select 1 from jsonb_array_elements(p->'children') c where (c->>'age')::integer>120),'Enter a valid age.');
  select jsonb_agg(jsonb_build_object('name',btrim(c->>'name'),'age',(c->>'age')::integer,'allergies',btrim(c->>'allergies')) order by n)
    into students from jsonb_array_elements(p->'children') with ordinality child(c,n);
  perform tlb.require(jsonb_typeof(guardians)='array','Enter additional guardians as a list.');
  select coalesce(jsonb_agg(tlb.academy_guardian_contact(g) order by n),'[]'::jsonb) into guardians
    from jsonb_array_elements(guardians) with ordinality as guardian(g,n);
  contacts:='{}';
  foreach contact_type in array array['mobile','messenger','viber','instagram'] loop
    if nullif(btrim(p->'contacts'->>contact_type),'') is not null then
      perform tlb.require(length(btrim(p->'contacts'->>contact_type))<=300,'A contact detail is too long.');
      contacts:=contacts||jsonb_build_object(contact_type,btrim(p->'contacts'->>contact_type));
    end if;
  end loop;
  address:=nullif(lower(btrim(p->>'email')),'');
  perform tlb.require(address is null or (length(address)<=254 and address ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'),'Enter a valid primary contact email.');
  perform tlb.require(contacts<>'{}' or address is not null,'Enter a way to reach the primary contact.');
  perform tlb.require(address is not null or not coalesce((p->>'newsletter_requested')::boolean,false),'Enter the primary contact email for their newsletter request.');
  if not previously_reserved then
    perform tlb.academy_check_seats(batch,jsonb_array_length(students),(p->>'confirmed_reserved')::integer);
  end if;
  select data into settings from tlb.settings where id;
  bid:=gen_random_uuid();
  insert into tlb.academy_bookings(id,reference,batch_id,parent_name,contacts,email,newsletter_requested,newsletter_email_confirmation_required,children,guardians,plan,payment_details)
  values(bid,'AC-'||upper(substr(replace(bid::text,'-',''),1,12)),batch.id,btrim(p->>'parent_name'),contacts,address,
    coalesce((p->>'newsletter_requested')::boolean,false),previously_reserved and coalesce((p->>'newsletter_requested')::boolean,false),students,guardians,p->>'plan',jsonb_build_object(
      'payment_options',tlb.active_payment_options(settings->'payment_options'),'payment_note',settings->>'payment_note',
      'payment_instructions',settings->>'payment_instructions')) returning * into b;
  if b.newsletter_requested and not previously_reserved then
    select id into verified_account from auth.users where lower(email)=address and email_confirmed_at is not null limit 1;
    if verified_account is not null then perform tlb.academy_apply_booking_consent(verified_account); end if;
  end if;
  perform tlb.academy_queue_booking_email(bid,'request',bid);
  if not previously_reserved then
    perform tlb.academy_log('class_booking_reserved',bid,jsonb_build_object('batch_id',batch.id,'seats',jsonb_array_length(students)));
  end if;
  return jsonb_build_object('id',bid);
end $$;

create or replace function tlb.academy_parent_registration(action text,p jsonb) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare
  invitation tlb.academy_registrations; batch tlb.academy_batches;
  invitation_id uuid:=(p->>'id')::uuid; saved jsonb;
begin
  perform tlb.require((tlb.academy_registration_token(invitation_id)=p->>'token') is true,'This registration link is invalid.');
  if action='submit_registration' then
    select * into invitation from tlb.academy_registrations where id=invitation_id for update;
  else
    select * into invitation from tlb.academy_registrations where id=invitation_id;
  end if;
  perform tlb.require(found,'This registration link is invalid.');
  if invitation.revoked_at is not null then return jsonb_build_object('state','closed'); end if;
  if invitation.booking_id is null then
    select * into strict batch from tlb.academy_batches where id=invitation.batch_id;
    if action='registration' then
      return jsonb_build_object('state','open','title',batch.title,'dates',batch.class_dates,'student_count',invitation.student_count,
        'plan',invitation.plan,'fee_cents',batch.fee_cents,'deposit_cents',batch.deposit_cents);
    end if;
    perform tlb.require(action='submit_registration','Unknown registration action.');
    perform tlb.require(jsonb_typeof(p->'children')='array','Enter each student on this registration link.');
    perform tlb.require(jsonb_array_length(p->'children')=invitation.student_count,'Complete the details for exactly the number of reserved students.');
    -- The row lock makes repeat submissions resume the same group booking. Class, price,
    -- seat count and plan come from the owner-issued invitation. The hold already covers them.
    saved:=tlb.academy_reserve_family(jsonb_build_object(
      'batch_id',batch.id,'plan',invitation.plan,'parent_name',p->>'parent_name',
      'contacts',p->'contacts','email',p->>'email','newsletter_requested',p->'newsletter_requested',
      'children',p->'children','guardians',p->'guardians'),true);
    update tlb.academy_registrations set booking_id=(saved->>'id')::uuid,submitted_at=now()
      where id=invitation.id returning * into invitation;
  end if;
  return jsonb_build_object('state','submitted','booking',invitation.booking_id,'token',tlb.academy_family_token(invitation.booking_id));
end $$;

create or replace function tlb.academy_booking_detail(booking uuid, owner_view boolean) returns jsonb
language sql stable security invoker set search_path='' as $$
  select jsonb_build_object('id',b.id,'reference',b.reference,'batch_id',b.batch_id,'title',batch.title,
    'dates',batch.class_dates,'fee_cents',batch.fee_cents,'total_cents',t.fee_total,'deposit_cents',t.deposit_total,
    'paid_cents',t.paid_cents,'balance_cents',case when b.cancelled then 0 else t.fee_total-t.paid_cents end,
    'due_now',t.due_now,'stage',t.stage,'plan',b.plan,'cancelled',b.cancelled,'revision',b.revision,
    'children',(select jsonb_agg(case when owner_view then c else jsonb_build_object('name',c->>'name') end order by n)
                from jsonb_array_elements(b.children) with ordinality as child(c,n)),
    'status',case when b.cancelled then case when exists(select 1 from tlb.academy_booking_payments p where p.booking_id=b.id and p.stage='refund') then 'Refunded' else 'Cancelled' end
                  when pending.id is not null then 'Proof under review' when t.paid_cents=t.fee_total then 'Paid in full'
                  when t.paid_cents>0 then 'Partially paid' else 'Awaiting payment' end,
    'proof_pending',pending.id is not null,
    'proof_declined',coalesce((select p.status='declined' from tlb.academy_booking_proofs p where p.booking_id=b.id order by p.submitted_at desc,p.id limit 1),false))
    || b.payment_details
    || case when owner_view then jsonb_build_object('parent_name',b.parent_name,'contacts',b.contacts,'guardians',b.guardians,
       'email',b.email,'newsletter_requested',b.newsletter_requested,'token',tlb.academy_family_token(b.id),
       'payments',coalesce((select jsonb_agg(to_jsonb(p)-'recorded_by' order by p.recorded_at,p.id)
                             from tlb.academy_booking_payments p where p.booking_id=b.id),'[]'),
       'proofs',coalesce((select jsonb_agg(to_jsonb(p) order by p.submitted_at desc,p.id)
                           from tlb.academy_booking_proofs p where p.booking_id=b.id),'[]'))
       else '{}'::jsonb end
  from tlb.academy_bookings b join tlb.academy_batches batch on batch.id=b.batch_id
  join tlb.academy_booking_totals t on t.id=b.id
  left join tlb.academy_booking_proofs pending on pending.booking_id=b.id and pending.status='pending'
  where b.id=booking
$$;

-- Update displayed messages without changing the API action names or the signing keys of issued links.
do $labels$
declare
  item record; definition text;
begin
  for item in select * from (values
    ('tlb.academy_manage_registration(text,jsonb)'::regprocedure,'This family has registered. Open their booking to make changes.','This group has registered. Open the booking to make changes.'),
    ('tlb.academy_booking_write(text,jsonb)'::regprocedure,'Confirm that you have returned the excess payment to the family.','Confirm that you have returned the excess payment to the group.'),
    ('tlb.academy_booking_write(text,jsonb)'::regprocedure,'Record the money returned to the family before cancelling.','Record the money returned to the group before cancelling.'),
    ('public.academy_booking_api(text,jsonb)'::regprocedure,'This family link is invalid.','This group link is invalid.'),
    ('public.academy_booking_proof(text,jsonb)'::regprocedure,'This family link is invalid.','This group link is invalid.'),
    ('public.academy_booking_proof(text,jsonb)'::regprocedure,'This payment request changed. Reload the family booking to see its current status.','This payment request changed. Reload the group booking to see its current status.')
  ) as messages(routine,old_message,new_message) loop
    definition:=pg_get_functiondef(item.routine);
    if strpos(definition,quote_literal(item.old_message))>0 then
      execute replace(definition,quote_literal(item.old_message),quote_literal(item.new_message));
    end if;
  end loop;
end $labels$;

commit;
