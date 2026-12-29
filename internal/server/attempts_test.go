package server

import (
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func TestLimitFailedSignIns(t *testing.T) {
	now := time.Date(2026, time.December, 29, 12, 0, 0, 0, time.UTC)
	handler := limitFailedSignIns(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "good" {
			w.WriteHeader(http.StatusUnauthorized)
		}
	}), func() time.Time { return now })
	ask := func(credential string, forwarded ...string) int {
		request := httptest.NewRequest(http.MethodGet, "/v1/agents", nil)
		request.Header.Set("Authorization", credential)
		for _, value := range forwarded {
			request.Header.Add("X-Forwarded-For", value)
		}
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, request)
		return response.Code
	}
	expect := func(what string, got, want int) {
		t.Helper()
		if got != want {
			t.Fatalf("%s: got %d, want %d", what, got, want)
		}
	}

	for range 3 * failedSignInsPerMinute {
		expect("a good credential", ask("good", "203.0.113.7"), http.StatusOK)
	}
	for range failedSignInsPerMinute {
		expect("a bad credential", ask("bad", "203.0.113.7"), http.StatusUnauthorized)
	}
	expect("one too many", ask("bad", "203.0.113.7"), http.StatusTooManyRequests)
	expect("a made-up first address", ask("bad", "198.51.100.1, 203.0.113.7"), http.StatusTooManyRequests)
	expect("a made-up first header", ask("bad", "198.51.100.1", "203.0.113.7"), http.StatusTooManyRequests)
	expect("another address", ask("good", "203.0.113.8"), http.StatusOK)
	expect("no proxy", ask("good"), http.StatusOK)
	now = now.Add(time.Minute)
	expect("a minute later", ask("good", "203.0.113.7"), http.StatusOK)

	for range failedSignInsPerMinute {
		expect("a bad credential over IPv6", ask("bad", "2001:db8::1"), http.StatusUnauthorized)
	}
	expect("the same IPv6 network", ask("bad", "2001:db8::2"), http.StatusTooManyRequests)
	expect("another IPv6 network", ask("good", "2001:db8:0:1::1"), http.StatusOK)
}

func TestLimitFailedSignInsKeepsStreamsLive(t *testing.T) {
	release := make(chan struct{})
	relay := httptest.NewServer(LimitFailedSignIns(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte("live"))
		w.(http.Flusher).Flush()
		<-release
	})))
	defer relay.Close()
	defer close(release)
	response, err := (&http.Client{Timeout: 5 * time.Second}).Get(relay.URL)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	part := make([]byte, 4)
	if _, err := response.Body.Read(part); err != nil || string(part) != "live" {
		t.Fatalf("the stream did not arrive while it was open: %q %v", part, err)
	}
}
