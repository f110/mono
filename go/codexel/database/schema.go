package database

import (
	"context"
	"database/sql"
	_ "embed"
	"os"
	"path/filepath"

	"go.f110.dev/protoc-ddl/migrate"
	"go.f110.dev/xerrors"
	_ "modernc.org/sqlite"
)

// Schema is the DDL of all tables.
//
//go:embed schema.sql
var Schema []byte

// DefaultPath returns ~/.config/codexel/codexel.db.
func DefaultPath() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", xerrors.WithStack(err)
	}
	return filepath.Join(home, ".config", "codexel", "codexel.db"), nil
}

// Open opens the database of path after applying Schema to it. The database is created if it doesn't exist.
func Open(ctx context.Context, path string) (*sql.DB, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		return nil, xerrors.WithStack(err)
	}
	dsn := path + "?_pragma=busy_timeout(5000)&_time_format=sqlite"
	if err := migrate.Run(ctx, migrate.SchemaBytes(Schema), migrate.SQLite(dsn), migrate.WithExecute()); err != nil {
		return nil, xerrors.WithMessage(err, "failed to migrate the database")
	}
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	return db, nil
}
