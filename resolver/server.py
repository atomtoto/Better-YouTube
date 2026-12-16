#!/usr/bin/env python3
"""A resolver for Better YouTube's download feature.

The app plays video through YouTube's embed, which never exposes a media file, so it cannot
download one by itself. This is the piece that resolves one for it: it speaks the app's JSON
shape, and does the extracting with yt-dlp — the tool that is actually maintained against
YouTube's changes, which is the whole reason to run this rather than trust a public service.

Two paths, and the difference matters for what this costs you to run:

  * **Direct.** When YouTube offers a progressive stream (video and audio already in one file) at
    or below the wanted height, the answer is that stream's own CDN URL. The phone fetches it
    straight from Google. This server moves no video at all — it only answers a question.

  * **Muxed.** Above roughly 360p, YouTube usually keeps video and audio apart, and the app plays
    a single file. So the answer is a URL back to `/media` here, which re-resolves and pipes both
    streams through ffmpeg into a fragmented MP4 as it goes. That one *does* run through this
    server, so it costs bandwidth — but it streams rather than staging to disk, so it needs no
    storage and starts immediately.

Deliberately stdlib-only apart from yt-dlp: nothing to keep up to date but the one thing that
needs keeping up to date.

Environment:
  PORT            port to listen on (default 8080)
  PUBLIC_URL      override for the address the *phone* reaches this on. Normally unnecessary:
                  the server reads it off each request, so it is right by construction whether
                  you are on a LAN address, a tunnel or a hosting platform's domain.
  RESOLVER_TOKEN  if set, POST / requires it (Bearer or Api-Key), and /media links are signed
  MAX_HEIGHT      hard ceiling on resolution regardless of what the app asks (default 1080)
  ALLOW_MUX       set to 0 to refuse anything needing muxing, keeping this server bandwidth-free
  MAX_STREAMS     how many muxed downloads it will carry at once (default 2, 0 refuses them)
  SETUP_MINUTES   how long after boot the setup page at / stays open (default 30, 0 disables it)
  COOKIES_FILE    path to a Netscape-format cookies file, for when YouTube demands a sign-in.
                  Read the warning by COOKIES_FILE below before using one.
  PLAYER_CLIENT   comma-separated yt-dlp player clients to try (e.g. "ios,web"). Only worth
                  touching when a yt-dlp issue thread tells you to.
"""

import hashlib
import hmac
import html
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("PORT", "8080"))
PUBLIC_URL = os.environ.get("PUBLIC_URL", "").rstrip("/")
TOKEN = os.environ.get("RESOLVER_TOKEN", "")
MAX_HEIGHT = int(os.environ.get("MAX_HEIGHT", "1080"))
ALLOW_MUX = os.environ.get("ALLOW_MUX", "1") not in ("0", "false", "no")
SETUP_MINUTES = int(os.environ.get("SETUP_MINUTES", "30"))

# How many muxed downloads this server will carry at once. Each one is an ffmpeg reading two
# streams and writing a third, so the cap is about memory and bandwidth rather than politeness:
# the HTTP layer takes a thread per connection and will happily accept a hundred, but the box runs
# out of room long before it runs out of threads. A download turned away can be retried; a machine
# that has started swapping has to be restarted.
# 0 refuses the muxed path the way `ALLOW_MUX=0` does, and 1 makes a queue of every second phone.
MAX_STREAMS = int(os.environ.get("MAX_STREAMS", "2"))
STREAM_SLOTS = threading.BoundedSemaphore(MAX_STREAMS)

# A cookies file makes every request here an authenticated one, which is how you get past a
# YouTube that has decided this address looks automated.
#
# Understand what it costs before reaching for it. The cookies are a live session for whichever
# account exported them, so the downloads become that account's, and using an account from a
# datacenter address is a good way to have it limited or locked. If the choice is between this and
# running the resolver at home, run it at home.
COOKIES_FILE = os.environ.get("COOKIES_FILE", "")
PLAYER_CLIENT = os.environ.get("PLAYER_CLIENT", "")
STARTED_AT = time.time()
# Set the first time a client successfully resolves something, which is the only reliable sign
# that setup actually worked. See `setup_is_open`.
HAS_SERVED = False

