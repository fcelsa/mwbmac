# Analisi: controllo inverso (PC → Mac)

Stato: passo 1 di §7 provato sul campo (mouse in modo assoluto, §8); passo 2 (ritorno al PC in modo relativo con `NextMachine`) provato sul campo; passo 3 (tastiera) provato sul campo (§8). Unito a `main` nella versione 1.1.0; prove ancora da approfondire in §9. Fonte: sorgente PowerToys in `reference/` (righe citate
da `Core/Event.cs`, `Core/Receiver.cs`, `Core/MachineStuff.cs`, `Class/InputSimulation.cs`,
`Core/Helper.cs`, `Core/InitAndCleanup.cs`) e codice attuale di mwbmac.

## 1. Cosa succede oggi

Il PC ha il Mac nella sua matrice (a destra del PC, coerente con `edge = left` sul Mac).
Quando il cursore del PC supera il bordo destro, PowerToys **passa comunque al Mac**: l'unica
condizione è che la connessione con il Mac sia attiva (`PrepareToSwitchToMachine`,
`Common.IsConnectedTo`). Invia `MachineSwitched` al Mac e da lì in poi `Mouse` e `Keyboard`
con `Des` = MachineId del Mac.

Il `Controller` del Mac oggi usa dei pacchetti in arrivo solo `NextMachine`/`ByeBye` (in
stato remoto), `Awake` e i tasti della scorciatoia di blocco; mouse e tastiera destinati al
Mac vengono **scartati**. Effetto visibile: il cursore del PC "sparisce" oltre il bordo e la
tastiera del PC non scrive da nessuna parte finché l'utente non torna indietro con il mouse.

Il controllo inverso non richiede quindi di cambiare nulla sul PC: manca solo la parte
ricevente sul Mac.

## 2. Il protocollo dal lato della macchina controllata

### 2.1 Due modi del mouse, scelti dal PC

PowerToys ha l'opzione "Move mouse relatively" (`MoveMouseRelatively`, **disattivata** per
default). Il modo decide chi rileva il bordo di ritorno.

| | Assoluto (predefinito) | Relativo |
|---|---|---|
| Coordinate in `Mouse` | 0…65535, normalizzate dallo schermo principale del PC | dx/dy ± 100000 (stesso marcatore che usa già il Mac) |
| Mappatura sul ricevente | 0…65535 sull'**intero desktop** (tutti i monitor, `SendMouse` usa `DesktopBounds`) | movimento relativo del cursore |
| Chi decide il ritorno | **il PC** (controllore): segue il cursore virtuale e, quando supera il bordo del Mac, torna a sé | **il Mac** (controllato): quando il cursore iniettato supera il suo bordo invia `NextMachine` al PC |
| Cosa riceve il Mac al ritorno | `HideMouse` | niente: è il Mac a inviare `NextMachine` |

`NextMachine` inviato dal controllato (`Common.SendNextMachine`): `Des` = macchina
controllore, `WheelDelta` = macchina successiva (il PC stesso), `X`/`Y` = punto di arrivo
0…65535 calcolato sul desktop del controllato (`ConvertToUniversalValue`, `desktopBounds`),
al massimo uno ogni 100 ms. È il simmetrico di quello che il Mac già riceve oggi.

Il modo assoluto è il più semplice per il Mac (nessun rilevamento del bordo da parte sua),
ed è quello che troverà quasi ogni utente. Il relativo va comunque supportato: se l'utente
lo attiva sul PC e il Mac non invia `NextMachine`, il cursore resta sul Mac e l'unica uscita
è la scorciatoia di PowerToys sul PC.

### 2.2 Sequenza di un passaggio PC → Mac → PC

1. Il cursore del PC tocca il bordo verso il Mac. Il PC invia `MachineSwitched` al Mac
   (servirebbe anche a ritirare appunti grandi; mwbmac li ritira già appena annunciati).
