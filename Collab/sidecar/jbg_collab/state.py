from __future__ import annotations

import hashlib
import json
from dataclasses import dataclass


def digest_of(chunk: str, media: list[dict]) -> str:
    # normalizza la lista dei file audio in [[kind, path, size], ...]
    lista = [[m["kind"], m["path"], m["size"]] for m in media]
    # unisce il testo e la lista in una sola stringa
    testo = chunk + "\n" + json.dumps(lista)
    # calcola e restituisce l'impronta sha1 in esadecimale
    return hashlib.sha1(testo.encode("utf-8")).hexdigest()


@dataclass
class TrackEntry:
    guid: str
    name: str
    rev: int
    owner: str | None
    chunk: str
    media: list[dict]
    digest: str


class Mirror:
    def __init__(self) -> None:
        self.tracks: dict[str, TrackEntry] = {}
        self.order: list[str] = []

    def get(self, guid: str) -> TrackEntry | None:
        # restituisce la traccia cercata o None se non esiste
        return self.tracks.get(guid)

    def put(self, guid: str, name: str, chunk: str, media: list[dict], owner: str | None, rev: int | None = None) -> tuple[TrackEntry, bool]:
        # impronta della versione proposta e eventuale traccia esistente
        d = digest_of(chunk, media)
        old = self.tracks.get(guid)
        # se tutto è invariato, aggiorna solo la versione se richiesta
        if old is not None and old.digest == d and old.owner == owner and old.name == name:
            if rev is not None and rev > old.rev:
                old.rev = rev
            return (old, False)
        # calcola il numero di versione nuovo
        if rev is not None:
            new_rev = rev
        elif old is not None:
            new_rev = old.rev + 1
        else:
            new_rev = 1
        # crea la nuova traccia e la salva
        entry = TrackEntry(guid=guid, name=name, rev=new_rev, owner=owner, chunk=chunk, media=media, digest=d)
        self.tracks[guid] = entry
        # aggiungila all'ordine se non c'era già
        if guid not in self.order:
            self.order.append(guid)
        return (entry, True)

    def remove(self, guid: str) -> bool:
        # togli la traccia da entrambi i contenitori se esiste
        if guid in self.tracks:
            del self.tracks[guid]
            if guid in self.order:
                self.order.remove(guid)
            return True
        return False

    def claim(self, guid: str, who: str) -> bool:
        # una traccia sconosciuta non può essere rivendicata
        old = self.tracks.get(guid)
        if old is None:
            return False
        # chi la possiede già o una traccia libera può essere rivendicata
        if old.owner is None or old.owner == who:
            old.owner = who
            return True
        return False

    def release(self, guid: str, who: str) -> bool:
        # libera la traccia solo se chi la chiede è l'attuale proprietario
        old = self.tracks.get(guid)
        if old is not None and old.owner == who:
            old.owner = None
            return True
        return False

    def can_write(self, guid: str, who: str, claim: bool = False) -> bool:
        # traccia sconosciuta: chiunque può scrivere
        old = self.tracks.get(guid)
        if old is None:
            return True
        # l'attuale proprietario può sempre scrivere
        if old.owner == who:
            return True
        # una traccia libera può essere scritta se è consentita la rivendicazione
        if old.owner is None and claim:
            return True
        return False

    def owners(self) -> dict[str, str]:
        # mappa guid -> proprietario per le tracce possedute
        return {guid: entry.owner for guid, entry in self.tracks.items() if entry.owner is not None}

    def digests(self, who: str, include_free: bool = False) -> dict[str, str]:
        # impronte delle tracce possedute da chi, e opionalmente anche quelle libere
        result: dict[str, str] = {}
        for guid, entry in self.tracks.items():
            if entry.owner == who:
                result[guid] = entry.digest
            elif include_free and entry.owner is None:
                result[guid] = entry.digest
        return result

    def set_order(self, guids: list[str]) -> None:
        # tieni i guid che esistono, senza doppioni, nell'ordine dato
        nuova: list[str] = []
        for g in guids:
            if g in self.tracks and g not in nuova:
                nuova.append(g)
        # aggiungi in fondo le tracce dell'ordine vecchio non presenti nella lista
        for g in self.order:
            if g not in nuova:
                nuova.append(g)
        self.order = nuova

    def after_of(self, guid: str) -> str:
        # restituisce il guid precedente nell'ordine, o "" se non applicabile
        if guid in self.order:
            pos = self.order.index(guid)
            if pos > 0:
                return self.order[pos - 1]
        return ""
