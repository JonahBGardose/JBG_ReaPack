"""Percorsi dei file audio dentro i chunk di REAPER (PROTOCOL §4.1 e §4.2).

Un chunk di traccia contiene righe del tipo ``FILE "/percorso/suono.wav" 1``.
Quel percorso vale solo sul computer di chi invia. Questo modulo fa tre cose:

- ``to_net``:     toglie i percorsi e mette dei segnaposto ``@@JBG:<i>@@``,
                  più una lista ``media`` che descrive ogni file.
- ``local_path``: dice dove quel file deve stare sul computer di chi riceve
                  e se c'è già.
- ``to_local``:   rimette i percorsi veri al posto dei segnaposto.

Solo libreria standard. Funziona su macOS e Windows.
"""

from __future__ import annotations

import hashlib
import os
import re

# Cartella (dentro il progetto) dove finiscono i file che non hanno un posto migliore.
MEDIA_DIR = "JBG_Collab_Media"

# Riga di file: spazi iniziali, la parola FILE, almeno uno spazio, poi il resto.
# "FILEX ..." non combacia perché dopo FILE serve subito uno spazio.
_FILE_RE = re.compile(r"^([ \t]*)FILE[ \t]+(.*)$", re.DOTALL)
# Percorso senza virgolette: arriva fino al primo spazio.
_BARE_RE = re.compile(r"[^ \t]+")
# Il segnaposto usato nella forma di rete.
_PLACEHOLDER_RE = re.compile(r"^@@JBG:(\d+)@@$")
# Percorso Windows con lettera di disco: C:\... oppure C:/...
_DRIVE_ABS_RE = re.compile(r"^[A-Za-z]:[\\/]")
# Separatori di cartella di tutti e due i sistemi.
_ANY_SEP_RE = re.compile(r"[\\/]")

_QUOTES = "\"'`"


# ---------------------------------------------------------------------------
# Lettura delle righe
# ---------------------------------------------------------------------------

def _split_lines(chunk: str) -> list[tuple[str, str]]:
    """Divide il chunk in coppie (testo della riga, fine riga).

    Rimettendo insieme tutte le coppie si riottiene il chunk identico.
    Si divide solo su ``\\n`` (un eventuale ``\\r`` prima fa parte del fine riga).
    """
    pieces = chunk.split("\n")
    last = len(pieces) - 1
    lines = []
    for n, piece in enumerate(pieces):
        eol = "\n" if n < last else ""
        if piece.endswith("\r"):
            piece, eol = piece[:-1], "\r" + eol
        lines.append((piece, eol))
    return lines


def _parse_file_line(line: str) -> tuple[str, str, str] | None:
    """Se la riga è ``FILE <percorso>[ resto]`` ritorna (spazi iniziali, percorso, resto).

    Ritorna ``None`` se non è una riga di file, se il percorso è vuoto
    (``FILE ""``) o se le virgolette non si chiudono: in quei casi la riga
    va lasciata com'è.
    """
    m = _FILE_RE.match(line)
    if m is None:
        return None
    indent, tail = m.group(1), m.group(2)
    if not tail:
        return None
    quote = tail[0]
    if quote in _QUOTES:
        end = tail.find(quote, 1)
        if end < 0:
            return None
        path, rest = tail[1:end], tail[end + 1:]
    else:
        path = _BARE_RE.match(tail).group(0)
        rest = tail[len(path):]
    if not path:
        return None
    return indent, path, rest


# ---------------------------------------------------------------------------
# Aiuti sui percorsi
# ---------------------------------------------------------------------------

def _sha1(text: str) -> str:
    """SHA-1 esadecimale di un testo (UTF-8)."""
    return hashlib.sha1(text.encode("utf-8", "surrogatepass")).hexdigest()


def _rel_inside(full: str, project_dir: str) -> str | None:
    """Se ``full`` sta dentro ``project_dir`` ritorna il percorso relativo con ``/``.

    Altrimenti ``None``. Il confronto è fatto sui percorsi normalizzati e a
    cartelle intere: ``/a/proj2/x.wav`` NON è dentro ``/a/proj``.
    """
    a = os.path.abspath(full)          # abspath fa anche normpath
    b = os.path.abspath(project_dir)
    na, nb = os.path.normcase(a), os.path.normcase(b)
    prefix = nb if nb.endswith(os.sep) else nb + os.sep
    if not na.startswith(prefix) or na == prefix:
        return None
    try:
        rel = os.path.relpath(a, b)
    except ValueError:                 # Windows: dischi diversi
        return None
    if rel == os.curdir or rel == os.pardir or rel.startswith(os.pardir + os.sep):
        return None
    return rel.replace(os.sep, "/")


