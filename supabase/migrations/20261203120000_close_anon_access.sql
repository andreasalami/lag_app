begin;

-- Chi non ha fatto login (ruolo anon) può chiamare solo ciò che serve alla pagina pubblica.
-- Supabase concede da sé a anon ogni nuova funzione e la scrittura su ogni nuova tabella:
-- finora l'unica difesa era il controllo del ruolo dentro ogni funzione e l'RLS.
-- Ora la porta è chiusa anche a monte: una funzione futura senza controllo del ruolo
-- non diventa comunque chiamabile da internet.

revoke execute on all functions in schema public from anon;

-- Le sole funzioni della pagina pubblica: stato e menu delle ordinazioni, stato e
-- recupero dei propri ordini, verifica dell'iscrizione alle notifiche del torneo.
grant execute on function public.get_ordering_status() to anon;
grant execute on function public.get_ordering_catalog() to anon;
grant execute on function public.get_public_order_statuses(text[]) to anon;
grant execute on function public.recover_order_history(text, uuid) to anon;
grant execute on function public.has_push_subscription(text, text) to anon;

-- Le tabelle restano leggibili secondo l'RLS; scrivere passa solo da login o dalle Edge Function.
revoke insert, update, delete, truncate, references, trigger on all tables in schema public from anon;

-- Oggetti creati in futuro: niente a anon (né a public, da cui anon eredita) se non concesso esplicitamente.
alter default privileges for role postgres revoke execute on functions from public;
alter default privileges for role postgres in schema public revoke execute on functions from anon;
alter default privileges for role postgres in schema public
  revoke insert, update, delete, truncate, references, trigger on tables from anon;

commit;
