"""Riga di comando del sidecar JBG_Collab.

    python3 -m jbg_collab host [--codice <password>] [--sessione <nome>]   chi apre la sessione
    python3 -m jbg_collab cerca                                            elenca le sessioni aperte sulla rete
    python3 -m jbg_collab join <IP> --codice <password>                    chi entra
    python3 -m jbg_collab prendi <IP> --codice <password> --cartella <radice>   copia del progetto dell'host (P7)
    python3 -m jbg_collab pulisci --cartella <dir> --radice <radice>      cancella il progetto temporaneo (P7)

Solo libreria standard. Funziona su macOS e Windows.
"""

from __future__ import annotations

import argparse
import asyncio
import getpass
import hashlib
import os
import secrets
import signal
import socket
import sys
import time

from . import discovery, frames, presa, temporaneo
from .session import Session

PORTA = 47800
PORTA_MEDIA = 47801


def default_io_dir() -> str:
    """Cartella di scambio predefinita: quella che usa lo script in REAPER."""
    if sys.platform == "darwin":
        base = os.path.join(os.path.expanduser("~"), "Library", "Application Support")
    elif os.name == "nt":
        base = os.environ.get("APPDATA") or os.path.join(os.path.expanduser("~"), "AppData", "Roaming")
    else:
        base = os.path.join(os.path.expanduser("~"), ".config")
    return os.path.join(base, "REAPER", "JBG_Collab", "io")


def default_name() -> str:
    """Nome utente del computer."""
    try:
        return getpass.getuser() or "utente"
    except Exception:
        return "utente"


def lan_ip(verso: str = "10.255.255.255") -> str:
    """Il mio indirizzo sulla rete locale.

    Trucco: un socket UDP "collegato" a un indirizzo non manda nessun pacchetto, ma fa
    scegliere al sistema la scheda di rete giusta; poi si legge il proprio indirizzo.
    """
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect((verso, 1))
        return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        s.close()


def new_code() -> str:
    """Codice di sessione casuale di 6 cifre."""
    return "%06d" % secrets.randbelow(1000000)


def chiave(password: str) -> str:
    """La chiave di sessione ricavata dalla password (o dal codice a caso).

    Sulla rete viaggia questa, mai la password scritta dall'utente. Host e collega la ricavano
    allo stesso modo, quindi coincidono solo se la password è la stessa.
    """
    return hashlib.sha256(("JBG_Collab\n" + password).encode("utf-8", "surrogatepass")).hexdigest()[:32]


