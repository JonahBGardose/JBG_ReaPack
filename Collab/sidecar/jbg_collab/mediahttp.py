"""Scambio dei file audio via HTTP fra i due sidecar (PROTOCOL §4.3).

- ``MediaServer``: piccolo server che dà SOLO i file annunciati (registrati
  con un token) e SOLO a chi manda il codice di sessione giusto.
- ``download``: scarica un file dall'altro sidecar, a blocchi, in modo sicuro
  (prima ``<destinazione>.part``, poi rinomina).

Solo libreria standard. Nessun file viene caricato tutto in memoria.
"""

from __future__ import annotations

import hmac
import http.client
import os
import socket
import threading
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# Dimensione dei blocchi di lettura/scrittura (1 MB).
BLOCK = 1024 * 1024
HEADER = "X-JBG-Code"


class MediaError(Exception):
    """Lo scarico di un file audio è fallito."""


def _code_bytes(code: str) -> bytes:
    return code.encode("utf-8", "surrogatepass")


# ---------------------------------------------------------------------------
# Server
# ---------------------------------------------------------------------------

class _Handler(BaseHTTPRequestHandler):
    """Risponde a ``GET /m/<token>``. Tutto il resto è 404."""

    server_version = "JBGCollab/1"
    sys_version = ""
    timeout = 60  # secondi: un collegamento fermo non resta appeso per sempre

    def log_message(self, format, *args):  # noqa: A002 - firma della libreria
        """Nessuna riga su stderr per ogni richiesta."""

    def _fail(self, status: int) -> None:
        """Risposta di errore senza corpo."""
        self.close_connection = True
        self.send_response(status)
        self.send_header("Content-Length", "0")
        self.send_header("Connection", "close")
        self.end_headers()

    def do_GET(self) -> None:  # noqa: N802 - nome voluto dalla libreria
        owner: MediaServer = self.server.jbg_owner
        path = self.path.split("?", 1)[0].split("#", 1)[0]
        if not path.startswith("/m/"):
            return self._fail(404)
        token = urllib.parse.unquote(path[3:])
        if not token or "/" in token:
            return self._fail(404)
        # Prima il codice: chi non lo ha non scopre nemmeno quali token esistono.
        if not owner._code_ok(self.headers.get(HEADER)):
            return self._fail(403)
        abs_path = owner._lookup(token)
        if abs_path is None:
            return self._fail(404)
        try:
            f = open(abs_path, "rb")
        except OSError:
            return self._fail(404)  # file sparito (o non leggibile)
        with f:
            try:
                remaining = os.fstat(f.fileno()).st_size
            except OSError:
                return self._fail(404)
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(remaining))
            self.end_headers()
            try:
                # A blocchi, e mai più byte di quelli dichiarati.
                while remaining > 0:
                    block = f.read(min(BLOCK, remaining))
                    if not block:
                        # Il file si è accorciato: chi scarica se ne accorge dalla dimensione.
                        self.close_connection = True
                        break
                    self.wfile.write(block)
                    remaining -= len(block)
            except OSError:
                # Chi scaricava ha chiuso il collegamento: niente da fare.
                self.close_connection = True


class _Server(ThreadingHTTPServer):
    daemon_threads = True
    # Su Windows "riusa indirizzo" lascerebbe aprire due server sulla stessa porta.
    allow_reuse_address = os.name != "nt"
    jbg_owner: "MediaServer"


class _Server6(_Server):
    address_family = socket.AF_INET6