2. `Mouse` con `Des` = Mac. Al primo `Mouse` ricevuto, PowerToys (`Receiver.cs`) imposta la
   propria destinazione su se stesso: **chi riceve input smette di controllare altri**.
3. `Keyboard` con `Des` = Mac: `wVk` + flag `LLKHF` (`UP = 0x80`, `EXTENDED = 0x01`).
4. Ritorno: modo assoluto → il PC invia `HideMouse` al Mac e riprende il proprio cursore;
   modo relativo → il Mac invia `NextMachine`.
5. A `HideMouse` il ricevente rilascia i modificatori premuti (`ReleaseAllKeys`: Shift, Ctrl,
   Alt, Win, destri e sinistri) e parcheggia il cursore.

### 2.3 Pulsanti, rotella, tastiera

- `dwFlags` porta il messaggio Windows: `WM_LBUTTONDOWN/UP`, `WM_RBUTTON…`, `WM_MBUTTON…`,
  `WM_XBUTTON…` (pulsanti 4/5), `WM_MOUSEWHEEL`/`WM_MOUSEHWHEEL` con `WheelDelta` in multipli
  di 120. I clic arrivano senza posizione propria: valgono nel punto corrente.
- Niente conteggio dei clic: il doppio clic va ricostruito sul Mac (intervallo e distanza di
  sistema) e il trascinamento va generato come `leftMouseDragged` mentre il pulsante è giù.
- Tastiera: virtual-key Windows, non caratteri. Serve la mappa inversa di `KeyMap`
  (VK → keycode macOS), con i layout `it`/`us` già gestiti e la mappatura inversa dei
  modificatori dalle impostazioni (es. Ctrl del PC → ⌘ del Mac). AltGr arriva da Windows come
  `VK_LCONTROL` + `VK_RMENU`: il Ctrl fittizio va scartato e `VK_RMENU` diventa ⌥ destro.

### 2.4 Osservazioni di campo (30/11, PowerToys attuale, `mwbmac probe --log-protocol`)

Confermato quanto sopra, con questi dettagli:

- **Ingresso**: `Hi` (tipo 2, `Id` 0) e subito `MachineSwitched`, poi il primo `Mouse`
  **sempre assoluto** con il punto di arrivo (x = 34 su 65535, cioè il bordo sinistro del Mac),
  anche in modo relativo. Il PC invia ogni pacchetto su entrambe le connessioni (la
  deduplica per `Id` della sessione li scarta).
- **Modo assoluto**: un `Mouse` ogni 8 ms circa. I clic portano la posizione corrente; il
  doppio clic sono due coppie giù/su a circa 100 ms; il trascinamento è giù, `WM_MOUSEMOVE`,
  su. Rotella: ±120 per scatto. Ritorno: ultimo `Mouse` con x vicino a 0, poi `HideMouse`.
- **Modo relativo**: dopo il primo pacchetto assoluto solo delta (al massimo 72 px per
  pacchetto nella prova); clic e rotella con x = y = 100000, cioè "nessuno spostamento".
- **Tastiera**:
  - la **ripetizione automatica** arriva come una serie di "giù" dello stesso tasto senza "su"
    (anche per i modificatori tenuti premuti): i modificatori ripetuti vanno ignorati, gli
    altri tasti iniettati come ripetizioni;
  - **AltGr** arriva come `VK_LCONTROL` + `VK_RMENU` con il flag `LLKHF_ALTDOWN` (0x20) e
    `EXTENDED` su `VK_RMENU`; il tasto premuto con AltGr porta anch'esso 0x20;
  - **scorciatoia di PowerToys per tornare al PC** (Ctrl+Alt+F1): il Mac riceve i "giù" di
    Ctrl e Alt ma **non i "su"** né il tasto F, che il PC intercetta; subito dopo arriva
    `HideMouse`. Senza il rilascio su `HideMouse` il Mac resterebbe con ⌃⌥ premuti: il caso
    concreto che giustifica il paracadute di §4.2.

## 3. Cosa serve sul Mac

