package server

import (
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"time"
)

// A laptop that was removed from the team retries a few times a minute, and an
// office shares one address, so this leaves room for several of them.
const failedSignInsPerMinute = 60

// LimitFailedSignIns answers 429 to an address that keeps sending credentials
// the relay does not know. Accepted credentials never count. Use it only behind
// a proxy that names the caller in X-Forwarded-For: otherwise all callers would
// share the address of the proxy.
func LimitFailedSignIns(next http.Handler) http.Handler {
	return limitFailedSignIns(next, time.Now)
}

func limitFailedSignIns(next http.Handler, now func() time.Time) http.Handler {
	var mu sync.Mutex
	var minute time.Time
	failed := map[string]int{}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		caller := callerAddress(r)
		mu.Lock()
		if now().Sub(minute) >= time.Minute {
			minute, failed = now(), map[string]int{}
		}
		blocked := failed[caller] >= failedSignInsPerMinute
		mu.Unlock()
		if blocked {
			w.Header().Set("Retry-After", "60")
			writeError(w, http.StatusTooManyRequests, "too_many_attempts", "too many failed sign-ins from this address; try again in a minute")
			return
		}
		next.ServeHTTP(&signInWriter{ResponseWriter: w, failed: func() {
			mu.Lock()
			failed[caller]++
			mu.Unlock()
		}}, r)
	})
}

// callerAddress takes the last address, which the proxy itself added: the ones
// before it can be made up by the caller. One IPv6 customer has a whole /64.
func callerAddress(r *http.Request) string {
	host, _, _ := net.SplitHostPort(r.RemoteAddr)
	if forwarded := r.Header.Values("X-Forwarded-For"); len(forwarded) > 0 {
		last := forwarded[len(forwarded)-1]
		host = strings.TrimSpace(last[strings.LastIndex(last, ",")+1:])
	}
	address, err := netip.ParseAddr(host)
	if err != nil {
		return host
	}
	address = address.Unmap()
	if address.Is6() {
		if network, err := address.WithZone("").Prefix(64); err == nil {
			return network.String()
		}
	}
	return address.String()
}

// signInWriter notices refused credentials. Live streams need Flush, and screen
// sharing reaches the connection through Unwrap.
type signInWriter struct {
	http.ResponseWriter
	failed func()
}

func (w *signInWriter) WriteHeader(status int) {
	if status == http.StatusUnauthorized {
		w.failed()
	}
	w.ResponseWriter.WriteHeader(status)
}

func (w *signInWriter) Flush() { _ = http.NewResponseController(w.ResponseWriter).Flush() }

func (w *signInWriter) Unwrap() http.ResponseWriter { return w.ResponseWriter }
