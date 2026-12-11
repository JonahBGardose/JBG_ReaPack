"""Trova da solo la copia Gluon dello stesso progetto (P7, strada A).

L'host dice al client in che repository e in che punto del workspace sta il suo ``.rpp``.
Il client cerca fra i suoi workspace Gluon (elenco ``plastic.workspaces``) quello dello stesso
repository con lo stesso ``.rpp``: i file audio che lì sono uguali si leggono da lì invece di scaricarli.

Solo lettura di file di testo di Gluon: nessun comando ``cm``, nessuna modifica al workspace.
Solo libreria standard. Funziona su macOS e Windows.
"""

from __future__ import annotations

import os

# Parti scritte da Tiel-Coder (compiti docs/compiti/C13a, C13b, C14a, C14b), riviste dall'orchestratore.


def workspaces_file() -> str:
    """Dove Gluon tiene l'elenco dei workspace di questo computer."""
    if os.name == "nt":
        base = os.environ.get("LOCALAPPDATA") or os.path.join(os.path.expanduser("~"), "AppData", "Local")
        return os.path.join(base, "plastic4", "plastic.workspaces")
    # macOS e Linux
    return os.path.join(os.path.expanduser("~"), ".plastic4", "plastic.workspaces")


def parse_workspaces(text: str) -> list[tuple[str, str]]:
    """Legge il contenuto del file plastic.workspaces di Gluon/Unity VCS.

    Ritorna la lista di (nome, percorso) dei workspace, nell'ordine del file.
    """
    # Si rimuove un eventuale BOM UTF-8 all'inizio del testo.
    if text.startswith("﻿"):
        text = text[1:]
    risultati = []
    for riga in text.split("\n"):
        # Si tolgono "\r" e gli spazi a fine riga.
        riga = riga.rstrip(" \r")
        # Si saltano le righe vuote o che iniziano con "//" (dopo eventuali spazi).
        if not riga.strip() or riga.lstrip().startswith("//"):
            continue
        # Campi separati da TAB: 0 = id, 1 = nome, 2 = percorso; quelli in più si ignorano.
        campi = riga.split("\t")
        if len(campi) < 3:
            continue
        nome = campi[1].strip()
        percorso = campi[2].strip()
        if not nome or not percorso:
            continue
        risultati.append((nome, percorso))
    return risultati


def repo_from_selector(text: str) -> str | None:
    """Legge il testo del file .plastic/plastic.selector e torna il nome del repository (senza server)."""
    if text.startswith("﻿"):
        text = text[1:]
    for riga in text.splitlines():
        riga = riga.lstrip()
        # Deve iniziare con "repository" seguito da almeno uno spazio
        if not riga.startswith("repository"):
            continue
        if len(riga) <= len("repository") or not riga[len("repository")].isspace():
            continue
        # Conta solo la prima riga "repository": il valore è fra le prime due virgolette doppie
        prima = riga.find('"')
        seconda = riga.find('"', prima + 1) if prima >= 0 else -1
        if seconda < 0:
            return None
        valore = riga[prima + 1:seconda]
        # La parte prima dell'ULTIMA "@" (dopo c'è il server)
        if "@" in valore:
            valore = valore.rsplit("@", 1)[0]
        valore = valore.strip()
        return valore or None
    return None


def workspace_info(rpp: str) -> tuple[str, str, str] | None:
    """Trova il workspace Gluon che contiene il file .rpp.

    Parte dalla cartella del file e sale verso la radice del disco.
    Ritorna (radice, repository, percorso_relativo) oppure None.
    """
    cartella = os.path.dirname(os.path.abspath(rpp))

    # Sale verso la radice del disco cercando una sottocartella ".plastic".
    while True:
        if os.path.isdir(os.path.join(cartella, ".plastic")):
            # Radice del workspace trovata: legge il file selector.
            try:
                with open(
                    os.path.join(cartella, ".plastic", "plastic.selector"),
                    encoding="utf-8",
                    errors="replace",
                ) as file:
                    testo = file.read()
            except OSError:
                return None

            # Ricava il nome del repository dal contenuto del selector.
            repo = repo_from_selector(testo)
            if repo is None:
                return None

            # Percorso del .rpp relativo alla radice, con "/" come separatore.
            rel = os.path.relpath(os.path.abspath(rpp), cartella).replace(os.sep, "/")
            return (cartella, repo, rel)

        # Se siamo alla radice del disco, non c'è più nulla da cercare.
        if os.path.dirname(cartella) == cartella:
            return None

        cartella = os.path.dirname(cartella)


def find_project_copy(repo: str, rel: str, workspaces_file: str) -> str | None:
    """Cerca una copia dello stesso progetto in un workspace Gluon.

    Ritorna la cartella che contiene il .rpp del candidato vincente, o None.
    """
    # Validazione input: repo e rel devono essere stringhe non vuote
    if not isinstance(repo, str) or not repo:
        return None
    if not isinstance(rel, str) or not rel:
        return None

    # rel deve essere relativo e sicuro
    if os.path.isabs(rel):
        return None
    if rel.startswith("/") or rel.startswith("\\"):
        return None
    if ":" in rel:
        return None

    # Dividi rel su "/" e "\\" raccogliendo le parti utili
    parts: list[str] = []
    for piece in rel.split("/"):
        for sub in piece.split("\\"):
            if sub == "" or sub == ".":
                continue
            parts.append(sub)

    # Se una parte è ".." il percorso non è sicuro
    if any(part == ".." for part in parts):
        return None

    # Leggi il file dei workspace
    try:
        with open(workspaces_file, "r", encoding="utf-8", errors="replace") as handle:
            text = handle.read()
    except OSError:
        return None

    workspaces = parse_workspaces(text)

    # Scansiona i workspace cercando un candidato
    best_file: str | None = None
    best_mtime: float | None = None

    for _nome, path in workspaces:
        selector_path = os.path.join(path, ".plastic", "plastic.selector")
        try:
            with open(selector_path, "r", encoding="utf-8", errors="replace") as handle:
                selector_text = handle.read()
        except OSError:
            continue

        if repo_from_selector(selector_text) != repo:
            continue

        candidate_file = os.path.join(path, *parts)
        if not os.path.isfile(candidate_file):
            continue

        try:
            mtime = os.path.getmtime(candidate_file)
        except OSError:
            continue

        # Vince il getmtime più grande; a parità resta il primo trovato
        if best_mtime is None or mtime > best_mtime:
            best_mtime = mtime
            best_file = candidate_file

    if best_file is None:
        return None

    return os.path.dirname(os.path.abspath(best_file))
