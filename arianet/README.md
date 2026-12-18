# Arianet project layout

This repository deploys to an Arianet BaaS project. Every push to the production branch deploys it;
a push to another branch (or a pull/merge request) makes a preview.

| Path | What goes there |
|---|---|
| `arianet/config.toml` | Project settings: auth, storage buckets, cron jobs, functions. A deploy applies only what the file names. |
| `arianet/migrations/` | SQL files, applied in name order, each once (all pending files in one transaction). Never edit an applied file: add a new one. |
| `arianet/functions/<name>/index.ts` | One directory per edge function; `<name>` is its name. Shared code goes in `arianet/functions/_shared/`. |
| `index.html` (the site root) | The website. A static site needs only `index.html` and its files at the root. A framework app has a `package.json` with a `build` script; its output directory (dist, build, out or public) is published. |

How a deploy runs: the backend (config, migrations, functions) is read at the pushed commit and applied; the site is
built in the cloud and made live last. If anything fails, the project keeps what it had.

Docs: https://docs.ariaservice.net/baas/git