1. **Terzo stato del `Controller`**: oggi `local` e `remote(PC)`; si aggiunge
   `controlled(PC)`, in cui l'input fisico del Mac resta attivo e quello del PC viene
   iniettato.
2. **Iniezione** con `CGEvent.post(tap: .cghidEventTap)`, tutti gli eventi marcati in
   `eventSourceUserData` come già fa `LockSync`. Il tap del Mac li lascia passare senza
   rilevare il bordo e senza inoltrarli: senza questo marcatore il cursore iniettato che
   tocca il bordo sinistro farebbe passare il Mac al PC.
3. **Mappatura 0…65535 → desktop del Mac**: unione dei display in coordinate globali, come fa
   `SendMouse`; un punto in una zona vuota di un desktop irregolare va riportato sul display
   più vicino.
4. **Rilevamento del bordo in modo relativo** con `EdgeDetector`, sul bordo configurato
   (PC a sinistra): invio di `NextMachine` con il punto di arrivo.
5. **Tabella inversa della tastiera** e sintesi dei modificatori (`CGEventFlags`).
6. **Registro di ciò che è premuto** (tasti, modificatori, pulsanti) per poterlo rilasciare
   in ogni via d'uscita.
7. **Interfaccia**: opzione nelle impostazioni, stato nel menu ("Controllato da nome-del-pc").

Permessi: Accessibilità basta per `CGEvent.post` (già richiesto). Nessuna modifica al
protocollo, alla cifratura o al trasporto.

## 4. Conflitti, paracadute e regressioni

### 4.1 Regola dei conflitti: "l'ultimo che usa l'input vince", come PowerToys

| Situazione | Comportamento proposto |
|---|---|
| Il Mac controlla il PC e arriva `Mouse` per il Mac (qualcuno usa il mouse fisico del PC) | Il Mac torna in locale, rilascia i tasti inviati al PC, passa a `controlled`. È ciò che fa PowerToys fra due PC. |
| Il PC controlla il Mac e l'utente muove il mouse fisico del Mac | Il cursore si muove normalmente (l'input locale non è mai soppresso in `controlled`). Se il mouse fisico supera il bordo verso il PC, il Mac diventa host come oggi e il PC, ricevendo `Mouse`, smette di controllare. |
| Arrivano `Mouse`/`Keyboard` per il Mac mentre il Mac non è in `controlled` e non c'è stato `MachineSwitched` | Si entra in `controlled` (PowerToys fa lo stesso al primo `Mouse`). |

### 4.2 Paracadute (nessun computer deve restare incontrollabile)

- **Input fisico del Mac sempre attivo** in `controlled`: il Mac non resta mai senza
  tastiera e mouse propri, a differenza dello stato `remote`.
- **Rilascio di tutto ciò che è premuto** su: `HideMouse`, `NextMachine` inviato, `ByeBye`,
  connessione persa, nessun pacchetto dal PC per alcuni secondi con tasti giù, scorciatoia di
  emergenza, stop del Mac, uscita dall'app, disattivazione dell'opzione. Un ⌘ o un clic
  "incollato" sul Mac è il rischio più concreto e va escluso con i test.
- **Scorciatoia di emergenza sul Mac** (⌃⌥⌘Esc) in `controlled`: rilascia tutto e ignora
  l'input del PC fino al prossimo passaggio esplicito (§6).
- **Sul PC**: PowerToys ha le sue scorciatoie per tornare a una macchina (Ctrl+Alt+F1…F4,
  configurabili) che il PC gestisce localmente, prima di inviare: l'utente del PC ha sempre
  un'uscita, anche se il Mac non rispondesse.
- **Opzione disattivata per default**: con l'opzione spenta il comportamento è identico a
  quello di oggi, riga per riga (stesso ramo di codice che scarta i pacchetti).
- **Schermata di blocco del Mac**: l'input del PC è accettato, sblocco compreso se macOS lo
  consente (§6).

### 4.3 Rischi di regressione e come si evitano

