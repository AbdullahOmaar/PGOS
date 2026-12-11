-- 0146_db_verification_evidence_url.sql
-- مسودة — مش مطبقة على قاعدة اوس. التطبيق بيتنسق مع سند.
--
-- المشكلة: بوابة الإقفال (os_issue_stamp) بترفض أي evidence_url مش لينك شغال متفحص 200.
-- ده مقياس مناسب لتغيير واجهة، لكن تغيير قاعدة مفيش ليه لينك. فبند اتسجّل عليه evidence_url
-- بشكل لينك كوميت (١٠ بنود، منهم ٥ على ريبو pgos-site) بيقفل مستحيل حتى بمسار db_verification،
-- لأن المسار مكانش بيمسح/يستبدل اللينك القديم.
--
-- الإصلاح (شروط سند 2026-12-11 13:26):
--  ١) الاستبدال في مسار db_verification بس، وبعد نجاح الفحص. المسار العادي (لينك متفحص 200) زي ما هو.
--  ٢) اللينك القديم بيتسجل على صف البند في raw_data.evidence_url_replaced مع اسم الفحص والـdigest
--     والفاعل والوقت — من غير الأثر ده الاستبدال يبقى تزوير مسموح.
--  ٣) os_issue_stamp بيقبل شكل واحد بس لـdb_verification: 'dbcheck:<code>:<digest>'.
--     أي لينك تاني على بند db_verification بيفضل مرفوض.
--
-- الدالتين معاد كتابتهما كاملتين (CREATE OR REPLACE) — مفيش طريقة تعدّل جسم دالة في Postgres
-- غير كده. النص مطابق للحيّ ما عدا التعديلين المذكورين (شوف الdiff في وصف الـPR).
--
-- الحالة: متحققتش بالتشغيل. service_role مالوش CREATE على schema public، فالهجرة متجربتش على القاعدة.
-- التحقق اللي تم: parse_sql على الملف كله، parse_plpgsql على os_issue_stamp، وdiff مقابل الحيّ.

