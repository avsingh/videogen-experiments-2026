"""Public gateway for the Matrix-Game 4.0 browser demo.

The upstream demo serves exactly one trusted player on 127.0.0.1. This gateway sits between
Caddy (HTTPS) and the upstream server and adds what a shared link needs:

* a passcode login (signed cookie),
* a first-come queue with one active player and a time limit per turn,
* proxying of the upstream page, API and control WebSocket for the active player only,
  with Host/Origin rewritten to the loopback values the upstream server insists on,
* proxying of WHEP (WebRTC signalling) to MediaMTX, so the browser never needs 127.0.0.1,
* optional self-termination of the Lambda instance after a period with no visitors.

Run with the model environment's Python (it only needs aiohttp):
    python gateway.py --passcode-file ~/.mg4/passcode --public-origin https://1-2-3-4.sslip.io
"""
from __future__ import annotations

import argparse
import asyncio
import base64
import hashlib
import hmac
import html
import json
import logging
import re
import secrets
import time
from dataclasses import dataclass, field
from pathlib import Path

import aiohttp
from aiohttp import web

LOG = logging.getLogger("gateway")
COOKIE = "mg4gw"
UPSTREAM_ORIGIN = "http://127.0.0.1:8025"   # the only Origin the upstream server accepts

# Upstream paths the active player may reach (everything else is refused).
STATIC_GET = re.compile(r"^/(|mediamtx-reader\.js|hud\.js|audio\.js|racing\.js|mediamtx-reader\.LICENSE|api/status"
                        r"|audio/[0-6]\.wav|racing-audio/(engine-loop|tire-loop|tire-front-loop|impact-medium|impact-heavy)\.wav)$")
API_SESSION = re.compile(r"^/api/([0-9a-f]{32})/(stop|ws)$")
WHEP = re.compile(r"^/native-([0-9a-f]{32})/whep(/[A-Za-z0-9-]{1,64})?$")
FORWARD_REQUEST_HEADERS = ("Content-Type", "Accept", "If-Match")
FORWARD_RESPONSE_HEADERS = ("Content-Type", "Location", "ETag", "Accept-Patch", "Link", "Cache-Control")


@dataclass
class Visitor:
    vid: str
    joined: float = field(default_factory=time.monotonic)
    seen: float = field(default_factory=time.monotonic)


@dataclass
class Turn:
    vid: str
    granted: float
    deadline: float
    seen: float
    session_id: str | None = None
    sockets: set = field(default_factory=set)


