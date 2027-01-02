-- 0011_lane_puller.sql
-- 2027-01-02 — أمر main ٨:٠٤ص (todo-01M9DWBYM6W3F9968J4PQSED20).
--
-- المشكلة اللي الميجريشن دي بتحلها، بالرقم من الإنتاج (٧ أيام: ٢٦ ديسمبر → ٢ يناير):
--   ١٦٥ نداء اتفتحوا · ١١ بس منهم اتحطّوا قدام سطح سحب اللينة (٦٫٧٪) · ١٥٤ ما وصلوش خالص.
--   واللي اتحط قدام اللينة اترد فعلًا: build ٨ معروضين / ٨ مردودين.
--   واللي مااتحطّش مات: رفعت ٥ نداءات، ٢ معروضين، ٠ مردود · pgos-core-build ٤٥، ٠ معروض، ٠ مردود.
--   يعني التوصيل عندنا كان معناه «رسالة تليجرام اتبعتت»، مش «الوكيل شاف النداء».
--
-- التغيير الجوهري: التسليم بقى حدث في القاعدة (os_item_calls.delivered_at) بيسجّله
-- ساحب واحد لكل اللينات، والساعة (٢ ساعة) بتبدأ من التسليم مش من إنشاء النداء.
-- والتسليم ما بقاش استهلاك: الإشارة بتتقفل بالرد (أو بإسقاط صريح)، مش بمجرد العرض.
--
-- الأساس: PR #13 عند منفّذ بناء — head cab4914 (0004–0009). الملف ده 0011، بيركب بعد 0009.
-- نسخة os_calls_sweep هنا هي نص 0009 نفسه بالحرف (اللي فيه بوابة never_delivered ومن غير
-- `get diagnostics v_row := row_count` بعد `select ... into` — السطر اللي كان بيرجّع ١ دايمًا).
-- 0007 كان كسر os_calls_sweep. سطر `select cc.id from closed_calls cc;`
-- من غير INTO جوه plpgsql بيرمي «query has no destination for result data»، فالـsweep كله
-- بيفشل من ٠٥:٠٠Z وكرون job 41 فشل ١٣ مرة ورا بعض (آخر نجاح ٠٣:٠٠Z). سطر واحد هنا بيرجّعه.
--
-- اللي في الملف:
--   ١) عمودين على os_item_calls: delivered_at · pull_count
--   ٢) جدول os_lane_deliveries — سجل كل تسليم (مين، إمتى، إزاي)
--   ٣) os_puller_token_ok — توكن الساحب (هاش في pgos_settings) أو service_role
--   ٤) os_call_answer_contract — عقد الرد اللي الوكيل بيشوفه في نفس الـpayload
--   ٥) os_call_answer_core + إعادة كتابة os_call_answer فوقه + os_call_answer_as (الساحب يرد باسم اللينة)
--   ٦) os_lane_pull_all — النداء الواحد اللي بيرجّع inbox كل اللينات ومعاه call_id وعقد الرد
--   ٧) os_lane_ack_ids بقى «اتعرض» مش «اتستهلك» + os_lane_dismiss_ids للإسقاط الصريح
--   ٨) os_lane_pull_cycle — التسليم للينات اللي مش بتسحب لوحدها (بريف في قناتها)
--   ٩) v_os_lane_unanswered — كل لينة: كام نداء، كام اتسلّم، كام لسه مااتسلّمش
--   ١٠) os_calls_sweep: التصعيد على التسليم + never_delivered
--   ١١) كرون واحد: os_lane_pull_cycle كل ١٥ دقيقة
--
-- مفيش دمج ومفيش نشر: الملف ده مقترح على فرع فوق 0007.
-- النسخة الاحتياطية لـos_calls_sweep: public.os_calls_sweep_bak_20270102d (في الملف نفسه).
--
-- التراجع الكامل (بالترتيب):
--   select cron.unschedule('os_lane_pull_cycle');
--   drop view if exists public.v_os_lane_unanswered;
--   drop function if exists public.os_lane_pull_cycle(boolean,integer);
--   drop function if exists public.os_lane_pull_all(text,integer,integer,boolean);
--   drop function if exists public.os_lane_dismiss_ids(uuid[],text);
--   drop function if exists public.os_call_answer_as(text,text,uuid,text,text,text,text);
--   drop function if exists public.os_call_answer_core(text,uuid,text,text,text,text);
--   drop function if exists public.os_call_answer_contract();
--   drop function if exists public.os_puller_token_ok(text);
--   drop table if exists public.os_lane_deliveries;
--   alter table public.os_item_calls drop column if exists delivered_at, drop column if exists pull_count;
--   select def from public.os_calls_sweep_bak_20270102d order by taken_at asc limit 1;  -- نفّذه

begin;

-- ١) النداء: متى اتحط قدام الوكيل فعلًا، وكام مرة
alter table public.os_item_calls add column if not exists delivered_at timestamptz;
alter table public.os_item_calls add column if not exists pull_count  integer not null default 0;
comment on column public.os_item_calls.delivered_at is
  'أول مرة النداء اتحط قدام سطح اللينة (سحب أو بريف). مش رسالة تليجرام اتبعتت — ده sent_at.';
comment on column public.os_item_calls.pull_count is
  'كام مرة النداء اتسلّم لسطح اللينة. أكتر من ٣ = اللينة بتشوف ومش بترد.';

-- ٢) سجل التسليم
create table if not exists public.os_lane_deliveries (
  id                uuid primary key default gen_random_uuid(),
  lane              text not null,
  call_id           uuid references public.os_item_calls(id) on delete cascade,
  issue_identifier  text,
  channel_id        uuid,
  kind              text not null default 'pull',   -- pull | brief
  delivered_at      timestamptz not null default now()
);
create index if not exists os_lane_deliveries_lane_at on public.os_lane_deliveries (lane, delivered_at desc);
create index if not exists os_lane_deliveries_call on public.os_lane_deliveries (call_id);

-- ٣) توكن الساحب: service_role أو هاش في pgos_settings (المفتاح os.puller_token_hash)
create or replace function public.os_puller_token_ok(p_token text)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $fn$
  select public.os_is_service_caller()
      or exists (select 1
                   from public.pgos_settings s
                  where s.key = 'os.puller_token_hash'
                    and btrim(s.value::text, '"')
                        = encode(sha256(convert_to(coalesce(p_token,''),'UTF8')),'hex'));
$fn$;

-- ٤) عقد الرد — الوكيل بيشوفه في نفس الـpayload، مش محتاج يعرف الدالة من بره
create or replace function public.os_call_answer_contract()
returns jsonb
language sql
immutable
as $fn$
  select jsonb_build_object(
    'fn','public.os_call_answer',
    'call','select public.os_call_answer(p_token := ''<توكن اللين من الخزنة>'', p_call_id := ''<call_id>'', p_outcome := ''done'', p_evidence_ref := ''<دليل>'');',
    'params', jsonb_build_array(
      jsonb_build_object('name','p_token','required',true,'note','توكن اللين: «3A lane token (RPC) — <اسم اللين>»'),
      jsonb_build_object('name','p_call_id','required',true,'note','call_id اللي في النداء نفسه (مش signal_id)'),
      jsonb_build_object('name','p_outcome','required',false,'note','done | not_done'),
      jsonb_build_object('name','p_evidence_ref','required',false,'note','لازم مع done — لينك أو معرّف الدليل'),
      jsonb_build_object('name','p_note','required',false,'note','لازم مع not_done — سبب مكتوب')),
    'rules', jsonb_build_array(
      'done بلا evidence_ref = مرفوض',
      'not_done بلا note = مرفوض',
      'الرد بيقفل النداء ويستهلك إشارته في نفس اللحظة',
      'الميعاد ٢ ساعة من التسليم؛ التأخير مرفوض كـlate في الرد بس مش بيضيّع النداء'),
    'errors', jsonb_build_object(
      'call_already_closed','النداء اتقفل — رد على النداء المفتوح بتاع نفس البند',
      'call_not_yours','النداء على لينة تانية',
      'invalid_lane_token','التوكن غلط أو ملغي — من الخزنة: «3A lane token (RPC) — <لين>»'));