CREATE OR REPLACE FUNCTION public.os_issue_close_with_evidence(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_id    text := nullif(btrim(coalesce(p->>'identifier','')), '');
  v_url   text := nullif(btrim(coalesce(p->>'evidence_url','')), '');
  v_note  text := nullif(btrim(coalesce(p->>'evidence_note','')), '');
  v_code  text := nullif(btrim(coalesce(p->>'code_ref','')), '');
  v_kind  text := nullif(btrim(coalesce(p->>'evidence_kind','')), '');
  /* عقد النداء (سند 2026-12-11 09:23): الـsha بييجي من p->>'commit_sha' أو p->>'code_ref'
     والاتنين بيتكتبوا في العمود code_ref. مفيش عمود اسمه commit_sha على pgos_issues —
     هو مفتاح في الـpayload بس، والـtrigger os_issue_evidence_required بيقرا new.code_ref. */
  v_commit text := nullif(btrim(coalesce(p->>'commit_sha', p->>'code_ref','')), '');
  v_http  integer := nullif(btrim(coalesce(p->>'evidence_http_status','')), '')::int;
  v_chk   timestamptz := coalesce(nullif(btrim(coalesce(p->>'evidence_checked_at','')),'')::timestamptz, now());
  v_actor text;
  v_msg text;
  v_shape jsonb; v_row public.pgos_issues%rowtype; v_hash text; v_verified integer;
  v_rec jsonb; v_after_read text; v_after_read_at timestamptz;
  v_req bigint;
  v_old_url text;
begin
  /* 2026-12-11 (سند 04:12): الاسم من السيرفر مش من العميل — p->>'actor' بيتجاهل. */
  select coalesce(nullif(btrim(pp.display_name),''), pp.email) into v_actor
    from public.perm_people pp where pp.auth_uid = auth.uid() limit 1;
  if v_actor is null then
    v_actor := nullif(btrim(current_setting('os.actor_name', true)),'');
  end if;
  /* مسار الإقفال الواحد (سند 2026-12-11 00:35). الهوية من توكن لينة أو جلسة إنسان أو جلسة إدارية صريحة. */
  if auth.uid() is null
     and nullif(btrim(coalesce(p->>'token','')),'') is null
     and coalesce(current_setting('os.system_write', true), '') <> 'on' then
    return jsonb_build_object('ok',false,'error','token_required',
      'message','الإقفال محتاج توكن لينة أو جلسة إنسان أو جلسة إدارية — مفيش إقفال باسم مجهول.');
  end if;
  if nullif(btrim(coalesce(p->>'token','')),'') is not null then
    perform public.os_system_write(p->>'token');
    v_actor := coalesce(nullif(btrim(current_setting('os.actor_name', true)),''), v_actor);
  end if;
  perform set_config('os.system_write','on',true);
  if v_id is null then return jsonb_build_object('ok',false,'error','identifier_required'); end if;

  /* (سند 2026-12-11 03:48 بند ٤) نوع دليل db_verification: الاستعلام من قايمة مسجلة (os_db_check)،
     والبوابة هي اللي بتشغّله بنفسها وقت الإقفال — ممنوع نص SQL جاي من البند. */
  if v_url is null and v_kind = 'db_verification' then
    declare
      v_check text := nullif(btrim(coalesce(p->>'db_check_code', p->>'code_ref', '')), '');
      v_fresh jsonb;
      v_rec public.os_evidence%rowtype;
    begin
      if v_check is null then
        return jsonb_build_object('ok',false,'error','db_check_code_required',
          'message','db_verification بياخد كود استعلام من os_db_check — مفيش نص SQL حر.');
      end if;
      if not exists (select 1 from public.os_db_check c where c.code = v_check and c.active) then
        return jsonb_build_object('ok',false,'error','db_check_unknown','code',v_check,
          'message','الكود «' || v_check || '» مش في قايمة الاستعلامات المسجلة.');
      end if;
      if length(btrim(coalesce(v_note,''))) < 20 then
        return jsonb_build_object('ok',false,'error','db_verification_needs_note',
          'message','إقفال بـdb_verification محتاج ملاحظة مكتوبة (٢٠ حرف) تقول الاستعلام بيثبت إيه.');
      end if;
      v_fresh := public.os_db_check_run(v_check);
      if not coalesce((v_fresh->>'ok')::boolean,false) then return v_fresh; end if;
      select * into v_rec from public.os_evidence e
        where e.kind = 'db_verification' and e.ref = v_check
          and e.meta->>'digest' = v_fresh->>'digest'
        order by e.created_at desc limit 1;
      if not found then
        return jsonb_build_object('ok',false,'error','db_verification_mismatch',
          'message','نتيجة الاستعلام دلوقتي مش زي اللي مسجلة — الإقفال مرفوض.',
          'fresh', v_fresh,
          'recorded', (select e.meta from public.os_evidence e
                        where e.kind = 'db_verification' and e.ref = v_check
                        order by e.created_at desc limit 1));
      end if;
      /* (سند 2026-12-11 03:57) التقادم مش عقبة: البوابة شغّلت الاستعلام دلوقتي وطلع نفس البصمة،
         فالنتيجة متأكدة الآن — بنجدّد الصف بدل ما نرفض. الرفض كان هيخلي الناس تتحايل على القاعدة. */
      if v_rec.checked_at is null or v_rec.checked_at < now() - interval '24 hours' then
        update public.os_evidence
           set checked_at = now(),
               meta = meta || jsonb_build_object('refreshed_at', now(), 'refreshed_by', v_actor,
                                                 'previous_checked_at', v_rec.checked_at)
         where id = v_rec.id;
        v_rec.checked_at := now();
      end if;
      if exists (select 1 from public.pgos_issues i
                  where i.identifier <> v_id
                    and i.status_type = 'completed'
                    and i.evidence_source = 'db_verification'
                    and i.evidence_hash = v_fresh->>'digest'
                    and i.evidence_ref like v_check || '%') then
        return jsonb_build_object('ok',false,'error','duplicate_evidence',
          'message','نفس الاستعلام بنفس النتيجة اتستخدم في إقفال بند تاني — الدليل مش ملك البند ده.');
      end if;
      
      /* (سند 2026-12-11 05:43) الباب العام بقى allowlist — الكتابة دي بتسمّي مسارها. */
      perform set_config('os.close_evidence_move','on',true);
      /* (سند 2026-12-11 13:26) مسار db_verification بيستبدل evidence_url بلينك الفحص نفسه.
         بنقرا القديم قبل الكتابة عشان الأثر يفضل على صف البند. */
      select nullif(btrim(evidence_url),'') into v_old_url
        from public.pgos_issues where identifier = v_id;
update public.pgos_issues
         set status_name = 'Done', status_type = 'completed', lane_status = 'done',
             completed_at = now(), closed_at = now(),
             evidence_source = 'db_verification',
             evidence_ref = v_check || ' — ' || (v_fresh->>'digest'),
             /* 2026-12-11 (سند 06:45): os_issue_stamp سطر 149 بيطلب code_ref = كود مسجّل في os_db_check،
                والفرع ده مكانش بيكتبه فالإقفال كان بيترفض دايمًا. السطر ده بس. */
             code_ref = v_check,
             /* (سند 2026-12-11 13:26) الاستبدال هنا بس، وبعد نجاح الفحص: اللينك بقى
                'dbcheck:<code>:<digest>' بدل لينك كود مكانش دليل قاعدة.
                المسار العادي (لينك متفحص 200) مش بيتغير. */
             evidence_url = 'dbcheck:' || v_check || ':' || (v_fresh->>'digest'),
             raw_data = coalesce(raw_data,'{}'::jsonb)
                        || case when v_old_url is null then '{}'::jsonb else
                             jsonb_build_object('evidence_url_replaced', jsonb_build_object(
                               'old', v_old_url,
                               'new', 'dbcheck:' || v_check || ':' || (v_fresh->>'digest'),
                               'check', v_check,
                               'digest', v_fresh->>'digest',
                               'at', now(),
                               'by', v_actor,
                               'why', 'مسار db_verification: الدليل بقى الفحص المسجّل نفسه — اللينك القديم مكانش دليل قاعدة'))
                           end,
             evidence_hash = v_fresh->>'digest',
             evidence_note = v_note,
             evidence_at = now(), evidence_checked_at = now(),
             updated_at = now()
       where identifier = v_id and status_type <> 'completed';
      perform set_config('os.close_evidence_move','off',true);
      if not found then return jsonb_build_object('ok',false,'error','already_completed','identifier',v_id); end if;
      insert into public.os_write_log(id,tbl,row_id,row_ref,action,actor_name,screen,changed,created_at)
      values (gen_random_uuid(),'pgos_issues',null,v_id,'update',v_actor,'os:evidence:close:db_verification',
        jsonb_build_object('evidence_kind','db_verification','db_check',v_check,
                           'digest',v_fresh->>'digest','row_count',v_fresh->>'row_count','note',v_note), now());
      return jsonb_build_object('ok',true,'identifier',v_id,'status','Done',
        'evidence_kind','db_verification','db_check',v_check,'digest',v_fresh->>'digest');
    end;
  end if;
  /* (سند 2026-12-11 00:54) مسار evidence_kind='config_change': إصلاح إعداد مالوش لينك.
     الدليل = ملاحظة مكتوبة + صف في os_write_log بنفس البند وبنفس الفاعل خلال ٢٤ ساعة.
     ده نوع دليل مختلف، مش غياب دليل. أي نوع تاني بيفضل محتاج لينك. */
  if v_url is null then
    if v_kind in ('config_change','code_change') then
      if length(btrim(coalesce(v_note,''))) < 20 then
        return jsonb_build_object('ok',false,'error','config_change_needs_note',
          'message','إقفال تغيير إعداد محتاج ملاحظة مكتوبة (٢٠ حرف على الأقل) تقول إيه اللي اتغيّر.');
      end if;
      /* (سند 2026-12-11 06:08) شرط واحد موحّد: نفس شرط os_issue_stamp بالحرف —
         صف pgos_records نوعه config_change فيه before/after ومربوط بالبند خلال ٢٤ ساعة.
         صف os_write_log على البند نفسه مش دليل، وشال من هنا. */
      if v_kind = 'config_change' then
        select r.metadata into v_rec
          from public.pgos_records r
         where r.kind = 'config_change'
           and r.created_at > now() - interval '24 hours'
           and coalesce(r.metadata->>'row_ref', r.source_ref) = v_id
           and nullif(btrim(r.metadata->>'before'),'') is not null
           and nullif(btrim(r.metadata->>'after'),'')  is not null
           and (r.metadata->>'before') is distinct from (r.metadata->>'after')
         order by r.created_at desc limit 1;
        if v_rec is null then
          return jsonb_build_object('ok',false,'error','config_change_needs_record',
            'message','إقفال تغيير إعداد محتاج صف pgos_records نوعه config_change فيه before و after ومربوط برقم البند خلال آخر ٢٤ ساعة — نفس شرط الحارس بالحرف.');
        end if;
      else
        if not exists (select 1 from public.os_write_log w
                        where w.row_ref = v_id and w.actor_name = v_actor
                          and w.created_at > now() - interval '24 hours') then
          return jsonb_build_object('ok',false,'error', v_kind || '_needs_log_row',
            'message','مفيش صف في os_write_log بنفس البند وبنفس الفاعل خلال آخر ٢٤ ساعة — مفيش دليل على التغيير.');
        end if;
      end if;
      /* (سند 2026-12-11 06:08) القراءة بعد التغيير: القيمة اللي اتقرأت من النظام بعد التغيير
         ووقت القراءة. بتتسجّل مع الإقفال، ومش شرط بيمنع الإقفال. */
      if v_kind = 'config_change' then
        v_after_read := nullif(btrim(coalesce(v_rec->>'after_read','')),'');
        if (v_rec->>'after_read_at') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}' then
          v_after_read_at := (v_rec->>'after_read_at')::timestamptz;
        end if;
      end if;
      /* (سند 2026-12-11 09:21) مسارين للدليل: code_ref/commit_sha بيطابق sha، أو كوميت واحد
         بيسّم البند ومتحقق إنه على main. الفحص واحد في os_code_evidence_check. */
      if v_kind = 'code_change' then
        v_msg := public.os_code_evidence_check(v_id, v_commit);
        if v_msg is not null then
          return jsonb_build_object('ok',false,'error','code_change_evidence_rejected','message',v_msg);
        end if;
      end if;
      
      /* (سند 2026-12-11 05:43) الباب العام بقى allowlist — الكتابة دي بتسمّي مسارها. */
      perform set_config('os.close_evidence_move','on',true);
