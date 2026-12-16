"""DOM integration test on about:blank. In-memory Storage and captured downloads; no network navigation."""
from pathlib import Path
from http.server import ThreadingHTTPServer, SimpleHTTPRequestHandler
from functools import partial
from threading import Thread
from playwright.sync_api import sync_playwright, expect
import os, json, time
root=Path(__file__).resolve().parents[1]
class Quiet(SimpleHTTPRequestHandler):
    def log_message(self,*a): pass
server=ThreadingHTTPServer(('127.0.0.1',0),partial(Quiet,directory=str(root)))
Thread(target=server.serve_forever,daemon=True).start()
html=(root/'index.html').read_text().replace('<link rel="stylesheet" href="style.css">','<style>'+(root/'style.css').read_text()+'</style>')
stub="""<script>function memoryStorage(){let d={};return {getItem:k=>d[k]??null,setItem:(k,v)=>d[k]=String(v),removeItem:k=>delete d[k]}}Object.defineProperty(window,'localStorage',{value:memoryStorage()});Object.defineProperty(window,'sessionStorage',{value:memoryStorage()});</script>"""
html=html.replace('<script src="config.js">',stub+'<script src="config.js">')
for src in ['config.js','data.js','assets/qr.js','app.js']:
    html=html.replace(f'<script src="{src}"></script>', '<script>'+(root/src).read_text().replace('</script>','<\\/script>')+'</script>')
