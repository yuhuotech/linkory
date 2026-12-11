package httpapi

import (
	"bytes"
	"compress/gzip"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"strings"
)

// webPrefix normalises LINKORY_WEB_PREFIX to "/" or "/something/".
func webPrefix(p string) string {
	p = strings.Trim(strings.TrimSpace(p), "/")
	if p == "" {
		return "/"
	}
	return "/" + p + "/"
}

// webHandler serves a Flutter web build (the browser edition of the app) from opt.WebDir under opt.WebPrefix
// ("/" by default; "/web/" lets a site keep its home page at "/"). Every path the API registers keeps priority;
// the page and the API share one origin, so there is no CORS and the WebSocket origin check passes by itself.
// The build is made once with base href "/"; here the <base> tag is rewritten to the prefix, because the app
// loads everything relative to it.
func webHandler(opt Options) http.Handler {
	dir := opt.WebDir
	prefix := webPrefix(opt.WebPrefix)
	shell := func(w http.ResponseWriter, r *http.Request) {
		if prefix == "/" {
			http.ServeFile(w, r, filepath.Join(dir, "index.html"))
			return
		}
		b, err := os.ReadFile(filepath.Join(dir, "index.html"))
		if err != nil {
			http.NotFound(w, r)
			return
		}
		b = bytes.Replace(b, []byte(`<base href="/">`), []byte(`<base href="`+prefix+`">`), 1)
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = w.Write(b)
	}
	connect := "'self' ws: wss: blob:"
	if opt.WebCustomServer {
		// The page may talk to a server of the user's choice: HTTPS only (browsers block mixed content), plus this
		// machine for people running a server locally.
		connect = "'self' https: wss: http://localhost:* http://127.0.0.1:* ws://localhost:* ws://127.0.0.1:* blob:"
	}
	files := http.FileServer(http.Dir(dir))
	csp := "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; " +
		"img-src 'self' data: blob:; font-src 'self' data:; connect-src " + connect + "; worker-src 'self' blob:; " +
		"object-src 'none'; base-uri 'self'; frame-ancestors 'none'"
	if opt.StrictCSP {
		// The admin console is plain JS talking to its own origin only: no WebAssembly, sockets, workers or forms.
		csp = "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; " +
			"connect-src 'self'; object-src 'none'; base-uri 'self'; form-action 'self'; frame-ancestors 'none'"
	}
	h := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		// The page holds the account's tokens and device key: no third-party scripts, no framing.
		h.Set("Content-Security-Policy", csp)
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("Referrer-Policy", "no-referrer")
		h.Set("Cache-Control", "no-cache") // revalidate (ETag) so a new release is picked up immediately

		if r.Method != http.MethodHead && r.Header.Get("Range") == "" && strings.Contains(r.Header.Get("Accept-Encoding"), "gzip") && compressible(r.URL.Path) {
			// Flutter's script, wasm and fonts are large and compress well; many users are far from the server.
			// Initialize gzip lazily on the first body write so 304/204/ServeFile errors stay valid HTTP.
			h.Add("Vary", "Accept-Encoding")
			gzw := &gzipResponse{ResponseWriter: w}
			defer gzw.Close()
			w = gzw
		}

		p := path.Clean("/" + r.URL.Path)
		if p != "/" && !strings.HasPrefix(p, "/.") {
			if p == "/index.html" {
				shell(w, r)
				return
			}
			if st, err := os.Stat(filepath.Join(dir, filepath.FromSlash(p))); err == nil && !st.IsDir() {
				files.ServeHTTP(w, r)
				return
			}
			if path.Ext(p) != "" { // a missing asset is a 404, not the app shell
				http.NotFound(w, r)
				return
			}
		}
		shell(w, r)
	})
	if prefix == "/" {
		return h
	}
	return http.StripPrefix(strings.TrimSuffix(prefix, "/"), h)
}

func compressible(p string) bool {
	switch strings.ToLower(path.Ext(p)) {
	case "", ".html", ".js", ".mjs", ".json", ".wasm", ".ttf", ".otf", ".css", ".svg", ".map":
		return true
	}
	return false
}

type gzipResponse struct {
	http.ResponseWriter
	gz          *gzip.Writer
	wroteHeader bool
	bypass      bool
}

func (g *gzipResponse) WriteHeader(code int) {
	if g.wroteHeader {
		return
	}
	g.wroteHeader = true
	if code < 200 || code >= 300 || code == http.StatusNoContent || g.Header().Get("Content-Encoding") != "" || g.Header().Get("Content-Length") == "0" {
		g.bypass = true
		g.ResponseWriter.WriteHeader(code)
		return
	}
	g.Header().Set("Content-Encoding", "gzip")
	g.Header().Del("Content-Length")
	g.ResponseWriter.WriteHeader(code)
}

func (g *gzipResponse) Write(b []byte) (int, error) {
	if !g.wroteHeader {
		g.WriteHeader(http.StatusOK)
	}
	if g.bypass {
		return g.ResponseWriter.Write(b)
	}
	if g.gz == nil {
		g.gz = gzip.NewWriter(g.ResponseWriter)
	}
	return g.gz.Write(b)
}

func (g *gzipResponse) Close() {
	if g.gz != nil {
		_ = g.gz.Close()
		return
	}
	if !g.bypass && g.wroteHeader && g.Header().Get("Content-Encoding") == "gzip" {
		gz := gzip.NewWriter(g.ResponseWriter)
		_ = gz.Close()
	}
}

// cors lets the API be called from the listed page origins (browsers only: native clients ignore it). Credentials
// are never used (the token goes in the Authorization header), so no Allow-Credentials.
func cors(origins []string, next http.Handler) http.Handler {
	if len(origins) == 0 {
		return next
	}
	allowed := func(o string) bool {
		for _, a := range origins {
			if a == "*" || a == o {
				return true
			}
		}
		return false
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		o := r.Header.Get("Origin")
		if o != "" && (strings.HasPrefix(r.URL.Path, "/api/v1/") || r.URL.Path == "/healthz") && allowed(o) {
			h := w.Header()
			h.Add("Vary", "Origin")
			h.Set("Access-Control-Allow-Origin", o)
			h.Set("Access-Control-Expose-Headers", "Content-Length")
			if r.Method == http.MethodOptions {
				h.Set("Access-Control-Allow-Methods", "GET, POST, PUT, PATCH, DELETE, OPTIONS")
				h.Set("Access-Control-Allow-Headers", "Authorization, Content-Type")
				h.Set("Access-Control-Max-Age", "600")
				w.WriteHeader(http.StatusNoContent)
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}