| Rischio | Contromisura |
|---|---|
| Eventi iniettati visti dal tap come input locale (passaggio involontario al PC, eco verso il PC) | marcatore in `eventSourceUserData`, test unitario sul filtro del tap |
| Stato `remote` attuale toccato dalle modifiche | il nuovo stato vive in un componente separato (`RemoteInjector`); il `Controller` cambia solo nello smistamento dei pacchetti e nelle transizioni, coperte da test |
| Cursore locale bloccato/nascosto (`LocalCursor`) lasciato in uno stato sbagliato fra `remote` e `controlled` | transizione `remote → controlled` che passa sempre da `returnToLocal` |
| Scorciatoia di blocco del PC eseguita due volte (iniettata come tasti e riconosciuta da `LockSync`) | i tasti a `ALL` restano a `LockSync`, si iniettano solo quelli con `Des` = Mac |
| Rotella con verso invertito ("scorrimento naturale") | da verificare sul campo: macOS può applicare o no la preferenza agli eventi sintetici |

## 5. Limiti noti di macOS (da verificare sul campo)

- **Finestra di login** (dopo riavvio o logout): nessun processo utente può iniettare; il Mac
  non è controllabile, come accade con qualsiasi software di questo tipo.
- **Schermata di blocco e campi password** (Secure Event Input): gli eventi sintetici
  potrebbero essere ignorati; va provato, ed è legato alla scelta di §6.
- **Doppio clic, trascinamento, menu contestuale**: dipendono dalla ricostruzione corretta di
  `clickState` e degli eventi `…Dragged`.
- **Tasti speciali del Mac** (Mission Control, Launchpad, luminosità): non hanno un VK
  equivalente; fuori perimetro per ora, come deciso.

## 6. Decisioni prese

1. **Schermo del Mac bloccato: lo sblocco dal PC è consentito**, per coerenza con il controllo
   della schermata di blocco di Windows (la garanzia è la stessa: chiave condivisa e stessa
   rete). In questa fase si punta alla schermata di blocco della sessione (blocco,
   salvaschermo con password), dove l'app è in esecuzione; se macOS scarta i tasti sintetici
   nel campo password (Secure Event Input) il limite viene documentato. Lo sblocco automatico
   con Apple Watch resta indipendente. La **finestra di login** (dopo riavvio o logout)
   richiederebbe un componente separato installato con privilegi di amministratore:
   **deciso il 2/12, resta fuori perimetro**, perché all'avvio il Mac si sblocca con il
   proprio hardware. L'avvio con FileVault non è raggiungibile da nessun software.
2. **Scorciatoia di emergenza in `controlled`**: rilascia tutto ciò che è premuto e il Mac
   **rifiuta l'input del PC fino al prossimo passaggio esplicito** (nuovo `MachineSwitched`).
3. **Opzione spenta**: comportamento attuale, i pacchetti di input destinati al Mac vengono
   scartati.
4. **Entrambi i modi del mouse**, prima l'assoluto poi il relativo. Risoluzioni diverse: in
   modo assoluto le coordinate normalizzate si distribuiscono sull'unione dei display del Mac
   (in punti), con i punti nelle zone vuote riportati sul display più vicino; in modo relativo
   gli spostamenti in pixel del PC si applicano in punti, come già avviene al contrario, con un
   eventuale fattore di scala se le prove lo richiedono; il punto di ritorno viaggia
   normalizzato.

## 7. Percorso proposto

Su un ramo separato, commit piccoli, opzione `acceptRemoteControl` spenta per default.