update public.pgos_issues
         set status_name = 'Done', status_type = 'completed',
             lane_status = 'done',
             completed_at = now(), closed_at = now(),
             evidence_note = v_note, evidence_source = v_kind,
             evidence_ref = v_kind || ' — ' || coalesce(v_commit, v_actor),
             code_ref = coalesce(v_commit, code_ref),
             evidence_at = now(), evidence_checked_at = now(), updated_at = now()
       where identifier = v_id and status_type <> 'completed';
      perform set_config('os.close_evidence_move','off',true);
      if not found then return jsonb_build_object('ok',false,'error','already_completed','identifier',v_id); end if;
      insert into public.os_write_log(id, tbl, row_id, row_ref, action, actor_name, screen, changed, created_at)
      values (gen_random_uuid(),'pgos_issues',null,v_id,'update',v_actor,'os:evidence:close:config_change',
        jsonb_build_object('evidence_kind',v_kind,'note',v_note,'commit',v_commit,
                           'record_before',v_rec->>'before','record_after',v_rec->>'after',
                           'after_read',v_after_read,'after_read_at',v_after_read_at,
                           'after_read_present', v_after_read is not null and v_after_read_at is not null), now());
      return jsonb_build_object('ok',true,'identifier',v_id,'status','Done','evidence_kind',v_kind,'commit',v_commit,
        'after_read',v_after_read,'after_read_at',v_after_read_at,
        'after_read_present', (v_after_read is not null and v_after_read_at is not null),
        'warning', case when v_kind = 'config_change' and (v_after_read is null or v_after_read_at is null)
                        then 'after_read_missing: الإقفال عدّى، بس مفيش قراءة بعد التغيير مسجّلة في صف السجل.' end);
    end if;
    return jsonb_build_object('ok',false,'error','evidence_url_required','message','مفيش إقفال من غير لينك دليل (إلا config_change بملاحظة + صف سجل).');
  end if;
  v_shape := public.os_evidence_check_shape(v_url);
  if not coalesce((v_shape->>'ok')::boolean,false) then
    return jsonb_build_object('ok',false,'error','evidence_url_rejected','detail',v_shape);
  end if;
  if v_code is not null and v_kind <> 'code_change' and v_code !~* '^https?://[a-z0-9.-]+\.[a-z]{2,}' then
    return jsonb_build_object('ok',false,'error','code_ref_invalid');
  end if;
  select * into v_row from public.pgos_issues where identifier = v_id for update;
  if not found then return jsonb_build_object('ok',false,'error','issue_not_found','identifier',v_id); end if;
  if v_row.status_type = 'completed' then
    return jsonb_build_object('ok',false,'error','already_completed','identifier',v_id);
  end if;
  v_hash := md5(v_url);
  perform set_config('os.actor_name', v_actor, true);
  /* 2026-12-11 (سند 04:00) الحارس الجديد بيرفض system_write بلا agent_ref مسمّى.
     الشاشة بتعرّف نفسها: جلسة بشرية = human:<owner>، غير كده = screen:<screen>. */
  /* 2026-12-11 (سند 04:07): التصنيف من perm_people.kind مش من وجود جلسة —
     وكيل مسجّل في perm_people لازم يتسجل agent:، مش human:. */
  perform set_config('os.agent_ref', coalesce((
    select case when pp.kind = 'human' then 'human:' || coalesce(lo.owner_ref,'unmapped')
                else 'agent:' || coalesce(lo.owner_ref, lower(split_part(coalesce(pp.email,''),'@',1)), 'unmapped') end
      from public.perm_people pp
      left join public.os_lane_owner lo on lo.assignee_ref = coalesce(pp.display_name, pp.email)
     where pp.auth_uid = auth.uid() limit 1), 'screen:os:close:evidence'), true);
  /* حارس (أ) — قرار سند 2026-12-11 00:21. الإنسان مستثنى (سند 00:23).
     ملاحظة: evidence_hash فريد على مستوى الجدول، فمش بيتحط هنا — بيتحط عند الإقفال بس. */
  if auth.uid() is null
     and not public.os_is_ceo()
     and coalesce(current_setting('os.admin_close', true), '') <> 'on' then
    /* الحارس: الرقم من فحصنا المستقل على نفس اللينك، مش من البايلود (سند 00:35).
       البايلود كان يقدر يقول evidence_http_status=200 على لينك ميت ويعدّي. */
    v_verified := case when v_row.evidence_url is not distinct from v_url
                       then v_row.evidence_http_status end;
    if v_verified is distinct from 200 then
      v_req := public.os_evidence_queue(v_url);
      
      /* (سند 2026-12-11 05:43) الباب العام بقى allowlist — الكتابة دي بتسمّي مسارها. */
      perform set_config('os.close_evidence_move','on',true);