# How long a /media link stays valid. Long enough to survive a queue of downloads, short enough
# that a link that leaks is not a standing invitation.
LINK_TTL = 6 * 60 * 60

VIDEO_ID = re.compile(r"^[A-Za-z0-9_-]{11}$")


# --------------------------------------------------------------------------- extraction

def extract(video_id):
    """Everything yt-dlp knows about a video, without downloading any of it."""
    from yt_dlp import YoutubeDL

    options = {
        "quiet": True,
        "no_warnings": True,
        "skip_download": True,
        # The app only ever asks for one video; a link that turns out to be a playlist should
        # resolve to its first entry rather than several minutes of metadata.
        "noplaylist": True,
    }
    if COOKIES_FILE and os.path.exists(COOKIES_FILE):
        options["cookiefile"] = COOKIES_FILE
    if PLAYER_CLIENT:
        options["extractor_args"] = {
            "youtube": {"player_client": [c.strip() for c in PLAYER_CLIENT.split(",") if c.strip()]}
        }

    with YoutubeDL(options) as ydl:
        return ydl.extract_info(f"https://www.youtube.com/watch?v={video_id}", download=False)


def progressive_format(info, max_height):
    """The best already-muxed stream at or below `max_height`, if YouTube offers one.

    This is the cheap answer: one file, playable as is, fetched by the phone straight from
    Google's CDN. MP4 is preferred over WebM because it is what AVPlayer takes without argument.
    """
    candidates = []
    for f in info.get("formats") or []:
        if f.get("vcodec") in (None, "none") or f.get("acodec") in (None, "none"):
            continue
        if not f.get("url"):
            continue
        height = f.get("height") or 0
        if height > max_height:
            continue
        candidates.append(f)

    if not candidates:
        return None
    candidates.sort(key=lambda f: (f.get("ext") == "mp4", f.get("height") or 0, f.get("tbr") or 0))
    return candidates[-1]


def split_formats(info, max_height):
    """The best video-only and audio-only pair to hand ffmpeg."""
    videos, audios = [], []
    for f in info.get("formats") or []:
        if not f.get("url"):
            continue
        has_video = f.get("vcodec") not in (None, "none")
        has_audio = f.get("acodec") not in (None, "none")
        if has_video and not has_audio:
            if (f.get("height") or 0) <= max_height:
                videos.append(f)
        elif has_audio and not has_video:
            audios.append(f)

    if not videos or not audios:
        return None, None
    # avc1 and m4a first: they go into an MP4 container by copy, with nothing to re-encode.
    videos.sort(key=lambda f: (
        str(f.get("vcodec", "")).startswith("avc"), f.get("height") or 0, f.get("tbr") or 0
    ))
    audios.sort(key=lambda f: (f.get("ext") == "m4a", f.get("abr") or 0))
    return videos[-1], audios[-1]


def friendly_error(raw):
    """yt-dlp's message, rewritten where it is a failure someone can actually do something about.

    What comes out of here is shown verbatim in the app, on a phone, to whoever tapped Download.
    yt-dlp writes for a terminal — its bot-check message is three lines of flags and two links to
    a GitHub wiki — and putting that on a phone tells the reader nothing except that something
    technical broke. Anything not recognised is passed through unchanged, because yt-dlp's own
    words are usually the useful ones.
    """
    text = " ".join(str(raw).split())
    low = text.lower()

    if "not a bot" in low or "sign in to confirm you" in low:
        return (
            "YouTube refused this resolver, asking it to prove it isn't automated. That is what "
            "happens at a hosting provider's address — YouTube distrusts datacenter IP ranges, and "
            "no setting here changes its mind. Running the resolver on your home network is the "
            "fix that lasts; a cookies file is the other way, and signs the downloads with a "
            "YouTube account."
        )
    if "age" in low and ("confirm" in low or "restricted" in low):
        return "YouTube age-restricted this video, so it won't hand it over without a signed-in account."
    if "private video" in low:
        return "That video is private."
    if "video unavailable" in low or "removed" in low:
        return "YouTube says that video isn't available any more."
    if "members-only" in low or "join this channel" in low:
        return "That video is members-only on its channel."
    if "live event" in low and "begin" in low:
        return "That is a premiere or a live stream that hasn't started."
    if "unable to download" in low and ("timed out" in low or "timeout" in low):
        return "The resolver couldn't reach YouTube — it may have no working network connection."
    return text