class Gateway:
    def __init__(self, args):
        self.args = args
        self.passcode = Path(args.passcode_file).expanduser().read_text().strip()
        if len(self.passcode) < 6:
            raise SystemExit("Passcode must be at least 6 characters")
        self.secret = secrets.token_bytes(32)          # restarting the gateway logs everyone out
        self.queue: dict[str, Visitor] = {}            # insertion order = queue order
        self.turn: Turn | None = None
        self.failures: dict[str, list[float]] = {}     # ip -> failed login timestamps
        self.last_activity = time.monotonic()
        self.http: aiohttp.ClientSession | None = None
        self.slot = args.slot_minutes * 60

    # ---- identity -----------------------------------------------------------------------
    def sign(self, vid: str) -> str:
        mac = hmac.new(self.secret, vid.encode(), hashlib.sha256).digest()
        return vid + "." + base64.urlsafe_b64encode(mac[:18]).decode()

    def visitor(self, request) -> str | None:
        value = request.cookies.get(COOKIE, "")
        vid, _, _ = value.partition(".")
        if vid and hmac.compare_digest(self.sign(vid), value):
            return vid
        return None

    def client_ip(self, request) -> str:
        forwarded = request.headers.get("X-Forwarded-For", "")
        return forwarded.split(",")[-1].strip() if forwarded else (request.remote or "?")

    def origin_ok(self, request) -> bool:
        origin = request.headers.get("Origin")
        if origin is None:
            return request.method in ("GET", "HEAD")
        return origin == self.public_origin(request)

    def public_origin(self, request) -> str:
        return self.args.public_origin or f"{request.scheme}://{request.host}"

    def is_player(self, vid: str | None) -> bool:
        return vid is not None and self.turn is not None and self.turn.vid == vid

    # ---- queue ------------------------------------------------------------------------------
    def touch(self, vid: str):
        now = time.monotonic()
        self.last_activity = now
        if self.is_player(vid):
            self.turn.seen = now
        elif vid in self.queue:
            self.queue[vid].seen = now

    def position(self, vid: str) -> int | None:
        for i, key in enumerate(self.queue):
            if key == vid:
                return i + 1
        return None

    async def end_turn(self, reason: str):
        turn, self.turn = self.turn, None
        if turn is None:
            return
        LOG.info("Turn of %s ended: %s", turn.vid[:8], reason)
        for ws in list(turn.sockets):
            await ws.close(message=reason.encode()[:120])
        if turn.session_id:
            try:
                async with self.http.post(f"{self.args.upstream}/api/{turn.session_id}/stop", json={},
                                          headers={"Origin": UPSTREAM_ORIGIN}) as response:
                    await response.read()
            except aiohttp.ClientError as exc:
                LOG.warning("Could not stop upstream session: %s", exc)

    async def scheduler(self):
        while True:
            await asyncio.sleep(1)
            now = time.monotonic()
            for vid in [v for v, w in self.queue.items() if now - w.seen > self.args.stale_seconds]:
                del self.queue[vid]
            if self.turn:
                if now >= self.turn.deadline:
                    await self.end_turn("time is up")
                elif now - self.turn.seen > self.args.stale_seconds:
                    await self.end_turn("player left")
            if self.turn is None and self.queue:
                vid = next(iter(self.queue))
                del self.queue[vid]
                self.turn = Turn(vid, now, now + self.slot, now)
                LOG.info("Turn granted to %s (%d waiting)", vid[:8], len(self.queue))
            await self.idle_check(now)

    async def idle_check(self, now: float):
        minutes = self.args.idle_terminate_minutes
        if not minutes or self.turn or self.queue or now - self.last_activity < minutes * 60:
            return
        key = Path(self.args.lambda_key_file).expanduser().read_text().strip()
        LOG.warning("No visitors for %g min: terminating instance %s", minutes, self.args.lambda_instance_id)
        try:
            async with self.http.post(f"{self.args.lambda_api}/instance-operations/terminate",
                                      json={"instance_ids": [self.args.lambda_instance_id]},
                                      auth=aiohttp.BasicAuth(key, "")) as response:
                LOG.warning("Terminate request: HTTP %s %s", response.status, (await response.text())[:300])
        except aiohttp.ClientError as exc:
            LOG.error("Terminate request failed: %s", exc)
        self.last_activity = now   # don't hammer the API if it failed

    # ---- gateway pages ----------------------------------------------------------------------
    async def login_page(self, request, error=""):
        message = f'<p class="err">{html.escape(error)}</p>' if error else ""
        return web.Response(content_type="text/html", text=PAGE.format(title="Matrix-Game 4.0 demo", body=f"""
<h1>Matrix-Game 4.0 demo</h1><p>A playable game rendered live by a video model on a cloud GPU.</p>
<form method="post" action="/gw/login"><input name="passcode" type="password" placeholder="Passcode" autofocus required>
<button>Enter</button></form>{message}"""))

    async def login(self, request):
        ip, now = self.client_ip(request), time.monotonic()
        recent = [t for t in self.failures.get(ip, []) if now - t < 900]
        if len(recent) >= 10:
            raise web.HTTPTooManyRequests(text="Too many attempts; try again in 15 minutes.")
        if not self.origin_ok(request):
            raise web.HTTPForbidden(text="Cross-site request rejected")
        form = await request.post()
        if not hmac.compare_digest(str(form.get("passcode", "")).encode(), self.passcode.encode()):
            self.failures[ip] = recent + [now]
            return await self.login_page(request, "Wrong passcode.")
        vid = self.visitor(request) or secrets.token_hex(16)
        response = web.HTTPSeeOther("/")
        response.set_cookie(COOKIE, self.sign(vid), httponly=True, samesite="Lax", max_age=12 * 3600,
                            secure=self.public_origin(request).startswith("https://"))
        self.last_activity = now
        raise response

    async def root(self, request):
        vid = self.visitor(request)
        if vid is None:
            raise web.HTTPSeeOther("/gw/login")
        self.touch(vid)
        if self.is_player(vid):
            return await self.proxy(request, vid)
        if vid not in self.queue:
            self.queue[vid] = Visitor(vid)
        raise web.HTTPSeeOther("/gw/wait")

    async def wait_page(self, request):
        if self.visitor(request) is None:
            raise web.HTTPSeeOther("/gw/login")
        return web.Response(content_type="text/html", text=PAGE.format(title="Waiting to play", body=WAIT_BODY))

    async def state(self, request):
        vid = self.visitor(request)
        if vid is None:
            raise web.HTTPUnauthorized()
        self.touch(vid)
        now = time.monotonic()
        playing = self.is_player(vid)
        position = self.position(vid)
        return web.json_response(dict(
            playing=playing, queued=position is not None, position=position,
            waiting=len(self.queue), slot_minutes=self.args.slot_minutes,
            remaining=round(self.turn.deadline - now) if playing else None,
            busy=self.turn is not None and not playing))

    async def join(self, request):
        vid = self.visitor(request)
        if vid is None or not self.origin_ok(request):
            raise web.HTTPForbidden()
        if not self.is_player(vid) and vid not in self.queue:
            self.queue[vid] = Visitor(vid)
        self.touch(vid)
        return web.json_response({"ok": True})

    async def leave(self, request):
        vid = self.visitor(request)
        if vid is None or not self.origin_ok(request):
            raise web.HTTPForbidden()
        self.queue.pop(vid, None)
        if self.is_player(vid):
            await self.end_turn("player finished")
        return web.json_response({"ok": True})

    async def player_js(self, request):
        return web.Response(text=PLAYER_JS, content_type="application/javascript")

    async def health(self, request):
        return web.json_response({"ok": True, "playing": self.turn is not None, "waiting": len(self.queue)})

    # ---- proxying (active player only) ---------------------------------------------------
    async def proxy(self, request, vid=None):
        vid = vid or self.visitor(request)
        if not self.is_player(vid):
            raise web.HTTPForbidden(text="It's not your turn. Go back to the waiting page.")
        if not self.origin_ok(request):
            raise web.HTTPForbidden(text="Cross-site request rejected")
        self.touch(vid)
        path, method = request.path, request.method
        whep = WHEP.match(path)
        api = API_SESSION.match(path)
        if whep:
            if whep.group(1) != self.turn.session_id or method not in ("POST", "PATCH", "DELETE", "OPTIONS"):
                raise web.HTTPForbidden()
            target = self.args.mediamtx + path
        elif api:
            if api.group(1) != self.turn.session_id:
                raise web.HTTPForbidden()
            if api.group(2) == "ws":
                return await self.proxy_ws(request)
            if method != "POST":
                raise web.HTTPMethodNotAllowed(method, ["POST"])
            target = self.args.upstream + path
        elif path == "/api/start" and method == "POST":
            target = self.args.upstream + path
        elif STATIC_GET.match(path) and method in ("GET", "HEAD"):
            target = self.args.upstream + path
        else:
            raise web.HTTPNotFound()

        headers = {k: request.headers[k] for k in FORWARD_REQUEST_HEADERS if k in request.headers}
        if "Origin" in request.headers:
            headers["Origin"] = UPSTREAM_ORIGIN
        body = await request.read() if request.can_read_body else None
        async with self.http.request(method, target, params=request.query, data=body, headers=headers,
                                     allow_redirects=False) as upstream:
            payload = await upstream.read()
            out = {k: upstream.headers[k] for k in FORWARD_RESPONSE_HEADERS if k in upstream.headers}
            if path == "/api/start" and upstream.status == 200:
                info = json.loads(payload)
                self.turn.session_id = info["id"]
                info["whep"] = f"{self.public_origin(request)}/native-{info['id']}/whep"
                payload = json.dumps(info).encode()
            elif path == "/" and upstream.status == 200:
                payload = payload.replace(b"</body>", b'<script src="/gw/player.js"></script></body>', 1)
            if path == "/" or path.startswith("/api/"):
                out["Cache-Control"] = "no-store"
            return web.Response(status=upstream.status, body=payload, headers=out)

    async def proxy_ws(self, request):
        turn = self.turn
        client = web.WebSocketResponse(max_msg_size=16384, heartbeat=10)
        await client.prepare(request)
        turn.sockets.add(client)
        try:
            async with self.http.ws_connect(self.args.upstream.replace("http", "ws", 1) + request.path,
                                            headers={"Origin": UPSTREAM_ORIGIN}, max_msg_size=4 << 20) as upstream:
                async def up():
                    async for msg in client:
                        if msg.type == aiohttp.WSMsgType.TEXT:
                            await upstream.send_str(msg.data)
                        elif msg.type == aiohttp.WSMsgType.BINARY:
                            await upstream.send_bytes(msg.data)
                        if self.is_player(turn.vid):
                            turn.seen = time.monotonic()
                    await upstream.close()

                async def down():
                    async for msg in upstream:
                        if msg.type == aiohttp.WSMsgType.TEXT:
                            await client.send_str(msg.data)
                        elif msg.type == aiohttp.WSMsgType.BINARY:
                            await client.send_bytes(msg.data)
                    await client.close()

                tasks = [asyncio.create_task(up()), asyncio.create_task(down())]
                _, pending = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
                for task in pending:
                    task.cancel()
        except aiohttp.ClientError as exc:
            LOG.warning("Upstream WebSocket failed: %s", exc)
        finally:
            turn.sockets.discard(client)
            await client.close()
        return client

    # ---- app --------------------------------------------------------------------------------
    def app(self) -> web.Application:
        app = web.Application(client_max_size=1 << 20)
        app.router.add_get("/gw/login", self.login_page)
        app.router.add_post("/gw/login", self.login)
        app.router.add_get("/gw/wait", self.wait_page)
        app.router.add_get("/gw/state", self.state)
        app.router.add_post("/gw/join", self.join)
        app.router.add_post("/gw/leave", self.leave)
        app.router.add_get("/gw/player.js", self.player_js)
        app.router.add_get("/gw/health", self.health)
        app.router.add_get("/", self.root)
        app.router.add_route("*", "/{tail:.*}", self.proxy)

        async def startup(app):
            self.http = aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=None, sock_connect=10))
            app["scheduler"] = asyncio.create_task(self.scheduler())

        async def cleanup(app):
            app["scheduler"].cancel()
            await self.end_turn("gateway stopping")
            await self.http.close()

        app.on_startup.append(startup)
        app.on_cleanup.append(cleanup)
        return app


