-- 0107_lane_pending_items_view.sql
-- 2027-01-02 · أمر main ٤:٤٧م — main هو الساحب الحقيقي للينات اللي بتشتغل من غير puller.
-- view واحدة تقرا: لكل لينة، بنودها المفتوحة القابلة للحركة، الأقدم الأول.
-- مستثنى: مكتمل/ملغي/مرشّح · متجمّع (consolidated_into) · blocked · lane_status واقف ·
--          عليه بلوكر مفتوح · مستني اعتماد · مؤرشف.

create or replace view public.v_lane_pending_items as
select public.os_lane_resolve(i.assignee_ref)                      as lane,
       i.identifier,
       i.title,
       i.status_type,
       i.due_date,
       round(extract(epoch from (now() - i.created_at)) / 86400.0, 1) as days_open,
       (select max(c.created_at) from public.os_item_calls c
         where c.issue_identifier = i.identifier)                  as last_call_at,
       exists (select 1 from public.os_item_calls c
                where c.issue_identifier = i.identifier and c.closed_at is null) as has_open_call
  from public.pgos_issues i
 where i.archived_at is null
   and coalesce(i.status_type,'') not in ('completed','canceled','candidate','duplicate','blocked')
   and coalesce(i.lane_status,'') not in ('stalled','frozen','blocked','done')
   and not (coalesce(i.raw_data,'{}'::jsonb) ? 'consolidated_into')
   and nullif(btrim(coalesce(i.assignee_ref,'')),'') is not null
   and not exists (select 1 from public.os_blockers b
                    where b.ref = i.identifier and b.resolved_at is null)
   and i.title !~* 'اعتماد|موافقة بودي|مستني بودي'
   and not (i.evidence_checked_at is not null and coalesce(i.evidence_missing,false) = false);

comment on view public.v_lane_pending_items is
 'بنود مفتوحة قابلة للحركة لكل لينة، الأقدم الأول — لسحب يدوي من main. '
 'مستثنى: متجمّع · blocked · لينة واقفة · عليه بلوكر · مستني اعتماد · عنده دليل مقبول.';
