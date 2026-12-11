"""Presa del progetto (P7 §3.2, primo tempo): il client riceve la copia viva del progetto dell'host.

Si collega all'host con ``hello mode="project"``, riceve la copia in forma di rete, trova da
sola la copia Gluon dello stesso progetto (per non riscaricare i file uguali), scarica il resto
nella cartella temporanea e scrive il ``.rpp`` temporaneo. Lo stato va in ``IO/presa.txt``.

Solo libreria standard. Funziona su macOS e Windows.
"""

from __future__ import annotations

import asyncio
import os
import time

from . import frames, gluonpath, mediahttp, mediaref, progetto, temporaneo
from .session import _media_valida, _nome_file, cartella_utente

PRESA_FILE = "presa.txt"


class PresaError(Exception):
    """La presa non è riuscita (il testo va all'utente)."""


def scrivi_presa(io_dir: str, **campi) -> None:
    """Scrive presa.txt (righe chiave=valore) in modo che non si legga mai a metà."""
    os.makedirs(io_dir, exist_ok=True)
    righe = ["%s=%s" % (k, str(v).replace("\n", " ").replace("\r", " ")) for k, v in campi.items()]
    tmp = os.path.join(io_dir, PRESA_FILE + ".tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("\n".join(righe) + "\n")
    os.replace(tmp, os.path.join(io_dir, PRESA_FILE))


def _risposta_valida(msg: dict) -> dict:
    """Controlla la risposta ``project`` dell'host (P7 §7.2)."""
    for campo in ("host", "session", "rpp_name", "rpp"):
        if not isinstance(msg.get(campo), str):
            raise PresaError("risposta dell'host non valida (campo '%s')" % campo)
    if not msg["host"]:
        raise PresaError("risposta dell'host non valida (manca il nome)")
    porta = msg.get("media_port")
    if not isinstance(porta, int) or isinstance(porta, bool):
        raise PresaError("risposta dell'host non valida (porta dei file audio)")
    try:
        _media_valida(msg.get("media"))
    except ValueError as err:
        raise PresaError("risposta dell'host non valida (%s)" % err) from None
    if not (msg.get("audio") is None or isinstance(msg["audio"], str)):
        raise PresaError("risposta dell'host non valida (campo 'audio')")
    g = msg.get("gluon")
    if g is not None and not (isinstance(g, dict) and isinstance(g.get("repo"), str)
                              and isinstance(g.get("rel"), str)):
        raise PresaError("risposta dell'host non valida (campo 'gluon')")
    return msg


def nome_copia(rpp_name: str, sessione: str, chi: str) -> str:
    """Nome della copia di lavoro del client: "WC " + nome del progetto originale dell'host
    (WC = WorkingCopy). Senza nome del progetto: il nome della sessione."""
    base = os.path.splitext(os.path.basename(str(rpp_name or "").replace("\\", "/")))[0].strip()
    if not base:
        base = str(sessione or "").strip() or "Sessione di %s" % chi
    return "WC " + base


async def chiedi_copia(host: str, port: int, name: str, code: str, timeout: float = 60.0) -> dict:
    """Si collega all'host e chiede la copia del progetto. → risposta ``project`` controllata."""
    try:
        reader, writer = await asyncio.wait_for(asyncio.open_connection(host, port), 5.0)
    except (OSError, asyncio.TimeoutError) as err:
        raise PresaError("non riesco a collegarmi a %s porta %d (%s)" % (host, port, err or "tempo scaduto")) from None
    try:
        await frames.write_frame(writer, {"type": "hello", "proto": frames.PROTO, "name": name, "code": code,
                                          "media_port": 0, "mode": "project"})
        msg = await asyncio.wait_for(frames.read_frame(reader), timeout)
    except asyncio.TimeoutError:
        raise PresaError("l'host non ha mandato il progetto in tempo") from None
    except (frames.FrameError, ConnectionError, OSError) as err:
        raise PresaError("collegamento con l'host interrotto (%s)" % err) from None
    finally:
        writer.close()
    if msg is None:
        raise PresaError("l'host ha chiuso il collegamento senza mandare il progetto")
    if msg.get("type") == "reject":
        raise PresaError("l'host ha rifiutato: %s" % (msg.get("reason") or "?"))
    if msg.get("type") != "project":
        raise PresaError("risposta dell'host non valida")
    return _risposta_valida(msg)


async def prendi(host: str, port: int, name: str, code: str, radice: str, io_dir: str, log=print,
                 workspaces: str | None = None, paralleli: int = 4, tentativi: int = 3,
                 download_timeout: float = 30.0) -> dict:
    """Presa completa. → campi scritti in presa.txt (``rpp``, ``cartella``, ``gluon``, ``mancanti``).

    ``workspaces``: file plastic.workspaces da usare (None = quello di Gluon di questo computer).
    """
    if not os.path.isdir(radice):
        raise PresaError("la cartella dei progetti temporanei non esiste: %s" % radice)
    if temporaneo.dentro_gluon(radice):
        raise PresaError("la cartella dei progetti temporanei è dentro un workspace Gluon: scegline un'altra")
    scrivi_presa(io_dir, stato="lavoro", fatti=0, totale=0)
    log("Chiedo il progetto a %s..." % host)
    msg = await chiedi_copia(host, port, name, code)
    chi = msg["host"]

    gluon = ""
    if msg.get("gluon"):
        trovata = await asyncio.to_thread(gluonpath.find_project_copy, msg["gluon"]["repo"], msg["gluon"]["rel"],
                                          workspaces or gluonpath.workspaces_file())
        if trovata:
            gluon = trovata
            log("Copia Gluon dello stesso progetto trovata: %s (i file uguali si usano da lì)." % gluon)
        else:
            log("Nessuna copia Gluon dello stesso progetto su questo computer: scarico tutto.")
    alt = (gluon,) if gluon else ()

    nome = nome_copia(msg["rpp_name"], msg["session"], chi)
    cartella = temporaneo.crea_cartella(radice, nome, time.time())
    log("Cartella temporanea: %s" % cartella)
    media_dir = cartella_utente(progetto.audio_relativa(msg["audio"]), chi) or mediaref.MEDIA_DIR

    refs = msg["media"]
    percorsi: list[str] = [""] * len(refs)
    da_scaricare: list[int] = []
    mancanti: list[str] = []
    for i, ref in enumerate(refs):
        try:
            percorsi[i], presente = mediaref.local_path(ref, cartella, media_dir, alt)
        except (ValueError, KeyError, TypeError) as err:
            log("File audio rifiutato (%s)." % err)
            percorsi[i] = os.path.join(cartella, mediaref.MEDIA_DIR, "non_valido_" + _nome_file(str(ref.get("path"))))
            mancanti.append(_nome_file(str(ref.get("path"))))
            continue
        if not presente:
            if ref["size"] < 0:
                mancanti.append(_nome_file(ref["path"]))
            else:
                da_scaricare.append(i)
    totale = len(da_scaricare)
    fatti = 0
    scrivi_presa(io_dir, stato="lavoro", fatti=0, totale=totale)
    log("%d file audio da scaricare (%d già presenti)." % (totale, len(refs) - totale - len(mancanti)))

    semaforo = asyncio.Semaphore(max(1, paralleli))
    stessi: dict[str, asyncio.Lock] = {}

    async def scarica(i: int) -> None:
        nonlocal fatti
        ref, dest = refs[i], percorsi[i]
        async with semaforo, stessi.setdefault(dest, asyncio.Lock()):
            ok = os.path.isfile(dest) and os.path.getsize(dest) == ref["size"]
            for prova in range(1, tentativi + 1):
                if ok:
                    break
                try:
                    await asyncio.to_thread(mediahttp.download, host, msg["media_port"], ref["token"], code,
                                            dest, ref["size"], download_timeout)
                    ok = True
                except mediahttp.MediaError as err:
                    log("Scarico di '%s' fallito (tentativo %d di %d): %s" % (_nome_file(dest), prova, tentativi, err))
            if not ok:
                mancanti.append(_nome_file(ref["path"]))
            fatti += 1
            scrivi_presa(io_dir, stato="lavoro", fatti=fatti, totale=totale)

    await asyncio.gather(*(scarica(i) for i in da_scaricare))

    testo = progetto.per_client(msg["rpp"], percorsi, msg["audio"])
    rpp = os.path.join(cartella, temporaneo._nome_pulito(nome) + ".rpp")
    tmp = rpp + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="") as f:
        f.write(testo)
    os.replace(tmp, rpp)
    if mancanti:
        log("ATTENZIONE: %d file audio non arrivati (%s): in REAPER risulteranno offline."
            % (len(mancanti), ", ".join(mancanti[:3])))
    log("Progetto pronto: %s" % rpp)
    campi = dict(stato="fatto", fatti=fatti, totale=totale, rpp=rpp, cartella=cartella, gluon=gluon,
                 radice=os.path.abspath(radice), mancanti=len(mancanti), errore="")
    scrivi_presa(io_dir, **campi)
    return campi