def _is_abs_elsewhere(path: str) -> bool:
    """Vero se il percorso è assoluto per un sistema operativo qualsiasi.

    Serve per riconoscere ``C:\\Lib\\boom.wav`` su macOS (o ``/Users/...`` su
    Windows): non sono percorsi relativi al progetto.
    """
    return path.startswith(("/", "\\")) or _DRIVE_ABS_RE.match(path) is not None


def _size_of(path: str | None) -> int:
    """Dimensione del file in byte, oppure -1 se non esiste."""
    if path is None:
        return -1
    try:
        if os.path.isfile(path):
            return os.path.getsize(path)
    except (OSError, ValueError):
        pass
    return -1


def _has_size(path: str, size: int) -> bool:
    """Vero se ``path`` è un file che esiste ed è grande esattamente ``size`` byte."""
    return size >= 0 and _size_of(path) == size


def _classify(path: str, project_dir: str, alt_roots: tuple = ()) -> tuple[str, str, str | None]:
    """Decide se un percorso è ``proj`` o ``ext``.

    Ritorna (kind, percorso per la rete, percorso su disco per misurare la
    dimensione oppure ``None`` se qui non può esistere).
    """
    if os.path.isabs(path):
        rel = _rel_inside(path, project_dir)
        if rel is not None:
            return "proj", rel, path
        # Non dentro il progetto: prova le radici alternative, nell'ordine.
        for radice in alt_roots:
            if not isinstance(radice, str) or not radice:
                continue
            rel_alt = _rel_inside(path, radice)
            if rel_alt is not None:
                return "proj", rel_alt, path
        return "ext", path, path
    if _is_abs_elsewhere(path):
        # Percorso assoluto di un altro sistema operativo: resta così com'è.
        return "ext", path, None
    # Percorso relativo: REAPER lo intende relativo alla cartella del progetto.
    full = os.path.normpath(os.path.join(os.path.abspath(project_dir), path))
    rel = _rel_inside(full, project_dir)
    if rel is not None:
        return "proj", rel, full
    # Relativo ma esce dal progetto (es. "../altro/x.wav"): è un file esterno.
    return "ext", full, full


def _file_name(path: str) -> str:
    """Ultimo pezzo del percorso, dividendo sia su ``/`` sia su ``\\``."""
    name = _ANY_SEP_RE.split(path)[-1]
    return name or "media"


def _proj_dest(path: str, project_dir: str) -> str:
    """Percorso assoluto di un file ``proj``. Solleva ``ValueError`` se esce dal progetto."""
    if _is_abs_elsewhere(path):
        raise ValueError(f"percorso di progetto assoluto, rifiutato: {path!r}")
    if ".." in _ANY_SEP_RE.split(path):
        raise ValueError(f"percorso di progetto con '..', rifiutato: {path!r}")
    parts = [p for p in path.split("/") if p not in ("", ".")]
    if not parts:
        raise ValueError(f"percorso di progetto vuoto: {path!r}")
    dest = os.path.normpath(os.path.join(project_dir, *parts))
    # Ultimo controllo, vale per ogni caso strano (es. "C:nome" su Windows).
    if _rel_inside(dest, project_dir) is None:
        raise ValueError(f"percorso fuori dal progetto, rifiutato: {path!r}")
    return dest


def _proj_found(rel: str, project_dir: str, size: int, alt_roots: tuple = ()) -> tuple[str, bool]:
    """Verifica se il file proj (percorso relativo ``rel``) ha la dimensione ``size``.

    Ritorna (percorso assoluto, True se la dimensione corrisponde).
    """
    normal = _proj_dest(rel, project_dir)  # può sollevare ValueError
    if size < 0:
        return normal, False
    if _has_size(normal, size):
        return normal, True
    for radice in alt_roots:
        if not isinstance(radice, str) or not radice:
            continue
        try:
            cand = _proj_dest(rel, radice)
        except ValueError:
            continue
        if _has_size(cand, size):
            return cand, True
    return normal, False


def _quote(path: str) -> str:
    """Mette il percorso fra le virgolette giuste per REAPER (§4.2)."""
    if '"' not in path:
        return '"' + path + '"'
    if "'" not in path:
        return "'" + path + "'"
    return "`" + path + "`"


# ---------------------------------------------------------------------------
# Funzioni del contratto
# ---------------------------------------------------------------------------