0. **Osservazione, senza codice**: `mwbmac probe --log-protocol` (con l'app chiusa; `probe`
   non cattura l'input e non chiede permessi) mentre si porta il mouse del PC sul Mac, in modo assoluto e poi relativo: si registra la sequenza
   reale dei pacchetti (`MachineSwitched`, `Mouse`, `Keyboard`, `HideMouse`) e si confronta
   con §2.
1. **Mouse in modo assoluto**: stato `controlled`, mappatura delle coordinate, movimento,
   clic, doppio clic, trascinamento, rotella; rilascio dei pulsanti in ogni via d'uscita;
   regole dei conflitti. Test unitari su mappatura, filtro del marcatore e transizioni.
2. **Modo relativo**: rilevamento del bordo e `NextMachine`. Fatto: `ControlledReturn`
   (in `RemoteControlRules.swift`) riceve solo i movimenti relativi iniettati e usa un
   `EdgeDetector` con le impostazioni del bordo del Mac (bordo, ritardo, resistenza,
   porzione attiva, angoli), disarmato all'ingresso finché il cursore non si allontana dal
   bordo (niente rimbalzi), al massimo un `NextMachine` ogni 100 ms. Non valgono il
   modificatore del bordo né il blocco con app a tutto schermo, perché il cursore del PC non
   resti intrappolato sul Mac (PowerToys sul lato controllato non li applica). Il pacchetto
   ha `Des` = PC, `WheelDelta` = macchina a cui passare (il PC configurato), X/Y = punto
   d'arrivo appena dentro il bordo del PC verso il Mac, come l'ingresso Mac → PC. Il PC
   risponde con `HideMouse` (`PrepareToSwitchToMachine`), che chiude lo stato controllato
   e rilascia tutto con il percorso del passo 1.
3. **Tastiera**: mappa inversa VK → keycode per `it` e `us`, modificatori, AltGr, rilascio.
   Fatto in `KeyInjector.swift`:
   - `ReverseKeyMap` è costruita invertendo `KeyMap` con le stesse impostazioni, quindi è
     simmetrica per costruzione: modificatori secondo le scelte dell'utente (predefinito
     Ctrl → ⌘, Win → ⌃, Alt → ⌥, AltGr → ⌥ destro), punteggiatura per posizione fisica. Con
     i layout italiani di Windows e del Mac AltGr + tasto e ⌥ + stesso tasto danno lo stesso
     carattere (`@ # [ ] { }`). Ricerca per VK e flag `EXTENDED` (Invio del tastierino), poi
     per il solo VK (tastierino con Bloc Num spento). VK generici Shift/Ctrl/Alt come i
     sinistri; Bloc Num escluso (sul Mac è "Clear"); sulle tastiere ANSI il tasto 0x0A
     escluso.
   - `KeyPlanner` (puro, testato con le sequenze di §2.4) tiene i tasti premuti e scrive i
     flag dei modificatori in ogni evento, bit di lato compresi; i modificatori diventano
     eventi `flagsChanged`. Il Ctrl fittizio di AltGr (Ctrl sinistro con `ALTDOWN` subito
     seguito da Alt destro) viene trattenuto un pacchetto e scartato con il suo rilascio; un
     Ctrl vero con Alt già premuto passa. Ripetizione: "giù" ripetuti dei tasti normali →
     `keyboardEventAutorepeat`, dei modificatori → ignorati. Rilascio di un tasto mai premuto
     → ignorato.
   - Bloc Maiusc cambia lo stato con IOKit (`IOHIDSetModifierLockState`), perché un evento
     sintetico del tasto non lo fa; il flag `AlphaShift` corrente va su ogni tasto. Volume,
     muto, play/pausa, brano successivo e precedente diventano eventi `systemDefined`
     (`NX_KEYTYPE_*`), come i tasti della tastiera Apple.
   - I modificatori tenuti dal PC si applicano anche ai clic iniettati (Ctrl+clic del PC →
     ⌘-clic).
   - Regole: i tasti si iniettano solo con `Des` = Mac e Mac già controllato da quel PC
     (i tasti non prendono il controllo); scartati durante il rifiuto dopo la scorciatoia di
     emergenza; quelli a `ALL` restano a `LockSync`. All'uscita dallo stato controllato si
     rilasciano prima i tasti, poi i modificatori, poi i pulsanti.
   - Le scorciatoie del Mac digitate dal PC sono eventi marcati: il tap non le vede, quindi
     ⌃⌥⌘Esc dal PC non è la scorciatoia di emergenza (resta della tastiera del Mac), e
     ⌃⌘Q dal PC (Win+Ctrl+Q) blocca il Mac come farebbe macOS, senza bloccare il PC.
