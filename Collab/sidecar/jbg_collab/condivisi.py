"""Cartella "Shared Audio Files" (P22): file audio usati da più utenti.

Un file che sta nella cartella audio di un altro utente e che uso in una mia traccia viene copiato qui;
se qualcuno lo modifica (per esempio con RX) la versione nuova arriva al collega.
Tutti i percorsi "relativi" usano "/" come separatore su ogni sistema.
Pezzi scritti da Tiel-Coder (compiti C20a, C20b, C20c), montati dall'orchestratore.
"""

from __future__ import annotations

import hashlib
import os
import shutil

CARTELLA = "Shared Audio Files"
SALTA = (".reapeaks", ".tmp", ".part", ".jbgnew")


def _parti(rel: str) -> list[str] | None:
    """Divide rel su "/" e "\\"; toglie parti vuote e ".".
    Ritorna None se rel non è una stringa, è assoluto, o contiene ".."."""
    if not isinstance(rel, str):
        return None
    if os.path.isabs(rel) or rel.startswith("/") or rel.startswith("\\") or ":" in rel:
        return None
    parti = [p for p in rel.replace("\\", "/").split("/") if p and p != "."]
    if ".." in parti:
        return None
    return parti


def cartella_condivisa(base: str | None) -> str | None:
    """Cartella condivisa relativa al progetto.
    base = cartella di registrazione relativa al progetto ('' = il progetto stesso)."""
    if base is None:
        return None
    parti = _parti(base)
    if parti is None:
        return None
    return "/".join(parti + [CARTELLA])


def cartella_altrui(rel: str, base: str | None, mia: str) -> bool:
    """Vero se rel è dentro la cartella audio di un ALTRO utente.
    _parti(rel) deve essere: parti di base + [X] + almeno un'altra parte,
    con X che finisce con ' Audio Files' e X != mia e X != CARTELLA."""
    if base is None:
        return False
    base_parts = _parti(base)
    if base_parts is None:
        return False
    rel_parts = _parti(rel)
    if rel_parts is None:
        return False
    # servono almeno X + un'altra parte dopo base_parts
    if len(rel_parts) < len(base_parts) + 2:
        return False
    if rel_parts[:len(base_parts)] != base_parts:
        return False
    x = rel_parts[len(base_parts)]
    if not x.endswith(" Audio Files"):
        return False
    if x == mia or x == CARTELLA:
        return False
    return True


def in_condivisa(rel: str, base: str | None) -> bool:
    """Vero se rel è dentro cartella_condivisa(base):
    le parti di rel iniziano con quelle della cartella condivisa e ce n'è almeno una in più."""
    condivisa = cartella_condivisa(base)
    if condivisa is None:
        return False
    condivisa_parts = _parti(condivisa)
    if condivisa_parts is None:
        return False
    rel_parts = _parti(rel)
    if rel_parts is None:
        return False
    if len(rel_parts) < len(condivisa_parts) + 1:
        return False
    if rel_parts[:len(condivisa_parts)] != condivisa_parts:
        return False
    return True


def destinazione(cartella: str, nome: str, size: int) -> tuple[str, bool]:
    radice, estensione = os.path.splitext(nome)
    # provo i nomi da 1 a 999: il primo è il nome originale, gli altri "radice (n)estensione"
    for n in range(1, 1000):
        nome_c = nome if n == 1 else f"{radice} ({n}){estensione}"
        candidato = os.path.join(cartella, nome_c)
        if os.path.isfile(candidato):
            # se il file esiste già con la stessa dimensione, è una copia valida
            if os.path.getsize(candidato) == size:
                return (candidato, True)
        elif not os.path.exists(candidato):
            # se non esiste, è un nome libero dove copiare
            return (candidato, False)
    # oltre il 999 non ci sono più candidati disponibili
    raise ValueError("nessun nome libero trovato per il file")


def sha1_file(percorso: str) -> str:
    # calcolo lo SHA-1 leggendo il file a pezzi di 1 MB
    sha1 = hashlib.sha1()
    with open(percorso, "rb") as f:
        for pezzo in iter(lambda: f.read(1024 * 1024), b""):
            sha1.update(pezzo)
    return sha1.hexdigest()


def scansiona(cartella: str) -> dict[str, tuple[int, int]]:
    """Scansiona cartella e le sue sottocartelle.

    Restituisce {percorso_relativo_con_slash: (dimensione, st_mtime_ns)}.
    """
    # Se non è una cartella oppure è un collegamento simbolico, restituisce {}.
    if os.path.islink(cartella) or not os.path.isdir(cartella):
        return {}

    risultato = {}
    for root, dirs, files in os.walk(cartella, followlinks=False):
        # Togli dalle sottocartelle da visitare collegamenti simbolici e nomi che iniziano con ".".
        dirs[:] = [
            d for d in dirs
            if not os.path.islink(os.path.join(root, d)) and not d.startswith(".")
        ]
        for nome in files:
            # Salta collegamenti simbolici, nomi che iniziano con "." e estensioni in SALTA.
            if nome.startswith("."):
                continue
            if os.path.islink(os.path.join(root, nome)):
                continue
            if nome.lower().endswith(SALTA):
                continue
            percorso_completo = os.path.join(root, nome)
            try:
                info = os.stat(percorso_completo)
            except OSError:
                continue
            # Percorso relativo a cartella, con "/" come separatore.
            rel = os.path.relpath(percorso_completo, cartella).replace(os.sep, "/")
            risultato[rel] = (info.st_size, info.st_mtime_ns)
    return risultato


def copia(da: str, a: str) -> None:
    """Copia da in a in modo atomico: scrive in a + ".part" poi fa os.replace."""
    # Crea la cartella di a se necessaria.
    dir_a = os.path.dirname(a)
    if dir_a:
        os.makedirs(dir_a, exist_ok=True)

    temp = a + ".part"
    try:
        shutil.copyfile(da, temp)
        os.replace(temp, a)
    except Exception:
        # Se la copia fallisce, cancella il ".part" (ignorando errori) e rilancia.
        try:
            os.remove(temp)
        except OSError:
            pass
        raise