# --------------------------------------------------------------------------- signed links

def sign(video_id, height, expires):
    payload = f"{video_id}:{height}:{expires}".encode()
    return hmac.new(TOKEN.encode(), payload, hashlib.sha256).hexdigest()[:32]


def media_link(video_id, height, base):
    expires = int(time.time()) + LINK_TTL
    query = {"v": video_id, "h": height, "e": expires}
    if TOKEN:
        query["s"] = sign(video_id, height, expires)
    return f"{base}/media?{urllib.parse.urlencode(query)}"


def link_is_valid(params):
    try:
        expires = int(params.get("e", ["0"])[0])
    except ValueError:
        return False
    if expires < time.time():
        return False
    if not TOKEN:
        return True
    given = params.get("s", [""])[0]
    expected = sign(params.get("v", [""])[0], params.get("h", ["0"])[0], expires)
    return hmac.compare_digest(given, expected)


# --------------------------------------------------------------------------- streaming


def stop(process, timeout=10):
    """Ends ffmpeg, and kills it if it will not go.

    `wait(timeout=...)` raises `TimeoutExpired` rather than returning, and letting that out of
    `serve_media` turns one cancelled download into a traceback in the log of a server that is
    otherwise fine. A process stuck writing into a socket nobody is reading is exactly the case
    that needs the harder signal, so it gets one.
    """
    if process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()


# --------------------------------------------------------------------------- HTTP

