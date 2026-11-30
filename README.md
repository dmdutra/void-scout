# voidscout

voidscout scans the [Void Linux](https://voidlinux.org/) srcpkgs tree, stores package metadata in PostgreSQL, and checks upstream sources for newer versions.
The project has two parts:

- **worker** — indexes templates and checks upstream versions
- **web** — Flask frontend to browse packages and download distfiles

## Requirements

- **Worker:** `bash`, `awk`, `psql`, `curl`, `jq`, and a PostgreSQL database
- **Web:** Python 3.10+ and Flask
- A local checkout of [void-packages](https://github.com/void-linux/void-packages)

## Quick start

Clone void-packages inside voidscout or set `VOIDSCOUT_REPO` to your checkout.

```text
voidscout/
└── void-packages/
```

### 1. Set up PostgreSQL

Create a PostgreSQL database and configure the connection for both setup and worker commands. For example, with an existing local database named `voidscout` and a role matching your OS user:

```bash
export PGDATABASE=voidscout
psql -X -v ON_ERROR_STOP=1 -f db/schema.sql
```

Run the schema with a role that can create tables and indexes. If the worker uses a separate role, grant it schema access and `SELECT`, `INSERT`, and `UPDATE` on `packages` and `upstreams`.

### 2. Index packages

```bash
./worker/worker.sh scan
```

This reads all `srcpkgs/*/template` files and writes package metadata to PostgreSQL.

### 3. Check upstream versions

```bash
./worker/worker.sh check
```

Use `--limit N` to test with a small number of packages:

```bash
./worker/worker.sh check --limit 10
```

### 4. Run the web UI

The web UI still reads an existing SQLite database. The PostgreSQL worker writes to its own database.

```bash
cd web
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt

VOIDSCOUT_DB=../data/voidscout.db flask --app app run
```

Open [http://127.0.0.1:5000](http://127.0.0.1:5000) in your browser.

Alternatively:

```bash
VOIDSCOUT_DB=../data/voidscout.db python3 app.py
```

## Environment variables

| Variable | Description | Default |
|----------|-------------|---------|
| `VOIDSCOUT_REPO` | Path to void-packages checkout | `./void-packages` |
| `PGHOST`, `PGPORT`, `PGDATABASE`, `PGUSER` | PostgreSQL connection settings for setup and the worker | libpq defaults |
| `VOIDSCOUT_DB` | SQLite database path for the web UI | `data/voidscout.db` |
| `VOIDSCOUT_GITHUB_TOKEN` | GitHub token for higher API rate limits | — |
| `VOIDSCOUT_CHECK_SLEEP` | Delay between upstream HTTP requests (seconds) | `0.1` |

## Supported upstream sources

- GitHub, GitLab, Codeberg
- GNU and Non-GNU (Savannah) mirrors
- kernel.org
- SourceForge
- Generic FTP/HTTP directory listings

## License

See [LICENSE](LICENSE).