def read_start_file(percorso: str) -> dict[str, str]:
    """Legge il file di avvio scritto dallo script in REAPER (righe chiave=valore) e lo cancella.

    Serve a non mettere password e nome della sessione nella riga di comando.
    """
    campi: dict[str, str] = {}
    try:
        with open(percorso, encoding="utf-8", errors="replace") as f:
            for riga in f:
                riga = riga.rstrip("\r\n")
                if "=" in riga:
                    k, v = riga.split("=", 1)
                    campi[k] = v
    except OSError:
        return {}
    try:
        os.remove(percorso)
    except OSError:
        pass
    return campi


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="python3 -m jbg_collab",
        description="JBG_Collab: due persone sulla stessa rete lavorano sullo stesso progetto REAPER.")
    sub = p.add_subparsers(dest="comando", required=True)

    h = sub.add_parser("host", help="apre la sessione (decide di chi sono le tracce)")
    h.add_argument("--name", default=None, help="il tuo nome (predefinito: nome utente del computer)")
    h.add_argument("--bind", default=None, help="indirizzo su cui ascoltare (predefinito: quello della rete locale)")
    h.add_argument("--port", type=int, default=PORTA, help="porta della sessione (predefinita %d)" % PORTA)
    h.add_argument("--media-port", type=int, default=PORTA_MEDIA,
                   help="porta dei file audio (predefinita %d)" % PORTA_MEDIA)
    h.add_argument("--code", "--codice", "--password", dest="code", default=None,
                   help="password della sessione (predefinita: codice di 6 cifre a caso)")
    h.add_argument("--sessione", default=None, help="nome della sessione, visibile a chi cerca sulla rete")
    h.add_argument("--porta-ricerca", dest="porta_ricerca", type=int, default=discovery.PORTA_RICERCA,
                   help="porta degli annunci per la ricerca (predefinita %d; 0 = nessun annuncio)"
                   % discovery.PORTA_RICERCA)
    h.add_argument("--avvio-file", dest="avvio_file", default=None,
                   help="file con password e nome della sessione (lo scrive lo script in REAPER)")
    h.add_argument("--io", default=None, help="cartella di scambio con REAPER")
    h.add_argument("--da-reaper", dest="da_reaper", action="store_true",
                   help="avviato dallo script in REAPER (niente terminale: stato e registro su file)")

    j = sub.add_parser("join", help="entra nella sessione aperta dal collega")
    j.add_argument("ip", help="indirizzo dell'host (lo mostra il suo terminale)")
    j.add_argument("--codice", "--code", "--password", dest="code", default=None,
                   help="password della sessione (o il codice che mostra l'host)")
    j.add_argument("--avvio-file", dest="avvio_file", default=None,
                   help="file con la password (lo scrive lo script in REAPER)")
    j.add_argument("--name", default=None, help="il tuo nome (predefinito: nome utente del computer)")
    j.add_argument("--port", type=int, default=PORTA, help="porta della sessione dell'host (predefinita %d)" % PORTA)
    j.add_argument("--media-port", type=int, default=PORTA_MEDIA,
                   help="porta dei TUOI file audio (predefinita %d)" % PORTA_MEDIA)
    j.add_argument("--io", default=None, help="cartella di scambio con REAPER")
    j.add_argument("--yes", action="store_true", help="non chiedere conferma")
    j.add_argument("--da-reaper", dest="da_reaper", action="store_true",
                   help="avviato dallo script in REAPER (la conferma l'ha già chiesta lui)")
    j.add_argument("--temporaneo", default=None,
                   help="cartella del progetto temporaneo preso con `prendi` (P7)")
    j.add_argument("--gluon", default=None,
                   help="copia Gluon dello stesso progetto, da cui usare i file audio uguali (P7)")

    pr = sub.add_parser("prendi", help="scarica la copia del progetto dell'host in una cartella temporanea")
    pr.add_argument("ip", help="indirizzo dell'host")
    pr.add_argument("--codice", "--code", "--password", dest="code", default=None, help="password della sessione")
    pr.add_argument("--avvio-file", dest="avvio_file", default=None, help="file con la password (da REAPER)")
    pr.add_argument("--cartella", required=True, help="cartella dove creare i progetti temporanei")
    pr.add_argument("--name", default=None, help="il tuo nome (predefinito: nome utente del computer)")
    pr.add_argument("--port", type=int, default=PORTA, help="porta della sessione dell'host (predefinita %d)" % PORTA)
    pr.add_argument("--io", default=None, help="cartella di scambio con REAPER: lì va presa.txt")
    pr.add_argument("--da-reaper", dest="da_reaper", action="store_true",
                    help="avviato dallo script in REAPER (registro su file)")

    pu = sub.add_parser("pulisci", help="cancella un progetto temporaneo, solo se l'host ha tutti i tuoi file")
    pu.add_argument("--cartella", required=True, help="la cartella del progetto temporaneo")
    pu.add_argument("--radice", required=True, help="la cartella dei progetti temporanei che la contiene")
    pu.add_argument("--audio", default=None, help="la tua cartella audio, relativa (se manca nella consegna)")
    pu.add_argument("--prova", action="store_true", help="controlla e misura soltanto, non cancella niente")
    pu.add_argument("--io", default=None, help="cartella di scambio con REAPER: lì va pulizia.txt")

    c = sub.add_parser("cerca", help="elenca le sessioni aperte sulla rete locale")
    c.add_argument("--attesa", type=float, default=1.5, help="secondi di ascolto (predefinito 1.5)")
    c.add_argument("--porta-ricerca", dest="porta_ricerca", type=int, default=discovery.PORTA_RICERCA,
                   help="porta degli annunci (predefinita %d)" % discovery.PORTA_RICERCA)
    c.add_argument("--io", default=None, help="cartella di scambio con REAPER: lì viene scritto sessioni.txt")
    return p