update public.pgos_issues
         set evidence_url = v_url,
             evidence_at = now(),
             evidence_queued_at = now(),
             evidence_req_id = v_req,
             evidence_http_status = null,
             evidence_checked_at = null,
             updated_at = now()
       where id = v_row.id;
      perform set_config('os.close_evidence_move','off',true);
      return jsonb_build_object(
        'ok', false, 'error', 'evidence_not_verified',
        'http_status', v_verified, 'identifier', v_id,
        'message', 'مفيش إقفال قبل ما الفحص المستقل يرجع 200. اتسجل اللينك واتطلب الفحص — البند فاضل مفتوح. سجّل عائق بالكود ده وارجع اقفل بعد ما الفحص يخلص.');
    end if;
    v_http := v_verified;
  end if;

  begin
    
    /* (سند 2026-12-11 05:43) الباب العام بقى allowlist — الكتابة دي بتسمّي مسارها. */
    perform set_config('os.close_evidence_move','on',true);
update public.pgos_issues
       set status_name = 'Done', status_type = 'completed',
             lane_status = 'done',
           completed_at = now(), closed_at = now(),
           evidence_url = v_url,
           evidence_ref = coalesce(v_note, v_actor || ' — لينك'),
           evidence_at = now(), evidence_hash = v_hash,
           evidence_http_status = coalesce(v_http, evidence_http_status),
           evidence_checked_at = v_chk,
           code_ref = coalesce(v_code, code_ref),
           updated_at = now()
     where id = v_row.id;
    perform set_config('os.close_evidence_move','off',true);
  exception when unique_violation then
    return jsonb_build_object('ok',false,'error','duplicate_evidence','message','نفس لينك الدليل مسجّل على بند تاني');
  end;
  insert into public.os_write_log(id, tbl, row_id, row_ref, action, actor_name, screen, changed, created_at)
  values (gen_random_uuid(),'pgos_issues',v_row.id::text,v_id,'update',v_actor,'os:evidence:close',
    jsonb_build_object('via','خانة الدليل في صفحة البند','evidence_url',v_url,'from',v_row.status_name,'to','Done','code_ref',v_code), now());
  return jsonb_build_object('ok',true,'identifier',v_id,'status','Done','evidence_url',v_url,'evidence_http_status',v_http);
