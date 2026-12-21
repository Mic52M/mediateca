# Mediateca

Lettore multimediale nativo per macOS che organizza video locali in serie e
stagioni, ricorda il punto esatto in cui hai interrotto ogni episodio e converte
in automatico i formati che il sistema non riproduce (MKV, AVI, WebM…).

Pensato per guardare contenuti già scaricati con un'esperienza in stile Netflix,
ma con file propri.

## Requisiti

- macOS 14 o successivo
- [Homebrew](https://brew.sh) (per installare ffmpeg e, se manca, Python)
- [Xcode Command Line Tools](https://developer.apple.com/download/all/?q=command%20line%20tools)
  (contengono `swiftc`, servono a compilare)

Se manca qualcosa, `install.sh` te lo dice e ti aiuta a metterlo a posto.

## Installazione (comando unico)

Dopo aver clonato la repo:

```
bash install.sh
```

Lo script fa tutto in fila:

1. verifica **ffmpeg** (con Homebrew se disponibile)
2. verifica gli **Xcode Command Line Tools** (`swiftc`)
3. installa **VibraVid** (il progetto originale, alla versione provata con
   l'app) in `~/VibraVid`, con il suo ambiente Python e i domini dei siti già
   importati: è il motore del pannello "Scarica". Serve Python 3.10 o più
   recente: quello di macOS è il 3.9, quindi se occorre lo installa con Homebrew.
   I video scaricati vanno in `~/Movies/Mediateca`
4. compila Mediateca e la installa in `~/Applications/Mediateca.app`
5. apre l'app

È idempotente: puoi rilanciarlo tutte le volte che vuoi. Se una parte
è già a posto la salta.

## Aggiornamenti

Dentro l'app: **Impostazioni → Aggiornamento**. Un click su "Verifica
aggiornamenti" controlla se ci sono commit nuovi sulla repo, e "Aggiorna
adesso" fa `git pull`, aggiorna VibraVid, ricompila e propone il riavvio.

In alternativa, dallo stesso terminale della repo:

```
bash install.sh
```

## Compilazione manuale

```
cd app
./build.sh
```

## Come funziona

### Libreria
- **Aggiungi serie** (⌘N): scegli gli episodi, dai un titolo e una stagione.
  Numero di episodio e stagione vengono riconosciuti automaticamente dai nomi
  dei file (es. `S01E04`, `Ep 04`).
- Puoi trascinare file o cartelle direttamente sulla finestra.
- Ogni serie può avere più stagioni, selezionabili da un menu a tendina.
- Gli episodi si riordinano con le frecce, il trascinamento o il menu contestuale
  (ordina per numero, inverti, rinumera), e si possono spostare tra stagioni.
- I file restano dove sono: la libreria memorizza solo il percorso, non copia i
  video. Quando rimuovi un titolo scegli se lasciare i file o metterli nel Cestino.

### Riproduzione
- Player nativo AVKit con Picture-in-Picture, AirPlay e schermo intero.
- La posizione viene salvata di continuo: riaprendo un episodio riparte dal punto
  esatto in cui l'avevi lasciato.
- Riga "Continua a guardare", badge "visto", avvio automatico dell'episodio
  successivo anche a cavallo tra stagioni.
- Durante la visione l'interfaccia sparisce e ricompare al movimento del mouse o
  alla pressione di un tasto.
- I sottotitoli incorporati vengono attivati automaticamente (preferenza
  italiano → inglese → prima traccia disponibile).

### Conversione
- I file non riproducibili dal sistema (MKV, AVI, WebM…) vengono convertiti in
  MP4 automaticamente all'aggiunta.
- Quando video e audio sono già compatibili la conversione è un semplice remux:
  nessuna perdita di qualità e pochi secondi di attesa.
- I sottotitoli testuali vengono conservati; quelli a immagine (PGS/VOBSUB)
  possono essere impressi nel video (opzionale).
- Gli originali non vengono toccati, salvo attivare lo spostamento nel Cestino.

## Struttura

- `app/` — applicazione nativa macOS (SwiftUI + AVKit)
  - `Sources/` — codice sorgente
  - `Tests/` — banco di prova headless
  - `build.sh` — compilazione e installazione
- `mediateca.py` — prima versione basata su server web locale (Python, senza
  dipendenze). Mantenuta come riferimento; l'app nativa è la versione consigliata.

## Percorsi dati

- Libreria e progressi: `~/Library/Application Support/Mediateca/library.json`
- Backup giornalieri: `~/Library/Application Support/Mediateca/backups/`
- Anteprime: `~/Library/Application Support/Mediateca/thumbs/`
