-- Только для уже установленного SQL ПУЛЬС 8.0. Для новой базы используйте supabase.sql.
-- Проверить на отдельном тестовом проекте Supabase перед применением.
BEGIN;
CREATE OR REPLACE FUNCTION public.pulse_snapshot() RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE uid uuid:=auth.uid(); adm boolean:=public.pulse_admin(); member boolean:=public.pulse_member(); result jsonb;
BEGIN
 -- Тот же замок, что в pulse_action: истечение резервов не пересекается с оплатой.
 PERFORM pg_advisory_xact_lock(76842152);
 PERFORM public.pulse_expire();
 SELECT jsonb_build_object(
 'me',(SELECT to_jsonb(p) FROM public.profiles p WHERE p.id=uid AND NOT p.blocked),
 'concerts',coalesce((SELECT jsonb_agg(to_jsonb(c) ORDER BY c.date_time) FROM public.concerts c WHERE c.published OR adm OR (member AND EXISTS(SELECT 1 FROM public.tickets t WHERE t.concert_id=c.id AND t.user_id=uid))), '[]'),
 'busy',coalesce((SELECT jsonb_agg(jsonb_build_object('concert_id',t.concert_id,'seat_number',t.seat_number,'status',t.status)) FROM public.tickets t JOIN public.concerts c ON c.id=t.concert_id WHERE (c.published OR adm) AND t.status IN ('reserved','sold')), '[]'),
 'blocks',coalesce((SELECT jsonb_agg(to_jsonb(b)) FROM public.seat_blocks b JOIN public.concerts c ON c.id=b.concert_id WHERE c.published OR adm),'[]'),
 'tickets',coalesce((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.created_at DESC) FROM public.tickets t WHERE adm OR (member AND t.user_id=uid)),'[]'),
 'orders',coalesce((SELECT jsonb_agg(to_jsonb(o)||jsonb_build_object('items',coalesce((SELECT jsonb_agg(to_jsonb(i)) FROM public.order_items i WHERE i.order_id=o.id),'[]')) ORDER BY o.created_at DESC) FROM public.orders o WHERE adm OR (member AND o.user_id=uid)),'[]'),
 'users',coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY p.created_at DESC) FROM public.profiles p WHERE adm OR (member AND p.id=uid)),'[]'),
 'audit',coalesce((SELECT jsonb_agg(to_jsonb(a) ORDER BY a.created_at DESC) FROM (SELECT * FROM public.audit_log WHERE adm ORDER BY created_at DESC LIMIT 200) a),'[]')
 ) INTO result;
 RETURN result;
END $$;
COMMIT;
