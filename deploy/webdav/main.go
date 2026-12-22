// Single-process WebDAV for one Anx Reader library. Only this process may
// write the volume. The writable tree must contain no symbolic links.
package main

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path"
	"strings"
	"sync"
	"time"

	"golang.org/x/net/webdav"
)

const root = "/storage/dav"
const prefix = "/dav/"
const methods = "OPTIONS, GET, HEAD, PROPFIND, MKCOL, PUT, MOVE, DELETE"

var writes sync.Mutex

// Use only for MOVE. x/net otherwise deletes the destination before rename,
// losing a good copy if a client retries a MOVE after its reply was lost.
// Linux rename already replaces a file atomically on this volume.
type moveFS struct{ webdav.Dir }

func (moveFS) RemoveAll(context.Context, string) error { return nil }

func main() {
	auth, err := os.ReadFile("/auth")
	if err != nil {
		log.Fatal(err)
	}
	expected, err := hex.DecodeString(strings.TrimSpace(string(auth)))
	if err != nil || len(expected) != sha256.Size {
		log.Fatal("invalid /auth")
	}
	// Leftovers from an interrupted upload are never part of the DAV tree.
	pending, err := os.ReadDir("/storage")
	if err != nil {
		log.Fatal(err)
	}
	for _, f := range pending {
		if strings.HasPrefix(f.Name(), ".put-") {
			if err := os.Remove("/storage/" + f.Name()); err != nil {
				log.Fatal(err)
			}
		}
	}
	dav := &webdav.Handler{Prefix: prefix, FileSystem: webdav.Dir(root), LockSystem: webdav.NewMemLS()}
	move := *dav
	move.FileSystem = moveFS{webdav.Dir(root)}
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/dav" {
			r.URL.Path = prefix
		}
		if !strings.HasPrefix(r.URL.Path, prefix) {
			http.NotFound(w, r)
			return
		}
		user, password, ok := r.BasicAuth()
		digest := sha256.Sum256([]byte(user + ":" + password))
		if !ok || subtle.ConstantTimeCompare(digest[:], expected) != 1 {
			w.Header().Set("WWW-Authenticate", `Basic realm="Anx Reader"`)
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		w.Header().Set("Cache-Control", "private, no-store")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; sandbox")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		switch r.Method {
		case "OPTIONS":
			w.Header().Set("Allow", methods)
			w.Header().Set("DAV", "1")
		case "GET", "HEAD":
			w.Header().Set("Content-Disposition", "attachment")
			dav.ServeHTTP(w, r)
		case "PROPFIND":
			dav.ServeHTTP(w, r)
		case "PUT":
			put(w, r)
		case "MKCOL", "DELETE", "MOVE":
			writes.Lock()
			defer writes.Unlock()
			if r.Method == "MOVE" {
				move.ServeHTTP(w, r)
			} else {
				dav.ServeHTTP(w, r)
			}
		default:
			w.Header().Set("Allow", methods)
			w.WriteHeader(http.StatusMethodNotAllowed)
		}
	})
	server := &http.Server{Addr: ":8080", Handler: handler, ReadHeaderTimeout: 10 * time.Second, IdleTimeout: time.Minute}
	log.Fatal(server.ListenAndServe())
}

// Match the pinned x/net/webdav findETag used by GET, HEAD and PROPFIND.
// The integration test checks all four responses when updating x/net.
func etag(info os.FileInfo) string {
	return fmt.Sprintf(`"%x%x"`, info.ModTime().UnixNano(), info.Size())
}

// x/net/webdav's PUT truncates before reading and ignores HTTP conditions.
// Receive outside the lock. Only publish complete files, on the same volume.
func put(w http.ResponseWriter, r *http.Request) {
	target := path.Join(root, path.Clean("/"+strings.TrimPrefix(r.URL.Path, prefix)))
	f, err := os.CreateTemp("/storage", ".put-")
	if err != nil {
		w.WriteHeader(http.StatusInsufficientStorage)
		return
	}
	defer os.Remove(f.Name())
	_, err = io.Copy(f, r.Body)
	closeErr := f.Close()
	if err != nil || closeErr != nil {
		w.WriteHeader(http.StatusInsufficientStorage)
		return
	}

	writes.Lock()
	defer writes.Unlock()
	old, err := os.Stat(target)
	exists := err == nil
	if exists && old.IsDir() || err != nil && !os.IsNotExist(err) {
		w.WriteHeader(http.StatusConflict)
		return
	}
	// Anx sends one strong If-Match tag or If-None-Match: *. Fail closed
	// for unsupported conditions rather than treating them as unconditional.
	if match := r.Header.Values("If-Match"); len(match) > 0 && (len(match) != 1 || !exists || match[0] != "*" && match[0] != etag(old)) {
		w.WriteHeader(http.StatusPreconditionFailed)
		return
	}
	if none := r.Header.Values("If-None-Match"); len(none) > 0 && (len(none) != 1 || none[0] != "*" || exists) {
		w.WriteHeader(http.StatusPreconditionFailed)
		return
	}
	// Default filesystem timestamps can share a kernel tick. Set mtime
	// explicitly and reject a volume that rounds it back to the old value.
	now := time.Now()
	if exists && !now.After(old.ModTime()) {
		now = old.ModTime().Add(time.Nanosecond)
	}
	if os.Chtimes(f.Name(), now, now) != nil {
		w.WriteHeader(http.StatusInsufficientStorage)
		return
	}
	info, err := os.Stat(f.Name())
	if err != nil || exists && etag(old) == etag(info) {
		w.WriteHeader(http.StatusInsufficientStorage)
		return
	}
	if os.Rename(f.Name(), target) != nil {
		w.WriteHeader(http.StatusConflict)
		return
	}
	w.Header().Set("ETag", etag(info))
	if exists {
		w.WriteHeader(http.StatusNoContent)
	} else {
		w.WriteHeader(http.StatusCreated)
	}
}