class Handler(BaseHTTPRequestHandler):
    server_version = "BetterYouTubeResolver/1.0"
    # The extractor, swappable so the HTTP layer can be tested without touching YouTube.
    extractor = staticmethod(extract)

    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    def base_url(self):
        """The address this request arrived on — which is, by definition, one that reaches here.

        Getting this wrong is the classic way to break a self-hosted resolver: a muxed download is
        handed a link built from it, and a link naming `localhost` is one the phone cannot follow.
        So rather than asking to be told, the server reads it off the request. Behind a hosting
        platform or a tunnel the proxy headers carry the outside address; on a LAN the Host header
        is whatever the phone typed. PUBLIC_URL remains as an override for the odd setup where
        neither is true.
        """
        if PUBLIC_URL:
            return PUBLIC_URL
        forwarded = self.headers.get("X-Forwarded-Host") or self.headers.get("Host")
        if not forwarded:
            return f"http://localhost:{PORT}"
        # A proxy chain sends a list; the first entry is the client-facing one.
        host = forwarded.split(",")[0].strip()
        scheme = (self.headers.get("X-Forwarded-Proto") or "").split(",")[0].strip()
        if not scheme:
            scheme = "https" if host.endswith((".fly.dev", ".onrender.com", ".up.railway.app")) else "http"
        return f"{scheme}://{host}"

    # -- helpers

    def send_json(self, status, payload):
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def send_html(self, status, markup):
        body = markup.encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def send_error_json(self, status, code, message):
        # The shape the app reads a refusal out of: it reports `error.message` in the service's
        # own words rather than a generic failure, so this is what the user ends up seeing.
        self.send_json(status, {"status": "error", "error": {"code": code, "message": message}})

    def authorized(self):
        if not TOKEN:
            return True
        header = self.headers.get("Authorization", "")
        # Accept both spellings; the app sends a bare token as Bearer and one typed with its own
        # scheme verbatim.
        for prefix in ("Bearer ", "Api-Key "):
            if header.startswith(prefix) and hmac.compare_digest(header[len(prefix):], TOKEN):
                return True
        return False

    @staticmethod
    def wanted_height(body):
        """The app says the wanted height under several names; any of them will do."""
        for key in ("maxHeight", "videoQuality", "quality", "height"):
            value = body.get(key)
            if value is None:
                continue
            try:
                return max(144, min(MAX_HEIGHT, int(str(value))))
            except ValueError:
                continue
        return MAX_HEIGHT

    @staticmethod
    def video_id(body):
        given = str(body.get("videoId") or "").strip()
        if VIDEO_ID.match(given):
            return given
        url = str(body.get("url") or "")
        for pattern in (r"[?&]v=([A-Za-z0-9_-]{11})", r"youtu\.be/([A-Za-z0-9_-]{11})",
                        r"/(?:embed|shorts|live)/([A-Za-z0-9_-]{11})"):
            found = re.search(pattern, url)
            if found:
                return found.group(1)
        return None

    # -- routes

    def do_GET(self):
        path, _, raw_query = self.path.partition("?")
        if path == "/health":
            return self.send_json(200, {"status": "ok", "mux": ALLOW_MUX, "maxHeight": MAX_HEIGHT})
        if path == "/media":
            return self.serve_media(urllib.parse.parse_qs(raw_query))
        if path == "/":
            return self.serve_setup()
        return self.send_error_json(404, "not_found", "Nothing here. The app posts to /.")

    # -- the setup page

    def setup_is_open(self):
        """Whether the page at / will still hand out the configuration.

        Two conditions, and the second is the one that matters on a free hosting tier. The page
        carries the access token and sits at a guessable subdomain, so it closes on a timer after
        boot — the bargain a device makes by starting up in pairing mode.

        But a free instance sleeps after a few minutes idle and boots again on the next request,
        which would restart that timer over and over and leave the page effectively always open.
        So it also closes for good once anything has successfully resolved through this process:
        that only happens after an app is configured and working, and on a tier that sleeps, the
        request that wakes the service is usually that very app. The timer is then just the window
        before the first download, not a recurring one.
        """
        if HAS_SERVED:
            return False
        return SETUP_MINUTES > 0 and (time.time() - STARTED_AT) < SETUP_MINUTES * 60

    def serve_setup(self):
        base = self.base_url()
        if not self.setup_is_open():
            return self.send_html(403, SETUP_CLOSED_HTML)

        query = {"endpoint": base}
        if TOKEN:
            query["token"] = TOKEN
        link = "betteryoutube://downloads?" + urllib.parse.urlencode(query)

        remaining = int((SETUP_MINUTES * 60 - (time.time() - STARTED_AT)) / 60) + 1
        warning = "" if TOKEN else (
            '<p class="warn">No access token is set, so anyone who finds this address can use '
            'this resolver. Set <code>RESOLVER_TOKEN</code> and restart to close it.</p>'
        )
        self.send_html(200, SETUP_HTML.format(
            link=html.escape(link, quote=True),
            endpoint=html.escape(base),
            token=html.escape(TOKEN) if TOKEN else "—",
            remaining=remaining,
            warning=warning,
        ))

    def do_POST(self):
        if self.path.partition("?")[0] not in ("/", "/resolve"):
            return self.send_error_json(404, "not_found", "Nothing here. The app posts to /.")
        if not self.authorized():
            return self.send_error_json(401, "unauthorized", "Wrong or missing token.")

        try:
            length = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(length) or b"{}")
        except (ValueError, TypeError):
            return self.send_error_json(400, "bad_request", "That wasn't JSON.")
        if not isinstance(body, dict):
            return self.send_error_json(400, "bad_request", "Expected a JSON object.")

        video_id = self.video_id(body)
        if not video_id:
            return self.send_error_json(400, "bad_url", "No YouTube video id in that request.")
        height = self.wanted_height(body)

        try:
            info = self.extractor(video_id)
        except Exception as error:  # yt-dlp raises a family of these; the message is the useful part
            return self.send_error_json(
                502, "extract_failed",
                friendly_error(error) or "yt-dlp couldn't read that video."
            )

        global HAS_SERVED
        chosen = progressive_format(info, height)
        if chosen:
            HAS_SERVED = True
            return self.send_json(200, {
                "status": "ok",
                "url": chosen["url"],
                "filename": f"{video_id}.{chosen.get('ext') or 'mp4'}",
                "height": chosen.get("height"),
                "size": chosen.get("filesize") or chosen.get("filesize_approx"),
                "muxed": False,
            })

        if not ALLOW_MUX:
            return self.send_error_json(409, "needs_mux", (
                "YouTube only offers this one as separate video and audio streams, and this "
                "resolver is set not to join them. Ask for a lower quality, or set ALLOW_MUX=1."
            ))
        video, audio = split_formats(info, height)
        if not video or not audio:
            return self.send_error_json(404, "no_format", "No usable stream at or below that height.")
        if not shutil.which("ffmpeg"):
            return self.send_error_json(500, "no_ffmpeg", "This one needs joining and ffmpeg isn't installed here.")

        HAS_SERVED = True
        return self.send_json(200, {
            "status": "ok",
            "url": media_link(video_id, video.get("height") or height, self.base_url()),
            "filename": f"{video_id}.mp4",
            "height": video.get("height"),
            "muxed": True,
        })

    def serve_media(self, params):
        if not link_is_valid(params):
            return self.send_error_json(403, "bad_link", "That download link has expired.")
        video_id = params.get("v", [""])[0]
        if not VIDEO_ID.match(video_id):
            return self.send_error_json(400, "bad_url", "Not a video id.")
        try:
            height = min(MAX_HEIGHT, int(params.get("h", [str(MAX_HEIGHT)])[0]))
        except ValueError:
            height = MAX_HEIGHT

        # Re-resolved now rather than carried in the link: YouTube's media URLs are short-lived,
        # and one minted at resolve time would often be dead by the time the queue reaches it.
        try:
            info = self.extractor(video_id)
        except Exception as error:
            return self.send_error_json(502, "extract_failed", friendly_error(error))

        video, audio = split_formats(info, height)
        if not video or not audio:
            return self.send_error_json(404, "no_format", "No usable stream at or below that height.")

        # A slot is taken before the first byte and given back when the stream ends, whichever way
        # it ends. Refused rather than queued: the app retries a download on its own, and a request
        # parked on a semaphore is one the phone has already given up waiting for.
        if not STREAM_SLOTS.acquire(blocking=False):
            return self.send_error_json(429, "busy", (
                "The resolver is already joining as many downloads as it will at once. "
                "Try again in a moment."
            ))
        try:
            # `frag_keyframe+empty_moov` is what makes an MP4 writable to a pipe: an ordinary one
            # puts its index at the end, which needs a seekable output. A fragmented one plays fine
            # in AVPlayer and starts arriving immediately.
            command = [
                "ffmpeg", "-hide_banner", "-loglevel", "error",
                "-i", video["url"], "-i", audio["url"],
                "-map", "0:v:0", "-map", "1:a:0", "-c", "copy",
                "-movflags", "frag_keyframe+empty_moov+default_base_moof",
                "-f", "mp4", "pipe:1",
            ]

            self.send_response(200)
            self.send_header("Content-Type", "video/mp4")
            # No Content-Length: the size isn't known until it has all been muxed. The app shows a
            # bar without a percentage in that case rather than a wrong one.
            self.send_header("Content-Disposition", f'attachment; filename="{video_id}.mp4"')
            self.end_headers()

            process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            try:
                shutil.copyfileobj(process.stdout, self.wfile, length=256 * 1024)
            except (BrokenPipeError, ConnectionResetError):
                # The phone hung up — a cancelled or paused download. Nothing to report.
                pass
            finally:
                process.stdout.close()
                stop(process)
        finally:
            STREAM_SLOTS.release()