end $function$;

CREATE OR REPLACE FUNCTION public.os_issue_stamp()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$

declare
  v_ev jsonb;
  v_msg text;
begin
  -- (سند 2026-12-11 09:24) مرجع patch: محلي مستحيل يتحقق على origin — مرفوض من وقت الكتابة.
  if new.code_ref is not null and btrim(new.code_ref) ilike 'patch:%' then
    raise exception 'code_ref_patch_prefix_rejected: code_ref بشكل patch: مستحيل يتحقق على origin — سجّل sha الكوميت أو null.' using errcode = '23514';
  end if;
  -- الاستثناء: مفيش كتابة على البنود من غير فاعل معروف.
  -- جلسة مستخدم: الفاعل معروف من auth.uid() — ناخده تلقائيًا لو مش متظبط.
  if auth.uid() is not null then
    if nullif(btrim(coalesce(current_setting('os.actor_name', true), '')), '') is null then
      perform set_config('os.actor_name',
        coalesce((select coalesce(p.display_name, p.email) from public.perm_people p
                   where p.auth_uid = auth.uid() limit 1), 'user:' || auth.uid()::text),
        true);
    end if;
  -- service_role / SQL من غير جلسة مستخدم: لازم يسمّي نفسه. مفيش اسم = مفيش تدقيق = مرفوض.
  elsif nullif(btrim(coalesce(current_setting('os.actor_name', true), '')), '') is null
        and coalesce(current_setting('os.lane_queue_sweep', true), '') <> 'on' then
    raise exception 'write_needs_actor: الكتابة محتاجة اسم الفاعل — ظبط os.actor_name الأول (select set_config(''os.actor_name'',''<اسمك>'',false))، أو اكتب من جلسة مستخدم مسجّلة.' using errcode = '42501';
  end if;
  if tg_op = 'INSERT' then
    new.blocked_at := case when new.status_type = 'blocked' then coalesce(new.blocked_at, now()) else null end;
    new.last_moved_at := coalesce(new.last_moved_at, now());
    if new.status_type = 'started' and new.started_at is null then new.started_at := now(); end if;
    if new.status_type = 'completed' then
      if coalesce(current_setting('os.admin_close', true), '') = 'on' then
        if length(btrim(coalesce(new.evidence_note,''))) < 10 then
          raise exception 'admin_close_needs_reason: الإغلاق الإداري محتاج سبب مكتوب (١٠ حروف على الأقل).' using errcode = '23514';
        end if;
      elsif length(btrim(coalesce(new.evidence_ref,''))) < 4 then
        raise exception 'task_done_needs_evidence' using errcode = '23514';
      end if;
      if not public.os_is_ceo()
         and coalesce(current_setting('os.admin_close', true), '') <> 'on'
         and coalesce(btrim(new.evidence_source), '') <> 'teacher_app'
         and not exists (select 1 from public.os_issue_evidence_link l join public.os_evidence e on e.id=l.evidence_id
                          where l.issue_id=new.id and e.kind in ('github_pr','qa_session')
                            and length(btrim(coalesce(l.qa_verdict,''))) >= 20
                            and (e.kind <> 'github_pr' or e.merged_at is not null)) then
        /* (سند 2026-12-11 00:54) نوعين دليل بس: لينك متفحص 200، أو config_change بملاحظة + صف سجل.
           مفيش دليل = مرفوض. */
        /* (سند 2026-12-11 13:26) مسار db_verification بيقبل evidence_url بشكل واحد بس:
           'dbcheck:<code_ref>:<evidence_hash>'. أي لينك تاني على بند db_verification مرفوض زي الأول. */
        if coalesce(btrim(new.evidence_source),'') = 'db_verification'
           and (new.evidence_url is null
                or new.evidence_url = 'dbcheck:' || coalesce(btrim(new.code_ref),'')
                                        || ':' || coalesce(btrim(new.evidence_hash),'')) then
          if nullif(btrim(coalesce(new.evidence_hash,'')),'') is null then
            raise exception 'db_verification_needs_digest: إقفال db_verification محتاج بصمة نتيجة الاستعلام (evidence_hash).' using errcode = '23514';
          end if;
          if length(btrim(coalesce(new.evidence_note,''))) < 20 then
            raise exception 'db_verification_needs_note: إقفال db_verification محتاج ملاحظة مكتوبة (٢٠ حرف على الأقل) تقول الاستعلام بيثبت إيه.' using errcode = '23514';
          end if;
          if new.evidence_checked_at is null or new.evidence_checked_at < now() - interval '24 hours' then
            raise exception 'db_verification_stale: نتيجة الاستعلام المسجلة أقدم من ٢٤ ساعة — سجّلها تاني.' using errcode = '23514';
          end if;
          /* (سند 2026-12-11 06:10) قاعدة جديدة: بند db_verification من غير كود فحص مسجّل
             بيتعاد من الصفر مايتقفلش. البنود اللي اتقفلت قبل القاعدة مسيبة زي ما هي (TG_OP). */
          if (tg_op = 'INSERT' or old.status_type is distinct from 'completed') then
            if not exists (select 1 from public.os_db_check c where c.code = new.code_ref and c.active) then
              raise exception 'db_verification_needs_code: إقفال db_verification محتاج code_ref لفحص مسجّل وشغّال في os_db_check (الفحص اللي بيتعاد من الصفر) — «%» مش موجود.', coalesce(new.code_ref,'(فاضي)') using errcode = '23514';
            end if;
          end if;
        elsif coalesce(btrim(new.evidence_source),'') in ('config_change','code_change') and new.evidence_url is null then
          if length(btrim(coalesce(new.evidence_note,''))) < 20 then
            raise exception 'config_change_needs_note: إقفال تغيير إعداد محتاج ملاحظة مكتوبة (٢٠ حرف على الأقل).' using errcode = '23514';
          end if;
          if coalesce(btrim(new.evidence_source),'') = 'config_change' then
            /* (سند 2026-12-11 03:45) إقفال تغيير إعداد محتاج صف pgos_records فيه قبل/بعد
               ومربوط برقم البند — صف سجل الحركة على البند نفسه مش دليل. */
            if not exists (
              select 1 from public.pgos_records r
               where r.kind = 'config_change'
                 and r.created_at > now() - interval '24 hours'
                 and coalesce(r.metadata->>'row_ref', r.source_ref) = new.identifier
                 and nullif(btrim(r.metadata->>'before'),'') is not null
                 and nullif(btrim(r.metadata->>'after'),'')  is not null
                 and (r.metadata->>'before') is distinct from (r.metadata->>'after')
            ) then
              raise exception 'config_change_needs_record: إقفال تغيير إعداد محتاج صف pgos_records نوعه config_change فيه before و after ومربوط برقم البند (row_ref) خلال آخر ٢٤ ساعة.' using errcode = '23514';
            end if;
          end if;
          if coalesce(btrim(new.evidence_source),'') = 'code_change' then
            v_msg := public.os_code_evidence_check(new.identifier, new.code_ref);
            if v_msg is not null then
              raise exception '%', v_msg using errcode = '23514';
            end if;
          end if;
        elsif new.evidence_url is not null then
          v_ev := public.os_evidence_check_shape(new.evidence_url);
          if not coalesce((v_ev->>'ok')::boolean, false) then
            raise exception 'invalid_evidence_url: % (اللينك: %)', coalesce(v_ev->>'why','مفيش فحص'), coalesce(new.evidence_url,'<فاضي>') using errcode = '23514';
          end if;
          /* الفرع الافتراضي كمان: لينك دليل من غير 200 مسجّل من فحصنا = مفيش إقفال.
             ملاحظة files.instinct.com (سند 00:35 بند ٣): النطاق ده بيرد 200 على أي مسار،
             فأي دليل عليه لازم يعدّي على سند بعينه قبل الإقفال — الـ200 لوحده مش كفاية هناك. */
          if coalesce(new.evidence_http_status, 0) <> 200 then
            raise exception 'evidence_not_verified_direct: الإقفال بلينك محتاج 200 مسجّل من الفحص المستقل على نفس اللينك (المسجّل: %). استخدم os_issue_close_with_evidence.',
              coalesce(new.evidence_http_status::text, 'مفيش فحص') using errcode = '23514';
          end if;
        else
          raise exception 'evidence_required: مفيش إقفال من غير دليل — لينك متفحص 200 أو config_change بملاحظة وصف سجل.' using errcode = '23514';
        end if;
      end if;
      if coalesce(btrim(new.evidence_source), '') = 'teacher_app'
         and btrim(coalesce(new.evidence_ref, '')) !~ '^[A-Za-z0-9_.:-]{6,}$' then
        raise exception 'teacher_app_ref_needed: دليل تطبيق المدرس محتاج معرف الصف بصيغة <project>:<row_id>' using errcode = '23514';
      end if;
      if false then
      end if;
    end if;
    return new;
  end if;
  if new.status_type is distinct from old.status_type then
    if old.status_type = 'completed' and new.status_type is distinct from 'completed'
       and coalesce(current_setting('os.lane_queue_sweep', true), '') <> 'on'
       and auth.uid() is null
       and nullif(btrim(current_setting('os.actor_name', true)), '') is null then
      raise exception 'reopen_needs_actor: رجوع بند «خلصت» لحالة تانية محتاج فاعل معروف — اضبط os.actor_name في الجلسة أو اكتب من جلسة مستخدم. الحالة الحالية: % -> %', old.status_type, new.status_type using errcode = '42501';
    end if;
    new.last_moved_at := now();
    new.blocked_at := case when new.status_type = 'blocked' then now() else null end;
    if new.status_type = 'started' and new.started_at is null then new.started_at := coalesce(old.started_at, now()); end if;
    if new.status_type = 'completed' and old.status_type is distinct from 'completed' then
      if coalesce(current_setting('os.admin_close', true), '') = 'on' then
        if length(btrim(coalesce(new.evidence_note,''))) < 10 then
          raise exception 'admin_close_needs_reason: الإغلاق الإداري محتاج سبب مكتوب (١٠ حروف على الأقل).' using errcode = '23514';
        end if;
      elsif length(btrim(coalesce(new.evidence_ref,''))) < 4 then
        raise exception 'task_done_needs_evidence' using errcode = '23514';
      end if;
      if not public.os_is_ceo()
         and coalesce(current_setting('os.lane_queue_sweep', true), '') <> 'on'
         and coalesce(current_setting('os.admin_close', true), '') <> 'on'          and coalesce(btrim(new.evidence_source), '') <> 'teacher_app'
         and not exists (select 1 from public.os_issue_evidence_link l join public.os_evidence e on e.id=l.evidence_id
                          where l.issue_id=new.id and e.kind in ('github_pr','qa_session')
                            and length(btrim(coalesce(l.qa_verdict,''))) >= 20
                            and (e.kind <> 'github_pr' or e.merged_at is not null))
