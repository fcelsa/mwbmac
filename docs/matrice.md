# Matrice delle macchine da Windows

Stato: implementata e provata sul campo (14/12), pubblicata nella versione 1.2.0.

## 1. Obiettivo

Più PC e altre macchine Mouse Without Borders (per esempio una Linux con
un'implementazione C++ del protocollo) sulla stessa rete. La griglia si gestisce in
PowerToys sul PC Windows, che fa da regia anche se il protocollo è da pari a pari. Il Mac:

- riceve la matrice e la mostra in sola lettura nelle impostazioni;
- con l'opzione `followMatrix` ne ricava i propri bordi e la macchina oltre ciascuno, e si
  collega a tutte le macchine che vi compaiono;
- non invia mai la propria matrice, per non entrare in conflitto con Windows.

Limiti accettati: al massimo quattro macchine, Mac compreso (`MAX_MACHINE`); stessa
security key per tutte; nomi identici a quelli con cui ciascuna si presenta; la mappatura
della tastiera è unica per tutte le macchine.

## 2. Protocollo (sorgente PowerToys)

- `MachineStuff.SendMachineMatrix`: quattro pacchetti a ALL, uno per casella. Il tipo è
  `Matrix` (128) con i flag `MatrixSwapFlag` (2, circolare) e `MatrixTwoRowFlag` (4, due
  righe); `Src` = numero della casella 1…4 (**non** il mittente), `MachineName` = nome
  della macchina o vuoto.
- `UpdateMachineMatrix`: chi riceve aggiorna la casella; alla quarta legge i flag, salva e
  riapre i socket verso le macchine della matrice (`UpdateClientSockets`). Vince l'ultima
  matrice ricevuta: se un'altra implementazione ne invia una propria, sovrascrive quella
  di Windows su tutte le macchine.
- Invio: all'avvio (`Program.Reconnect`), all'Applica delle impostazioni e in
  `AddToMachinePool` quando una macchina nuova saluta (la matrice viene ricostruita dal
  pool e propagata).
- Vicini (`MoveRight`/`MoveLeft`/`MoveUp`/`MoveDown`):
  - una riga: la prima casella non vuota nella direzione, saltando le macchine non
    connesse (`LiveMachineMatrix`); con il flag circolare si riparte dall'altro capo; su e
    giù non portano da nessuna parte;
  - due righe (1 2 / 3 4): vicino fisso; se non è connesso non si passa; con il flag
    circolare il bordo esterno porta alla casella opposta della stessa riga o colonna.
- `NextMachine` (modo relativo, inviato dalla macchina controllata): `WheelDelta` = id della
  macchina successiva, X/Y = punto d'arrivo 0…65535 appena dentro il bordo d'ingresso
  (`JUMP_PIXELS`). Il controllore (`PrepareToSwitchToMachine`) invia `HideMouse` alla
  vecchia macchina, `MachineSwitched` alla nuova e porta lì il cursore; se non è connesso
  alla macchina indicata non fa nulla.

## 3. Implementazione

- `MachineMatrix` (`MWBEdgeLogic`): caselle, flag, vicini come sopra, salvataggio in
  `matrix.json` accanto a `config.json`. La matrice sta in un file a parte perché arriva
  dalla rete in qualsiasi momento e non deve scontrarsi con la bozza della finestra delle
  impostazioni. `MatrixAssembler` ricompone i quattro pacchetti.
- `Controller`:
  - salva sempre la matrice ricevuta (le impostazioni la mostrano); la segue solo con
    `followMatrix`;
  - `rebuildEdges()` all'avvio, a ogni matrice nuova e a ogni connessione o disconnessione:
    un `EdgeDetector` e un `ControlledReturn` per ogni bordo con un vicino connesso, con
    ritardo, resistenza, tratto attivo e angoli delle preferenze. Senza matrice, o se il
    Mac non vi compare, il solo bordo delle preferenze verso `remoteHost`, come prima;
  - `NextMachine` ricevuto in stato remoto: `WheelDelta` uguale all'id del Mac (o 0) →
    ritorno al Mac; id di un'altra macchina connessa → `switchRemote` (rilascio dei tasti
    e `HideMouse` alla vecchia, `MachineSwitched` e cursore assoluto alla nuova); id
    sconosciuto → con la matrice si resta dove si è (come PowerToys), senza si torna al
    Mac come nelle versioni precedenti;
  - il bordo di ritorno sul Mac, con la matrice, si ricava dal punto del `NextMachine`
    (`ScreenEdge.entry`): con due sole macchine in cerchio lo stesso PC sta oltre due
    bordi;
  - stato controllato: il `NextMachine` del Mac indica la macchina oltre il bordo
    attraversato, che può essere diversa da chi controlla.
- `Session.setMatrixHosts`: connessioni uscenti verso le macchine della matrice non ancora
  connesse (né il Mac né il PC configurato), alternando nome e `nome.local`. Una macchina
  della matrice che risponde con un'altra chiave viene esclusa fino al riavvio senza
  bloccare la sessione con le altre. Indirizzo di riserva e blocco per chiave non valida
  restano quelli di prima per il PC configurato.
- Interfaccia: sezione "Disposizione dei dispositivi" in Bordo dello schermo, con
  l'opzione, la griglia (`MatrixGrid`) e i bordi che ne derivano; con la matrice attiva il
  selettore della posizione del PC è disattivato.

## 4. Prove di campo

Eseguite il 14/12 con esito positivo:

1. Con l'opzione spenta, un solo PC: nulla cambia (log "Matrix from Windows" a ogni
   avvio di PowerToys).
2. Opzione accesa, matrice con Mac e un PC: bordi uguali a quelli configurati a mano.
3. Due PC e la macchina Linux: passaggi Mac → PC1 → PC2 → Mac in modo relativo e
   assoluto; ritorno al Mac dal bordo giusto.
4. Matrice su due righe e circolare.
5. Macchina Linux spenta o con un'altra chiave: le altre continuano a funzionare.
6. Controllo inverso: il PC che controlla il Mac prosegue verso la macchina oltre l'altro
   bordo del Mac.