# A page rather than a JSON blob because of who reads it: someone who has just deployed this and
# now has to get the address and token into an app on their phone. Opened on the phone, the button
# is the entire setup — the app takes it from there and asks them to confirm. Self-contained, with
# no fonts, scripts or images to fetch, so it renders on a phone with a flaky connection.
SETUP_HTML = """<!doctype html>
<html lang="en"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Set up Better YouTube</title>
<style>
  :root {{ color-scheme: light dark; --bg: #f6f6f7; --card: #fff; --line: #e3e3e6; --dim: #6b6b70; }}
  @media (prefers-color-scheme: dark) {{
    :root {{ --bg: #131315; --card: #1d1d20; --line: #313136; --dim: #9a9aa2; }}
  }}
  body {{ margin: 0; padding: 32px 20px; background: var(--bg);
         font: 16px/1.5 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; }}
  main {{ max-width: 30rem; margin: 0 auto; }}
  h1 {{ font-size: 1.4rem; margin: 0 0 6px; }}
  p {{ color: var(--dim); margin: 0 0 18px; }}
  .btn {{ display: block; text-align: center; text-decoration: none; font-weight: 600;
          background: #d81f26; color: #fff; padding: 16px; border-radius: 14px; margin: 22px 0 10px; }}
  .card {{ background: var(--card); border: 1px solid var(--line); border-radius: 14px;
           padding: 14px 16px; margin-top: 18px; }}
  dt {{ font-size: .78rem; text-transform: uppercase; letter-spacing: .04em; color: var(--dim); }}
  dd {{ margin: 2px 0 14px; font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
        font-size: .9rem; word-break: break-all; }}
  dd:last-child {{ margin-bottom: 0; }}
  .warn {{ color: #b45309; }}
  footer {{ color: var(--dim); font-size: .8rem; margin-top: 22px; }}
</style></head><body><main>
  <h1>Your resolver is running</h1>
  <p>Open this page <strong>on the phone</strong> and tap the button. Better YouTube will ask you
     to confirm, and that is the whole setup.</p>
  <a class="btn" href="{link}">Set up Better YouTube</a>
  <p style="font-size:.85rem">Nothing happens when you tap it? The app isn't installed on this
     device — open this page on the phone that has it, or type the two values below into
     Settings&nbsp;&rarr;&nbsp;Downloads.</p>
  <div class="card"><dl>
    <dt>Address</dt><dd>{endpoint}</dd>
    <dt>Token</dt><dd>{token}</dd>
  </dl></div>
  {warning}
  <footer>This page closes about {remaining} minute(s) from now, because it shows the token.
     Restarting the service opens it again.</footer>
</main></body></html>"""

