"""Il progetto temporaneo del client (P7).

Il client non lavora sulla sua copia Gluon: lavora in una cartella usa e getta, dentro una
"radice" scelta da lui. Questo modulo:

- crea la cartella con il file segno ``JBG_Collab_temporaneo.txt``;
- elenca i file audio del client (quelli che devono arrivare all'host);
- legge e scrive ``consegna.txt`` (i file che l'host ha confermato);
- cancella la cartella, ma solo se è sicuro farlo;
- elenca le cartelle rimaste da sessioni vecchie.

Solo libreria standard. Funziona su macOS e Windows.
"""

from __future__ import annotations

import os
import re
import shutil
import sys
import time

# Parti scritte da Tiel-Coder (compiti docs/compiti/C17a1, C17a2, C17b), riviste dall'orchestratore.
# Il resto (consegna, pulizia, avanzi) è dell'orchestratore.

SEGNO = "JBG_Collab_temporaneo.txt"
CONSEGNA = "JBG_Collab_consegna.txt"


def _nome_pulito(nome: str) -> str:
    """Nome adatto a una cartella (macOS e Windows). Stessa regola di audiodir.lua e session.py."""
    pulito = re.sub(r'[<>:"/\\|?*\x00-\x1f]', "_", nome or "").strip(" .")
    return pulito or "sessione"


def _dentro(percorso: str, radice: str) -> bool:
    """Vero se ``percorso`` sta DENTRO ``radice`` (non è la radice stessa), a cartelle intere.

    Si usano i percorsi veri (``realpath``): un collegamento simbolico non può portare fuori.
    """
    p = os.path.normcase(os.path.realpath(percorso))
    r = os.path.normcase(os.path.realpath(radice))
    r = r if r.endswith(os.sep) else r + os.sep
    return p.startswith(r) and p != r.rstrip(os.sep)


def testo_segno(sessione: str, quando: float) -> str:
    # Prima riga: messaggio di avvertenza standard.
    riga1 = "JBG_Collab: progetto temporaneo. Si può cancellare solo dopo che i file sono arrivati all'host.\n"
    # Seconda riga: sessione con ritorni a capo e ritorni carro sostituiti da uno spazio.
    sessione_pulita = sessione.replace("\r", " ").replace("\n", " ")
    riga2 = "sessione=" + sessione_pulita + "\n"
    # Terza riga: data e ora di creazione formattate.
    riga3 = "creata=" + time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(quando)) + "\n"
    return riga1 + riga2 + riga3


def crea_cartella(radice: str, sessione: str, quando: float) -> str:
    # 1. Verifica che la cartella dei progetti esista.
    if not os.path.isdir(radice):
        raise FileNotFoundError("la cartella dei progetti temporanei non esiste: " + radice)

    # 2. Costruisce il nome di base con sessione e data/ora.
    base = _nome_pulito(sessione) + " " + time.strftime("%Y-%m-%d %H.%M", time.localtime(quando))

    # 3. Cerca il primo nome libero, creando la cartella e il file segno.
    for n in range(1, 100):
        nome = base if n == 1 else base + " (" + str(n) + ")"
        p = os.path.join(os.path.abspath(radice), nome)
        if os.path.lexists(p):
            continue  # il nome è già occupato, prova quello successivo
        try:
            os.mkdir(p)
        except FileExistsError:
            continue  # creato da un altro processo tra il controllo e la creazione
        with open(os.path.join(p, SEGNO), "w", encoding="utf-8", newline="\n") as f:
            f.write(testo_segno(sessione, quando))
        return p

    # 4. Nessun nome libero trovato tra 1 e 99.
    raise FileExistsError("troppe cartelle con lo stesso nome in " + radice)


def file_audio(progetto: str, rel_audio: str) -> list[tuple[str, int]]:
    # Se rel_audio è vuoto, assoluto o contiene "..", ritorna lista vuota
    if not rel_audio:
        return []
    if (os.path.isabs(rel_audio) or rel_audio.startswith("/")
            or rel_audio.startswith("\\") or ":" in rel_audio):
        return []
    parti = rel_audio.split("/")
    if ".." in parti:
        return []

    # Cartella base del progetto e cartella audio richiesta
    base = os.path.abspath(progetto)
    parti_filtrate = [p for p in parti if p and p != "."]
    cartella = os.path.join(base, *parti_filtrate)

    # Verifica che cartella sia una cartella reale (non un collegamento)
    if not os.path.isdir(cartella) or os.path.islink(cartella):
        return []

    risultati = []
    for root, dirs, files in os.walk(cartella, followlinks=False):
        # Elimina le sottocartelle che sono collegamenti o iniziano con "."
        dirs[:] = [d for d in dirs
                   if not os.path.islink(os.path.join(root, d)) and not d.startswith(".")]
        for nome in files:
            if nome.startswith("."):
                continue
            percorso = os.path.join(root, nome)
            if os.path.islink(percorso):
                continue
            if nome.lower().endswith((".reapeaks", ".tmp", ".part")):
                continue
            try:
                dimensione = os.path.getsize(percorso)
            except OSError:
                continue
            rel = os.path.relpath(percorso, base).replace(os.sep, "/")
            risultati.append((rel, dimensione))

    risultati.sort()
    return risultati


# ---------------------------------------------------------------------------
# Consegna: dentro la cartella temporanea, file JBG_Collab_consegna.txt
#   audio=<cartella audio del client, relativa con />
#   ok=<percorso relativo>|<dimensione>      (una riga per file confermato dall'host)
# Sta nella cartella stessa: così una cartella rimasta da una sessione vecchia si può ancora controllare.
# ---------------------------------------------------------------------------

