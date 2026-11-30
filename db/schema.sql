BEGIN;

CREATE TABLE IF NOT EXISTS packages (
	pkgname TEXT PRIMARY KEY,
	description TEXT NOT NULL,
	version TEXT NOT NULL,
	new_version TEXT,
	template_path TEXT NOT NULL,
	homepage TEXT,
	distfile TEXT,
	upstream_type TEXT,
	upstream_id TEXT,
	checked_at TIMESTAMPTZ,
	check_error TEXT,
	scanned_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS upstreams (
	upstream_key TEXT PRIMARY KEY,
	upstream_type TEXT NOT NULL,
	upstream_id TEXT NOT NULL,
	latest_version TEXT,
	checked_at TIMESTAMPTZ,
	check_error TEXT
);

CREATE INDEX IF NOT EXISTS idx_packages_new_version
	ON packages (new_version)
	WHERE new_version IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_packages_upstream
	ON packages (upstream_type, upstream_id)
	WHERE upstream_type IS NOT NULL;

COMMIT;