def _log(text: str) -> None:
    print("[%s] %s" % (time.strftime("%H:%M:%S"), text), flush=True)


def confirm_join(ip: str, ask=None, out=print) -> bool:
    """Spiega cosa succede entrando e chiede conferma. True = si procede."""
    if ask is None:
        ask = input   # cercato adesso, non alla definizione: così i test possono sostituirlo
    out("Stai per entrare nella sessione di %s." % ip)
    out("Il progetto aperto nel TUO REAPER verrà allineato a quello dell'host:")
    out("  - le tracce che ha anche l'host (stesso GUID) diventano uguali alle sue;")
    out("  - le tracce che hai solo tu restano, diventano tue e vengono mandate all'host;")
    out("  - nessuna traccia viene cancellata.")
    out("Cambia solo quello che vedi in REAPER: il file su disco cambia soltanto se salvi.")
    try:
        risposta = ask("Continuo? [s/N] ")
    except EOFError:
        risposta = ""
    return risposta.strip().lower() in ("s", "si", "sì", "y", "yes")


def host_banner(ip: str, port: int, media_port: int, code: str, scelta: bool = False) -> list[str]:
    """Le righe che l'host vede all'avvio. `scelta` = la password l'ha scelta l'utente (non si mostra)."""
    riga = "python3 -m jbg_collab join %s --codice %s" % (ip, "<la tua password>" if scelta else code)
    if port != PORTA:
        riga += " --port %d" % port
    return [
        "JBG_Collab: sessione aperta (sei l'host).",
        "  Il tuo indirizzo sulla rete locale: %s" % ip,
        "  Porta: %d   (file audio: %d)" % (port, media_port),
        "  Password: %s" % ("quella che hai scelto" if scelta else code),
        "Il collega deve scrivere nel suo terminale questa riga:",
        "  " + riga,
        "Per chiudere la sessione: Ctrl+C.",
    ]


# ---------------------------------------------------------------------------
# Avvio da REAPER (--da-reaper): niente terminale. PROTOCOL §1.3.
# ---------------------------------------------------------------------------

INFO_FILE = "sidecar_info.txt"     # scritto da noi: stato, ruolo, indirizzo, codice, errore
STOP_FILE = "sidecar_stop"         # lo crea lo script in REAPER per dirci di chiudere
AGENT_SILENCE = 600.0              # secondi senza notizie dall'agente dopo cui ci si ferma da soli