PAGE = """<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>{title}</title><style>
:root{{--bg:#111;--fg:#eee;--muted:#999;--accent:#2f7d5b;--err:#e06c6c}}
body{{margin:0;min-height:100vh;display:grid;place-items:center;background:var(--bg);color:var(--fg);font:16px/1.5 system-ui,sans-serif}}
main{{max-width:30rem;padding:2rem 1rem;text-align:center}} h1{{font-size:1.5rem;margin:0 0 .5rem}} p{{color:var(--muted)}}
input,button{{font:inherit;padding:.6rem .9rem;border-radius:.4rem;border:1px solid #444;background:#1c1c1c;color:var(--fg)}}
button{{background:var(--accent);border-color:var(--accent);cursor:pointer}} .err{{color:var(--err)}} .big{{font-size:2.5rem;color:var(--fg);margin:.5rem 0}}
</style></head><body><main>{body}</main></body></html>"""

WAIT_BODY = """<h1>Matrix-Game 4.0 demo</h1><p id="msg">Joining the queue…</p><p class="big" id="pos"></p>
<p id="detail"></p><button id="leave">Leave the queue</button>
<script>
const $=id=>document.getElementById(id);
let left=false;
async function poll(){
  if(left)return;
  try{
    const s=await (await fetch('/gw/state',{cache:'no-store'})).json();
    if(s.playing){location.href='/';return;}
    if(!s.queued){await fetch('/gw/join',{method:'POST'});}
    else{
      $('msg').textContent=s.position===1&&!s.busy?'Your turn is starting…':'You are in line.';
      $('pos').textContent='#'+s.position;
      $('detail').textContent='Each turn lasts up to '+Math.round(s.slot_minutes)+' minutes. Keep this tab open: you\\'ll be taken to the game automatically.';
    }
  }catch(e){$('msg').textContent='Connection problem; retrying…';}
  setTimeout(poll,3000);
}
$('leave').onclick=async()=>{
  if(left){left=false;$('leave').textContent='Leave the queue';poll();return;}
  left=true;await fetch('/gw/leave',{method:'POST'});
  $('msg').textContent='You left the queue.';$('pos').textContent='';$('detail').textContent='';$('leave').textContent='Join again';};
poll();
</script>"""

