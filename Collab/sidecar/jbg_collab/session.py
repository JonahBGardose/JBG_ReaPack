"""Il cervello del sidecar: una sessione di lavoro a due (PROTOCOL §1 e §3).

Una ``Session`` fa tre cose insieme, tutte nello stesso ciclo asyncio:

- parla con l'agente REAPER tramite la cartella di scambio (``AgentLink``);
- parla con il sidecar del collega via TCP (``frames``);
- offre e scarica i file audio via HTTP (``mediahttp``).

Tiene due viste (PROTOCOL §3.1b):

- ``mirror``: lo stato concordato della sessione, in "forma di rete";
- ``local[guid]``: quello che c'è nel REAPER locale. Per una traccia mia è
  il chunk riferito dall'agente (passato da ``to_net``); per una traccia
  ricevuta è lo stato CONSEGNATO, fissato quando l'agente risponde
  ``applied ok=1``.

Le impronte si confrontano solo fra specchi. Il chunk che REAPER rilegge dopo
un'applicazione non è mai uguale a quello ricevuto (riga ``LANEREC``, file
scaricati in un'altra cartella): per questo ``local`` ricorda lo stato
consegnato e non viene mai ricalcolato dal chunk locale.

Solo libreria standard. Funziona su macOS e Windows.
"""

from __future__ import annotations

import asyncio
import hmac
import os
import re
import secrets
import time
import traceback
from collections import deque
from dataclasses import dataclass, replace

from . import condivisi, frames, gluonpath, mediahttp, mediaref, progetto, temporaneo
from .agentfile import AgentLink
from .state import Mirror, TrackEntry, digest_of


@dataclass
class LocalEntry:
    """Stato di una traccia nel REAPER locale, in forma di rete."""
    name: str
    chunk: str
    media: list
    digest: str


class _Peer:
    """Il collegamento TCP con il collega."""

    def __init__(self, reader, writer, name: str, ip: str, media_port: int) -> None:
        self.reader = reader
        self.writer = writer
        self.name = name
        self.ip = ip
        self.media_port = media_port
        self.queue: asyncio.Queue = asyncio.Queue()   # messaggi da spedire, in ordine
        self.last_rx = time.monotonic()               # ultimo momento in cui è arrivato qualcosa
        self.synced = False                           # invio iniziale finito
        self.closed = False
        self.writer_task: asyncio.Task | None = None


def _nome_file(path: str) -> str:
    """Ultimo pezzo di un percorso (macOS o Windows)."""
    return re.split(r"[\\/]", path)[-1] or "media"


def _file_grande(path: str, size: int) -> bool:
    """Vero se il file esiste ed è grande esattamente ``size`` byte."""
    try:
        return size >= 0 and os.path.isfile(path) and os.path.getsize(path) == size
    except OSError:
        return False


def _nome_cartella(nome: str) -> str:
    """Nome utente adatto a un nome di cartella (macOS e Windows). Stessa regola di audiodir.lua."""
    pulito = re.sub(r'[<>:"/\\|?*\x00-\x1f]', "_", nome or "").strip(" .")
    return pulito or "utente"


def cartella_utente(base: str | None, nome: str) -> str | None:
    """Cartella (relativa al progetto, con "/") per i file audio che arrivano da ``nome``:
    ``<base>/<nome> Audio Files``. ``base`` = cartella di registrazione del progetto, relativa
    (None = l'agente non l'ha detta: si usa ``JBG_Collab_Media``)."""
    if base is None:
        return None
    parti = [p for p in re.split(r"[\\/]", base) if p]
    return "/".join(parti + [_nome_cartella(nome) + " Audio Files"])


def _righe(body: str) -> list[str]:
    """Lista di GUID da un corpo con un GUID per riga."""
    return [r.strip() for r in body.splitlines() if r.strip()]


def _lista_guid(msg: dict) -> list[str]:
    guids = msg.get("guids")
    if not isinstance(guids, list) or not all(isinstance(g, str) for g in guids):
        raise ValueError("campo 'guids' non valido")
    return guids


def _media_valida(media) -> list[dict]:
    """Controlla la lista ``media`` arrivata dalla rete (PROTOCOL §4.1)."""
    if not isinstance(media, list):
        raise ValueError("campo 'media' non valido")
    for m in media:
        if not (isinstance(m, dict) and m.get("kind") in ("proj", "ext")
                and isinstance(m.get("path"), str) and m["path"]
                and isinstance(m.get("size"), int) and not isinstance(m.get("size"), bool)
                and isinstance(m.get("token"), str) and m["token"]):
            raise ValueError("voce di 'media' non valida")
    return media


class _NoCopy(Exception):
    """La copia del progetto per il collega non si può fare (il motivo va al collega)."""


def _token_proj(rel: str) -> str:
    """Token di un file ``proj`` (stessa regola di mediaref.to_net)."""
    return mediaref._sha1("proj\n" + rel)[:16]


def _sotto(rel: str, base: str | None) -> bool:
    """Vero se il percorso relativo ``rel`` sta dentro la cartella ``base`` (confronto a parti intere)."""
    if base is None or not isinstance(rel, str) or "\\" in rel or ":" in rel or rel.startswith("/"):
        return False
    parti = rel.split("/")
    radice = [p for p in base.split("/") if p]
    if any(p in ("", ".", "..") for p in parti):
        return False
    return len(parti) > len(radice) and parti[:len(radice)] == radice