$fn$;

-- ٥) منطق الرد في مكان واحد: os_call_answer (بتوكن لينة) و os_call_answer_as (الساحب باسم اللينة)
create or replace function public.os_call_answer_core(
  p_actor_lane text, p_call_id uuid,
  p_evidence_ref text default null, p_evidence_source text default null,
  p_note text default null, p_outcome text default null)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $fn$
declare c record; v_lane text;
begin
  v_lane := coalesce(public.os_lane_resolve(p_actor_lane), p_actor_lane);
  perform set_config('os.actor_name', v_lane, true);
  select * into c from public.os_item_calls where id = p_call_id for update;
  if c.id is null then raise exception 'call_not_found' using errcode='02000'; end if;
  if c.closed_at is not null then raise exception 'call_already_closed' using errcode='23505'; end if;
  if v_lane <> 'os_engine'
     and coalesce(public.os_lane_resolve(c.lane), c.lane) is distinct from v_lane then
    raise exception 'call_not_yours: النداء على لينة «%» والتوكن لينة «%».', c.lane, v_lane using errcode='42501';
  end if;
  if p_outcome = 'done' and coalesce(btrim(p_evidence_ref),'') = '' then
    raise exception 'evidence_required_for_done: رد «منفّذ» لازم evidence_ref.' using errcode='23514';
  end if;
  if p_outcome = 'not_done' and coalesce(btrim(p_note),'') = '' then
    raise exception 'note_required_for_not_done: رد «غير منفّذ» لازم سبب مكتوب.' using errcode='23514';
  end if;
  if p_outcome is null and c.evidence_required and coalesce(btrim(p_evidence_ref),'') = '' and coalesce(btrim(p_note),'') = '' then
    raise exception 'evidence_required' using errcode='23514';
  end if;
  update public.os_item_calls
     set answered_at = now(), closed_at = now(),
         delivered_at = coalesce(delivered_at, now()),   -- الرد نفسه دليل إنه وصل
         evidence_ref = coalesce(nullif(btrim(p_evidence_ref),''), evidence_ref),
         evidence_source = coalesce(p_evidence_source, evidence_source),
         note = coalesce(note,'') || case when p_outcome is null then '' else ' | outcome: ' || p_outcome end
                     || case when p_note is null then '' else ' | رد: ' || left(p_note,400) end
   where id = p_call_id;
  insert into public.os_write_log(id,tbl,row_id,row_ref,action,actor_name,screen,changed)
  values (gen_random_uuid(),'os_item_calls',p_call_id::text,c.issue_identifier,'update', v_lane, 'os_call_answer',
          jsonb_build_object('evidence_ref',p_evidence_ref,'evidence_source',p_evidence_source));
  update public.os_channel_signals set consumed_at = now()
   where from_ref = 'call:' || p_call_id::text and consumed_at is null;
  return jsonb_build_object('ok',true,'call_id',p_call_id,'issue',c.issue_identifier,'late', now() > c.due_at);
end $fn$;

create or replace function public.os_call_answer(
  p_token text, p_call_id uuid,
  p_evidence_ref text default null, p_evidence_source text default null,
  p_note text default null, p_outcome text default null)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $fn$
declare v_lane text;
begin
  v_lane := public.os_lane_by_token(p_token);
  if v_lane is null then
    if public.os_pulse_token_ok(p_token) then
      v_lane := 'os_engine';
    else
      raise exception 'invalid_lane_token: التوكن مش توكن لينة ولا السر القديم.' using errcode='28000';
    end if;
  end if;
  return public.os_call_answer_core(v_lane, p_call_id, p_evidence_ref, p_evidence_source, p_note, p_outcome);
end $fn$;

create or replace function public.os_call_answer_as(
  p_token text, p_lane text, p_call_id uuid,
  p_evidence_ref text default null, p_evidence_source text default null,
  p_note text default null, p_outcome text default null)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $fn$
begin
  if not public.os_puller_token_ok(p_token) then
    raise exception 'invalid_puller_token: الرد باسم لينة محتاج توكن الساحب أو service_role.' using errcode='28000';
  end if;
  if coalesce(btrim(p_lane),'') = '' then
    raise exception 'lane_required: مين اللينة اللي بترد؟' using errcode='22023';
  end if;
  return public.os_call_answer_core(p_lane, p_call_id, p_evidence_ref, p_evidence_source, p_note, p_outcome);
end $fn$;

-- ٦) الساحب الواحد: نداء واحد بيرجّع inbox كل اللينات، وكل نداء فيه call_id وعقد الرد
create or replace function public.os_lane_pull_all(
  p_token text, p_msgs integer default 10, p_tasks integer default 10,
  p_mark_delivered boolean default true)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $fn$
declare
  v_lane record; v_payload jsonb; v_calls jsonb;
  v_lanes jsonb := '[]'::jsonb; v_lanes_n int := 0; v_calls_n int := 0;
  v_deliv int := 0; v_marked int := 0;