SETUP_CLOSED_HTML = """<!doctype html>
<html lang="en"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Setup closed</title>
<style>
  :root {{ color-scheme: light dark; }}
  body {{ margin: 0; padding: 40px 20px; font: 16px/1.5 -apple-system, BlinkMacSystemFont, sans-serif; }}
  main {{ max-width: 30rem; margin: 0 auto; }}
  h1 {{ font-size: 1.3rem; }}
  p {{ color: #6b6b70; }}
</style></head><body><main>
  <h1>Setup is closed</h1>
  <p>This page shows the access token, so it only stays open for a while after the service starts.
     The resolver itself is running normally — this is only the setup page.</p>
  <p>It closes for good once a download has worked, and otherwise a while after the service
     starts. Restart the service to open it again.</p>
</main></body></html>""".replace("{{", "{").replace("}}", "}")


def main():
    if not TOKEN:
        sys.stderr.write(
            "warning: RESOLVER_TOKEN is not set, so anyone who can reach this port can use it. "
            "Fine on a network you trust; set one before putting this on the internet.\n"
        )
    if SETUP_MINUTES > 0:
        sys.stderr.write(
            f"open the address you reach this on in a browser within {SETUP_MINUTES} minutes to "
            "set up the app in one tap.\n"
        )
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    sys.stderr.write(f"resolver listening on :{PORT}\n")
    server.serve_forever()


if __name__ == "__main__":
    main()