class Session:
    """Una sessione JBG_Collab: ``role`` = "host" oppure "client"."""

    def __init__(self, role: str, name: str, code: str, io_dir, host: str | None = None,
                 port: int = 47800, media_port: int = 47801, bind: str = "0.0.0.0",
                 log=print, session_name: str = "", temporaneo: str | None = None,
                 alt_roots: tuple = (), on_info=None) -> None:
        if role not in ("host", "client"):
            raise ValueError("role deve essere 'host' o 'client'")
        if role == "client" and not host:
            raise ValueError("al client serve l'indirizzo dell'host")
        self.role = role
        self.name = str(name)
        # Nome della sessione: l'host lo sa da sé, il client lo riceve nel `welcome`.
        self.session_name = str(session_name or "")
        self.code = str(code)
        self.io_dir = os.fspath(io_dir)
        self.host = host
        self.port = port               # host: porta su cui ascolto (0 = libera); client: porta dell'host
        self.media_port = media_port   # porta del MIO server dei file audio (0 = libera)
        self.bind = bind
        self.log = log
        # P7, client: cartella del progetto temporaneo (None = progetto normale) e copia Gluon
        # dello stesso progetto, usata come seconda radice per i file audio.
        self.temporaneo = os.path.abspath(temporaneo) if temporaneo else None
        self.alt_roots = tuple(r for r in alt_roots if isinstance(r, str) and r)
        self.on_info = on_info          # funzione(**campi) per sidecar_info.txt (es. mancano=)

        # Tempi (secondi). Sono attributi: i test li accorciano.
        self.poll_interval = 0.05      # ogni quanto guardo la cartella di scambio
        self.alive_interval = 1.0      # ogni quanto scrivo sidecar_state.txt
        self.hello_wait = 2.0          # agente ripartito ma muto: dopo quanto gli chiedo il rapporto
        self.ping_interval = 5.0
        self.peer_timeout = 15.0       # silenzio oltre il quale il collega è perso
        self.reconnect_interval = 3.0
        self.digest_interval = 15.0
        self.connect_timeout = 5.0
        self.hello_timeout = 10.0
        self.download_tries = 3
        self.download_timeout = 30.0
        self.download_retry_wait = 0.5
        self.copy_timeout = 15.0       # host: tempo dato all'agente per salvare la copia del progetto (P7)
        self.offer_interval = 5.0      # client temporaneo: ogni quanto guardo la mia cartella audio
        self.shared_interval = 3.0     # P22: ogni quanto guardo "Shared Audio Files"

        self.link = AgentLink(self.io_dir)
        self.media = mediahttp.MediaServer(bind, media_port, self.code)
        self.mirror = Mirror()
        self.local: dict[str, LocalEntry] = {}
        self.local_order: list[str] = []
        self.project_dir: str | None = None
        self.audio_base: str | None = None     # cartella di registrazione relativa al progetto (agent_hello)
        self.rpp_path = ""                      # .rpp aperto in REAPER (agent_hello)
        self.mancano = 0                        # host: file offerti dal collega e non ancora arrivati (P7)
        self.reject_reason: str | None = None   # client: perché l'host mi ha rifiutato
        self.end_reason: str | None = None      # client: l'host ha chiuso la sessione (la finestra lo mostra)
        # Contatori, utili ai test e per capire cosa succede.
        self.stats = {"consegne": 0, "stati_inviati": 0, "digest_inviati": 0,
                      "want_inviati": 0, "want_ricevuti": 0, "scaricati": 0, "scarichi_falliti": 0}

        self.ready = asyncio.Event()     # arrivato il primo rapporto completo dell'agente
        self.started = asyncio.Event()   # rete avviata (porte vere in self.port / self.media_port)
        self.stopped = asyncio.Event()
        self._halt = asyncio.Event()
        self._stopping = False

        self._report: dict[str, tuple[str, str]] | None = None   # rapporto completo in arrivo
        self._report_order: list[str] | None = None
        self._hello_deadline: float | None = None
        self._agent_alive: bool | None = None
        self._session_state = "waiting"

        self._peer: _Peer | None = None
        self._peer_name = ""
        self._peer_media: tuple[str, int] | None = None   # da dove scaricare i file (resta dopo una caduta)
        self._server: asyncio.AbstractServer | None = None
        self._tasks: list[asyncio.Task] = []

        self._pending: dict[str, deque] = {}       # client: stati mandati all'host, in attesa di ack
        self._claim_wait: set[str] = set()         # client: checkout espliciti in attesa di risposta
        self._want_deliver: dict[str, TrackEntry] = {}   # ultima versione da consegnare all'agente
        self._workers: dict[str, asyncio.Task] = {}      # un lavoratore di consegna per traccia
        self._sent: dict[str, TrackEntry] = {}     # consegnato all'agente, aspetto "applied"
        self._seen: dict[str, tuple[str, str]] = {}   # guid → (impronta consegnata, impronta riletta dall'agente)
        self._dl_locks: dict[str, asyncio.Lock] = {}
        self._wanted_order: list[str] | None = None   # ultimo ordine chiesto (anche con GUID non ancora noti)
        self._net_ord: list[str] | None = None        # ultimo ordine scambiato con il collega
        self._agent_ord: list[str] | None = None      # ultimo ordine scambiato con l'agente

        # P7
        self._copie: dict[str, asyncio.Future] = {}   # host: copie del progetto chieste all'agente
        self._prima_sync = True                       # client temporaneo: il primo sync_done non è ancora arrivato
        self._scan_prima: dict[str, int] | None = None   # client: file audio visti al controllo prima
        self._offerta_firma = None                    # client: ultima offerta mandata (None = da rimandare)
        self._offerta_id = 0
        self._offerte: dict[int, dict[str, int]] = {}    # client: offerte mandate, per id
        self._confermati: dict[str, int] = {}         # client: file che l'host ha (percorso → dimensione)
        self._offerta_nuova: tuple | None = None      # host: ultima offerta ricevuta, da lavorare
        self._offerta_task: asyncio.Task | None = None

        # P22: Shared Audio Files
        self._shared_noti: dict[str, tuple[tuple[int, int], str]] = {}   # rel → ((size, mtime), sha1)
        self._shared_prima: dict[str, tuple[int, int]] | None = None      # scansione di prima
        self._shared_spostati: dict[tuple[str, str], float] = {}         # (guid, rel) → quando
        self._shared_scambi: dict[str, str] = {}                          # file → sha1 in arrivo
        self._shared_task: asyncio.Task | None = None

    # ------------------------------------------------------------------
    # Avvio e arresto
    # ------------------------------------------------------------------

    async def run(self) -> None:
        """Gira finché qualcuno chiama ``stop()`` (o l'host ci rifiuta)."""
        self._tasks.append(asyncio.create_task(self._agent_loop()))
        try:
            self.log("Aspetto REAPER: avvia lo script JBG_Collab (cartella di scambio: %s)" % self.io_dir)
            await self._wait_ready()
            if not self._halt.is_set():
                await self._start_network()
                self.started.set()
                await self._halt.wait()
        finally:
            await self.stop()

    def request_stop(self) -> None:
        """Chiede di fermarsi (si può chiamare da un gestore di segnali)."""
        self._halt.set()

    def has_peer(self) -> bool:
        """True se un collega è collegato adesso."""
        return self._peer is not None

    async def wait_started(self, timeout: float = 10.0) -> None:
        """Aspetta che la rete sia avviata; poi ``port`` e ``media_port`` sono quelle vere."""
        await asyncio.wait_for(self.started.wait(), timeout)

    async def _wait_ready(self) -> None:
        pronti = asyncio.create_task(self.ready.wait())
        fermo = asyncio.create_task(self._halt.wait())
        try:
            await asyncio.wait({pronti, fermo}, return_when=asyncio.FIRST_COMPLETED)
        finally:
            pronti.cancel()
            fermo.cancel()

    async def _start_network(self) -> None:
        self.media_port = self.media.start()
        if self.role == "host":
            self._server = await asyncio.start_server(self._on_client, self.bind, self.port)
            self.port = self._server.sockets[0].getsockname()[1]
            self.log("In ascolto su %s porta %d (file audio: porta %d). Aspetto il collega."
                     % (self.bind, self.port, self.media_port))
        else:
            self._tasks.append(asyncio.create_task(self._client_loop()))
            if self.temporaneo:
                self._tasks.append(asyncio.create_task(self._offer_loop()))
        self._tasks.append(asyncio.create_task(self._ping_loop()))
        self._tasks.append(asyncio.create_task(self._digest_loop()))
        self._tasks.append(asyncio.create_task(self._shared_loop()))
        self._tell_session("waiting")

    async def stop(self) -> None:
        """Saluta collega e agente, chiude server e collegamenti."""
        if self._stopping:
            await self.stopped.wait()
            return
        self._stopping = True
        self._halt.set()
        try:
            peer = self._peer
            if peer is not None and not peer.closed:
                peer.queue.put_nowait({"type": "bye"})
                try:
                    await asyncio.wait_for(peer.queue.join(), 1.0)
                except (asyncio.TimeoutError, Exception):
                    pass
                self._close_peer(peer, quiet=True)
            if self._server is not None:
                self._server.close()
                try:
                    await asyncio.wait_for(self._server.wait_closed(), 1.0)
                except (asyncio.TimeoutError, Exception):
                    pass
            if self.link.epoch is not None:
                self._to_agent({"type": "bye"})
            questo = asyncio.current_task()
            altri = [t for t in (self._offerta_task, self._shared_task) if t is not None]
            tasks = [t for t in self._tasks + list(self._workers.values()) + altri
                     if t is not questo and not t.done()]
            for t in tasks:
                t.cancel()
            if tasks:
                await asyncio.gather(*tasks, return_exceptions=True)
            try:
                await asyncio.to_thread(self.media.stop)
            except Exception:
                pass
            self.log("Sessione chiusa.")
        finally:
            self.stopped.set()

    # ------------------------------------------------------------------
    # Lato agente: ciclo e messaggi in arrivo
    # ------------------------------------------------------------------

    async def _agent_loop(self) -> None:
        prossimo_alive = 0.0
        while not self._stopping:
            try:
                adesso = time.monotonic()
                if adesso >= prossimo_alive:
                    prossimo_alive = adesso + self.alive_interval
                    self.link.write_alive()
                self._agent_step(adesso)
            except asyncio.CancelledError:
                raise
            except Exception:
                self._errore("ciclo dell'agente")
            await asyncio.sleep(self.poll_interval)

    def _agent_step(self, adesso: float) -> None:
        # Si guarda lo stato dell'agente PRIMA di leggere i messaggi: se è ripartito i contatori
        # vanno riallineati subito, altrimenti leggeremmo i suoi file nuovi con i numeri vecchi.
        prima = self.link.epoch
        vivo = self.link.check_agent()
        if self.link.epoch != prima:
            self._agent_restarted(primo=prima is None, adesso=adesso)
        if vivo != self._agent_alive and self.link.epoch is not None:
            if self._agent_alive is not None or not vivo:
                self.log("REAPER risponde di nuovo." if vivo else
                         "REAPER non risponde (script JBG_Collab fermo?). Aspetto.")
            self._agent_alive = vivo
        for header, body in self.link.poll():
            try:
                self._on_agent(header, body)
            except Exception:
                self._errore("messaggio dell'agente '%s'" % header.get("type"))
        if self._hello_deadline is not None and adesso >= self._hello_deadline:
            self._hello_deadline = None
            self._to_agent({"type": "sidecar_hello", "me": self.name})

    def _agent_restarted(self, primo: bool, adesso: float) -> None:
        """L'agente è partito (o ripartito): si riparte dal suo rapporto completo."""
        # File nostri rimasti in in/ con numeri che l'agente non leggerà mai in ordine: via.
        for p in self.link.in_dir.glob("*.msg"):
            if p.stem.isdigit() and int(p.stem) >= self.link.next_write:
                try:
                    p.unlink()
                except OSError:
                    pass
        self._sent.clear()
        self._agent_ord = None
        self._report = None
        self._report_order = None
        if primo:
            # Quello che c'è già in out/ è stato scritto prima che esistessimo: può essere vecchio.
            # Si butta e si chiede un rapporto fresco.
            vecchi = self.link.poll()
            if vecchi:
                self.log("Trovati %d messaggi vecchi di REAPER: ignorati." % len(vecchi))
            self._hello_deadline = None
            self._to_agent({"type": "sidecar_hello", "me": self.name})
            self.log("REAPER trovato: chiedo l'elenco delle tracce.")
        else:
            # Un agente appena partito manda da solo agent_hello + rapporto; se tace, glielo chiediamo.
            self._hello_deadline = adesso + self.hello_wait
            self.log("REAPER è ripartito: aspetto il nuovo elenco delle tracce.")

    def _on_agent(self, header: dict, body: str) -> None:
        tipo = header.get("type")
        guid = header.get("guid", "")
        if tipo == "agent_hello":
            self._hello_deadline = None
            self.rpp_path = header.get("rpp", "")
            self._set_project(self.rpp_path)
            audio = header.get("audio")
            if audio != self.audio_base:
                self.audio_base = audio
                if audio is not None:
                    self.log("Cartella audio del progetto: '%s' (ogni utente ha la sua sottocartella)." % audio)
            self._report = {}
            self._report_order = None
        elif tipo == "track_state":
            if not guid:
                return
            mode = header.get("mode", "mine")
            name = header.get("name", "")
            if mode == "initial" and self._report is None:
                self._report = {}
                self._report_order = None
            if self._report is not None:
                # Durante un rapporto completo ogni stato fa parte del rapporto (vale l'ultimo).
                self._report[guid] = (name, body)
            elif self.ready.is_set():
                self._agent_change(guid, name, body, mode)
        elif tipo == "order":
            guids = _righe(body)
            if self._report is not None:
                self._report_order = guids
            elif self.ready.is_set():
                self._agent_order(guids)
        elif tipo == "full_done":
            self._finish_report()
        elif tipo == "copy_done":
            attesa = self._copie.pop(header.get("id", ""), None)
            if attesa is not None and not attesa.done():
                attesa.set_result((header.get("ok") == "1", header.get("error", "")))
        elif not self.ready.is_set():
            return   # prima del primo rapporto completo il resto non ha senso
        elif tipo == "track_gone":
            if guid:
                self._agent_gone(guid)
        elif tipo == "claim":
            self._agent_claim(_righe(body))
        elif tipo == "release":
            self._agent_release(_righe(body))
        elif tipo == "applied":
            self._agent_applied(header, body)
        elif tipo == "media_swapped":
            self._shared_swapped(header)
        elif tipo == "violation":
            self.log("REAPER ha bloccato una modifica (%s) sulla traccia '%s', che non è tua."
                     % (header.get("kind", "?"), header.get("name") or guid))
        elif tipo == "bye":
            self.log("Lo script JBG_Collab in REAPER si è fermato.")

    def _set_project(self, rpp: str) -> None:
        if rpp:
            cartella = os.path.dirname(os.path.abspath(rpp))
        else:
            # Progetto mai salvato: non c'è una cartella. I file ricevuti finiscono qui.
            cartella = os.path.join(self.io_dir, "progetto_non_salvato")
            if self.project_dir != cartella:
                self.log("ATTENZIONE: il progetto REAPER non è salvato. Salvalo e riavvia lo script: "
                         "per ora i file audio ricevuti vanno in %s" % cartella)
        if cartella != self.project_dir:
            self.project_dir = cartella
            self.log("Cartella del progetto: %s" % cartella)

    def _entry(self, name: str, chunk: str) -> LocalEntry:
        """Chunk dell'agente → forma di rete; i suoi file diventano scaricabili dal collega."""
        if self.project_dir is None:
            self._set_project("")
        net, media = mediaref.to_net(chunk, self.project_dir, self.alt_roots)
        self._register_media(media)
        return LocalEntry(name, net, media, digest_of(net, media))

    def _register_media(self, media: list[dict]) -> None:
        """I file che ho davvero diventano scaricabili dal collega (token → percorso qui)."""
        for m in media:
            if m["size"] < 0:
                continue
            if m["kind"] == "proj":
                try:
                    percorso, _ = mediaref._proj_found(m["path"], self.project_dir, m["size"], self.alt_roots)
                except ValueError:
                    continue
            else:
                percorso = m["path"]
            self.media.register(m["token"], percorso)

    def _finish_report(self) -> None:
        rapporto, ordine = self._report, self._report_order
        self._report = None
        self._report_order = None
        if rapporto is None:
            return
        nuovi = {guid: self._entry(name, chunk) for guid, (name, chunk) in rapporto.items()}
        if ordine is None:
            ordine = list(nuovi)
        self.local_order = list(ordine)
        self._agent_ord = list(ordine)

        if not self.ready.is_set():
            # Primo rapporto: è il punto di partenza. L'host ci costruisce lo specchio (tracce libere).
            self.local = nuovi
            if self.role == "host":
                for guid in [g for g in ordine if g in nuovi] + [g for g in nuovi if g not in ordine]:
                    e = nuovi[guid]
                    self.mirror.put(guid, e.name, e.chunk, e.media, None)
                self.mirror.set_order(ordine)
                self._wanted_order = list(ordine)
            self.log("REAPER pronto: %d tracce." % len(nuovi))
            self.ready.set()
            return

        # Sessione già attiva (agente ripartito). Una traccia è "come la ricordavo" se il chunk
        # riferito ha la stessa impronta dello stato locale noto, oppure di quello che l'agente
        # aveva riletto dopo l'ultima consegna. In quel caso local resta com'è.
        for guid, nuovo in nuovi.items():
            vecchio = self.local.get(guid)
            if vecchio is not None and (nuovo.digest == vecchio.digest
                                        or self._seen.get(guid) == (vecchio.digest, nuovo.digest)):
                continue
            self.local[guid] = nuovo
            self._seen.pop(guid, None)
        for guid in [g for g in self.local if g not in nuovi]:
            del self.local[guid]
            self._seen.pop(guid, None)
        self.log("Nuovo elenco da REAPER: %d tracce." % len(nuovi))
        self._tell_session(self._session_state)
        for guid in self.mirror.tracks:
            self._agent_owner(guid)
        if self._can_decide():
            self._reconcile()
            if self.mirror.order != [g for g in ordine if g in self.mirror.tracks]:
                self._order_to_agent(list(self.mirror.order))

    def _can_decide(self) -> bool:
        """Vero se lo specchio è affidabile: l'host sempre, il client solo dopo l'invio iniziale."""
        return self.role == "host" or self._synced()

    def _synced(self) -> bool:
        p = self._peer
        return p is not None and p.synced and not p.closed

    def _reconcile(self) -> None:
        """Confronta local e specchio dopo un rapporto completo o dopo l'ingresso in sessione.

        Tracce mie diverse → sono cambi locali (vanno al collega). Tracce non mie per cui non
        risulta consegnato lo stato dello specchio → riconsegnate. Tracce che l'agente non ha →
        consegnate (niente viene cancellato).
        """
        for guid, loc in list(self.local.items()):
            if guid in self._pending:
                continue
            e = self.mirror.get(guid)
            if e is None:
                self._local_change(guid, loc, "new")
            elif e.owner == self.name:
                if loc.digest != e.digest:
                    self._local_change(guid, loc, "mine")
            elif loc.digest != e.digest:
                self._deliver(guid)
        for guid in list(self.mirror.tracks):
            if guid not in self.local:
                self._deliver(guid)

    # ------------------------------------------------------------------
    # Lato agente: cambi locali
    # ------------------------------------------------------------------

    def _agent_change(self, guid: str, name: str, chunk: str, mode: str) -> None:
        loc = self._entry(name, chunk)
        self.local[guid] = loc
        self._seen.pop(guid, None)
        self._local_change(guid, loc, mode)

    def _local_change(self, guid: str, loc: LocalEntry, mode: str) -> None:
        claim = mode in ("claim", "new")
        e = self.mirror.get(guid)
        if e is not None and e.owner not in (None, self.name) and e.digest == loc.digest:
            # Traccia del collega e nessuna differenza vera: niente da fare.
            if claim:
                self._agent_owner(guid)
            return
        if self.role == "host":
            self._host_local_change(guid, loc, claim)
        else:
            self._client_local_change(guid, loc, claim)

    def _host_local_change(self, guid: str, loc: LocalEntry, claim: bool) -> None:
        e = self.mirror.get(guid)
        if not self.mirror.can_write(guid, self.name, claim=claim):
            # Non posso: all'agente torna lo stato buono.
            self._agent_owner(guid)
            self._deliver(guid, force=True)
            self._notice("warn", "La traccia '%s' %s: la tua modifica è stata annullata."
                         % (e.name or guid, self._di_chi(e.owner)))
            return
        nuova = e is None
        cambia_owner = nuova or e.owner != self.name
        entry, cambiata = self.mirror.put(guid, loc.name, loc.chunk, loc.media, self.name)
        if nuova:
            self._apply_wanted_order()
        if cambia_owner:
            self._net({"type": "owner", "guid": guid, "owner": self.name})
        if cambiata:
            self._net(self._state_msg(entry))
            if self._synced():
                self.stats["stati_inviati"] += 1
                self.log("Traccia '%s' inviata a %s (versione %d)." % (entry.name or guid, self._peer_name, entry.rev))
        if cambia_owner or claim:
            self._agent_owner(guid)
            if cambia_owner:
                self.log("Traccia '%s': ora è tua." % (entry.name or guid))

    def _client_local_change(self, guid: str, loc: LocalEntry, claim: bool) -> None:
        e = self.mirror.get(guid)
        if not self._synced():
            # Senza host non si decide niente. Le tracce mie e quelle nuove partono alla riconnessione.
            if e is not None and e.owner != self.name:
                self._agent_owner(guid)
                self._notice("warn", "Non sei collegato: la modifica alla traccia '%s' non è stata inviata "
                             "e verrà sostituita alla riconnessione." % (e.name or guid))
            return
        self._send_state(guid, loc, claim)

    def _send_state(self, guid: str, loc: LocalEntry, claim: bool) -> None:
        """Client: manda uno stato all'host e lo tiene in attesa dell'ack."""
        self._pending.setdefault(guid, deque()).append((loc, claim))
        self._net({"type": "track_state", "guid": guid, "name": loc.name, "rev": None, "owner": None,
                   "after": self._after_local(guid), "chunk": loc.chunk, "media": loc.media,
                   "claim": claim, "force": False})
        self.stats["stati_inviati"] += 1

    def _after_local(self, guid: str) -> str:
        if guid in self.local_order:
            pos = self.local_order.index(guid)
            if pos > 0:
                return self.local_order[pos - 1]
        return ""

    def _agent_gone(self, guid: str) -> None:
        self.local.pop(guid, None)
        self._seen.pop(guid, None)
        e = self.mirror.get(guid)
        in_attesa = guid in self._pending
        if self.role == "client" and not self._synced():
            if e is not None and e.owner != self.name:
                self._restore(guid, e)
            return
        if (e is not None and e.owner == self.name) or (e is None and in_attesa):
            # Cancellazione valida: la traccia era mia.
            self._pending.pop(guid, None)
            self._forget(guid)
            self._net({"type": "track_remove", "guid": guid})
            self.log("Traccia '%s' cancellata (era tua): tolta anche dal collega." % ((e.name if e else "") or guid))
        elif e is not None:
            if self.role == "host":
                self._restore(guid, e)
            else:
                # Decide l'host: rifiuterà e rimanderà lo stato buono.
                self._net({"type": "track_remove", "guid": guid})
                self._notice("warn", "La traccia '%s' %s: non puoi cancellarla, viene ripristinata."
                             % (e.name or guid, self._di_chi(e.owner)))

    def _restore(self, guid: str, e: TrackEntry) -> None:
        self._deliver(guid, force=True)
        self._notice("warn", "La traccia '%s' %s: non puoi cancellarla, viene ripristinata."
                     % (e.name or guid, self._di_chi(e.owner)))

    def _forget(self, guid: str) -> None:
        """Toglie una traccia dallo specchio e ferma le consegne in corso."""
        self.mirror.remove(guid)
        self._want_deliver.pop(guid, None)
        self._sent.pop(guid, None)

    def _agent_claim(self, guids: list[str]) -> None:
        if self.role == "client":
            if self._synced():
                self._claim_wait.update(guids)
                self._net({"type": "claim", "guids": guids})
            else:
                for guid in guids:
                    self._agent_owner(guid)
                self._notice("warn", "Non sei collegato: il checkout non è possibile adesso.")
            return
        for guid in guids:
            e = self.mirror.get(guid)
            prima = e.owner if e else None
            ok = self.mirror.claim(guid, self.name)
            if ok and prima != self.name:
                self._net({"type": "owner", "guid": guid, "owner": self.name})
                self.log("Checkout della traccia '%s': ora è tua." % (e.name or guid))
            self._agent_owner(guid)
            if not ok:
                self._notice("warn", "Checkout rifiutato: la traccia '%s' %s."
                             % ((e.name if e else "") or guid, self._di_chi(e.owner) if e else "non è ancora nota"))

    def _agent_release(self, guids: list[str]) -> None:
        if self.role == "client":
            if self._synced():
                self._net({"type": "release", "guids": guids})
            else:
                self._notice("warn", "Non sei collegato: il rilascio non è possibile adesso.")
            return
        for guid in guids:
            e = self.mirror.get(guid)
            if self.mirror.release(guid, self.name):
                self._net({"type": "owner", "guid": guid, "owner": None})
                self.log("Traccia '%s' rilasciata: ora è libera." % (e.name or guid))
            self._agent_owner(guid)

    def _agent_order(self, guids: list[str]) -> None:
        self.local_order = list(guids)
        self._agent_ord = list(guids)
        if not self._can_decide():
            return
        self._wanted_order = list(guids)
        self.mirror.set_order(guids)
        # Un ordine identico all'ultimo scambiato con il collega non si rimanda.
        if self._synced() and guids != self._net_ord:
            self._net_ord = list(guids)
            self._net({"type": "order", "guids": guids})
            self.log("Ordine delle tracce inviato a %s." % self._peer_name)

    def _agent_applied(self, header: dict, body: str) -> None:
        guid = header.get("guid", "")
        inviato = self._sent.get(guid)
        if inviato is None or str(inviato.rev) != header.get("rev", ""):
            return   # risposta a una consegna vecchia
        del self._sent[guid]
        if header.get("ok") != "1":
            self.log("REAPER non è riuscito ad applicare la traccia '%s'." % (inviato.name or guid))
            return
        # Da adesso la traccia è allineata: local = stato consegnato (forma di rete).
        self.local[guid] = LocalEntry(inviato.name, inviato.chunk, inviato.media, inviato.digest)
        self._seen.pop(guid, None)
        if body.strip():
            # L'agente ha allegato il chunk riletto da REAPER: ne ricordo l'impronta. Serve solo a
            # riconoscere la traccia se l'agente riparte (così non la riconsegno per niente).
            net, media = mediaref.to_net(body, self.project_dir, self.alt_roots)
            self._seen[guid] = (inviato.digest, digest_of(net, media))

    # ------------------------------------------------------------------
    # Messaggi verso l'agente
    # ------------------------------------------------------------------

    def _to_agent(self, header: dict, body: str = "") -> None:
        try:
            self.link.send(header, body)
        except OSError as e:
            self.log("Non riesco a scrivere nella cartella di scambio: %s" % e)

    def _notice(self, level: str, text: str) -> None:
        self.log(text)
        self._to_agent({"type": "notice", "level": level, "text": text})

    def _tell_session(self, state: str) -> None:
        self._session_state = state
        self._to_agent({"type": "session", "state": state, "role": self.role, "peer": self._peer_name,
                        "name": self.session_name})

    def _agent_owner(self, guid: str) -> None:
        e = self.mirror.get(guid)
        owner = e.owner if e is not None else None
        self._to_agent({"type": "owner", "guid": guid, "owner": owner or "",
                        "mine": 1 if owner == self.name else 0})

    def _order_to_agent(self, guids: list[str]) -> None:
        self._agent_ord = list(guids)
        self.local_order = list(guids)
        self._to_agent({"type": "order"}, "\n".join(guids))

    def _di_chi(self, owner: str | None) -> str:
        return "è di %s" % owner if owner else "è libera (serve il checkout)"

    def _apply_wanted_order(self) -> None:
        if self._wanted_order:
            self.mirror.set_order(self._wanted_order)

    # ------------------------------------------------------------------
    # Consegna all'agente (un lavoratore per traccia, vale solo l'ultima versione)
    # ------------------------------------------------------------------

    def _deliver(self, guid: str, force: bool = False) -> None:
        e = self.mirror.get(guid)
        if e is None or self._stopping:
            return
        if not force:
            # Stesso stato già in viaggio verso l'agente: non serve mandarlo due volte.
            for gia in (self._want_deliver.get(guid), self._sent.get(guid)):
                if gia is not None and gia.digest == e.digest:
                    return
        self._want_deliver[guid] = replace(e)   # copia: lo specchio può cambiare mentre scarico
        task = self._workers.get(guid)
        if task is None or task.done():
            self._workers[guid] = asyncio.create_task(self._deliver_worker(guid))

    async def _deliver_worker(self, guid: str) -> None:
        try:
            while not self._stopping:
                target = self._want_deliver.get(guid)
                if target is None:
                    return
                paths, mancanti = await self._fetch_media(guid, target)
                if self._want_deliver.get(guid) is not target:
                    continue   # nel frattempo è arrivata una versione più nuova (o la traccia è sparita)
                del self._want_deliver[guid]
                try:
                    chunk = mediaref.to_local(target.chunk, paths)
                except ValueError as err:
                    self.log("Traccia '%s' non consegnata: chunk non valido (%s)." % (target.name or guid, err))
                    continue
                self._sent[guid] = target
                self._to_agent({"type": "track_state", "guid": guid, "rev": target.rev,
                                "owner": target.owner or "", "after": self.mirror.after_of(guid)}, chunk)
                self.stats["consegne"] += 1
                self.log("Traccia '%s' (versione %d) passata a REAPER." % (target.name or guid, target.rev))
                if mancanti:
                    self._notice("warn", "Traccia '%s': %d file audio non disponibili (%s). In REAPER risulteranno offline."
                                 % (target.name or guid, len(mancanti), ", ".join(mancanti[:3])))
        except asyncio.CancelledError:
            raise
        except Exception:
            self._errore("consegna della traccia %s" % guid)
        finally:
            if self._workers.get(guid) is asyncio.current_task():
                del self._workers[guid]

    async def _fetch_media(self, guid: str, target: TrackEntry) -> tuple[list[str], list[str]]:
        """Per ogni file della traccia: dove sta qui, scaricandolo se manca. → (percorsi, nomi mancanti)."""
        paths: list[str] = []
        mancanti: list[str] = []
        for ref in target.media:
            nome = _nome_file(ref["path"])
            try:
                path, presente = mediaref.local_path(ref, self.project_dir, self._media_dir(), self.alt_roots)
            except (ValueError, KeyError, TypeError) as err:
                self.log("File audio rifiutato (%s)." % err)
                paths.append(os.path.join(self.project_dir, mediaref.MEDIA_DIR, "non_valido_" + nome))
                mancanti.append(nome)
                continue
            if not presente:
                if ref["size"] < 0:
                    self.log("Il file '%s' manca anche dal collega." % nome)
                else:
                    presente = await self._download(guid, target, ref, path)
                    if presente is None:
                        return paths, mancanti   # consegna superata: si lascia perdere
                if not presente:
                    mancanti.append(nome)
            if presente:
                # Ora questo file ce l'ho anch'io: posso darlo a mia volta.
                self.media.register(ref["token"], path)
            paths.append(path)
        return paths, mancanti

    def _media_dir(self) -> str:
        """Dove mettere i file del collega che non hanno già un posto nel progetto (P8)."""
        return cartella_utente(self.audio_base, self._peer_name) or mediaref.MEDIA_DIR

    async def _download(self, guid: str, target: TrackEntry, ref: dict, dest: str) -> bool | None:
        """Scarica un file dal collega (più tentativi). None = la consegna non serve più."""
        nome = os.path.basename(dest)
        lock = self._dl_locks.setdefault(dest, asyncio.Lock())
        async with lock:
            if _file_grande(dest, ref["size"]):
                return True   # l'ha appena scaricato un'altra traccia
            for tentativo in range(1, self.download_tries + 1):
                if self._want_deliver.get(guid) is not target or self._stopping:
                    return None
                da = self._peer_media
                if da is None:
                    break
                try:
                    await asyncio.to_thread(mediahttp.download, da[0], da[1], ref["token"], self.code,
                                            dest, ref["size"], self.download_timeout)
                    self.stats["scaricati"] += 1
                    self.log("File audio scaricato: %s (%d byte)." % (nome, ref["size"]))
                    return True
                except mediahttp.MediaError as err:
                    self.log("Scarico di '%s' fallito (tentativo %d di %d): %s"
                             % (nome, tentativo, self.download_tries, err))
                if tentativo < self.download_tries:
                    await asyncio.sleep(self.download_retry_wait)
        self.stats["scarichi_falliti"] += 1
        return False

    # ------------------------------------------------------------------
    # Rete: collegamento
    # ------------------------------------------------------------------

    def _net(self, msg: dict) -> None:
        """Mette un messaggio in coda per il collega (se c'è)."""
        peer = self._peer
        if peer is not None and not peer.closed:
            peer.queue.put_nowait(msg)

    def _state_msg(self, e: TrackEntry, force: bool = False) -> dict:
        return {"type": "track_state", "guid": e.guid, "name": e.name, "rev": e.rev, "owner": e.owner,
                "after": self.mirror.after_of(e.guid), "chunk": e.chunk, "media": e.media,
                "claim": False, "force": force}

    def _check_hello(self, msg: dict) -> str | None:
        """Host: motivo del rifiuto, oppure None se il collega può entrare."""
        if msg.get("proto") != frames.PROTO:
            return ("versione di JBG_Collab diversa (host: protocollo %s, tu: %s). Aggiornate tutti e due."
                    % (frames.PROTO, msg.get("proto")))
        code = msg.get("code")
        if not isinstance(code, str) or not hmac.compare_digest(code.encode("utf-8"), self.code.encode("utf-8")):
            return "password sbagliata"
        name = msg.get("name")
        if not isinstance(name, str) or not name.strip():
            return "manca il nome"
        if name == self.name:
            return "hai lo stesso nome dell'host ('%s'): scegline un altro con --name" % name
        media_port = msg.get("media_port")
        if not isinstance(media_port, int) or isinstance(media_port, bool):
            return "manca la porta dei file audio"
        if msg.get("mode", "session") not in ("session", "project"):
            return "richiesta sconosciuta"
        if self._peer is not None and self._peer.name != name:
            return "sessione occupata: c'è già un collega collegato (%s)" % self._peer.name
        return None

    async def _on_client(self, reader, writer) -> None:
        """Host: qualcuno si è collegato alla porta."""
        indirizzo = (writer.get_extra_info("peername") or ("?",))[0]
        try:
            try:
                msg = await asyncio.wait_for(frames.read_frame(reader), self.hello_timeout)
            except (frames.FrameError, asyncio.TimeoutError, ConnectionError, OSError):
                msg = None
            if msg is None or msg.get("type") != "hello" or self._stopping:
                self.log("Collegamento da %s chiuso: non ha salutato nel modo giusto." % indirizzo)
                writer.close()
                return
            motivo = self._check_hello(msg)
            if motivo is not None:
                self.log("Collegamento da %s rifiutato: %s." % (indirizzo, motivo))
                try:
                    await frames.write_frame(writer, {"type": "reject", "reason": motivo})
                except (ConnectionError, OSError):
                    pass
                writer.close()
                return
            if msg.get("mode") == "project":
                # P7: il collega vuole solo la copia del progetto. La sessione non si occupa.
                await self._serve_project(writer, msg["name"], indirizzo)
                return
            if self._peer is not None:
                # Stesso collega che si ricollega prima che ci accorgessimo della caduta.
                self._close_peer(self._peer, quiet=True)
            peer = _Peer(reader, writer, msg["name"], indirizzo, msg["media_port"])
            self._adopt_peer(peer)
            peer.queue.put_nowait({"type": "welcome", "proto": frames.PROTO, "name": self.name,
                                   "media_port": self.media_port, "session": self.session_name})
            # Invio iniziale: proprietà, tutte le tracce, ordine, fine.
            for guid, owner in self.mirror.owners().items():
                peer.queue.put_nowait({"type": "owner", "guid": guid, "owner": owner})
            for guid in list(self.mirror.order):
                peer.queue.put_nowait(self._state_msg(self.mirror.tracks[guid]))
            peer.queue.put_nowait({"type": "order", "guids": list(self.mirror.order)})
            peer.queue.put_nowait({"type": "sync_done"})
            self._net_ord = list(self.mirror.order)
            peer.synced = True
            self.log("%s si è collegato (da %s). Inviate %d tracce." % (peer.name, indirizzo, len(self.mirror.order)))
            self._tell_session("connected")
            self._notice("info", "%s è entrato nella sessione." % peer.name)
            await self._read_loop(peer)
        except asyncio.CancelledError:
            writer.close()
            raise
        except Exception:
            self._errore("collegamento da %s" % indirizzo)
            writer.close()

    def _adopt_peer(self, peer: _Peer) -> None:
        self._peer = peer
        self._peer_name = peer.name
        self._peer_media = (peer.ip, peer.media_port)
        peer.writer_task = asyncio.create_task(self._write_loop(peer))

    async def _client_loop(self) -> None:
        """Client: si collega all'host e, se cade, riprova."""
        avvisato = False
        while not self._stopping:
            try:
                reader, writer = await asyncio.wait_for(
                    asyncio.open_connection(self.host, self.port), self.connect_timeout)
            except (OSError, asyncio.TimeoutError) as err:
                if not avvisato:
                    avvisato = True
                    self.log("Non riesco a collegarmi a %s porta %d (%s). Riprovo ogni %g secondi."
                             % (self.host, self.port, err or "tempo scaduto", self.reconnect_interval))
                await asyncio.sleep(self.reconnect_interval)
                continue
            try:
                await frames.write_frame(writer, {"type": "hello", "proto": frames.PROTO, "name": self.name,
                                                  "code": self.code, "media_port": self.media_port,
                                                  "mode": "session"})
                msg = await asyncio.wait_for(frames.read_frame(reader), self.hello_timeout)
            except (frames.FrameError, asyncio.TimeoutError, ConnectionError, OSError):
                msg = None
            if msg is not None and msg.get("type") == "reject":
                self.reject_reason = str(msg.get("reason") or "rifiutato")
                writer.close()
                self._notice("error", "L'host ha rifiutato il collegamento: %s." % self.reject_reason)
                self._halt.set()
                return
            if (msg is None or msg.get("type") != "welcome" or not isinstance(msg.get("name"), str)
                    or not isinstance(msg.get("media_port"), int)):
                writer.close()
                if not avvisato:
                    avvisato = True
                    self.log("L'host %s porta %d non ha risposto nel modo giusto. Riprovo ogni %g secondi."
                             % (self.host, self.port, self.reconnect_interval))
                await asyncio.sleep(self.reconnect_interval)
                continue
            avvisato = False
            # Lo specchio si ricostruisce da capo con quello che manda l'host.
            self.mirror = Mirror()
            self._pending.clear()
            self._claim_wait.clear()
            self._want_deliver.clear()
            self._net_ord = None
            self._wanted_order = None
            if isinstance(msg.get("session"), str):   # un host vecchio non lo manda
                self.session_name = msg["session"]
            peer = _Peer(reader, writer, msg["name"], self.host, msg["media_port"])
            self._adopt_peer(peer)
            self.log("Collegato a %s (%s). Ricevo le tracce..." % (peer.name, self.host))
            await self._read_loop(peer)
            if not self._stopping:
                await asyncio.sleep(self.reconnect_interval)

    async def _write_loop(self, peer: _Peer) -> None:
        try:
            while True:
                msg = await peer.queue.get()
                try:
                    await frames.write_frame(peer.writer, msg)
                except frames.FrameError as err:
                    self.log("Messaggio '%s' non inviato: %s." % (msg.get("type"), err))
                finally:
                    peer.queue.task_done()
        except (ConnectionError, OSError):
            self._close_peer(peer, why="invio fallito")

    async def _read_loop(self, peer: _Peer) -> None:
        saluto = False
        perche = "collegamento caduto"
        try:
            while not peer.closed:
                msg = await frames.read_frame(peer.reader)
                if msg is None:
                    break
                peer.last_rx = time.monotonic()
                if msg["type"] == "bye":
                    saluto = True
                    break
                try:
                    self._on_net(peer, msg)
                except Exception as err:
                    if isinstance(err, (ValueError, KeyError, TypeError)):
                        self.log("Messaggio '%s' del collega non valido: ignorato (%s)." % (msg["type"], err))
                    else:
                        self._errore("messaggio di rete '%s'" % msg["type"])
        except frames.FrameError as err:
            perche = "dati non validi (%s)" % err
        except (ConnectionError, OSError, asyncio.IncompleteReadError):
            pass
        finally:
            self._close_peer(peer, bye=saluto, why=perche)

    def _close_peer(self, peer: _Peer, bye: bool = False, quiet: bool = False, why: str = "") -> None:
        """Chiude il collegamento (una volta sola) e avvisa agente e utente."""
        if peer.closed:
            return
        peer.closed = True
        if peer.writer_task is not None and peer.writer_task is not asyncio.current_task():
            peer.writer_task.cancel()
        try:
            peer.writer.close()
        except Exception:
            pass
        if self._peer is not peer:
            return
        self._peer = None
        self._pending.clear()
        self._claim_wait.clear()
        if quiet or self._stopping:
            return
        if bye:
            # Uscita voluta (non una caduta di rete): le tracce di chi esce tornano libere.
            # Se esce l'host la sessione è finita: tornano libere tutte.
            self._tell_session("waiting")
            if self.role == "host":
                self._free_tracks(peer.name)
                self._notice("info", "%s è uscito dalla sessione: le sue tracce sono di nuovo libere." % peer.name)
            else:
                self._free_tracks(None)
                self._notice("info", "%s ha chiuso la sessione: tutte le tracce sono di nuovo libere." % peer.name)
                # Sessione finita: il client non riprova a collegarsi, si ferma e la finestra lo dice
                # in rosso (prima restava acceso e ogni modifica dava solo "Non sei collegato").
                self.end_reason = "%s (owner) ha chiuso la sessione" % peer.name
                self._halt.set()
        else:
            self._tell_session("lost")
            self._notice("warn", "Collegamento con %s perso (%s). %s" % (
                peer.name, why or "?",
                "Riprovo a collegarmi." if self.role == "client" else "Aspetto che si ricolleghi."))

    def _free_tracks(self, who: str | None) -> None:
        """Rende libere le tracce di ``who`` (None = tutte) e lo dice all'agente."""
        for guid, e in list(self.mirror.tracks.items()):
            if e.owner is not None and (who is None or e.owner == who):
                e.owner = None
                self._agent_owner(guid)

    async def _ping_loop(self) -> None:
        while not self._stopping:
            await asyncio.sleep(self.ping_interval)
            peer = self._peer
            if peer is None or peer.closed:
                continue
            if time.monotonic() - peer.last_rx > self.peer_timeout:
                self._close_peer(peer, why="nessun segnale da %g secondi" % self.peer_timeout)
            else:
                self._net({"type": "ping"})

    async def _digest_loop(self) -> None:
        """Controllo di allineamento: mando le impronte (dello SPECCHIO) delle tracce che possiedo."""
        while not self._stopping:
            await asyncio.sleep(self.digest_interval)
            if not self._synced():
                continue
            tracce = self.mirror.digests(self.name, include_free=self.role == "host")
            for guid in self._pending:
                tracce.pop(guid, None)   # c'è un invio in viaggio: il confronto sarebbe falso
            self._net({"type": "digest", "tracks": tracce})
            self.stats["digest_inviati"] += 1

    # ------------------------------------------------------------------
    # Rete: messaggi in arrivo
    # ------------------------------------------------------------------

    def _on_net(self, peer: _Peer, msg: dict) -> None:
        tipo = msg["type"]
        if tipo == "ping":
            self._net({"type": "pong"})
        elif tipo == "pong":
            pass
        elif tipo == "digest":
            self._net_digest(msg)
        elif tipo == "want":
            self._net_want(_lista_guid(msg))
        elif tipo == "order":
            self._net_order(_lista_guid(msg))
        elif tipo == "shared_file":
            self._net_shared_file(msg)
        elif self.role == "host":
            if tipo == "track_state":
                self._host_track_state(peer, msg)
            elif tipo == "track_remove":
                self._host_track_remove(peer, self._guid(msg))
            elif tipo == "claim":
                self._host_claim(peer, _lista_guid(msg))
            elif tipo == "release":
                self._host_release(peer, _lista_guid(msg))
            elif tipo == "media_offer":
                self._host_media_offer(peer, msg)
        else:
            if tipo == "track_state":
                self._client_track_state(msg)
            elif tipo == "ack":
                self._client_ack(msg)
            elif tipo == "owner":
                self._client_owner(msg)
            elif tipo == "track_remove":
                self._client_track_remove(self._guid(msg))
            elif tipo == "sync_done":
                self._client_sync_done(peer)
            elif tipo == "media_have":
                self._client_media_have(msg)

    @staticmethod
    def _guid(msg: dict) -> str:
        guid = msg.get("guid")
        if not isinstance(guid, str) or not guid:
            raise ValueError("campo 'guid' non valido")
        return guid

    def _state_fields(self, msg: dict) -> tuple[str, str, str, list[dict]]:
        guid = self._guid(msg)
        name, chunk = msg.get("name", ""), msg.get("chunk")
        if not isinstance(name, str) or not isinstance(chunk, str):
            raise ValueError("stato di traccia non valido")
        return guid, name, chunk, _media_valida(msg.get("media", []))

    # --- host -----------------------------------------------------------

    def _host_track_state(self, peer: _Peer, msg: dict) -> None:
        guid, name, chunk, media = self._state_fields(msg)
        chi = peer.name
        e = self.mirror.get(guid)
        if not self.mirror.can_write(guid, chi, claim=bool(msg.get("claim"))):
            # Rifiutato: al client torna lo stato buono.
            self._net({"type": "owner", "guid": guid, "owner": e.owner})
            self._net(self._state_msg(e, force=True))
            self.log("Modifica di %s alla traccia '%s' rifiutata: %s." % (chi, e.name or guid, self._di_chi(e.owner)))
            return
        nuova = e is None
        cambia_owner = nuova or e.owner != chi
        entry, cambiata = self.mirror.put(guid, name, chunk, media, chi)
        if nuova:
            self._apply_wanted_order()
        self._net({"type": "ack", "guid": guid, "rev": entry.rev, "owner": entry.owner})
        if cambia_owner:
            self._net({"type": "owner", "guid": guid, "owner": chi})
            self._agent_owner(guid)
        if cambiata:
            self.log("Traccia '%s' ricevuta da %s (versione %d)." % (name or guid, chi, entry.rev))
            self._deliver(guid)

    def _host_track_remove(self, peer: _Peer, guid: str) -> None:
        e = self.mirror.get(guid)
        if e is None:
            return
        if e.owner != peer.name:
            self._net({"type": "owner", "guid": guid, "owner": e.owner})
            self._net(self._state_msg(e, force=True))
            self.log("%s ha provato a cancellare la traccia '%s', che non è sua: ripristinata."
                     % (peer.name, e.name or guid))
            return
        self._forget(guid)
        self.local.pop(guid, None)
        self._seen.pop(guid, None)
        self._to_agent({"type": "track_remove", "guid": guid})
        self.log("%s ha cancellato la sua traccia '%s'." % (peer.name, e.name or guid))

    def _host_claim(self, peer: _Peer, guids: list[str]) -> None:
        for guid in guids:
            e = self.mirror.get(guid)
            prima = e.owner if e else None
            ok = self.mirror.claim(guid, peer.name)
            self._net({"type": "owner", "guid": guid, "owner": e.owner if e else None})
            if ok and prima != peer.name:
                self._agent_owner(guid)
                self.log("Checkout: la traccia '%s' ora è di %s." % (e.name or guid, peer.name))
            elif not ok:
                self.log("Checkout di %s rifiutato per la traccia '%s'." % (peer.name, (e.name if e else "") or guid))

    def _host_release(self, peer: _Peer, guids: list[str]) -> None:
        for guid in guids:
            e = self.mirror.get(guid)
            ok = self.mirror.release(guid, peer.name)
            self._net({"type": "owner", "guid": guid, "owner": e.owner if e else None})
            if ok:
                self._agent_owner(guid)
                self.log("%s ha rilasciato la traccia '%s': ora è libera." % (peer.name, e.name or guid))

    # --- client ---------------------------------------------------------

    def _client_track_state(self, msg: dict) -> None:
        guid, name, chunk, media = self._state_fields(msg)
        rev, owner, force = msg.get("rev"), msg.get("owner"), bool(msg.get("force"))
        if not isinstance(rev, int) or isinstance(rev, bool) or not (owner is None or isinstance(owner, str)):
            raise ValueError("stato di traccia non valido")
        e = self.mirror.get(guid)
        if e is not None and not force and rev <= e.rev:
            return   # ho già questa versione o una più nuova
        nuova = e is None
        prima = e.owner if e else None
        entry, _ = self.mirror.put(guid, name, chunk, media, owner, rev)
        if nuova:
            self._place(guid, msg.get("after"))
        if force and self._pending.pop(guid, None):
            self._notice("warn", "La traccia '%s' %s: la tua modifica è stata annullata."
                         % (name or guid, self._di_chi(owner)))
        if nuova or prima != owner:
            self._agent_owner(guid)
        loc = self.local.get(guid)
        if owner == self.name and not force and loc is not None:
            return   # è mia: lo stato buono è quello che ho io (dopo sync_done lo rimando se diverso)
        if loc is None or loc.digest != entry.digest:
            self.log("Traccia '%s' ricevuta da %s (versione %d)." % (name or guid, self._peer_name, rev))
            self._deliver(guid, force=force)

    def _place(self, guid: str, after) -> None:
        """Mette una traccia nuova al posto giusto dell'ordine ("" = in cima, sconosciuto = in fondo)."""
        ordine = [g for g in self.mirror.order if g != guid]
        if after == "":
            ordine.insert(0, guid)
        elif isinstance(after, str) and after in ordine:
            ordine.insert(ordine.index(after) + 1, guid)
        else:
            ordine.append(guid)
        self.mirror.order = ordine

    def _client_ack(self, msg: dict) -> None:
        guid = self._guid(msg)
        rev, owner = msg.get("rev"), msg.get("owner")
        if not isinstance(rev, int) or not (owner is None or isinstance(owner, str)):
            raise ValueError("ack non valido")
        coda = self._pending.get(guid)
        if coda:
            loc, claim = coda.popleft()
            if not coda:
                del self._pending[guid]
        else:
            loc, claim = self.local.get(guid), False
        if loc is None:
            return   # traccia nel frattempo cancellata
        e = self.mirror.get(guid)
        nuova = e is None
        prima = e.owner if e else None
        self.mirror.put(guid, loc.name, loc.chunk, loc.media, owner, rev)
        if nuova:
            self._apply_wanted_order()
        if nuova or claim or prima != owner:
            self._agent_owner(guid)
        self.log("Traccia '%s' accettata dall'host (versione %d)." % (loc.name or guid, rev))

    def _client_owner(self, msg: dict) -> None:
        guid = self._guid(msg)
        owner = msg.get("owner")
        if not (owner is None or isinstance(owner, str)):
            raise ValueError("owner non valido")
        e = self.mirror.get(guid)
        aspettavo = guid in self._claim_wait
        self._claim_wait.discard(guid)
        if e is not None:
            if e.owner != owner or aspettavo:
                e.owner = owner
                self._agent_owner(guid)
                self.log("Traccia '%s': %s." % (e.name or guid,
                                                "ora è tua" if owner == self.name else
                                                "ora è di %s" % owner if owner else "ora è libera"))
        elif aspettavo:
            self._agent_owner(guid)
        if aspettavo and owner != self.name:
            self._notice("warn", "Checkout rifiutato: la traccia '%s' %s."
                         % ((e.name if e else "") or guid, self._di_chi(owner) if e else "non è nota all'host"))

    def _client_track_remove(self, guid: str) -> None:
        e = self.mirror.get(guid)
        if e is None or e.owner == self.name:
            return   # le mie tracce le cancello solo io
        self._forget(guid)
        self.local.pop(guid, None)
        self._seen.pop(guid, None)
        self._to_agent({"type": "track_remove", "guid": guid})
        self.log("%s ha cancellato la sua traccia '%s'." % (self._peer_name, e.name or guid))

    def _client_sync_done(self, peer: _Peer) -> None:
        peer.synced = True
        self.log("Allineato con %s: %d tracce in sessione." % (peer.name, len(self.mirror.tracks)))
        self._tell_session("connected")
        self._notice("info", "Collegato a %s." % peer.name)
        if self.temporaneo and self._prima_sync:
            # P7: il progetto temporaneo è una copia di quello dell'host. Al primo ingresso le tracce
            # che l'host non conosce sono avanzi della copia: si tolgono invece di diventare mie.
            # Dopo una riconnessione no: lì sono tracce nuove vere.
            self._prima_sync = False
            self._togli_avanzi()
        if self.temporaneo:
            self._offerta_firma = None   # dopo ogni ingresso l'offerta si rimanda
        # Le tracce che ho solo io diventano mie; le mie cambiate mentre ero scollegato ripartono.
        self._reconcile()

    # --- tutti e due ------------------------------------------------------

    def _net_order(self, guids: list[str]) -> None:
        self._net_ord = list(guids)
        self._wanted_order = list(guids)
        self.mirror.set_order(guids)
        if guids != self._agent_ord:
            self._order_to_agent(guids)

    def _net_digest(self, msg: dict) -> None:
        tracce = msg.get("tracks")
        if not isinstance(tracce, dict):
            raise ValueError("campo 'tracks' non valido")
        if not self._synced():
            return
        # Confronto solo fra specchi: mai con il chunk locale.
        diverse = []
        for guid, impronta in tracce.items():
            e = self.mirror.get(guid)
            if (e is None or e.digest != impronta) and guid not in self._pending:
                diverse.append(guid)
        if diverse:
            self._net({"type": "want", "guids": diverse})
            self.stats["want_inviati"] += 1
            self.log("Controllo di allineamento: %d tracce diverse, le richiedo a %s." % (len(diverse), self._peer_name))

    def _net_want(self, guids: list[str]) -> None:
        self.stats["want_ricevuti"] += 1
        for guid in guids:
            e = self.mirror.get(guid)
            if e is None:
                continue
            if self.role == "host":
                self._net({"type": "owner", "guid": guid, "owner": e.owner})
                self._net(self._state_msg(e, force=True))
            elif e.owner == self.name and self._synced():
                loc = self.local.get(guid) or LocalEntry(e.name, e.chunk, e.media, e.digest)
                self._send_state(guid, loc, False)

    # ------------------------------------------------------------------
    # P7: copia del progetto per il client (host)
    # ------------------------------------------------------------------

    async def _serve_project(self, writer, chi: str, indirizzo: str) -> None:
        """Host: manda al collega la copia viva del progetto, poi chiude il collegamento."""
        try:
            risposta = await self._project_reply()
            self.log("Copia del progetto mandata a %s (%d file audio)." % (chi, len(risposta["media"])))
        except _NoCopy as err:
            risposta = {"type": "reject", "reason": str(err)}
            self.log("Copia del progetto per %s (da %s) non mandata: %s." % (chi, indirizzo, err))
        try:
            await frames.write_frame(writer, risposta)
        except (frames.FrameError, ConnectionError, OSError) as err:
            self.log("Copia del progetto per %s non spedita: %s." % (chi, err))
        finally:
            writer.close()

    async def _project_reply(self) -> dict:
        """Chiede all'agente una copia del progetto aperto e la prepara per la rete (P7 §3.1)."""
        if self.link.epoch is None or not self.link.check_agent():
            raise _NoCopy("REAPER dell'host non risponde")
        if not self.rpp_path or self.project_dir is None:
            raise _NoCopy("il progetto dell'host non è salvato")
        copie = os.path.join(self.io_dir, "copie")
        os.makedirs(copie, exist_ok=True)
        cid = secrets.token_hex(6)
        file = os.path.join(copie, cid + ".rpp")
        attesa = asyncio.get_running_loop().create_future()
        self._copie[cid] = attesa
        try:
            self._to_agent({"type": "copy_request", "id": cid, "file": file})
            try:
                ok, errore = await asyncio.wait_for(attesa, self.copy_timeout)
            except asyncio.TimeoutError:
                raise _NoCopy("REAPER dell'host non ha salvato la copia in tempo") from None
            if not ok:
                raise _NoCopy("REAPER dell'host non ha salvato la copia (%s)" % (errore or "?"))
            try:
                with open(file, encoding="utf-8", errors="replace", newline="") as f:
                    testo = f.read()
            except OSError as err:
                raise _NoCopy("copia del progetto illeggibile (%s)" % err) from None
        finally:
            self._copie.pop(cid, None)
            try:
                os.remove(file)
            except OSError:
                pass
        rete, media = progetto.per_rete(testo, copie, self.project_dir)
        self._register_media(media)
        gluon = None
        info = await asyncio.to_thread(gluonpath.workspace_info, self.rpp_path)
        if info is not None:
            gluon = {"repo": info[1], "rel": info[2]}
        return {"type": "project", "proto": frames.PROTO, "host": self.name, "session": self.session_name,
                "rpp_name": os.path.basename(self.rpp_path), "rpp": rete, "media": media,
                "media_port": self.media_port, "audio": self.audio_base, "gluon": gluon}

    # ------------------------------------------------------------------
    # P7: progetto temporaneo (client)
    # ------------------------------------------------------------------

    def _togli_avanzi(self) -> None:
        """Client temporaneo: toglie dal REAPER locale le tracce che l'host non conosce."""
        via = [g for g in list(self.local) if self.mirror.get(g) is None and g not in self._pending]
        for guid in via:
            loc = self.local.pop(guid)
            self._seen.pop(guid, None)
            self._to_agent({"type": "track_remove", "guid": guid})
            self.log("Traccia '%s' tolta: è nella copia ma non nella sessione." % (loc.name or guid))
        if via:
            self.local_order = [g for g in self.local_order if g not in via]

    def _mia_cartella_audio(self) -> str | None:
        """Client: la mia cartella audio, relativa al progetto temporaneo (None = non ancora nota)."""
        if self.project_dir is None or not self.ready.is_set():
            return None
        return cartella_utente(progetto.audio_relativa(self.audio_base), self.name)

    async def _offer_loop(self) -> None:
        while not self._stopping:
            await asyncio.sleep(self.offer_interval)
            try:
                await self._offer_step()
            except asyncio.CancelledError:
                raise
            except Exception:
                self._errore("offerta dei file audio")

    async def _offer_step(self) -> None:
        """Client: guarda la mia cartella audio e, se è cambiata, la offre all'host (P7 §3.4).

        Si offre solo un file con la stessa dimensione per due controlli di fila: uno che sta
        ancora registrando cresce, e l'host lo scaricherebbe a metà.
        """
        rel_audio = self._mia_cartella_audio()
        if rel_audio is None:
            return
        adesso = dict(await asyncio.to_thread(temporaneo.file_audio, self.project_dir, rel_audio))
        prima, self._scan_prima = self._scan_prima, adesso
        if prima is None:
            temporaneo.scrivi_consegna(self.project_dir, rel_audio, self._confermati)
            return
        fermi = {rel: dim for rel, dim in adesso.items() if prima.get(rel) == dim}
        if not self._synced():
            return
        firma = tuple(sorted(fermi.items()))
        if firma == self._offerta_firma:
            return
        self._offerta_firma = firma
        self._offerta_id += 1
        files = []
        for rel, dim in sorted(fermi.items()):
            token = _token_proj(rel)
            self.media.register(token, os.path.join(self.project_dir, *rel.split("/")))
            files.append({"path": rel, "size": dim, "token": token})
        self._offerte[self._offerta_id] = dict(fermi)
        for vecchia in [i for i in self._offerte if i <= self._offerta_id - 10]:
            del self._offerte[vecchia]
        self._net({"type": "media_offer", "id": self._offerta_id, "files": files})
        self.log("Offerti all'host %d file audio miei." % len(files))

    def _client_media_have(self, msg: dict) -> None:
        oid, tokens = msg.get("id"), msg.get("tokens")
        if not isinstance(oid, int) or not isinstance(tokens, list) or not all(isinstance(t, str) for t in tokens):
            raise ValueError("media_have non valido")
        offerta = self._offerte.get(oid)
        if offerta is None or not self.temporaneo:
            return
        ha = set(tokens)
        for rel, dim in offerta.items():
            if _token_proj(rel) in ha:
                self._confermati[rel] = dim
        rel_audio = self._mia_cartella_audio()
        if rel_audio is not None:
            temporaneo.scrivi_consegna(self.project_dir, rel_audio, self._confermati)
        manca = [r for r, d in offerta.items() if self._confermati.get(r) != d]
        self.log("L'host ha %d file audio miei su %d." % (len(offerta) - len(manca), len(offerta)))

    # ------------------------------------------------------------------
    # P7: file del collega che devono arrivare (host)
    # ------------------------------------------------------------------

    def _host_media_offer(self, peer: _Peer, msg: dict) -> None:
        oid, files = msg.get("id"), msg.get("files")
        if not isinstance(oid, int) or not isinstance(files, list):
            raise ValueError("media_offer non valido")
        for f in files:
            if not (isinstance(f, dict) and isinstance(f.get("path"), str) and f["path"]
                    and isinstance(f.get("size"), int) and not isinstance(f.get("size"), bool) and f["size"] >= 0
                    and isinstance(f.get("token"), str) and f["token"]):
                raise ValueError("voce di 'files' non valida")
        self._offerta_nuova = (peer, oid, files)
        if self._offerta_task is None or self._offerta_task.done():
            self._offerta_task = asyncio.create_task(self._offer_worker())

    async def _offer_worker(self) -> None:
        try:
            while self._offerta_nuova is not None and not self._stopping:
                peer, oid, files = self._offerta_nuova
                self._offerta_nuova = None
                if peer.closed or self.project_dir is None:
                    continue
                await self._lavora_offerta(peer, oid, files)
        except asyncio.CancelledError:
            raise
        except Exception:
            self._errore("file offerti dal collega")

    async def _lavora_offerta(self, peer: _Peer, oid: int, files: list[dict]) -> None:
        base = cartella_utente(progetto.audio_relativa(self.audio_base), peer.name)
        validi = []
        for f in files:
            if not _sotto(f["path"], base):
                self.log("File offerto da %s fuori dalla sua cartella audio: ignorato (%s)." % (peer.name, f["path"]))
                continue
            try:
                dest = mediaref._proj_dest(f["path"], self.project_dir)
            except ValueError as err:
                self.log("File offerto da %s rifiutato (%s)." % (peer.name, err))
                continue
            validi.append((f, dest))
        ha: list[str] = []
        self._set_mancano(len(validi))
        for f, dest in validi:
            if self._offerta_nuova is not None or peer.closed or self._stopping:
                return   # c'è un'offerta più nuova (o il collega è andato): si riparte da quella
            if not await self._prendi_offerto(peer, f, dest):
                continue
            ha.append(f["token"])
            self._set_mancano(self.mancano - 1)
        self._set_mancano(len(validi) - len(ha))
        self._net({"type": "media_have", "id": oid, "tokens": ha})

    async def _prendi_offerto(self, peer: _Peer, f: dict, dest: str) -> bool:
        """Host: il file offerto c'è (stessa dimensione) o si scarica. False = non c'è."""
        lock = self._dl_locks.setdefault(dest, asyncio.Lock())
        async with lock:
            if _file_grande(dest, f["size"]):
                return True
            if os.path.lexists(dest):
                self._notice("warn", "Il file '%s' di %s c'è già con un'altra dimensione: non lo sovrascrivo."
                             % (f["path"], peer.name))
                return False
            for tentativo in range(1, self.download_tries + 1):
                if peer.closed or self._stopping:
                    return False
                try:
                    await asyncio.to_thread(mediahttp.download, peer.ip, peer.media_port, f["token"], self.code,
                                            dest, f["size"], self.download_timeout)
                    self.stats["scaricati"] += 1
                    self.log("File audio di %s arrivato: %s (%d byte)." % (peer.name, f["path"], f["size"]))
                    return True
                except mediahttp.MediaError as err:
                    self.log("Scarico di '%s' fallito (tentativo %d di %d): %s"
                             % (f["path"], tentativo, self.download_tries, err))
                if tentativo < self.download_tries:
                    await asyncio.sleep(self.download_retry_wait)
            self.stats["scarichi_falliti"] += 1
            return False

    def _set_mancano(self, n: int) -> None:
        n = max(0, n)
        if n != self.mancano:
            self.mancano = n
            if self.on_info is not None:
                try:
                    self.on_info(mancano=n)
                except Exception:
                    self._errore("sidecar_info")

    # ------------------------------------------------------------------
    # P22: Shared Audio Files
    # ------------------------------------------------------------------
    # Un file audio che sta nella cartella di un altro utente ("<nome> Audio Files") e che uso in
    # una MIA traccia viene copiato in "<audio>/Shared Audio Files/" e la traccia punta alla copia.
    # Anche chi ha il file originale nella sua cartella passa alla copia condivisa quando ne ha una
    # identica (stessa dimensione e SHA-1). Se qualcuno modifica un file condiviso (es. con RX),
    # la versione nuova va al collega, che la mette al posto della sua.

    def _shared_rel(self) -> str | None:
        """Cartella condivisa relativa al progetto (None = cartella audio non nota)."""
        if self.audio_base is None:
            return None
        return condivisi.cartella_condivisa(progetto.audio_relativa(self.audio_base))

    async def _shared_loop(self) -> None:
        while not self._stopping:
            await asyncio.sleep(self.shared_interval)
            try:
                await self._shared_step()
            except asyncio.CancelledError:
                raise
            except Exception:
                self._errore("Shared Audio Files")

    async def _shared_step(self) -> None:
        if self.project_dir is None or not self.ready.is_set() or self._shared_rel() is None:
            return
        await self._shared_sposta()
        await self._shared_guarda()

    async def _shared_sposta(self) -> None:
        """Le mie tracce che usano un file nella cartella di un utente passano alla copia condivisa."""
        base = progetto.audio_relativa(self.audio_base)
        shared = self._shared_rel()
        mia = _nome_cartella(self.name) + " Audio Files"
        cartella = os.path.join(self.project_dir, *shared.split("/"))
        adesso = time.monotonic()
        for guid, loc in list(self.local.items()):
            e = self.mirror.get(guid)
            if e is None or e.owner != self.name or guid in self._pending or guid in self._sent:
                continue
            for m in loc.media:
                rel = m.get("path", "")
                if m.get("kind") != "proj" or m.get("size", -1) < 0 or condivisi.in_condivisa(rel, base):
                    continue
                altrui = condivisi.cartella_altrui(rel, base, mia)
                parti = rel.split("/")
                in_mia = condivisi.cartella_altrui(rel, base, "") and not altrui   # nella MIA cartella
                if not (altrui or in_mia):
                    continue
                if adesso - self._shared_spostati.get((guid, rel), -1e9) < 30:
                    continue   # già chiesto da poco
                try:
                    da = mediaref._proj_dest(rel, self.project_dir)
                except ValueError:
                    continue
                if not _file_grande(da, m["size"]):
                    continue
                dest, esiste = condivisi.destinazione(cartella, parti[-1], m["size"])
                if esiste:
                    uguali = await asyncio.to_thread(
                        lambda: condivisi.sha1_file(da) == condivisi.sha1_file(dest))
                    if not uguali:
                        continue
                elif altrui:
                    await asyncio.to_thread(condivisi.copia, da, dest)
                    self.log("File '%s' copiato in %s." % (parti[-1], condivisi.CARTELLA))
                else:
                    continue   # file mio senza copia condivisa: resta dov'è
                self._shared_spostati[(guid, rel)] = adesso
                self._to_agent({"type": "media_move", "guid": guid, "from": da, "from_rel": rel, "to": dest})

    async def _shared_guarda(self) -> None:
        """Un file condiviso fermo da un giro e cambiato davvero (SHA-1 diverso) va al collega."""
        shared = self._shared_rel()
        cartella = os.path.join(self.project_dir, *shared.split("/"))
        adesso = await asyncio.to_thread(condivisi.scansiona, cartella)
        prima, self._shared_prima = self._shared_prima, adesso
        if prima is None:
            prima = {}
        for r, stat in adesso.items():
            noto = self._shared_noti.get(r)
            if noto is not None and noto[0] == stat:
                continue
            if prima.get(r) != stat:
                continue   # sta ancora cambiando: si aspetta un giro
            rel = shared + "/" + r
            percorso = os.path.join(cartella, *r.split("/"))
            sha = await asyncio.to_thread(condivisi.sha1_file, percorso)
            self._shared_noti[r] = (stat, sha)
            if noto is None or noto[1] == sha:
                continue   # visto la prima volta, o stesso contenuto
            token = _token_proj(rel)[:8] + sha[:12]
            self.media.register(token, percorso)
            self._net({"type": "shared_file", "path": rel, "size": stat[0], "sha1": sha, "token": token})
            self.log("File condiviso '%s' modificato: mando la versione nuova al collega." % r)

    def _net_shared_file(self, msg: dict) -> None:
        rel, size, sha, token = msg.get("path"), msg.get("size"), msg.get("sha1"), msg.get("token")
        if not (isinstance(rel, str) and isinstance(size, int) and not isinstance(size, bool) and size >= 0
                and isinstance(sha, str) and re.fullmatch(r"[0-9a-f]{40}", sha)
                and isinstance(token, str) and token):
            raise ValueError("shared_file non valido")
        if self.project_dir is None or self.audio_base is None:
            return
        if not condivisi.in_condivisa(rel, progetto.audio_relativa(self.audio_base)):
            self.log("File condiviso fuori da %s: ignorato (%s)." % (condivisi.CARTELLA, rel))
            return
        dest = mediaref._proj_dest(rel, self.project_dir)
        self._tasks.append(asyncio.create_task(self._prendi_condiviso(rel, dest, size, sha, token)))

    async def _prendi_condiviso(self, rel: str, dest: str, size: int, sha: str, token: str) -> None:
        try:
            lock = self._dl_locks.setdefault(dest, asyncio.Lock())
            async with lock:
                if os.path.isfile(dest) and await asyncio.to_thread(condivisi.sha1_file, dest) == sha:
                    return   # ce l'ho già uguale
                da = self._peer_media
                if da is None:
                    return
                nuovo = dest + ".jbgnew"
                await asyncio.to_thread(mediahttp.download, da[0], da[1], token, self.code,
                                        nuovo, size, self.download_timeout)
                if await asyncio.to_thread(condivisi.sha1_file, nuovo) != sha:
                    os.remove(nuovo)
                    self.log("File condiviso '%s' arrivato rovinato: scartato." % rel)
                    return
                # da qui il file nuovo è "noto": quando la scansione lo vede non lo rimanda indietro
                shared = self._shared_rel() or ""
                r = rel[len(shared) + 1:] if rel.startswith(shared + "/") else rel
                st = os.stat(nuovo)
                self._shared_noti[r] = ((st.st_size, st.st_mtime_ns), sha)
                if os.path.exists(dest):
                    self._shared_scambi[dest] = r
                    self._to_agent({"type": "media_swap", "file": dest, "new": nuovo})
                else:
                    os.replace(nuovo, dest)
                self.log("File condiviso aggiornato dal collega: %s." % rel)
        except asyncio.CancelledError:
            raise
        except Exception:
            self._errore("file condiviso %s" % rel)

    def _shared_swapped(self, header: dict) -> None:
        """L'agente ha messo al suo posto un file condiviso arrivato dal collega."""
        file = header.get("file", "")
        r = self._shared_scambi.pop(file, None)
        if header.get("ok") != "1":
            self._notice("warn", "Non riesco a sostituire il file condiviso '%s': %s"
                         % (os.path.basename(file), header.get("error", "?")))
            return
        if r is not None and r in self._shared_noti:
            try:
                st = os.stat(file)
                self._shared_noti[r] = ((st.st_size, st.st_mtime_ns), self._shared_noti[r][1])
            except OSError:
                pass

    # ------------------------------------------------------------------

    def _errore(self, dove: str) -> None:
        """Un errore imprevisto non deve fermare il sidecar: si scrive e si va avanti."""
        ultima = traceback.format_exc().strip().splitlines()
        self.log("Errore interno (%s): %s" % (dove, ultima[-1] if ultima else "?"))
        for riga in ultima[-6:-1]:
            self.log("    " + riga)
