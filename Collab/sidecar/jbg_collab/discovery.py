"""Ricerca delle sessioni aperte sulla rete locale (PROTOCOL §3.3).

Chi ha aperto una sessione manda ogni secondo un piccolo pacchetto UDP in broadcast ("annuncio");
chi cerca ascolta per un attimo e raccoglie gli annunci. Nell'annuncio non c'è mai la password.
Il broadcast non esce dalla rete locale.
"""

from __future__ import annotations

import json
import socket
import time

PORTA_RICERCA = 47802
MAGIC = "JBG_Collab"
MAX_TESTO = 60


def _pulisci(testo: str) -> str:
    """Sostituisce con spazio i caratteri sotto 32 e il '|', poi taglia."""
    out = []
    for c in testo:
        if ord(c) < 32 or c == "|":
            out.append(" ")
        else:
            out.append(c)
    return "".join(out).strip()[:MAX_TESTO]


def make_beacon(proto: int, name: str, session: str, port: int, busy: bool, sid: str) -> bytes:
    """Costruisce l'annuncio UDP senza mai includere la password."""
    d = {
        "magic": MAGIC,
        "proto": proto,
        "name": _pulisci(name),
        "session": _pulisci(session),
        "port": port,
        "busy": bool(busy),
        "id": sid,
    }
    return json.dumps(d, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def parse_beacon(data: bytes) -> dict | None:
    """Valida un annuncio e ritorna un dict pulito, oppure None."""
    try:
        obj = json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return None
    if not isinstance(obj, dict):
        return None
    if obj.get("magic") != MAGIC:
        return None
    proto = obj.get("proto")
    if not isinstance(proto, int) or isinstance(proto, bool):
        return None
    port = obj.get("port")
    if not isinstance(port, int) or isinstance(port, bool) or port < 1 or port > 65535:
        return None
    name = obj.get("name")
    session = obj.get("session")
    sid = obj.get("id")
    if not isinstance(name, str) or not isinstance(session, str) or not isinstance(sid, str):
        return None
    if not sid or len(sid) > 64:
        return None
    busy = obj.get("busy")
    if not isinstance(busy, bool):
        return None
    return {
        "proto": proto,
        "name": _pulisci(name),
        "session": _pulisci(session),
        "port": port,
        "busy": busy,
        "id": sid,
    }


def targets_for(bind: str) -> list[str]:
    """Ritorna gli indirizzi a cui mandare l'annuncio.

    Sempre il broadcast generale; in più quello della sottorete (x.y.z.255: vale per le reti di casa e
    d'ufficio più comuni), perché su alcuni computer con più schede di rete il primo non parte.
    Chi cerca toglie i doppioni.
    """
    if bind.startswith("127."):
        return ["127.0.0.1"]
    destinazioni = ["255.255.255.255"]
    parti = bind.split(".")
    if len(parti) == 4 and all(p.isdigit() for p in parti) and bind != "0.0.0.0":
        destinazioni.append(".".join(parti[:3] + ["255"]))
    return destinazioni


def open_sender(bind: str) -> socket.socket:
    """Crea un socket UDP pronto a inviare annunci in broadcast."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        if bind and bind != "0.0.0.0":
            sock.bind((bind, 0))
        sock.setblocking(False)
    except Exception:
        sock.close()
        raise
    return sock


def send_beacon(sock: socket.socket, data: bytes, targets: list[str], port: int = PORTA_RICERCA) -> int:
    """Invia l'annuncio a ogni destinazione; ritorna il numero di invii riusciti."""
    riusciti = 0
    for addr in targets:
        try:
            sock.sendto(data, (addr, port))
            riusciti += 1
        except OSError:
            pass
    return riusciti


def open_listener(port: int = PORTA_RICERCA, bind: str = "") -> socket.socket:
    """Crea un socket UDP in ascolto; fallisce se il bind non è possibile."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        if hasattr(socket, "SO_REUSEPORT"):   # su Windows non esiste
            try:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
            except OSError:
                pass
        sock.bind((bind, port))
    except Exception:
        sock.close()
        raise
    return sock


def search(wait: float = 1.5, port: int = PORTA_RICERCA, bind: str = "", sock: socket.socket | None = None) -> list[dict]:
    """Ascolta per `wait` secondi e raccoglie gli annunci ricevuti."""
    chiudi = sock is None
    if sock is None:
        sock = open_listener(port, bind)
    try:
        fine = time.monotonic() + wait
        risultati = {}
        while True:
            resto = fine - time.monotonic()
            if resto <= 0:
                break
            sock.settimeout(resto)
            try:
                data, addr = sock.recvfrom(4096)
            except socket.timeout:
                break
            except OSError:
                continue
            b = parse_beacon(data)
            if b is None:
                continue
            b["ip"] = addr[0]
            risultati[b["id"]] = b
        return sorted(risultati.values(), key=lambda x: (x["session"].lower(), x["ip"]))
    finally:
        if chiudi:
            sock.close()