class MediaServer:
    """Server HTTP dei file audio. Gira in un thread a parte (daemon)."""

    def __init__(self, host: str, port: int, code: str):
        self._host = host
        self._port = port
        self._code = _code_bytes(code)
        self._files: dict[str, str] = {}
        self._lock = threading.Lock()
        self._httpd: _Server | None = None
        self._thread: threading.Thread | None = None

    def register(self, token: str, abs_path: str) -> None:
        """Annuncia un file: da ora ``GET /m/<token>`` dà ``abs_path``. Si può chiamare da ogni thread."""
        with self._lock:
            self._files[token] = abs_path

    def _lookup(self, token: str) -> str | None:
        with self._lock:
            return self._files.get(token)

    def _code_ok(self, value: str | None) -> bool:
        """Confronta il codice ricevuto con quello di sessione, a tempo costante."""
        if value is None:
            return False
        # http.server legge le intestazioni come latin-1: si torna ai byte originali.
        try:
            got = value.encode("latin-1")
        except UnicodeEncodeError:
            return False
        return hmac.compare_digest(got, self._code)

    def start(self) -> int:
        """Avvia il server e ritorna la porta vera (con ``port=0`` ne sceglie una libera).

        Se la porta è occupata solleva ``OSError``.
        """
        if self._httpd is not None:
            return self._httpd.server_address[1]
        cls = _Server6 if ":" in self._host else _Server
        httpd = cls((self._host, self._port), _Handler)
        httpd.jbg_owner = self
        thread = threading.Thread(
            target=httpd.serve_forever,
            kwargs={"poll_interval": 0.2},
            name="jbg-media-http",
            daemon=True,
        )
        thread.start()
        self._httpd, self._thread = httpd, thread
        return httpd.server_address[1]

    def stop(self) -> None:
        """Ferma il server e libera la porta. Si può chiamare più volte."""
        httpd, thread = self._httpd, self._thread
        self._httpd = self._thread = None
        if httpd is None:
            return
        httpd.shutdown()
        httpd.server_close()
        if thread is not None:
            thread.join(timeout=5)


# ---------------------------------------------------------------------------
# Scarico
# ---------------------------------------------------------------------------

class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Non seguire i reindirizzamenti: il codice non deve finire su un altro computer."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def _remove_quiet(path: str) -> None:
    try:
        os.remove(path)
    except OSError:
        pass


def download(host: str, port: int, token: str, code: str, dest: str, size: int,
             timeout: float = 30.0) -> None:
    """Scarica il file ``token`` da ``host:port`` e lo salva in ``dest``.

    Bloccante. Scrive prima ``dest + ".part"``, controlla che i byte ricevuti
    siano ``size`` (se ``size >= 0``), poi rinomina. Crea le cartelle mancanti.
    Se qualcosa va storto cancella il ``.part`` e solleva ``MediaError``.
    ``timeout`` vale per ogni attesa sulla rete, non per lo scarico intero.
    """
    part = dest + ".part"
    where = f"{host}:{port}"
    try:
        url_host = f"[{host}]" if ":" in host else host
        url = f"http://{url_host}:{int(port)}/m/{urllib.parse.quote(token, safe='')}"
        # Le intestazioni viaggiano come latin-1: così passa qualunque codice UTF-8.
        req = urllib.request.Request(
            url, headers={HEADER: _code_bytes(code).decode("latin-1")}, method="GET")
        # ProxyHandler({}) = nessun proxy di sistema: si parla solo con il collega sulla LAN.
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect())

        folder = os.path.dirname(dest)
        if folder:
            os.makedirs(folder, exist_ok=True)

        with opener.open(req, timeout=timeout) as resp:
            declared = resp.headers.get("Content-Length")
            if size >= 0 and declared is not None and declared.strip().isdigit() \
                    and int(declared) != size:
                raise MediaError(
                    f"dimensione diversa da quella attesa: il collega offre {int(declared)} byte, "
                    f"attesi {size} ({os.path.basename(dest)})")
            got = 0
            with open(part, "wb") as out:
                while True:
                    block = resp.read(BLOCK)
                    if not block:
                        break
                    out.write(block)
                    got += len(block)
        if size >= 0 and got != size:
            raise MediaError(
                f"scarico incompleto: ricevuti {got} byte, attesi {size} ({os.path.basename(dest)})")
        os.replace(part, dest)
    except MediaError:
        _remove_quiet(part)
        raise
    except urllib.error.HTTPError as e:
        _remove_quiet(part)
        status = e.code
        e.close()
        if status == 403:
            text = "codice di sessione rifiutato (403)"
        elif status == 404:
            text = "file non disponibile dal collega (404)"
        else:
            text = f"risposta HTTP {status}"
        raise MediaError(f"{text} da {where}, token {token}") from e
    except (urllib.error.URLError, http.client.HTTPException, OSError, ValueError) as e:
        _remove_quiet(part)
        reason = getattr(e, "reason", None) or e
        raise MediaError(
            f"scarico fallito da {where} ({os.path.basename(dest)}): "
            f"{type(e).__name__}: {reason}") from e
