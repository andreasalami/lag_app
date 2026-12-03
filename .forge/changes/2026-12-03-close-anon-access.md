# Intervento: chi non fa login non può chiamare le funzioni dello staff

- **Stato:** branch `fix/revoke-anon-staff-functions`, partito da `main` (`5737ea4`).
  Produzione non ancora toccata.
- **Data:** 2026-12-03.
- **Profilo:** [PROJECT_PROFILE.md](../PROJECT_PROFILE.md)

## Decisione di Andrea (2026-12-03)

Chi non ha fatto login non deve poter usare le funzioni dello staff, nemmeno chiamandole
fuori dal sito. Nell'interfaccia i pulsanti di modifica erano già nascosti, e le pagine
dello staff mostravano già "accesso riservato".

## Problema

Supabase concede in automatico al ruolo `anon` (chiunque, senza login) l'esecuzione di ogni
nuova funzione e la scrittura su ogni nuova tabella. In produzione `anon` poteva chiamare
34 funzioni, di cui 29 dello staff, e aveva INSERT/UPDATE/DELETE/TRUNCATE su
`menu_items`, `orders`, `profiles`, `program_settings` e `program_slots`.

Nessun dato era esposto: ogni funzione dello staff controlla il ruolo e l'RLS blocca le
scritture. Restava però una sola linea di difesa, e una funzione futura senza il controllo
del ruolo sarebbe stata subito usabile da internet.

## Correzione

Migrazione `20261203120000_close_anon_access.sql`, ripetuta in fondo a `schema.sql`:

- tolta a `anon` l'esecuzione di tutte le funzioni `public`, poi riconcessa solo alle 5 della
  pagina pubblica: `get_ordering_status`, `get_ordering_catalog`, `get_public_order_statuses`,
  `recover_order_history`, `has_push_subscription`. L'elenco viene dalle chiamate `.rpc` del
  frontend;
- tolte a `anon` le scritture su tutte le tabelle `public`. La lettura resta e la regola l'RLS;
- cambiati i privilegi predefiniti del ruolo `postgres`: le funzioni e tabelle future non
  vengono più concesse a `anon` né a `public`. Lo staff loggato (`authenticated`) mantiene il
  default di Supabase.

Gli ordini passano dalla Edge Function con `service_role`, che non cambia.

## Verifiche

- `pglite-harness.mjs` ora riproduce i privilegi predefiniti di Supabase: prima i test non
  vedevano il problema.
- Nuovo `verify-anon-access.mjs`, inserito nella CI:
  - `anon` può chiamare esattamente le 5 funzioni pubbliche e non scrive su nessuna tabella;
  - le funzioni dello staff rispondono `permission denied`;
  - la pagina pubblica legge ancora lo stato delle ordinazioni;
  - una funzione o tabella creata dopo resta chiusa a `anon`.

  Senza la migrazione, il test fallisce.
- Tutti i 13 script database, formattazione, `tsc`, i 19 file di test unitari e la build
  passano.

## Rischio residuo

Una funzione nuova destinata alla pagina pubblica dovrà avere il suo
`grant execute ... to anon` esplicito e comparire nell'elenco di `verify-anon-access.mjs`.
Se il grant manca, la pagina pubblica dà errore in modo visibile: nessun dato resta esposto.