PLAYER_JS = """(()=>{
const bar=document.createElement('div');
bar.style.cssText='position:fixed;left:50%;bottom:8px;transform:translateX(-50%);z-index:9999;padding:4px 12px;border-radius:6px;background:rgba(0,0,0,.7);color:#eee;font:13px system-ui,sans-serif;display:flex;gap:10px;align-items:center';
const text=document.createElement('span');const done=document.createElement('button');
done.textContent='Finish turn';done.style.cssText='font:inherit;padding:2px 8px;border-radius:4px;border:0;background:#7d2f2f;color:#fff;cursor:pointer';
done.onclick=async()=>{await fetch('/gw/leave',{method:'POST'});location.href='/gw/wait';};
bar.append(text,done);document.body.append(bar);
async function beat(){
  try{
    const s=await (await fetch('/gw/state',{cache:'no-store'})).json();
    if(!s.playing){
      text.textContent='Your turn has ended. ';done.textContent='Join the queue again';
      done.onclick=()=>{location.href='/';};return;
    }
    const m=Math.floor(s.remaining/60),sec=String(s.remaining%60).padStart(2,'0');
    text.textContent='Time left: '+m+':'+sec+(s.waiting?' · '+s.waiting+' waiting':'');
  }catch(e){text.textContent='Connection problem…';}
  setTimeout(beat,5000);
}
beat();
})();"""


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--listen", default="127.0.0.1:8080")
    parser.add_argument("--upstream", default="http://127.0.0.1:8025")
    parser.add_argument("--mediamtx", default="http://127.0.0.1:8890")
    parser.add_argument("--public-origin", default="", help="e.g. https://1-2-3-4.sslip.io (used for links and CSRF checks)")
    parser.add_argument("--passcode-file", required=True)
    parser.add_argument("--slot-minutes", type=float, default=10)
    parser.add_argument("--stale-seconds", type=int, default=20, help="drop players/waiters not seen for this long")
    parser.add_argument("--idle-terminate-minutes", type=float, default=0, help="0 = never terminate the instance")
    parser.add_argument("--lambda-instance-id", default="")
    parser.add_argument("--lambda-key-file", default="~/.mg4/lambda_api_key")
    parser.add_argument("--lambda-api", default="https://cloud.lambdalabs.com/api/v1")
    args = parser.parse_args()
    if args.idle_terminate_minutes and not (args.lambda_instance_id and Path(args.lambda_key_file).expanduser().is_file()):
        parser.error("--idle-terminate-minutes needs --lambda-instance-id and an API key file")
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    host, port = args.listen.rsplit(":", 1)
    web.run_app(Gateway(args).app(), host=host, port=int(port), access_log=None)


if __name__ == "__main__":
    main()