begin
  if not public.os_puller_token_ok(p_token) then
    raise exception 'invalid_puller_token: الساحب محتاج service_role أو توكن الساحب (os.puller_token_hash).' using errcode='28000';
  end if;
  perform set_config('os.agent_ref','agent:system:os_lane_pull_cycle',true);
  perform set_config('os.actor_name','cron:os_lane_pull_cycle',true);
  perform set_config('os.actor_kind','agent',true);

  for v_lane in
    select distinct v.name, v.channel_id, v.status
      from public.v_os_lane v
     where v.channel_id is not null
       and coalesce(v.status,'') <> 'مؤرشف'
     order by v.name
  loop
    select coalesce(jsonb_agg(to_jsonb(x) order by x.due_at), '[]'::jsonb) into v_calls
      from (
        select c.id as call_id,
               c.issue_identifier as item,
               i.title,
               c.call_kind, c.attempt_no, c.due_at, c.delivered_at, c.pull_count,
               coalesce(i.evidence_check_kind,'none') as evidence_kind,
               case when coalesce(i.evidence_check_kind,'none') = 'none'
                    then 'رد بحالة البند: done + دليل، أو not_done + سبب'
                    else 'الرد لازم يكون بدليل على البند' end as what_is_asked,
               format('select public.os_call_answer(p_token := ''<توكن اللين>'', p_call_id := ''%s'', p_outcome := ''done'', p_evidence_ref := ''<دليل>'');', c.id) as answer_call,
               (c.delivered_at is null) as first_delivery
          from public.os_item_calls c
          left join public.pgos_issues i on i.identifier = c.issue_identifier
         where c.closed_at is null and c.answered_at is null
           and public.os_lane_norm(coalesce(public.os_lane_resolve(c.lane), c.lane))
               = public.os_lane_norm(v_lane.name)
         order by c.due_at
         limit 20) x;

    v_payload := public.os_lane_wake(v_lane.name,
                    greatest(1, least(coalesce(p_msgs,10),20)),
                    greatest(1, least(coalesce(p_tasks,10),20)));

    if p_mark_delivered then
      with d as (
        update public.os_item_calls c
           set delivered_at = coalesce(c.delivered_at, now()),
               pull_count = c.pull_count + 1,
               /* الميعاد بيتمدد أول تسليم أو بعد ما يفوّت — مش كل سحب، وإلا لينة بتسحب كل ١٥ دقيقة
                  تفضل تمدد الميعاد للأبد والنداء مايتأخرش أبدًا. */
               due_at = case when c.delivered_at is null or c.due_at < now()
                             then greatest(c.due_at, now() + interval '2 hours') else c.due_at end,
               delivery_state = case when coalesce(c.delivery_state,'') in ('queued','sent','outbox','pullable')
                                     then 'delivered' else c.delivery_state end,
               delivery_reason = left(coalesce(c.delivery_reason,'') || ' | pulled:' || v_lane.name, 300)
         where c.closed_at is null and c.answered_at is null
           and public.os_lane_norm(coalesce(public.os_lane_resolve(c.lane), c.lane))
               = public.os_lane_norm(v_lane.name)
        returning c.id, c.issue_identifier, c.delivered_at
      )
      insert into public.os_lane_deliveries(lane, call_id, issue_identifier, channel_id, kind, delivered_at)
      select v_lane.name, d.id, d.issue_identifier, v_lane.channel_id, 'pull', d.delivered_at from d;
      get diagnostics v_marked = row_count;
      v_deliv := v_deliv + v_marked;

      /* التسليم مش استهلاك (2027-01-02): قبل كده os_lane_ack_ids كان بيحرق الإشارة وقت العرض،
         فالنداء كان بيختفي من الطابور قبل ما حد يرد عليه، وopen_count كان بيقرا صفر. */
      update public.os_channel_signals s
         set delivered_at = coalesce(s.delivered_at, now())
       where s.consumed_at is null
         and s.from_ref in (select 'call:'||c.id::text
                              from public.os_item_calls c
                             where c.closed_at is null and c.answered_at is null
                               and public.os_lane_norm(coalesce(public.os_lane_resolve(c.lane), c.lane))
                                   = public.os_lane_norm(v_lane.name));
    end if;

    if jsonb_array_length(v_calls) > 0 or coalesce((v_payload->>'open_tasks_total')::int, 0) > 0 then
      v_lanes_n := v_lanes_n + 1;
      v_calls_n := v_calls_n + jsonb_array_length(v_calls);
      v_lanes := v_lanes || jsonb_build_array(jsonb_build_object(
        'lane', v_lane.name,
        'status', v_lane.status,
        'channel_id', v_lane.channel_id,
        'calls', v_calls,
        'tasks', v_payload->'tasks',
        'signals', v_payload->'open_signals',
        'recent', v_payload->'recent',
        'open_tasks', v_payload->'open_tasks_total',
        'blocked', v_payload->'blocked_count'));
    end if;
  end loop;

  return jsonb_build_object(
    'ok', true, 'generated_at', now(),
    'lanes', v_lanes, 'lane_count', v_lanes_n, 'call_count', v_calls_n,
    'delivered_marks', v_deliv,
    'answer_contract', public.os_call_answer_contract(),
    'how_to_answer_as', 'public.os_call_answer_as(p_token := ''<توكن الساحب>'', p_lane := ''<اللينة>'', p_call_id := ''<call_id>'', p_outcome := ''done'', p_evidence_ref := ''<دليل>'')');
end $fn$;

-- ٧) العرض مش استهلاك
create or replace function public.os_lane_ack_ids(p_ids uuid[])
returns integer
language plpgsql
security definer
set search_path to 'public'
as $fn$
declare n int;
begin
  if not public.os_is_service_caller() then raise exception 'service role only'; end if;
  if coalesce(array_length(p_ids,1),0) = 0 then
    raise exception 'ack_empty: مفيش ids في النداء' using errcode='22023';
  end if;
  /* 2027-01-02 (أمر main ٨:٠٤ص): الإقفال بقى على الرد مش على العرض.
     الدالة كانت بتكتب consumed_at وقت العرض، فالنداء كان بيختفي والإشارة تتحرق
     قبل ما حد يرد. دلوقتي بتعلّم delivered_at بس، والاستهلاك بقى os_lane_dismiss_ids. */
  update public.os_channel_signals
     set delivered_at = coalesce(delivered_at, now()),
         /* presented_at بيتحدث كل عرض (مش coalesce): التكرار المسموح مرة واحدة بعد الفوات،
            فلو سيبناها أول قيمة هيفضل يعرض كل دورة بعد الفوات. */
         presented_at = now(),
         present_count = present_count + 1
   where id = any(p_ids) and consumed_at is null;
  get diagnostics n = row_count;
  if n > 0 then
    insert into public.os_write_log(tbl, row_id, row_ref, action, actor_name, screen, changed)
    values ('os_channel_signals', null, 'ids:' || coalesce(array_length(p_ids,1),0)::text, 'update', 'bridge', 'lane inbox',
            jsonb_build_object('delivered', n, 'ids', to_jsonb(p_ids), 'note','عرض مش استهلاك — presented_at'));
  end if;
  return n;
end $fn$;

create or replace function public.os_lane_dismiss_ids(p_ids uuid[], p_reason text)
returns integer
language plpgsql
security definer
set search_path to 'public'
as $fn$
declare n int;
begin
  if not public.os_is_service_caller() then raise exception 'service role only'; end if;
  if coalesce(btrim(p_reason),'') = '' then
    raise exception 'reason_required: إسقاط إشارة محتاج سبب مكتوب' using errcode='23514';
  end if;
  update public.os_channel_signals set consumed_at = now(), delivered_at = coalesce(delivered_at, now())
   where id = any(p_ids) and consumed_at is null;
  get diagnostics n = row_count;
  if n > 0 then
    insert into public.os_write_log(tbl, row_id, row_ref, action, actor_name, screen, changed)
    values ('os_channel_signals', null, 'dismiss:' || n::text, 'update',
            coalesce(nullif(btrim(coalesce(current_setting('os.actor_name',true),'')),''),'cron:os_lane_pull_cycle'), 'lane inbox',
            jsonb_build_object('dismissed', n, 'reason', left(p_reason,300), 'ids', to_jsonb(p_ids)));
  end if;
  return n;
end $fn$;

-- ٨) دورة التسليم: للينات اللي مش بتسحب لوحدها — بريف واضح في قناتها + تسجيل التسليم
create or replace function public.os_lane_pull_cycle(p_dry boolean default false, p_limit integer default 50)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $fn$
declare r record; v_chan uuid; v_msg uuid; v_body text;
        v_brief int := 0; v_nosurf int := 0; v_marked int := 0; v_done int := 0; v_dead int := 0;
        v_nudged int := 0;
