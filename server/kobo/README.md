# Folio Kobo

A free Kobo sync server for Folio, on Cloudflare Workers' free plan. It does
what Kobo Stack charges for, the way Calibre-Web's Kobo sync does it: your Kobo
talks to this Worker instead of Kobo's servers, sees the books Folio sends as
part of your library, downloads them, and reports reading progress back. Folio
reads that progress and sends its own, so either side picks up where the other
left off. Everything else (the Kobo store, your purchases, sign-in) is passed
through to Kobo unchanged.

## Set up (once)

1. Run `./setup.sh` on a computer with Node. It signs you in to Cloudflare (a
   free account), creates the storage, makes a secret token, deploys, and
   prints your Kobo address.
2. In Folio: Settings › Sync › Kobo, paste the address.
3. On the Kobo: connect it by USB, open `.kobo/Kobo/Kobo eReader.conf`, and
   under `[OneStoreServices]` change `api_endpoint=` to the same address.
   Eject, then sync on the Kobo.

Folio makes a **Kobo** collection. Books you put in it go to the Kobo;
taking one out (or removing it on the Kobo) takes it off.

## What syncs

- Books in the Kobo collection, with title, author, series, description and cover.
- Progress and status (reading, finished), both ways. The newer side wins
  when both moved. The Kobo keeps its place by chapter, so a position from
  Folio opens at the start of that chapter on the Kobo; the percentage is exact.
- Removing a book on the Kobo takes it out of Folio's Kobo collection, not out
  of your library.

## Limits

Books and covers go in Workers KV: on the free plan, 1 GB, up to 25 MB a
book, and 1,000 writes a day (each book sent is two). The library and
progress live in one Durable Object, which the free plan includes.

The address holds the secret token: anyone with it can see the books you sent.
Make a new one by deleting `.folio-token` and running `./setup.sh` again.

## Checks

`checks/test-kobo-sync.sh` runs a fake Kobo against the Worker and the app's
merge rules.
