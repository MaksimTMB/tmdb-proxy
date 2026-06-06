# tmdb-proxy

Безопасные интерактивные установщики прокси для **TMDB** — чтобы в Lampa / NUM
работали постеры и метаданные. Главный принцип: **не сломать то, что уже крутится
на сервере** (отдельный свободный порт, Docker-изоляция, не трогаем чужие конфиги,
скрипт удаления).

⚠️ **Lampa и NUM используют РАЗНЫЙ тип прокси — не перепутай:**

| Приложение | Тип прокси | Скрипт |
|---|---|---|
| **Lampa / Lampac** | reverse-proxy (зеркало, вписываешь URL) | `install.sh` |
| **NUM** («свой прокси-сервер»: host/port/http/имя/пароль) | HTTP **forward**-прокси | `forward-install.sh` |

Если в NUM вписать reverse-proxy — будет «сетевая ошибка / ошибка ввода-вывода»
(NUM ходит методом CONNECT, зеркало так не умеет). Для NUM нужен forward-прокси.

---

## NUM — forward-прокси

Запуск на сервере (под root; не root — добавь `sudo`):

```bash
curl -fsSL https://raw.githubusercontent.com/MaksimTMB/tmdb-proxy/main/forward-install.sh -o tmdb-forward.sh && bash tmdb-forward.sh
```

Спросит порт, логин и пароль (пароль можно сгенерировать). В конце покажет, что
вписать в NUM → Настройки TMDB → «использовать свой прокси-сервер»:
хост/IP, порт, тип **HTTP**, имя, пароль. «Сервер Api Tmdb / изображений» — оставить Tmdb.

- tinyproxy в Docker, **обязательная авторизация** + фильтр «только TMDB» (не открытый релей).
- Удаление: `sudo bash /opt/tmdb-forward-proxy/uninstall.sh`

## Lampa — reverse-proxy (зеркало)

```bash
curl -fsSL https://raw.githubusercontent.com/MaksimTMB/tmdb-proxy/main/install.sh -o tmdb-proxy.sh && bash tmdb-proxy.sh
```

В конце даст URL `http://IP:порт` — его вписать в Lampa как домен TMDB/картинок.
Удаление: `sudo bash /opt/tmdb-proxy/tmdb-proxy-uninstall.sh`

---

## Заработает ли на этой ноде?

Прокси помогает, только если **сама нода видит TMDB** (в РФ TMDB режут → запускай
на заграничной ноде). Оба скрипта на шаге «Проверка» сами дёргают TMDB:
**API → 401** и **картинки → 200** = ✅ работает.

Docker публикует порт сам (обычно в обход ufw) — отдельно открывать не нужно.