4. **Interfaccia e documentazione**: opzione nelle impostazioni (traduzioni comprese), stato
   nel menu, README.
5. **Prove di campo**: monitor multipli sul Mac, schermo bloccato, Secure Input, conflitti
   simultanei, caduta della rete con tasti premuti.

## 8. Prove di campo

**1/12, passo 1 (modo assoluto)**: movimento, clic, rotella e ritorno al PC funzionano. Il
verso della rotella segue le preferenze di ciascun sistema (scorrimento naturale sul Mac,
predefinito su Windows): macOS applica la propria preferenza anche agli eventi sintetici.
Il mouse del PC sul Mac risulta più veloce e meno fluido del Mac sul PC: in modo assoluto il
PC normalizza i pixel del proprio schermo principale su 0…65535 e il Mac li distribuisce sui
propri punti, quindi un pixel del PC può valere più di un punto del Mac, oltre alle diverse
curve di accelerazione dei due sistemi. Il modo relativo applica i delta del PC 1:1 in punti
ed è da confrontare nella prova del passo 2.

**1/12, passo 2 (modo relativo)**: ogni `NextMachine` inviato dal Mac riceve `HideMouse` dal
PC entro 1 ms e il Mac esce dallo stato controllato; nessun rimbalzo all'ingresso. Dopo il
ritorno al modo assoluto il PC decide di nuovo da solo (`HideMouse` senza `NextMachine`).
Configurazione al momento della prova: Mac con 5K principale (2560×1440 punti, a sinistra,
verso il PC) e un 1920×1200 a destra con 127 punti di scarto in verticale; PC con
2560×1440. In modo assoluto il PC distribuisce il proprio schermo principale sull'unione dei
display del Mac (4480×1440 punti): in orizzontale un pixel del PC vale 1,75 punti, il che
spiega il cursore più veloce e a scatti rispetto al modo relativo (1:1).

**2/12, passo 3 (tastiera), uso reale per una mattinata** (log dalle 07:44 alle 09:50): 47
ingressi del PC nel Mac e 46 uscite con `HideMouse` (l'ultimo ingresso era ancora in corso),
nessun errore. Tre volte all'uscita il Mac ha rilasciato un tasto ancora tenuto dal PC: il
paracadute ha funzionato senza effetti visibili. Le cadute di connessione arrivano a gruppi
di tre in pochi secondi (08:15, 08:17, 09:49) e sono i cambi di desktop del PC (blocco,
schermata di accesso), con riconnessione in meno di un secondo e controllo ripreso al primo
`Mouse`. "Blocca tutte le macchine" dal PC ha bloccato anche il Mac. Salvaschermo e blocco a
tempo del Mac, o attivati a mano da menu e tastiera, non interrompono il controllo dal PC e
il ritorno al PC dal bordo funziona anche con lo schermo del Mac bloccato.

## 9. Prove da approfondire (dopo l'unione in `main`, versione 1.1.0)

Alcune prove del passo 5 sono state fatte nell'uso reale (§8); restano da approfondire:

- **Bloc Maiusc** dal PC: cambio di stato via IOKit, lettere maiuscole, spia sulla tastiera
  del Mac.
- **Tasti multimediali** del PC: volume, muto, play/pausa, brano successivo e precedente.
- **Password di sblocco del Mac** digitata dal PC (Secure Event Input).
- **Rete che cade** mentre il PC tiene premuto un tasto: rilascio all'uscita.
- **I due mouse insieme**: Mac che controlla il PC mentre si usa il mouse del PC, e viceversa.
- **Tasti rilasciati all'uscita**: il log ora li nomina ("Released key(s) held by …"), da
  osservare per capire i casi della mattina del 2/12.