def to_net(chunk: str, project_dir: str, alt_roots: tuple = ()) -> tuple[str, list[dict]]:
    """Trasforma un chunk locale nella forma di rete (§4.1).

    Ogni riga ``FILE <percorso>[ resto]`` diventa ``FILE "@@JBG:<i>@@"[ resto]``.
    Ritorna (chunk di rete, lista ``media``). Lo stesso file usa lo stesso indice.
    Tutte le altre righe restano identiche, fine riga compresi.
    ``alt_roots``: altre cartelle che valgono come progetto (P7: la copia Gluon dello stesso progetto).
    """
    media: list[dict] = []
    index: dict[tuple[str, str], int] = {}
    out: list[str] = []
    for line, eol in _split_lines(chunk):
        parsed = _parse_file_line(line)
        if parsed is None:
            out.append(line + eol)
            continue
        indent, path, rest = parsed
        kind, net_path, disk_path = _classify(path, project_dir, alt_roots)
        key = (kind, net_path)
        i = index.get(key)
        if i is None:
            i = len(media)
            index[key] = i
            media.append({
                "kind": kind,
                "path": net_path,
                "size": _size_of(disk_path),
                "token": _sha1(kind + "\n" + net_path)[:16],
            })
        out.append(f'{indent}FILE "@@JBG:{i}@@"{rest}{eol}')
    return "".join(out), media


def local_path(ref: dict, project_dir: str, media_dir: str = MEDIA_DIR,
               alt_roots: tuple = ()) -> tuple[str, bool]:
    """Dove deve stare qui il file descritto da ``ref`` (§4.2).

    Ritorna (percorso assoluto, presente). "Presente" = il file esiste già
    con la stessa dimensione, quindi non va scaricato.

    - ``proj``: ``<progetto>/<path>``. Se il percorso prova a uscire dal
      progetto solleva ``ValueError``.
    - ``ext``: il percorso originale se lì c'è un file della stessa dimensione,
      altrimenti ``<progetto>/la cartella media_dir/<h8>_<nome file>``.
    - Se la destinazione esiste ma con dimensione diversa non la si tocca:
      si usa un altro nome dentro ``la cartella media_dir``.
    - ``size == -1`` (chi invia non ha il file): presente è sempre ``False``.
    - ``alt_roots`` (P7): per un ``proj`` che manca nel progetto si guarda anche
      ``<radice>/<path>`` in ogni radice; se lì c'è uguale si usa quello (niente download).
    """
    kind = ref["kind"]
    path = ref["path"]
    size = int(ref.get("size", -1))
    if not isinstance(path, str) or not path:
        raise ValueError(f"percorso non valido: {path!r}")
    proj = os.path.abspath(project_dir)
    name = _file_name(path)

    # Cartella media_dir: se non è una stringa valida, si usa MEDIA_DIR.
    if not isinstance(media_dir, str) or not media_dir:
        media_folder = os.path.join(proj, MEDIA_DIR)
    else:
        parti = [p for p in media_dir.replace("\\", "/").split("/") if p]
        if os.path.isabs(media_dir) or ".." in parti:
            media_folder = os.path.join(proj, MEDIA_DIR)
        else:
            media_folder = os.path.join(proj, *parti)

    if kind == "proj":
        normal, present = _proj_found(path, proj, size, alt_roots)
        if present:
            return normal, True
    elif kind == "ext":
        # Stesso file allo stesso percorso (es. libreria suoni uguale sui due computer).
        if os.path.isabs(path) and _has_size(path, size):
            return path, True
        normal = os.path.join(media_folder, _sha1(path)[:8] + "_" + name)
    else:
        raise ValueError(f"tipo di file sconosciuto: {kind!r}")

    if size < 0:
        return normal, False
    if _has_size(normal, size):
        return normal, True
    if not os.path.lexists(normal):
        return normal, False
    # C'è già qualcosa di diverso con quel nome: mai sovrascrivere.
    alt = os.path.join(media_folder, _sha1(kind + "\n" + path)[:8] + "_" + name)
    return alt, _has_size(alt, size)


def to_local(chunk_net: str, paths: list[str]) -> str:
    """Rimette i percorsi veri nel chunk di rete: il segnaposto ``i`` diventa ``paths[i]``.

    Usa ``"…"``; se il percorso contiene ``"`` usa ``'…'``; se contiene anche
    ``'`` usa `` `…` ``. Indice fuori dalla lista → ``ValueError``.
    """
    out: list[str] = []
    for line, eol in _split_lines(chunk_net):
        parsed = _parse_file_line(line)
        m = _PLACEHOLDER_RE.match(parsed[1]) if parsed is not None else None
        if m is None:
            out.append(line + eol)
            continue
        indent, _, rest = parsed
        i = int(m.group(1))
        if i >= len(paths):
            raise ValueError(f"segnaposto @@JBG:{i}@@ senza percorso (ne ho {len(paths)})")
        out.append(f"{indent}FILE {_quote(paths[i])}{rest}{eol}")
    return "".join(out)