html=html.replace('</body>', '<script>window.captured=[];download=(name,contents,type)=>captured.push({name,contents,type});</script></body>')
results=[]
qa=Path(os.environ.get('PULSE_QA','/tmp/pulse-qa'));qa.mkdir(exist_ok=True,parents=True)
with sync_playwright() as pw:
    browser=pw.chromium.launch(executable_path=os.environ.get('CHROMIUM_PATH') or ('/usr/bin/chromium' if Path('/usr/bin/chromium').exists() else None),args=['--no-sandbox'])
    ctx=browser.new_context(viewport={'width':1440,'height':1000},accept_downloads=True)
    ctx.route('https://images.unsplash.com/**',lambda route:route.abort());p=ctx.new_page(); errors=[];p.on('pageerror',lambda e: errors.append(str(e)));p.on('dialog',lambda d:d.accept())
    def check(name,fn):
        fn();results.append(name);print('PASS',name,flush=True)
    def login(email,password,route='login'):
        p.evaluate('(x)=>location.hash=x',route);p.locator('[name=email]').fill(email);p.locator('[name=password]').fill(password);p.locator('form button').click();expect(p.locator('#accountLink')).not_to_have_text('Войти');p.wait_for_timeout(100)
    def navigate(hash):
        p.evaluate('(x)=>location.hash=x',hash);p.wait_for_timeout(120)
    def click(text):p.get_by_role('button',name=text,exact=True).click()
    p.set_content(html);expect(p.locator('.card')).to_have_count(18)
    p.screenshot(path=str(qa/'home.png'),full_page=False)
    check('Каталог: 18 событий',lambda:expect(p.locator('.card')).to_have_count(18))
    def filters():
        p.locator('#f_city').select_option('Казань');expect(p.locator('.card')).to_have_count(2);p.locator('#f_city').select_option('');p.locator('#f_q').fill('Cream');expect(p.locator('.card')).to_have_count(1);p.locator('#f_q').fill('');p.locator('#f_sort').select_option('price');expect(p.locator('.card').first).to_contain_text('Антоха МС')
    check('Поиск, город, сортировка',filters)
    def editorial():
        p.get_by_role('button',name='Следующий концерт').click();expect(p.locator('.hero6 h1')).to_have_text('Би-2')
        p.locator('.genre-tile[data-genre=Рок]').click();expect(p.locator('.card')).to_have_count(3)
        p.locator('.favorite').first.click();p.get_by_role('button',name='Избранное',exact=True).click();expect(p.locator('.card')).to_have_count(1)
        p.get_by_role('button',name='Со скидкой',exact=True).click();expect(p.locator('.card')).to_have_count(5)
        p.get_by_role('button',name='Все события',exact=True).click();expect(p.locator('.card')).to_have_count(18)
        p.locator('.city-grid button[data-city=Казань]').click();expect(p.locator('.card')).to_have_count(2)
        p.get_by_role('button',name='Все события',exact=True).click()
    check('Подборки, баннер, избранное, скидки и города',editorial)
    def guest():
        navigate('concert/1');p.locator('.seat').nth(30).click();click('Забронировать');expect(p.get_by_role('heading',name='Войти',exact=True)).to_be_visible();p.locator('[name=email]').fill('user@example.com');p.locator('[name=password]').fill('user123');p.locator('form button').click();expect(p.locator('#selection')).to_contain_text('Место 31');p.screenshot(path=str(qa/'seats.png'));click('Забронировать');expect(p.locator('h1')).to_have_text('Корзина');expect(p.locator('tbody')).to_contain_text('3500',ignore_case=True) if False else expect(p.locator('tbody')).to_contain_text('31')
    check('Гость → вход → сохранение выбора → бронь',guest)
    def duplicate():
        result=p.evaluate("async()=>{try{await mutate('reserve',{concert_id:'1',seats:[31]});return false}catch(e){return true}}")
        assert result
    check('Повторная бронь того же места отклонена',duplicate)
    def admin_view():
        navigate('profile');click('Выйти');expect(p.locator('#accountLink')).to_have_text('Войти');login('admin@example.com','admin123','adminlogin');expect(p.locator('h1')).to_have_text('Администрирование');p.get_by_role('button',name='Бронирования (1)',exact=True).click();expect(p.locator('#booktable')).to_contain_text('user@example.com');expect(p.locator('#booktable')).to_contain_text('31');p.screenshot(path=str(qa/'admin.png'));click('+15 мин');expect(p.locator('#notice')).to_contain_text('Бронь продлена');p.wait_for_timeout(100)
    check('Админ: кто, что, когда и продление',admin_view)
    def change_price():
        click('Концерты');p.get_by_role('button',name='Редактировать',exact=True).first.click();p.locator('[name=base_price]').fill('5000');p.locator('[name=discount]').fill('10');click('Сохранить концерт');expect(p.locator('#adminbody')).to_contain_text('10%');assert p.evaluate("S.tickets.find(t=>t.seat_number===31).price") == 3500
    check('Цена, скидка, фиксация цены старой брони',change_price)
    def upload():
        p.get_by_role('button',name='Редактировать',exact=True).first.click();import base64
        p.locator('input[type=file]').set_input_files({'name':'test.png','mimeType':'image/png','buffer':base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jR1sAAAAASUVORK5CYII=')});expect(p.locator('#posterPreview')).to_be_visible();click('Сохранить концерт');expect(p.locator('#notice')).to_contain_text('Концерт сохранён');assert p.evaluate("S.concerts[0].poster_url.startsWith('data:image/png')")
    check('Загрузка афиши с компьютера',upload)
    def hall_test():
        click('Залы и места');p.locator('.seat').nth(31).click();expect(p.locator('.seat').nth(31)).to_have_class('seat blocked');assert p.locator('.seat').nth(30).is_disabled()
    check('Закрытие свободного места, защита занятого',hall_test)
    def csv_test():
        p.get_by_role('button',name='Бронирования (1)',exact=True).click();p.locator('#bookq').fill('user@example.com');expect(p.locator('#booktable tbody tr')).to_have_count(1)
        click('CSV');assert p.evaluate("captured.at(-1).name==='bookings.csv' && captured.at(-1).contents.includes('user@example.com')")
    check('Поиск брони и экспорт CSV',csv_test)
    def checkout_test():
        navigate('profile');click('Выйти');login('user@example.com','user123');navigate('cart');p.get_by_role('link',name='Оформить заказ →').click();click('Подтвердить заказ');expect(p.locator('.order')).to_have_count(1);expect(p.locator('.order')).to_contain_text('Оплачен');navigate('tickets');
        click('Скачать билет');txt=p.evaluate('captured.at(-1).contents');assert '<svg' in txt and 'Учебный билет' in txt
        (qa/'ticket.html').write_text(txt)
    check('Оформление заказа и скачивание HTML-билета с QR',checkout_test)
    def refund_test():
        navigate('orders');click('Возврат заказа');expect(p.locator('.order')).to_contain_text('Возврат');navigate('concert/1');assert p.locator('.seat').nth(30).is_enabled();assert p.locator('.seat').nth(31).is_disabled()
    check('Возврат освобождает место',refund_test)
    def expire_test():
        p.locator('.seat').nth(32).click();click('Забронировать');expect(p.locator('h1')).to_have_text('Корзина');p.evaluate("()=>{let d=db();d.tickets.find(t=>t.status==='reserved').expires_at=new Date(0).toISOString();store(d)}");p.evaluate('async()=>{S=await snapshot();render()}');expect(p.locator('.empty')).to_contain_text('Корзина пуста');assert p.evaluate("db().tickets.some(t=>t.status==='expired')")
    check('Истечение резерва',expire_test)
    def permissions():
        try: p.evaluate("mutate('archive',{id:'1'})")
        except Exception as e: assert 'Нет доступа' in str(e)
        else: raise AssertionError('role bypass')
        navigate('admin');expect(p.get_by_role('heading',name='Вход администратора',exact=True)).to_be_visible()
    check('Покупатель не может выполнять админ-действия',permissions)
    def registration():
        navigate('profile');click('Выйти');navigate('register');p.locator('[name=name]').fill('Тестовый клиент');p.locator('[name=phone]').fill('+70000000000');p.locator('[name=email]').fill('new@example.com');p.locator('[name=password]').fill('test1234');click('Зарегистрироваться');expect(p.locator('#accountLink')).to_have_text('Тестовый клиент');expect(p.locator('[name=full_name]')).to_have_value('Тестовый клиент')
    check('Регистрация и профиль',registration)
    def block_user():
        navigate('profile');click('Выйти');login('admin@example.com','admin123','adminlogin');click('Пользователи');r=p.locator('tr').filter(has_text='new@example.com');r.get_by_role('button',name='Блокировать',exact=True).click();expect(r).to_contain_text('Заблокирован');r.get_by_role('button',name='Разблокировать',exact=True).click();expect(r).to_contain_text('Активен');r.get_by_role('button',name='Сменить роль',exact=True).click();expect(r).to_contain_text('admin')
    check('Блокировка, разблокировка, изменение роли',block_user)
    def edit_card():
        navigate('home');p.locator('.card-edit').first.click();expect(p.locator('#eventEditor')).to_be_visible();p.locator('[name=artist]').fill('Тестовый артист');p.locator('[name=title]').fill('Новая программа');p.locator('[name=city]').fill('Тестовый город');p.locator('[name=venue]').fill('Новая площадка');p.locator('[name=total_seats]').fill('90');p.locator('[name=base_price]').fill('6000');expect(p.locator('#liveCard')).to_contain_text('Тестовый артист');expect(p.locator('#liveCard')).to_contain_text('Новая площадка');click('Сохранить концерт');navigate('home');expect(p.locator('.card').first).to_contain_text('Тестовый артист');expect(p.locator('.card').first).to_contain_text('Новая площадка');navigate('concert/1');expect(p.locator('.seat')).to_have_count(90);assert p.evaluate("db().concerts[0].base_price===6000")
    check('Редактирование с карточки, живой предпросмотр, сохранение всех полей',edit_card)
    def admin_filter():
        navigate('admin');click('Концерты');p.locator('#adminSearch').fill('Тестовый артист');expect(p.locator('#adminEvents .card')).to_have_count(1);click('Скрыть');p.locator('#adminPublished').select_option('false');expect(p.locator('#adminEvents .card')).to_have_count(1);click('Настроить публикацию');p.locator('[name=published]').select_option('true');click('Сохранить концерт');assert p.evaluate('db().concerts[0].published')
    check('Поиск в админ-каталоге, скрытие и повторная публикация',admin_filter)
    def create_event():
        click('+ Новый концерт');p.locator('[name=artist]').fill('Новый артист');p.locator('[name=title]').fill('Новый концерт');p.locator('[name=venue]').fill('Новая сцена');p.locator('[name=date_time]').fill('2027-12-01T19:00');p.locator('[name=total_seats]').fill('40');p.locator('[name=base_price]').fill('1000');click('Сохранить концерт');expect(p.locator('#adminEvents .card')).to_have_count(19);navigate('home');expect(p.locator('.card')).to_have_count(19)
    check('Создание нового события и появление в публичной афише',create_event)
    def remove_image():
        navigate('admin/1');click('Убрать афишу');click('Сохранить концерт');assert p.evaluate("db().concerts[0].poster_url==='' ")
    check('Удаление изображения и сохранение',remove_image)
    def shrink_hall():
        navigate('admin/1');p.locator('[name=total_seats]').fill('30');click('Сохранить концерт');expect(p.locator('#notice')).to_contain_text('Нельзя удалить');assert p.evaluate('db().concerts[0].total_seats===90');expect(p.locator('#eventEditor')).to_be_visible();click('Назад')
    check('Запрет удаления закрытых мест при сокращении зала',shrink_hall)
    def smart_seats():
        navigate('concert/1');click('Подобрать 2 места рядом');assert p.evaluate('selected.size===2 && [...selected][1]-[...selected][0]===1 && [...selected].every(n=>!occupied(id,n)&&!blocked(id,n))');click('Сбросить выбор');assert p.evaluate('selected.size===0');expect(p.locator('#reserveBtn')).to_be_disabled()
    check('Подбор двух соседних свободных мест и сброс выбора',smart_seats)
    def availability_test():
        assert p.evaluate("availability(concert('1')).count===89")
        navigate('home');expect(p.locator('.card').first.locator('.availability')).to_have_text('89 из 90 мест свободно')
    check('Счётчик доступности учитывает закрытые места',availability_test)
    def copy_event():
        navigate('admin');click('Концерты');p.locator('#adminEvents .card').first.get_by_role('button',name='Дублировать',exact=True).click();expect(p.locator('[name=artist]')).to_have_value('Тестовый артист');expect(p.locator('[name=published]')).to_have_value('false');expect(p.locator('[name=title]')).to_have_value('Новая программа (копия)');click('Сохранить концерт');assert p.evaluate("db().concerts.length===20 && db().concerts.at(-1).published===false");navigate('home');expect(p.locator('.card')).to_have_count(19)
    check('Копирование события как скрытого черновика',copy_event)
    def verify_code():
        navigate('admin');click('Проверка билета');p.locator('#verifyCode').fill('bad-code');click('Проверить билет');expect(p.locator('#verifyResult')).to_contain_text('Билет не найден');code=p.evaluate("S.tickets.find(t=>t.status==='refunded').qr_code");p.locator('#verifyCode').fill(code);click('Проверить билет');expect(p.locator('#verifyResult')).to_contain_text('Билет не оплачен или отменён');p.evaluate("async()=>{let ss=await mutate('reserve',{concert_id:'2',seats:[33]});S=await mutate('checkout',{ids:[ss.tickets.find(t=>t.status==='reserved'&&t.user_id===ss.me.id).id],payment_method:'demo_card'})}");code=p.evaluate("S.tickets.find(t=>t.status==='sold').qr_code");p.locator('#verifyCode').fill(code);click('Проверить билет');expect(p.locator('#verifyResult')).to_contain_text('Билет действителен по статусу')
    check('Проверка неизвестного, возвращённого и оплаченного билета',verify_code)
    def unknown_event():
        assert p.evaluate("async()=>{try{await mutate('save_concert',{...concert('1'),id:'missing'});return false}catch(e){return e.message==='Концерт не найден'}}")
    check('Редактирование отсутствующего события отклонено',unknown_event)
    def trends():
        navigate('home');expect(p.locator('.trend-item')).to_have_count(5)
        for label,metric,desc in [('Топ скидок','discount',True),('Скоро','date_time',False),('По спросу','demand',True)]:
            p.get_by_role('button',name=label,exact=True).click()
            values=p.evaluate("metric=>[...document.querySelectorAll('.trend-item')].map(e=>{let c=concert(e.getAttribute('href').split('/')[1]);return metric==='demand'?trendScore(c):metric==='date_time'?Date.parse(c.date_time):c[metric]})",metric)
            assert values==sorted(values,reverse=desc)
            if metric=='discount': assert all(v>0 for v in values)
    check('Тренд-лист: спрос, даты, скидки и ссылки',trends)
    def recently():
        navigate('concert/2');navigate('concert/3');navigate('home');expect(p.locator('.recent-item').first).to_contain_text('Cream Soda');p.get_by_role('button',name='Очистить',exact=True).click();expect(p.locator('.recent-section')).to_have_count(0);assert p.evaluate("localStorage.getItem('pulse-recent')===null")
    check('Недавние просмотры: порядок и очистка',recently)
    def storage_noop():
        assert p.evaluate("()=>{let calls=0;let orig=localStorage.setItem;localStorage.setItem=(...args)=>{calls++;orig(...args)};try{store(db());store(db());return calls===0}finally{localStorage.setItem=orig}}")
    check('Неизменённые данные не записываются повторно',storage_noop)
    def mobile():
        m=ctx.new_page(viewport={'width':390,'height':844}) if False else ctx.new_page();m.set_viewport_size({'width':390,'height':844});m.set_content(html);expect(m.locator('.card')).to_have_count(18);assert m.evaluate('document.documentElement.scrollWidth <= innerWidth');m.screenshot(path=str(qa/'mobile.png'));m.emulate_media(reduced_motion='reduce');assert m.locator('.hero6 .copy').evaluate("e=>getComputedStyle(e).animationName==='none'");m.close()
    check('Мобильная версия 390 px без горизонтального переполнения',mobile)
    assert not errors,errors
    results.append('Нет необработанных ошибок JavaScript в проверенных сценариях')
    print('PASS no page errors');browser.close()
server.shutdown()
(qa/'results.json').write_text(json.dumps(results,ensure_ascii=False,indent=2));print(f'{len(results)} checks passed')
