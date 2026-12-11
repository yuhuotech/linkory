// Package ratelimit is a small in-memory sliding-window failure counter used to throttle login and
// password guessing. State is per process (single instance), like the rest of the server.
package ratelimit

import (
	"sync"
	"time"
)

// Defaults shared by the user and admin login throttles.
const (
	DefaultWindow      = 5 * time.Minute
	DefaultMaxFailures = 5
)

// pruneThreshold triggers a lazy sweep; maxKeys caps memory even under active-window key floods.
const (
	pruneThreshold = 1024
	maxKeys        = 16384
)

type Limiter struct {
	window time.Duration
	max    int

	mu        sync.Mutex
	failures  map[string][]time.Time
	lastPrune time.Time
}

func New(window time.Duration, max int) *Limiter {
	return &Limiter{window: window, max: max, failures: map[string][]time.Time{}}
}

// Blocked reports whether any of keys has reached the failure limit inside the window.
func (l *Limiter) Blocked(keys ...string) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	for _, k := range keys {
		if len(l.recentLocked(k)) >= l.max {
			return true
		}
	}
	return false
}

// Fail records one failure against every key.
func (l *Limiter) Fail(keys ...string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := time.Now()
	if len(l.failures) >= pruneThreshold && (l.lastPrune.IsZero() || now.Sub(l.lastPrune) >= l.window/4) {
		l.pruneLocked()
		l.lastPrune = now
	}
	for _, k := range keys {
		if _, exists := l.failures[k]; !exists && len(l.failures) >= maxKeys {
			l.evictOldestLocked()
		}
		l.failures[k] = append(l.recentLocked(k), now)
	}
}

func (l *Limiter) evictOldestLocked() {
	var oldestKey string
	var oldestTime time.Time
	for k, ts := range l.failures {
		if len(ts) == 0 {
			delete(l.failures, k)
			return
		}
		last := ts[len(ts)-1]
		if oldestKey == "" || last.Before(oldestTime) {
			oldestKey = k
			oldestTime = last
		}
	}
	if oldestKey != "" {
		delete(l.failures, oldestKey)
	}
}

// Reset forgets the failures of keys (after a successful login).
func (l *Limiter) Reset(keys ...string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	for _, k := range keys {
		delete(l.failures, k)
	}
}

// Prune drops every key whose failures have all left the window.
func (l *Limiter) Prune() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.pruneLocked()
}

func (l *Limiter) pruneLocked() {
	for k := range l.failures {
		l.recentLocked(k)
	}
}

// recentLocked trims key to the failures inside the window, deleting it when none remain.
func (l *Limiter) recentLocked(key string) []time.Time {
	cut := time.Now().Add(-l.window)
	list := l.failures[key]
	kept := list[:0:0]
	for _, t := range list {
		if t.After(cut) {
			kept = append(kept, t)
		}
	}
	if len(kept) == 0 {
		delete(l.failures, key)
		return nil
	}
	l.failures[key] = kept
	return kept
}