then
        /* (سند 2026-12-11 00:54) نوعين دليل بس: لينك متفحص 200، أو config_change بملاحظة + صف سجل.
           مفيش دليل = مرفوض. */
        /* (سند 2026-12-11 13:26) مسار db_verification بيقبل evidence_url بشكل واحد بس:
           'dbcheck:<code_ref>:<evidence_hash>'. أي لينك تاني على بند db_verification مرفوض زي الأول. */
        if coalesce(btrim(new.evidence_source),'') = 'db_verification'
           and (new.evidence_url is null
                or new.evidence_url = 'dbcheck:' || coalesce(btrim(new.code_ref),'')
                                        || ':' || coalesce(btrim(new.evidence_hash),'')) then
          if nullif(btrim(coalesce(new.evidence_hash,'')),'') is null then
            raise exception 'db_verification_needs_digest: إقفال db_verification محتاج بصمة نتيجة الاستعلام (evidence_hash).' using errcode = '23514';
          end if;
          if length(btrim(coalesce(new.evidence_note,''))) < 20 then
            raise exception 'db_verification_needs_note: إقفال db_verification محتاج ملاحظة مكتوبة (٢٠ حرف على الأقل) تقول الاستعلام بيثبت إيه.' using errcode = '23514';
          end if;
          if new.evidence_checked_at is null or new.evidence_checked_at < now() - interval '24 hours' then
            raise exception 'db_verification_stale: نتيجة الاستعلام المسجلة أقدم من ٢٤ ساعة — سجّلها تاني.' using errcode = '23514';
          end if;
          /* (سند 2026-12-11 06:10) قاعدة جديدة: بند db_verification من غير كود فحص مسجّل
             بيتعاد من الصفر مايتقفلش. البنود اللي اتقفلت قبل القاعدة مسيبة زي ما هي (tg_op). */
          if (tg_op = 'INSERT' or old.status_type is distinct from 'completed') then
            if not exists (select 1 from public.os_db_check c where c.code = new.code_ref and c.active) then
              raise exception 'db_verification_needs_code: إقفال db_verification محتاج code_ref لفحص مسجّل وشغّال في os_db_check (الفحص اللي بيتعاد من الصفر) — «%» مش موجود.', coalesce(new.code_ref,'(فاضي)') using errcode = '23514';
            end if;
          end if;
        elsif coalesce(btrim(new.evidence_source),'') in ('config_change','code_change') and new.evidence_url is null then
          if length(btrim(coalesce(new.evidence_note,''))) < 20 then
            raise exception 'config_change_needs_note: إقفال تغيير إعداد محتاج ملاحظة مكتوبة (٢٠ حرف على الأقل).' using errcode = '23514';
          end if;
          if coalesce(btrim(new.evidence_source),'') = 'config_change' then
            /* (سند 2026-12-11 03:45) إقفال تغيير إعداد محتاج صف pgos_records فيه قبل/بعد
               ومربوط برقم البند — صف سجل الحركة على البند نفسه مش دليل. */
            if not exists (
              select 1 from public.pgos_records r
               where r.kind = 'config_change'
                 and r.created_at > now() - interval '24 hours'
                 and coalesce(r.metadata->>'row_ref', r.source_ref) = new.identifier
                 and nullif(btrim(r.metadata->>'before'),'') is not null
                 and nullif(btrim(r.metadata->>'after'),'')  is not null
                 and (r.metadata->>'before') is distinct from (r.metadata->>'after')
            ) then
              raise exception 'config_change_needs_record: إقفال تغيير إعداد محتاج صف pgos_records نوعه config_change فيه before و after ومربوط برقم البند (row_ref) خلال آخر ٢٤ ساعة.' using errcode = '23514';
            end if;
          end if;
          if coalesce(btrim(new.evidence_source),'') = 'code_change' then
            v_msg := public.os_code_evidence_check(new.identifier, new.code_ref);
            if v_msg is not null then
              raise exception '%', v_msg using errcode = '23514';
            end if;
          end if;
        elsif new.evidence_url is not null then
          v_ev := public.os_evidence_check_shape(new.evidence_url);
          if not coalesce((v_ev->>'ok')::boolean, false) then
            raise exception 'invalid_evidence_url: % (اللينك: %)', coalesce(v_ev->>'why','مفيش فحص'), coalesce(new.evidence_url,'<فاضي>') using errcode = '23514';
          end if;
          /* الفرع الافتراضي كمان: لينك دليل من غير 200 مسجّل من فحصنا = مفيش إقفال.
             ملاحظة files.instinct.com (سند 00:35 بند ٣): النطاق ده بيرد 200 على أي مسار،
             فأي دليل عليه لازم يعدّي على سند بعينه قبل الإقفال — الـ200 لوحده مش كفاية هناك. */
          if coalesce(new.evidence_http_status, 0) <> 200 then
            raise exception 'evidence_not_verified_direct: الإقفال بلينك محتاج 200 مسجّل من الفحص المستقل على نفس اللينك (المسجّل: %). استخدم os_issue_close_with_evidence.',
              coalesce(new.evidence_http_status::text, 'مفيش فحص') using errcode = '23514';
          end if;
        else
          raise exception 'evidence_required: مفيش إقفال من غير دليل — لينك متفحص 200 أو config_change بملاحظة وصف سجل.' using errcode = '23514';
        end if;
      end if;
      if coalesce(btrim(new.evidence_source), '') = 'teacher_app'
         and btrim(coalesce(new.evidence_ref, '')) !~ '^[A-Za-z0-9_.:-]{6,}$' then
        raise exception 'teacher_app_ref_needed: دليل تطبيق المدرس محتاج معرف الصف بصيغة <project>:<row_id>' using errcode = '23514';
      end if;
      if false then
      end if;
    end if;
  elsif new.status_type = 'blocked' and old.blocked_at is null then
    new.blocked_at := now();
  end if;
  return new;
end
$function$;