def write_info(io_dir: str, **campi) -> None:
    """Scrive sidecar_info.txt (righe chiave=valore) in modo che non si legga mai a metà."""
    os.makedirs(io_dir, exist_ok=True)
    righe = ["%s=%s" % (k, str(v).replace("\n", " ").replace("\r", " ")) for k, v in campi.items()]
    tmp = os.path.join(io_dir, "sidecar_info.tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("\n".join(righe) + "\n")
    os.replace(tmp, os.path.join(io_dir, INFO_FILE))


def agent_last_alive(io_dir: str) -> float | None:
    """L'ultimo `alive` scritto dall'agente in agent_state.txt, o None se non si legge."""
    try:
        with open(os.path.join(io_dir, "agent_state.txt"), encoding="utf-8", errors="replace") as f:
            for riga in f:
                if riga.startswith("alive="):
                    return float(riga[6:].strip())
    except (OSError, ValueError):
        pass
    return None


def should_stop(io_dir: str, start_ppid: int, last_seen: float, now: float) -> str | None:
    """Motivo per cui il sidecar avviato da REAPER deve chiudersi, o None se resta acceso."""
    if os.path.exists(os.path.join(io_dir, STOP_FILE)):
        return "chiusura chiesta da REAPER"
    if os.name != "nt" and start_ppid > 1 and os.getppid() != start_ppid:
        return "REAPER non c'è più"
    if now - last_seen > AGENT_SILENCE:
        return "lo script in REAPER tace da troppo tempo"
    return None


async def _watchdog(session: Session, io_dir: str, start_ppid: int, pausa: float = 0.5) -> None:
    """Guarda ogni mezzo secondo se è ora di chiudere (solo con --da-reaper)."""
    last_seen = time.time()
    while True:
        vivo = agent_last_alive(io_dir)
        if vivo is not None and vivo > last_seen:
            last_seen = min(vivo, time.time())
        motivo = should_stop(io_dir, start_ppid, last_seen, time.time())
        if motivo:
            _log("Mi fermo: %s." % motivo)
            session.request_stop()
            return
        await asyncio.sleep(pausa)


SESSIONS_FILE = "sessioni.txt"     # risultato di `cerca`, letto dallo script in REAPER


def format_sessions(trovate: list[dict]) -> str:
    """Testo di sessioni.txt: una riga `s=ip|porta|occupata|proto|nome|sessione` per sessione, poi `fatto=1`."""
    righe = ["s=%s|%d|%d|%d|%s|%s" % (b["ip"], b["port"], 1 if b["busy"] else 0, b["proto"], b["name"], b["session"])
             for b in trovate]
    return "\n".join(righe + ["fatto=1"]) + "\n"


def run_search(io_dir: str | None, attesa: float, porta: int, out=print) -> int:
    """Comando `cerca`: ascolta gli annunci per un attimo, stampa l'elenco e (con --io) lo scrive su file."""
    errore = ""
    try:
        trovate = discovery.search(max(0.1, min(attesa, 30.0)), porta)
    except OSError as e:
        trovate, errore = [], "non riesco ad ascoltare sulla porta %d: %s" % (porta, e)
    if io_dir:
        os.makedirs(io_dir, exist_ok=True)
        tmp = os.path.join(io_dir, "sessioni.tmp")
        testo = format_sessions(trovate)
        if errore:
            testo = "errore=%s\n" % errore.replace("\n", " ") + testo
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(testo)
        os.replace(tmp, os.path.join(io_dir, SESSIONS_FILE))
    if errore:
        out("Ricerca non riuscita: %s" % errore)
        return 1
    if not trovate:
        out("Nessuna sessione aperta trovata sulla rete locale.")
    for b in trovate:
        out("%s  —  di %s, indirizzo %s porta %d%s" % (b["session"] or "(senza nome)", b["name"], b["ip"], b["port"],
                                                    "  (occupata)" if b["busy"] else ""))
    return 0


async def _annuncia(session: Session, nome_sessione: str, porta: int, pausa: float = 1.0) -> None:
    """Host: ogni secondo dice alla rete locale che la sessione esiste (mai la password). PROTOCOL §3.3."""
    await session.started.wait()
    try:
        sock = discovery.open_sender(session.bind)
    except OSError as e:
        _log("Niente annunci sulla rete (%s): il collega dovrà scrivere l'indirizzo a mano." % e)
        return
    sid = secrets.token_hex(8)
    destinazioni = discovery.targets_for(session.bind)
    avvisato = False
    try:
        while True:
            dati = discovery.make_beacon(frames.PROTO, session.name, nome_sessione, session.port,
                                         session.has_peer(), sid)
            if discovery.send_beacon(sock, dati, destinazioni, porta) == 0 and not avvisato:
                avvisato = True
                _log("Gli annunci sulla rete non partono: il collega dovrà scrivere l'indirizzo a mano.")
            await asyncio.sleep(pausa)
    finally:
        sock.close()


def _to_log_file(io_dir: str, nome: str = "sidecar.log") -> None:
    """Senza terminale non c'è dove scrivere: tutto va in JBG_Collab/<nome> (accanto alla cartella io)."""
    os.makedirs(io_dir, exist_ok=True)
    percorso = os.path.join(os.path.dirname(os.path.abspath(io_dir)), nome)
    f = open(percorso, "w", encoding="utf-8", buffering=1)
    sys.stdout = f
    sys.stderr = f


async def _run(crea, da_reaper: bool = False, start_ppid: int = 0, fatto=None, annuncio=None) -> None:
    # La sessione si crea QUI, dentro il ciclo asyncio: con Python 3.9 gli oggetti asyncio creati
    # prima di asyncio.run() restano legati a un altro ciclo e il programma si rompe.
    session = crea()
    if fatto is not None:
        fatto(session)
    loop = asyncio.get_running_loop()
    guardia = None
    if da_reaper:
        guardia = asyncio.create_task(_watchdog(session, session.io_dir, start_ppid))
    voce = None
    if annuncio is not None:   # (nome della sessione, porta degli annunci): solo l'host
        voce = asyncio.create_task(_annuncia(session, annuncio[0], annuncio[1]))
    for sig in (signal.SIGINT, getattr(signal, "SIGTERM", None)):
        if sig is None:
            continue
        try:
            loop.add_signal_handler(sig, session.request_stop)   # Ctrl+C → chiusura pulita
        except (NotImplementedError, RuntimeError, ValueError):
            pass   # Windows: ci pensa KeyboardInterrupt (run() chiude comunque nel suo finally)
    try:
        await session.run()
    finally:
        for t in (guardia, voce):
            if t is not None:
                t.cancel()


# ---------------------------------------------------------------------------
# P7: presa del progetto e pulizia della cartella temporanea
# ---------------------------------------------------------------------------

PULIZIA_FILE = "pulizia.txt"


def run_prendi(args) -> int:
    """Comando `prendi`: copia del progetto dell'host → cartella temporanea. Stato in IO/presa.txt."""
    io_dir = args.io or default_io_dir()
    if args.da_reaper:
        _to_log_file(io_dir, "presa.log")
    avvio = read_start_file(args.avvio_file) if args.avvio_file else {}
    password = avvio.get("codice") or args.code or ""
    if not password:
        print("Manca la password della sessione: aggiungi --codice <password>.")
        presa.scrivi_presa(io_dir, stato="errore", errore="manca la password")
        return 2
    try:
        asyncio.run(presa.prendi(args.ip, args.port, args.name or default_name(), chiave(password),
                                 args.cartella, io_dir, log=_log))
    except (presa.PresaError, OSError) as e:
        _log("Presa non riuscita: %s" % e)
        presa.scrivi_presa(io_dir, stato="errore", errore=str(e))
        return 1
    except Exception as e:   # senza terminale un errore non visto sarebbe un mistero
        import traceback
        traceback.print_exc()
        presa.scrivi_presa(io_dir, stato="errore", errore="errore interno: %s" % e)
        return 1
    return 0


def run_pulisci(args, out=print) -> int:
    """Comando `pulisci`: cancella il progetto temporaneo solo se è sicuro. Esito in IO/pulizia.txt."""
    io_dir = args.io or default_io_dir()
    n, byte = temporaneo.misura(args.cartella) if os.path.isdir(args.cartella) else (0, 0)
    if args.prova:
        errore, mancano = temporaneo.controlla_pulizia(args.cartella, args.radice, args.audio)
        stato = "si_puo" if errore is None else "no"
    else:
        errore, mancano = temporaneo.pulisci(args.cartella, args.radice, args.audio)
        stato = "fatto" if errore is None else "no"
    campi = dict(stato=stato, errore=errore or "", mancano=mancano, file=n, mb="%.1f" % (byte / 1048576))
    os.makedirs(io_dir, exist_ok=True)
    tmp = os.path.join(io_dir, PULIZIA_FILE + ".tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("".join("%s=%s\n" % (k, str(v).replace("\n", " ")) for k, v in campi.items()))
    os.replace(tmp, os.path.join(io_dir, PULIZIA_FILE))
    if errore:
        out("Non cancello: %s." % errore)
        return 1
    out(("Si può cancellare: %d file, %.1f MB." if args.prova else "Cancellata: %d file, %.1f MB.")
        % (n, byte / 1048576))
    return 0


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.comando == "cerca":
        return run_search(args.io, args.attesa, args.porta_ricerca)
    if args.comando == "prendi":
        return run_prendi(args)
    if args.comando == "pulisci":
        return run_pulisci(args)
    io_dir = args.io or default_io_dir()
    name = args.name or default_name()
    da_reaper = bool(getattr(args, "da_reaper", False))
    info = {"stato": "avvio", "ruolo": args.comando, "pid": os.getpid()}

    def nuove_info(**campi) -> None:
        """La sessione cambia qualcosa da mostrare in REAPER (es. ``mancano``)."""
        info.update(campi)
        if da_reaper:
            write_info(io_dir, **info)
    if da_reaper:
        _to_log_file(io_dir)
        try:
            os.remove(os.path.join(io_dir, STOP_FILE))   # un vecchio ordine di chiusura non vale più
        except OSError:
            pass

    # Password e nome della sessione: dal file di avvio (REAPER) oppure dalla riga di comando.
    avvio = read_start_file(args.avvio_file) if args.avvio_file else {}
    password = avvio.get("codice") or args.code or ""
    annuncio = None

    if args.comando == "host":
        scelta = bool(password)            # False = nessuna password: codice a caso, da mostrare
        if not scelta:
            password = new_code()
        nome_sessione = (avvio.get("sessione") or args.sessione or "").strip() or "Sessione di %s" % name
        bind = args.bind or lan_ip()
        mostra = lan_ip() if bind in ("0.0.0.0", "") else bind
        # La password scelta dall'utente non si scrive da nessuna parte; il codice a caso sì (va detto al collega).
        info.update(ip=mostra, porta=args.port, codice="" if scelta else password,
                    password=1 if scelta else 0, sessione=nome_sessione)
        for riga in host_banner(mostra, args.port, args.media_port, password, scelta):
            print(riga, flush=True)
        if args.porta_ricerca > 0:
            annuncio = (nome_sessione, args.porta_ricerca)
        def crea() -> Session:
            return Session("host", name, chiave(password), io_dir, port=args.port, media_port=args.media_port,
                           bind=bind, log=_log, session_name=nome_sessione, on_info=nuove_info)
    else:
        if not password:
            print("Manca la password della sessione: aggiungi --codice <password>.")
            if da_reaper:
                write_info(io_dir, **dict(info, stato="errore", errore="manca la password"))
            return 2
        info.update(ip=args.ip, porta=args.port)
        if not args.yes and not da_reaper and not confirm_join(args.ip):
            print("Annullato: non è cambiato niente.")
            return 1
        # I miei file audio si offrono solo sulla scheda di rete che porta all'host.
        if args.temporaneo and not os.path.isfile(os.path.join(args.temporaneo, temporaneo.SEGNO)):
            print("La cartella %s non è un progetto temporaneo di JBG_Collab." % args.temporaneo)
            if da_reaper:
                write_info(io_dir, **dict(info, stato="errore", errore="cartella temporanea non valida"))
            return 2
        alt = (os.path.abspath(args.gluon),) if args.gluon else ()
        if args.temporaneo:
            info.update(temporaneo=os.path.abspath(args.temporaneo))
        def crea() -> Session:
            return Session("client", name, chiave(password), io_dir, host=args.ip, port=args.port,
                           media_port=args.media_port, bind=lan_ip(args.ip), log=_log,
                           temporaneo=args.temporaneo, alt_roots=alt, on_info=nuove_info)
        print("JBG_Collab: entro nella sessione di %s (porta %d). Per uscire: Ctrl+C." % (args.ip, args.port),
              flush=True)

    def fine(stato: str, errore: str = "") -> None:
        info.update(stato=stato, errore=errore)
        if da_reaper:
            write_info(io_dir, **info)

    sessioni: list[Session] = []
    fine("attivo")
    try:
        asyncio.run(_run(crea, da_reaper, os.getppid(), sessioni.append, annuncio))
    except KeyboardInterrupt:
        pass
    except OSError as e:
        print("Non riesco a partire: %s" % e)
        print("Se la porta è occupata, scegline un'altra con --port e --media-port.")
        fine("errore", "non riesco a partire: %s (forse c'è già una sessione aperta su questo computer)" % e)
        return 1
    except Exception as e:   # senza terminale un errore non visto sarebbe un mistero
        import traceback
        traceback.print_exc()
        fine("errore", "errore interno: %s" % e)
        return 1
    rifiuto = sessioni[0].reject_reason if sessioni else None
    if rifiuto:
        print("L'host ha rifiutato il collegamento: %s." % rifiuto)
        fine("errore", "l'host ha rifiutato il collegamento: %s" % rifiuto)
        return 1
    finita = sessioni[0].end_reason if sessioni else None
    if finita:
        print("%s." % finita)
        fine("errore", finita)
        return 0
    fine("chiuso")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
