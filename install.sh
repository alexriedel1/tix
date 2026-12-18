#!/usr/bin/env bash
# Installs the TixforGigs ticket watcher as a systemd service.
# Usage: sudo bash install.sh      (safe to run again, e.g. to update)
set -euo pipefail

DIR=/opt/ticket-bot
PY=/usr/bin/python3
UNIT=/etc/systemd/system/ticket-bot.service
say() { printf '\n==> %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Please run with: sudo bash install.sh"
[ -d /run/systemd/system ] || die "This server does not run systemd."

py_ok() { [ -x "$PY" ] && "$PY" -c 'import sys, ssl; sys.exit(sys.version_info < (3, 7))' 2>/dev/null; }

say "Installing Python"
if py_ok; then
  echo "Already there: $("$PY" --version)"
elif command -v apt-get >/dev/null; then
  apt-get update || echo "Warning: apt-get update reported problems, trying anyway"
  DEBIAN_FRONTEND=noninteractive apt-get install -y python3 ca-certificates
elif command -v dnf >/dev/null; then dnf install -y python3 ca-certificates
elif command -v yum >/dev/null; then yum install -y python3 ca-certificates
elif command -v zypper >/dev/null; then zypper --non-interactive install python3 ca-certificates
elif command -v pacman >/dev/null; then pacman -S --noconfirm --needed python ca-certificates
else die "Unknown package manager. Please install Python 3.7+ yourself."
fi
py_ok || die "Python 3.7 or newer is needed at $PY. This system is probably too old."

say "Installing the bot to $DIR"
mkdir -p "$DIR"
chmod 755 "$DIR"
cat > "$DIR/bot.py" <<'__BOT_PY__'
#!/usr/bin/env python3
"""Watches one TixforGigs event and reports changes on Telegram.

Needs Python 3.7+ and no packages. Settings come from environment variables
(see .env.example).
"""
import json
import os
import random
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone

IGNORED = {"dbVersion", "blurHash", "sortOrder"}  # internal noise, not real changes


def env(name, default=None):
    value = os.environ.get(name, "").strip() or default
    if value is None:
        sys.exit(f"Missing setting: {name}")
    return value


def log(msg):
    print(f"{datetime.now():%Y-%m-%d %H:%M:%S} {msg}", flush=True)


class CheckFailed(Exception):
    def __init__(self, msg, retry_after=0):
        super().__init__(msg)
        self.retry_after = retry_after


# ---------- understanding the event ----------

def parse_event(body, event_id):
    """Anything that is not clearly this event is an error, never 'no tickets'."""
    if not body.strip():
        raise CheckFailed("empty response (possibly rate limited or blocked)")
    try:
        event = json.loads(body)
    except ValueError:
        raise CheckFailed("response is not JSON")
    if not isinstance(event, dict) or str(event.get("id")) != str(event_id):
        raise CheckFailed("response is not the expected event")
    if "productGroups" not in event:
        raise CheckFailed("response has no ticket field, the site may have changed")
    return event


def is_future(value, now):
    if not value:
        return False
    try:
        when = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except ValueError:
        return False  # unreadable date: rather alert too early than never
    if when.tzinfo is None:
        when = when.replace(tzinfo=timezone.utc)
    return when > now


def price_of(product):
    total = (product.get("priceInfo") or {}).get("totalPrice")
    if isinstance(total, dict):
        total = total.get("amount", total.get("value"))
    return f" ({total} EUR)" if isinstance(total, (int, float, str)) else ""


def summarize(event, now=None):
    """Returns {key: (status, label)}; status: on_sale, coming_soon, sold_out, reserved."""
    now = now or datetime.now(timezone.utc)
    tickets = {}
    groups = list(event.get("productGroups") or [])
    if event.get("floorPlanGroup"):
        groups.append(event["floorPlanGroup"])
    for group in groups:
        for p in group.get("products") or []:
            start = p.get("availableFromUTC") or p.get("availableFrom")
            if p.get("isSoldOut"):
                status = "sold_out"
            elif p.get("comingSoon") or is_future(start, now):
                status = "coming_soon"
            else:
                status = "on_sale"
            label = f"{p.get('title') or 'Ticket'}{price_of(p)}"
            if status == "coming_soon" and start:
                label += f", from {start}"
            tickets[f"product:{p.get('id')}"] = (status, label)
    for g, group in enumerate(event.get("resaleGroups") or []):
        for r, resale in enumerate(group.get("resales") or []):
            key = f"resale:{resale.get('resaleToken') or f'{g}.{r}'}"
            status = "reserved" if resale.get("reserved") else "on_sale"
            tickets[key] = (status, f"Resale: {group.get('title') or 'Ticket'}")
    return tickets


def flatten(value, path=""):
    out = {}
    if isinstance(value, dict):
        for k, v in value.items():
            if k not in IGNORED:
                out.update(flatten(v, f"{path}.{k}" if path else k))
    elif isinstance(value, list):
        for i, v in enumerate(value):
            name = v.get("id") or v.get("resaleToken") if isinstance(v, dict) else None
            out.update(flatten(v, f"{path}[{name or i}]"))
    elif value is not None:
        out[path] = value
    return out


def diff(old, new, limit=15):
    def short(v):
        text = " ".join(str(v).split())
        return text if len(text) <= 120 else text[:117] + "..."
    lines = []
    for key in sorted(set(old) | set(new)):
        if key not in old:
            lines.append(f"+ {key}: {short(new[key])}")
        elif key not in new:
            lines.append(f"- {key}: {short(old[key])}")
        elif old[key] != new[key]:
            lines.append(f"~ {key}: {short(old[key])} -> {short(new[key])}")
    extra = len(lines) - limit
    return lines[:limit] + ([f"... and {extra} more"] if extra > 0 else [])


STATUS_TEXT = {"on_sale": "ON SALE", "coming_soon": "coming soon",
               "sold_out": "sold out", "reserved": "reserved"}


def ticket_lines(tickets, limit=20):
    lines = [f"- {STATUS_TEXT[s]}: {label}" for s, label in tickets.values()]
    return "\n".join(lines[:limit]) or "- no tickets listed"


# ---------- the bot ----------

class Bot:
    def __init__(self):
        self.event_id = env("EVENT_ID", "79028")
        self.token = env("TELEGRAM_BOT_TOKEN")
        self.chat_id = env("TELEGRAM_CHAT_ID")
        self.poll = max(30, int(env("POLL_SECONDS", "60")))
        self.heartbeat = int(env("HEARTBEAT_SECONDS", "1800"))
        self.sale_repeats = int(env("SALE_REPEATS", "3"))
        self.api = env("API_URL", "https://api.tixforgigs.shop/common/v4.6")
        self.client_id = env("API_CLIENT_ID", "8635262E-7CBA-403B-A679-21CE3C5F0F4A")
        self.telegram = env("TELEGRAM_URL", "https://api.telegram.org")
        self.ping_url = os.environ.get("HEALTHCHECK_URL", "").strip()
        self.state_file = env("STATE_FILE", "state.json")
        self.page = f"https://tixforgigs.shop/de/events/{self.event_id}"
        self.state = self.load()
        self.fails = 0
        self.fail_reported = False
        self.repeats_left = 0
        self.last_ok = None
        self.checks = self.errors = 0

    def load(self):
        try:
            with open(self.state_file, encoding="utf-8") as f:
                state = json.load(f)
            return state if state.get("event_id") == self.event_id else None
        except (OSError, ValueError, AttributeError):
            return None

    def save(self, state):
        tmp = self.state_file + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(state, f, ensure_ascii=False)
        os.replace(tmp, self.state_file)
        self.state = state

    def send(self, text, silent=False):
        """True only if Telegram confirmed the message."""
        data = json.dumps({"chat_id": self.chat_id, "text": text[:4000],
                           "disable_notification": silent}).encode()
        req = urllib.request.Request(f"{self.telegram}/bot{self.token}/sendMessage", data,
                                     {"Content-Type": "application/json"})
        for attempt in range(3):
            try:
                with urllib.request.urlopen(req, timeout=20) as r:
                    if json.load(r).get("ok"):
                        return True
            except Exception as e:  # never log the URL, it contains the token
                log(f"Telegram send failed: {type(e).__name__} {getattr(e, 'code', '')}")
            if attempt < 2:
                time.sleep(2 * (attempt + 1))
        return False

    def fetch(self):
        req = urllib.request.Request(f"{self.api}/events/{self.event_id}", headers={
            "Accept": "application/json", "x-client-id": self.client_id,
            "User-Agent": "personal-ticket-watch/1.0"})
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return parse_event(r.read().decode("utf-8", "replace"), self.event_id)
        except urllib.error.HTTPError as e:
            retry = e.headers.get("Retry-After", "")
            hint = " (event removed?)" if e.code in (404, 410) else ""
            raise CheckFailed(f"HTTP {e.code}{hint}", int(retry) if retry.isdigit() else 0)
        except CheckFailed:
            raise
        except Exception as e:
            raise CheckFailed(f"{type(e).__name__}: {e}")

    def check(self):
        """One check. Returns the number of seconds to wait until the next one."""
        self.checks += 1
        try:
            event = self.fetch()
        except CheckFailed as e:
            self.errors += 1
            self.fails += 1
            log(f"Check failed ({self.fails}x): {e}")
            if self.fails >= 3 and not self.fail_reported:
                self.fail_reported = self.send(
                    f"⚠️ I can't read the event right now, so I could miss a sale!\n"
                    f"Reason: {e}\nI keep trying. Please check yourself: {self.page}")
            return max(min(self.poll * 2 ** (self.fails - 1), 900), e.retry_after)

        self.fails = 0
        self.last_ok = datetime.now()
        if self.fail_reported and self.send("✅ I can read the event again."):
            self.fail_reported = False
        self.process(event)
        self.ping()
        return self.poll * random.uniform(0.9, 1.1)

    def process(self, event):
        tickets = summarize(event)
        new = {"event_id": self.event_id, "fields": flatten(event),
               "tickets": {k: list(v) for k, v in tickets.items()}}
        on_sale = {k for k, v in tickets.items() if v[0] == "on_sale"}
        old = self.state
        old_sale = {k for k, v in (old or {}).get("tickets", {}).items() if v[0] == "on_sale"}
        title = event.get("title")

        if on_sale - old_sale:
            text = (f"🚨🎟 TICKETS ON SALE: {title}\n\n{ticket_lines(tickets)}\n\n"
                    f"Buy now: {self.page}")
            # State is saved only after Telegram confirms, so a failed alert is retried.
            if self.send(text):
                self.save(new)
                self.repeats_left = self.sale_repeats - 1
                log("Sale alert sent")
            return
        if not on_sale:
            self.repeats_left = 0
        elif self.repeats_left > 0:
            if self.send(f"🚨 Reminder, tickets still on sale: {title}\n{self.page}"):
                self.repeats_left -= 1

        if old is None:
            self.save(new)
        elif old["fields"] != new["fields"] or old["tickets"] != new["tickets"]:
            lines = diff(old["fields"], new["fields"]) or ["ticket status changed"]
            if self.send(f"ℹ️ Event page changed: {title}\n\nTickets now:\n"
                         f"{ticket_lines(tickets)}\n\nChanges:\n" + "\n".join(lines)
                         + f"\n\n{self.page}"):
                self.save(new)
                log("Change alert sent")

    def ping(self):
        if self.ping_url:
            try:
                urllib.request.urlopen(self.ping_url, timeout=10).close()
            except Exception as e:
                log(f"Healthcheck ping failed: {type(e).__name__}")

    def status(self):
        tickets = {k: tuple(v) for k, v in (self.state or {}).get("tickets", {}).items()}
        ok = f"{self.last_ok:%d.%m. %H:%M:%S}" if self.last_ok else "never"
        health = "⚠️ currently FAILING" if self.fails else "OK"
        return (f"Checks: {health}, last good check: {ok}\n"
                f"Since last heartbeat: {self.checks} checks, {self.errors} errors\n"
                f"{ticket_lines(tickets)}")

    def run(self):
        log(f"Watching {self.page} every ~{self.poll}s")
        wait = self.check()
        log("First check FAILED" if self.fails else "First check OK")
        self.send(f"🤖 Bot started, watching {self.page}\n{self.status()}")
        self.checks = self.errors = 0
        next_check = time.monotonic() + wait
        next_beat = time.monotonic() + self.heartbeat
        while True:
            time.sleep(max(0, min(next_check, next_beat) - time.monotonic()))
            if time.monotonic() >= next_check:
                try:
                    wait = self.check()
                except Exception as e:  # e.g. full disk: stay alive and say so
                    log(f"Internal error: {type(e).__name__}: {e}")
                    self.errors += 1
                    self.fails += 1
                    wait = self.poll
                    if self.fails == 3:
                        self.send(f"⚠️ Internal bot error: {type(e).__name__}: {e}")
                next_check = time.monotonic() + wait
            if time.monotonic() >= next_beat:
                if self.send(f"💓 Still running\n{self.status()}", silent=not self.fails):
                    self.checks = self.errors = 0
                next_beat = time.monotonic() + self.heartbeat


def show_chat_ids():
    url = f"{env('TELEGRAM_URL', 'https://api.telegram.org')}/bot{env('TELEGRAM_BOT_TOKEN')}/getUpdates"
    with urllib.request.urlopen(url, timeout=20) as r:
        updates = json.load(r)["result"]
    chats = {u["message"]["chat"]["id"]: u["message"]["chat"].get("first_name")
             or u["message"]["chat"].get("title") for u in updates if "message" in u}
    for chat_id, name in chats.items():
        print(f"{chat_id}  {name}")
    if not chats:
        print("No messages found. Send your bot a message first, then run this again.")


if __name__ == "__main__":
    if "--chat-id" in sys.argv:
        show_chat_ids()
    elif "--test" in sys.argv:
        sys.exit(0 if Bot().send("🚨 Test: this is how loud a ticket alert is.") else 1)
    else:
        Bot().run()
__BOT_PY__
chmod 644 "$DIR/bot.py"

if [ -f "$DIR/.env" ]; then
  say "Keeping your existing settings in $DIR/.env"
else
  say "Telegram setup"
  echo "In Telegram, message @BotFather, send /newbot and copy the token."
  while true; do
    read -rp "Type or paste the token: " TOKEN </dev/tty
    if [[ ! $TOKEN =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
      echo "That does not look like a token. Try again."; continue
    fi
    read -rp "Now open your new bot in Telegram, send it 'hi', then press Enter here. " _ </dev/tty
    if FOUND=$(TELEGRAM_BOT_TOKEN="$TOKEN" "$PY" "$DIR/bot.py" --chat-id 2>/dev/null); then break; fi
    echo "Telegram did not accept the token (or is unreachable). Try again."
  done
  while true; do
    echo "Chats that wrote to your bot (ID and name):"
    echo "$FOUND"
    DEFAULT=$(printf '%s\n' "$FOUND" | awk '$1 ~ /^-?[0-9]+$/ {print $1; exit}')
    read -rp "Chat ID to alert [${DEFAULT:-press Enter to search again}]: " CHAT </dev/tty
    CHAT=${CHAT:-$DEFAULT}
    [[ $CHAT =~ ^-?[0-9]+$ ]] && break
    FOUND=$(TELEGRAM_BOT_TOKEN="$TOKEN" "$PY" "$DIR/bot.py" --chat-id 2>/dev/null || true)
  done
  (umask 077; cat > "$DIR/.env.tmp" <<EOF
TELEGRAM_BOT_TOKEN=$TOKEN
TELEGRAM_CHAT_ID=$CHAT
EVENT_ID=79028
POLL_SECONDS=60
HEARTBEAT_SECONDS=1800
SALE_REPEATS=3
HEALTHCHECK_URL=
EOF
  )
  say "Sending a test alert"
  TELEGRAM_BOT_TOKEN="$TOKEN" TELEGRAM_CHAT_ID="$CHAT" "$PY" "$DIR/bot.py" --test \
    || { rm -f "$DIR/.env.tmp"; die "Test message failed. Please run the script again."; }
  mv "$DIR/.env.tmp" "$DIR/.env"
  echo "Sent. Check your phone."
fi

say "Starting the service"
cat > "$UNIT" <<'__UNIT__'
[Unit]
Description=TixforGigs ticket watcher
Wants=network-online.target
After=network-online.target

[Service]
ExecStart=/usr/bin/python3 /opt/ticket-bot/bot.py
EnvironmentFile=/opt/ticket-bot/.env
Environment=STATE_FILE=/var/lib/ticket-bot/state.json
StateDirectory=ticket-bot
DynamicUser=yes
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
__UNIT__
systemctl daemon-reload
systemctl enable ticket-bot
SINCE=$(date '+%Y-%m-%d %H:%M:%S')
systemctl restart ticket-bot

echo "Waiting for the first check of the event page..."
RESULT=
for _ in $(seq 1 45); do
  LOGS=$(journalctl -u ticket-bot --since "$SINCE" --no-pager 2>/dev/null || true)
  case $LOGS in
    *"First check OK"*) RESULT=ok; break ;;
    *"First check FAILED"*) RESULT=failed; break ;;
  esac
  sleep 1
done

if [ "$RESULT" = ok ]; then
  say "Done. The bot is running and can read the event."
else
  journalctl -u ticket-bot --since "$SINCE" --no-pager -n 15 || true
  say "Installed, but the first check did NOT succeed (see log above). The bot keeps trying if it is running."
fi
cat <<EOF

Logs:      sudo journalctl -u ticket-bot -f
Settings:  sudo nano $DIR/.env && sudo systemctl restart ticket-bot
Stop:      sudo systemctl disable --now ticket-bot
EOF
[ "$RESULT" = ok ]