def leggi_consegna(testo: str) -> tuple[str | None, dict[str, int]]:
    """Testo della consegna → (cartella audio o None, {percorso relativo: dimensione confermata})."""
    audio = None
    ok: dict[str, int] = {}
    for riga in testo.splitlines():
        if riga.startswith("audio="):
            audio = riga[len("audio="):]
        elif riga.startswith("ok="):
            rel, sep, dim = riga[3:].rpartition("|")
            if sep and rel:
                try:
                    ok[rel] = int(dim)
                except ValueError:
                    pass
    return audio, ok


def leggi_consegna_file(cartella: str) -> tuple[str | None, dict[str, int]]:
    """Legge la consegna della cartella temporanea (file mancante = niente confermato)."""
    p = os.path.join(cartella, CONSEGNA)
    if os.path.islink(p):
        return None, {}
    try:
        with open(p, encoding="utf-8", errors="replace") as f:
            return leggi_consegna(f.read())
    except OSError:
        return None, {}


def scrivi_consegna(cartella: str, rel_audio: str, confermati: dict[str, int]) -> None:
    """Scrive la consegna nella cartella temporanea, in modo che non si legga mai a metà."""
    righe = ["audio=" + rel_audio.replace("\n", " ")]
    righe += ["ok=%s|%d" % (rel.replace("\n", " "), dim) for rel, dim in sorted(confermati.items())]
    tmp = os.path.join(cartella, CONSEGNA + ".tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("\n".join(righe) + "\n")
    os.replace(tmp, os.path.join(cartella, CONSEGNA))


def mancanti(progetto: str, rel_audio: str, confermati: dict[str, int]) -> list[str]:
    """File della cartella audio del client che l'host non ha confermato (o confermato con un'altra dimensione)."""
    return [rel for rel, dim in file_audio(progetto, rel_audio) if confermati.get(rel) != dim]


def misura(cartella: str) -> tuple[int, int]:
    """(numero di file, byte totali) nella cartella, senza seguire collegamenti. Per la domanda all'utente."""
    n = tot = 0
    for su, cartelle, nomi in os.walk(cartella, followlinks=False):
        cartelle[:] = [c for c in cartelle if not os.path.islink(os.path.join(su, c))]
        for nome in nomi:
            p = os.path.join(su, nome)
            try:
                if not os.path.islink(p):
                    tot += os.path.getsize(p)
                    n += 1
            except OSError:
                pass
    return n, tot


# ---------------------------------------------------------------------------
# Pulizia
# ---------------------------------------------------------------------------

def controlla_pulizia(cartella: str, radice: str, rel_audio: str | None = None) -> tuple[str | None, int]:
    """Si può cancellare ``cartella``? → (motivo per NON farlo oppure None, file mancanti).

    Regole (P7 §3.6): la cartella è vera (non un collegamento), sta dentro la radice scelta,
    ha il file segno, e ogni file della cartella audio del client è confermato dall'host con la
    stessa dimensione. La cartella audio viene dalla consegna; ``rel_audio`` serve solo se lì manca.
    Senza cartella audio non si cancella.
    """
    if not cartella or not radice:
        return "cartella o radice mancante", 0
    if os.path.islink(cartella) or not os.path.isdir(cartella):
        return "la cartella non c'è (o è un collegamento)", 0
    if not os.path.isdir(radice) or not _dentro(cartella, radice):
        return "la cartella non sta dentro la cartella dei progetti temporanei", 0
    segno = os.path.join(cartella, SEGNO)
    if os.path.islink(segno) or not os.path.isfile(segno):
        return "manca il file segno %s: non è una cartella di JBG_Collab" % SEGNO, 0
    audio, confermati = leggi_consegna_file(cartella)
    audio = audio if audio is not None else rel_audio
    if audio is None:
        return "non so qual è la tua cartella audio", 0
    n = len(mancanti(cartella, audio, confermati))
    if n:
        return "mancano %d file dall'host" % n, n
    return None, 0


def pulisci(cartella: str, radice: str, rel_audio: str | None = None) -> tuple[str | None, int]:
    """Cancella ``cartella`` se ``controlla_pulizia`` lo permette. → (errore o None, file mancanti).

    ``shutil.rmtree`` non segue i collegamenti simbolici che trova dentro (li toglie e basta).
    """
    motivo, n = controlla_pulizia(cartella, radice, rel_audio)
    if motivo is not None:
        return motivo, n
    errori: list[str] = []

    def _sbaglio(_funzione, percorso, _info):
        errori.append(percorso)

    if sys.version_info >= (3, 12):
        shutil.rmtree(cartella, onexc=_sbaglio)
    else:
        shutil.rmtree(cartella, onerror=_sbaglio)
    if errori or os.path.lexists(cartella):
        return ("non sono riuscito a cancellare %d file (aperti in REAPER?)" % max(1, len(errori))), 0
    return None, 0


def avanzi(radice: str) -> list[str]:
    """Cartelle con il file segno rimaste dentro ``radice`` (sessioni vecchie), dalla più nuova."""
    trovate = []
    try:
        nomi = os.listdir(radice)
    except OSError:
        return []
    for nome in nomi:
        p = os.path.join(radice, nome)
        if not os.path.islink(p) and os.path.isdir(p) and os.path.isfile(os.path.join(p, SEGNO)):
            try:
                trovate.append((os.path.getmtime(os.path.join(p, SEGNO)), p))
            except OSError:
                pass
    return [p for _, p in sorted(trovate, reverse=True)]


def dentro_gluon(cartella: str) -> bool:
    """Vero se ``cartella`` (o una cartella sopra) contiene ``.plastic``: è dentro un workspace Gluon."""
    c = os.path.abspath(cartella)
    while True:
        if os.path.isdir(os.path.join(c, ".plastic")):
            return True
        su = os.path.dirname(c)
        if su == c:
            return False
        c = su
