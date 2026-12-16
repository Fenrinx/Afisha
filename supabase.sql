-- ПУЛЬС / PostgreSQL (Supabase). Выполнять в SQL Editor нового проекта.
-- Пароли хранит Supabase Auth; публичный ключ не заменяет авторизацию.
BEGIN;
CREATE TABLE public.profiles (
 id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
 email text NOT NULL UNIQUE, full_name text NOT NULL CHECK (char_length(full_name) BETWEEN 1 AND 120),
 phone text NOT NULL DEFAULT '', role text NOT NULL DEFAULT 'user' CHECK(role IN ('user','admin')),
 blocked boolean NOT NULL DEFAULT false, created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.concerts (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), artist text NOT NULL CHECK(length(trim(artist)) BETWEEN 1 AND 100),
 title text NOT NULL CHECK(length(trim(title)) BETWEEN 1 AND 160), description text NOT NULL DEFAULT '' CHECK(length(description)<=2000),
 city text NOT NULL CHECK(length(trim(city)) BETWEEN 1 AND 100), venue text NOT NULL CHECK(length(trim(venue)) BETWEEN 1 AND 120), genre text NOT NULL CHECK(length(trim(genre)) BETWEEN 1 AND 80), date_time timestamptz NOT NULL,
 poster_url text NOT NULL DEFAULT '' CHECK(poster_url='' OR poster_url ~ '^https://'),
 total_seats integer NOT NULL CHECK(total_seats BETWEEN 10 AND 300 AND total_seats % 10=0),
 base_price integer NOT NULL CHECK(base_price BETWEEN 1 AND 1000000),
 discount integer NOT NULL DEFAULT 0 CHECK(discount BETWEEN 0 AND 90),
 published boolean NOT NULL DEFAULT true, created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.orders (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL REFERENCES public.profiles(id),
 total_amount integer NOT NULL CHECK(total_amount>0), status text NOT NULL DEFAULT 'paid' CHECK(status IN ('paid','refunded')),
 payment_method text NOT NULL CHECK(payment_method IN ('demo_card','demo_sbp')), created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.tickets (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), concert_id uuid NOT NULL REFERENCES public.concerts(id),
 user_id uuid NOT NULL REFERENCES public.profiles(id), seat_number integer NOT NULL CHECK(seat_number>0),
 price integer NOT NULL CHECK(price>0), status text NOT NULL DEFAULT 'reserved' CHECK(status IN ('reserved','sold','cancelled','expired','refunded')),
 created_at timestamptz NOT NULL DEFAULT now(), expires_at timestamptz NOT NULL DEFAULT now()+interval '15 minutes',
 purchased_at timestamptz, qr_code uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(), updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX one_active_seat ON public.tickets(concert_id,seat_number) WHERE status IN ('reserved','sold');
CREATE INDEX ticket_owner ON public.tickets(user_id,status);
CREATE INDEX ticket_expiry ON public.tickets(expires_at) WHERE status='reserved';
CREATE TABLE public.order_items (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), order_id uuid NOT NULL REFERENCES public.orders(id),
 ticket_id uuid NOT NULL UNIQUE REFERENCES public.tickets(id), price integer NOT NULL CHECK(price>0)
);
CREATE TABLE public.seat_blocks (
 concert_id uuid NOT NULL REFERENCES public.concerts(id) ON DELETE CASCADE, seat_number integer NOT NULL CHECK(seat_number>0),
 PRIMARY KEY(concert_id,seat_number)
);
CREATE TABLE public.audit_log (
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, actor uuid REFERENCES public.profiles(id), action text NOT NULL,
 details jsonb NOT NULL DEFAULT '{}', created_at timestamptz NOT NULL DEFAULT now()
);
CREATE FUNCTION public.new_profile() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 INSERT INTO public.profiles(id,email,full_name,phone) VALUES(NEW.id,NEW.email,left(coalesce(nullif(trim(NEW.raw_user_meta_data->>'full_name'),''),split_part(NEW.email,'@',1)),120),left(coalesce(NEW.raw_user_meta_data->>'phone',''),40));
 RETURN NEW;
END $$;
CREATE TRIGGER pulse_auth_signup AFTER INSERT ON auth.users FOR EACH ROW EXECUTE FUNCTION public.new_profile();
INSERT INTO public.profiles(id,email,full_name) SELECT id,email,left(coalesce(nullif(raw_user_meta_data->>'full_name',''),split_part(email,'@',1)),120) FROM auth.users WHERE email IS NOT NULL ON CONFLICT DO NOTHING;
CREATE FUNCTION public.pulse_admin() RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$ SELECT EXISTS(SELECT 1 FROM public.profiles WHERE id=auth.uid() AND role='admin' AND NOT blocked) $$;
CREATE FUNCTION public.pulse_member() RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$ SELECT EXISTS(SELECT 1 FROM public.profiles WHERE id=auth.uid() AND NOT blocked) $$;
-- Все изменения выполняются через проверенные RPC. Прямой доступ к таблицам закрыт.
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.concerts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tickets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.seat_blocks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.audit_log ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.profiles,public.concerts,public.tickets,public.orders,public.order_items,public.seat_blocks,public.audit_log FROM anon,authenticated;
CREATE FUNCTION public.pulse_expire() RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$ UPDATE public.tickets SET status='expired',updated_at=now() WHERE status='reserved' AND expires_at<=now() $$;
CREATE FUNCTION public.pulse_snapshot() RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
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
-- Сериализация операций записи исключает гонки между бронью, продажей, блокировкой и возвратом.
-- Для небольшой билетной кассы глобальная транзакционная блокировка проста и надёжна.
CREATE FUNCTION public.pulse_action(action text, payload jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE uid uuid:=auth.uid(); adm boolean; cid uuid; tid uuid; oid uuid; target uuid; c public.concerts%ROWTYPE; t public.tickets%ROWTYPE; s integer; seats integer[]; ids uuid[]; amount integer; n integer; oldrole text; newrole text;
BEGIN
 PERFORM pg_advisory_xact_lock(76842152);
 IF NOT public.pulse_member() THEN RAISE EXCEPTION 'Необходимо войти в активный аккаунт'; END IF;
 adm:=public.pulse_admin();
 PERFORM public.pulse_expire();
 IF action='reserve' THEN
   cid:=(payload->>'concert_id')::uuid;
   SELECT * INTO c FROM public.concerts WHERE id=cid FOR UPDATE;
   IF NOT FOUND OR NOT c.published OR c.date_time<=now() THEN RAISE EXCEPTION 'Концерт недоступен'; END IF;
   SELECT array_agg(DISTINCT value::integer) INTO seats FROM jsonb_array_elements_text(payload->'seats');
   IF coalesce(cardinality(seats),0) NOT BETWEEN 1 AND 8 THEN RAISE EXCEPTION 'Выберите от 1 до 8 мест'; END IF;
   IF (SELECT count(*) FROM public.tickets WHERE user_id=uid AND status='reserved')+cardinality(seats)>8 THEN RAISE EXCEPTION 'В корзине не более 8 мест'; END IF;
   FOREACH s IN ARRAY seats LOOP
     IF s<1 OR s>c.total_seats OR EXISTS(SELECT 1 FROM public.seat_blocks WHERE concert_id=cid AND seat_number=s) OR EXISTS(SELECT 1 FROM public.tickets WHERE concert_id=cid AND seat_number=s AND status IN ('reserved','sold')) THEN RAISE EXCEPTION 'Место % недоступно',s; END IF;
     amount:=greatest(1,round(c.base_price*(100-c.discount)/100.0 * CASE WHEN s<=10 THEN 1.5 WHEN s<=30 THEN 1.2 ELSE 1 END));
     INSERT INTO public.tickets(concert_id,user_id,seat_number,price) VALUES(cid,uid,s,amount);
   END LOOP;
 ELSIF action='cancel_ticket' OR action='extend' THEN
   tid:=(payload->>'id')::uuid; SELECT * INTO t FROM public.tickets WHERE id=tid FOR UPDATE;
   IF NOT FOUND OR t.status<>'reserved' OR (NOT adm AND t.user_id<>uid) THEN RAISE EXCEPTION 'Бронь недоступна'; END IF;
   IF action='extend' THEN
     IF NOT adm THEN RAISE EXCEPTION 'Нет доступа'; END IF;
     UPDATE public.tickets SET expires_at=least(expires_at+interval '15 minutes',now()+interval '60 minutes'),updated_at=now() WHERE id=tid;
   ELSE UPDATE public.tickets SET status='cancelled',updated_at=now() WHERE id=tid; END IF;
 ELSIF action='checkout' THEN
   SELECT array_agg(DISTINCT value::uuid) INTO ids FROM jsonb_array_elements_text(payload->'ids');
   IF coalesce(cardinality(ids),0) NOT BETWEEN 1 AND 8 THEN RAISE EXCEPTION 'Корзина пуста'; END IF;
   IF coalesce(payload->>'payment_method','') NOT IN ('demo_card','demo_sbp') THEN RAISE EXCEPTION 'Недопустимый способ оплаты'; END IF;
   SELECT count(*),coalesce(sum(t.price),0) INTO n,amount FROM public.tickets t JOIN public.concerts c ON c.id=t.concert_id WHERE t.id=ANY(ids) AND t.user_id=uid AND t.status='reserved' AND c.date_time>now();
   IF n<>cardinality(ids) THEN RAISE EXCEPTION 'Бронь изменилась или истекла'; END IF;
   INSERT INTO public.orders(user_id,total_amount,payment_method) VALUES(uid,amount,payload->>'payment_method') RETURNING id INTO oid;
   INSERT INTO public.order_items(order_id,ticket_id,price) SELECT oid,id,price FROM public.tickets WHERE id=ANY(ids);
   UPDATE public.tickets SET status='sold',purchased_at=now(),updated_at=now() WHERE id=ANY(ids);
 ELSIF action='refund' THEN
   oid:=(payload->>'id')::uuid;
   UPDATE public.orders SET status='refunded' WHERE id=oid AND status='paid' AND (adm OR user_id=uid) AND (adm OR NOT EXISTS(SELECT 1 FROM public.order_items i JOIN public.tickets t ON t.id=i.ticket_id JOIN public.concerts c ON c.id=t.concert_id WHERE i.order_id=oid AND c.date_time<=now()+interval '24 hours'));
   IF NOT FOUND THEN RAISE EXCEPTION 'Возврат недоступен'; END IF;
   UPDATE public.tickets SET status='refunded',updated_at=now() WHERE id IN (SELECT ticket_id FROM public.order_items WHERE order_id=oid);
 ELSIF action='profile' THEN
   UPDATE public.profiles SET full_name=left(trim(payload->>'full_name'),120),phone=left(coalesce(payload->>'phone',''),40) WHERE id=uid;
 ELSE
   IF NOT adm THEN RAISE EXCEPTION 'Доступ только администратору'; END IF;
   IF action='save_concert' THEN
     cid:=nullif(payload->>'id','')::uuid;
     IF cid IS NULL THEN
       INSERT INTO public.concerts(artist,title,description,city,venue,genre,date_time,poster_url,total_seats,base_price,discount,published)
       VALUES(trim(payload->>'artist'),trim(payload->>'title'),coalesce(payload->>'description',''),trim(payload->>'city'),trim(payload->>'venue'),trim(payload->>'genre'),(payload->>'date_time')::timestamptz,coalesce(payload->>'poster_url',''),(payload->>'total_seats')::integer,(payload->>'base_price')::integer,(payload->>'discount')::integer,(payload->>'published')::boolean);
     ELSE
       IF EXISTS(SELECT 1 FROM public.tickets WHERE concert_id=cid AND status IN ('reserved','sold') AND seat_number>(payload->>'total_seats')::integer) OR EXISTS(SELECT 1 FROM public.seat_blocks WHERE concert_id=cid AND seat_number>(payload->>'total_seats')::integer) THEN RAISE EXCEPTION 'Нельзя убрать занятые или закрытые места'; END IF;
       UPDATE public.concerts SET artist=trim(payload->>'artist'),title=trim(payload->>'title'),description=coalesce(payload->>'description',''),city=trim(payload->>'city'),venue=trim(payload->>'venue'),genre=trim(payload->>'genre'),date_time=(payload->>'date_time')::timestamptz,poster_url=coalesce(payload->>'poster_url',''),total_seats=(payload->>'total_seats')::integer,base_price=(payload->>'base_price')::integer,discount=(payload->>'discount')::integer,published=(payload->>'published')::boolean WHERE id=cid;
       IF NOT FOUND THEN RAISE EXCEPTION 'Концерт не найден'; END IF;
     END IF;
   ELSIF action='archive' THEN
     UPDATE public.concerts SET published=false WHERE id=(payload->>'id')::uuid;
   ELSIF action='block_seat' THEN
     cid:=(payload->>'concert_id')::uuid; s:=(payload->>'seat_number')::integer;
     SELECT * INTO c FROM public.concerts WHERE id=cid FOR UPDATE;
     IF NOT FOUND OR s<1 OR s>c.total_seats OR EXISTS(SELECT 1 FROM public.tickets WHERE concert_id=cid AND seat_number=s AND status IN ('reserved','sold')) THEN RAISE EXCEPTION 'Место недоступно для изменения'; END IF;
     IF EXISTS(SELECT 1 FROM public.seat_blocks WHERE concert_id=cid AND seat_number=s) THEN DELETE FROM public.seat_blocks WHERE concert_id=cid AND seat_number=s; ELSE INSERT INTO public.seat_blocks VALUES(cid,s); END IF;
   ELSIF action='user' THEN
     target:=(payload->>'id')::uuid; IF target IS NULL OR target=uid OR NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=target) THEN RAISE EXCEPTION 'Нельзя изменить собственные права'; END IF;
     IF payload->>'field'='blocked' THEN UPDATE public.profiles SET blocked=NOT blocked WHERE id=target;
       UPDATE public.tickets SET status='cancelled',updated_at=now() WHERE user_id=target AND status='reserved' AND EXISTS(SELECT 1 FROM public.profiles WHERE id=target AND blocked);
     ELSIF payload->>'field'='role' THEN UPDATE public.profiles SET role=CASE WHEN role='admin' THEN 'user' ELSE 'admin' END WHERE id=target;
     ELSE RAISE EXCEPTION 'Неизвестное поле'; END IF;
   ELSE RAISE EXCEPTION 'Неизвестное действие'; END IF;
 END IF;
 INSERT INTO public.audit_log(actor,action,details) VALUES(uid,action,payload-'description'-'poster_url');
 RETURN public.pulse_snapshot();
END $$;
REVOKE ALL ON FUNCTION public.new_profile(),public.pulse_admin(),public.pulse_member(),public.pulse_expire(),public.pulse_snapshot(),public.pulse_action(text,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pulse_snapshot() TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pulse_action(text,jsonb) TO authenticated;
-- Вымышленные демонстрационные события, не реальная афиша.
INSERT INTO public.concerts(artist,title,description,city,venue,genre,date_time,total_seats,base_price,discount) VALUES
 ('Моя Мишель','Большой сольный концерт','Вечер знакомых песен и новых композиций.','Москва','VK Stadium','Поп','2027-02-13 19:00+03',60,3500,0),
 ('Би-2','Большой концерт','Программа из любимых песен группы.','Санкт-Петербург','Ледовый дворец','Рок','2027-02-20 19:00+03',80,4200,10),
 ('Cream Soda','Ночь электронной музыки','Танцевальная программа и световое шоу.','Москва','Atmosphere','Электроника','2027-03-05 20:00+03',60,2800,0),
 ('Zoloto','Тёплый звук','Камерный вечер живой музыки.','Казань','Korston','Инди','2027-03-12 19:00+03',60,2400,0),
 ('Антоха МС','Весенний тур','Весенняя концертная программа.','Москва','1930 Moscow','Хип-хоп','2027-03-20 19:00+03',60,2200,5),
 ('СБПЧ','Музыка для всех','Большой весенний концерт.','Санкт-Петербург','Космонавт','Инди','2027-04-04 19:00+03',60,2600,0),
 ('Дельфин','Концертная программа','Демонстрационная концертная программа.','Москва','Base','Альтернатива','2027-04-10 19:00+03',60,3100,0),
 ('Мот','Большой весенний концерт','Демонстрационная концертная программа.','Казань','Татнефть Арена','Поп','2027-04-17 19:00+03',60,3900,10),
 ('Therr Maitz','Live session','Демонстрационная концертная программа.','Москва','Музыкальный клуб','Инди','2027-04-24 19:00+03',60,2900,0),
 ('Пикник','Вечер рок-музыки','Демонстрационная концертная программа.','Санкт-Петербург','БКЗ Октябрьский','Рок','2027-05-01 19:00+03',60,3800,0),
 ('ЛСП','Весенний концерт','Демонстрационная концертная программа.','Екатеринбург','Теле-клуб','Хип-хоп','2027-05-08 19:00+03',60,3200,5),
 ('Tesla Boy','Electronic live','Демонстрационная концертная программа.','Москва','Atmosphere','Электроника','2027-05-15 19:00+03',60,2500,15),
 ('Сироткин','Акустический вечер','Демонстрационная концертная программа.','Нижний Новгород','Milo Concert Hall','Инди','2027-05-22 19:00+03',60,2700,0),
 ('Jony','Большая сцена','Демонстрационная концертная программа.','Краснодар','Баскет-холл','Поп','2027-05-29 19:00+03',60,4100,0),
 ('Animal ДжаZ','Концерт группы','Демонстрационная концертная программа.','Екатеринбург','Свобода','Рок','2027-06-05 19:00+03',60,3000,0),
 ('Маркул','Летний концерт','Демонстрационная концертная программа.','Санкт-Петербург','А2','Хип-хоп','2027-06-12 19:00+03',60,3400,0),
 ('Наадя','Камерный концерт','Демонстрационная концертная программа.','Москва','16 Тонн','Инди','2027-06-19 19:00+03',60,2300,0),
 ('Баста','Большой летний концерт','Демонстрационная концертная программа.','Ростов-на-Дону','Концертная площадка','Хип-хоп','2027-06-26 19:00+03',60,4900,0);
-- Создайте admin@example.com и user@example.com через Authentication → Users.
-- После создания администратора выполните отдельно (в SQL Editor):
-- UPDATE public.profiles SET role='admin' WHERE email='admin@example.com';
-- Не выдавайте service_role / secret ключ браузеру. Оплата здесь только демонстрационная.
-- Public images only; write access limited to active administrators.
INSERT INTO storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
VALUES ('pulse-posters','pulse-posters',true,2097152,ARRAY['image/png','image/jpeg','image/webp'])
ON CONFLICT(id) DO NOTHING;
-- Policy helper is safe to expose: only returns the current caller's role.
GRANT EXECUTE ON FUNCTION public.pulse_admin() TO authenticated;
CREATE POLICY pulse_posters_insert ON storage.objects FOR INSERT TO authenticated
WITH CHECK (bucket_id='pulse-posters' AND public.pulse_admin());
CREATE POLICY pulse_posters_select ON storage.objects FOR SELECT TO authenticated
USING (bucket_id='pulse-posters' AND public.pulse_admin());
CREATE POLICY pulse_posters_delete ON storage.objects FOR DELETE TO authenticated
USING (bucket_id='pulse-posters' AND public.pulse_admin());
COMMIT;