begin
  perform set_config('os.actor_name','cron:os_lane_pull_cycle',true);
  /* إشارة نداء مقفول = ميتة: تتحرق بدل ما تفضل في inbox اللينة للأبد وتعدّ في open_count. */
  update public.os_channel_signals s
     set consumed_at = now()
    from public.os_item_calls c
   where s.from_ref = 'call:'||c.id::text
     and s.consumed_at is null
     and c.closed_at is not null;
  get diagnostics v_dead = row_count;
  for r in
    select c.id, c.issue_identifier, c.lane, c.attempt_no, c.due_at,
           i.title, coalesce(i.evidence_check_kind,'none') as ek
      from public.os_item_calls c
      left join public.pgos_issues i on i.identifier = c.issue_identifier
     where c.closed_at is null and c.answered_at is null and c.delivered_at is null
     order by c.due_at
     limit greatest(1, least(coalesce(p_limit,50), 200))
  loop
    select lc.channel_id into v_chan
      from public.os_lane_channel lc
     where lc.active
       and public.os_lane_norm(lc.lane) = public.os_lane_norm(coalesce(public.os_lane_resolve(r.lane), r.lane))
     limit 1;
    if v_chan is null then
      if not p_dry then
        update public.os_item_calls
           set delivery_reason = left(coalesce(delivery_reason,'') || ' | no_lane_surface', 300)
         where id = r.id;
      end if;
      v_nosurf := v_nosurf + 1;
      continue;
    end if;
    v_body := left('نداء: '||r.issue_identifier||' — '||coalesce(r.title,'')
      ||' · مستحق '||to_char(greatest(r.due_at, now()+interval '2 hours') at time zone 'Africa/Cairo','YYYY-MM-DD HH24:MI')
      ||' القاهرة · محاولة '||r.attempt_no
      ||' · الرد: os_call_answer(p_call_id := '''||r.id::text||''') '
      ||case when r.ek = 'none' then 'بـdone + دليل أو not_done + سبب' else 'بدليل على البند' end, 300);
    if not p_dry then
      insert into public.os_channel_messages(channel_id, author_name, body, source_ref)
      select v_chan, 'اوس — ساحب', v_body, 'callbrief:'||r.id::text
       where not exists (select 1 from public.os_channel_messages m
                          where m.source_ref = 'callbrief:'||r.id::text)
      returning id into v_msg;
      if v_msg is not null then v_brief := v_brief + 1; end if;
      update public.os_item_calls c
         set delivered_at = coalesce(c.delivered_at, now()),
             due_at = greatest(c.due_at, now() + interval '2 hours'),
             delivery_state = case when coalesce(c.delivery_state,'') in ('queued','sent','outbox','pullable')
                                   then 'delivered' else c.delivery_state end,
             delivery_reason = left(coalesce(c.delivery_reason,'') || ' | briefed', 300)
       where c.id = r.id and c.delivered_at is null;
      get diagnostics v_marked = row_count;
      v_done := v_done + v_marked;
      if v_marked > 0 then
        insert into public.os_lane_deliveries(lane, call_id, issue_identifier, channel_id, kind, delivered_at)
        select coalesce(public.os_lane_resolve(r.lane), r.lane), r.id, r.issue_identifier, v_chan, 'brief', now();
      end if;
    end if;
  end loop;
  /* 2027-01-02 (أمر main ١٠:٠٥ص): تنبيه واحد لكل نداء — ٦ ساعات من التسليم ولسه من غير رد.
     مرة واحدة لكل نداء (delivery_reason بيمسك 'nudged')، ورسالة واحدة مجمّعة لكل لينة،
     بتروح قناة اللينة، ومفيش نداء جديد بيتفتح بسببه. */
  for r in
    select coalesce(public.os_lane_resolve(c.lane), c.lane) as lane,
           count(*) as n,
           string_agg(c.issue_identifier, ' · ' order by c.due_at) as items,
           min(c.id::text) as first_id
      from public.os_item_calls c
     where c.closed_at is null and c.answered_at is null
       and c.delivered_at is not null
       and c.delivered_at < now() - interval '6 hours'
       and coalesce(c.delivery_reason,'') not like '%nudged%'
     group by 1
  loop
    select lc.channel_id into v_chan
      from public.os_lane_channel lc
     where lc.active and public.os_lane_norm(lc.lane) = public.os_lane_norm(r.lane)
     limit 1;
    if v_chan is null then continue; end if;
    if not p_dry then
      insert into public.os_channel_messages(channel_id, author_name, body, source_ref)
      select v_chan, 'اوس — ساحب',
             left('تنبيه: '||r.n||' نداء مستني رد من أكتر من ٦ ساعات — '||r.items
                  ||' · الرد: os_call_answer على النداء المفتوح (مفيش نداء جديد)', 300),
             'callnudge:'||r.lane||':'||r.first_id
       where not exists (select 1 from public.os_channel_messages m
                          where m.source_ref = 'callnudge:'||r.lane||':'||r.first_id);
      update public.os_item_calls c
         set delivery_reason = left(coalesce(c.delivery_reason,'') || ' | nudged', 300)
       where c.closed_at is null and c.answered_at is null
         and c.delivered_at is not null and c.delivered_at < now() - interval '6 hours'
         and coalesce(public.os_lane_resolve(c.lane), c.lane) = r.lane
         and coalesce(c.delivery_reason,'') not like '%nudged%';
      v_nudged := v_nudged + 1;
    end if;
  end loop;

  return jsonb_build_object('ok',true,'dry',p_dry,'briefed',v_brief,'marked_delivered',v_done,'no_surface',v_nosurf,'dead_signals_consumed',v_dead,'nudged_lanes',v_nudged);
end $fn$;

-- ٩) قياس: كل لينة — كام نداء مفتوح، كام اتسلّم، كام لسه مااتسلّمش
create or replace view public.v_os_lane_unanswered as
  select coalesce(public.os_lane_resolve(lane), lane) as lane,
         count(*) as open_calls,
         count(*) filter (where delivered_at is null) as never_delivered,
         count(*) filter (where delivered_at is not null) as delivered_unanswered,
         max(pull_count) as max_pulls,
         min(coalesce(delivered_at, created_at)) as oldest_at
    from public.os_item_calls
   where closed_at is null and answered_at is null
   group by 1;

-- ١٠) os_calls_sweep: الساعة من التسليم + never_delivered
create table if not exists public.os_calls_sweep_bak_20270102d as
  select now() as taken_at, pg_get_functiondef('public.os_calls_sweep'::regproc) as def;

CREATE OR REPLACE FUNCTION public.os_calls_sweep(p_dry boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
declare r record; v_new uuid; v_ret int := 0; v_esc int := 0; v_me uuid; v_chan uuid;
        v_unsent int := 0; v_noreach int := 0; v_unreach jsonb := '[]'::jsonb;
        v_stale_pickup int := 0; v_coord uuid; v_ids text; v_pickup_escalated boolean := false;
        v_first timestamptz; v_final int := 0; v_exempt boolean; v_pending int := 0; v_row int := 0;
        v_no_exec int := 0;
        v_undel int := 0;   -- 2027-01-02 (أمر main ٨:٠٤ص): نداء عمره ما اتحط قدام الوكيل
begin
  perform set_config('os.actor_name','cron:os_calls_sweep',true);
  select channel_id into v_me from v_os_lane where name = 'سند' limit 1;

  -- تسوية: نداء اتسجل ورسالته مامشيتش على تليجرام = مش مسلّم.
  -- (إصلاح 2026-12-18) كان بيقفل النداء هنا على أمل «يتعاد في اللفة اللي بعدها»، ومفيش حاجة بتعيده:
  -- البند كان بيختفي من المفتوح بإقفال بلا رد وبلا دليل. دلوقتي النداء يرجع الطابور ويتعاد إرساله
  -- في نفس اللفة (os_call_dispatch بيتشغّل بعدنا في نفس الكرون)، والنداء مايتقفلش غير لما ييجي رد أو دليل.
  if not p_dry then
    -- (أ) اللي استنفد سقف الإعادة: يفضل مفتوح ومعلّم «غير قابل للتسليم» بدل ما يتقفل
    update public.os_item_calls c
       set delivery_state = 'undeliverable',
           delivery_reason = 'dispatch_unsent_capped',
           note = coalesce(c.note,'') || ' [redispatch ' || to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI') || 'Z: سقف إعادة الإرسال — الرسالة مامشيتش على تليجرام، النداء مفتوح]'
     where c.closed_at is null
       and c.delivery_state = 'outbox'
       and c.answered_at is null
       and c.evidence_ref is null
       and coalesce(c.dispatched_at, c.created_at) < now() - interval '15 minutes'
       and (length(coalesce(c.note,'')) - length(replace(coalesce(c.note,''), '[redispatch ', ''))) / 12 >= 3
       and exists (select 1 from public.os_channel_messages m
                    where m.id = c.message_id and m.tg_message_id is null);

    -- (ب) الباقي: رجوع للطابور وإعادة إرسال في نفس اللفة
    update public.os_item_calls c
       set delivery_state = 'queued',
           delivery_reason = 'redispatch',
           message_id = null,
           dispatched_at = null,
           sent_at = null,
           note = coalesce(c.note,'') || ' [redispatch ' || to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI') || 'Z: الرسالة مامشيتش على تليجرام — إعادة جدولة]'
     where c.closed_at is null
       and c.delivery_state = 'outbox'
       and c.answered_at is null
       and c.evidence_ref is null
       and coalesce(c.dispatched_at, c.created_at) < now() - interval '15 minutes'
       and (length(coalesce(c.note,'')) - length(replace(coalesce(c.note,''), '[redispatch ', ''))) / 12 < 3
       and exists (select 1 from public.os_channel_messages m
                    where m.id = c.message_id and m.tg_message_id is null);
    get diagnostics v_unsent = row_count;
  end if;

  -- (سند 2026-12-11 06:14) نداء على بند ميت = شغل مستحيل. يتقفل بسبب مكتوب بدل ما يفضل مفتوح للأبد
  -- ويعدّي في التقارير كأنه شغل مستني. العدّاد v_os_calls_dead_open لازم يفضل صفر.
  if not p_dry then
    -- (سند 2026-12-21 00:34) النداء اللي عمره ما اتسلّم (message_id فاضي) ميتقفلش كإنه خلص:
    -- يفضل مفتوح بحالة delivery_pending، ويتفتح مرة واحدة بس، لحد ما التوصيل يشتغل.
    update public.os_item_calls c
       set delivery_state = 'delivery_pending',
           delivery_reason = 'dead_issue_undelivered',
           note = coalesce(c.note,'') || ' [delivery_pending: ' || v.dead_reason || ' — مفيش message_id، النداء مفتوح @' ||
                  to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI') || 'Z]'
      from public.v_os_calls_dead_open v
     where v.id = c.id and c.closed_at is null and c.message_id is null
       and coalesce(c.delivery_state,'') <> 'delivery_pending';
    get diagnostics v_row := row_count;
    v_pending := v_pending + v_row;
    /* 2027-01-02 (أمر main ٤:٥٨ص · تصحيح ٥:٠١ص): قفل النداء الميت لازم يحرق إشارته.
       المحاولة الأولى استخدمت v_os_calls_dead_open بعد القفل — والview أصلاً بيفلتر
       closed_at is null، فالنداء بيخرج منه بمجرد قفله والـupdate طلع no-op (UPDATE 0).
       الحل: RETURNING — نقفل ونجمع الـids في نفس الجملة، وبعدها نحرق إشاراتهم.
       row_count بيتقاس على الـselect الأخير = عدد النداءات اللي اتقفلت (نفس العدّاد القديم). */
    with closed_calls as (
      update public.os_item_calls c
         set closed_at = now(),
             note = coalesce(c.note,'') || ' [dead_issue: ' || v.dead_reason || ' @' ||
                    to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI') || 'Z]'
        from public.v_os_calls_dead_open v
       where v.id = c.id and c.closed_at is null
         and coalesce(c.delivery_state,'') <> 'delivery_pending'
      returning c.id
    ), consumed as (
      update public.os_channel_signals s
         set consumed_at = now()
        from closed_calls cc
       where s.from_ref = 'call:'||cc.id::text and s.consumed_at is null
      returning s.id
    )
    /* 2027-01-02: العدد جاي من count(*) نفسه. `get diagnostics ... row_count` بعد
       `select ... into` بيرجّع ١ دايمًا (صف واحد للـselect)، فكان بيحوّل العدّاد لـ١
       مهما كان عدد النداءات الميتة اللي اتقفلت. */
    select count(*) into v_row from closed_calls cc;
    v_pending := v_pending + v_row;
    update public.os_item_calls c
       set closed_at = now(),
           note = coalesce(c.note,'') || ' [dead_issue: ' || v.dead_reason || ' @' ||
                  to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI') || 'Z]'
      from public.v_os_calls_dead_open v
     where v.id = c.id and c.closed_at is null
       and coalesce(c.delivery_state,'') <> 'delivery_pending';

    /* 2027-01-02 (أمر main ٤:٥٨ص): نفس العيب في مسار البند الميت — النداء بيتقفل وإشارته
       تفضل مفتوحة للأبد. بنحرق إشارة أي نداء بقى مقفول فعلًا (مش الـdelivery_pending). */
    update public.os_channel_signals s
       set consumed_at = now()
      from public.v_os_calls_dead_open v
      join public.os_item_calls c on c.id = v.id
     where s.from_ref = 'call:'||v.id::text
       and s.consumed_at is null
       and c.closed_at is not null;
  end if;

  -- مفيش مطاردة قبل ساعتين من وقت النداء نفسه (نفس مهلة الرجوع)
  for r in select c.*, i.evidence_check_kind, nullif(btrim(coalesce(i.assignee_ref,'')),'') as owner_lane,
                   /* 2026-12-26 (أمر سند 3:52 م): المنفّذ بس. مفيش رجوع للمالك ولا للينة القديمة. */
                   /* 2027-01-01 (أمر main): مالك البند مش منفّذه */
                   public.os_lane_route(nullif(btrim(coalesce(i.assignee_ref,'')),'')) as fresh_lane
            from os_item_calls c
            left join public.pgos_issues i on i.identifier = c.issue_identifier
            where c.closed_at is null and c.due_at < now()
              and c.created_at < now() - interval '2 hours'
              -- 2026-12-11 · أمر سند 05:50 (اختيار ب): النداء لكل بند مستحق.
              -- اللي مالهوش قناة توصيل بيتسجل باسمه وسببه في no_deliverable_channel_detail بدل ما يتخطى في صمت.
              -- (main 2026-12-21 21:34) بند مجمّد = مفيش نداء جديد. الحلقة كانت بتفتح محاولة جديدة كل لفّة
              -- على بند lane_status='frozen' حتى بعد قفل النداء بدليل (OS-10081: ١٨ محاولة).
              and coalesce(i.lane_status,'') <> 'frozen'
              -- (main 2026-12-21 21:34) cooldown مربوط بالبند نفسه مش بالمحاولة: لو أي نداء لنفس البند
              -- اتقفل خلال ٦ ساعات، مفيش فتح جديد.
              and not exists (select 1 from public.os_item_calls c4
                               where c4.issue_identifier = c.issue_identifier
                                 and c4.id <> c.id
                                 and c4.closed_at is not null
                                 and c4.closed_at > now() - interval '6 hours')
            order by c.due_at
  loop
    -- (main 2026-12-19 18:40) الميعاد مربوط بأول مرة البند اتفتح، مش بآخر محاولة — عشان الساعة ما تتصفّرش.
    select min(c2.created_at) into v_first from public.os_item_calls c2 where c2.issue_identifier = r.issue_identifier;
    v_first := coalesce(v_first, r.created_at);
    -- (main 2026-12-19 18:44) استثناء مؤقت: الـ٥٧ اللي عدّوا ٣ محاولات قبل النشر — مفيش إقفال نهائي
    -- ومفيش محاولة جديدة لحد ما المالك يحسمهم. القايمة في public.os_call_attempt_exempt.
    select exists(select 1 from public.os_call_attempt_exempt e
                   where e.issue_identifier = r.issue_identifier and e.active) into v_exempt;
    if v_exempt then continue; end if;
    -- (سند 2026-12-25 10:06) النداء بيروح للمنفّذ (lane_ref) مش للمالك (assignee_ref).
    -- لو مفيش منفّذ مختلف عن المالك، مفيش نداء خالص — المالك مش بيتنده على نفسه.
    /* 2026-12-26 (تصحيح سند 6:43 م): مفيش استبعاد «المنفّذ = المالك». الاستبعاد بس لو مفيش منفّذ. */
    /* 2026-12-26 (أمر سند 3:52 م): مفيش منفّذ = no_exec_lane. مفيش نداء على المالك. */
    if r.fresh_lane is null
       or (not public.os_lane_callable(r.fresh_lane) and not public.os_lane_can_pull(r.fresh_lane)) then
      v_no_exec := v_no_exec + 1;
      continue;
    end if;

    /* 2027-01-02 (أمر main ٨:٠٤ص — الساحب الواحد): الساعة بتبدأ من التسليم مش من الإنشاء.
       النداء اللي عمره ما اتحط قدام الوكيل مايتصعّدش ومايتقفلش stopped_no_reply:
       يتعلّم never_delivered ويفضل مفتوح للساحب يوصّله. قبل كده ١٥٤ من ١٦٥ نداء في ٧ أيام
       ما وصلوش سطح سحب اللينة، واتقفلوا كأن اللينة «مردّتش». */
    if r.delivered_at is null then
      if not p_dry then
        update public.os_item_calls
           set delivery_reason = left(coalesce(delivery_reason,'') || ' | never_delivered', 300)
         where id = r.id
           and coalesce(delivery_reason,'') not like '%never_delivered%';
      end if;
      v_undel := v_undel + 1;
      continue;
    end if;
    -- (سند 2026-12-21 00:34) نداء اتفتح ومفيش message_id = التوصيل ماشتغلش. ميتقفلش وميتفتحش تاني:
    -- يفضل مفتوح بحالة delivery_pending لحد ما التوصيل يشتغل وmessage_id يبقى له قيمة.
    if coalesce(r.delivery_state,'') = 'delivery_pending' then
      continue;
    end if;
    if r.message_id is null and coalesce(r.delivery_state,'') in ('queued','sent','outbox') then
      if not p_dry then
        update os_item_calls set delivery_state='delivery_pending', delivery_reason='no_message_id',
               note=coalesce(note,'')||' [delivery_pending: النداء اتفتح ومفيش message_id — قافل لحد ما التوصيل يشتغل @'||
                    to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI')||'Z]'
         where id=r.id;
      end if;
      v_pending := v_pending + 1;
      continue;
    end if;
    if r.attempt_no >= 2 then
      /* 2026-12-23 (أمر سند 18:39): السقف محاولتين. النداء يتقفل، البند يفضل مفتوح،
         ويتكتب عليه «موقوف — مفيش رد بعد محاولتين» بتاريخها. مفيش محاولة تالتة ومفيش تصعيد. */
      if not p_dry then
        update os_item_calls set closed_at=now(), delivery_state='stopped_no_reply',
               note=coalesce(note,'')||' [stopped_no_reply: سقف محاولتين — مفيش رد بعد محاولتين @'||to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI')||'Z]'
         where id=r.id;

        /* 2027-01-02 (أمر main ٤:٥٨ص): قفل سقف المحاولتين يحرق إشارة النداء كمان. */
        update public.os_channel_signals set consumed_at = now()
         where from_ref = 'call:'||r.id::text and consumed_at is null;
        begin
          update pgos_issues set move_reason='موقوف — مفيش رد بعد محاولتين ('||to_char(now() at time zone 'Africa/Cairo','YYYY-MM-DD HH24:MI')||' القاهرة)'
           where identifier = r.issue_identifier and archived_at is null;
        exception when others then
          update os_item_calls set note=coalesce(note,'')||' [stop_note_on_item_failed: '||left(sqlerrm,120)||']' where id=r.id;
        end;
        if v_me is not null then
          insert into os_channel_messages(channel_id,author_name,body,source_ref)
          values (v_me,'اوس','تصعيد نهائي: '||r.issue_identifier||' — لين «'||r.fresh_lane||'» استنفدت ٣ محاولات. المستحق الأصلي '||
                 to_char(r.due_at at time zone 'UTC','YYYY-MM-DD HH24:MI')||'Z — البند مفتوح ومحتاج قرار المالك.',
                 'escalated_final:'||r.id::text);
        end if;
      end if;
      v_final := v_final + 1;
    elsif false then

    else
      if not p_dry then
        /* 2026-12-26 (أمر سند 3:52 م): نداء الرجوع مايتفتحش على لينة مش قابلة للنداء. */
        if not public.os_lane_callable(r.fresh_lane) then
          v_no_exec := v_no_exec + 1;
          continue;
        end if;
        select lc.channel_id into v_chan
          from os_lane_channel lc join os_channels ch on ch.id = lc.channel_id
         where coalesce(public.os_lane_resolve(lc.lane), lc.lane)
               = coalesce(public.os_lane_resolve(r.fresh_lane), r.fresh_lane)
           and lc.active
           and nullif(btrim(coalesce(ch.tg_chat_id,'')),'') is not null
         limit 1;
        -- لازم نقفل القديم الأول: فيه فهرس فريد على (issue_identifier) WHERE closed_at is null
        update os_item_calls set closed_at=now(), delivery_state='escalated', note=coalesce(note,'')||' [escalated: superseded by a new call at '||to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI')||'Z]' where id=r.id;

        /* 2027-01-02 (أمر main ٤:٥٥ص): قفل النداء لازم يحرق إشارته.
           قبل كده الإشارة كانت تفضل مفتوحة للأبد: بتعدّ في open_count، وأي ساحب
           يحرق دورة على نداء مقفول ويرجع call_already_closed. الـupdate ده بيتحمّل
           صفر صفوف (نداء مالهوش إشارة) من غير أي exception. */
        update public.os_channel_signals set consumed_at = now()
         where from_ref = 'call:'||r.id::text and consumed_at is null;
        v_new := null;
        insert into os_item_calls(issue_identifier,lane,owner_ref,call_kind,attempt_no,due_at,note,created_by)
        values (r.issue_identifier,r.fresh_lane,(select lc.owner_ref from os_lane_channel lc where coalesce(public.os_lane_resolve(lc.lane),lc.lane) = coalesce(public.os_lane_resolve(r.fresh_lane),r.fresh_lane) and lc.active limit 1),'return',r.attempt_no+1,
                /* 2026-12-31 (أمر main ١١:٠٨م): ميعاد الرجوع من وقت الإنشاء مش منسوخ من أول نداء في عمر البند
                   (كان بيدي ميعاد ١١ ديسمبر فبيتصعّد تاني في نفس الدورة). */
                now() + interval '2 hours',
                'رجوع: الموعد فات بلا دليل','os_calls_sweep')
        on conflict (issue_identifier) where closed_at is null do nothing
        returning id into v_new;
        if v_new is null then continue; end if;   -- مسار تاني فتح نداء لنفس البند في نفس اللحظة
        update os_item_calls set superseded_by=v_new where id=r.id;
        if v_chan is not null then
          insert into os_channel_messages(channel_id,author_name,body,source_ref)
          /* 2026-12-31 (أمر main): بند مالوش دليل معرّف مايتقالش عليه «بلا دليل». */
          values (v_chan,'اوس — نداء','رجوع: '||r.issue_identifier||' — '||
                 case when coalesce(r.evidence_check_kind,'none') = 'none'
                      then 'الموعد فات ومفيش رد.' else 'الموعد فات بلا دليل.' end||' محاولة '||(r.attempt_no+1)||
                 ' مستحقة '||to_char((now()+interval '2 hours') at time zone 'Africa/Cairo','YYYY-MM-DD HH24:MI')||' القاهرة.',
                 'return:'||v_new::text);
        else
          v_noreach := v_noreach + 1;
          v_unreach := v_unreach || (public.os_lane_reach(r.fresh_lane) || jsonb_build_object('issue', r.issue_identifier));
        end if;
      end if;
      v_ret := v_ret + 1;
    end if;
  end loop;
  -- (سند 2026-12-11 07:38 بند ١) التصعيد على السحب الميت: نداء واحد مجمّع للمنسّق في كل لفّة، مش نداء لكل بند.
  -- ٣٦٩ نداء مفتوح؛ لو كل بند ميت ولّد نداء، العلاج بيبقى هو المرض. رسالة واحدة + عدّاد، ومرة كل ٦ ساعات كحد أقصى.
  select count(*) into v_stale_pickup from public.v_os_calls_stale_pickup;
  if v_stale_pickup > 0 and not p_dry then
    select lc.channel_id into v_coord
      from public.os_lane_channel lc
     where public.os_lane_norm(lc.lane) = public.os_lane_norm('منسّق التشغيل') and lc.active
     limit 1;
    if v_coord is not null and not exists (
        select 1 from public.os_channel_messages m
         where m.channel_id = v_coord and m.source_ref like 'stale_pickup:%'
           and m.created_at > now() - interval '6 hours') then
      select coalesce(string_agg(x.issue_identifier, ' · ' order by x.picked_up_at), '') into v_ids
        from (select issue_identifier, picked_up_at from public.v_os_calls_stale_pickup order by picked_up_at limit 40) x;
      insert into public.os_channel_messages(channel_id, author_name, body, source_ref)
      values (v_coord, 'اوس',
              format('تصعيد مجمّع: %s نداء اتسحب من غير دليل ولا block وعدّى ٤٨ ساعة. الأقدم ٤٠: %s',
                     v_stale_pickup, v_ids),
              'stale_pickup:' || to_char(now() at time zone 'UTC','YYYY-MM-DD"T"HH24'));
      v_pickup_escalated := true;
    end if;
  end if;

  insert into os_write_log(id,tbl,row_id,row_ref,action,actor_name,screen,changed)
  values (gen_random_uuid(),'os_item_calls',null,'os_calls_sweep','update','cron:os_calls_sweep','os_calls_sweep',
          jsonb_build_object('returned',v_ret,'escalated',v_esc,'escalated_final',v_final,'dry',p_dry,
                             'never_delivered',v_undel,
                             'undelivered_reconciled',0,'undelivered_requeued',v_unsent,'delivery_pending',v_pending,'no_deliverable_channel',v_noreach,'no_executor_lane',v_no_exec,
                             'no_deliverable_channel_detail',v_unreach,
                             'stale_pickup',v_stale_pickup,'stale_pickup_escalated',v_pickup_escalated));
  return jsonb_build_object('ok',true,'returned',v_ret,'escalated',v_esc,'escalated_final',v_final,'dry',p_dry,
                            'never_delivered',v_undel,
                            'undelivered_reconciled',0,'undelivered_requeued',v_unsent,'delivery_pending',v_pending,'no_deliverable_channel',v_noreach,'no_executor_lane',v_no_exec,
                            'no_deliverable_channel_detail',v_unreach,
                            'stale_pickup',v_stale_pickup,'stale_pickup_escalated',v_pickup_escalated);
end $function$;
-- ١٢) إشارة النداء المفتوح ما تتحرقش من الترياج ولا تتعلّم stale
-- os_signal_triage كان بيحرق أي إشارة عمرها ٢٤ ساعة بذريعة «إخطار آلي» — وده كان هيخفي
-- نداء لسه مفتوح. os_lane_stale كان بيعلّمها stale فتختفي من inbox اللينة.
CREATE OR REPLACE FUNCTION public.os_signal_triage(p_dry boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  r record; v_reason text; v_done int := 0; v_age numeric;
begin
  perform set_config('os.actor_name','fn:os_signal_triage',true);
  for r in select s.* from os_channel_signals s
            where s.consumed_at is null and s.created_at < now() - interval '24 hours'
              /* 2027-01-02 (أمر main ٨:٢١ص): إشارة نداء لسه مفتوح مش «إخطار آلي» — ما تتحرقش.
                 من غير الشرط ده، أي نداء مالوش رد ٢٤ ساعة كان اختفى من inbox اللينة
                 واتكتب عليه «مفيش طلب تنفيذي» وهو طلب مفتوح. */
              and not (s.source = 'call'
                       and exists (select 1 from public.os_item_calls c
                                    where s.from_ref = 'call:'||c.id::text and c.closed_at is null))
            order by s.created_at asc
  loop
    v_age := round(extract(epoch from now() - r.created_at)/3600.0, 1);
    if r.source = 'lane_poke' then
      if r.created_at > now() - interval '48 hours' then
        continue;
      end if;
      v_reason := 'انتهت صلاحية تنبيه اللينة — ٤٨ ساعة بلا سحب';
    else
    v_reason := case
      when r.source = 'auto_dispatch' then 'إخطار إسناد آلي — البند موجود على البورد، مش طلب جديد'
      when r.source = 'idle_escalate' then 'تنبيه خط خامل — اتسجل وقتها، مش طلب'
      when r.source = 'pulse_restart' then 'طلب نبضة من محرك النبضات — بيتبعت من os_pulse_watch'
      when r.from_ref = 'بودي' then 'رسالة بودي القديمة (أكتر من ٤٨ ساعة) — مفيش طلب تنفيذي واضح فيها؛ اتقفلت بسبب مكتوب ومحتاجة قرار سند لو فيها طلب'
      else 'إخطار آلي — مفيش طلب تنفيذي' end;
    end if;
    if p_dry then v_done := v_done + 1; continue; end if;
    update os_channel_signals
       set consumed_at = now(), delivered_at = coalesce(delivered_at, now())
     where id = r.id and consumed_at is null;
    insert into os_write_log(tbl, row_id, row_ref, action, actor_name, screen, changed)
    values ('os_channel_signals', r.id, coalesce(r.target_ref, r.from_ref, '—'), 'update', 'fn:os_signal_triage', 'signal_triage',
            jsonb_build_object('reason', v_reason, 'source', r.source, 'from_ref', r.from_ref,
                               'target_ref', r.target_ref, 'age_hours', v_age,
                               'body_head', left(coalesce(r.body_head,''),120),
                               'rollback', format('update os_channel_signals set consumed_at = null where id = %L', r.id)));
    v_done := v_done + 1;
  end loop;
  return jsonb_build_object('consumed', v_done);
end $function$;

CREATE OR REPLACE FUNCTION public.os_lane_stale(p_ids uuid[])
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare n int;
begin
  if not public.os_is_service_caller() then raise exception 'service role only'; end if;
  /* 2027-01-02 (أمر main ٨:٢١ص): إشارة نداء لسه مفتوح ما تتعلّمش stale —
     النداء نفسه لسه محتاج رد، وإخفاؤه من الـinbox بيخلّي الشغل يختفي. */
  update os_channel_signals s set stale_at = now()
   where s.id = any(p_ids) and s.consumed_at is null and s.stale_at is null
     and not (s.source = 'call'
              and exists (select 1 from public.os_item_calls c
                           where s.from_ref = 'call:'||c.id::text and c.closed_at is null));
  get diagnostics n = row_count;
  return n;
end $function$;

-- ١٣) العرض مرة واحدة: presented_at على الإشارة + os_lane_wake ما يعرضش تاني إلا بعد الفوات
alter table public.os_channel_signals add column if not exists presented_at timestamptz;
alter table public.os_channel_signals add column if not exists present_count integer not null default 0;
CREATE OR REPLACE FUNCTION public.os_lane_wake(p_lane text, p_msgs integer DEFAULT 5, p_tasks integer DEFAULT 5)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with l as materialized (select * from public.v_os_lane where name = public.os_lane_require(p_lane) limit 1),
  /* 2026-12-31 (سند 9:17م): blocked بقى ظاهر ومتوسّم (is_blocked) وآخر الترتيب · candidate لسه مخفي ·
     ومعاه رقمين: open_tasks_total (الإجمالي) وopen_tasks_shown (الظاهر) + open_tasks_note.
  2026-12-31 (سند 9:12م): اللينة كانت شايفة ٦ من ١٥ — شرط (metric/sprint) كان بيخفي البنود اللي مش في سبرنت.
     اتشال، والربط بقى بالهوية (اسم اللينة + أسماؤها البديلة + owner_ref) مش بمطابقة اسم حرفية. */
  own as (select distinct o.owner_ref from public.os_lane_owner o, l
           where public.os_lane_norm(o.assignee_ref) = public.os_lane_norm(l.name)
              or public.os_lane_norm(o.owner_ref)    = public.os_lane_norm(l.name)),
  refs as (select public.os_lane_norm(x.ref) as nr from (
             select l.name as ref from l
             union select o.assignee_ref from public.os_lane_owner o where o.owner_ref in (select owner_ref from own)
             union select o.owner_ref   from public.os_lane_owner o where o.owner_ref in (select owner_ref from own)
             union select a.name        from public.os_lane_alias a where a.owner_ref in (select owner_ref from own)
             union select p.lane        from public.core_pulses p where p.owner_ref in (select owner_ref from own)
           ) x),
  cur as (select id, code from public.core_sprints where status='active' order by starts_at desc limit 1),
  pr as (select * from public.v_os_sprint_progress where is_current and scope='sprint' limit 1),
  sig as (select s.id::text as signal_id, coalesce(s.from_ref,'?') as from_ref, s.source, s.depth,
                 coalesce(s.body_head,'') as head, s.created_at as at
          from public.os_channel_signals s, l
          where s.channel_id = l.channel_id and s.consumed_at is null and s.stale_at is null
            /* 2027-01-02 (أمر main ٨:٢٤ص): العرض مرة واحدة لكل نداء لكل لينة.
               الجسر بيقرر «يعرض» من os_lane_wake بس (مابيقراش consumed_at بنفسه)، وبعد 0008
               الـack مابقاش يحرق — فمن غير الشرط ده نفس النداء كان هيتعرض كل دورة (spam).
               التكرار مسموح مرة واحدة بس بعد فوات الميعاد (presented_at أقدم من due_at). */
            and (s.presented_at is null
                 or (s.source = 'call'
                     and exists (select 1 from public.os_item_calls c
                                  where c.id::text = substr(s.from_ref, 6)
                                    and c.closed_at is null
                                    and c.due_at < now()
                                    and s.presented_at < c.due_at)))
          order by s.created_at limit 10),
  msg as (select coalesce(m.author_name,'?') as author,
                 left(regexp_replace(coalesce(m.body,''), E'[\n\r]+', ' ', 'g'),2000) as body,
                 m.created_at as at
          from public.os_channel_messages m, l
          where m.channel_id = l.channel_id
          order by m.created_at desc limit greatest(1, least(p_msgs, 20))),
  tsk as (select i.id, i.identifier, i.title as title, i.status_name, i.status_type, i.url,
                 i.sprint_id, sc.code as sprint_code, i.due_date, i.lane_status, i.unit_id, i.evidence_url, i.metric,
                 (i.status_type = 'blocked') as is_blocked,
                 (i.sprint_id is not null and i.sprint_id is distinct from (select id from cur)) as carried_over,
                 public.os_task_is_late(i.status_type, i.completed_at, i.due_date) as is_late,
                 public.os_task_is_open(i.status_type, i.completed_at) as is_open
          from public.pgos_issues i
          cross join l
          left join public.core_sprints sc on sc.id = i.sprint_id
          where i.archived_at is null and i.status_type in ('backlog','unstarted','started','blocked')
            and public.os_lane_norm(i.assignee_ref) in (select nr from refs)
          order by case i.status_type when 'started' then 0 when 'blocked' then 2 else 1 end, nullif(i.priority_value,0), i.created_at desc
          limit greatest(1, least(p_tasks, 20)))
  , cnt as (select count(*) as total,
                 count(*) filter (where i.status_type = 'blocked') as blocked
          from public.pgos_issues i
          cross join l
          where i.archived_at is null and i.status_type in ('backlog','unstarted','started','blocked')
            and public.os_lane_norm(i.assignee_ref) in (select nr from refs))
  select jsonb_build_object(
    'lane', (select name from l),
    'status', (select status from l),
    'status_note', (select status_note from l),
    'channel_id', (select channel_id from l),
    'last_activity_at', (select last_activity_at from l),
    'sprint', (select code from cur),
    'progress_pct', (select progress_pct from pr),
    'progress_total', (select total from pr),
    'progress_done', (select done from pr),
    'progress_definition', (select definition from pr),
    'open_count', (select count(*) from sig),
    'open_tasks', (select count(*) from tsk),
    'open_tasks_shown', (select count(*) from tsk),
    'open_tasks_total', (select total from cnt),
    'blocked_count', (select blocked from cnt),
    'open_tasks_note', case
        when (select total from cnt) > (select count(*) from tsk)
          then format('عندك %s بند شغال، بتشوف أول %s', (select total from cnt), (select count(*) from tsk))
        else format('عندك %s بند شغال، كلهم ظاهرين', (select total from cnt)) end,
    'open_signals', coalesce((select jsonb_agg(to_jsonb(sig)) from sig), '[]'::jsonb),
    'tasks', coalesce((select jsonb_agg(to_jsonb(tsk)) from tsk), '[]'::jsonb),
    'recent', coalesce((select jsonb_agg(to_jsonb(msg)) from msg), '[]'::jsonb)
  )
$function$;


-- ١٠ب) تسجيل فاعل الساحب — الـwrite_log بيرفض فاعل مش مسجّل
insert into public.os_system_actors(name, purpose, created_by)
select 'os_lane_pull_cycle', 'الساحب الواحد لكل اللينات — يوصّل النداء لسطح اللينة ويسجّل التسليم', 'pgos-core-build'
where not exists (select 1 from public.os_system_actors where name = 'os_lane_pull_cycle');

-- ١٠ج) فحص صحة كرون الساحب — لو اتغيّر أو وقف، ده خلل مش صدفة
create or replace function public.os_lane_puller_health()
returns jsonb
language sql
stable
security definer
set search_path to 'public'
as $fn$
  select jsonb_build_object(
    'job_exists',  exists (select 1 from cron.job where jobname = 'os_lane_pull_cycle'),
    'job_active',  exists (select 1 from cron.job where jobname = 'os_lane_pull_cycle' and active),
    'job_ids',     (select jsonb_agg(jobid order by jobid) from cron.job where jobname = 'os_lane_pull_cycle'),
    'schedule',    (select max(schedule) from cron.job where jobname = 'os_lane_pull_cycle'),
    'last_run',    (select jsonb_build_object('jobid', d.jobid, 'runid', d.runid, 'status', d.status, 'start_time', d.start_time)
                      from cron.job_run_details d join cron.job j on j.jobid = d.jobid
                     where j.jobname = 'os_lane_pull_cycle' order by d.start_time desc limit 1),
    'last_success_at', (select max(d.start_time) from cron.job_run_details d join cron.job j on j.jobid = d.jobid
                         where j.jobname = 'os_lane_pull_cycle' and d.status = 'succeeded'),
    'stale_minutes', (select round(extract(epoch from (now() - max(d.start_time)))/60.0, 1)
                        from cron.job_run_details d join cron.job j on j.jobid = d.jobid
                       where j.jobname = 'os_lane_pull_cycle'),
    'healthy', (exists (select 1 from cron.job where jobname = 'os_lane_pull_cycle' and active)
                and coalesce((select max(d.start_time) from cron.job_run_details d join cron.job j on j.jobid = d.jobid
                               where j.jobname = 'os_lane_pull_cycle') > now() - interval '45 minutes', false)));
$fn$;

-- ١١) كرون واحد لكل اللينات
do $cron$
declare v_id bigint;
begin
  /* 2027-01-02 (أمر main ١٠:٠٥ص): إعادة تطبيق الملف كانت بتشيل الجدولة وتعمل واحدة جديدة،
     فمعرّف الكرون بيتغيّر (128 → 129 → 130) من غير سبب. بقى: لو موجود نصلّحه في مكانه. */
  select jobid into v_id from cron.job where jobname = 'os_lane_pull_cycle' order by jobid limit 1;
  if v_id is not null then
    update cron.job set schedule = '*/15 * * * *', active = true where jobid = v_id;
    return;
  end if;
  perform cron.schedule('os_lane_pull_cycle', '*/15 * * * *',
    $cmd$select set_config('os.agent_ref','agent:system:os_lane_pull_cycle',true);
          select set_config('os.actor_name','cron:os_lane_pull_cycle',true);
          select set_config('os.actor_kind','agent',true);
          select public.os_lane_pull_cycle(false);$cmd$);
end $cron$;

commit;
