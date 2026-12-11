// Package audit stores management events without credentials or user content.
package audit

import (
	"context"
	"database/sql"
)

type Executor interface {
	ExecContext(context.Context, string, ...any) (sql.Result, error)
}
type Event struct {
	ActorID                                   any
	Actor, Action, Target, Reason, Result, IP string
}

func clipRunes(s string, n int) string {
	if r := []rune(s); len(r) > n {
		return string(r[:n])
	}
	return s
}

func Write(ctx context.Context, db Executor, e Event) error {
	_, err := db.ExecContext(ctx, `INSERT INTO admin_audit(actor_id,actor,action,target,reason,result,source_ip) VALUES(?,?,?,?,?,?,?)`,
		e.ActorID, clipRunes(e.Actor, 64), clipRunes(e.Action, 64), clipRunes(e.Target, 128), clipRunes(e.Reason, 500), clipRunes(e.Result, 16), clipRunes(e.IP, 128))
	return err
}
